//! ACP v1 messages and the `sh.fx` keys fx adds to them, as fx writes them.
//! It imports only std and the rest of `src/protocol/`, so clients in other
//! repositories can build it without fx (`scripts/check-protocol-boundary.sh`).
//! Messages built from fx's own types are in `src/protocol/libfx/fx_messages.zig`.
const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const sh_fx = @import("../fx/sh_fx.zig");

const writeJsonStr = jsonrpc.writeJsonStr;

pub const MessageIdBuffer = [32]u8;

/// Room for `turn-{turn}-{index}` with both numbers at their largest.
pub const ReplayMessageIdBuffer = [46]u8;

/// The id of a replayed message: its turn's number in the session log and
/// its place among that turn's replayed messages, so every load gives a
/// saved message the same id.
pub fn writeReplayMessageId(storage: *ReplayMessageIdBuffer, turn: u64, index: usize) []const u8 {
    return std.mem.print(storage, "turn-{d}-{d}", .{ turn, index }) catch unreachable;
}

pub const protocol_version: u32 = 1;

/// Returns the borrowed value at `_meta[key]` on an ACP object, where `key` is
/// an `sh.fx/` key from `src/protocol/spec/sh-fx.md`.
pub fn metaField(object: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const meta = object.get("_meta") orelse return null;
    if (meta != .object) return null;
    return meta.object.get(key);
}

/// Returns `_meta[key]` when it is a JSON boolean.
pub fn metaBool(object: std.json.ObjectMap, key: []const u8) ?bool {
    const value = metaField(object, key) orelse return null;
    return if (value == .bool) value.bool else null;
}

/// Returns `_meta[key]` when it is a JSON integer.
pub fn metaInteger(object: std.json.ObjectMap, key: []const u8) ?i64 {
    const value = metaField(object, key) orelse return null;
    return if (value == .integer) value.integer else null;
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

    pub fn stopReasonString(self: PromptProtocol, reason: StopReason) []const u8 {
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

pub fn writeAgentMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

/// An agent text chunk that carries a context notice: `_meta` marks it as one for a client that lists
/// `sh.fx/contextNotice`.
pub fn writeContextNoticeChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("},\"_meta\":{\"sh.fx/contextNotice\":{}}}");
}

/// The `sh.fx/fxText` value of a text or notice fx wrote: its kind, and for a restart the id of the
/// message whose text the restart drops, when there is one.
pub const FxTextMeta = struct {
    kind: sh_fx.FxTextKind,
    /// A session notice's topic, such as `served model`.
    topic: ?[]const u8 = null,
    replaces_message_id: ?[]const u8 = null,
};

fn writeFxTextMeta(w: *std.Io.Writer, meta: FxTextMeta) !void {
    try w.writeAll("\"_meta\":{");
    try writeFxTextEntry(w, meta);
    try w.writeByte('}');
}

/// The `"sh.fx/fxText":{...}` entry of a `_meta` object.
fn writeFxTextEntry(w: *std.Io.Writer, meta: FxTextMeta) !void {
    try w.writeAll("\"sh.fx/fxText\":{\"kind\":");
    try writeJsonStr(meta.kind.jsonName(), w);
    if (meta.topic) |topic| {
        try w.writeAll(",\"topic\":");
        try writeJsonStr(topic, w);
    }
    if (meta.replaces_message_id) |id| {
        try w.writeAll(",\"replacesMessageId\":");
        try writeJsonStr(id, w);
    }
    try w.writeByte('}');
}

/// A context notice's agent text chunk for a client that lists both `sh.fx/contextNotice` and
/// `sh.fx/fxText`: the older mark, and the notice's kind beside it.
pub fn writeContextNoticeFxTextChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8, meta: FxTextMeta) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("},\"_meta\":{\"sh.fx/contextNotice\":{},");
    try writeFxTextEntry(w, meta);
    try w.writeAll("}}");
}

/// An agent text chunk that carries text fx wrote: `_meta` names its kind for a client that lists
/// `sh.fx/fxText`.
pub fn writeFxTextChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8, meta: FxTextMeta) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("},");
    try writeFxTextMeta(w, meta);
    try w.writeByte('}');
}

/// A reply's text chunk whose `content.text` lost escape sequences: `_meta` carries the chunk's raw
/// text, which can hold terminal control sequences, for a client that lists `sh.fx/rawText`.
pub fn writeRawTextChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8, raw: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("},\"_meta\":{\"sh.fx/rawText\":{\"text\":");
    try writeJsonStr(raw, w);
    try w.writeAll("}}}");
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

/// An ACP v1 notice about text fx wrote: its `_meta` names the topic for a client that lists
/// `sh.fx/fxText`.
pub fn writeFxTextNotice(w: *std.Io.Writer, severity: []const u8, title: []const u8, meta: FxTextMeta) !void {
    try w.writeAll("{\"sessionUpdate\":\"notice\",\"severity\":");
    try writeJsonStr(severity, w);
    try w.writeAll(",\"title\":");
    try writeJsonStr(title, w);
    try w.writeByte(',');
    try writeFxTextMeta(w, meta);
    try w.writeByte('}');
}

test "writeNotice writes an ACP v1 notice update" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeNotice(&out.writer, "info", "A \"quoted\" title");
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"notice\",\"severity\":\"info\",\"title\":\"A \\\"quoted\\\" title\"}", out.written());
}

pub fn writeAgentThoughtChunk(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeAll("}}");
}

pub fn writeUserMessageChunk(w: *std.Io.Writer, message_id: []const u8, text: []const u8) !void {
    try writeUserMessageChunkFrom(w, message_id, text, null);
}

/// A user message chunk. With `client`, its `_meta` names the client that sent the prompt.
pub fn writeUserMessageChunkFrom(w: *std.Io.Writer, message_id: []const u8, text: []const u8, client: ?u64) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeByte('}');
    try writeClientMeta(w, client);
    try w.writeByte('}');
}

pub fn writeUserImageChunk(
    w: *std.Io.Writer,
    message_id: []const u8,
    media_type: []const u8,
    bytes: []const u8,
) !void {
    try writeUserImageChunkFrom(w, message_id, media_type, bytes, null);
}

/// A user image chunk. With `client`, its `_meta` names the client that sent the prompt.
pub fn writeUserImageChunkFrom(
    w: *std.Io.Writer,
    message_id: []const u8,
    media_type: []const u8,
    bytes: []const u8,
    client: ?u64,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"image\",\"data\":\"");
    try std.base64.standard.Encoder.encodeWriter(w, bytes);
    try w.writeAll("\",\"mimeType\":");
    try writeJsonStr(media_type, w);
    try w.writeByte('}');
    try writeClientMeta(w, client);
    try w.writeByte('}');
}

/// The `_meta` that names the client which sent a prompt or a steer, as `sh.fx/client`.
/// Writes nothing for a null `client`.
pub fn writeClientMeta(w: *std.Io.Writer, client: ?u64) !void {
    const id = client orelse return;
    try w.print(",\"_meta\":{{\"sh.fx/client\":\"c{d}\"}}", .{id});
}

/// Host-facing identity of a tool call, sent as `sh.fx/toolCall` to a client
/// that lists it, so clients never need to match on tool names.
pub const ToolCallMeta = struct {
    /// fx's own discovery or bookkeeping step, which hosts may hide.
    internal: bool = false,
    /// The MCP server and its own tool name, for MCP tool calls.
    mcp: ?struct { server: []const u8, tool: []const u8 } = null,
    /// What a front end needs to draw the card as fx's terminal does, for a
    /// client that also lists `sh.fx/toolPresentation`.
    presentation: ?ToolPresentation = null,
};

/// A tool card's presentation in `sh.fx/toolCall`, for a client that lists
/// `sh.fx/toolPresentation`. Each field is left out when it is null.
pub const ToolPresentation = struct {
    /// A card for a call whose arguments still stream, before the call
    /// starts; the authoritative card that `replaces` it follows.
    provisional: bool = false,
    /// What the call does, as fx's terminal names it, such as `read` or `command`.
    activity: ?[]const u8 = null,
    /// The cards one step started after its text, under one header.
    group: ?[]const u8 = null,
    /// The `toolCallId` of the provisional card this card takes the place of.
    replaces: ?[]const u8 = null,
    /// What the call works on, such as a file, a command, or a search.
    target: ?[]const u8 = null,
    /// The file the call reads or changes, or its target, as fx resolved it.
    path: ?[]const u8 = null,
    /// Where an admitted shell command runs: `local`, `remote` or `isolated`.
    placement: ?[]const u8 = null,
    /// The call's tool is a dynamic tool fx offered that its MCP host had when fx described the call.
    mcp_tool_available: bool = false,
    /// The display target fx resolved for the call, with its secrets masked, whenever it has one.
    display_target: ?[]const u8 = null,
    /// On a provisional card: the tool the model invoked, when the card shows the call as
    /// another one, such as `toolbox` for a toolbox run shown as the tool it runs.
    invoked_tool: ?[]const u8 = null,
    /// On a provisional card: the label the model's provider gave the call when its arguments
    /// ended, with its secrets masked. It can hold control bytes.
    provider_label: ?[]const u8 = null,
    /// `malformedJson` or `nonObjectJson` when the call's arguments were not JSON or not an
    /// object; left out when they were valid.
    argument_integrity: ?[]const u8 = null,
};

/// Writes `presentation`'s fields, each after a comma unless `first` and nothing came before it.
fn writeToolPresentation(w: *std.Io.Writer, presentation: ToolPresentation, first: bool) !void {
    var wrote_any = !first;
    if (presentation.provisional) {
        try w.writeAll(if (wrote_any) ",\"provisional\":true" else "\"provisional\":true");
        wrote_any = true;
    }
    inline for (.{ "activity", "group", "replaces", "target", "path", "placement" }) |field| {
        if (@field(presentation, field)) |value| {
            if (wrote_any) try w.writeByte(',');
            wrote_any = true;
            try w.writeAll("\"" ++ field ++ "\":");
            try writeJsonStr(value, w);
        }
    }
    inline for (.{ .{ "invoked_tool", "invokedTool" }, .{ "provider_label", "providerLabel" }, .{ "display_target", "displayTarget" }, .{ "argument_integrity", "argumentIntegrity" } }) |field| {
        if (@field(presentation, field[0])) |value| {
            if (wrote_any) try w.writeByte(',');
            wrote_any = true;
            try w.writeAll("\"" ++ field[1] ++ "\":");
            try writeJsonStr(value, w);
        }
    }
    if (presentation.mcp_tool_available) try w.writeAll(if (wrote_any) ",\"mcpToolAvailable\":true" else "\"mcpToolAvailable\":true");
}

/// The update that gives a card new facts of its presentation, such as the
/// target a provisional card's arguments name once they stream in, for a
/// client that lists `sh.fx/toolPresentation`.
pub fn writeToolPresentationUpdate(w: *std.Io.Writer, tool_call_id: []const u8, presentation: ToolPresentation) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{");
    try writeToolPresentation(w, presentation, true);
    try w.writeAll("}}}");
}

/// One row of a file change's `preview` or `review` in `sh.fx/toolCall`'s `diff`: `op` is
/// `context`, `add`, `remove`, or `elision`, and an elision's `count` says how many lines it
/// leaves out, when fx knows.
/// Writes `"<name>":` and a text from the system, such as a resolved path, which can hold
/// bytes that are not UTF-8. `writeJsonStr` keeps the text valid UTF-8, and when the bytes are
/// not UTF-8, `"<name>Base64":` also carries the bytes themselves, so a client can open or
/// group the file as fx's terminal does (R-S14c2-draw X180).
pub fn writeSystemTextField(w: *std.Io.Writer, comptime name: []const u8, bytes: []const u8) !void {
    try w.writeAll("\"" ++ name ++ "\":");
    try writeJsonStr(bytes, w);
    if (std.unicode.utf8ValidateSlice(bytes)) return;
    try w.writeAll(",\"" ++ name ++ "Base64\":\"");
    try std.base64.standard.Encoder.encodeWriter(w, bytes);
    try w.writeByte('"');
}

test "a system text is valid UTF-8 JSON, and only bytes that are not UTF-8 get a copy" {
    const Case = struct { bytes: []const u8, json: []const u8 };
    const cases = [_]Case{
        .{ .bytes = "/w/plain.txt", .json = "\"p\":\"/w/plain.txt\"" },
        .{ .bytes = "/w/caf\xc3\xa9", .json = "\"p\":\"/w/caf\xc3\xa9\"" },
        .{ .bytes = "a\xc3", .json = "\"p\":\"a\\\\xc3\",\"pBase64\":\"YcM=\"" },
        .{ .bytes = "\xed\xa0\x80", .json = "\"p\":\"\\\\xed\\\\xa0\\\\x80\",\"pBase64\":\"7aCA\"" },
        .{ .bytes = "\x1b\"\xff\xc3\xa9", .json = "\"p\":\"\\u001b\\\"\\\\xff\xc3\xa9\",\"pBase64\":\"GyL/w6k=\"" },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeSystemTextField(&out.writer, "p", case.bytes);
        try std.testing.expectEqualStrings(case.json, out.written());
        try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    }
}

pub fn writeDiffRow(w: *std.Io.Writer, op: []const u8, old_line: ?u32, new_line: ?u32, text: []const u8, count: ?usize) !void {
    try w.writeAll("{\"op\":");
    try writeJsonStr(op, w);
    if (old_line) |line| try w.print(",\"oldLine\":{d}", .{line});
    if (new_line) |line| try w.print(",\"newLine\":{d}", .{line});
    if (count) |lines| try w.print(",\"count\":{d}", .{lines});
    try w.writeAll(",\"text\":");
    try writeJsonStr(text, w);
    try w.writeByte('}');
}

/// A running call's progress, as facts, for a client that lists
/// `sh.fx/toolPresentation`: a web fetch's phase and URL, or a web search's
/// query and how many results it got.
pub const ToolProgress = struct {
    /// `fetching`, `converting`, `searching`, or `resultsReceived`.
    phase: []const u8,
    url: ?[]const u8 = null,
    query: ?[]const u8 = null,
    results: ?usize = null,
};

/// The update that gives a running card its progress, as facts.
pub fn writeToolProgressUpdate(w: *std.Io.Writer, tool_call_id: []const u8, progress: ToolProgress) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{\"progress\":{\"phase\":");
    try writeJsonStr(progress.phase, w);
    inline for (.{ "url", "query" }) |field| {
        if (@field(progress, field)) |value| {
            try w.writeAll(",\"" ++ field ++ "\":");
            try writeJsonStr(value, w);
        }
    }
    if (progress.results) |count| try w.print(",\"results\":{d}", .{count});
    try w.writeAll("}}}}");
}

/// How a tool call ended, as facts, for a client that lists
/// `sh.fx/toolPresentation`: the client words the row itself. Each field is
/// left out when it is null or false.
pub const ToolOutcome = struct {
    /// `completed`, `denied`, `cancelled`, `failed`, or `deferred`.
    kind: []const u8,
    /// A fact beyond the kind, such as `timedOut` or `autoDenied`.
    reason: ?[]const u8 = null,
    /// Why fx did not run the call, beside the reason `notExecuted`, such as `targetChanged`.
    cause: ?[]const u8 = null,
    exit_code: ?i64 = null,
    signal: ?u32 = null,
    /// The tool's own text about the end, such as why it failed.
    message: ?[]const u8 = null,
    /// A shell call's notice lines, joined by newlines, as core keeps them for a person
    /// (`shell_result_notice.visibleNotice`).
    notice: ?[]const u8 = null,
    invalid_fields: ?usize = null,
    /// A shell check found its command ended.
    command_ended: bool = false,
    fetch: ?ToolFetch = null,
    search: ?ToolSearch = null,
    subagent: ?ToolSubagent = null,
    /// The call's tool is a dynamic tool fx offered that its MCP host had when fx described the call's end.
    mcp_tool_available: bool = false,
    /// The name under which fx saved a `shell` call's whole output in the session's store, as
    /// `sh.fx/commandResult`'s `outputFile` names it, and the saved file's size.
    output_file: ?[]const u8 = null,
    output_framed_bytes: ?usize = null,
    /// fx could not save a `shell` call's whole output, so no `output_file` names it.
    output_unavailable: bool = false,
    /// The name under which fx saved a large result whole in the session's store.
    result_file: ?[]const u8 = null,
    /// The name under which fx saved a denied or cancelled command's output in the session's store.
    artifact_file: ?[]const u8 = null,
    /// The saved call a `read_tool_result` call reopened.
    opened_record: ?ToolOpenedRecord = null,
    /// The call's result as fx's terminal keeps it for its row and Ctrl+O, or its first part
    /// when the rest follows in updates of their own. Null when that result is empty.
    result_text: ?[]const u8 = null,
};

/// What a finished `subagent` call's result says when fx's terminal shows it before fx
/// settles the call's end, for a client that lists `sh.fx/toolPresentation`.
pub const ToolPreview = struct {
    /// `completed` or `failed`.
    kind: []const u8,
    /// The result's `error_code`, as the result writes it.
    error_code: ?[]const u8 = null,
    subagent: ?ToolSubagent = null,
};

/// The update that carries a card's `preview`.
pub fn writeToolPreviewUpdate(w: *std.Io.Writer, tool_call_id: []const u8, preview: ToolPreview) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{\"preview\":{\"kind\":");
    try writeJsonStr(preview.kind, w);
    if (preview.error_code) |code| {
        try w.writeAll(",\"errorCode\":");
        try writeJsonStr(code, w);
    }
    if (preview.subagent) |subagent| try writeToolSubagent(w, subagent);
    try w.writeAll("}}}}");
}

/// The saved call a `read_tool_result` call reopened: what the call did (`read`, `search`,
/// `run`, `fetch`, `edit`, `write`, or `mcp`) and the one argument that names it, with its
/// secrets masked.
pub const ToolOpenedRecord = struct {
    kind: []const u8,
    target: []const u8,
};

/// What a web fetch got.
pub const ToolFetch = struct {
    url: []const u8,
    bytes: u64,
    http_status: u16,
    duration_ms: u64,
    cache_hit: bool,
    /// `stored` or `unavailable`, or null when fx kept no artifact.
    artifact: ?[]const u8 = null,
};

/// How many searches a web search ran, and for how long.
pub const ToolSearch = struct {
    searches: u32,
    duration_ms: u64,
};

/// What a `subagent` call's result says, as the facts fx's terminal words the
/// call's row from. Each field is left out when the result does not say it.
pub const ToolSubagent = struct {
    ok: ?bool = null,
    /// The subagents a successful result lists.
    roster: ?[]const []const u8 = null,
    /// Where a message went: `queued`, `applied`, or `notApplied`.
    delivery: ?[]const u8 = null,
    /// The subagent still runs.
    pending: bool = false,
    /// The call started its subagent.
    started: bool = false,
    status: ?ToolSubagentStatus = null,
};

/// The subagent's session title, model, effort and context use when its turn ended.
pub const ToolSubagentStatus = struct {
    title: ?[]const u8 = null,
    model: []const u8,
    effort: []const u8,
    input_tokens: u64,
    context_window: ?u32 = null,
};

fn writeToolSubagent(w: *std.Io.Writer, subagent: ToolSubagent) !void {
    try w.writeAll(",\"subagent\":{");
    var comma = false;
    if (subagent.ok) |ok| {
        try w.writeAll(if (ok) "\"ok\":true" else "\"ok\":false");
        comma = true;
    }
    if (subagent.roster) |names| {
        try w.writeAll(if (comma) ",\"roster\":[" else "\"roster\":[");
        for (names, 0..) |name, index| {
            if (index > 0) try w.writeByte(',');
            try writeJsonStr(name, w);
        }
        try w.writeByte(']');
        comma = true;
    }
    if (subagent.delivery) |delivery| {
        try w.writeAll(if (comma) ",\"delivery\":" else "\"delivery\":");
        try writeJsonStr(delivery, w);
        comma = true;
    }
    if (subagent.pending) {
        try w.writeAll(if (comma) ",\"pending\":true" else "\"pending\":true");
        comma = true;
    }
    if (subagent.started) {
        try w.writeAll(if (comma) ",\"started\":true" else "\"started\":true");
        comma = true;
    }
    if (subagent.status) |status| {
        try w.writeAll(if (comma) ",\"status\":{" else "\"status\":{");
        if (status.title) |title| {
            try w.writeAll("\"title\":");
            try writeJsonStr(title, w);
            try w.writeByte(',');
        }
        try w.writeAll("\"model\":");
        try writeJsonStr(status.model, w);
        try w.writeAll(",\"effort\":");
        try writeJsonStr(status.effort, w);
        try w.print(",\"inputTokens\":{d}", .{status.input_tokens});
        if (status.context_window) |window| try w.print(",\"contextWindow\":{d}", .{window});
        try w.writeByte('}');
    }
    try w.writeByte('}');
}

/// The update that gives a tool card its outcome, for a client that lists
/// `sh.fx/toolPresentation`: how the call ended, as facts, and the path fx
/// resolved for it.
pub fn writeToolOutcomeUpdate(w: *std.Io.Writer, tool_call_id: []const u8, outcome: ToolOutcome, path: ?[]const u8, result_text_continues: bool) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{\"outcome\":{\"kind\":");
    try writeJsonStr(outcome.kind, w);
    if (outcome.reason) |reason| {
        try w.writeAll(",\"reason\":");
        try writeJsonStr(reason, w);
    }
    if (outcome.cause) |cause| {
        try w.writeAll(",\"cause\":");
        try writeJsonStr(cause, w);
    }
    if (outcome.exit_code) |code| try w.print(",\"exitCode\":{d}", .{code});
    if (outcome.signal) |signal| try w.print(",\"signal\":{d}", .{signal});
    if (outcome.message) |message| {
        try w.writeAll(",\"message\":");
        try writeJsonStr(message, w);
    }
    if (outcome.notice) |notice| {
        try w.writeAll(",\"notice\":");
        try writeJsonStr(notice, w);
    }
    if (outcome.invalid_fields) |count| try w.print(",\"invalidFields\":{d}", .{count});
    if (outcome.command_ended) try w.writeAll(",\"commandEnded\":true");
    if (outcome.fetch) |fetch| {
        try w.writeAll(",\"fetch\":{\"url\":");
        try writeJsonStr(fetch.url, w);
        try w.print(",\"bytes\":{d},\"httpStatus\":{d},\"durationMs\":{d},\"cacheHit\":{s}", .{ fetch.bytes, fetch.http_status, fetch.duration_ms, if (fetch.cache_hit) "true" else "false" });
        if (fetch.artifact) |artifact| {
            try w.writeAll(",\"artifact\":");
            try writeJsonStr(artifact, w);
        }
        try w.writeByte('}');
    }
    if (outcome.search) |search| try w.print(",\"search\":{{\"searches\":{d},\"durationMs\":{d}}}", .{ search.searches, search.duration_ms });
    if (outcome.subagent) |subagent| try writeToolSubagent(w, subagent);
    if (outcome.mcp_tool_available) try w.writeAll(",\"mcpToolAvailable\":true");
    if (outcome.output_file) |name| {
        try w.writeAll(",\"outputFile\":");
        try writeJsonStr(name, w);
    }
    if (outcome.output_framed_bytes) |bytes| try w.print(",\"outputFramedBytes\":{d}", .{bytes});
    if (outcome.output_unavailable) try w.writeAll(",\"outputUnavailable\":true");
    inline for (.{ .{ "result_file", "resultFile" }, .{ "artifact_file", "artifactFile" } }) |field| {
        if (@field(outcome, field[0])) |name| {
            try w.writeAll(",\"" ++ field[1] ++ "\":");
            try writeJsonStr(name, w);
        }
    }
    if (outcome.opened_record) |record| {
        try w.writeAll(",\"openedRecord\":{\"kind\":");
        try writeJsonStr(record.kind, w);
        try w.writeAll(",\"target\":");
        try writeJsonStr(record.target, w);
        try w.writeByte('}');
    }
    if (outcome.result_text) |text| {
        try w.writeAll(",\"resultText\":");
        try writeJsonStr(text, w);
    }
    try w.writeByte('}');
    if (path) |value| {
        try w.writeByte(',');
        try writeSystemTextField(w, "path", value);
    }
    if (result_text_continues) try w.writeAll(",\"resultTextContinues\":true");
    try w.writeAll("}}}");
}

fn writeToolCallMeta(w: *std.Io.Writer, meta: ToolCallMeta) !void {
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{\"internal\":");
    try w.writeAll(if (meta.internal) "true" else "false");
    if (meta.mcp) |mcp| {
        try w.writeAll(",\"mcp\":{\"server\":");
        try writeJsonStr(mcp.server, w);
        try w.writeAll(",\"tool\":");
        try writeJsonStr(mcp.tool, w);
        try w.writeByte('}');
    }
    if (meta.presentation) |presentation| try writeToolPresentation(w, presentation, false);
    try w.writeAll("}}");
}

/// Returns whether it left out `raw_input`, which it does when the value
/// nests deeper than `jsonrpc.max_value_depth`, since std.json.Stringify
/// cannot write it. The call is still written, without the input.
pub fn writeToolCall(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    name: []const u8,
    title: []const u8,
    kind: ToolCallKind,
    status: ToolCallStatus,
    raw_input: ?std.json.Value,
    /// Null for a client that doesn't list `sh.fx/toolCall`.
    meta: ?ToolCallMeta,
) !bool {
    var raw_input_left_out = false;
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
            raw_input_left_out = true;
        } else {
            try w.writeAll(",\"rawInput\":");
            try jsonrpc.writeJsonValue(value, w);
        }
    }
    if (meta) |value| try writeToolCallMeta(w, value);
    try w.writeAll("}");
    return raw_input_left_out;
}

pub fn writeToolCallUpdate(w: *std.Io.Writer, tool_call_id: []const u8, status: ToolCallStatus, content_text: ?[]const u8) !void {
    try writeToolCallUpdateWithCommandResult(w, tool_call_id, status, content_text, null);
}

/// A shell call's result, as `sh.fx/commandResult` carries it. The fields
/// keep fx's own snake_case names; `writeCommandResultMeta` writes them in
/// camelCase. Borrowed.
pub const CommandResult = struct {
    command: []const u8,
    cwd: []const u8,
    exit_code: ?i64 = null,
    signal: ?u32 = null,
    timed_out: bool = false,
    termination_indeterminate: bool = false,
    output_incomplete: bool = false,
    duration_ms: ?u64 = null,
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    truncated: bool = false,
    output_file: ?[]const u8 = null,
    stdout_file: ?[]const u8 = null,
    stderr_file: ?[]const u8 = null,
};

/// `sh.fx/commandResult` in an update's `_meta`, in camelCase. Values the
/// command runner doesn't know, such as the exit code of a command a signal
/// stopped, are left out, and so are `terminationIndeterminate` and
/// `outputIncomplete` when they are false.
fn writeCommandResultMeta(w: *std.Io.Writer, result: CommandResult) !void {
    try w.writeAll(",\"_meta\":{\"sh.fx/commandResult\":{\"command\":");
    try writeJsonStr(result.command, w);
    try w.writeAll(",\"cwd\":");
    try writeJsonStr(result.cwd, w);
    if (result.exit_code) |code| try w.print(",\"exitCode\":{d}", .{code});
    if (result.signal) |signal| try w.print(",\"signal\":{d}", .{signal});
    try w.writeAll(if (result.timed_out) ",\"timedOut\":true" else ",\"timedOut\":false");
    if (result.termination_indeterminate) try w.writeAll(",\"terminationIndeterminate\":true");
    if (result.output_incomplete) try w.writeAll(",\"outputIncomplete\":true");
    if (result.duration_ms) |ms| try w.print(",\"durationMs\":{d}", .{ms});
    try w.print(",\"stdoutBytes\":{d},\"stderrBytes\":{d}", .{ result.stdout_bytes, result.stderr_bytes });
    try w.writeAll(if (result.truncated) ",\"truncated\":true" else ",\"truncated\":false");
    inline for (.{ .{ "outputFile", "output_file" }, .{ "stdoutFile", "stdout_file" }, .{ "stderrFile", "stderr_file" } }) |field| {
        if (@field(result, field[1])) |path| {
            try w.writeAll(",\"" ++ field[0] ++ "\":");
            try writeJsonStr(path, w);
        }
    }
    try w.writeAll("}}");
}

/// A shell call's `tool_call_update`. `command_result` is null for a client
/// that doesn't list `sh.fx/commandResult`, which gets standard ACP only.
pub fn writeToolCallUpdateWithCommandResult(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    status: ToolCallStatus,
    content_text: ?[]const u8,
    command_result: ?CommandResult,
) !void {
    try writeToolCallUpdateWithDiff(w, tool_call_id, status, null, content_text, command_result);
}

/// A file a tool call changes, whole before and after, as ACP v1's `diff`
/// tool call content. Borrowed.
pub const ToolDiff = struct {
    /// Absolute.
    path: []const u8,
    /// Null when the call creates the file.
    old_text: ?[]const u8,
    new_text: []const u8,
};

/// The most bytes each side of a diff may hold. A bigger file's call keeps
/// only its text.
pub const max_tool_diff_side_bytes = 1 << 20;

/// The most bytes a diff may take as JSON writes it. JSON can write a
/// control byte six times longer than it is, and fx's own reader drops a
/// frame over 8 MiB, so a diff past this budget is left out too, and the
/// call keeps only its text (X165).
pub const max_tool_diff_wire_bytes = 6 << 20;

/// Whether `diff` can go to the client: each side within the limit, and
/// UTF-8, as JSON text must be.
pub fn toolDiffFits(diff: ToolDiff) bool {
    if (diff.new_text.len > max_tool_diff_side_bytes or !std.unicode.utf8ValidateSlice(diff.new_text)) return false;
    if (diff.old_text) |old| {
        if (old.len > max_tool_diff_side_bytes or !std.unicode.utf8ValidateSlice(old)) return false;
    }
    var counter: std.Io.Writer.Discarding = .init(&.{});
    writeDiffContent(&counter.writer, diff) catch return false;
    return counter.fullCount() <= max_tool_diff_wire_bytes;
}

pub fn writeDiffContent(w: *std.Io.Writer, diff: ToolDiff) !void {
    try w.writeAll("{\"type\":\"diff\",\"path\":");
    try writeJsonStr(diff.path, w);
    try w.writeAll(",\"oldText\":");
    if (diff.old_text) |text| try writeJsonStr(text, w) else try w.writeAll("null");
    try w.writeAll(",\"newText\":");
    try writeJsonStr(diff.new_text, w);
    try w.writeByte('}');
}

/// A `tool_call_update` whose content is `diff`, when given, and then the
/// text. An update's content replaces the call's, so a call's last update
/// carries its diff (`tests/tla/acp/AcpToolDiffs.tla` DiffKept).
pub fn writeToolCallUpdateWithDiff(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    status: ToolCallStatus,
    diff: ?ToolDiff,
    content_text: ?[]const u8,
    command_result: ?CommandResult,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"status\":");
    try writeJsonStr(status.jsonString(), w);
    if (diff != null or content_text != null) {
        try w.writeAll(",\"content\":[");
        if (diff) |value| try writeDiffContent(w, value);
        if (content_text) |text| {
            if (diff != null) try w.writeByte(',');
            try w.writeAll("{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
            try writeJsonStr(text, w);
            try w.writeAll("}}");
        }
        try w.writeByte(']');
    }
    if (command_result) |result| try writeCommandResultMeta(w, result);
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

/// A command output's update for a client that lists `sh.fx/toolPresentation`: the content
/// every client gets, and in `sh.fx/toolCall` the stream the chunk came on and, when its text
/// differs from the command's bytes, those bytes in base64.
pub fn writeToolCallOutputUpdate(w: *std.Io.Writer, tool_call_id: []const u8, content_text: []const u8, stream: []const u8, raw_base64: ?[]const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(content_text, w);
    try w.writeAll("}}],\"_meta\":{\"sh.fx/toolCall\":{\"output\":{\"stream\":");
    try writeJsonStr(stream, w);
    if (raw_base64) |raw| {
        try w.writeAll(",\"rawBase64\":");
        try writeJsonStr(raw, w);
    }
    try w.writeAll("}}}}");
}

/// The update that says a call's command output ended, for a client that lists
/// `sh.fx/toolPresentation`: no content, and `complete` in `sh.fx/toolCall`'s `output`.
pub fn writeToolOutputCompleteUpdate(w: *std.Io.Writer, tool_call_id: []const u8) !void {
    try w.writeAll("{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":");
    try writeJsonStr(tool_call_id, w);
    try w.writeAll(",\"_meta\":{\"sh.fx/toolCall\":{\"output\":{\"complete\":true}}}}");
}

/// The leader socket's answer, written as `_meta["sh.fx/leader"]`: this
/// process's pid and the sessions it leads.
pub const LeaderMeta = struct {
    pid: i64,
    sessions: []const []const u8,
};

pub const AgentCapabilities = struct {
    image_prompts: bool,
    /// Writes `promptCapabilities`, and `mcpCapabilities` and `sessionCapabilities` below.
    prompt_object: bool = true,
    mcp_object: bool = true,
    session_object: bool = true,
    /// Accepts client `mcpServers` on session setup.
    mcp_servers: bool = true,
    /// The extensions fx lists in `agentCapabilities._meta`.
    extensions: sh_fx.Set = .empty,
    /// Deletes saved sessions through ACP's `session/delete`.
    session_delete: bool = false,
    /// Answers ACP's unstable `session/status`.
    session_status: bool = false,
    /// Accepts a client system prompt on `session/new` in append mode.
    system_prompt: bool = false,
    /// Serves `type: "acp"` MCP servers over this connection.
    mcp_over_acp: bool = false,
    /// Speaks MCP's HTTP+SSE transport (2024-11-05), which fx's MCP engine doesn't.
    mcp_sse: bool = true,
    /// Set only by the leader socket, so it can answer with its pid and the
    /// sessions it leads. Stdio leaves it null, and its answer is unchanged.
    leader: ?LeaderMeta = null,
    /// The caller's connection number, written as `sh.fx/clientId` (`c<number>`) in the answer's
    /// top-level `_meta`. Null leaves the key out.
    client_id: ?u64 = null,
};

/// What a host serves over `initialize`. `answerCapabilities` turns it into the values an answer
/// writes, so a host names only what it serves: an unserved capability is left out, and its ACP
/// default (no image, no MCP server, no session list) applies.
pub const Served = struct {
    image_prompts: bool = false,
    /// The `promptCapabilities` object is written. A host that serves no prompt leaves it out.
    prompt_object: bool = false,
    /// The `mcpCapabilities` object is written.
    mcp_object: bool = false,
    mcp_servers: bool = false,
    mcp_sse: bool = false,
    mcp_over_acp: bool = false,
    /// The `sessionCapabilities` object is written (list, resume, and close with it).
    session_object: bool = false,
    system_prompt: bool = false,
    session_delete: bool = false,
    session_status: bool = false,
    extensions: sh_fx.Set = .empty,
};

/// The capability values a host with `served` answers `initialize` with. The leader entry and the
/// caller's client id are per connection, so the caller gives them.
pub fn answerCapabilities(served: Served, leader: ?LeaderMeta, client_id: ?u64) AgentCapabilities {
    return .{
        .image_prompts = served.image_prompts,
        .prompt_object = served.prompt_object,
        .mcp_object = served.mcp_object,
        .mcp_servers = served.mcp_servers,
        .mcp_sse = served.mcp_sse,
        .mcp_over_acp = served.mcp_over_acp,
        .session_object = served.session_object,
        .system_prompt = served.system_prompt,
        .session_delete = served.session_delete,
        .session_status = served.session_status,
        .extensions = served.extensions,
        .leader = leader,
        .client_id = client_id,
    };
}

/// The answer to `initialize`. `agent_version` is fx's version, sent in `agentInfo`.
pub fn writeInitializeResponse(w: *std.Io.Writer, agent_version: []const u8, capabilities: AgentCapabilities) !void {
    try w.writeAll("{\"protocolVersion\":");
    try w.print("{d}", .{protocol_version});
    try w.writeAll(",\"agentCapabilities\":{\"loadSession\":true");
    if (capabilities.prompt_object) {
        try w.print(",\"promptCapabilities\":{{\"image\":{s},\"audio\":false,\"embeddedContext\":true}}", .{if (capabilities.image_prompts) "true" else "false"});
    }
    if (capabilities.mcp_object) {
        try w.print(",\"mcpCapabilities\":{{\"http\":{s},\"sse\":{s},\"acp\":{s}}}", .{
            if (capabilities.mcp_servers) "true" else "false",
            if (capabilities.mcp_servers and capabilities.mcp_sse) "true" else "false",
            if (capabilities.mcp_over_acp) "true" else "false",
        });
    }
    if (capabilities.session_object) {
        try w.writeAll(",\"sessionCapabilities\":{\"list\":{},\"resume\":{},\"close\":{}");
        if (capabilities.system_prompt) try w.writeAll(",\"systemPrompt\":{}");
        if (capabilities.session_delete) try w.writeAll(",\"delete\":{}");
        if (capabilities.session_status) try w.writeAll(",\"status\":{}");
        try w.writeByte('}');
    }
    try writeExtensionList(w, capabilities.extensions);
    try w.writeAll("},\"agentInfo\":{\"name\":\"fx\",\"title\":\"fx\",\"version\":");
    try writeJsonStr(agent_version, w);
    try w.writeAll("},");
    try w.writeAll("\"authMethods\":[]");
    try writeTopMeta(w, capabilities);
    try w.writeByte('}');
}

/// Writes the result's top-level `_meta`, after `authMethods`, so a client finds it beside the
/// capabilities it reads: the leader socket's entry when there is one, then the caller's client id.
fn writeTopMeta(w: *std.Io.Writer, capabilities: AgentCapabilities) !void {
    if (capabilities.leader == null and capabilities.client_id == null) return;
    try w.writeAll(",\"_meta\":{");
    if (capabilities.leader) |leader| {
        try w.print("\"sh.fx/leader\":{{\"pid\":{d},\"sessions\":[", .{leader.pid});
        for (leader.sessions, 0..) |session_id, index| {
            if (index > 0) try w.writeByte(',');
            try writeJsonStr(session_id, w);
        }
        try w.writeByte(']');
        try w.writeByte('}');
        if (capabilities.client_id != null) try w.writeByte(',');
    }
    if (capabilities.client_id) |client_id| try w.print("\"sh.fx/clientId\":\"c{d}\"", .{client_id});
    try w.writeByte('}');
}

/// Writes fx's extensions as `agentCapabilities._meta`, or nothing when fx
/// lists none. `sh.fx/promptDelivery` names both deliveries fx supports.
fn writeExtensionList(w: *std.Io.Writer, extensions: sh_fx.Set) !void {
    if (extensions.count() == 0) return;
    try w.writeAll(",\"_meta\":{");
    var first = true;
    var it = extensions.iterator();
    while (it.next()) |extension| {
        if (!first) try w.writeByte(',');
        first = false;
        try writeJsonStr(extension.capabilityName(), w);
        try w.writeAll(if (extension == .prompt_delivery) ":{\"steer\":{},\"queue\":{}}" else ":{}");
    }
    try w.writeByte('}');
}

pub fn writePromptResponse(w: *std.Io.Writer, reason: StopReason, protocol: PromptProtocol) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    try w.writeAll("}");
}

/// How a steer ran, as `sh.fx/steeringDelivery`: the running turn took it,
/// or it ran in the next turn, because that turn had stopped taking input or
/// the client stopped it.
pub const SteeringDelivery = enum {
    absorbed,
    next_turn,
};

/// Answers a steering prompt with its receiving turn's stop reason. Usage is
/// reported once, on the response to the prompt that started the turn.
/// `delivery` is null for a client that doesn't list `sh.fx/promptDelivery`.
pub fn writeSteeringPromptResponse(
    w: *std.Io.Writer,
    reason: StopReason,
    delivery: ?SteeringDelivery,
    protocol: PromptProtocol,
) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    if (delivery) |value| {
        try w.writeAll(",\"_meta\":{\"sh.fx/steeringDelivery\":");
        try writeJsonStr(@tagName(value), w);
        try w.writeByte('}');
    }
    try w.writeAll("}");
}

/// Replays delivered steering where the agent inserted it into the turn.
/// `steer_input` adds `sh.fx/steerInput`, with the steer's request id and,
/// for a host's steer, the input id the host gave it. `client` adds
/// `sh.fx/client`, the client that sent the steer.
pub fn writeSteeringUserMessageChunk(
    w: *std.Io.Writer,
    message_id: []const u8,
    text: []const u8,
    request_id: ?jsonrpc.RequestId,
    input_id: ?[]const u8,
    steer_input: bool,
    client: ?u64,
) !void {
    try w.writeAll("{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":");
    try writeJsonStr(message_id, w);
    try w.writeAll(",\"content\":{\"type\":\"text\",\"text\":");
    try writeJsonStr(text, w);
    try w.writeByte('}');
    if (steer_input or client != null) try w.writeAll(",\"_meta\":{");
    if (steer_input) {
        try w.writeAll("\"sh.fx/steerInput\":{\"requestId\":");
        try jsonrpc.writeId(w, request_id);
        if (input_id) |id| {
            try w.writeAll(",\"inputId\":");
            try writeJsonStr(id, w);
        }
        try w.writeByte('}');
    }
    if (client) |id| {
        if (steer_input) try w.writeByte(',');
        try w.print("\"sh.fx/client\":\"c{d}\"", .{id});
    }
    if (steer_input or client != null) try w.writeByte('}');
    try w.writeAll("}");
}

test "steering replay carries a host's input id only when it has one" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeSteeringUserMessageChunk(&out.writer, "m1", "use tabs", .{ .integer = 4 }, null, true, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"m1\",\"content\":{\"type\":\"text\",\"text\":\"use tabs\"},\"_meta\":{\"sh.fx/steerInput\":{\"requestId\":4}}}",
        out.written(),
    );
    out.clearRetainingCapacity();
    try writeSteeringUserMessageChunk(&out.writer, "m2", "be brief", null, "s1", true, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"m2\",\"content\":{\"type\":\"text\",\"text\":\"be brief\"},\"_meta\":{\"sh.fx/steerInput\":{\"requestId\":null,\"inputId\":\"s1\"}}}",
        out.written(),
    );
}

test "steering replay and responses carry no sh.fx key for a client that doesn't list it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeSteeringUserMessageChunk(&out.writer, "m1", "use tabs", .{ .integer = 4 }, null, false, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"user_message_chunk\",\"messageId\":\"m1\",\"content\":{\"type\":\"text\",\"text\":\"use tabs\"}}",
        out.written(),
    );
    out.clearRetainingCapacity();
    try writeSteeringPromptResponse(&out.writer, .end_turn, null, .acp);
    try std.testing.expectEqualStrings("{\"stopReason\":\"end_turn\"}", out.written());
    out.clearRetainingCapacity();
    try writeSteeringPromptResponse(&out.writer, .end_turn, .absorbed, .acp);
    try std.testing.expectEqualStrings("{\"stopReason\":\"end_turn\",\"_meta\":{\"sh.fx/steeringDelivery\":\"absorbed\"}}", out.written());
}

/// The status of a context compaction in ACP v1's `compaction_update`.
pub const CompactionStatus = enum { in_progress, completed, failed, cancelled };

/// ACP v1's `compaction_update`, only for a client that lists
/// `session.compaction`. fx sends no `summary`: the one it keeps is written
/// for the model (`src/protocol/spec/sh-fx.md` "Turn events").
pub fn writeCompactionUpdate(w: *std.Io.Writer, compaction_id: []const u8, status: CompactionStatus, error_text: ?[]const u8) !void {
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

/// The id of a session's n-th saved compaction, live and in a replay.
pub fn writeCompactionId(buf: []u8, number: usize) ![]const u8 {
    return std.mem.print(buf, "compaction-{d}", .{number});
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

test "writeReplayMessageId names a replayed message by its turn and place" {
    var storage: ReplayMessageIdBuffer = undefined;
    try std.testing.expectEqualStrings("turn-3-0", writeReplayMessageId(&storage, 3, 0));
    var largest: ReplayMessageIdBuffer = undefined;
    const id = writeReplayMessageId(&largest, std.math.maxInt(u64), std.math.maxInt(usize));
    try std.testing.expectEqualStrings("turn-18446744073709551615-18446744073709551615", id);
    try std.testing.expectEqual(@as(usize, 46), id.len);
}

test "writeAgentMessageChunk produces valid json" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeAgentMessageChunk(&out.writer, "message-1", "Hello world");
    const expected = "{\"sessionUpdate\":\"agent_message_chunk\",\"messageId\":\"message-1\",\"content\":{\"type\":\"text\",\"text\":\"Hello world\"}}";
    try std.testing.expectEqualStrings(expected, out.writer.buffered());
}

test "writeToolCall leaves out a rawInput nested 257 levels deep, says so, and still writes the call" {
    const alloc = std.testing.allocator;
    const text = try alloc.alloc(u8, 2 * 257);
    defer alloc.free(text);
    @memset(text[0..257], '[');
    @memset(text[257..], ']');
    var raw_input = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer raw_input.deinit();

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.testing.expect(try writeToolCall(&out.writer, "call_001", "read_file", "Reading file", .read, .pending, raw_input.value, .{}));
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "rawInput") == null);
    const frame = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer frame.deinit();
    try std.testing.expectEqualStrings("call_001", frame.value.object.get("toolCallId").?.string);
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

    try std.testing.expect(!try writeToolCall(
        &out.writer,
        "call_001",
        "read_file",
        "Reading file",
        .read,
        .pending,
        raw_input.value,
        .{},
    ));
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const tool_call_meta = parsed.value.object.get("_meta").?.object.get("sh.fx/toolCall").?.object;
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

            for ([_]SteeringDelivery{ .absorbed, .next_turn }) |delivery| {
                out.clearRetainingCapacity();
                try writeSteeringPromptResponse(&out.writer, case.reason, delivery, protocol);
                const steered = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
                defer steered.deinit();
                try std.testing.expectEqualStrings(expected, steered.value.object.get("stopReason").?.string);
                try std.testing.expectEqualStrings(
                    @tagName(delivery),
                    steered.value.object.get("_meta").?.object.get("sh.fx/steeringDelivery").?.string,
                );
            }
        }
    }
    try std.testing.expectEqual(PromptProtocol.libfx, PromptProtocol.of(true));
    try std.testing.expectEqual(PromptProtocol.acp, PromptProtocol.of(false));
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

test "sh.fx/commandResult carries every field in camelCase, in _meta and never at the root" {
    const alloc = std.testing.allocator;
    const full: CommandResult = .{
        .command = "sleep 9",
        .cwd = "/work",
        .exit_code = null,
        .signal = 9,
        .timed_out = true,
        .termination_indeterminate = true,
        .output_incomplete = true,
        .duration_ms = 30_000,
        .stdout_bytes = 12,
        .stderr_bytes = 3,
        .truncated = true,
        .output_file = "/out/all",
        .stdout_file = "/out/stdout",
        .stderr_file = "/out/stderr",
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallUpdateWithCommandResult(&out.writer, "call_9", .failed, "command timed out", full);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("command_result") == null);
    const meta = parsed.value.object.get("_meta").?.object.get("sh.fx/commandResult").?.object;
    try std.testing.expectEqualStrings("sleep 9", meta.get("command").?.string);
    try std.testing.expectEqualStrings("/work", meta.get("cwd").?.string);
    try std.testing.expect(meta.get("exitCode") == null);
    try std.testing.expectEqual(@as(i64, 9), meta.get("signal").?.integer);
    try std.testing.expect(meta.get("timedOut").?.bool);
    try std.testing.expect(meta.get("terminationIndeterminate").?.bool);
    try std.testing.expect(meta.get("outputIncomplete").?.bool);
    try std.testing.expectEqual(@as(i64, 30_000), meta.get("durationMs").?.integer);
    try std.testing.expectEqual(@as(i64, 12), meta.get("stdoutBytes").?.integer);
    try std.testing.expectEqual(@as(i64, 3), meta.get("stderrBytes").?.integer);
    try std.testing.expect(meta.get("truncated").?.bool);
    try std.testing.expectEqualStrings("/out/all", meta.get("outputFile").?.string);
    try std.testing.expectEqualStrings("/out/stdout", meta.get("stdoutFile").?.string);
    try std.testing.expectEqualStrings("/out/stderr", meta.get("stderrFile").?.string);
    // Every field but the exit code, which a command a signal stopped has not.
    try std.testing.expectEqual(@as(usize, 13), meta.count());
    var keys = meta.iterator();
    while (keys.next()) |entry| try std.testing.expect(std.mem.findScalar(u8, entry.key_ptr.*, '_') == null);
}

test "a shell call's update for a client that doesn't list sh.fx/commandResult is standard ACP only" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallUpdateWithCommandResult(&out.writer, "call_003", .completed, "ok\n", null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("_meta") == null);
    try std.testing.expect(parsed.value.object.get("command_result") == null);
    try std.testing.expectEqual(@as(usize, 4), parsed.value.object.count());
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
    try writeInitializeResponse(&out.writer, "9.8.7", .{
        .image_prompts = true,
        .extensions = .initMany(&.{ .prompt_delivery, .tool_call }),
        .system_prompt = true,
        .mcp_over_acp = true,
    });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();

    const agent_capabilities = parsed.value.object.get("agentCapabilities").?.object;
    const mcp_capabilities = agent_capabilities.get("mcpCapabilities").?.object;
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"protocolVersion\":1") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"loadSession\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"name\":\"fx\"") != null);
    try std.testing.expectEqualStrings("9.8.7", parsed.value.object.get("agentInfo").?.object.get("version").?.string);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"image\":true") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"list\":{}") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"resume\":{}") != null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"close\":{}") != null);
    try std.testing.expect(mcp_capabilities.get("http").?.bool);
    try std.testing.expect(mcp_capabilities.get("sse").?.bool);
    try std.testing.expect(mcp_capabilities.get("acp").?.bool);
    const session_capabilities = agent_capabilities.get("sessionCapabilities").?.object;
    try std.testing.expectEqual(@as(usize, 0), session_capabilities.get("systemPrompt").?.object.count());
    try std.testing.expect(session_capabilities.get("delete") == null);
    const extensions = agent_capabilities.get("_meta").?.object;
    try std.testing.expectEqual(@as(usize, 2), extensions.count());
    try std.testing.expect(extensions.get("sh.fx/promptDelivery").?.object.get("steer") != null);
    try std.testing.expect(extensions.get("sh.fx/promptDelivery").?.object.get("queue") != null);
    try std.testing.expectEqual(@as(usize, 0), extensions.get("sh.fx/toolCall").?.object.count());
}

test "writeInitializeResponse lists no _meta when fx lists no extension" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, "0.0.0", .{ .image_prompts = false, .session_delete = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    const agent_capabilities = parsed.value.object.get("agentCapabilities").?.object;
    try std.testing.expect(agent_capabilities.get("_meta") == null);
    try std.testing.expect(agent_capabilities.get("sessionCapabilities").?.object.get("delete") != null);
}

test "writeInitializeResponse withholds MCP transports a host rejects" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, "0.0.0", .{ .image_prompts = false, .mcp_servers = false });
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
    _ = try writeToolCall(&out.writer, "call_mcp", "mcp_mini_browser_eval", "Evaluate JavaScript", .other, .pending, null, .{
        .mcp = .{ .server = "mini", .tool = "browser_eval" },
    });
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Evaluate JavaScript", parsed.value.object.get("title").?.string);
    const meta = parsed.value.object.get("_meta").?.object.get("sh.fx/toolCall").?.object;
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

test "writeToolCall leaves out sh.fx/toolCall for a client that doesn't list it" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    _ = try writeToolCall(&out.writer, "call_1", "read_file", "Reading file", .read, .pending, null, null);
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "_meta") == null);
}

test "writeCompactionUpdate writes ACP v1's compaction_update with no summary" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var id: [32]u8 = undefined;
    try writeCompactionUpdate(&out.writer, try writeCompactionId(&id, 2), .in_progress, null);
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-2\",\"status\":\"in_progress\"}", out.written());
    out.clearRetainingCapacity();
    try writeCompactionUpdate(&out.writer, try writeCompactionId(&id, 2), .failed, "Compaction failed.");
    try std.testing.expectEqualStrings("{\"sessionUpdate\":\"compaction_update\",\"compactionId\":\"compaction-2\",\"status\":\"failed\",\"error\":\"Compaction failed.\"}", out.written());
}

test "writeToolCallUpdateWithDiff puts the diff before the text, and null oldText for a new file" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeToolCallUpdateWithDiff(&out.writer, "call_1", .completed, .{ .path = "/work/a.txt", .old_text = "one\n", .new_text = "two\n" }, "Edited a.txt", null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_1\",\"status\":\"completed\",\"content\":[" ++
            "{\"type\":\"diff\",\"path\":\"/work/a.txt\",\"oldText\":\"one\\n\",\"newText\":\"two\\n\"}," ++
            "{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"Edited a.txt\"}}]}",
        out.written(),
    );
    out.clearRetainingCapacity();
    try writeToolCallUpdateWithDiff(&out.writer, "call_2", .pending, .{ .path = "/work/new.txt", .old_text = null, .new_text = "x" }, null, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"call_2\",\"status\":\"pending\",\"content\":[{\"type\":\"diff\",\"path\":\"/work/new.txt\",\"oldText\":null,\"newText\":\"x\"}]}",
        out.written(),
    );
}

test "toolDiffFits takes each side up to the limit, in UTF-8 only, within the wire budget" {
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, max_tool_diff_side_bytes + 1);
    defer alloc.free(big);
    @memset(big, 'a');
    try std.testing.expect(toolDiffFits(.{ .path = "/a", .old_text = null, .new_text = big[0..max_tool_diff_side_bytes] }));
    try std.testing.expect(!toolDiffFits(.{ .path = "/a", .old_text = null, .new_text = big }));
    try std.testing.expect(!toolDiffFits(.{ .path = "/a", .old_text = big, .new_text = "x" }));
    try std.testing.expect(!toolDiffFits(.{ .path = "/a", .old_text = "\xff\xfe", .new_text = "x" }));
    // Control bytes, which JSON writes six times longer: within each side's limit, a diff can
    // still pass the wire budget.
    @memset(big, 0x01);
    try std.testing.expect(toolDiffFits(.{ .path = "/a", .old_text = null, .new_text = big[0 .. max_tool_diff_side_bytes / 2] }));
    try std.testing.expect(!toolDiffFits(.{ .path = "/a", .old_text = big[0..max_tool_diff_side_bytes], .new_text = big[0..max_tool_diff_side_bytes] }));
}

test "the initialize answer names the caller's client id as c and its connection number" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, "0.0.0", .{ .image_prompts = false, .client_id = 7 });
    try std.testing.expect(std.mem.find(u8, out.writer.buffered(), "\"_meta\":{\"sh.fx/clientId\":\"c7\"}") != null);
}

test "the initialize answer's leader entry and client id share the top-level _meta" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeInitializeResponse(&out.writer, "0.0.0", .{
        .image_prompts = false,
        .client_id = 2,
        .leader = .{ .pid = 42, .sessions = &.{"s1"} },
    });
    try std.testing.expect(std.mem.find(
        u8,
        out.writer.buffered(),
        "\"_meta\":{\"sh.fx/leader\":{\"pid\":42,\"sessions\":[\"s1\"]},\"sh.fx/clientId\":\"c2\"}",
    ) != null);
}
