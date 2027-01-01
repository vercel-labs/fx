const std = @import("std");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const token_estimate = @import("../../shared/token_estimate.zig");
const types = @import("../../shared/types.zig");
const stream_provider = @import("../stream_provider.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_decode = @import("../../shared/json_decode.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

const textTokens = token_estimate.textTokens;

pub const RequestCost = struct {
    serialized_bytes: usize,
    /// Uncalibrated serialization estimate; provider usage may replace it.
    text_tokens: usize,
    /// Null means no image parts. Otherwise visual cost needs applicable usage.
    image_identity: ?[32]u8 = null,
    estimated_input_tokens: usize,
    /// The request's images in order, when this process measured them and
    /// they were no more than `max_ordered_images`.
    images: ?ImageOrder = null,
    /// What a later request must send first to keep this request's
    /// calibration: how many images it sent and one digest of their order.
    /// A measurement sets it beside `images`, and a saved estimate keeps it,
    /// so a resumed calibration anchors as the live one does. Null when the
    /// order is unknown, as in an estimate an older fx saved.
    image_order: ?types.ImageOrderDigest = null,
    opaque_bytes: ?usize = 0,
};

/// The most images whose order a measurement keeps. Past this many (for
/// providers allowing more than 128 images), calibration falls back to matching
/// only the exact same images (`image_identity`).
const max_ordered_images: usize = 128;

/// A request's images in the order it sends them, one 64-bit digest each.
const ImageOrder = struct {
    len: usize = 0,
    digests: [max_ordered_images]u64 = @splat(0),

    /// The first `count` images as one digest of their digests in order.
    /// Session logs keep it, so a digest another fx build or platform
    /// computes differently only makes a resumed request measure afresh.
    fn digestOf(self: *const ImageOrder, count: usize) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(self.digests[0..count]));
    }

    fn whole(self: *const ImageOrder) types.ImageOrderDigest {
        return .{ .count = self.len, .digest = self.digestOf(self.len) };
    }
};

pub const RequestTokenCalibration = struct {
    request: RequestCost,
    exact_input_tokens: usize,
    ratio_only: bool = false,

    /// The same images, or the same images followed by new ones: the
    /// provider's count of the earlier request still holds for everything
    /// it had. New images add their own cost, which the next count shows.
    pub fn applies(self: RequestTokenCalibration, cost: RequestCost) bool {
        if (self.request.serialized_bytes == 0 or self.exact_input_tokens == 0 or self.request.opaque_bytes == null or cost.opaque_bytes == null) return false;
        if (self.ratio_only) return self.request.text_tokens != 0 and self.request.image_identity == null and cost.image_identity == null and (cost.opaque_bytes == null or self.request.opaque_bytes != null);
        if (if ((cost.opaque_bytes orelse 0) != 0) self.request.opaque_bytes == null else (self.request.opaque_bytes orelse 0) != 0) return false;
        if (std.meta.eql(cost.image_identity, self.request.image_identity)) return true;
        const before = self.request.image_order orelse return false;
        const after = cost.images orelse return false;
        if (after.len <= before.count) return false;
        return after.digestOf(@intCast(before.count)) == before.digest;
    }
};

pub fn estimateOf(cost: RequestCost) types.RequestEstimate {
    return .{
        .serialized_bytes = cost.serialized_bytes,
        .text_tokens = cost.text_tokens,
        .estimated_input_tokens = cost.estimated_input_tokens,
        .image_identity = cost.image_identity,
        .image_order = cost.image_order,
        .opaque_bytes = if (cost.opaque_bytes) |b| b else null,
    };
}

/// The measurement a saved estimate holds, or null when one of its counts
/// does not fit this platform's size.
pub fn costOfEstimate(estimate: types.RequestEstimate) ?RequestCost {
    return .{
        .serialized_bytes = std.math.cast(usize, estimate.serialized_bytes) orelse return null,
        .text_tokens = std.math.cast(usize, estimate.text_tokens) orelse return null,
        .estimated_input_tokens = std.math.cast(usize, estimate.estimated_input_tokens) orelse return null,
        .image_identity = estimate.image_identity,
        .image_order = estimate.image_order,
        .opaque_bytes = if (estimate.opaque_bytes) |b| if (b > estimate.serialized_bytes) return null else @as(usize, @intCast(b)) else null,
    };
}

const OpaqueSpan = struct {
    start: u32 = 0,
    end: u32 = 0,
    pub noinline fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) !OpaqueSpan {
        const start = if (try source.peekNextTokenType() == .string) source.cursor else null;
        try source.skipValue();
        return if (start != null and source.cursor <= std.math.maxInt(u32)) .{ .start = @intCast(start.?), .end = @intCast(source.cursor) } else .{};
    }
};
const OpaqueOptions = struct {
    spans: [8]OpaqueSpan = undefined,
    len: u8 = 0,
    thought_mask: u8 = 0,
    unique_thought_mask: u8 = 0,
    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !OpaqueOptions {
        var out: OpaqueOptions = .{};
        var depth: u8 = 0;
        while (true) switch (try source.peekNextTokenType()) {
            .object_begin, .object_end => |tok| {
                _ = try source.next();
                depth = if (tok == .object_begin) depth + 1 else depth - 1;
                if (depth == 0) return out;
            },
            else => {
                const k = try OpaqueSpan.jsonParse(alloc, source, options);
                if (depth < 2) if (depth == 0) return out else continue;
                const span = try OpaqueSpan.jsonParse(alloc, source, options);
                const key = if (k.end > k.start +| 2) source.input[k.start + 1 .. k.end - 1] else "";
                if (span.end > span.start +| 2 and out.len < out.spans.len and (std.mem.eql(u8, key, "reasoningEncryptedContent") or std.mem.eql(u8, key, "thoughtSignature") or std.mem.eql(u8, key, "signature") or std.mem.eql(u8, key, "redactedData"))) {
                    if (std.mem.eql(u8, key, "thoughtSignature")) {
                        const bit = @as(u8, 1) << @intCast(out.len);
                        out.thought_mask |= bit;
                        out.unique_thought_mask |= for (out.spans[0..out.len], 0..) |p, j| {
                            if ((out.thought_mask & (@as(u8, 1) << @intCast(j))) != 0 and std.mem.eql(u8, source.input[p.start..p.end], source.input[span.start..span.end])) break 0;
                        } else bit;
                    } else if (std.mem.eql(u8, key, "signature")) out.unique_thought_mask |= @as(u8, 1) << @intCast(out.len);
                    out.spans[out.len] = span;
                    out.len += 1;
                }
            },
        };
    }
};
noinline fn skipOpaque(body: []const u8, estimator: *token_estimate.StreamingEstimator, cursor: *usize, start: usize, end: usize, opaque_bytes: ?*usize, price: bool) void {
    const q: usize = @intFromBool(opaque_bytes != null);
    if (opaque_bytes != null and (end <= start +| 2 or start + 1 < cursor.* or end > body.len)) return;
    estimator.consume(body[cursor.* .. start + q]);
    cursor.* = end - q;
    if (opaque_bytes) |ob| {
        const inner = body[start + 1 .. end - 1];
        ob.* += inner.len;
        if (price and !std.mem.eql(u8, inner, "skip_thought_signature_validator")) estimator.settled_tokens +|= (inner.len - 1) / 5 + 1;
    }
}

/// AI SDK file parts wrap the payload as `{type,data}`; Gemini Interactions
/// `image` parts carry the base64 payload as a bare string.
const ImagePartData = union(enum) {
    bare: OpaqueSpan,
    wrapped: struct {
        type: []const u8 = "",
        data: ?[]const u8 = null,
    },

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !ImagePartData {
        if (try source.peekNextTokenType() == .string) {
            return .{ .bare = try OpaqueSpan.jsonParse(alloc, source, options) };
        }
        return .{ .wrapped = try json_decode.innerParse(@FieldType(ImagePartData, "wrapped"), alloc, source, options) };
    }
};

/// Responses `input_image` parts carry the URL as a string; chat-completions
/// `image_url` parts wrap it in an object.
const ImageUrl = struct {
    url: []const u8,

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !ImageUrl {
        if (try source.peekNextTokenType() == .string) {
            return .{ .url = try json_decode.innerParse([]const u8, alloc, source, options) };
        }
        const Wrapped = struct { url: []const u8 };
        const wrapped = try json_decode.innerParse(Wrapped, alloc, source, options);
        return .{ .url = wrapped.url };
    }
};

const ImagePart = struct {
    type: []const u8 = "",
    mediaType: ?[]const u8 = null,
    mime_type: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    data: ?ImagePartData = null,
    image_url: ?ImageUrl = null,
    signature: OpaqueSpan = .{},
    providerOptions: OpaqueOptions = .{},
};

const MessageContent = struct {
    parts: []const ImagePart = &.{},

    pub fn jsonParse(alloc: Allocator, source: anytype, options: std.json.ParseOptions) !MessageContent {
        if (try source.peekNextTokenType() == .array_begin) {
            return .{ .parts = try json_decode.innerParse([]const ImagePart, alloc, source, options) };
        }
        try source.skipValue();
        return .{};
    }
};

const CostMessage = struct {
    role: []const u8 = "",
    type: []const u8 = "",
    content: MessageContent = .{},
    output: MessageContent = .{},
    result: MessageContent = .{},
    encrypted_content: OpaqueSpan = .{},
    signature: OpaqueSpan = .{},
    reasoning_details: ?[]const struct { type: []const u8 = "", data: OpaqueSpan = .{}, signature: OpaqueSpan = .{} } = null,
};

const CostRequest = struct {
    prompt: ?[]const CostMessage = null,
    input: ?[]const CostMessage = null,
    messages: ?[]const CostMessage = null,
};

const MeasurementError = error{ OutOfMemory, InvalidRequestMeasurement };

noinline fn roughCost(body: []const u8) RequestCost {
    const tokens = textTokens(body);
    return .{ .serialized_bytes = body.len, .text_tokens = tokens, .estimated_input_tokens = tokens, .opaque_bytes = null };
}

/// Borrows the prepared body and request; releases parsing scratch before returning.
/// Image payloads are transport bytes, not text. Their initial token cost is unknown.
/// Unreadable request shapes degrade to `textTokens(body)` instead of failing the turn.
pub fn measureProviderRequest(alloc: Allocator, body: []const u8, request: stream_provider.RequestData) Allocator.Error!RequestCost {
    return measureProviderRequestStrict(alloc, body, request) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRequestMeasurement => roughCost(body),
    };
}

fn measureProviderRequestStrict(alloc: Allocator, body: []const u8, request: stream_provider.RequestData) MeasurementError!RequestCost {
    var has_replay = false;
    for (request.messages) |message| has_replay = has_replay or message.provider_replay != null;
    const has_images = image_input: {
        if (request.verified_images) |images| if (images.len != 0) break :image_input true;
        for (request.messages) |message| {
            if (message.images.len != 0) break :image_input true;
            // Retained tool images serialize as follow-up user-message file
            // parts, so they never appear in message.images. Count them as
            // image input or their base64 payloads are priced as text.
            if (message.tool_result_memory) |memory| if (memory.tool_images.len != 0) break :image_input true;
        }
        break :image_input false;
    };
    if (!has_images and !has_replay) {
        const tokens = textTokens(body);
        const none: ImageOrder = .{};
        return .{ .serialized_bytes = body.len, .text_tokens = tokens, .estimated_input_tokens = tokens, .images = none, .image_order = none.whole() };
    }

    // Typed parsing borrows unescaped payload strings. Value parsing copies them.
    const parsed = json_decode.parseFromSlice(CostRequest, alloc, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_if_needed,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRequestMeasurement,
    };
    defer parsed.deinit();
    const envelopes = @as(u8, @intFromBool(parsed.value.prompt != null)) +
        @intFromBool(parsed.value.input != null) +
        @intFromBool(parsed.value.messages != null);
    if (envelopes > 1) return error.InvalidRequestMeasurement;
    const messages = parsed.value.prompt orelse parsed.value.input orelse parsed.value.messages orelse {
        // Unrecognized envelope: degrade to the conservative text estimate
        // rather than fail the request over a shape this measurer does not know.
        return roughCost(body);
    };
    var estimator = token_estimate.StreamingEstimator{};
    var identity = std.crypto.hash.sha2.Sha256.init(.{});
    var cursor: usize = 0;
    var opaque_bytes: usize = 0;
    var found_image = false;
    var order: ImageOrder = .{};
    var order_complete = true;
    for (messages) |message| {
        if (has_replay and parsed.value.input != null and (std.mem.eql(u8, message.type, "reasoning") or std.mem.eql(u8, message.type, "thought"))) {
            const span = if (message.type[0] == 'r') message.encrypted_content else message.signature;
            skipOpaque(body, &estimator, &cursor, span.start, span.end, &opaque_bytes, message.type[0] == 't');
        } else if (has_replay and std.mem.eql(u8, message.role, "assistant")) {
            for (message.content.parts) |part| {
                const single: OpaqueSpan = if (parsed.value.messages == null) .{} else if (std.mem.eql(u8, part.type, "thinking")) part.signature else if (std.mem.eql(u8, part.type, "redacted_thinking") and part.data != null and part.data.? == .bare) part.data.?.bare else .{};
                const mask: u8 = if (parsed.value.prompt != null and !std.mem.eql(u8, part.type, "reasoning")) part.providerOptions.thought_mask else 0xff;
                for (if (parsed.value.prompt != null) part.providerOptions.spans[0..part.providerOptions.len] else (&single)[0..1], 0..) |span, i| if ((mask & (@as(u8, 1) << @intCast(i))) != 0) skipOpaque(body, &estimator, &cursor, span.start, span.end, &opaque_bytes, if (parsed.value.prompt != null) (part.providerOptions.unique_thought_mask & (@as(u8, 1) << @intCast(i))) != 0 else std.mem.eql(u8, part.type, "thinking"));
            }
            if (parsed.value.messages != null) for (message.reasoning_details orelse &.{}) |d|
                for (if (d.data.start <= d.signature.start) [2]OpaqueSpan{ d.data, d.signature } else .{ d.signature, d.data }) |span| if (span.start == d.signature.start or std.mem.eql(u8, d.type, "reasoning.encrypted")) skipOpaque(body, &estimator, &cursor, span.start, span.end, &opaque_bytes, false);
        }
        // Retained tool images never land in user-message content on
        // input-style bodies: the responses protocol writes them as
        // input_image parts inside function_call_output items, which carry no
        // role. Scan both carriers. Gemini Interactions user turns are
        // role-less user_input items, and its function_result items hold
        // image parts in `result`.
        const parts = if (std.mem.eql(u8, message.role, "user"))
            message.content.parts
        else if (parsed.value.input != null and std.mem.eql(u8, message.type, "user_input"))
            message.content.parts
        else if (parsed.value.input != null and std.mem.eql(u8, message.type, "function_call_output"))
            message.output.parts
        else if (parsed.value.input != null and std.mem.eql(u8, message.type, "function_result"))
            message.result.parts
        else
            continue;
        for (parts) |part| {
            const payload = if (parsed.value.input != null and std.mem.eql(u8, part.type, "input_image"))
                (part.image_url orelse return error.InvalidRequestMeasurement).url
            else if (parsed.value.input != null and std.mem.eql(u8, part.type, "image")) payload: {
                const data = part.data orelse return error.InvalidRequestMeasurement;
                if (data != .bare or data.bare.end < data.bare.start +| 2 or std.mem.findScalar(u8, body[data.bare.start + 1 .. data.bare.end - 1], '\\') != null) return error.InvalidRequestMeasurement;
                break :payload body[data.bare.start + 1 .. data.bare.end - 1];
            } else if (parsed.value.messages != null and std.mem.eql(u8, part.type, "image_url"))
                (part.image_url orelse return error.InvalidRequestMeasurement).url
            else if (parsed.value.prompt != null and std.mem.eql(u8, part.type, "file") and
                std.mem.startsWith(u8, part.mediaType orelse "", "image/"))
            payload: {
                const data = part.data orelse return error.InvalidRequestMeasurement;
                if (data != .wrapped or !std.mem.eql(u8, data.wrapped.type, "data")) return error.InvalidRequestMeasurement;
                break :payload data.wrapped.data orelse return error.InvalidRequestMeasurement;
            } else continue;
            const address = @intFromPtr(payload.ptr);
            if (address < @intFromPtr(body.ptr)) return error.InvalidRequestMeasurement;
            const offset = address - @intFromPtr(body.ptr);
            if (offset < cursor or offset > body.len or payload.len > body.len - offset) return error.InvalidRequestMeasurement;
            skipOpaque(body, &estimator, &cursor, offset, offset + payload.len, null, false);
            var digest = std.hash.Wyhash.init(0);
            for ([_][]const u8{ part.type, part.mediaType orelse part.mime_type orelse "", part.detail orelse "", payload }) |value| {
                identity.update(std.mem.asBytes(&value.len));
                identity.update(value);
                digest.update(std.mem.asBytes(&value.len));
                digest.update(value);
            }
            if (order.len < max_ordered_images) {
                order.digests[order.len] = digest.final();
                order.len += 1;
            } else order_complete = false;
            found_image = true;
        }
    }
    skipOpaque(body, &estimator, &cursor, body.len, body.len, null, false);
    const tokens: usize = @intCast(@min(estimator.estimate(), std.math.maxInt(usize)));
    return .{
        .serialized_bytes = body.len,
        .text_tokens = tokens,
        .image_identity = if (found_image) identity.finalResult() else null,
        .estimated_input_tokens = tokens,
        .images = if (order_complete) order else null,
        .image_order = if (order_complete) order.whole() else null,
        .opaque_bytes = opaque_bytes,
    };
}

pub fn calibrateProviderRequest(
    cost: RequestCost,
    calibration: RequestTokenCalibration,
) RequestCost {
    if (!calibration.applies(cost)) return cost;
    const calibrated_tokens = if (calibration.ratio_only) scaleClamped(cost.text_tokens, calibration) else if (cost.image_identity != null or (cost.opaque_bytes orelse 0) != 0)
        if (cost.text_tokens >= calibration.request.text_tokens)
            calibration.exact_input_tokens +| if (cost.image_identity == null) scaleClamped(cost.text_tokens - calibration.request.text_tokens, calibration) else cost.text_tokens - calibration.request.text_tokens
        else
            calibration.exact_input_tokens -| if (cost.image_identity == null) scaleClamped(calibration.request.text_tokens - cost.text_tokens, calibration) else calibration.request.text_tokens - cost.text_tokens
    else
        multiplyDivideCeilSaturating(cost.serialized_bytes, calibration.exact_input_tokens, calibration.request.serialized_bytes);
    var result = cost;
    // Provider usage wins in both directions. The text estimate is no floor:
    // opaque payloads (encrypted reasoning and images) are excluded from it.
    result.estimated_input_tokens = @max(1, calibrated_tokens);
    return result;
}

fn scaleClamped(v: usize, c: RequestTokenCalibration) usize {
    const n: u128, const d: u128 = .{ c.exact_input_tokens, c.request.text_tokens };
    return if (n == 0 or d == 0) v else std.math.cast(usize, if (n * 2 < d) (@as(u128, v) + 1) / 2 else if (n > d * 2) @as(u128, v) * 2 else (@as(u128, v) * n + d - 1) / d) orelse std.math.maxInt(usize);
}

fn multiplyDivideCeilSaturating(
    value: usize,
    numerator: usize,
    denominator: usize,
) usize {
    std.debug.assert(denominator != 0);
    const whole = std.math.mul(
        usize,
        value / denominator,
        numerator,
    ) catch return std.math.maxInt(usize);
    const remainder_product = std.math.mul(
        usize,
        value % denominator,
        numerator,
    ) catch return std.math.maxInt(usize);
    const partial = remainder_product / denominator +
        @intFromBool(remainder_product % denominator != 0);
    return std.math.add(usize, whole, partial) catch std.math.maxInt(usize);
}

pub const ProviderPrompt = struct {
    instructions: std.ArrayList(ChatMessage),
    messages: std.ArrayList(ChatMessage),

    pub fn deinit(self: *ProviderPrompt, alloc: Allocator) void {
        self.instructions.deinit(alloc);
        self.messages.deinit(alloc);
        self.* = undefined;
    }
};

pub fn buildProviderPrompt(
    alloc: Allocator,
    stable_prefix: []const ChatMessage,
    ephemeral_overlay: []const ChatMessage,
    durable_history: []const ChatMessage,
    current_user_message: ChatMessage,
    within_turn_suffix: []const ChatMessage,
) !ProviderPrompt {
    var instructions: std.ArrayList(ChatMessage) = .empty;
    errdefer instructions.deinit(alloc);
    var messages: std.ArrayList(ChatMessage) = .empty;
    errdefer messages.deinit(alloc);

    try instructions.appendSlice(alloc, stable_prefix);
    try instructions.appendSlice(alloc, ephemeral_overlay);
    try messages.appendSlice(alloc, durable_history);
    try messages.append(alloc, current_user_message);
    try messages.appendSlice(alloc, within_turn_suffix);
    return .{
        .instructions = instructions,
        .messages = messages,
    };
}

test "buildProviderPrompt separates instructions from chronological messages" {
    const alloc = std.testing.allocator;
    const stable_prefix = [_]ChatMessage{
        .{ .role = .system, .content = "stable system prompt" },
        .{ .role = .system, .content = "stable project context" },
    };
    const overlay = [_]ChatMessage{
        .{ .role = .system, .content = "volatile runtime overlay" },
    };
    const history = [_]ChatMessage{
        .{ .role = .user, .content = "history user prompt" },
        .{ .role = .assistant, .content = "history assistant answer" },
    };
    const current = ChatMessage{ .role = .user, .content = "current user prompt" };
    const suffix = [_]ChatMessage{
        .{ .role = .assistant, .content = "within turn assistant" },
    };

    var prompt = try buildProviderPrompt(alloc, &stable_prefix, &overlay, &history, current, &suffix);
    defer prompt.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), prompt.instructions.items.len);
    try std.testing.expectEqual(@as(usize, 4), prompt.messages.items.len);
    try std.testing.expectEqualStrings("stable system prompt", prompt.instructions.items[0].content.?);
    try std.testing.expectEqualStrings("stable project context", prompt.instructions.items[1].content.?);
    try std.testing.expectEqualStrings("volatile runtime overlay", prompt.instructions.items[2].content.?);
    try std.testing.expectEqualStrings("history user prompt", prompt.messages.items[0].content.?);
    try std.testing.expectEqualStrings("history assistant answer", prompt.messages.items[1].content.?);
    try std.testing.expectEqualStrings("current user prompt", prompt.messages.items[2].content.?);
    try std.testing.expectEqualStrings("within turn assistant", prompt.messages.items[3].content.?);
}

test "buildProviderPrompt keeps compacted session context out of instructions" {
    const session_runtime = @import("../../session/session.zig");
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var calls = [_]types.ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/portable.zig\"}",
    }};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("portable contents"),
        .output_bytes = 17,
        .stored_output_bytes = 17,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Reading the file."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var files = [_]types.FileEvidence{.{
        .path = @constCast("src/portable.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
        .model_view_covers_full_file = true,
    }};
    const history = [_]types.HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("LEADING_SUMMARY_ONLY"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect portable history") },
            .assistant = @constCast("inspection complete"),
            .execution = .{ .tool_steps = steps[0..], .files = files[0..] },
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("LATE_SUMMARY_ONLY"),
            .removed_turn_count = 1,
            .compaction_count = 2,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("run portable server") },
            .assistant = @constCast("server history is inert"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("stop portable work") },
            .assistant = @constCast("partial portable work"),
        } },
    };

    var projected_history: std.ArrayList(ChatMessage) = .empty;
    defer projected_history.deinit(arena);
    try session_runtime.appendHistoryChatMessages(arena, &projected_history, &history);

    const stable_prefix = [_]ChatMessage{
        .{ .role = .system, .content = "stable system prompt" },
        .{ .role = .system, .content = "stable project context" },
    };
    const overlay = [_]ChatMessage{.{ .role = .system, .content = "ephemeral overlay" }};
    const current = ChatMessage{ .role = .user, .content = "current portable prompt" };
    const suffix = [_]ChatMessage{.{ .role = .assistant, .content = "within-turn suffix" }};
    var prompt = try buildProviderPrompt(
        arena,
        &stable_prefix,
        &overlay,
        projected_history.items,
        current,
        &suffix,
    );
    defer prompt.deinit(arena);

    var leading_summary_count: usize = 0;
    var late_summary_count: usize = 0;
    var interruption_count: usize = 0;
    for (prompt.instructions.items) |entry| try std.testing.expectEqual(types.ChatRole.system, entry.role);
    for (prompt.messages.items) |entry| {
        try std.testing.expect(entry.role != .system);
        const content = entry.content orelse continue;
        if (std.mem.find(u8, content, "LEADING_SUMMARY_ONLY") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            leading_summary_count += 1;
        }
        if (std.mem.find(u8, content, "LATE_SUMMARY_ONLY") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            late_summary_count += 1;
        }
        // A saved turn's file list never joins the prompt: the turn never
        // sent it, and its tool calls and results already name the files.
        try std.testing.expect(std.mem.find(u8, content, "src/portable.zig") == null);
        if (std.mem.find(u8, content, "<turn_aborted>") != null) {
            try std.testing.expectEqual(types.ChatRole.user, entry.role);
            interruption_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), leading_summary_count);
    try std.testing.expectEqual(@as(usize, 1), late_summary_count);
    try std.testing.expectEqual(@as(usize, 1), interruption_count);
    try std.testing.expectEqualStrings("current portable prompt", prompt.messages.items[prompt.messages.items.len - 2].content.?);
    try std.testing.expectEqualStrings("within-turn suffix", prompt.messages.items[prompt.messages.items.len - 1].content.?);
}

test "provider request measurement includes serialized structure" {
    const compact = try measureProviderRequest(std.testing.allocator, "{\"prompt\":[{\"role\":\"user\",\"content\":\"same\"}]}", measurement_test_request(false));
    const fragmented = try measureProviderRequest(
        std.testing.allocator,
        "{\"prompt\":[{\"role\":\"user\",\"content\":\"s\"},{\"role\":\"user\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"m\"},{\"role\":\"user\",\"content\":\"e\"}]}",
        measurement_test_request(false),
    );
    try std.testing.expect(fragmented.serialized_bytes > compact.serialized_bytes);
    try std.testing.expect(fragmented.estimated_input_tokens > compact.estimated_input_tokens);
}

test "provider request image accounting excludes encoded payload length" {
    const Case = struct { prefix: []const u8, suffix: []const u8 };
    const cases = [_]Case{
        .{ .prefix = "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,", .suffix = "\"}]}]}" },
        .{ .prefix = "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"", .suffix = "\"}}]}]}" },
    };
    inline for (cases) |case| {
        const small = try measureProviderRequest(std.testing.allocator, case.prefix ++ "AAAA" ++ case.suffix, measurement_test_request(true));
        const large = try measureProviderRequest(std.testing.allocator, case.prefix ++ text_utils.repeat("AAAA", 1000) ++ case.suffix, measurement_test_request(true));
        try std.testing.expect(large.serialized_bytes > small.serialized_bytes);
        try std.testing.expectEqual(small.text_tokens, large.text_tokens);
        try std.testing.expectEqual(small.estimated_input_tokens, large.estimated_input_tokens);
        try std.testing.expect(small.image_identity != null);
        try std.testing.expect(!std.meta.eql(small.image_identity, large.image_identity));
    }
}

test "provider request measurement learns the prior exact token density" {
    const current = RequestCost{
        .serialized_bytes = 1_456_988,
        .text_tokens = 365_113,
        .estimated_input_tokens = 365_113,
    };
    const calibrated = calibrateProviderRequest(current, .{
        .request = .{ .serialized_bytes = 767_736, .text_tokens = 192_000, .estimated_input_tokens = 192_000 },
        .exact_input_tokens = 398_710,
    });

    try std.testing.expect(calibrated.estimated_input_tokens > 695_142);
    try std.testing.expect(calibrated.estimated_input_tokens >= current.estimated_input_tokens);
}

test "provider usage corrects a serialized estimate downward" {
    const cost = RequestCost{ .serialized_bytes = 34_210, .text_tokens = 8_892, .estimated_input_tokens = 8_892 };
    const calibrated = calibrateProviderRequest(cost, .{ .request = cost, .exact_input_tokens = 6_030 });
    try std.testing.expectEqual(@as(usize, 6_030), calibrated.estimated_input_tokens);
    try std.testing.expectEqual(cost.text_tokens, calibrated.text_tokens);
}

fn measurement_test_request(with_images: bool) stream_provider.RequestData {
    return .{
        .model = "fixture/model",
        .messages = if (with_images) &.{.{
            .role = .user,
            .images = &.{.{ .path = @constCast("fixture.png"), .media_type = @constCast("image/png") }},
        }} else &.{},
        .tool_choice = .none,
        .provider_options = .{},
    };
}

test "provider request image accounting preserves text and tool payloads" {
    const body =
        \\{"input":[{"role":"user","content":[{"type":"input_text","text":"data:image/png;base64,AAAA"},{"image_url":"data:image/png;base64,BBBB","type":"input_image"}]},{"type":"function_call","arguments":"{\"image_url\":\"AAAA\"}"},{"type":"function_call_output","output":"data:image/png;base64,AAAA"}]}
    ;
    const measured = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
    const without_image_payload =
        \\{"input":[{"role":"user","content":[{"type":"input_text","text":"data:image/png;base64,AAAA"},{"image_url":"","type":"input_image"}]},{"type":"function_call","arguments":"{\"image_url\":\"AAAA\"}"},{"type":"function_call_output","output":"data:image/png;base64,AAAA"}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);

    const file_text = "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"text/plain\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}]}]}";
    const non_image = try measureProviderRequest(std.testing.allocator, file_text, measurement_test_request(true));
    try std.testing.expectEqual(textTokens(file_text), non_image.text_tokens);
    try std.testing.expectEqual(@as(?[32]u8, null), non_image.image_identity);
}

test "provider request measurement prices retained tool images as image input" {
    const body =
        \\{"prompt":[{"role":"tool","content":[{"type":"tool-result","toolCallId":"call_1","output":{"type":"content","value":[{"type":"text","text":"capture"}]}}]},{"role":"user","content":[{"type":"text","text":"Attached image(s) from the tool result."},{"type":"file","mediaType":"image/png","data":{"type":"data","data":"AAAABBBBCCCCDDDD"}}]}]}
    ;
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .content = "capture",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }},
        },
    }};
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expect(measured.image_identity != null);
    const without_image_payload =
        \\{"prompt":[{"role":"tool","content":[{"type":"tool-result","toolCallId":"call_1","output":{"type":"content","value":[{"type":"text","text":"capture"}]}}]},{"role":"user","content":[{"type":"text","text":"Attached image(s) from the tool result."},{"type":"file","mediaType":"image/png","data":{"type":"data","data":""}}]}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);

    // Tool images must not be priced as text: their encoded payload inflates
    // the estimate by roughly bytes/4 phantom tokens.
    const text_only = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(false));
    try std.testing.expect(text_only.estimated_input_tokens > measured.estimated_input_tokens);
}

test "provider request measurement excludes responses-protocol tool image payloads" {
    // The responses protocol writes retained tool images as input_image parts
    // inside function_call_output items, which carry no role.
    const body =
        \\{"input":[{"type":"function_call_output","call_id":"call_1","output":[{"type":"input_text","text":"capture"},{"type":"input_image","image_url":"data:image/png;base64,AAAABBBBCCCCDDDD"}]},{"role":"user","content":[{"type":"input_text","text":"next"}]}]}
    ;
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .content = "capture",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }},
        },
    }};
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expect(measured.image_identity != null);
    const without_image_payload =
        \\{"input":[{"type":"function_call_output","call_id":"call_1","output":[{"type":"input_text","text":"capture"},{"type":"input_image","image_url":""}]},{"role":"user","content":[{"type":"input_text","text":"next"}]}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);
}

test "provider request measurement reads images in a Gemini function result as images, and its text as text" {
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .content = "capture",
        .tool_result_memory = .{ .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }} },
    }};
    const body =
        \\{"input":[{"type":"function_result","call_id":"call_1","result":[{"type":"text","text":"capture"},{"type":"image","mime_type":"image/png","data":"AAAABBBBCCCCDDDD"}]},{"type":"function_result","call_id":"call_2","result":{"content":"plain"}}]}
    ;
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expect(measured.image_identity != null);
    try std.testing.expectEqual(body.len, measured.serialized_bytes);
    const without_payload =
        \\{"input":[{"type":"function_result","call_id":"call_1","result":[{"type":"text","text":"capture"},{"type":"image","mime_type":"image/png","data":""}]},{"type":"function_result","call_id":"call_2","result":{"content":"plain"}}]}
    ;
    try std.testing.expectEqual(textTokens(without_payload), measured.text_tokens);
}

test "provider request measurement excludes chat-completions image payloads" {
    // Chat-completions bodies carry user images, including retained tool
    // images, as image_url parts with data URLs.
    const body =
        \\{"model":"fixture/model","messages":[{"role":"tool","tool_call_id":"call_1","content":"capture"},{"role":"user","content":[{"type":"text","text":"The tool \"read_file\" returned 1 image(s)."},{"type":"image_url","image_url":{"url":"data:image/png;base64,AAAABBBBCCCCDDDD"}}]}]}
    ;
    var request = measurement_test_request(false);
    request.messages = &.{.{
        .role = .tool,
        .content = "capture",
        .tool_result_memory = .{
            .tool_images = &.{.{ .data = @constCast("AAAABBBBCCCCDDDD"), .mime_type = @constCast("image/png") }},
        },
    }};
    const measured = try measureProviderRequest(std.testing.allocator, body, request);
    try std.testing.expect(measured.image_identity != null);
    const without_image_payload =
        \\{"model":"fixture/model","messages":[{"role":"tool","tool_call_id":"call_1","content":"capture"},{"role":"user","content":[{"type":"text","text":"The tool \"read_file\" returned 1 image(s)."},{"type":"image_url","image_url":{"url":""}}]}]}
    ;
    try std.testing.expectEqual(textTokens(without_image_payload), measured.text_tokens);
}

test "provider request measurement degrades to text estimate on unknown envelopes" {
    const body =
        \\{"model":"fixture/model","contents":[{"role":"user","parts":[{"inline_data":{"data":"AAAA"}}]}]}
    ;
    const measured = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
    try std.testing.expectEqual(textTokens(body), measured.estimated_input_tokens);
    try std.testing.expectEqual(@as(?[32]u8, null), measured.image_identity);
}

test "provider request measurement excludes gemini interactions image payloads" {
    const gemini_interactions = @import("../../../gateway/gemini_interactions_protocol.zig");
    const image_attachments = @import("../../images/image_attachments.zig");
    const io_mod = @import("../../shared/io.zig");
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
    const path = try io_mod.dirRealpathAlloc(arena, tmp.dir, "pixel.png");
    var attachment: types.ImageAttachment = .{ .id = 1, .path = path, .media_type = try arena.dupe(u8, "image/png") };
    try image_attachments.captureImageSnapshot(arena, &attachment, std.Io.Dir.path.dirname(path).?);

    const request: stream_provider.RequestData = .{
        .model = "gemini-4-neon",
        .messages = &.{.{ .role = .user, .content = "whats this ?", .images = &.{attachment} }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const body = try gemini_interactions.build_request(alloc, request, .{ .provider = .google });
    defer alloc.free(body);
    const measured = try measureProviderRequest(alloc, body, request);
    try std.testing.expect(measured.image_identity != null);
    const payload_at = std.mem.find(u8, body, png_b64).?;
    const without_payload = try std.mem.concat(alloc, u8, &.{ body[0..payload_at], body[payload_at + png_b64.len ..] });
    defer alloc.free(without_payload);
    try std.testing.expectEqual(textTokens(without_payload), measured.text_tokens);
}

test "provider request image calibration uses exact usage plus text growth without compounding" {
    const first = RequestCost{ .serialized_bytes = 4_000_000, .text_tokens = 100, .image_identity = @as([32]u8, @splat(1)), .estimated_input_tokens = 100 };
    var next = first;
    next.text_tokens = 150;
    next.estimated_input_tokens = 150;
    next.serialized_bytes += 200;
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 });
    try std.testing.expectEqual(@as(usize, 1050), calibrated.estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 150), calibrated.text_tokens);
    var third = next;
    third.text_tokens = 200;
    third.estimated_input_tokens = 200;
    const repeated = calibrateProviderRequest(third, .{ .request = calibrated, .exact_input_tokens = 1050 });
    try std.testing.expectEqual(@as(usize, 1100), repeated.estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 1000), calibrateProviderRequest(first, .{ .request = calibrated, .exact_input_tokens = 1050 }).estimated_input_tokens);

    next.image_identity = @as([32]u8, @splat(2));
    try std.testing.expectEqual(next, calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 }));
    next.image_identity = null;
    try std.testing.expectEqual(next, calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 1000 }));
    try std.testing.expectEqual(first, calibrateProviderRequest(first, .{ .request = next, .exact_input_tokens = 1000 }));
    try std.testing.expectEqual(first, calibrateProviderRequest(first, .{ .request = first, .exact_input_tokens = 0 }));
    // Usage below the text removed since that request still floors at one token.
    try std.testing.expectEqual(@as(usize, 1), calibrateProviderRequest(calibrated, .{ .request = third, .exact_input_tokens = 1 }).estimated_input_tokens);
    try std.testing.expectEqual(std.math.maxInt(usize), calibrateProviderRequest(calibrated, .{ .request = first, .exact_input_tokens = std.math.maxInt(usize) }).estimated_input_tokens);
}

/// A Gateway prompt body with one user image and one assistant reasoning part
/// carrying `cipher_bytes` of encrypted content, then `extra_text` bytes of
/// ordinary text. The caller frees it.
fn encryptedReasoningBody(alloc: Allocator, cipher_bytes: usize, extra_text: usize) ![]u8 {
    const cipher = try alloc.alloc(u8, cipher_bytes);
    defer alloc.free(cipher);
    @memset(cipher, 'Q');
    const text = try alloc.alloc(u8, extra_text);
    defer alloc.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 6 == 5) ' ' else 'w';
    return alloc.print(
        "{{\"prompt\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"look\"}},{{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{{\"type\":\"data\",\"data\":\"AAAA\"}}}}]}},{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}}}}}},{{\"type\":\"text\",\"text\":\"{s}\"}}]}}]}}",
        .{ cipher, text },
    );
}

test "an image request keeps provider usage below its text estimate" {
    // When fx estimates over 100,000 text tokens where the provider counted
    // 5,000, the next request keeps the same image and adds text: the estimate
    // follows the provider plus that growth, never clamping up to the text count.
    const alloc = std.testing.allocator;
    const first_body = try encryptedReasoningBody(alloc, 0, 400_000);
    defer alloc.free(first_body);
    const next_body = try encryptedReasoningBody(alloc, 0, 406_000);
    defer alloc.free(next_body);
    const first = try measureProviderRequest(alloc, first_body, measurement_test_request(true));
    const next = try measureProviderRequest(alloc, next_body, measurement_test_request(true));
    try std.testing.expect(first.image_identity != null);
    try std.testing.expect(std.meta.eql(first.image_identity, next.image_identity));
    try std.testing.expect(first.text_tokens > 100_000);
    const text_growth = next.text_tokens - first.text_tokens;
    try std.testing.expect(text_growth > 0);
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 5_000 });
    try std.testing.expectEqual(5_000 + text_growth, calibrated.estimated_input_tokens);
    // The request the provider counted estimates at exactly its count.
    try std.testing.expectEqual(@as(usize, 5_000), calibrateProviderRequest(first, .{ .request = first, .exact_input_tokens = 5_000 }).estimated_input_tokens);
}

test "an image request keeps provider usage above its text estimate" {
    // The other side: a provider that counts more than the text estimate,
    // as Anthropic does, keeps its count plus the text growth.
    const image: [32]u8 = @splat(4);
    const previous = RequestCost{ .serialized_bytes = 900_000, .text_tokens = 200_000, .image_identity = image, .estimated_input_tokens = 282_000 };
    var next = previous;
    next.serialized_bytes += 4_000;
    next.text_tokens += 1_000;
    next.estimated_input_tokens = next.text_tokens;
    try std.testing.expectEqual(@as(usize, 283_000), calibrateProviderRequest(next, .{ .request = previous, .exact_input_tokens = 282_000 }).estimated_input_tokens);
}

test "a text-only request follows provider usage by serialized size" {
    // Without images the calibration scales by serialized bytes, so
    // encrypted reasoning counted as text lands near the provider's count.
    const alloc = std.testing.allocator;
    const first_body = try encryptedReasoningBody(alloc, 400_000, 0);
    defer alloc.free(first_body);
    const next_body = try encryptedReasoningBody(alloc, 404_000, 0);
    defer alloc.free(next_body);
    const first = try measureProviderRequest(alloc, first_body, measurement_test_request(false));
    const next = try measureProviderRequest(alloc, next_body, measurement_test_request(false));
    try std.testing.expect(first.text_tokens > 100_000);
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 5_000 });
    try std.testing.expect(calibrated.estimated_input_tokens >= 5_000);
    try std.testing.expect(calibrated.estimated_input_tokens <= 5_100);
}

/// A Gateway prompt body with one user message per image in `images`, each
/// image part carrying that payload, then `text_bytes` of ordinary text.
/// The caller frees it.
fn imageListBody(alloc: Allocator, images: []const []const u8, text_bytes: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"prompt\":[");
    for (images, 0..) |image, index| {
        if (index > 0) try out.writer.writeAll(",");
        try out.writer.print("{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"look {d}\"}},{{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{{\"type\":\"data\",\"data\":\"{s}\"}}}}]}}", .{ index, image });
    }
    if (images.len > 0) try out.writer.writeAll(",");
    try out.writer.writeAll("{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"");
    for (0..text_bytes) |index| try out.writer.writeByte(if (index % 6 == 5) ' ' else 'w');
    try out.writer.writeAll("\"}]}]}");
    return out.toOwnedSlice();
}

fn measureImageList(alloc: Allocator, images: []const []const u8, text_bytes: usize) !RequestCost {
    const body = try imageListBody(alloc, images, text_bytes);
    defer alloc.free(body);
    return measureProviderRequest(alloc, body, measurement_test_request(true));
}

test "an image request that only adds an image keeps the provider anchor" {
    // The provider counted 282,000 tokens for the request with one image,
    // more than fx's text estimate, as Anthropic does. The next request adds
    // a second screenshot and some text: it starts from the provider's count
    // plus the text growth, never from the lower text estimate.
    const alloc = std.testing.allocator;
    const first = try measureImageList(alloc, &.{"AAAA"}, 600_000);
    const next = try measureImageList(alloc, &.{ "AAAA", "BBBB" }, 606_000);
    try std.testing.expect(!std.meta.eql(first.image_identity, next.image_identity));
    const text_growth = next.text_tokens - first.text_tokens;
    try std.testing.expect(text_growth > 0);
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 282_000 });
    try std.testing.expectEqual(282_000 + text_growth, calibrated.estimated_input_tokens);
}

test "a request with an image after a text-only conversation keeps the provider anchor" {
    const alloc = std.testing.allocator;
    const first = try measureImageList(alloc, &.{}, 600_000);
    try std.testing.expectEqual(@as(?[32]u8, null), first.image_identity);
    const next = try measureImageList(alloc, &.{"AAAA"}, 606_000);
    const text_growth = next.text_tokens - first.text_tokens;
    const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 282_000 });
    try std.testing.expectEqual(282_000 + text_growth, calibrated.estimated_input_tokens);
}

test "a request that drops, reorders or replaces an earlier image measures afresh" {
    const alloc = std.testing.allocator;
    const first = try measureImageList(alloc, &.{ "AAAA", "BBBB" }, 600_000);
    const calibration: RequestTokenCalibration = .{ .request = first, .exact_input_tokens = 282_000 };
    inline for (.{
        &[_][]const u8{"BBBB"},
        &[_][]const u8{ "BBBB", "AAAA" },
        &[_][]const u8{ "BBBB", "AAAA", "CCCC" },
        &[_][]const u8{ "AAAA", "CCCC", "DDDD" },
        &[_][]const u8{},
    }) |images| {
        const next = try measureImageList(alloc, images, 606_000);
        try std.testing.expectEqual(next, calibrateProviderRequest(next, calibration));
    }
}

test "a calibration restored from an estimate an older fx saved anchors only the same images" {
    // An older fx saved the identity of all the images, not their order, so
    // after a resume only the same images match.
    const alloc = std.testing.allocator;
    const first = try measureImageList(alloc, &.{"AAAA"}, 600_000);
    var older = estimateOf(first);
    older.image_order = null;
    const restored = costOfEstimate(older).?;
    const same = try measureImageList(alloc, &.{"AAAA"}, 606_000);
    const grown = try measureImageList(alloc, &.{ "AAAA", "BBBB" }, 606_000);
    const calibration: RequestTokenCalibration = .{ .request = restored, .exact_input_tokens = 282_000 };
    try std.testing.expectEqual(282_000 + (same.text_tokens - first.text_tokens), calibrateProviderRequest(same, calibration).estimated_input_tokens);
    try std.testing.expectEqual(grown, calibrateProviderRequest(grown, calibration));
}

test "a calibration restored from a saved estimate keeps the anchor for added images" {
    // After a resume, a request that only adds images starts from the
    // provider's count plus the text growth, as it does live. Dropping,
    // reordering or replacing an earlier image still measures afresh.
    const alloc = std.testing.allocator;
    const first = try measureImageList(alloc, &.{"AAAA"}, 600_000);
    const restored: RequestTokenCalibration = .{ .request = costOfEstimate(estimateOf(first)).?, .exact_input_tokens = 282_000 };
    const grown = try measureImageList(alloc, &.{ "AAAA", "BBBB" }, 606_000);
    try std.testing.expectEqual(282_000 + (grown.text_tokens - first.text_tokens), calibrateProviderRequest(grown, restored).estimated_input_tokens);

    const two = try measureImageList(alloc, &.{ "AAAA", "BBBB" }, 600_000);
    const restored_two: RequestTokenCalibration = .{ .request = costOfEstimate(estimateOf(two)).?, .exact_input_tokens = 282_000 };
    inline for (.{
        &[_][]const u8{"BBBB"},
        &[_][]const u8{ "BBBB", "AAAA" },
        &[_][]const u8{ "BBBB", "AAAA", "CCCC" },
        &[_][]const u8{ "AAAA", "CCCC", "DDDD" },
        &[_][]const u8{},
    }) |images| {
        const next = try measureImageList(alloc, images, 606_000);
        try std.testing.expectEqual(next, calibrateProviderRequest(next, restored_two));
    }

    // A text-only conversation, then a request with its first image.
    const text_only = try measureImageList(alloc, &.{}, 600_000);
    const restored_text: RequestTokenCalibration = .{ .request = costOfEstimate(estimateOf(text_only)).?, .exact_input_tokens = 282_000 };
    const first_image = try measureImageList(alloc, &.{"AAAA"}, 606_000);
    try std.testing.expectEqual(282_000 + (first_image.text_tokens - text_only.text_tokens), calibrateProviderRequest(first_image, restored_text).estimated_input_tokens);

    // An order a damaged or foreign log holds anchors nothing.
    for ([_]types.ImageOrderDigest{
        .{ .count = std.math.maxInt(u64), .digest = first.image_order.?.digest },
        .{ .count = 1, .digest = first.image_order.?.digest +% 1 },
        .{ .count = 0, .digest = first.image_order.?.digest },
    }) |damaged| {
        var estimate = estimateOf(first);
        estimate.image_order = damaged;
        const calibration: RequestTokenCalibration = .{ .request = costOfEstimate(estimate).?, .exact_input_tokens = 282_000 };
        try std.testing.expectEqual(grown, calibrateProviderRequest(grown, calibration));
    }
}

test "the request's fixed part takes no calibration from a request with images" {
    // The fixed part has no images, so a calibration whose request had some
    // leaves it as measured, as before.
    const alloc = std.testing.allocator;
    const conversation = try measureImageList(alloc, &.{"AAAA"}, 600_000);
    const fixed_body = "{\"prompt\":[{\"role\":\"system\",\"content\":\"instructions\"}]}";
    const fixed = try measureProviderRequest(alloc, fixed_body, measurement_test_request(false));
    try std.testing.expectEqual(fixed, calibrateProviderRequest(fixed, .{ .request = conversation, .exact_input_tokens = 282_000 }));
}

test "provider request image accounting borrows large payloads and releases scratch" {
    const alloc = std.testing.allocator;
    const payload = try alloc.alloc(u8, 4 * 1024 * 1024);
    defer alloc.free(payload);
    @memset(payload, 'A');
    const body = try alloc.print("{{\"input\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,{s}\"}}]}}]}}", .{payload});
    defer alloc.free(body);
    var storage: [8192]u8 = undefined;
    var scratch = std.heap.FixedBufferAllocator.init(&storage);
    var tracked = std.testing.FailingAllocator.init(scratch.allocator(), .{});
    const cost = try measureProviderRequest(tracked.allocator(), body, measurement_test_request(true));
    try std.testing.expect(cost.text_tokens < 100);
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
}

test "provider request image identity includes ordering media type and detail" {
    const alloc = std.testing.allocator;
    const first = "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\",\"detail\":\"auto\"}";
    const second = "{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,BBBB\"}";
    const reference = try measureProviderRequest(alloc, "{\"input\":[{\"role\":\"user\",\"content\":[" ++ first ++ "," ++ second ++ "]}]}", measurement_test_request(true));
    inline for (.{
        "{\"input\":[{\"role\":\"user\",\"content\":[" ++ second ++ "," ++ first ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[" ++ first ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\",\"detail\":\"high\"}," ++ second ++ "]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,AAAA\",\"detail\":\"auto\"}," ++ second ++ "]}]}",
    }) |body| {
        const changed = try measureProviderRequest(alloc, body, measurement_test_request(true));
        try std.testing.expect(!std.meta.eql(reference.image_identity, changed.image_identity));
    }
    var no_storage: [0]u8 = .{};
    var scratch = std.heap.FixedBufferAllocator.init(&no_storage);
    const text = try measureProviderRequest(scratch.allocator(), "{\"input\":[]}", measurement_test_request(false));
    try std.testing.expectEqual(textTokens("{\"input\":[]}"), text.text_tokens);
}

test "provider request image accounting handles allocation and malformed input failures" {
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            _ = try measureProviderRequestStrict(alloc, "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,AAAA\"}]}]}", measurement_test_request(true));
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
    for ([_][]const u8{
        "{",
        "{\"input\":[],\"prompt\":[]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\"}]}]}",
        "{\"input\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"escaped\\nimage\"}]}]}",
        // Prompt-shape file parts must carry the nested v4 data object; every
        // other shape is rejected rather than mis-measured.
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":\"AAAA\"}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\"}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"url\",\"url\":\"https://x/y.png\"}}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\"}}]}]}",
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"escaped\\nimage\"}}]}]}",
        // Gemini Interactions image parts must carry the bare base64 string.
        "{\"input\":[{\"type\":\"user_input\",\"content\":[{\"type\":\"image\",\"mime_type\":\"image/png\"}]}]}",
        "{\"input\":[{\"type\":\"user_input\",\"content\":[{\"type\":\"image\",\"mime_type\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}]}]}",
        "{\"input\":[{\"type\":\"user_input\",\"content\":[{\"type\":\"image\",\"mime_type\":\"image/png\",\"data\":\"escaped\\nimage\"}]}]}",
    }) |body| {
        try std.testing.expectError(error.InvalidRequestMeasurement, measureProviderRequestStrict(std.testing.allocator, body, measurement_test_request(true)));
        const fallback = try measureProviderRequest(std.testing.allocator, body, measurement_test_request(true));
        try std.testing.expectEqual(roughCost(body), fallback);
    }
}

test "provider request measurement degrades unreadable replayed reasoning to rough text estimate" {
    const req = OpaqueTest.requestWith(false, true);
    for ([_][]const u8{
        "{\"messages\":[{\"role\":\"assistant\",\"content\":null,\"reasoning_details\":[{\"type\":null,\"data\":\"opaque\"}]}]}",
        "{\"messages\":[{\"role\":\"assistant\",\"content\":\"ok\",\"reasoning_details\":[{\"type\":1,\"data\":\"opaque\"}]}]}",
        "{\"messages\":[{\"role\":\"assistant\",\"content\":\"ok\",\"reasoning_details\":[{\"type\":true,\"data\":\"opaque\"}]}]}",
        "{\"messages\":[{\"role\":\"assistant\",\"content\":\"ok\",\"reasoning_details\":[{\"type\":{},\"data\":\"opaque\"}]}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"role\":null,\"encrypted_content\":\"opaque\"}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"content\":[{\"type\":null,\"text\":\"x\"}],\"encrypted_content\":\"opaque\"}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"content\":[{\"type\":\"reasoning_text\",\"data\":[1,2,3]}],\"encrypted_content\":\"opaque\"}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"content\":[{\"type\":\"reasoning_text\",\"image_url\":{}}],\"encrypted_content\":\"opaque\"}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"reasoning_details\":\"abc\",\"encrypted_content\":\"opaque\"}]}",
        "{\"input\":[{\"type\":\"reasoning\",\"output\":[\"x\"],\"encrypted_content\":\"opaque\"}]}",
        "{\"messages\":[{\"role\":\"assistant\",\"content\":\"ok\",\"reasoning_details\":[null]}]}",
        "{\"input\":[{\"type\":null,\"encrypted_content\":\"opaque\"}]}",
    }) |body| {
        try std.testing.expectError(error.InvalidRequestMeasurement, measureProviderRequestStrict(std.testing.allocator, body, req));
        const cost = try measureProviderRequest(std.testing.allocator, body, req);
        try std.testing.expectEqual(roughCost(body), cost);
        try std.testing.expectEqual(@as(?usize, null), cost.opaque_bytes);
    }
    // Fallback costs (opaque_bytes == null) must never apply or accept calibration.
    const fb = roughCost("{\"input\":[{\"type\":null}]}");
    const normal = try measureProviderRequestStrict(std.testing.allocator, "{\"input\":[{\"role\":\"user\",\"content\":\"hi\"}]}", measurement_test_request(false));
    const opaque_cost = try measureProviderRequestStrict(std.testing.allocator, "{\"input\":[{\"type\":\"reasoning\",\"encrypted_content\":\"opaque1234\"}]}", req);
    for ([_]bool{ false, true }) |ratio_only| {
        for ([_][2]RequestCost{ .{ normal, fb }, .{ fb, normal }, .{ fb, fb }, .{ opaque_cost, fb }, .{ fb, opaque_cost } }) |pair| {
            const cal: RequestTokenCalibration = .{ .request = pair[0], .exact_input_tokens = 1_500, .ratio_only = ratio_only };
            try std.testing.expect(!cal.applies(pair[1]));
            try std.testing.expectEqual(pair[1].estimated_input_tokens, calibrateProviderRequest(pair[1], cal).estimated_input_tokens);
        }
    }
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            const body = "{\"input\":[{\"type\":\"reasoning\",\"role\":null,\"encrypted_content\":\"opaque\"}]}";
            const cost = try measureProviderRequest(alloc, body, OpaqueTest.requestWith(false, true));
            try std.testing.expectEqual(roughCost(body), cost);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Probe.run, .{});
}

const OpaqueTest = struct {
    fn requestWith(with_images: bool, with_replay: bool) stream_provider.RequestData {
        const Fixtures = struct {
            const img_msg = [_]ChatMessage{.{
                .role = .user,
                .images = &.{.{ .path = @constCast("fixture.png"), .media_type = @constCast("image/png") }},
            }};
            const replay_msg = [_]ChatMessage{.{
                .role = .assistant,
                .provider_replay = .{ .source = .{ .provider = .gateway, .model = "fixture/model" }, .parts_json = "[]" },
            }};
            const both_msgs = [_]ChatMessage{ img_msg[0], replay_msg[0] };
        };
        return .{
            .model = "fixture/model",
            .messages = if (with_images and with_replay)
                &Fixtures.both_msgs
            else if (with_images)
                &Fixtures.img_msg
            else if (with_replay)
                &Fixtures.replay_msg
            else
                &.{},
            .tool_choice = .none,
            .provider_options = .{},
        };
    }

    fn gatewayOpaqueBody(
        alloc: Allocator,
        images: []const []const u8,
        cipher_chunks: []const usize,
        text_bytes: usize,
    ) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"prompt\":[");
        for (images, 0..) |img, index| {
            if (index > 0) try out.writer.writeByte(',');
            try out.writer.print("{{\"role\":\"user\",\"content\":[{{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{{\"type\":\"data\",\"data\":\"{s}\"}}}}]}}", .{img});
        }
        if (images.len > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"");
        try out.writer.splatByteAll('x', text_bytes);
        try out.writer.writeAll("\"}]}");
        for (cipher_chunks) |chunk_len| {
            try out.writer.writeAll(",{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"");
            try out.writer.splatByteAll('Q', chunk_len);
            try out.writer.writeAll("\"}}},{\"type\":\"text\",\"text\":\"ok\"}]}");
        }
        try out.writer.writeAll("]}");
        return out.toOwnedSlice();
    }
};

test "opaque reasoning: observed regressions stay calibrated without spike" {
    const alloc = std.testing.allocator;
    inline for (.{ false, true }) |with_images| {
        const imgs: []const []const u8 = if (with_images) &.{"AAAA"} else &.{};

        // Regression 1: 31,317 vs 13,057 (2.40x).
        // Step 1 has ~13,000 text tokens (52,000 B, no replay, exact = 13,000).
        // Step 2 adds 73,000 B reasoningEncryptedContent + 228 B visible text.
        {
            const step1_body = try OpaqueTest.gatewayOpaqueBody(alloc, imgs, &.{}, 52_000);
            defer alloc.free(step1_body);
            const step2_body = try OpaqueTest.gatewayOpaqueBody(alloc, imgs, &.{73_000}, 52_228);
            defer alloc.free(step2_body);
            const step1 = try measureProviderRequest(alloc, step1_body, OpaqueTest.requestWith(with_images, false));
            const step2 = try measureProviderRequest(alloc, step2_body, OpaqueTest.requestWith(with_images, true));
            try std.testing.expectEqual(step2_body.len, step2.serialized_bytes);
            if (step2.text_tokens >= 14_000) {
                std.debug.print("reg1 with_images={} step2.text_tokens={d} (expected < 14000)\n", .{ with_images, step2.text_tokens });
            }
            try std.testing.expect(step2.text_tokens < 14_000);
            const delta_text = step2.text_tokens - step1.text_tokens;
            const calibrated = calibrateProviderRequest(step2, .{ .request = step1, .exact_input_tokens = 13_000 });
            if (calibrated.estimated_input_tokens < 13_000 or calibrated.estimated_input_tokens > 13_300) {
                std.debug.print("reg1 with_images={} calibrated={d} delta={d} (expected [13000, 13300])\n", .{ with_images, calibrated.estimated_input_tokens, delta_text });
            }
            try std.testing.expectEqual(13_000 + delta_text, calibrated.estimated_input_tokens);
            try std.testing.expect(calibrated.estimated_input_tokens >= 13_000);
            try std.testing.expect(calibrated.estimated_input_tokens <= 13_300);
        }

        // Regression 2: 44,799 vs 31,316 (+43.1%).
        // Step 1 has ~31,000 text tokens (124,000 B, exact = 31,000).
        // Step 2 adds ~54,000 B reasoningEncryptedContent + small visible text.
        {
            const step1_body = try OpaqueTest.gatewayOpaqueBody(alloc, imgs, &.{}, 124_000);
            defer alloc.free(step1_body);
            const step2_body = try OpaqueTest.gatewayOpaqueBody(alloc, imgs, &.{54_000}, 124_240);
            defer alloc.free(step2_body);
            const step1 = try measureProviderRequest(alloc, step1_body, OpaqueTest.requestWith(with_images, false));
            const step2 = try measureProviderRequest(alloc, step2_body, OpaqueTest.requestWith(with_images, true));
            try std.testing.expectEqual(step2_body.len, step2.serialized_bytes);
            const calibrated = calibrateProviderRequest(step2, .{ .request = step1, .exact_input_tokens = 31_000 });
            if (calibrated.estimated_input_tokens < 31_000 or calibrated.estimated_input_tokens > 31_600) {
                std.debug.print("reg2 with_images={} calibrated={d} (expected [31000, 31600])\n", .{ with_images, calibrated.estimated_input_tokens });
            }
            try std.testing.expect(calibrated.estimated_input_tokens >= 31_000);
            try std.testing.expect(calibrated.estimated_input_tokens <= 31_600);
        }
    }
}

test "opaque reasoning: all five wire shapes exclude opaque payloads and keep visible text" {
    const alloc = std.testing.allocator;
    const req = OpaqueTest.requestWith(false, true);
    const opaque_len: usize = 80_000;
    const visible_len: usize = 80_000;
    const blob = try alloc.alloc(u8, opaque_len);
    defer alloc.free(blob);
    @memset(blob, 'Q');
    const blob_b = try alloc.alloc(u8, opaque_len);
    defer alloc.free(blob_b);
    @memset(blob_b, 'R');
    const plain = try alloc.alloc(u8, visible_len);
    defer alloc.free(plain);
    @memset(plain, 'p');

    const Case = struct {
        name: []const u8,
        body: []u8,
        stripped: []u8,
        extra_tokens: usize = 0,
        opaque_bytes: ?usize = null,
    };
    const sig_tokens = (opaque_len - 1) / 5 + 1;
    const cases = [_]Case{
        .{
            .name = "gateway openai.reasoningEncryptedContent",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}}}}}}]}}]}}", .{ plain, blob }),
            .stripped = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"\"}}}}}}]}}]}}", .{plain}),
        },
        .{
            .name = "gateway anthropic.signature and redactedData",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"anthropic\":{{\"signature\":\"{s}\"}}}}}},{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"anthropic\":{{\"redactedData\":\"{s}\"}}}}}}]}}]}}", .{ plain, blob, blob }),
            .stripped = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"anthropic\":{{\"signature\":\"\"}}}}}},{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"anthropic\":{{\"redactedData\":\"\"}}}}}}]}}]}}", .{plain}),
            .extra_tokens = sig_tokens,
        },
        .{
            .name = "gateway google and vertex thoughtSignature on reasoning/text/tool-call",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}},{{\"type\":\"text\",\"text\":\"{s}\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}},{{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"t\",\"input\":{{}},\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}},{{\"type\":\"text\",\"text\":\"x\",\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}},{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{ blob, plain, blob, blob, blob, blob }),
            .stripped = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"\"}}}}}},{{\"type\":\"text\",\"text\":\"{s}\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"\"}}}}}},{{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"t\",\"input\":{{}},\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"\"}}}}}},{{\"type\":\"text\",\"text\":\"x\",\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"\"}}}}}},{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"vertex\":{{\"thoughtSignature\":\"\"}}}}}}]}}]}}", .{plain}),
            .extra_tokens = 5 * sig_tokens,
        },
        .{
            .name = "gateway duplicate googleVertex and vertex thoughtSignature priced once",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool-call\",\"toolCallId\":\"c2\",\"toolName\":\"t\",\"input\":{{}},\"providerOptions\":{{\"googleVertex\":{{\"thoughtSignature\":\"{s}\"}},\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{ blob, blob }),
            .stripped = try alloc.dupe(u8, "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"tool-call\",\"toolCallId\":\"c2\",\"toolName\":\"t\",\"input\":{},\"providerOptions\":{\"googleVertex\":{\"thoughtSignature\":\"\"},\"vertex\":{\"thoughtSignature\":\"\"}}}]}]}"),
            .extra_tokens = sig_tokens,
            .opaque_bytes = 2 * opaque_len,
        },
        .{
            .name = "gateway distinct googleVertex and vertex thoughtSignature in same part",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"tool-call\",\"toolCallId\":\"c3\",\"toolName\":\"t\",\"input\":{{}},\"providerOptions\":{{\"googleVertex\":{{\"thoughtSignature\":\"{s}\"}},\"vertex\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{ blob, blob_b }),
            .stripped = try alloc.dupe(u8, "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"tool-call\",\"toolCallId\":\"c3\",\"toolName\":\"t\",\"input\":{},\"providerOptions\":{\"googleVertex\":{\"thoughtSignature\":\"\"},\"vertex\":{\"thoughtSignature\":\"\"}}}]}]}"),
            .extra_tokens = 2 * sig_tokens,
        },
        .{
            .name = "gateway distinct thoughtSignature in two parts",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}},{{\"type\":\"text\",\"text\":\"x\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{ blob, blob_b }),
            .stripped = try alloc.dupe(u8, "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"google\":{\"thoughtSignature\":\"\"}}},{\"type\":\"text\",\"text\":\"x\",\"providerOptions\":{\"google\":{\"thoughtSignature\":\"\"}}}]}]}"),
            .extra_tokens = 2 * sig_tokens,
        },
        .{
            .name = "gateway thoughtSignature matching openai cipher in same part stays priced",
            .body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}},\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{ blob, blob }),
            .stripped = try alloc.dupe(u8, "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"\"},\"google\":{\"thoughtSignature\":\"\"}}}]}]}"),
            .extra_tokens = sig_tokens,
        },
        .{
            .name = "responses input reasoning encrypted_content keeps summary",
            .body = try alloc.print("{{\"input\":[{{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[{{\"type\":\"summary_text\",\"text\":\"{s}\"}}],\"encrypted_content\":\"{s}\"}}]}}", .{ plain, blob }),
            .stripped = try alloc.print("{{\"input\":[{{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[{{\"type\":\"summary_text\",\"text\":\"{s}\"}}],\"encrypted_content\":\"\"}}]}}", .{plain}),
        },
        .{
            .name = "gemini interactions input thought signature keeps summary",
            .body = try alloc.print("{{\"input\":[{{\"type\":\"thought\",\"signature\":\"{s}\",\"summary\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}]}}", .{ blob, plain }),
            .stripped = try alloc.print("{{\"input\":[{{\"type\":\"thought\",\"signature\":\"\",\"summary\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}]}}", .{plain}),
            .extra_tokens = sig_tokens,
        },
        .{
            .name = "gemini interactions input placeholder thought signature stays zero",
            .body = try alloc.dupe(u8, "{\"input\":[{\"type\":\"thought\",\"signature\":\"skip_thought_signature_validator\"}]}"),
            .stripped = try alloc.dupe(u8, "{\"input\":[{\"type\":\"thought\",\"signature\":\"\"}]}"),
            .extra_tokens = 0,
            .opaque_bytes = "skip_thought_signature_validator".len,
        },
        .{
            .name = "anthropic messages thinking signature and redacted_thinking data keep thinking",
            .body = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"thinking\",\"thinking\":\"{s}\",\"signature\":\"{s}\"}},{{\"type\":\"redacted_thinking\",\"data\":\"{s}\"}}]}}]}}", .{ plain, blob, blob }),
            .stripped = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"thinking\",\"thinking\":\"{s}\",\"signature\":\"\"}},{{\"type\":\"redacted_thinking\",\"data\":\"\"}}]}}]}}", .{plain}),
            .extra_tokens = sig_tokens,
        },
        .{
            .name = "chat completions reasoning_details encrypted data/signature and reversed key order",
            .body = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"{s}\",\"reasoning_details\":[{{\"type\":\"reasoning.encrypted\",\"data\":\"{s}\",\"signature\":\"{s}\"}},{{\"signature\":\"{s}\",\"data\":\"{s}\",\"type\":\"reasoning.encrypted\"}},{{\"type\":\"reasoning.text\",\"text\":\"{s}\"}}]}}]}}", .{ plain[0..40_000], blob, blob, blob, blob, plain[0..40_000] }),
            .stripped = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"{s}\",\"reasoning_details\":[{{\"type\":\"reasoning.encrypted\",\"data\":\"\",\"signature\":\"\"}},{{\"signature\":\"\",\"data\":\"\",\"type\":\"reasoning.encrypted\"}},{{\"type\":\"reasoning.text\",\"text\":\"{s}\"}}]}}]}}", .{ plain[0..40_000], plain[0..40_000] }),
        },
    };
    defer for (cases) |c| {
        alloc.free(c.body);
        alloc.free(c.stripped);
    };

    for (cases) |c| {
        const measured = try measureProviderRequest(alloc, c.body, req);
        const expected = textTokens(c.stripped) + c.extra_tokens;
        try std.testing.expectEqual(c.body.len, measured.serialized_bytes);
        if (measured.text_tokens != expected) {
            std.debug.print("wire shape '{s}': got text_tokens={d}, expected={d}\n", .{ c.name, measured.text_tokens, expected });
        }
        try std.testing.expectEqual(expected, measured.text_tokens);
        if (c.opaque_bytes) |ob| try std.testing.expectEqual(@as(?usize, ob), measured.opaque_bytes);
    }

    // Escaped JSON string inside reasoningEncryptedContent and reasoning_details: null
    // must not return error.InvalidRequestMeasurement.
    const escaped_body = "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"abc\\\"def\\\\ghi\\njkl\"}}}]}]}";
    const escaped = try measureProviderRequestStrict(alloc, escaped_body, req);
    try std.testing.expectEqual(escaped_body.len, escaped.serialized_bytes);

    const null_details_body = "{\"messages\":[{\"role\":\"assistant\",\"content\":\"hello\",\"reasoning_details\":null}]}";
    const null_details = try measureProviderRequestStrict(alloc, null_details_body, req);
    try std.testing.expectEqual(null_details_body.len, null_details.serialized_bytes);
    try std.testing.expectEqual(textTokens(null_details_body), null_details.text_tokens);

    // openai.compaction encryptedContent (80 KB) must stay counted.
    const compaction_body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{{\"openai\":{{\"itemId\":\"cmp_1\",\"encryptedContent\":\"{s}\"}}}}}}]}}]}}", .{blob});
    defer alloc.free(compaction_body);
    const compaction = try measureProviderRequestStrict(alloc, compaction_body, req);
    try std.testing.expectEqual(compaction_body.len, compaction.serialized_bytes);
    try std.testing.expect(compaction.text_tokens >= 20_000);
    try std.testing.expectEqual(textTokens(compaction_body), compaction.text_tokens);

    // User message containing literal "reasoningEncryptedContent" (80 KB) must stay counted.
    const user_literal_body = try alloc.print("{{\"prompt\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"{{\\\"reasoningEncryptedContent\\\":\\\"{s}\\\"}}\"}}]}}]}}", .{blob});
    defer alloc.free(user_literal_body);
    const user_literal = try measureProviderRequestStrict(alloc, user_literal_body, req);
    try std.testing.expectEqual(user_literal_body.len, user_literal.serialized_bytes);
    try std.testing.expect(user_literal.text_tokens >= 20_000);
    try std.testing.expectEqual(textTokens(user_literal_body), user_literal.text_tokens);
}

test "opaque reasoning: subsequent plain text growth scales by clamped prior ratio without under-estimation" {
    const alloc = std.testing.allocator;
    const req = OpaqueTest.requestWith(false, true);
    const step1_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{73_000}, 52_000);
    defer alloc.free(step1_body);
    const step2_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{73_000}, 152_000);
    defer alloc.free(step2_body);
    const step1 = try measureProviderRequest(alloc, step1_body, req);
    const step2 = try measureProviderRequest(alloc, step2_body, req);
    const delta_text = step2.text_tokens - step1.text_tokens;
    try std.testing.expectEqual(@as(usize, 25_000), delta_text);
    const cal: RequestTokenCalibration = .{ .request = step1, .exact_input_tokens = 13_057 };
    const expected = 13_057 + scaleClamped(delta_text, cal);
    const calibrated = calibrateProviderRequest(step2, cal);
    if (calibrated.estimated_input_tokens != expected) {
        std.debug.print("plain-text growth: got={d}, expected={d}\n", .{ calibrated.estimated_input_tokens, expected });
    }
    try std.testing.expectEqual(expected, calibrated.estimated_input_tokens);
    try std.testing.expect(calibrated.estimated_input_tokens >= 13_057 + delta_text);
}

test "opaque reasoning: fixed request rejects calibration from opaque request" {
    const alloc = std.testing.allocator;
    const opaque_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{73_000}, 20_000);
    defer alloc.free(opaque_body);
    const fixed_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{}, 20_000);
    defer alloc.free(fixed_body);
    const with_opaque = try measureProviderRequest(alloc, opaque_body, OpaqueTest.requestWith(false, true));
    const fixed = try measureProviderRequest(alloc, fixed_body, OpaqueTest.requestWith(false, false));
    const calibration: RequestTokenCalibration = .{ .request = with_opaque, .exact_input_tokens = 50_000 };
    if (calibration.applies(fixed)) {
        std.debug.print("fixed request unexpectedly matched opaque calibration\n", .{});
    }
    try std.testing.expect(!calibration.applies(fixed));
    try std.testing.expectEqual(fixed.text_tokens, calibrateProviderRequest(fixed, calibration).estimated_input_tokens);
}

test "opaque reasoning: image and opaque combined keep anchor across append and transition" {
    const alloc = std.testing.allocator;

    // Same image + new 400 KB reasoningEncryptedContent + 6 KB text -> exact + delta_text.
    {
        const first_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{"AAAA"}, &.{}, 4_000);
        defer alloc.free(first_body);
        const next_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{"AAAA"}, &.{400_000}, 10_000);
        defer alloc.free(next_body);
        const first = try measureProviderRequest(alloc, first_body, OpaqueTest.requestWith(true, false));
        const next = try measureProviderRequest(alloc, next_body, OpaqueTest.requestWith(true, true));
        if (next.text_tokens >= 4_000) {
            std.debug.print("image+opaque same-image: next.text_tokens={d} (expected < 4000)\n", .{next.text_tokens});
        }
        try std.testing.expect(next.text_tokens < 4_000);
        const delta = next.text_tokens - first.text_tokens;
        const calibrated = calibrateProviderRequest(next, .{ .request = first, .exact_input_tokens = 5_000 });
        try std.testing.expectEqual(5_000 + delta, calibrated.estimated_input_tokens);
    }

    // Appended 2nd image + existing 400 KB + new 200 KB -> keeps anchor, exact + delta_text.
    {
        const first_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{"AAAA"}, &.{400_000}, 4_000);
        defer alloc.free(first_body);
        const next_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{ "AAAA", "BBBB" }, &.{ 400_000, 200_000 }, 5_000);
        defer alloc.free(next_body);
        const first = try measureProviderRequest(alloc, first_body, OpaqueTest.requestWith(true, true));
        const next = try measureProviderRequest(alloc, next_body, OpaqueTest.requestWith(true, true));
        const cal: RequestTokenCalibration = .{ .request = first, .exact_input_tokens = 8_000 };
        try std.testing.expect(cal.applies(next));
        try std.testing.expectEqual(8_000 + (next.text_tokens - first.text_tokens), calibrateProviderRequest(next, cal).estimated_input_tokens);
    }

    // Transition 0 images + 400 KB opaque -> 1 image + 400 KB opaque -> keeps anchor via image_order.
    {
        const first_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{400_000}, 4_000);
        defer alloc.free(first_body);
        const next_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{"AAAA"}, &.{400_000}, 4_400);
        defer alloc.free(next_body);
        const first = try measureProviderRequest(alloc, first_body, OpaqueTest.requestWith(false, true));
        const next = try measureProviderRequest(alloc, next_body, OpaqueTest.requestWith(true, true));
        try std.testing.expectEqual(@as(?[32]u8, null), first.image_identity);
        try std.testing.expect(next.image_identity != null);
        const cal: RequestTokenCalibration = .{ .request = first, .exact_input_tokens = 8_000 };
        try std.testing.expect(cal.applies(next));
        try std.testing.expectEqual(8_000 + (next.text_tokens - first.text_tokens), calibrateProviderRequest(next, cal).estimated_input_tokens);
    }

    // Legacy pre-fix RequestEstimate JSON without opaque_bytes (text_tokens = 100_050 included
    // cipher, exact = 5_000) must not underflow to 1 or apply stale scale when next carries 400 KB.
    {
        const next_no_img_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{}, &.{400_000}, 800);
        defer alloc.free(next_no_img_body);
        const next_no_img = try measureProviderRequest(alloc, next_no_img_body, OpaqueTest.requestWith(false, true));
        const legacy_no_img_json = "{\"serialized_bytes\":400500,\"text_tokens\":100050,\"estimated_input_tokens\":100050,\"image_identity\":null,\"compaction_count\":0}";
        const parsed_no_img = try json_decode.parseFromSlice(types.RequestEstimate, alloc, legacy_no_img_json, .{ .ignore_unknown_fields = true });
        defer parsed_no_img.deinit();
        if (costOfEstimate(parsed_no_img.value)) |restored| {
            const cal: RequestTokenCalibration = .{ .request = restored, .exact_input_tokens = 5_000 };
            try std.testing.expect(!cal.applies(next_no_img));
            const out = calibrateProviderRequest(next_no_img, cal);
            try std.testing.expect(out.estimated_input_tokens > 1);
            try std.testing.expectEqual(next_no_img.text_tokens, out.estimated_input_tokens);
        }

        const next_img_body = try OpaqueTest.gatewayOpaqueBody(alloc, &.{"AAAA"}, &.{400_000}, 800);
        defer alloc.free(next_img_body);
        const next_img = try measureProviderRequest(alloc, next_img_body, OpaqueTest.requestWith(true, true));
        var id_buf: std.Io.Writer.Allocating = .init(alloc);
        defer id_buf.deinit();
        try std.json.Stringify.value(next_img.image_identity.?, .{}, &id_buf.writer);
        const legacy_img_json = try alloc.print(
            "{{\"serialized_bytes\":400600,\"text_tokens\":100050,\"estimated_input_tokens\":100050,\"image_identity\":{s},\"compaction_count\":0}}",
            .{id_buf.written()},
        );
        defer alloc.free(legacy_img_json);
        const parsed_img = try json_decode.parseFromSlice(types.RequestEstimate, alloc, legacy_img_json, .{ .ignore_unknown_fields = true });
        defer parsed_img.deinit();
        if (costOfEstimate(parsed_img.value)) |restored| {
            const cal: RequestTokenCalibration = .{ .request = restored, .exact_input_tokens = 5_000 };
            const out = calibrateProviderRequest(next_img, cal);
            try std.testing.expect(out.estimated_input_tokens > 1);
            try std.testing.expectEqual(next_img.text_tokens, out.estimated_input_tokens);
        }
    }
}

test "fuzz opaque reasoning calibration bounds" {
    const Fuzz = struct {
        const FuzzVisWriter = struct {
            out: *std.Io.Writer,
            est: token_estimate.StreamingEstimator = .{},
            vis_bytes: usize = 0,
            opaque_bytes: usize = 0,
            sig_bytes: usize = 0,
            sig_tokens: usize = 0,

            fn visible(self: *FuzzVisWriter, bytes: []const u8) !void {
                try self.out.writeAll(bytes);
                self.est.consume(bytes);
                self.vis_bytes += bytes.len;
            }

            fn visibleSplat(self: *FuzzVisWriter, byte: u8, count: usize) !void {
                try self.out.splatByteAll(byte, count);
                var buf: [256]u8 = @splat(byte);
                var rem = count;
                while (rem > 0) {
                    const n = @min(rem, buf.len);
                    self.est.consume(buf[0..n]);
                    rem -= n;
                }
                self.vis_bytes += count;
            }

            fn visibleAligned(self: *FuzzVisWriter, target_bytes: usize, seed_byte: u8) !void {
                // 7 non-whitespace bytes + 1 space = 8 bytes = ceil(7/4) = 2 tokens (exact 4 B/tok).
                var word: [8]u8 = undefined;
                for (0..7) |i| word[i] = 'a' + @as(u8, @intCast((@as(usize, seed_byte) + i * 5) % 26));
                word[7] = ' ';
                var rem = target_bytes;
                while (rem >= 8) {
                    try self.visible(&word);
                    rem -= 8;
                }
                if (rem > 0) {
                    try self.visibleSplat('a' + (seed_byte % 26), rem);
                }
            }

            fn hidden(self: *FuzzVisWriter, byte: u8, count: usize) !void {
                try self.out.splatByteAll(byte, count);
                self.opaque_bytes += count;
            }

            fn hiddenRaw(self: *FuzzVisWriter, bytes: []const u8) !void {
                try self.out.writeAll(bytes);
                self.opaque_bytes += bytes.len;
            }

            fn noteSig(self: *FuzzVisWriter, count: usize) void {
                if (count == 0) return;
                self.sig_bytes += count;
                self.sig_tokens += (count - 1) / 5 + 1;
            }

            fn imagePayload(self: *FuzzVisWriter, bytes: []const u8) !void {
                try self.out.writeAll(bytes);
            }

            fn visibleTokens(self: FuzzVisWriter) usize {
                return @intCast(@min(self.est.estimate(), std.math.maxInt(usize)));
            }
        };

        const FuzzStep = struct {
            text_len: usize,
            text_seed: u8,
            plain_reasoning_len: usize,
            opaque_len: usize,
            opaque_len_2: usize,
            escaped_opaque: bool,
            dup_vertex: bool,
            gateway_variant: u8,
            reversed_chat_keys: bool,
        };

        fn buildFuzzConversationBody(
            alloc: Allocator,
            wire_shape: u8,
            image_count: usize,
            steps: []const FuzzStep,
        ) !struct { body: []u8, vis_tokens: usize, vis_bytes: usize, opaque_bytes: usize, sig_bytes: usize, sig_tokens: usize } {
            var alloc_writer: std.Io.Writer.Allocating = .init(alloc);
            defer alloc_writer.deinit();
            var w = FuzzVisWriter{ .out = &alloc_writer.writer };

            const env_open = switch (wire_shape) {
                0 => "{\"prompt\":[",
                1, 2 => "{\"input\":[",
                3, 4 => "{\"messages\":[",
                else => unreachable,
            };
            try w.visible(env_open);
            var first_item = true;
            const img_payloads = [_][]const u8{
                "IMG_ONE_PAYLOAD_AAAAAAAA",
                "IMG_TWO_PAYLOAD_BBBBBBBBBBBB",
                "IMG_THREE_PAYLOAD_CCCCCCCCCCCCCCCC",
            };

            // Stable 256-byte leading prompt keeps multiplicative density rounding tiny before opaque arrives.
            if (wire_shape == 2) {
                try w.visible("{\"type\":\"user_input\",\"content\":[{\"type\":\"text\",\"text\":\"");
                try w.visibleAligned(256, 3);
                try w.visible("\"}]}");
            } else if (wire_shape == 1) {
                try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"");
                try w.visibleAligned(256, 3);
                try w.visible("\"}]}");
            } else {
                try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"");
                try w.visibleAligned(256, 3);
                try w.visible("\"}]}");
            }
            first_item = false;

            for (0..image_count) |idx| {
                if (!first_item) try w.visible(",");
                first_item = false;
                const payload = img_payloads[idx];
                switch (wire_shape) {
                    0 => {
                        try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"");
                        try w.imagePayload(payload);
                        try w.visible("\"}}]}");
                    },
                    1 => {
                        try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"");
                        try w.imagePayload("data:image/png;base64,");
                        try w.imagePayload(payload);
                        try w.visible("\"}]}");
                    },
                    2 => {
                        try w.visible("{\"type\":\"user_input\",\"content\":[{\"type\":\"image\",\"mime_type\":\"image/png\",\"data\":\"");
                        try w.imagePayload(payload);
                        try w.visible("\"}]}");
                    },
                    4 => {
                        try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"");
                        try w.imagePayload("data:image/png;base64,");
                        try w.imagePayload(payload);
                        try w.visible("\"}}]}");
                    },
                    else => {},
                }
            }

            for (steps) |s| {
                if (!first_item) try w.visible(",");
                first_item = false;
                const esc_sample = "ab\\\"cd\\\\ef\\ngh";
                const emit_opaque = s.opaque_len > 0;
                switch (wire_shape) {
                    0 => {
                        try w.visible("{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"");
                        try w.visibleAligned(s.plain_reasoning_len, s.text_seed +% 1);
                        if (emit_opaque) {
                            const key_open = switch (s.gateway_variant % 6) {
                                0 => "\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"",
                                1 => "\",\"providerOptions\":{\"anthropic\":{\"signature\":\"",
                                2 => "\",\"providerOptions\":{\"anthropic\":{\"redactedData\":\"",
                                3 => "\",\"providerOptions\":{\"google\":{\"thoughtSignature\":\"",
                                4 => "\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"",
                                else => "\",\"providerOptions\":{\"googleVertex\":{\"thoughtSignature\":\"",
                            };
                            try w.visible(key_open);
                            const is_thought = s.gateway_variant % 6 == 1 or s.gateway_variant % 6 >= 3;
                            if (s.escaped_opaque) {
                                try w.hiddenRaw(esc_sample);
                                if (is_thought) w.noteSig(esc_sample.len);
                            } else {
                                try w.hidden('Q', s.opaque_len);
                                if (is_thought) w.noteSig(s.opaque_len);
                            }
                            if (s.gateway_variant % 6 == 5) {
                                try w.visible("\"},\"vertex\":{\"thoughtSignature\":\"");
                                if (s.dup_vertex and !s.escaped_opaque) {
                                    try w.hidden('Q', s.opaque_len);
                                } else {
                                    try w.hidden('R', s.opaque_len_2);
                                    w.noteSig(s.opaque_len_2);
                                }
                            }
                            try w.visible("\"}}},");
                        } else {
                            try w.visible("\"},");
                        }
                        try w.visible("{\"type\":\"text\",\"text\":\"");
                        try w.visibleAligned(s.text_len, s.text_seed);
                        try w.visible("\"}]}");
                    },
                    1 => {
                        if (emit_opaque or s.plain_reasoning_len > 0) {
                            try w.visible("{\"type\":\"reasoning\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"");
                            try w.visibleAligned(s.plain_reasoning_len, s.text_seed +% 1);
                            try w.visible("\"}]");
                            if (emit_opaque) {
                                try w.visible(",\"encrypted_content\":\"");
                                if (s.escaped_opaque) try w.hiddenRaw(esc_sample) else try w.hidden('Q', s.opaque_len);
                                try w.visible("\"");
                            }
                            try w.visible("},");
                        }
                        try w.visible("{\"role\":\"user\",\"content\":[{\"type\":\"input_text\",\"text\":\"");
                        try w.visibleAligned(s.text_len, s.text_seed);
                        try w.visible("\"}]}");
                    },
                    2 => {
                        if (emit_opaque or s.plain_reasoning_len > 0) {
                            try w.visible("{\"type\":\"thought\",\"summary\":[{\"type\":\"text\",\"text\":\"");
                            try w.visibleAligned(s.plain_reasoning_len, s.text_seed +% 1);
                            try w.visible("\"}]");
                            if (emit_opaque) {
                                try w.visible(",\"signature\":\"");
                                if (s.escaped_opaque) {
                                    try w.hiddenRaw(esc_sample);
                                    w.noteSig(esc_sample.len);
                                } else {
                                    try w.hidden('Q', s.opaque_len);
                                    w.noteSig(s.opaque_len);
                                }
                                try w.visible("\"");
                            }
                            try w.visible("},");
                        }
                        try w.visible("{\"type\":\"user_input\",\"content\":[{\"type\":\"text\",\"text\":\"");
                        try w.visibleAligned(s.text_len, s.text_seed);
                        try w.visible("\"}]}");
                    },
                    3 => {
                        try w.visible("{\"role\":\"assistant\",\"content\":[");
                        var pfirst = true;
                        if (emit_opaque or s.plain_reasoning_len > 0) {
                            try w.visible("{\"type\":\"thinking\",\"thinking\":\"");
                            try w.visibleAligned(s.plain_reasoning_len, s.text_seed +% 1);
                            try w.visible("\",\"signature\":\"");
                            if (emit_opaque) {
                                if (s.escaped_opaque) {
                                    try w.hiddenRaw(esc_sample);
                                    w.noteSig(esc_sample.len);
                                } else {
                                    try w.hidden('Q', s.opaque_len);
                                    w.noteSig(s.opaque_len);
                                }
                            }
                            try w.visible("\"}");
                            if (s.opaque_len_2 > 0) {
                                try w.visible(",{\"type\":\"redacted_thinking\",\"data\":\"");
                                try w.hidden('R', s.opaque_len_2);
                                try w.visible("\"}");
                            }
                            pfirst = false;
                        }
                        if (!pfirst) try w.visible(",");
                        try w.visible("{\"type\":\"text\",\"text\":\"");
                        try w.visibleAligned(s.text_len, s.text_seed);
                        try w.visible("\"}]}");
                    },
                    4 => {
                        try w.visible("{\"role\":\"assistant\",\"content\":\"");
                        try w.visibleAligned(s.text_len, s.text_seed);
                        try w.visible("\",\"reasoning_content\":\"");
                        try w.visibleAligned(s.plain_reasoning_len, s.text_seed +% 1);
                        try w.visible("\"");
                        if (emit_opaque) {
                            if (s.reversed_chat_keys) {
                                try w.visible(",\"reasoning_details\":[{\"signature\":\"");
                                if (s.opaque_len_2 > 0) try w.hidden('S', s.opaque_len_2);
                                try w.visible("\",\"data\":\"");
                                if (s.escaped_opaque) try w.hiddenRaw(esc_sample) else try w.hidden('Q', s.opaque_len);
                                try w.visible("\",\"type\":\"reasoning.encrypted\"}]");
                            } else {
                                try w.visible(",\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"");
                                if (s.escaped_opaque) try w.hiddenRaw(esc_sample) else try w.hidden('Q', s.opaque_len);
                                try w.visible("\",\"signature\":\"");
                                if (s.opaque_len_2 > 0) try w.hidden('S', s.opaque_len_2);
                                try w.visible("\"}]");
                            }
                        }
                        try w.visible("}");
                    },
                    else => unreachable,
                }
            }
            try w.visible("]}");
            return .{
                .body = try alloc_writer.toOwnedSlice(),
                .vis_tokens = w.visibleTokens(),
                .vis_bytes = w.vis_bytes,
                .opaque_bytes = w.opaque_bytes,
                .sig_bytes = w.sig_bytes,
                .sig_tokens = w.sig_tokens,
            };
        }
    };
    const alloc = std.testing.allocator;
    const seed: u64 = 0x5A1E_70CE_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const Billing = enum(u8) { openai, anthropic, gemini, gemini_4676, dense };
    var total_steps: usize = 0;

    for (0..512) |trial| {
        const billing: Billing = @fromBackingInt(@intCast(trial % 5));
        const wire_shape: u8 = switch (billing) {
            .openai => ([_]u8{ 0, 1, 4 })[rand.intRangeLessThan(usize, 0, 3)],
            .anthropic => if (rand.boolean()) 0 else 3,
            .gemini, .gemini_4676 => if (rand.boolean()) 0 else 2,
            .dense => rand.intRangeLessThan(u8, 0, 5),
        };
        const num_steps = rand.intRangeAtMost(usize, 4, 12);
        const img_costs = [3]usize{
            rand.intRangeAtMost(usize, 0, 2_000),
            rand.intRangeAtMost(usize, 0, 2_000),
            rand.intRangeAtMost(usize, 0, 2_000),
        };
        var image_count: usize = 0;
        var steps_buf: [12]Fuzz.FuzzStep = undefined;
        var steps_len: usize = 0;
        var has_any_opaque = false;
        var prev_cal: ?RequestTokenCalibration = null;
        var prev_sig_bytes: usize = 0;
        var prev_sig_tokens: usize = 0;
        var prev_vis_bytes: usize = 0;
        var escaped_in_trial: usize = 0;

        for (0..num_steps) |step| {
            total_steps += 1;
            var added_image = false;
            var dropped_image = false;
            if (wire_shape != 3) {
                const img_roll = rand.intRangeLessThan(u8, 0, 10);
                if (img_roll == 0 and image_count < 3) {
                    image_count += 1;
                    added_image = true;
                } else if (img_roll == 1 and image_count > 0 and prev_cal != null) {
                    image_count -= 1;
                    dropped_image = true;
                }
            }

            const op_bucket = rand.intRangeLessThan(u8, 0, 10);
            var op_len: usize = switch (op_bucket) {
                0, 1, 2 => 0,
                3, 4 => rand.intRangeAtMost(usize, 1, 1_024),
                5, 6, 7 => rand.intRangeAtMost(usize, 1_024, 20_000),
                else => rand.intRangeAtMost(usize, 20_000, 100_000),
            };
            const esc = op_len > 0 and escaped_in_trial < 2 and rand.intRangeLessThan(u8, 0, 25) == 0;
            if (esc) {
                op_len = 16;
                escaped_in_trial += 1;
            }
            const gv: u8 = switch (billing) {
                .openai => if (rand.boolean()) 0 else 2,
                .anthropic => if (rand.boolean()) 1 else 2,
                .gemini, .gemini_4676 => 3 + rand.intRangeLessThan(u8, 0, 3),
                .dense => rand.intRangeLessThan(u8, 0, 6),
            };
            const dup_vertex = wire_shape == 0 and gv == 5 and rand.boolean();
            const need_second = (wire_shape == 0 and gv == 5 and !dup_vertex) or (wire_shape == 3 and rand.boolean()) or (wire_shape == 4 and rand.boolean());
            const op_len_2: usize = if (op_len > 0 and !esc and need_second) rand.intRangeAtMost(usize, 0, 10_000) else 0;
            const plain_r_len: usize = if (rand.intRangeLessThan(u8, 0, 3) == 0) rand.intRangeAtMost(usize, 0, 1_024) else 0;
            if (op_len > 0 or plain_r_len > 0) has_any_opaque = true;

            steps_buf[steps_len] = .{
                .text_len = rand.intRangeAtMost(usize, 0, 8_000),
                .text_seed = rand.int(u8),
                .plain_reasoning_len = plain_r_len,
                .opaque_len = op_len,
                .opaque_len_2 = op_len_2,
                .escaped_opaque = esc,
                .dup_vertex = dup_vertex,
                .gateway_variant = gv,
                .reversed_chat_keys = rand.boolean(),
            };
            steps_len += 1;

            const built = try Fuzz.buildFuzzConversationBody(alloc, wire_shape, image_count, steps_buf[0..steps_len]);
            defer alloc.free(built.body);

            const req = OpaqueTest.requestWith(image_count > 0, has_any_opaque);
            const measured = measureProviderRequest(alloc, built.body, req) catch |err| {
                std.debug.print("fuzz error seed=0x{x} trial={d} step={d} wire={d} err={t}\n", .{ seed, trial, step, wire_shape, err });
                return err;
            };
            try std.testing.expectEqual(built.body.len, measured.serialized_bytes);
            try std.testing.expectEqual(built.vis_tokens + built.sig_tokens, measured.text_tokens);
            try std.testing.expectEqual(@as(?usize, built.opaque_bytes), measured.opaque_bytes);

            var total_img_tokens: usize = 0;
            for (0..image_count) |i| total_img_tokens += img_costs[i];
            const real: usize = @max(1, switch (billing) {
                .openai => built.vis_tokens + total_img_tokens,
                .anthropic, .gemini => built.vis_tokens + built.sig_tokens + total_img_tokens,
                .gemini_4676 => built.vis_tokens + (built.sig_bytes * 1_000 + 4_675) / 4_676 + total_img_tokens,
                .dense => (built.vis_bytes + 1) / 2 + built.sig_tokens + total_img_tokens,
            });

            const calibrated = if (prev_cal) |cal| calibrateProviderRequest(measured, cal) else measured;
            const estimated = calibrated.estimated_input_tokens;

            if (dropped_image) {
                if (prev_cal) |cal| {
                    try std.testing.expect(!cal.applies(measured));
                    try std.testing.expectEqual(measured.text_tokens, estimated);
                }
            } else if (!added_image) {
                const new_step_vis_bytes = built.vis_bytes -| prev_vis_bytes;
                switch (billing) {
                    .openai, .anthropic, .gemini => {
                        const lo = real -| 128;
                        const hi = real + 256;
                        if (estimated < lo or estimated > hi) {
                            std.debug.print("fuzz {t} bound seed=0x{x} trial={d} step={d} wire={d} estimated={d} real={d} range=[{d},{d}]\n", .{ billing, seed, trial, step, wire_shape, estimated, real, lo, hi });
                            return error.TestUnexpectedResult;
                        }
                    },
                    .gemini_4676 => {
                        const anchored = if (prev_cal) |cal| cal.applies(measured) else false;
                        const new_sig_bytes = if (anchored) built.sig_bytes - prev_sig_bytes else built.sig_bytes;
                        const new_sig_tokens = if (anchored) built.sig_tokens - prev_sig_tokens else built.sig_tokens;
                        const max_under = (new_sig_bytes * 1_000 + 4_675) / 4_676 -| new_sig_tokens + 128;
                        if (real > estimated and real - estimated > max_under) {
                            std.debug.print("fuzz gemini_4676 bound seed=0x{x} trial={d} step={d} wire={d} estimated={d} real={d} under={d} max_under={d}\n", .{ seed, trial, step, wire_shape, estimated, real, real - estimated, max_under });
                            return error.TestUnexpectedResult;
                        }
                        try std.testing.expect(estimated <= real + 256);
                    },
                    .dense => {
                        const max_under = new_step_vis_bytes / 2 + 128;
                        if (real > estimated and real - estimated > max_under) {
                            std.debug.print("fuzz dense bound seed=0x{x} trial={d} step={d} wire={d} estimated={d} real={d} under={d} max_under={d}\n", .{ seed, trial, step, wire_shape, estimated, real, real - estimated, max_under });
                            return error.TestUnexpectedResult;
                        }
                    },
                }
            }

            prev_cal = .{ .request = measured, .exact_input_tokens = real };
            prev_sig_bytes = built.sig_bytes;
            prev_sig_tokens = built.sig_tokens;
            prev_vis_bytes = built.vis_bytes;
        }
    }
    try std.testing.expect(total_steps > 3_000);
}

test "fuzz opaque reasoning malformed and broken inputs" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0xBAD0_70CE_0003;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const req = OpaqueTest.requestWith(false, true);

    const weird_provider_options = [_][]const u8{
        "null",
        "123",
        "-1",
        "true",
        "false",
        "[]",
        "[1,\"a\",{}]",
        "\"raw-string\"",
        "{}",
        "{\"openai\":null}",
        "{\"openai\":42}",
        "{\"openai\":[]}",
        "{\"openai\":\"x\"}",
        "{\"openai\":{\"reasoningEncryptedContent\":null}}",
        "{\"openai\":{\"reasoningEncryptedContent\":12345}}",
        "{\"openai\":{\"reasoningEncryptedContent\":[]}}",
        "{\"openai\":{\"reasoningEncryptedContent\":{}}}",
        "{\"openai\":{\"reasoningEncryptedContent\":\"\"}}",
        "{\"openai\":{\"reasoningEncryptedContent\":\"a\\\"b\\\\c\\nd\"}}",
        "{\"anthropic\":{\"signature\":null,\"redactedData\":false}}",
        "{\"google\":{\"thoughtSignature\":[]},\"vertex\":{\"thoughtSignature\":\"\"}}",
        "{\"googleVertex\":{\"thoughtSignature\":\"a\"},\"vertex\":{\"thoughtSignature\":\"b\"},\"extra\":{\"nested\":{\"deep\":[1,2,3]}}}",
    };

    const malformed_samples = [_][]const u8{
        "{",
        "",
        "{\"prompt\":[",
        "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"unterminated",
        "{\"prompt\":[],\"input\":[]}",
        "{\"prompt\":[],\"messages\":[]}",
        "{\"input\":[],\"messages\":[]}",
        "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"providerOptions\":{bad}}]}]}",
        "not json at all",
        "{\"messages\":[{\"role\":\"assistant\",\"reasoning_details\":}]}",
    };

    for (0..256) |i| {
        const mode = i % 6;
        switch (mode) {
            0 => {
                // Valid JSON with weird providerOptions must succeed.
                const po = weird_provider_options[rand.intRangeLessThan(usize, 0, weird_provider_options.len)];
                const body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"hi\",\"providerOptions\":{s}}}]}}]}}", .{po});
                defer alloc.free(body);
                const cost = measureProviderRequestStrict(alloc, body, req) catch |err| {
                    std.debug.print("weird providerOptions failed seed=0x{x} i={d} err={t} po={s}\n", .{ seed, i, err, po });
                    return err;
                };
                try std.testing.expectEqual(body.len, cost.serialized_bytes);
            },
            1 => {
                // Valid JSON with 9..12 opaque keys in a single providerOptions object must succeed.
                const count = rand.intRangeAtMost(usize, 9, 12);
                var out: std.Io.Writer.Allocating = .init(alloc);
                defer out.deinit();
                try out.writer.writeAll("{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{");
                for (0..count) |k| {
                    if (k > 0) try out.writer.writeByte(',');
                    const len = rand.intRangeAtMost(usize, 1, 200);
                    try out.writer.print("\"ns{d}\":{{\"thoughtSignature\":\"", .{k});
                    try out.writer.splatByteAll('Z', len);
                    try out.writer.writeAll("\"}");
                }
                try out.writer.writeAll("}}]}]}");
                const body = try out.toOwnedSlice();
                defer alloc.free(body);
                const cost = try measureProviderRequestStrict(alloc, body, req);
                try std.testing.expectEqual(body.len, cost.serialized_bytes);
            },
            2 => {
                // Valid JSON with reasoning_details null, empty, or reversed keys must succeed.
                const detail_cases = [_][]const u8{
                    "null",
                    "[]",
                    "[{\"type\":\"reasoning.encrypted\",\"data\":\"\",\"signature\":\"\"}]",
                    "[{\"signature\":\"sig\",\"data\":\"dat\",\"type\":\"reasoning.encrypted\"}]",
                    "[{\"type\":\"reasoning.encrypted\",\"data\":\"a\\\"b\\\\c\",\"signature\":\"s\\nt\"}]",
                };
                const d = detail_cases[rand.intRangeLessThan(usize, 0, detail_cases.len)];
                const body = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":\"ok\",\"reasoning_details\":{s}}}]}}", .{d});
                defer alloc.free(body);
                const cost = try measureProviderRequestStrict(alloc, body, req);
                try std.testing.expectEqual(body.len, cost.serialized_bytes);
            },
            3 => {
                // Valid JSON with missing providerOptions, escaped 16 KB opaque, or unknown fields must succeed.
                const body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"x\"}},{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}}}}}}]}}]}}", .{text_utils.repeat("a\\\"b\\\\", 2_000)});
                defer alloc.free(body);
                const cost = try measureProviderRequestStrict(alloc, body, req);
                try std.testing.expectEqual(body.len, cost.serialized_bytes);
            },
            4 => {
                // Truly malformed JSON must fail strict measurement and degrade to roughCost without leaking.
                const bad = malformed_samples[rand.intRangeLessThan(usize, 0, malformed_samples.len)];
                try std.testing.expectError(error.InvalidRequestMeasurement, measureProviderRequestStrict(alloc, bad, req));
                try std.testing.expectEqual(roughCost(bad), try measureProviderRequest(alloc, bad, req));
            },
            else => {
                // Random garbage bytes (with_replay = true) must always return a rough estimate (never fail).
                const len = rand.intRangeAtMost(usize, 1, 128);
                const buf = try alloc.alloc(u8, len);
                defer alloc.free(buf);
                rand.bytes(buf);
                const cost = try measureProviderRequest(alloc, buf, req);
                try std.testing.expectEqual(buf.len, cost.serialized_bytes);
            },
        }
    }
}

test "fuzz opaque reasoning differential against main for non-opaque requests" {
    const Ref = struct {
        fn mainRefCalibrate(cost: RequestCost, cal: RequestTokenCalibration) RequestCost {
            const applies = blk: {
                if (cal.request.serialized_bytes == 0 or cal.exact_input_tokens == 0) break :blk false;
                if (std.meta.eql(cost.image_identity, cal.request.image_identity)) break :blk true;
                const before = cal.request.image_order orelse break :blk false;
                const after = cost.images orelse break :blk false;
                if (after.len <= before.count) break :blk false;
                break :blk after.digestOf(@intCast(before.count)) == before.digest;
            };
            if (!applies) return cost;
            const tokens = if (cost.image_identity != null)
                if (cost.text_tokens >= cal.request.text_tokens)
                    cal.exact_input_tokens +| (cost.text_tokens - cal.request.text_tokens)
                else
                    cal.exact_input_tokens -| (cal.request.text_tokens - cost.text_tokens)
            else
                multiplyDivideCeilSaturating(cost.serialized_bytes, cal.exact_input_tokens, cal.request.serialized_bytes);
            var res = cost;
            res.estimated_input_tokens = @max(1, tokens);
            return res;
        }
    };
    const alloc = std.testing.allocator;
    const seed: u64 = 0xD1FF_70CE_0002;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var prev_actual: ?RequestCost = null;
    var prev_ref: ?RequestCost = null;
    var prev_exact: usize = 0;

    for (0..256) |i| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var ref_est = token_estimate.StreamingEstimator{};
        var ref_id = std.crypto.hash.sha2.Sha256.init(.{});
        var ref_order: ImageOrder = .{};

        const img_count = rand.intRangeAtMost(usize, 0, 3);
        const with_images = if (img_count > 0) true else rand.boolean();
        const with_replay = rand.boolean();

        const emit = struct {
            fn write(w: *std.Io.Writer, est: *token_estimate.StreamingEstimator, s: []const u8) !void {
                try w.writeAll(s);
                est.consume(s);
            }
        }.write;

        try emit(&out.writer, &ref_est, "{\"prompt\":[");
        var first = true;
        const payloads = [_][]const u8{ "DIFF_IMG_A", "DIFF_IMG_BBBB", "DIFF_IMG_CCCCCC" };
        for (0..img_count) |k| {
            if (!first) try emit(&out.writer, &ref_est, ",");
            first = false;
            const p = payloads[k];
            try emit(&out.writer, &ref_est, "{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"");
            try out.writer.writeAll(p);
            try emit(&out.writer, &ref_est, "\"}}]}");
            var d = std.hash.Wyhash.init(0);
            for ([_][]const u8{ "file", "image/png", "", p }) |v| {
                ref_id.update(std.mem.asBytes(&v.len));
                ref_id.update(v);
                d.update(std.mem.asBytes(&v.len));
                d.update(v);
            }
            ref_order.digests[ref_order.len] = d.final();
            ref_order.len += 1;
        }

        // Plain user text (sometimes containing literal "reasoningEncryptedContent").
        if (!first) try emit(&out.writer, &ref_est, ",");
        first = false;
        const u_len = rand.intRangeAtMost(usize, 1, 2000);
        const u_buf = try alloc.alloc(u8, u_len);
        defer alloc.free(u_buf);
        for (u_buf, 0..) |*b, idx| b.* = if (idx % 7 == 6) ' ' else 'a' + @as(u8, @intCast((idx + i) % 26));
        try emit(&out.writer, &ref_est, "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"");
        if (rand.boolean()) try emit(&out.writer, &ref_est, "{\\\"reasoningEncryptedContent\\\":\\\"LITERAL_USER_VALUE\\\"} ");
        try emit(&out.writer, &ref_est, u_buf);
        try emit(&out.writer, &ref_est, "\"}]}");

        // Optional tool call/result, plaintext reasoning, and openai.compaction block.
        if (rand.boolean()) {
            try emit(&out.writer, &ref_est, ",{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"");
            try emit(&out.writer, &ref_est, u_buf[0..@min(u_buf.len, 300)]);
            try emit(&out.writer, &ref_est, "\"},{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"read_file\",\"input\":{\"path\":\"a.txt\"}}]}");
            try emit(&out.writer, &ref_est, ",{\"role\":\"tool\",\"content\":[{\"type\":\"tool-result\",\"toolCallId\":\"c1\",\"output\":{\"type\":\"text\",\"value\":\"");
            try emit(&out.writer, &ref_est, u_buf[0..@min(u_buf.len, 200)]);
            try emit(&out.writer, &ref_est, "\"}}]}");
        }
        if (rand.boolean()) {
            try emit(&out.writer, &ref_est, ",{\"role\":\"assistant\",\"content\":[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"");
            try emit(&out.writer, &ref_est, u_buf[0..@min(u_buf.len, 400)]);
            try emit(&out.writer, &ref_est, "\"}}}]}");
        }
        try emit(&out.writer, &ref_est, "]}");

        const body = try out.toOwnedSlice();
        defer alloc.free(body);

        const actual = try measureProviderRequest(alloc, body, OpaqueTest.requestWith(with_images, with_replay));
        const ref_tokens: usize = @intCast(@min(ref_est.estimate(), std.math.maxInt(usize)));
        const ref = RequestCost{
            .serialized_bytes = body.len,
            .text_tokens = ref_tokens,
            .image_identity = if (img_count > 0) ref_id.finalResult() else null,
            .estimated_input_tokens = ref_tokens,
            .images = ref_order,
            .image_order = ref_order.whole(),
        };

        try std.testing.expectEqual(ref.serialized_bytes, actual.serialized_bytes);
        try std.testing.expectEqual(ref.text_tokens, actual.text_tokens);
        try std.testing.expectEqual(ref.estimated_input_tokens, actual.estimated_input_tokens);
        try std.testing.expectEqual(ref.image_identity, actual.image_identity);
        try std.testing.expectEqual(ref.image_order, actual.image_order);

        if (prev_actual) |pa| {
            const act_cal = calibrateProviderRequest(actual, .{ .request = pa, .exact_input_tokens = prev_exact });
            const ref_cal = Ref.mainRefCalibrate(ref, .{ .request = prev_ref.?, .exact_input_tokens = prev_exact });
            if (act_cal.estimated_input_tokens != ref_cal.estimated_input_tokens) {
                std.debug.print("diff mismatch seed=0x{x} i={d} actual={d} ref={d}\n", .{ seed, i, act_cal.estimated_input_tokens, ref_cal.estimated_input_tokens });
            }
            try std.testing.expectEqual(ref_cal.estimated_input_tokens, act_cal.estimated_input_tokens);
            try std.testing.expectEqual(ref_cal.text_tokens, act_cal.text_tokens);
        }

        prev_actual = actual;
        prev_ref = ref;
        prev_exact = @max(1, ref.text_tokens + rand.intRangeAtMost(usize, 0, 500) -| rand.intRangeAtMost(usize, 0, 200));
    }
}

test "costOfEstimate round-trips opaque_bytes, preserves legacy null, and rejects damaged values" {
    const base = RequestCost{ .serialized_bytes = 1000, .text_tokens = 200, .estimated_input_tokens = 200, .opaque_bytes = 400 };
    const saved = estimateOf(base);
    try std.testing.expectEqual(@as(?u64, 400), saved.opaque_bytes);
    try std.testing.expectEqual(@as(?usize, 400), costOfEstimate(saved).?.opaque_bytes);

    var legacy = saved;
    legacy.opaque_bytes = null;
    try std.testing.expectEqual(@as(?usize, null), costOfEstimate(legacy).?.opaque_bytes);

    var damaged = saved;
    damaged.opaque_bytes = 1001;
    try std.testing.expectEqual(@as(?RequestCost, null), costOfEstimate(damaged));

    const escaped = try std.testing.allocator.print(
        "{{\"messages\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"redacted_thinking\",\"data\":\"{s}\"}}]}}]}}",
        .{text_utils.repeat("a\\\"b\\\\", 2_000)},
    );
    defer std.testing.allocator.free(escaped);
    const measured = try measureProviderRequest(std.testing.allocator, escaped, OpaqueTest.requestWith(false, true));
    try std.testing.expectEqual(escaped.len, measured.serialized_bytes);
    try std.testing.expect(measured.text_tokens < 100);

    // Legacy null opaque_bytes is distinct from explicitly zero.
    try std.testing.expect(costOfEstimate(legacy).?.opaque_bytes != 0);

    // Chat Completions reasoning_details skips signature on reasoning.text and untyped entries while keeping text.
    const sig = text_utils.repeat("S", 40_000);
    const vis = text_utils.repeat("v", 40_000);
    const chat_body = try std.testing.allocator.print(
        "{{\"messages\":[{{\"role\":\"assistant\",\"content\":\"\",\"reasoning_details\":[{{\"type\":\"reasoning.text\",\"text\":\"{s}\",\"signature\":\"{s}\"}},{{\"signature\":\"{s}\"}}]}}]}}",
        .{ vis, sig, sig },
    );
    defer std.testing.allocator.free(chat_body);
    const chat_stripped = try std.testing.allocator.print(
        "{{\"messages\":[{{\"role\":\"assistant\",\"content\":\"\",\"reasoning_details\":[{{\"type\":\"reasoning.text\",\"text\":\"{s}\",\"signature\":\"\"}},{{\"signature\":\"\"}}]}}]}}",
        .{vis},
    );
    defer std.testing.allocator.free(chat_stripped);
    const chat_cost = try measureProviderRequest(std.testing.allocator, chat_body, OpaqueTest.requestWith(false, true));
    try std.testing.expectEqual(textTokens(chat_stripped), chat_cost.text_tokens);
    try std.testing.expectEqual(@as(?usize, 80_000), chat_cost.opaque_bytes);

    // Gateway Anthropic compaction text part keeps signature counted (only thoughtSignature skipped on text/tool-call).
    const gw_cmp = try std.testing.allocator.print(
        "{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"summary\",\"providerOptions\":{{\"anthropic\":{{\"type\":\"compaction\",\"signature\":\"{s}\"}}}}}}]}}]}}",
        .{sig},
    );
    defer std.testing.allocator.free(gw_cmp);
    const gw_cmp_cost = try measureProviderRequest(std.testing.allocator, gw_cmp, OpaqueTest.requestWith(false, true));
    try std.testing.expectEqual(@as(?usize, 0), gw_cmp_cost.opaque_bytes);
    try std.testing.expectEqual(textTokens(gw_cmp), gw_cmp_cost.text_tokens);

    // Image request without provider_replay leaves Gemini's placeholder thoughtSignature untouched.
    const placeholder = "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"file\",\"mediaType\":\"image/png\",\"data\":{\"type\":\"data\",\"data\":\"AAAA\"}}]},{\"role\":\"assistant\",\"content\":[{\"type\":\"tool-call\",\"toolCallId\":\"c1\",\"toolName\":\"t\",\"input\":{},\"providerOptions\":{\"google\":{\"thoughtSignature\":\"skip_thought_signature_validator\"}}}]}]}";
    const ph_cost = try measureProviderRequest(std.testing.allocator, placeholder, measurement_test_request(true));
    try std.testing.expectEqual(@as(?usize, 0), ph_cost.opaque_bytes);
}

test "opaque reasoning: legacy pre-fix resume counts 500 KB thoughtSignature at ceil(bytes/5)" {
    const alloc = std.testing.allocator;
    const req = OpaqueTest.requestWith(false, true);

    // Verify ceil(len / 5) rounding across 1..10 bytes (no overflow, no truncation).
    const base_stripped = "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"google\":{\"thoughtSignature\":\"\"}}}]}]}";
    const base_tokens = textTokens(base_stripped);
    for (1..11) |len| {
        const sig = try alloc.alloc(u8, len);
        defer alloc.free(sig);
        @memset(sig, 'A');
        const body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{sig});
        defer alloc.free(body);
        const measured = try measureProviderRequest(alloc, body, req);
        try std.testing.expectEqual(base_tokens + (len + 4) / 5, measured.text_tokens);
    }

    // Legacy pre-fix saved estimate (opaque_bytes omitted -> null) must not apply;
    // 500 KB thoughtSignature adds 100,000 tokens instead of 0.
    const sig_500k = try alloc.alloc(u8, 500_000);
    defer alloc.free(sig_500k);
    @memset(sig_500k, 'G');
    const body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"google\":{{\"thoughtSignature\":\"{s}\"}}}}}}]}}]}}", .{sig_500k});
    defer alloc.free(body);
    const measured = try measureProviderRequest(alloc, body, req);
    try std.testing.expectEqual(base_tokens + 100_000, measured.text_tokens);
    try std.testing.expectEqual(@as(?usize, 500_000), measured.opaque_bytes);

    const legacy_json = "{\"serialized_bytes\":500500,\"text_tokens\":125100,\"estimated_input_tokens\":125100,\"image_identity\":null,\"compaction_count\":0}";
    const parsed_legacy = try json_decode.parseFromSlice(types.RequestEstimate, alloc, legacy_json, .{ .ignore_unknown_fields = true });
    defer parsed_legacy.deinit();
    const restored = costOfEstimate(parsed_legacy.value) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?usize, null), restored.opaque_bytes);
    const cal: RequestTokenCalibration = .{ .request = restored, .exact_input_tokens = 100_050 };
    try std.testing.expect(!cal.applies(measured));
    const out = calibrateProviderRequest(measured, cal);
    try std.testing.expectEqual(measured.text_tokens, out.estimated_input_tokens);
    const real_4676 = base_tokens + (500_000 * 1_000 + 4_675) / 4_676;
    const real_513 = base_tokens + (500_000 * 100 + 512) / 513;
    try std.testing.expect(real_4676 - out.estimated_input_tokens < 7_000);
    try std.testing.expect(out.estimated_input_tokens - real_513 < 3_000);
}

test "opaque reasoning: anthropic thinking signature priced on empty and nonempty reasoning only" {
    const alloc = std.testing.allocator;
    const req = OpaqueTest.requestWith(false, true);
    const sig_len: usize = 100_001;
    const sig_tokens = (sig_len - 1) / 5 + 1;
    const sig = try alloc.alloc(u8, sig_len);
    defer alloc.free(sig);
    @memset(sig, 'S');
    const vis = "plan step one carefully";

    inline for (.{ "", vis }) |reasoning_text| {
        const gw_body = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"anthropic\":{{\"signature\":\"{s}\"}}}}}}]}}]}}", .{ reasoning_text, sig });
        defer alloc.free(gw_body);
        const gw_stripped = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"{s}\",\"providerOptions\":{{\"anthropic\":{{\"signature\":\"\"}}}}}}]}}]}}", .{reasoning_text});
        defer alloc.free(gw_stripped);
        const gw = try measureProviderRequest(alloc, gw_body, req);
        try std.testing.expectEqual(textTokens(gw_stripped) + sig_tokens, gw.text_tokens);
        try std.testing.expectEqual(@as(?usize, sig_len), gw.opaque_bytes);

        const msg_body = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"thinking\",\"thinking\":\"{s}\",\"signature\":\"{s}\"}}]}}]}}", .{ reasoning_text, sig });
        defer alloc.free(msg_body);
        const msg_stripped = try alloc.print("{{\"messages\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"thinking\",\"thinking\":\"{s}\",\"signature\":\"\"}}]}}]}}", .{reasoning_text});
        defer alloc.free(msg_stripped);
        const msg = try measureProviderRequest(alloc, msg_body, req);
        try std.testing.expectEqual(textTokens(msg_stripped) + sig_tokens, msg.text_tokens);
        try std.testing.expectEqual(@as(?usize, sig_len), msg.opaque_bytes);
    }

    // signature on non-reasoning part stays masked out (not skipped as opaque); redactedData/encryptedContent stay 0.
    const text_part = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"text\",\"text\":\"ok\",\"providerOptions\":{{\"anthropic\":{{\"signature\":\"{s}\"}}}}}}]}}]}}", .{sig});
    defer alloc.free(text_part);
    const tp = try measureProviderRequest(alloc, text_part, req);
    try std.testing.expectEqual(@as(?usize, 0), tp.opaque_bytes);
    try std.testing.expectEqual(textTokens(text_part), tp.text_tokens);

    const unpriced = try alloc.print("{{\"prompt\":[{{\"role\":\"assistant\",\"content\":[{{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEncryptedContent\":\"{s}\"}},\"anthropic\":{{\"redactedData\":\"{s}\"}}}}}}]}}]}}", .{ sig, sig });
    defer alloc.free(unpriced);
    const unpriced_stripped = "{\"prompt\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"\"},\"anthropic\":{\"redactedData\":\"\"}}}]}]}";
    const up = try measureProviderRequest(alloc, unpriced, req);
    try std.testing.expectEqual(textTokens(unpriced_stripped), up.text_tokens);
    try std.testing.expectEqual(@as(?usize, 2 * sig_len), up.opaque_bytes);
}

test "opaque reasoning: calibrateProviderRequest scales non-image delta by clamped ratio and keeps image 1:1" {
    const base = RequestCost{ .serialized_bytes = 50_000, .text_tokens = 10_000, .estimated_input_tokens = 10_000, .opaque_bytes = 100 };
    const grown = RequestCost{ .serialized_bytes = 58_000, .text_tokens = 12_000, .estimated_input_tokens = 12_000, .opaque_bytes = 100 };
    const shrunk = RequestCost{ .serialized_bytes = 42_000, .text_tokens = 8_000, .estimated_input_tokens = 8_000, .opaque_bytes = 100 };

    // Interior 1.7x (grow & shrink).
    const dense = RequestTokenCalibration{ .request = base, .exact_input_tokens = 17_000 };
    try std.testing.expectEqual(@as(usize, 17_000 + 3_400), calibrateProviderRequest(grown, dense).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 17_000 - 3_400), calibrateProviderRequest(shrunk, dense).estimated_input_tokens);

    // Interior 0.75x (grow & shrink).
    const sparse = RequestTokenCalibration{ .request = base, .exact_input_tokens = 7_500 };
    try std.testing.expectEqual(@as(usize, 7_500 + 1_500), calibrateProviderRequest(grown, sparse).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 7_500 - 1_500), calibrateProviderRequest(shrunk, sparse).estimated_input_tokens);

    // Below 0.5x clamps to 0.5x; above 2.0x clamps to 2.0x.
    const tiny = RequestTokenCalibration{ .request = base, .exact_input_tokens = 2_000 };
    try std.testing.expectEqual(@as(usize, 2_000 + 1_000), calibrateProviderRequest(grown, tiny).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 2_000 - 1_000), calibrateProviderRequest(shrunk, tiny).estimated_input_tokens);
    const huge = RequestTokenCalibration{ .request = base, .exact_input_tokens = 50_000 };
    try std.testing.expectEqual(@as(usize, 50_000 + 4_000), calibrateProviderRequest(grown, huge).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 50_000 - 4_000), calibrateProviderRequest(shrunk, huge).estimated_input_tokens);

    // Zero numerator/denominator guards and maxInt(usize) overflow safety.
    try std.testing.expectEqual(@as(usize, 123), scaleClamped(123, .{ .request = .{ .serialized_bytes = 1, .text_tokens = 0, .estimated_input_tokens = 0 }, .exact_input_tokens = 500 }));
    try std.testing.expectEqual(@as(usize, 123), scaleClamped(123, .{ .request = base, .exact_input_tokens = 0 }));
    const max_u = std.math.maxInt(usize);
    try std.testing.expectEqual(max_u, scaleClamped(max_u, .{ .request = .{ .serialized_bytes = max_u, .text_tokens = 1, .estimated_input_tokens = 1 }, .exact_input_tokens = max_u }));
    try std.testing.expectEqual(max_u / 2 + 1, scaleClamped(max_u, .{ .request = .{ .serialized_bytes = max_u, .text_tokens = max_u, .estimated_input_tokens = max_u }, .exact_input_tokens = 1 }));
    try std.testing.expectEqual(max_u, scaleClamped(max_u, .{ .request = .{ .serialized_bytes = max_u, .text_tokens = max_u, .estimated_input_tokens = max_u }, .exact_input_tokens = max_u }));
    try std.testing.expectEqual(max_u - 1, calibrateProviderRequest(
        .{ .serialized_bytes = max_u, .text_tokens = max_u - 1, .estimated_input_tokens = max_u - 1, .opaque_bytes = 0 },
        .{ .request = .{ .serialized_bytes = max_u, .text_tokens = max_u, .estimated_input_tokens = max_u, .opaque_bytes = 0 }, .exact_input_tokens = max_u, .ratio_only = true },
    ).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 50_000), calibrateProviderRequest(
        .{ .serialized_bytes = 200_000, .text_tokens = 50_000, .estimated_input_tokens = 50_000, .opaque_bytes = 0 },
        .{ .request = .{ .serialized_bytes = 400_000, .text_tokens = 100_000, .estimated_input_tokens = 100_000, .opaque_bytes = 0 }, .exact_input_tokens = 100_000, .ratio_only = true },
    ).estimated_input_tokens);

    // Image calibration stays strictly 1:1 even with opaque bytes.
    const img_id: [32]u8 = @splat(0x42);
    const img_base = RequestCost{ .serialized_bytes = 50_000, .text_tokens = 10_000, .estimated_input_tokens = 10_000, .image_identity = img_id, .opaque_bytes = 100 };
    const img_grown = RequestCost{ .serialized_bytes = 58_000, .text_tokens = 12_000, .estimated_input_tokens = 12_000, .image_identity = img_id, .opaque_bytes = 100 };
    const img_shrunk = RequestCost{ .serialized_bytes = 42_000, .text_tokens = 8_000, .estimated_input_tokens = 8_000, .image_identity = img_id, .opaque_bytes = 100 };
    try std.testing.expectEqual(@as(usize, 52_000), calibrateProviderRequest(img_grown, .{ .request = img_base, .exact_input_tokens = 50_000 }).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 48_000), calibrateProviderRequest(img_shrunk, .{ .request = img_base, .exact_input_tokens = 50_000 }).estimated_input_tokens);
}

test "opaque reasoning: ratio_only applies across compaction and rejects images or legacy null" {
    const pre = RequestCost{ .serialized_bytes = 100_000, .text_tokens = 10_000, .estimated_input_tokens = 10_000, .opaque_bytes = 80_000 };
    const post = RequestCost{ .serialized_bytes = 16_000, .text_tokens = 4_000, .estimated_input_tokens = 4_000, .opaque_bytes = 0 };
    const post_opaque = RequestCost{ .serialized_bytes = 96_000, .text_tokens = 4_000, .estimated_input_tokens = 4_000, .opaque_bytes = 80_000 };
    const img_id: [32]u8 = @splat(0x7a);

    // Pre-compaction opaque_bytes > 0 -> post-compaction opaque_bytes == 0 (clamped to [0.5, 2.0]).
    try std.testing.expectEqual(@as(usize, 6_800), calibrateProviderRequest(post, .{ .request = pre, .exact_input_tokens = 17_000, .ratio_only = true }).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 8_000), calibrateProviderRequest(post, .{ .request = pre, .exact_input_tokens = 50_000, .ratio_only = true }).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 2_000), calibrateProviderRequest(post, .{ .request = pre, .exact_input_tokens = 1_000, .ratio_only = true }).estimated_input_tokens);
    try std.testing.expectEqual(@as(usize, 6_800), calibrateProviderRequest(post_opaque, .{ .request = pre, .exact_input_tokens = 17_000, .ratio_only = true }).estimated_input_tokens);

    // Rejects images before or after.
    var pre_img = pre;
    pre_img.image_identity = img_id;
    var post_img = post;
    post_img.image_identity = img_id;
    try std.testing.expect(!(RequestTokenCalibration{ .request = pre_img, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post));
    try std.testing.expect(!(RequestTokenCalibration{ .request = pre, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post_img));
    try std.testing.expect(!(RequestTokenCalibration{ .request = pre_img, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post_img));

    // Rejects legacy null opaque_bytes when cost.opaque_bytes != null, and rejects text_tokens == 0.
    var legacy = pre;
    legacy.opaque_bytes = null;
    try std.testing.expect(!(RequestTokenCalibration{ .request = legacy, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post));
    try std.testing.expect(!(RequestTokenCalibration{ .request = legacy, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post_opaque));
    var zero_text = pre;
    zero_text.text_tokens = 0;
    try std.testing.expect(!(RequestTokenCalibration{ .request = zero_text, .exact_input_tokens = 17_000, .ratio_only = true }).applies(post));
}

test "fuzz scaleClamped and ratio_only bounds monotonicity and image isolation" {
    const seed: u64 = 0xCA1B_0001;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const img_id: [32]u8 = @splat(0x11);

    for (0..512) |trial| {
        const d: usize = if (trial % 17 == 0) 0 else if (trial % 19 == 0) std.math.maxInt(usize) else rand.intRangeAtMost(usize, 1, 500_000);
        const n: usize = if (trial % 23 == 0) 0 else if (trial % 29 == 0) std.math.maxInt(usize) else rand.intRangeAtMost(usize, 1, 1_500_000);
        const v1: usize = if (trial % 31 == 0) std.math.maxInt(usize) else rand.intRangeAtMost(usize, 0, 500_000);
        const v2: usize = if (v1 == std.math.maxInt(usize)) v1 else v1 + rand.intRangeAtMost(usize, 0, 50_000);
        const cal = RequestTokenCalibration{
            .request = .{ .serialized_bytes = @max(1, d *| 4), .text_tokens = d, .estimated_input_tokens = d, .opaque_bytes = 64 },
            .exact_input_tokens = n,
            .ratio_only = true,
        };
        const s1 = scaleClamped(v1, cal);
        const s2 = scaleClamped(v2, cal);
        if (d > 0 and n > 0 and d <= 500_000 and n <= 1_500_000 and v1 <= 500_000 and v2 <= 550_000) {
            try std.testing.expect(s1 >= (v1 + 1) / 2);
            try std.testing.expect(s1 <= v1 * 2);
            try std.testing.expect(s2 >= s1);
            const post = RequestCost{ .serialized_bytes = @max(1, v1 * 4), .text_tokens = v1, .estimated_input_tokens = v1, .opaque_bytes = 0 };
            try std.testing.expect(cal.applies(post));
            try std.testing.expectEqual(@max(1, s1), calibrateProviderRequest(post, cal).estimated_input_tokens);
            var post_img = post;
            post_img.image_identity = img_id;
            try std.testing.expect(!cal.applies(post_img));
            var anchor = cal;
            anchor.ratio_only = false;
            anchor.request.image_identity = img_id;
            post_img.opaque_bytes = 64;
            const img_out = calibrateProviderRequest(post_img, anchor).estimated_input_tokens;
            const img_want = @max(1, if (v1 >= d) n +| (v1 - d) else n -| (d - v1));
            try std.testing.expectEqual(img_want, img_out);
        }
    }
}
