//! ACP and `sh.fx` messages built from fx's own types or services: a turn's
//! usage and progress, a model call, the recovery status, a shell call's
//! result as the core reports it, message ids from fx's random source, and
//! the trace when a tool call's input nests too deep to send. The messages
//! themselves are `src/protocol/acp/types.zig`'s.
const std = @import("std");
const acp_types = @import("../acp/types.zig");
const jsonrpc = @import("../jsonrpc.zig");
const core_types = @import("../../libfx/lib.zig").types;
const route_recovery_status = @import("../../libfx/lib.zig").route_recovery_status;
const io_mod = @import("../../libfx/lib.zig").io_mod;
const local_time = @import("../../libfx/lib.zig").local_time;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const command_contract = @import("../../libfx/lib.zig").command_contract;
const json_decode = @import("../../libfx/lib.zig").json_decode;
const json_depth = @import("../../libfx/lib.zig").json_depth;

const Allocator = std.mem.Allocator;
const writeJsonStr = jsonrpc.writeJsonStr;

pub fn generateMessageId(storage: *acp_types.MessageIdBuffer) []const u8 {
    var random_bytes: [16]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    storage.* = std.fmt.bytesToHex(random_bytes, .lower);
    return storage;
}

const model_recovery_update_prefix = "{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"sh.fx/modelResponseRecovery\":";

/// What a session load reports for a request an earlier fx process was
/// running when it stopped, for a client that lists
/// `sh.fx/modelResponseRecovery`. The key holds the recovery module's shape,
/// as in `fx ask --json` (decision 38). Null clears the client's status.
pub fn writeModelRecoveryInfoUpdate(
    writer: *std.Io.Writer,
    status: ?route_recovery_status.RouteRecoveryStatus,
) !void {
    try writer.writeAll(model_recovery_update_prefix);
    const recovery = status orelse {
        try writer.writeAll("null}}");
        return;
    };
    var label_buf: [route_recovery_status.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try recovery.report(&label_buf).writeJson(writer);
    try writer.writeAll("}}");
}

/// `acp_types.writeToolCall`, with a trace when it leaves out a `raw_input`
/// that nests too deep to send.
pub fn writeToolCall(
    w: *std.Io.Writer,
    tool_call_id: []const u8,
    name: []const u8,
    title: []const u8,
    kind: acp_types.ToolCallKind,
    status: acp_types.ToolCallStatus,
    raw_input: ?std.json.Value,
    meta: ?acp_types.ToolCallMeta,
) !void {
    if (try acp_types.writeToolCall(w, tool_call_id, name, title, kind, status, raw_input, meta)) {
        debug_trace.logf("acp", "tool call rawInput left out call_id={s} reason=nests deeper than {d} levels", .{ tool_call_id, jsonrpc.max_value_depth });
    }
}

// The protocol, which imports only std, states std.json.Stringify's nesting
// limit itself; it must stay the one fx's own JSON checks use.
comptime {
    if (jsonrpc.max_value_depth != json_depth.stringify_max_depth) @compileError("jsonrpc.max_value_depth differs from json_depth.stringify_max_depth");
}

/// The core's command result from its JSON, which uses fx's own snake_case
/// names (`CommandResult.writeJson`), as `sh.fx/commandResult` carries it.
/// Strings point into `arena`.
pub fn parseCommandResult(arena: Allocator, json: []const u8) !acp_types.CommandResult {
    return json_decode.parseFromSliceLeaky(acp_types.CommandResult, arena, json, .{ .ignore_unknown_fields = true });
}

// `sh.fx/commandResult` carries every field of the core's result, by the same
// name and type, so `parseCommandResult` drops none of them.
comptime {
    const core = @typeInfo(command_contract.CommandResult).@"struct";
    const sent = @typeInfo(acp_types.CommandResult).@"struct";
    if (core.field_names.len != sent.field_names.len) @compileError("sh.fx/commandResult and the core's CommandResult have different fields");
    for (core.field_names, core.field_types, sent.field_names, sent.field_types) |core_name, core_type, sent_name, sent_type| {
        if (!std.mem.eql(u8, core_name, sent_name) or core_type != sent_type) @compileError("sh.fx/commandResult differs from the core's CommandResult at " ++ core_name);
    }
}

/// Answers the prompt that started a turn with its stop reason and its
/// tokens in `usage`, the field ACP's unstable schema defines on the
/// response. Counts the provider reported come first; where it reported
/// none, the counts fx estimated for the turn's summary stand in. `usage` is
/// left out when the input or output count is unknown. With `timing`, for a
/// client that lists `sh.fx/usage`, the response's `_meta` adds how long the
/// turn ran and whether each count is exact (`src/protocol/spec/sh-fx.md`
/// "Turn events").
pub fn writePromptResponseWithUsage(
    w: *std.Io.Writer,
    reason: acp_types.StopReason,
    usage: core_types.Usage,
    summary: ?core_types.TurnSummary,
    timing: bool,
    protocol: acp_types.PromptProtocol,
) !void {
    try w.writeAll("{\"stopReason\":");
    try writeJsonStr(protocol.stopReasonString(reason), w);
    const progress: ?core_types.TurnTokenProgress = if (summary) |value| value.token_progress else null;
    const input: ?u64 = usage.input_tokens orelse if (progress) |value| value.input_tokens else null;
    const output: ?u64 = usage.output_tokens orelse if (progress) |value| value.output_tokens else null;
    const input_exact = usage.input_tokens != null or (progress != null and progress.?.input_exact);
    const output_exact = usage.output_tokens != null or (progress != null and progress.?.output_exact);
    if (input != null and output != null) {
        try w.print(",\"usage\":{{\"inputTokens\":{d},\"outputTokens\":{d},\"totalTokens\":{d}", .{ input.?, output.?, input.? +| output.? });
        inline for (.{
            .{ "thoughtTokens", usage.reasoning_tokens },
            .{ "cachedReadTokens", usage.cache_read_tokens },
            .{ "cachedWriteTokens", usage.cache_write_tokens },
        }) |field| {
            if (field[1]) |value| try w.print(",\"{s}\":{d}", .{ field[0], value });
        }
        try w.writeByte('}');
    }
    if (timing) if (summary) |value| {
        try w.print(
            ",\"_meta\":{{\"sh.fx/usage\":{{\"durationMs\":{d},\"thinkingMs\":{d},\"inputExact\":{},\"outputExact\":{}}}}}",
            .{ value.turn_duration_ms, value.thinking_duration_ms, input != null and input_exact, output != null and output_exact },
        );
    };
    try w.writeByte('}');
}

/// A time in milliseconds since the epoch as an ISO 8601 UTC time to the
/// second, as ACP's timestamps are, or null when it is outside the years 1970
/// to 9999. Caller owns the result.
pub fn formatIso8601(alloc: Allocator, timestamp_ms: i64) !?[]u8 {
    if (timestamp_ms < 0 or timestamp_ms > local_time.max_timestamp_ms) return null;
    const epoch_secs: u64 = @intCast(@divTrunc(timestamp_ms, 1000));
    const epoch = std.time.epoch.EpochSeconds{ .secs = epoch_secs };
    const day = epoch.getDaySeconds();
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return try alloc.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        @backingInt(month_day.month),
        month_day.day_index + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
    });
}

/// A running turn's progress, which `_sh.fx/session/turn_progress` sends
/// whole each time it changes (`src/protocol/spec/sh-fx.md` "Turn events").
pub const TurnProgress = struct {
    phase: ?core_types.TurnPhase = null,
    tokens: core_types.TurnTokenProgress = .{},
    /// The provider that served the turn's latest request, when the gateway
    /// names it.
    provider: ?[]const u8 = null,
};

pub fn writeTurnProgressParams(w: *std.Io.Writer, session_id: []const u8, progress: TurnProgress) !void {
    try w.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, w);
    if (progress.phase) |phase| {
        try w.writeAll(",\"phase\":");
        try writeJsonStr(@tagName(phase), w);
    }
    try w.print(",\"inputTokens\":{d},\"outputTokens\":{d},\"inputExact\":{},\"outputExact\":{}", .{
        progress.tokens.input_tokens,
        progress.tokens.output_tokens,
        progress.tokens.input_exact,
        progress.tokens.output_exact,
    });
    if (progress.provider) |provider| {
        try w.writeAll(",\"provider\":");
        try writeJsonStr(provider, w);
    }
    try w.writeByte('}');
}

/// One model call that ended, as `_sh.fx/session/model_call` carries it.
pub fn writeModelCallParams(alloc: Allocator, w: *std.Io.Writer, session_id: []const u8, call: core_types.ModelCallRecord) !void {
    try w.writeAll("{\"sessionId\":");
    try writeJsonStr(session_id, w);
    try w.writeAll(",\"purpose\":");
    try writeJsonStr(@tagName(call.purpose), w);
    try w.writeAll(",\"outcome\":");
    try writeJsonStr(@tagName(call.outcome), w);
    try w.writeAll(",\"provider\":");
    try writeJsonStr(call.provider, w);
    try w.writeAll(",\"model\":");
    try writeJsonStr(call.model, w);
    inline for (.{
        .{ "servedBy", call.served_by },
        .{ "generationId", call.generation_id },
        .{ "finish", call.finish },
        .{ "failure", call.failure },
    }) |field| {
        if (field[1]) |value| {
            try w.print(",\"{s}\":", .{field[0]});
            try writeJsonStr(value, w);
        }
    }
    if (call.retry_after_s) |value| try w.print(",\"retryAfterSeconds\":{d}", .{value});
    if (call.input_tokens) |value| try w.print(",\"inputTokens\":{d}", .{value});
    if (call.output_tokens) |value| try w.print(",\"outputTokens\":{d}", .{value});
    const ended_at = (try formatIso8601(alloc, std.math.clamp(call.at_ms, 0, local_time.max_timestamp_ms))) orelse return error.TimestampOutOfRange;
    defer alloc.free(ended_at);
    try w.writeAll(",\"endedAt\":");
    try writeJsonStr(ended_at, w);
    try w.print(",\"durationMs\":{d}}}", .{call.elapsed_ms});
}

test "writeToolCall leaves out a rawInput nested 257 levels deep, and still writes the call" {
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
    try std.testing.expectEqualStrings("call_001", frame.value.object.get("toolCallId").?.string);
}

test "a shell call's command result goes in _meta as sh.fx/commandResult, in camelCase, and never at the root" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const result = try parseCommandResult(
        arena_state.allocator(),
        "{\"kind\":\"command\",\"command\":\"printf ok\",\"cwd\":\"/tmp\",\"exit_code\":0,\"signal\":null,\"timed_out\":false,\"duration_ms\":null,\"stdout_bytes\":2,\"stderr_bytes\":0,\"truncated\":false,\"output_file\":null,\"stdout_file\":null,\"stderr_file\":null}",
    );
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, "call_002", .completed, "exit_code=0\n<stdout>\nok\n</stdout>\n", result);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.writer.buffered(), .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("tool_call_update", parsed.value.object.get("sessionUpdate").?.string);
    try std.testing.expect(parsed.value.object.get("command_result") == null);
    try std.testing.expect(parsed.value.object.get("content") != null);
    const meta = parsed.value.object.get("_meta").?.object.get("sh.fx/commandResult").?.object;
    try std.testing.expectEqualStrings("printf ok", meta.get("command").?.string);
    try std.testing.expectEqualStrings("/tmp", meta.get("cwd").?.string);
    try std.testing.expectEqual(@as(i64, 0), meta.get("exitCode").?.integer);
    try std.testing.expect(!meta.get("timedOut").?.bool);
    try std.testing.expectEqual(@as(i64, 2), meta.get("stdoutBytes").?.integer);
    try std.testing.expectEqual(@as(i64, 0), meta.get("stderrBytes").?.integer);
    try std.testing.expect(!meta.get("truncated").?.bool);
    // Unknown values and false flags are left out, and so is the core's kind.
    for ([_][]const u8{ "kind", "signal", "durationMs", "terminationIndeterminate", "outputIncomplete", "outputFile", "stdoutFile", "stderrFile" }) |name| {
        try std.testing.expect(meta.get(name) == null);
    }
    try std.testing.expectEqual(@as(usize, 7), meta.count());
}

test "a command result keeps every field through the core's JSON" {
    const alloc = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const full: command_contract.CommandResult = .{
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
    const back = try parseCommandResult(arena, try full.toJson(arena));
    inline for (@typeInfo(command_contract.CommandResult).@"struct".field_names) |name| {
        try std.testing.expectEqualDeep(@field(full, name), @field(back, name));
    }
}

test "the usage response sends ACP stop reasons and keeps libfx's names" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (std.enums.values(acp_types.StopReason)) |reason| {
        for ([_]acp_types.PromptProtocol{ .acp, .libfx }) |protocol| {
            out.clearRetainingCapacity();
            try writePromptResponseWithUsage(&out.writer, reason, .{ .input_tokens = 3, .output_tokens = 2 }, null, false, protocol);
            const used = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer used.deinit();
            try std.testing.expectEqualStrings(protocol.stopReasonString(reason), used.value.object.get("stopReason").?.string);
            try std.testing.expectEqual(@as(i64, 3), used.value.object.get("usage").?.object.get("inputTokens").?.integer);
        }
    }
}

test "model recovery info update wraps the shared report and is clearable" {
    // The report's shape is `types.zig` "recovery reports write the shape fx
    // ask and ACP share"; this pins the ACP envelope around it.
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelRecoveryInfoUpdate(&out.writer, .{
        .kind = .waiting,
        .text = route_recovery_status.testRecoveryText("Gateway error · next try in 8s · attempt 4 · 1m 12s"),
        .attempt = 4,
    });
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"sh.fx/modelResponseRecovery\":{\"state\":\"waiting\",\"attempt\":4,\"message\":\"Gateway error · next try in 8s · attempt 4 · 1m 12s\"}}}",
        out.writer.buffered(),
    );

    out.writer.end = 0;
    try writeModelRecoveryInfoUpdate(&out.writer, null);
    try std.testing.expectEqualStrings(
        "{\"sessionUpdate\":\"session_info_update\",\"_meta\":{\"sh.fx/modelResponseRecovery\":null}}",
        out.writer.buffered(),
    );
}

test "writePromptResponseWithUsage uses ACP's usage names and adds sh.fx/usage only when listed" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const summary: core_types.TurnSummary = .{
        .turn_duration_ms = 4210,
        .thinking_duration_ms = 640,
        .token_progress = .{ .input_tokens = 1700, .output_tokens = 400, .input_exact = false, .output_exact = false },
    };
    try writePromptResponseWithUsage(&out.writer, .end_turn, .{ .input_tokens = 1820, .output_tokens = 412, .cache_read_tokens = 1536, .reasoning_tokens = 30 }, summary, true, .acp);
    try std.testing.expectEqualStrings(
        "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1820,\"outputTokens\":412,\"totalTokens\":2232,\"thoughtTokens\":30,\"cachedReadTokens\":1536}," ++
            "\"_meta\":{\"sh.fx/usage\":{\"durationMs\":4210,\"thinkingMs\":640,\"inputExact\":true,\"outputExact\":true}}}",
        out.written(),
    );
    out.clearRetainingCapacity();
    // A provider that reports no counts: fx's estimate stands in, flagged.
    try writePromptResponseWithUsage(&out.writer, .end_turn, .{}, summary, true, .acp);
    try std.testing.expectEqualStrings(
        "{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":1700,\"outputTokens\":400,\"totalTokens\":2100}," ++
            "\"_meta\":{\"sh.fx/usage\":{\"durationMs\":4210,\"thinkingMs\":640,\"inputExact\":false,\"outputExact\":false}}}",
        out.written(),
    );
    out.clearRetainingCapacity();
    // No counts and no summary: no usage, and no sh.fx/usage for a client
    // that doesn't list it.
    try writePromptResponseWithUsage(&out.writer, .cancelled, .{}, null, false, .acp);
    try std.testing.expectEqualStrings("{\"stopReason\":\"cancelled\"}", out.written());
    out.clearRetainingCapacity();
    try writePromptResponseWithUsage(&out.writer, .end_turn, .{ .input_tokens = 5, .output_tokens = 2 }, summary, false, .acp);
    try std.testing.expectEqualStrings("{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":5,\"outputTokens\":2,\"totalTokens\":7}}", out.written());
}

test "writeTurnProgressParams sends the whole progress, and the phase and provider once known" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeTurnProgressParams(&out.writer, "sess-1", .{});
    try std.testing.expectEqualStrings("{\"sessionId\":\"sess-1\",\"inputTokens\":0,\"outputTokens\":0,\"inputExact\":true,\"outputExact\":true}", out.written());
    out.clearRetainingCapacity();
    try writeTurnProgressParams(&out.writer, "sess-1", .{
        .phase = .waiting_for_subagent,
        .tokens = .{ .input_tokens = 1820, .output_tokens = 96, .output_exact = false },
        .provider = "xai",
    });
    try std.testing.expectEqualStrings(
        "{\"sessionId\":\"sess-1\",\"phase\":\"waiting_for_subagent\",\"inputTokens\":1820,\"outputTokens\":96,\"inputExact\":true,\"outputExact\":false,\"provider\":\"xai\"}",
        out.written(),
    );
}

test "writeModelCallParams gives the call's fields, its end as ISO 8601, and leaves out unknown ones" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeModelCallParams(alloc, &out.writer, "sess-1", .{
        .at_ms = 1_700_000_000_512,
        .elapsed_ms = 3120,
        .purpose = .compaction,
        .outcome = .failed,
        .provider = "gateway",
        .model = "xai/grok-4",
        .failure = "rate \"limited\"",
        .retry_after_s = 30,
    });
    try std.testing.expectEqualStrings(
        "{\"sessionId\":\"sess-1\",\"purpose\":\"compaction\",\"outcome\":\"failed\",\"provider\":\"gateway\",\"model\":\"xai/grok-4\"," ++
            "\"failure\":\"rate \\\"limited\\\"\",\"retryAfterSeconds\":30,\"endedAt\":\"2023-11-14T22:13:20Z\",\"durationMs\":3120}",
        out.written(),
    );
}
