//! Shared cold codec helpers used by `anthropic_messages_protocol.zig`,
//! `gemini_interactions_protocol.zig`, and `chat_completions_protocol.zig`.
const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const types = @import("../core/shared/types.zig");
const function_tools = @import("function_tools.zig");
const sse = @import("sse.zig");

const Allocator = std.mem.Allocator;

pub const max_history_arguments_bytes: usize = 1024 * 1024;

pub const HistoryError = error{
    OutOfMemory,
    InvalidToolHistory,
    InvalidToolCallId,
    InvalidToolName,
    InvalidToolArguments,
    UnsupportedToolProvenance,
    TooManyTools,
    ArgumentsTooLarge,
    JsonTooDeep,
};

pub const EventError = error{
    InvalidEvent,
};

pub const Deltas = struct {
    content: ?[]const u8 = null,
    reasoning_started: bool = false,
    reasoning: ?[]const u8 = null,
    tool_started: ?struct {
        id: []const u8,
        name: []const u8,
        arguments_json: ?[]const u8 = null,
    } = null,
    tool_input: ?[]const u8 = null,
    tool_input_progress: ?struct {
        id: []const u8,
        arguments: []const u8,
    } = null,
};

pub const Tool = struct {
    /// The id the call keeps in fx (`tool_call_ids.ReplyIds`).
    id: ?[]u8 = null,
    /// The id the server sent, when it sent one fx could read.
    source_id: ?[]u8 = null,
    name: ?[]u8 = null,
    arguments: std.ArrayList(u8) = .empty,
    /// The block/step's starting input as JSON, when it was not empty.
    start_input: ?[]u8 = null,
    /// The forced tool that carries a structured reply (Anthropic Messages).
    structured: bool = false,
    argument_integrity: types.ToolArgumentIntegrity = .malformed_json,

    pub noinline fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.source_id) |id| alloc.free(id);
        if (self.name) |name| alloc.free(name);
        self.arguments.deinit(alloc);
        if (self.start_input) |input| alloc.free(input);
    }

    pub fn current_arguments(self: *const Tool) []const u8 {
        if (self.arguments.items.len != 0) return self.arguments.items;
        if (self.start_input) |input| return input;
        return "{}";
    }

    /// Caller owns the result: the streamed input, else the starting input, else `{}`.
    pub noinline fn take_arguments(self: *Tool, alloc: Allocator) Allocator.Error![]u8 {
        if (self.arguments.items.len != 0) return self.arguments.toOwnedSlice(alloc);
        if (self.start_input) |input| {
            self.start_input = null;
            return input;
        }
        return alloc.dupe(u8, "{}");
    }
};

pub noinline fn check_json_depth(text: []const u8) error{JsonTooDeep}!void {
    if (json_depth.exceeds(text)) return error.JsonTooDeep;
}

pub noinline fn validate_arguments(
    alloc: Allocator,
    text: []const u8,
) error{ OutOfMemory, JsonTooDeep, InvalidToolArguments }!void {
    try check_json_depth(text);
    if (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, text) != .valid) {
        return error.InvalidToolArguments;
    }
}

pub noinline fn validate_history(alloc: Allocator, messages: []const types.ChatMessage) HistoryError!void {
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
            if (call.provenance != .fx_local or call.provider_result != null) return error.UnsupportedToolProvenance;
            if (call.id.len == 0 or call.final_identity != .valid) return error.InvalidToolCallId;
            try function_tools.validate_name(call.name);
            if (call.arguments_json.len > max_history_arguments_bytes) return error.ArgumentsTooLarge;
            try validate_arguments(alloc, call.arguments_json);
            const entry = try pending.getOrPut(alloc, call.id);
            if (entry.found_existing) return error.InvalidToolHistory;
            entry.value_ptr.* = call.name;
        }
    }
    if (pending.count() != 0) return error.InvalidToolHistory;
}

pub fn object(value: std.json.Value) EventError!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidEvent;
}

pub fn string(value: std.json.Value) EventError![]const u8 {
    return if (value == .string) value.string else error.InvalidEvent;
}

pub fn non_null(fields: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const value = fields.get(key) orelse return null;
    return if (value == .null) null else value;
}

pub noinline fn integer(value: std.json.Value) EventError!i64 {
    return switch (value) {
        .integer => value.integer,
        .number_string => std.fmt.parseInt(i64, value.number_string, 10) catch error.InvalidEvent,
        else => error.InvalidEvent,
    };
}

pub noinline fn index_value(value: std.json.Value) EventError!usize {
    return std.math.cast(usize, try integer(value)) orelse error.InvalidEvent;
}

pub noinline fn token_count(fields: std.json.ObjectMap, key: []const u8) EventError!?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, try integer(value)) orelse error.InvalidEvent;
}

pub noinline fn detail_count_flat(fields: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, integer(value) catch return null);
}

pub noinline fn tool_source_id(value: ?std.json.Value, identity_bytes: usize) EventError!?[]const u8 {
    const text = try string(value orelse return null);
    if (text.len == 0 or text.len > identity_bytes) return null;
    return text;
}

pub noinline fn restore_sent_again(
    call_ids: *tool_call_ids.ReplyIds,
    tool: *Tool,
    arguments: []const u8,
) Allocator.Error!?[]u8 {
    const source = tool.source_id orelse return null;
    const started = tool.id.?;
    if (std.mem.eql(u8, source, started)) return null;
    if (!try call_ids.sameCallAgain(source, tool.name.?, arguments)) return null;
    tool.id = source;
    tool.source_id = null;
    return started;
}

pub noinline fn emit_deltas(
    sink: stream_provider.EventSink,
    deltas: Deltas,
    cancel_flag: *const std.atomic.Value(bool),
) error{Cancelled}!void {
    if (deltas.tool_started) |tool| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_started = .{ .id = tool.id, .name = tool.name, .arguments_json = tool.arguments_json } });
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
}

pub const FrameError = error{ OutOfMemory, ReadFailed, Cancelled, EventTooLarge, StreamTooLarge };

pub noinline fn next_framed_event(
    alloc: Allocator,
    framing: *sse.Reader,
    source: *std.Io.Reader,
    cancel_flag: *const std.atomic.Value(bool),
    event_bytes: usize,
    total_wire_bytes: usize,
) FrameError!?[]const u8 {
    const remaining = total_wire_bytes - framing.total_bytes;
    const event_limited = event_bytes < remaining;
    framing.max_total_bytes = framing.total_bytes + @min(event_bytes, remaining);
    return framing.next(alloc, source, cancel_flag) catch |err| switch (err) {
        error.StreamTooLarge => if (event_limited) error.EventTooLarge else error.StreamTooLarge,
        else => err,
    };
}
