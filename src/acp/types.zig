const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const build_options = @import("build_options");
const jsonrpc = @import("jsonrpc.zig");
const core_types = @import("../core/shared/types.zig");
const io_mod = @import("../core/shared/io.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const writeJsonStr = jsonrpc.writeJsonStr;

pub const MessageIdBuffer = [32]u8;

pub fn generateMessageId(storage: *MessageIdBuffer) []const u8 {
    var random_bytes: [16]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    storage.* = std.fmt.bytesToHex(random_bytes, .lower);
    return storage;
}

pub const protocol_version: u32 = 1;

/// Returns the borrowed value at `_meta.fx.<key>` on an ACP params object.
/// fx reads and writes its protocol extensions under that one namespace.
pub fn fxMetaField(object: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const meta = object.get("_meta") orelse return null;
    if (meta != .object) return null;
    const fx = meta.object.get("fx") orelse return null;
    if (fx != .object) return null;
    return fx.object.get(key);
}

/// Returns `_meta.fx.<key>` when it is a JSON boolean.
pub fn fxMetaBool(object: std.json.ObjectMap, key: []const u8) ?bool {
    const value = fxMetaField(object, key) orelse return null;
    return if (value == .bool) value.bool else null;
}

/// Returns `_meta.fx.<key>` when it is a JSON integer.
pub fn fxMetaInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = fxMetaField(object, key) orelse return null;
    return if (value == .integer) value.integer else null;
}

const model_recovery_update_prefix = "{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"fx\":{\"modelResponseRecovery\":";

/// What a session load reports for a request an earlier fx process was
/// running when it stopped.
/// `_meta.fx.modelResponseRecovery`: the recovery module's shape, as in
/// `fx ask --json` (decision 38). Null clears the client's status.
pub fn writeModelRecoveryInfoUpdate(
    writer: *std.Io.Writer,
    status: ?core_types.RouteRecoveryStatus,
) !void {
    try writer.writeAll(model_recovery_update_prefix);
    const recovery = status orelse {
        try writer.writeAll("null}}}");
        return;
    };
    var label_buf: [core_types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try recovery.report(&label_buf).writeJson(writer);
    try writer.writeAll("}}}");
}

pub const StopReason = enum {
    end_turn,
    max_output_tokens,
    max_model_turns,
    refused,
    cancelled,
    /// The host gave the turn a time to stop at, and it stopped before its
    /// next model request with the turn kept open for a later resume.
    yielded,

    pub fn jsonString(self: StopReason) []const u8 {
        return switch (self) {
            .end_turn => "end_turn",
            .max_output_tokens => "max_output_tokens",
            .max_model_turns => "max_model_turns",
            .refused => "refused",
            .cancelled => "cancelled",
            .yielded => "yielded",
        };
    }
};

/// Who reads a prompt response. ACP v1 clients get the protocol's stop
/// reasons; libfx keeps the names its result type documents
/// (`tests/tla/acp/AcpStopReasons.tla` AcpStopReasonValid, LibfxKeepsNames).
pub const PromptProtocol = enum {
    acp,
    libfx,

    pub fn of(minimal_kernel: bool) PromptProtocol {
        return if (minimal_kernel) .libfx else .acp;
    }

    fn stopReasonString(self: PromptProtocol, reason: StopReason) []const u8 {
        if (self == .libfx) return reason.jsonString();
        return switch (reason) {
            .max_output_tokens => "max_tokens",
            .max_model_turns => "max_turn_requests",
            .refused => "refusal",
            .end_turn, .cancelled, .yielded => reason.jsonString(),
        };
    }
};

pub const ToolCallKind = enum {
    read,
    edit,
    delete,
    move,
    search,
    execute,
    think,
    fetch,
    other,

    pub fn jsonString(self: ToolCallKind) []const u8 {
        return switch (self) {
            .read => "read",
            .edit => "edit",
            .delete => "delete",
            .move => "move",
            .search => "search",
            .execute => "execute",
            .think => "think",
            .fetch => "fetch",
            .other => "other",
        };
    }
};

pub const ToolCallStatus = enum {
    pending,
    in_progress,
    completed,
    failed,

    pub fn jsonString(self: ToolCallStatus) []const u8 {
        return switch (self) {
            .pending => "pending",
            .in_progress => "in_progress",
            .completed => "completed",
            .failed => "failed",
        };
    }
};

pub fn writeSessionUpdate(w: *std.Io.Writer, session_id: []const u8, update_json: []const u8) !void {
    try w.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, w);
    try w.writeAll(",\"update\":");
    try w.writeAll(update_json);
    try w.writeAll("}");
}

/// The text of one `agent_message_chunk` or `agent_thought_chunk`, never
/// empty. An empty chunk shows nothing, so a client gets none from any
/// sender: each sender turns its text into a `ChunkText` with `of` and sends
/// nothing when that gives null, and the two writers take only this.
pub const ChunkText = struct {
    bytes: []const u8,

    /// The chunk for `text`, or null when `text` is empty.
    pub fn of(text: []const u8) ?ChunkText {
        if (text.len == 0) return null;
        return .{ .bytes = text };
    }
};

pub fn writeAgentMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: ChunkText) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text.bytes, w);
    try w.writeAll("}}");
}

/// ACP v1 Session Notice: shown to the user, never part of the session's
/// history. Only for a client that advertised `session.notices`.
pub fn writeNotice(w: *std.Io.Writer, severity: []const u8, title: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"notice\",\"severity\":");
    try writeJsonStr(severity, w);
    try w.writeAll(",\"title\":");
    try writeJsonStr(title, w);
    try w.writeByte('}');
}

test "writeNotice writes an ACP v1 notice update" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeNotice(&out.writer, "info", "A \"quoted\" title");
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"notice\",\"severity\":\"info\",\"title\":\"A \\\"quoted\\\" title\"}", out.written());
}

pub fn writeAgentThoughtChunk(w: *std.Io.Writer, text: ChunkText) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text.bytes, w);
    try w.writeAll("}}");
}

pub fn writeUserMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

pub fn writeUserImageChunk(
    w: *std.Io.Writer,
    message_id: []const u8,
    media_type: []const u8,
    bytes: []const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"image\",\"data\":\"");
    try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(w, bytes);
    try w.writeAll("\",\"mimeType\":");
    try writeJsonStr(media_type, w);
    try w.writeAll("}}");
}

/// Host-facing identity of a tool call, sent as `_meta.fx.toolCall` so
/// clients never need to match on tool names.
pub const ToolCallMeta = struct {
    /// fx's own discovery or bookkeeping step, which hosts may hide.
    internal: bool = false,
    /// The MCP server and its own tool name, for MCP tool calls.
    mcp: ?struct { server: []const u8, tool: []const u8 } = null,
};

fn writeToolCallMeta(w: *std.Io.Writer, meta: ToolCallMeta) !void {
    try w.writeAll(",\"_meta\":{\"fx\":{\"toolCall\":{\"internal\":");
    try w.writeAll(if (meta.internal) "true" else "false");
    if (meta.mcp) |mcp| {
        try w.writeAll(",\"mcp\":{\"server\":");
        try writeJsonStr(mcp.server, w);
        try w.writeAll(",\"tool\":");
        try writeJsonStr(mcp.tool, w);
        try w.writeByte('}');
    }
    try w.writeAll("}}}");
}

pub fn writeToolCall(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    name: []const u8,
    title: []const u8,
    kind: ToolCallKind,
    status: ToolCallStatus,
    raw_input: ?std.json.Value,
    meta: ToolCallMeta,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"name\":");
    try writeJsonStr(name, w);
    try w.writeAll(",\"title\":");
    try writeJsonStr(title, w);
    try w.writeAll(",\"kind\":");
    try writeJsonStr(kind.jsonString(), w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(status.jsonString(), w);
    if (raw_input) |value| {
        if (jsonrpc.exceedsValueDepth(value)) {
            debug_trace.logf("acp", "tool call rawInput left out call_id={s} reason=nests deeper than {d} levels", .{ tool_call_id, jsonrpc.max_value_depth });
        } else {
            try w.writeAll(",\"rawInput\":");
            try text_utils.writeJsonCompact(value, w);
        }
    }
    try writeToolCallMeta(w, meta);
    try w.writeAll("}");
}

pub fn writeToolCallUpdate(w: *std.Io.Writer, tool_call_id: []const u8, status: ToolCallStatus, content_text: ?[]const u8) !void {
    try writeToolCallUpdateWithCommandResult(w, tool_call_id, status, content_text, null);
}

fn writeToolCallUpdateWithCommandResult(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    status: ToolCallStatus,
    content_text: ?[]const u8,
    command_result_json: ?[]const u8,
) !void {
    try writeTitledToolCallUpdate(w, tool_call_id, status, content_text, command_result_json, null);
}

pub fn writeTitledToolCallUpdate(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    status: ToolCallStatus,
    content_text: ?[]const u8,
    command_result_json: ?[]const u8,
    title: ?[]const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(status.jsonString(), w);
    if (title) |value| {
        try w.writeAll(",\"title\":");
        try writeJsonStr(value, w);
    }
    if (content_text) |text| {
        try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
        try writeJsonStr(text, w);
        try w.writeAll("}}]");
    }
    if (command_result_json) |json| {
        try w.writeAll(",\"command_result\":");
        try w.writeAll(json);
    }
    try w.writeAll("}");
}

/// A command's status line only (`fx session status`), as `_meta.fx.status`
/// on its shell call's card, with no `status`, so a card that already shows
/// its end is not reopened. ACP v1 allows `_meta` on every object, so a
/// client that does not read it shows nothing new. Empty clears the line.
pub fn writeToolCallStatusMeta(w: *std.Io.Writer, tool_call_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"fx\":{\"status\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}}");
}

test "a command's status line is a tool call update with only _meta.fx.status" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeToolCallStatusMeta(&out.writer, "call_1", "linking \"3/7\"");
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_1\",\"_meta\":{\"fx\":{\"status\":\"linking \\\"3/7\\\"\"}}}", out.written());
}

/// Title only: renames the call's row, as a history page does once it finds
/// the call that saved the output a read row reads.
pub fn writeToolCallTitleUpdate(w: *std.Io.Writer, tool_call_id: []const u8, title: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"title\":");
    try writeJsonStr(title, w);
    try w.writeAll("}");
}

/// Content only: the client keeps the status it already has for the call.
pub fn writeToolCallContentUpdate(w: *std.Io.Writer, tool_call_id: []const u8, content_text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(content_text, w);
    try w.writeAll("}}]}");
}

pub const GoogleLoginMethods = enum {
    none,
    key_only,
    plan_and_key,
};

const AgentCapabilities = struct {
    image_prompts: bool,
    /// Accepts client `mcpServers` on session setup.
    mcp_servers: bool = true,
    /// Accepts steering prompts through `session/prompt` during a turn.
    steering: bool = false,
    /// Accepts a client system prompt on `session/new` in append mode.
    system_prompt: bool = false,
    /// Serves `type: "acp"` MCP servers over this connection.
    mcp_over_acp: bool = false,
    /// Speaks MCP's HTTP+SSE transport (2024-11-05), which fx's MCP engine doesn't.
    mcp_sse: bool = true,
    /// Sends a load's history in pages when the client asks
    /// (`src/acp/history_pages.zig`).
    history_pages: bool = false,
    /// The client runs terminal auth methods
    /// (`clientCapabilities.auth.terminal`, or `_meta.terminal-auth` in
    /// clients that predate that field).
    terminal_auth: bool = false,
    /// Explicit Google terminal auth methods offered for local Google sessions
    /// to clients that support terminal auth.
    google_login: GoogleLoginMethods = .none,
    session_usage: bool = false,
};

/// The sign-in a client runs in a terminal. Its args follow the base
/// invocation, so a client that appends them runs `fx acp login`, and one
/// that replaces the args runs `fx login`.
pub const terminal_auth_method_id = "terminal-login";
pub const google_plan_auth_method_id = "google";
pub const google_api_key_auth_method_id = "google-api-key";

pub fn writeInitializeResponse(w: *std.Io.Writer, capabilities: AgentCapabilities) !void {
    const mcp_servers = if (capabilities.mcp_servers) "true" else "false";
    try w.writeAll("{\"protocolVersion\":");
    try w.print("{d}", .{protocol_version});
    try w.writeAll(",\"agentCapabilities\":{");
    try w.writeAll("\"loadSession\":true,");
    try w.print("\"promptCapabilities\":{{\"image\":{s},\"audio\":false,\"embeddedContext\":true}},", .{if (capabilities.image_prompts) "true" else "false"});
    try w.print("\"mcpCapabilities\":{{\"http\":{s},\"sse\":{s},\"acp\":{s}}},", .{
        mcp_servers,
        if (capabilities.mcp_servers and capabilities.mcp_sse) "true" else "false",
        if (capabilities.mcp_over_acp) "true" else "false",
    });
    try w.writeAll("\"sessionCapabilities\":{\"list\":{},\"resume\":{},\"close\":{}");
    if (capabilities.system_prompt) try w.writeAll(",\"systemPrompt\":{}");
    try w.writeByte('}');
    try w.print(",\"_meta\":{{\"fx\":{{\"steering\":{s}", .{if (capabilities.steering) "true" else "false"});
    if (capabilities.session_usage) try w.writeAll(",\"sessionUsage\":true");
    if (capabilities.history_pages) try w.writeAll(",\"historyPages\":true");
    try w.writeAll("}}");
    try w.writeAll("},\"agentInfo\":{\"name\":\"fx\",\"title\":\"fx\",\"version\":");
    try writeJsonStr(build_options.app_version, w);
    try w.writeAll("},");
    try w.writeAll("\"authMethods\":");
    if (capabilities.google_login != .none) {
        try w.writeByte('[');
        if (capabilities.google_login == .plan_and_key) try w.writeAll(
            \\{"type":"terminal","id":"google","name":"Sign in with Google (AI Ultra)","args":["login","google"]},
        );
        try w.writeAll(
            \\{"type":"terminal","id":"google-api-key","name":"Gemini API key","args":["login","google","--api-key"]}]
        );
    } else if (capabilities.terminal_auth) {
        try w.writeAll("[{\"id\":\"");
        try w.writeAll(terminal_auth_method_id);
        try w.writeAll("\",\"name\":\"Log in from the terminal\",\"description\":\"Run fx login in a terminal to choose a provider and sign in.\",\"type\":\"terminal\",\"args\":[\"login\"]}]");
    } else {
        try w.writeAll("[]");
    }
    try w.writeByte('}');
}

pub fn writePromptResponse(w: *std.Io.Writer, reason: StopReason, protocol: PromptProtocol) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    try w.writeAll("}");
}

/// How a steering `session/prompt` fared in the turn that received it.
pub const SteeringDelivery = enum {
    absorbed,
    dropped,
};

/// Answers a steering prompt with its receiving turn's stop reason. Usage is
/// reported once, on the response to the prompt that started the turn.
pub fn writeSteeringPromptResponse(
    w: *std.Io.Writer,
    reason: StopReason,
    delivery: SteeringDelivery,
    protocol: PromptProtocol,
) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    try w.writeAll(",\"_meta\":{\"fx\":{\"steering\":");
    try writeJsonStr(@tagName(delivery), w);
    try w.writeAll("}}}");
}

/// Replays delivered steering where the agent inserted it into the turn. A
/// libfx steer carries the input id its host gave it.
pub fn writeSteeringUserMessageChunk(
    w: *std.Io.Writer,
    message_id: []const u8,
    text: []const u8,
    request_id: ?jsonrpc.RequestId,
    input_id: ?[]const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("},\"_meta\":{\"fx\":{\"steering\":{\"requestId\":");
    try jsonrpc.Writer.writeId(w, request_id);
    if (input_id) |id| {
        try w.writeAll(",\"inputId\":");
        try writeJsonStr(id, w);
    }
    try w.writeAll("}}}}");
}

test "steering replay carries a libfx input id only when it has one" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeSteeringUserMessageChunk(&out.writer, "m1", "use tabs", .{ .integer = 4 }, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"m1\",\"content\":{\"type\":\"text\",\"text\":\"use tabs\"},\"_meta\":{\"fx\":{\"steering\":{\"requestId\":4}}}}",
        out.written(),
    );
    out.clearRetainingCapacity();
    try writeSteeringUserMessageChunk(&out.writer, "m2", "be brief", null, "s1");
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"m2\",\"content\":{\"type\":\"text\",\"text\":\"be brief\"},\"_meta\":{\"fx\":{\"steering\":{\"requestId\":null,\"inputId\":\"s1\"}}}}",
        out.written(),
    );
}

pub fn writePromptResponseWithUsage(
    w: *std.Io.Writer,
    reason: StopReason,
    usage: core_types.Usage,
    protocol: PromptProtocol,
) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    switch (protocol) {
        .acp => {
            // ACP v1 `Usage` requires totalTokens, inputTokens, and outputTokens.
            // Omit `usage` when either count is absent rather than emitting an
            // invalid object.
            if (usage.input_tokens) |input| if (usage.output_tokens) |output| {
                const total = input +| output;
                try w.print(",\"usage\":{{\"totalTokens\":{d},\"inputTokens\":{d},\"outputTokens\":{d}", .{ total, input, output });
                if (usage.cache_read_tokens) |value| try w.print(",\"cachedReadTokens\":{d}", .{value});
                if (usage.cache_write_tokens) |value| try w.print(",\"cachedWriteTokens\":{d}", .{value});
                if (usage.reasoning_tokens) |value| try w.print(",\"thoughtTokens\":{d}", .{value});
                try w.writeByte('}');
            };
            try w.writeByte('}');
        },
        .libfx => {
            try w.writeAll(",\"usage\":{");
            var first = true;
            inline for (.{
                .{ "inputTokens", usage.input_tokens },
                .{ "outputTokens", usage.output_tokens },
                .{ "cacheReadTokens", usage.cache_read_tokens },
                .{ "cacheWriteTokens", usage.cache_write_tokens },
                .{ "reasoningTokens", usage.reasoning_tokens },
            }) |field| {
                if (field[1]) |value| {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try writeJsonStr(field[0], w);
                    try w.print(":{d}", .{value});
                }
            }
            try w.writeAll("}}");
        },
    }
}

pub fn writeAvailableCommandsUpdate(w: *std.Io.Writer, commands_json: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"available_commands_update\",\"availableCommands\":");
    try w.writeAll(commands_json);
    try w.writeAll("}");
}

pub fn writeSessionInfoUpdate(w: *std.Io.Writer, title: []const u8, updated_at: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"session_info_update\",\"title\":");
    try writeJsonStr(title, w);
    try w.writeAll(",\"updatedAt\":");
    try writeJsonStr(updated_at, w);
    try w.writeAll("}");
}

pub fn writeUsageUpdate(w: *std.Io.Writer, used: u64, size: u64) !void {
    try w.print("{{\"sessionUpdate\":\"usage_update\",\"used\":{d},\"size\":{d}}}", .{ used, size });
}

/// Lifecycle state of a context compaction in ACP v1's `compaction_update`.
pub const CompactionStatus = enum { in_progress, completed, failed, cancelled };

/// Random 64-bit nonce (16 lowercase hex chars) scoped to one open of an ACP
/// session, keeping live `compactionId` values unique across `session/resume`
/// and reconnects (`tests/tla/acp/AcpCompaction.tla` LiveIdsUnique).
pub const CompactionNonceBuffer = [16]u8;

/// Holds both replay ids (`compaction-<usize>`) and live ids
/// (`compaction-<usize>-<16-hex-nonce>`): 11 + 20 + 1 + 16 = 48 bytes.
pub const CompactionIdBuffer = [48]u8;

pub fn generateCompactionNonce(storage: *CompactionNonceBuffer) void {
    var random_bytes: [8]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    storage.* = std.fmt.bytesToHex(random_bytes, .lower);
}

/// ACP v1 `compaction_update`, sent only when the client advertised
/// `session.compaction`. fx omits `summary` because its summary is written for
/// the model and the terminal app does not show it either.
pub fn writeCompactionUpdate(
    w: *std.Io.Writer,
    compaction_id: []const u8,
    status: CompactionStatus,
    error_text: ?[]const u8,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"compaction_update\",\"compactionId\":");
    try writeJsonStr(compaction_id, w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(@tagName(status), w);
    if (error_text) |text| {
        try w.writeAll(",\"error\":");
        try writeJsonStr(text, w);
    }
    try w.writeByte('}');
}

/// The id of a saved compaction on `session/load` replay.
pub fn writeCompactionId(buf: []u8, number: usize) ![]const u8 {
    return std.mem.print(buf, "compaction-{d}", .{number});
}

/// The id of a live compaction in an open session, unique across reconnects.
pub fn writeLiveCompactionId(buf: []u8, number: usize, nonce: *const CompactionNonceBuffer) ![]const u8 {
    return std.mem.print(buf, "compaction-{d}-{s}", .{ number, nonce });
}

test "writeAgentMessageChunk produces valid json" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeAgentMessageChunk(&out.writer, "message-1", ChunkText.of("Hello world").?);
    const expected = "{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"message-1\",\"content\":{\"type\":\"text\",\"text\":\"Hello world\"}}";
    try std.testing.expectEqualStrings(expected, out.writer.buffered());
}

test "a chunk's text is never empty" {
    try std.testing.expect(ChunkText.of("") == null);
    try std.testing.expectEqualStrings(" ", ChunkText.of(" ").?.bytes);
}

test "writeToolCall leaves out a rawInput nested 257 levels deep" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 2 * 257);
    defer alloc.free(text);
    @memset(text[0..257], '[');
    @memset(text[257..], ']');
    var raw_input = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer raw_input.deinit();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCall(&out.writer, "call_001", "read_file", "Reading file", .read, .pending, raw_input.value, .{});
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "rawInput") == null);
    const frame = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer frame.deinit();
}

test "writeToolCall produces valid json" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var raw_input = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"path\":\"README.md\"}",
        .{},
    );
    defer raw_input.deinit();

    try writeToolCall(
        &out.writer,
        "call_001",
        "read_file",
        "Reading file",
        .read,
        .pending,
        raw_input.value,
        .{},
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const tool_call_meta = parsed.value.object.get("_meta").?.object.get("fx").?.object.get("toolCall").?.object;
    try std.testing.expect(!tool_call_meta.get("internal").?.bool);
    try std.testing.expect(tool_call_meta.get("mcp") == null);

    try std.testing.expectEqualStrings("call_001", parsed.value.object.get("toolCallId").?.string);
    try std.testing.expectEqualStrings("read_file", parsed.value.object.get("name").?.string);
    try std.testing.expectEqualStrings("read", parsed.value.object.get("kind").?.string);
    try std.testing.expectEqualStrings(
        "README.md",
        parsed.value.object.get("rawInput").?.object.get("path").?.string,
    );
}

test "writePromptResponse produces valid json" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writePromptResponse(&out.writer, .end_turn, .acp);
    try std.testing.expectEqualStrings("{\"stopReason\":\"end_turn\"}", out.writer.buffered());
}

test "prompt responses send ACP stop reasons and keep libfx's names" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { reason: StopReason, acp: []const u8, libfx: []const u8 }{
        .{ .reason = .end_turn, .acp = "end_turn", .libfx = "end_turn" },
        .{ .reason = .max_output_tokens, .acp = "max_tokens", .libfx = "max_output_tokens" },
        .{ .reason = .max_model_turns, .acp = "max_turn_requests", .libfx = "max_model_turns" },
        .{ .reason = .refused, .acp = "refusal", .libfx = "refused" },
        .{ .reason = .cancelled, .acp = "cancelled", .libfx = "cancelled" },
        .{ .reason = .yielded, .acp = "yielded", .libfx = "yielded" },
    };
    comptime std.debug.assert(cases.len == std.enums.values(StopReason).len);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (cases) |case| {
        for ([_]PromptProtocol{ .acp, .libfx }) |protocol| {
            const expected = if (protocol == .acp) case.acp else case.libfx;

            out.clearRetainingCapacity();
            try writePromptResponse(&out.writer, case.reason, protocol);
            const plain = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer plain.deinit();
            try std.testing.expectEqualStrings(expected, plain.value.object.get("stopReason").?.string);

            out.clearRetainingCapacity();
            try writePromptResponseWithUsage(&out.writer, case.reason, .{ .input_tokens = 3, .output_tokens = 2 }, protocol);
            const used = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer used.deinit();
            try std.testing.expectEqualStrings(expected, used.value.object.get("stopReason").?.string);
            try std.testing.expectEqual(@as(i64, 3), used.value.object.get("usage").?.object.get("inputTokens").?.integer);
            if (protocol == .acp) {
                try std.testing.expectEqual(@as(i64, 5), used.value.object.get("usage").?.object.get("totalTokens").?.integer);
            } else {
                try std.testing.expect(used.value.object.get("usage").?.object.get("totalTokens") == null);
            }

            for ([_]SteeringDelivery{ .absorbed, .dropped }) |delivery| {
                out.clearRetainingCapacity();
                try writeSteeringPromptResponse(&out.writer, case.reason, delivery, protocol);
                const steered = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
                defer steered.deinit();
                try std.testing.expectEqualStrings(expected, steered.value.object.get("stopReason").?.string);
                try std.testing.expectEqualStrings(
                    @tagName(delivery),
                    steered.value.object.get("_meta").?.object.get("fx").?.object.get("steering").?.string,
                );
            }
        }
    }
    try std.testing.expectEqual(PromptProtocol.libfx, PromptProtocol.of(true));
    try std.testing.expectEqual(PromptProtocol.acp, PromptProtocol.of(false));
}

test "writePromptResponseWithUsage sends ACP Usage fields and keeps libfx's names" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    const full: core_types.Usage = .{
        .input_tokens = 120,
        .output_tokens = 45,
        .cache_read_tokens = 80,
        .cache_write_tokens = 10,
        .reasoning_tokens = 15,
    };

    try writePromptResponseWithUsage(&out.writer, .end_turn, full, .acp);
    try std.testing.expectEqualStrings(
        "{\"stopReason\":\"end_turn\",\"usage\":{\"totalTokens\":165,\"inputTokens\":120,\"outputTokens\":45,\"cachedReadTokens\":80,\"cachedWriteTokens\":10,\"thoughtTokens\":15}}",
        out.written(),
    );

    out.clearRetainingCapacity();
    try writePromptResponseWithUsage(&out.writer, .end_turn, full, .libfx);
    try std.testing.expectEqualStrings(
        "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":120,\"outputTokens\":45,\"cacheReadTokens\":80,\"cacheWriteTokens\":10,\"reasoningTokens\":15}}",
        out.written(),
    );

    // ACP omits `usage` when required counts are absent; libfx keeps `{}`.
    for ([_]core_types.Usage{
        .{},
        .{ .input_tokens = 10 },
        .{ .output_tokens = 5 },
    }) |incomplete| {
        out.clearRetainingCapacity();
        try writePromptResponseWithUsage(&out.writer, .cancelled, incomplete, .acp);
        try std.testing.expectEqualStrings("{\"stopReason\":\"cancelled\"}", out.written());
    }

    out.clearRetainingCapacity();
    try writePromptResponseWithUsage(&out.writer, .cancelled, .{}, .libfx);
    try std.testing.expectEqualStrings("{\"stopReason\":\"cancelled\",\"usage\":{}}", out.written());

    // totalTokens saturates on overflow instead of wrapping.
    out.clearRetainingCapacity();
    try writePromptResponseWithUsage(
        &out.writer,
        .end_turn,
        .{ .input_tokens = std.math.maxInt(u64), .output_tokens = 1 },
        .acp,
    );
    try std.testing.expectEqualStrings(
        "{\"stopReason\":\"end_turn\",\"usage\":{\"totalTokens\":18446744073709551615,\"inputTokens\":18446744073709551615,\"outputTokens\":1}}",
        out.written(),
    );
}

test "StopReason jsonString values" {
    try std.testing.expectEqualStrings("end_turn", StopReason.end_turn.jsonString());
    try std.testing.expectEqualStrings("cancelled", StopReason.cancelled.jsonString());
    try std.testing.expectEqualStrings("max_output_tokens", StopReason.max_output_tokens.jsonString());
    try std.testing.expectEqualStrings("yielded", StopReason.yielded.jsonString());
}

test "ToolCallKind jsonString values" {
    try std.testing.expectEqualStrings("read", ToolCallKind.read.jsonString());
    try std.testing.expectEqualStrings("edit", ToolCallKind.edit.jsonString());
    try std.testing.expectEqualStrings("execute", ToolCallKind.execute.jsonString());
    try std.testing.expectEqualStrings("search", ToolCallKind.search.jsonString());
    try std.testing.expectEqualStrings("fetch", ToolCallKind.fetch.jsonString());
    try std.testing.expectEqualStrings("other", ToolCallKind.other.jsonString());
}

test "ToolCallStatus jsonString values" {
    try std.testing.expectEqualStrings("pending", ToolCallStatus.pending.jsonString());
    try std.testing.expectEqualStrings("in_progress", ToolCallStatus.in_progress.jsonString());
    try std.testing.expectEqualStrings("completed", ToolCallStatus.completed.jsonString());
    try std.testing.expectEqualStrings("failed", ToolCallStatus.failed.jsonString());
}

test "writeToolCallUpdate with content" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallUpdate(&out.writer, "call_002", .completed, "File written successfully");
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"tool_call_update\"") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"completed\"") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "File written successfully") != null);
}

test "writeToolCallUpdate can include structured command result" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeToolCallUpdateWithCommandResult(
        &out.writer,
        "call_002",
        .completed,
        "exit_code=0\n<stdout>\nok\n</stdout>\n",
        "{\"kind\":\"command\",\"command\":\"printf ok\",\"cwd\":\"/tmp\",\"exit_code\":0,\"signal\":null,\"timed_out\":false,\"stdout_bytes\":2,\"stderr_bytes\":0,\"truncated\":false}",
    );
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("tool_call_update", parsed.value.object.get("sessionUpdate").?.string);
    const command_result = parsed.value.object.get("command_result").?.object;
    try std.testing.expectEqualStrings("command", command_result.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 0), command_result.get("exit_code").?.integer);
    try std.testing.expect(parsed.value.object.get("content") != null);
}

test "writeToolCallUpdate without content" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallUpdate(&out.writer, "call_003", .in_progress, null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"in_progress\"") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "content") == null);
}

test "writeToolCallContentUpdate omits the status and keeps the content" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallContentUpdate(&out.writer, "call_004", "LATE_STDOUT");
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();

    const update = parsed.value.object;
    try std.testing.expectEqualStrings("tool_call_update", update.get("sessionUpdate").?.string);
    try std.testing.expectEqualStrings("call_004", update.get("toolCallId").?.string);
    try std.testing.expect(update.get("status") == null);
    const block = update.get("content").?.array.items[0].object.get("content").?.object;
    try std.testing.expectEqualStrings("text", block.get("type").?.string);
    try std.testing.expectEqualStrings("LATE_STDOUT", block.get("text").?.string);
}

test "writeInitializeResponse contains required fields" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, .{ .image_prompts = true, .steering = true, .system_prompt = true, .mcp_over_acp = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();

    const agent_capabilities = parsed.value.object.get("agentCapabilities").?.object;
    const mcp_capabilities = agent_capabilities.get("mcpCapabilities").?.object;
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"protocolVersion\":1") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"loadSession\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"name\":\"fx\"") != null);
    try std.testing.expectEqualStrings(
        build_options.app_version,
        parsed.value.object.get("agentInfo").?.object.get("version").?.string,
    );
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"image\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"list\":{}") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"resume\":{}") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"close\":{}") != null);
    try std.testing.expect(mcp_capabilities.get("http").?.bool);
    try std.testing.expect(mcp_capabilities.get("sse").?.bool);
    try std.testing.expect(mcp_capabilities.get("acp").?.bool);
    const session_capabilities = agent_capabilities.get("sessionCapabilities").?.object;
    try std.testing.expectEqual(@as(usize, 0), session_capabilities.get("systemPrompt").?.object.count());
    const fx_meta = agent_capabilities.get("_meta").?.object.get("fx").?.object;
    try std.testing.expect(fx_meta.get("steering").?.bool);
}

test "writeInitializeResponse offers the terminal login a client can run" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, .{ .image_prompts = true, .terminal_auth = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const methods = parsed.value.object.get("authMethods").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), methods.len);
    const method = methods[0].object;
    try std.testing.expectEqualStrings(terminal_auth_method_id, method.get("id").?.string);
    try std.testing.expectEqualStrings("terminal", method.get("type").?.string);
    try std.testing.expectEqualStrings("login", method.get("args").?.array.items[0].string);
    try std.testing.expect(method.get("name").?.string.len > 0);
}

test "writeInitializeResponse offers no auth method to a client that runs no terminal auth" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, .{ .image_prompts = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("authMethods").?.array.items.len);
}

test "writeInitializeResponse offers explicit Google terminal auth methods" {
    const alloc = std.testing.allocator;
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeInitializeResponse(&out.writer, .{
            .image_prompts = true,
            .terminal_auth = true,
            .google_login = .plan_and_key,
            .session_usage = true,
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
        defer parsed.deinit();
        const methods = parsed.value.object.get("authMethods").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), methods.len);
        try std.testing.expectEqualStrings(google_plan_auth_method_id, methods[0].object.get("id").?.string);
        try std.testing.expectEqualStrings(google_api_key_auth_method_id, methods[1].object.get("id").?.string);
        const fx_meta = parsed.value.object.get("agentCapabilities").?.object.get("_meta").?.object.get("fx").?.object;
        try std.testing.expect(fx_meta.get("sessionUsage").?.bool);
    }
    {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeInitializeResponse(&out.writer, .{
            .image_prompts = true,
            .terminal_auth = true,
            .google_login = .key_only,
        });
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
        defer parsed.deinit();
        const methods = parsed.value.object.get("authMethods").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), methods.len);
        try std.testing.expectEqualStrings(google_api_key_auth_method_id, methods[0].object.get("id").?.string);
    }
}

test "writeInitializeResponse withholds MCP transports a host rejects" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, .{ .image_prompts = false, .mcp_servers = false });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const mcp_capabilities = parsed.value.object.get("agentCapabilities").?.object.get("mcpCapabilities").?.object;
    try std.testing.expect(!mcp_capabilities.get("http").?.bool);
    try std.testing.expect(!mcp_capabilities.get("sse").?.bool);
}

test "writeToolCall separates MCP server and tool identity" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCall(&out.writer, "call_mcp", "mcp_mini_browser_eval", "Evaluate JavaScript", .other, .pending, null, .{
        .mcp = .{ .server = "mini", .tool = "browser_eval" },
    });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Evaluate JavaScript", parsed.value.object.get("title").?.string);
    const meta = parsed.value.object.get("_meta").?.object.get("fx").?.object.get("toolCall").?.object;
    try std.testing.expect(!meta.get("internal").?.bool);
    try std.testing.expectEqualStrings("mini", meta.get("mcp").?.object.get("server").?.string);
    try std.testing.expectEqualStrings("browser_eval", meta.get("mcp").?.object.get("tool").?.string);
}

test "writeUserMessageChunk produces valid json" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeUserMessageChunk(&out.writer, "message-2", "User says hello");
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"user_message_chunk\"") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "User says hello") != null);
}

test "writeUsageUpdate reports context used and size" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeUsageUpdate(&out.writer, 8, 128_000);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"usage_update\",\"used\":8,\"size\":128000}",
        out.writer.buffered(),
    );
}

test "writeSessionUpdate wraps update with sessionId" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeSessionUpdate(&out.writer, "sess_123", "{\"sessionUpdate\":\"test\"}");
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"sessionId\":\"sess_123\"") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"sessionUpdate\":\"test\"") != null);
}

test "model recovery info update wraps the shared report and is clearable" {
    // The report's shape is `types.zig` "recovery reports write the shape fx
    // ask and ACP share"; this pins the ACP envelope around it.
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelRecoveryInfoUpdate(&out.writer, .{
        .kind = .waiting,
        .text = core_types.testRecoveryText("Gateway error · retrying in 8s (try 5) · 1m 12s"),
        .attempt = 4,
    });
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"fx\":{\"modelResponseRecovery\":{\"state\":\"waiting\",\"attempt\":4,\"message\":\"Gateway error · retrying in 8s (try 5) · 1m 12s\"}}}}",
        out.writer.buffered(),
    );

    out.writer.end = 0;
    try writeModelRecoveryInfoUpdate(&out.writer, null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"modelResponseRecovery\":null") != null);
}

test "writeCompactionUpdate writes ACP v1 compaction_update without summary" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var id: CompactionIdBuffer = undefined;
    try writeCompactionUpdate(&out.writer, try writeCompactionId(&id, 2), .in_progress, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-2\",\"status\":\"in_progress\"}",
        out.written(),
    );
    out.clearRetainingCapacity();
    const nonce: CompactionNonceBuffer = "0123456789abcdef".*;
    try writeCompactionUpdate(&out.writer, try writeLiveCompactionId(&id, 2, &nonce), .completed, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-2-0123456789abcdef\",\"status\":\"completed\"}",
        out.written(),
    );
    out.clearRetainingCapacity();
    try writeCompactionUpdate(&out.writer, try writeCompactionId(&id, 2), .failed, "Compaction \"failed\".");
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-2\",\"status\":\"failed\",\"error\":\"Compaction \\\"failed\\\".\"}",
        out.written(),
    );
    var generated: CompactionNonceBuffer = undefined;
    generateCompactionNonce(&generated);
    try std.testing.expectEqual(@as(usize, 16), generated.len);
    for (generated) |ch| try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
}
