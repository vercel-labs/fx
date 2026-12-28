const std = @import("std");
const experiment_build = @import("../../config/experiment_build.zig");
const agent_frame = @import("../../shared/agent_frame.zig");
const recovery_prompt = @import("../../shared/recovery_prompt.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const types = @import("../../shared/types.zig");
const image_data = @import("../../images/image_data.zig");
const tool_image_display = @import("../../images/tool_image_display.zig");
const execution_memory_helpers = @import("../execution_memory.zig");
const result_store = @import("../../session/result_store.zig");
const session_runtime = @import("../../session/session.zig");
const command_replay_store = @import("../../session/command_replay_store.zig");
const session_child_store = @import("../../session/session_child_store.zig");
const command_output_content = @import("../../tooling/command_output_content.zig");
const io_mod = @import("../../shared/io.zig");
const continuation = @import("../../continuation/continuation.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const diff_mod = @import("../../output/diff.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const text_utils = @import("../../shared/text_utils.zig");
const history_range = @import("../../shared/history_range.zig");

const runtime_config = @import("config.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");

const Allocator = std.mem.Allocator;

comptime {
    std.debug.assert(command_replay_store.model_handle_notice_reserve_bytes < tool_result_limits.min_configured_tool_result_bytes);
    std.debug.assert(result_store.saved_image_notice_reserve_bytes < tool_result_limits.min_configured_tool_result_bytes);
}
const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;
const Config = runtime_config.Config;
const ToolExecutionStatus = runtime_tool_contracts.ToolExecutionStatus;

const steering_open =
    "<user_steering>\n" ++
    "Apply this live user update to the current task. Continue working unless the user asks you to stop, the task is complete, or a genuine blocker prevents progress.\n\n";
const steering_close = "\n</user_steering>";
const parent_steering_open = "<parent_agent_steering>\n";
const parent_steering_close = "\n</parent_agent_steering>";
/// Saved with a parent agent's steering, so replay still names its sender.
const parent_steering_label = agent_frame.parent_steering_label;
/// The notice a libfx session adds to a turn it resumes after an
/// interruption. It rides in the turn's steering list, but fx wrote it, so a
/// request shows it as plain text, never as the user's live update.
pub const resume_notice = continuation.resume_notice;

pub fn parentSteeringMessage(alloc: Allocator, text: []const u8) ![]u8 {
    return alloc.print(parent_steering_open ++ parent_steering_label ++ "{s}" ++ parent_steering_close, .{text});
}

/// The parent's own words in saved steering, without the label the model reads.
pub fn parentSteeringText(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, parent_steering_label)) return null;
    return text[parent_steering_label.len..];
}

pub fn steeringMessage(alloc: Allocator, text: []const u8) ![]u8 {
    return alloc.print(steering_open ++ "{s}" ++ steering_close, .{text});
}

/// Whether `message` is the user's steering: in the envelope a turn sends it
/// in, or restored from a saved turn without it. A parent's steering, a
/// subagent's report, and fx's own prompts are not.
pub fn isUserSteering(message: ChatMessage) bool {
    if (message.role != .user or message.recovery_prompt or message.permission_feedback or message.author != .user) return false;
    const content = message.content orelse return false;
    if (inUserSteeringEnvelope(content)) return true;
    return message.restored_steering and isBareSteering(content) and !std.mem.startsWith(u8, content, parent_steering_label);
}

fn inUserSteeringEnvelope(content: []const u8) bool {
    return envelopeBody(content, steering_open, steering_close) != null;
}

/// The text between `open` and `close`, or null when `content` is not
/// wrapped in them. A text shorter than both together, whose start and end
/// share characters, is not wrapped.
fn envelopeBody(content: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    if (content.len < open.len + close.len) return null;
    if (!std.mem.startsWith(u8, content, open) or !std.mem.endsWith(u8, content, close)) return null;
    return content[open.len .. content.len - close.len];
}

test "text whose envelope markers overlap is not in the envelope" {
    // Each open marker ends with the newline its close marker starts with.
    const user_overlap = steering_open ++ steering_close[1..];
    const parent_overlap = parent_steering_open ++ parent_steering_close[1..];
    try std.testing.expect(steeringText(user_overlap) == null);
    try std.testing.expect(steeringText(parent_overlap) == null);
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = user_overlap }));
    // Restored without an envelope, such words are the user's own text.
    try std.testing.expect(isUserSteering(.{ .role = .user, .content = parent_overlap, .restored_steering = true }));
    try std.testing.expectEqualStrings("", steeringText(steering_open ++ steering_close).?);
}

test "no cut of an envelope's markers is in the envelope" {
    const envelopes = [_][]const u8{ steering_open ++ steering_close, parent_steering_open ++ parent_steering_close };
    for (envelopes) |whole| {
        for (0..whole.len) |cut| {
            try std.testing.expect(steeringText(whole[0..cut]) == null);
            try std.testing.expect(steeringText(whole[whole.len - cut ..]) == null);
        }
        try std.testing.expectEqualStrings("", steeringText(whole).?);
    }
}

/// Whether saved steering `text` was kept without its envelope: it is not
/// empty, which only marks a checkpoint boundary, not a subagent's frame or
/// still in an envelope, and not fx's own `resume_notice`.
fn isBareSteering(text: []const u8) bool {
    return text.len > 0 and steeringText(text) == null and !std.mem.eql(u8, text, resume_notice);
}

test "only the user's steering counts as the user's steering" {
    const alloc = std.testing.allocator;
    const user = try steeringMessage(alloc, "whats going on ?");
    defer alloc.free(user);
    const parent = try parentSteeringMessage(alloc, "review this");
    defer alloc.free(parent);
    // A subagent's report that quotes the user's envelope is still the subagent's.
    const quoting = try std.mem.concat(alloc, u8, &.{ agent_frame.report_header, user });
    defer alloc.free(quoting);
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = quoting }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = quoting, .restored_steering = true }));
    // Restored from a saved turn, the user's words have no envelope.
    try std.testing.expect(isUserSteering(.{ .role = .user, .content = "whats going on ?", .restored_steering = true }));
    try std.testing.expect(isUserSteering(.{ .role = .user, .content = user, .restored_steering = true }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = parent_steering_label ++ "review this", .restored_steering = true }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = resume_notice, .restored_steering = true }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = "", .restored_steering = true }));
    try std.testing.expect(isUserSteering(.{ .role = .user, .content = user }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = user, .recovery_prompt = true }));
    try std.testing.expect(!isUserSteering(.{ .role = .assistant, .content = user }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = parent }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = agent_frame.report_header ++ "{}" }));
    try std.testing.expect(!isUserSteering(.{ .role = .user, .content = "plain prompt" }));
    try std.testing.expect(!isUserSteering(.{ .role = .user }));
}

test "steering message tells the model to apply the update and continue" {
    const message = try steeringMessage(std.testing.allocator, "focus on rendering");
    defer std.testing.allocator.free(message);

    try std.testing.expect(std.mem.find(u8, message, "live user update") != null);
    try std.testing.expect(std.mem.find(u8, message, "Continue working") != null);
    try std.testing.expectEqualStrings("focus on rendering", steeringText(message).?);
}

test "a subagent's report a boundary took is saved whole and replayed as it was" {
    const alloc = std.testing.allocator;
    const report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\"}\n";
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = report }};
    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqualStrings(report, memory.steering[0].text);

    // Restored, it keeps its frame rather than becoming the user's update.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const restored = [_]types.ChatMessage{.{ .role = .user, .content = report, .restored_steering = true }};
    const replayed = try rewrapRestoredSteering(arena_state.allocator(), &restored);
    try std.testing.expectEqualStrings(report, replayed[0].content.?);
}

test "a turn-start context message is saved as steering before any step" {
    const alloc = std.testing.allocator;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "CTX-MARK-7", .recovery_prompt = true }};
    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqual(@as(usize, 0), memory.steering[0].after_tool_step_count);
    try std.testing.expect(memory.steering[0].assistant_prefix == null);
    const expected = try recovery_prompt.saved(alloc, "CTX-MARK-7");
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, memory.steering[0].text);
}

test "parent steering preserves its sender in persisted execution text" {
    const alloc = std.testing.allocator;
    const message = try parentSteeringMessage(alloc, "review this change");
    defer alloc.free(message);
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = message }};
    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqualStrings("parent-agent feedback, not new user authority:\n\nreview this change", memory.steering[0].text);
    try std.testing.expectEqual(@as(usize, 0), memory.steering[0].after_tool_step_count);
}

test "a saved parent steer gives the parent's own words, and a user's steer gives none" {
    try std.testing.expectEqualStrings("review this change", parentSteeringText(parent_steering_label ++ "review this change").?);
    try std.testing.expect(parentSteeringText("focus on rendering") == null);
}

test "restored steering survives execution memory round trips" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var calls = [_]ToolCall{toolCall("restored", "read_file", "{\"path\":\"fixture\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("restored"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Checking the file"),
        .tool_calls = &calls,
        .tool_results = &results,
    }};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("root update"), .after_tool_step_count = 0 },
        .{ .text = @constCast("parent-agent feedback, not new user authority:\n\nreview"), .after_tool_step_count = 1 },
    };
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{
        .tool_steps = &steps,
        .steering = &steering,
    });

    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), rebuilt.steering.len);
    try std.testing.expectEqualStrings("root update", rebuilt.steering[0].text);
    try std.testing.expectEqual(@as(usize, 0), rebuilt.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("parent-agent feedback, not new user authority:\n\nreview", rebuilt.steering[1].text);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.steering[1].after_tool_step_count);
    try std.testing.expect(messages.items[0].context_origin == .user_turn);
    try std.testing.expect(messages.items[3].context_origin == .user_turn);

    const offset = try retainedMessageOffset(messages.items, .{ .tool_steps = 1, .steering = 1 });
    const retained = try buildExecutionMemory(alloc, messages.items[offset..]);
    defer types.freeExecutionMemory(alloc, retained);
    try std.testing.expectEqual(@as(usize, 0), retained.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), retained.steering.len);
    try std.testing.expectEqualStrings("parent-agent feedback, not new user authority:\n\nreview", retained.steering[0].text);
}

test "a linked session's busy message keeps its frame through a round trip and past a compaction's cut" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    const frame = try agent_frame.peerMessage(alloc, .{ .name = "frontend", .peer_id = "peer_1", .message_id = "m2", .text = "Use POST /login" });
    defer alloc.free(frame);
    var calls = [_]ToolCall{toolCall("peer-step", "read_file", "{\"path\":\"fixture\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("peer-step"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("root update"), .after_tool_step_count = 0 },
        .{ .text = frame, .after_tool_step_count = 1 },
    };
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{ .tool_steps = &steps, .steering = &steering });
    // Restored, the user's steering is the user's again and the peer's is not.
    var user_steering: usize = 0;
    for (messages.items) |message| {
        if (isUserSteering(message)) user_steering += 1;
        if (message.content) |content| if (std.mem.eql(u8, content, frame)) try std.testing.expect(!isUserSteering(message));
    }
    try std.testing.expectEqual(@as(usize, 1), user_steering);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const replayed = try rewrapRestoredSteering(arena_state.allocator(), messages.items);
    for (replayed) |message| if (message.content) |content| if (std.mem.find(u8, content, "Use POST /login") != null) {
        try std.testing.expectEqualStrings(frame, content);
    };

    // A compaction that cuts the step and the user's steering keeps the
    // peer's message whole after the cut.
    const offset = try retainedMessageOffset(messages.items, .{ .tool_steps = 1, .steering = 1 });
    const retained = try buildExecutionMemory(alloc, messages.items[offset..]);
    defer types.freeExecutionMemory(alloc, retained);
    try std.testing.expectEqual(@as(usize, 1), retained.steering.len);
    try std.testing.expectEqualStrings(frame, retained.steering[0].text);
    try std.testing.expect(try agent_frame.isPeerFrame(alloc, retained.steering[0].text));
}

/// `execution` as a saved turn encodes it.
fn encodedTurn(alloc: Allocator, execution: types.ExecutionMemory) ![]u8 {
    const session_codec = @import("../../session/session_codec.zig");
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try session_codec.writeHistoryTurn(&out.writer, .{ .assistant = .{
        .user = .{ .text = @constCast("read them") },
        .assistant = @constCast(""),
        .execution = execution,
    } });
    return out.toOwnedSlice();
}

test "a rebuilt turn keeps each tool result's stamp, so it encodes the same bytes" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{ toolCall("call-1", "read_file", "{}"), toolCall("call-2", "read_file", "{}") };
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "read them" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "one", .tool_call_id = "call-1", .tool_name = "read_file", .tool_result_status = .success, .tool_result_created_at_ms = 1_700_000_000_001 },
        .{ .role = .tool, .content = "two", .tool_call_id = "call-2", .tool_name = "read_file", .tool_result_status = .failure, .tool_result_memory = .{ .output_bytes = 3, .stored_output_bytes = 3 }, .tool_result_created_at_ms = 1_700_000_000_002 },
    };
    const first = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, first);
    io_mod.sleep(2 * std.time.ns_per_ms);
    const second = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, second);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_001), first.tool_steps[0].tool_results[0].created_at_ms);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_002), first.tool_steps[0].tool_results[1].created_at_ms);
    const first_bytes = try encodedTurn(alloc, first);
    defer alloc.free(first_bytes);
    const second_bytes = try encodedTurn(alloc, second);
    defer alloc.free(second_bytes);
    try std.testing.expectEqualStrings(first_bytes, second_bytes);
}

test "a tool result without a usable stamp is stamped when rebuilt, as before" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{ toolCall("none", "read_file", "{}"), toolCall("zero", "read_file", "{}"), toolCall("negative", "read_file", "{}") };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "none", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .tool, .content = "b", .tool_call_id = "zero", .tool_name = "read_file", .tool_result_status = .success, .tool_result_created_at_ms = 0 },
        .{ .role = .tool, .content = "c", .tool_call_id = "negative", .tool_name = "read_file", .tool_result_status = .success, .tool_result_created_at_ms = -5 },
    };
    const before = io_mod.milliTimestamp();
    const rebuilt = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, rebuilt);
    for (rebuilt.tool_steps[0].tool_results) |result| try std.testing.expect(result.created_at_ms >= before);
}

test "a turn resumed from its checkpoint keeps each result's stamp" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var calls = [_]ToolCall{ toolCall("kept", "read_file", "{}"), toolCall("unstamped", "read_file", "{}") };
    var results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("kept"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .stored_output_bytes = 2, .created_at_ms = 1_700_000_000_123 },
        .{ .tool_call_id = @constCast("unstamped"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .stored_output_bytes = 2 },
    };
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{ .tool_steps = &steps });
    const tool_messages = messages.items[messages.items.len - 2 ..];
    try std.testing.expectEqual(@as(?i64, 1_700_000_000_123), tool_messages[0].tool_result_created_at_ms);
    // A result saved without a time gets one when the turn is rebuilt.
    try std.testing.expectEqual(@as(?i64, null), tool_messages[1].tool_result_created_at_ms);
    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(i64, 1_700_000_000_123), rebuilt.tool_steps[0].tool_results[0].created_at_ms);
    try std.testing.expect(rebuilt.tool_steps[0].tool_results[1].created_at_ms > 0);
}

test "rebuilt tool results keep the times their messages carry" {
    try std.testing.fuzz({}, fuzzStableStamps, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            // Two steps of three and two calls, each result with a time.
            "\x02\x02\x05\x00\x00\x00\x00\x00\x00\x10\x01\x01\x05\x05\x00\x00\x00\x00\x00\x00\x20\x02\x02\x09\x01\x01\x04\x00\x00\x00\x00\x00\x00\x30\x03\x03\x05",
            // One call each with no stamp, a zero, and a negative one.
            "\x01\x02\x00\x01\x01\x02\x01\x02\x02\x02\x00\x00\x00\x00\x00\x00\x07\x00\x03\x03",
            "contents",
            "{\"created_at_ms\":1,\"nested\":{\"created_at_ms\":2}}",
            "quotes \" and \\ and \x01 and \xff\xfe and caf\xc3\xa9 \xe4\xb8\xad",
        }) ++ @import("fuzz_corpus").stable_tool_result_stamps.*),
    });
}

test "every saved input of the stable_tool_result_stamps fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").stable_tool_result_stamps, stable_tool_result_stamps_buffer_bytes);
}

/// The fuzz input read as a plan, a byte at a time, and as zeros once it
/// ends, so every seed of `fuzz_seed.slices` describes a whole turn.
const FuzzPlan = struct {
    bytes: []const u8,
    at: usize = 0,

    fn byte(self: *FuzzPlan) u8 {
        if (self.at >= self.bytes.len) return 0;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    fn below(self: *FuzzPlan, n: u8) u8 {
        return self.byte() % n;
    }

    /// A positive time from the next eight bytes.
    fn time(self: *FuzzPlan) i64 {
        var value: u64 = 0;
        for (0..8) |_| value = (value << 8) | self.byte();
        return @intCast(@max(1, value >> 1));
    }

    /// A piece of the input itself, as a result's text.
    fn text(self: *FuzzPlan) []const u8 {
        const start = self.byte() % (self.bytes.len + 1);
        const end = start + self.byte() % (self.bytes.len - start + 1);
        return self.bytes[start..end];
    }
};

/// The most bytes of an input that `fuzzStableStamps` reads. A saved input past it
/// reads as empty.
const stable_tool_result_stamps_buffer_bytes = 512;

/// Builds a turn of fuzzed tool steps whose results carry fuzzed stamps,
/// some missing or not a time, and requires each of two rebuilds, and the
/// rebuild of the turn resumed from its own execution as a checkpoint
/// resumes it, to give every result the stamp its message carries. A turn
/// whose every result carries one encodes the same bytes each time.
fn fuzzStableStamps(_: void, smith: *std.testing.Smith) !void {
    const session = @import("../../session/session.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var input: [stable_tool_result_stamps_buffer_bytes]u8 = undefined;
    var plan: FuzzPlan = .{ .bytes = input[0..smith.slice(&input)] };

    var messages: std.ArrayList(ChatMessage) = .empty;
    try messages.append(a, .{ .role = .user, .content = "read them" });
    var expected: std.ArrayList(?i64) = .empty;
    var all_stamped = true;
    for (0..plan.below(6)) |step| {
        const calls = try a.alloc(ToolCall, 1 + plan.below(3));
        for (calls, 0..) |*call, index| call.* = toolCall(try a.print("call-{d}-{d}", .{ step, index }), "read_file", "{}");
        try messages.append(a, .{ .role = .assistant, .tool_calls = calls });
        for (calls) |call| {
            const stamp: ?i64 = switch (plan.below(6)) {
                0 => null,
                1 => 0,
                2 => -plan.time(),
                else => plan.time(),
            };
            const usable: ?i64 = if (stamp) |value| (if (value > 0) value else null) else null;
            all_stamped = all_stamped and usable != null;
            try expected.append(a, usable);
            const flags = plan.byte();
            const content = plan.text();
            try messages.append(a, .{
                .role = .tool,
                .content = content,
                .tool_call_id = call.id,
                .tool_name = call.name,
                .tool_result_status = if (flags & 1 == 0) .success else .failure,
                .tool_result_memory = if (flags & 2 == 0) null else .{ .output_bytes = content.len, .stored_output_bytes = content.len },
                .tool_result_created_at_ms = stamp,
            });
        }
    }

    const first = try buildExecutionMemory(a, messages.items);
    const second = try buildExecutionMemory(a, messages.items);
    var index: usize = 0;
    for (first.tool_steps, second.tool_steps) |one, two| {
        for (one.tool_results, two.tool_results) |x, y| {
            if (expected.items[index]) |stamp| {
                try std.testing.expectEqual(stamp, x.created_at_ms);
                try std.testing.expectEqual(stamp, y.created_at_ms);
            }
            index += 1;
        }
    }
    try std.testing.expectEqual(expected.items.len, index);
    if (all_stamped) try std.testing.expectEqualStrings(try encodedTurn(a, first), try encodedTurn(a, second));

    var resumed: std.ArrayList(ChatMessage) = .empty;
    try resumed.append(a, .{ .role = .user, .content = "read them" });
    try session.appendExecutionMemoryChatMessages(a, &resumed, first);
    const third = try buildExecutionMemory(a, resumed.items);
    try std.testing.expectEqual(first.tool_steps.len, third.tool_steps.len);
    for (first.tool_steps, third.tool_steps) |one, three| {
        try std.testing.expectEqual(one.tool_results.len, three.tool_results.len);
        for (one.tool_results, three.tool_results) |x, z| try std.testing.expectEqual(x.created_at_ms, z.created_at_ms);
    }
}

test "empty restored steering keeps its checkpoint boundary" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var steering = [_]types.PersistedSteering{.{ .text = @constCast(""), .after_tool_step_count = 0 }};
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{ .steering = &steering });
    try std.testing.expectEqual(@as(usize, 1), messages.items.len);
    try std.testing.expect(messages.items[0].context_origin == .ordinary);

    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.steering.len);
    try std.testing.expectEqualStrings("", rebuilt.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), try retainedMessageOffset(messages.items, .{ .steering = 1 }));
}

pub fn persistedStatusForCurrentFxLocalResult(
    status: ToolExecutionStatus,
    output: []const u8,
) types.PersistedToolStatus {
    if (status == .failure) return .failure;
    return if (tool_result_errors.isToolOutputError(output)) .failure else .success;
}

pub fn classifyProviderExecutedResultStatus(output: []const u8) types.PersistedToolStatus {
    return if (tool_result_errors.isToolOutputError(output)) .failure else .success;
}

pub const CompactedExecutionBoundary = struct {
    tool_steps: usize = 0,
    steering: usize = 0,

    /// Borrows execution payloads; only the rebased steering and context note
    /// slices use arena.
    pub fn project(self: CompactedExecutionBoundary, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        std.debug.assert(self.tool_steps <= execution.tool_steps.len);
        std.debug.assert(self.steering <= execution.steering.len);
        var projected = execution;
        if (!projected.peer_tainted_prefix and history_range.steeringHasPeerTaint(execution.steering[0..self.steering])) {
            projected.peer_tainted_prefix = true;
        }
        projected.tool_steps = execution.tool_steps[self.tool_steps..];
        projected.steering = execution.steering[self.steering..];
        const covered_notes = history_range.coveredContextNotes(execution, self.tool_steps, self.steering);
        projected.context_notes = try history_range.rebasedContextNotes(arena, execution.context_notes[covered_notes..], self.tool_steps);
        if (self.tool_steps > 0 and projected.steering.len > 0) {
            projected.steering = try arena.dupe(types.PersistedSteering, projected.steering);
            for (projected.steering) |*item| {
                std.debug.assert(item.after_tool_step_count >= self.tool_steps);
                item.after_tool_step_count -= self.tool_steps;
            }
        }
        projected.model_calls = try history_range.rebasedModelCalls(arena, execution.model_calls, self.tool_steps, self.steering, std.math.maxInt(usize));
        return projected;
    }
};

pub fn buildExecutionMemory(alloc: Allocator, within_turn_suffix: []const ChatMessage) !types.ExecutionMemory {
    var execution = try execution_memory_helpers.buildNormalChatExecutionMemory(
        alloc,
        within_turn_suffix,
    );
    errdefer types.freeExecutionMemory(alloc, execution);

    var steering: std.ArrayList(types.PersistedSteering) = .empty;
    errdefer {
        for (steering.items) |item| {
            alloc.free(item.text);
            if (item.assistant_prefix) |prefix| alloc.free(prefix);
        }
        steering.deinit(alloc);
    }
    var context_notes: std.ArrayList(types.PersistedContextNote) = .empty;
    errdefer {
        for (context_notes.items) |item| types.freePersistedContextNote(alloc, item);
        context_notes.deinit(alloc);
    }
    var tool_step_count: usize = 0;
    var assistant_prefix: ?[]const u8 = null;
    for (within_turn_suffix, 0..) |message, index| {
        if (startsPersistedToolStep(within_turn_suffix, index)) {
            tool_step_count += 1;
            assistant_prefix = null;
        } else if (message.role == .assistant) {
            assistant_prefix = message.content;
        }
        if (isContextNote(message)) {
            // fx places a note only at a step boundary, so the steps before
            // it are complete (D93). A note saves the text it sent, so later
            // turns send it unchanged (D95).
            const copy = try alloc.dupe(u8, message.content orelse "");
            errdefer alloc.free(copy);
            const sources = try types.dupeNoteSources(alloc, message.context_note_sources);
            context_notes.append(alloc, .{ .text = copy, .after_tool_step_count = tool_step_count, .sources = sources }) catch |err| {
                types.freeNoteSources(alloc, sources);
                return err;
            };
            continue;
        }
        if (message.role != .user) continue;
        const content = message.content orelse continue;
        const copy = if (message.recovery_prompt)
            // fx's own prompt to a stalled turn is steering the user never
            // typed, so it is saved inside its marker.
            try recovery_prompt.saved(alloc, content)
        else copy: {
            const text = if (message.restored_steering)
                content
            else
                steeringText(content) orelse {
                    assistant_prefix = null;
                    continue;
                };
            break :copy try alloc.dupe(u8, text);
        };
        const prefix_copy = if (assistant_prefix) |prefix|
            alloc.dupe(u8, prefix) catch |err| {
                alloc.free(copy);
                return err;
            }
        else
            null;
        steering.append(alloc, .{
            .text = copy,
            .assistant_prefix = prefix_copy,
            .after_tool_step_count = tool_step_count,
            .input_id = message.input_id,
            .peer_tainted = message.peer_tainted or message.author == .peer or (message.author != .user and agent_frame.isPeerTaintedFrameNoAlloc(copy)),
        }) catch |err| {
            alloc.free(copy);
            if (prefix_copy) |prefix| alloc.free(prefix);
            return err;
        };
        assistant_prefix = null;
    }
    std.debug.assert(tool_step_count == execution.tool_steps.len);
    execution.steering = try steering.toOwnedSlice(alloc);
    execution.context_notes = try context_notes.toOwnedSlice(alloc);
    return execution;
}

fn isContextNote(message: ChatMessage) bool {
    return message.role == .system and message.context_note;
}

fn startsPersistedToolStep(messages: []const ChatMessage, assistant_index: usize) bool {
    const assistant = messages[assistant_index];
    if (assistant.role != .assistant) return false;
    if (assistant.tool_calls.len == 0) return assistant.provider_replay != null or assistant.standalone_response;
    var result_index = assistant_index + 1;
    // A note never ends a step's results (D93).
    while (result_index < messages.len and (messages[result_index].role == .tool or isContextNote(messages[result_index]))) : (result_index += 1) {
        const result_call_id = messages[result_index].tool_call_id orelse continue;
        for (assistant.tool_calls) |call| {
            if (std.mem.eql(u8, call.id, result_call_id)) return true;
        }
    }
    return false;
}

/// Locate the same complete-exchange cut in the original wire messages. Do not
/// rebuild retained tool results: their content and metadata remain untouched.
pub fn retainedMessageOffset(messages: []const ChatMessage, cut: CompactedExecutionBoundary) !usize {
    if (cut.tool_steps == 0 and cut.steering == 0) return 0;
    var steps: usize = 0;
    var steering: usize = 0;
    var prefix_start: usize = 0;
    for (messages, 0..) |message, index| {
        if (startsPersistedToolStep(messages, index)) {
            if (steps == cut.tool_steps and steering == cut.steering) return prefix_start;
            steps += 1;
            // Keep following continuation prompts, but not the completed reply.
            if (message.tool_calls.len == 0) prefix_start = index + 1;
        } else if (message.role == .user and message.content != null and
            (message.restored_steering or message.recovery_prompt or steeringText(message.content.?) != null))
        {
            if (steps == cut.tool_steps and steering == cut.steering) return prefix_start;
            steering += 1;
            prefix_start = index + 1;
        }
        if (message.role == .tool) prefix_start = index + 1;
    }
    if (steps != cut.tool_steps or steering != cut.steering) return error.InvalidContextHistoryStart;
    // The notes that end the messages sit at the cut's own boundary with no
    // steering after them, so the cut keeps them, as
    // `history_range.coveredContextNotes` counts for the saved turn (D93).
    var kept_notes_start = messages.len;
    while (kept_notes_start > 0 and isContextNote(messages[kept_notes_start - 1])) kept_notes_start -= 1;
    return kept_notes_start;
}

test "retained context keeps non-tool continuation messages at a zero cut" {
    const messages = [_]ChatMessage{.{ .role = .assistant, .content = "Current continuation text" }};
    try std.testing.expectEqual(@as(usize, 0), try retainedMessageOffset(&messages, .{}));
}

test "retained standalone cut rebuilds exactly the selected execution suffix" {
    const alloc = std.testing.allocator;
    const call = toolCall("retained", "read_file", "{\"path\":\"a.txt\"}");
    for ([_]bool{ false, true }) |with_replay| {
        const messages = [_]ChatMessage{
            .{
                .role = .assistant,
                .content = if (with_replay) null else "candidate",
                .standalone_response = !with_replay,
                .provider_replay = if (with_replay) .{
                    .source = .{ .provider = .gateway, .model = "test" },
                    .parts_json = "[{\"type\":\"reasoning\",\"text\":\"private\"}]",
                } else null,
            },
            .{ .role = .user, .content = "Continue the turn. fx hook context:\nverify" },
            .{ .role = .assistant, .tool_calls = &.{call} },
            .{ .role = .tool, .content = "result", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        };
        const offset = try retainedMessageOffset(&messages, .{ .tool_steps = 1 });
        try std.testing.expectEqual(@as(usize, 1), offset);
        const retained = try buildExecutionMemory(alloc, messages[offset..]);
        defer types.freeExecutionMemory(alloc, retained);
        try std.testing.expectEqual(@as(usize, 1), retained.tool_steps.len);
        try std.testing.expectEqualStrings(call.id, retained.tool_steps[0].tool_calls[0].id);
        try std.testing.expect(retained.tool_steps[0].provider_replay == null);
    }
}

/// The request copy of `messages`, with each steering message a saved turn
/// restored back in the envelope the model saw when the turn took it. A saved
/// turn keeps steering without its envelope (`steeringText`), so a resumed
/// turn, and every turn after the one a steer joined, would otherwise show it
/// as a plain user message instead of a live update. A parent agent's steering
/// keeps its sender label in the saved text, which tells the two envelopes
/// apart. Empty entries only mark a checkpoint boundary, and an entry already
/// in its envelope and fx's own `resume_notice` stay as they are. Returns
/// `messages` itself when nothing changes; the copy and its text live in
/// `arena`.
fn rewrapRestoredSteering(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const ChatMessage {
    return projectUserMessages(arena, messages, false);
}

test "short response style keeps live and restored steering identical and leaves saved words alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const live = try steeringMessage(arena, "show me");
    const parent = try parentSteeringMessage(arena, "report");
    const original = [_]ChatMessage{
        .{ .role = .user, .content = "Résumé", .human_prompt = true },
        .{ .role = .user, .content = live },
        .{ .role = .user, .content = "show me", .restored_steering = true },
        .{ .role = .user, .content = parent },
        .{ .role = .user, .content = "continue", .recovery_prompt = true },
        .{ .role = .user, .content = "", .human_prompt = true },
        .{ .role = .user, .content = "agent report", .context_origin = .user_turn },
        .{ .role = .assistant, .content = "done" },
        .{ .role = .user, .content = "summary", .context_origin = .handoff },
    };
    const off = try projectUserMessages(arena, &original, false);
    try std.testing.expectEqualStrings("Résumé", off[0].content.?);
    try std.testing.expectEqualStrings(live, off[2].content.?);
    const on = try projectUserMessages(arena, &original, true);
    try std.testing.expectEqualStrings("Résumé\n\nsimple", on[0].content.?);
    try std.testing.expectEqualStrings(try steeringMessage(arena, "show me\n\nsimple"), on[1].content.?);
    try std.testing.expectEqualStrings(on[1].content.?, on[2].content.?);
    try std.testing.expectEqualDeep(@as([]const ChatMessage, original[3..]), on[3..]);
    try std.testing.expectEqualStrings("Résumé", original[0].content.?);
    try std.testing.expectEqualStrings(live, original[1].content.?);
    try std.testing.expectEqualStrings("show me", original[2].content.?);
}

/// Apply the same preference to this turn and its history so later requests
/// keep the same cache prefix. Only the request arena owns the added text.
pub fn projectUserMessages(arena: Allocator, messages: []const ChatMessage, short_requested: bool) Allocator.Error![]const ChatMessage {
    const suffix = if (experiment_build.included) "\n\nsimple" else "";
    const short = suffix.len != 0 and short_requested;
    var result: ?[]ChatMessage = null;
    for (messages, 0..) |message, index| {
        if (message.role != .user) continue;
        const text = message.content orelse continue;
        if (text.len == 0) continue;
        const content = if (short and message.human_prompt)
            try std.mem.concat(arena, u8, &.{ text, suffix })
        else if (short and isUserSteering(message))
            try std.mem.concat(arena, u8, &.{ steering_open, envelopeBody(text, steering_open, steering_close) orelse text, suffix, steering_close })
        else if (message.restored_steering and isBareSteering(text))
            if ((message.author == .parent or message.author == .user) and std.mem.startsWith(u8, text, parent_steering_label))
                try std.mem.concat(arena, u8, &.{ parent_steering_open, text, parent_steering_close })
            else if (message.author == .user)
                try steeringMessage(arena, text)
            else
                continue
        else
            continue;
        const projected = result orelse try arena.dupe(ChatMessage, messages);
        result = projected;
        projected[index].content = content;
    }
    return result orelse messages;
}

test "isUserSteering and projectUserMessages ignore non-user restored steering" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = [_]ChatMessage{
        .{ .role = .user, .author = .peer, .content = "from peer", .restored_steering = true },
        .{ .role = .user, .author = .child, .content = "from child", .restored_steering = true },
        .{ .role = .user, .author = .user, .content = "from user", .restored_steering = true },
    };
    try std.testing.expect(!isUserSteering(messages[0]));
    try std.testing.expect(!isUserSteering(messages[1]));
    try std.testing.expect(isUserSteering(messages[2]));
    const projected = try projectUserMessages(arena, &messages, false);
    try std.testing.expectEqualStrings("from peer", projected[0].content.?);
    try std.testing.expectEqualStrings("from child", projected[1].content.?);
    try std.testing.expect(std.mem.startsWith(u8, projected[2].content.?, steering_open));
}

test "restored steering reaches the request in the envelope the model saw" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const user = try steeringMessage(arena, "focus on rendering");
    const parent = try parentSteeringMessage(arena, "review this change");
    const live = [_]ChatMessage{
        .{ .role = .user, .content = user },
        .{ .role = .user, .content = parent },
    };
    const memory = try buildExecutionMemory(alloc, &live);
    defer types.freeExecutionMemory(alloc, memory);
    // A saved turn comes back as steering's bare text, flagged as steering.
    var restored: std.ArrayList(ChatMessage) = .empty;
    try session.appendExecutionMemoryChatMessages(arena, &restored, memory);
    try std.testing.expectEqual(@as(usize, 2), restored.items.len);
    try std.testing.expect(restored.items[0].restored_steering and steeringText(restored.items[0].content.?) == null);

    const projected = try rewrapRestoredSteering(arena, restored.items);
    try std.testing.expectEqualStrings(user, projected[0].content.?);
    try std.testing.expectEqualStrings(parent, projected[1].content.?);
    // The session's own messages keep the bare text a saved turn holds.
    try std.testing.expectEqualStrings("focus on rendering", restored.items[0].content.?);

    // A checkpoint boundary, an entry already in its envelope, fx's own resume
    // notice, and ordinary text stay as they are.
    const unchanged = [_]ChatMessage{
        .{ .role = .user, .content = "", .restored_steering = true },
        .{ .role = .user, .content = user, .restored_steering = true },
        .{ .role = .user, .content = resume_notice, .restored_steering = true },
        .{ .role = .user, .content = "plain prompt" },
    };
    try std.testing.expect((try rewrapRestoredSteering(arena, &unchanged)).ptr == (&unchanged).ptr);
}

/// Steering the user typed during the turn, and fx's own prompt to a stalled
/// turn, which a cancelled turn keeps: its last request ended with them.
fn isSteering(message: ChatMessage) bool {
    if (message.restored_steering or message.recovery_prompt) return true;
    const content = message.content orelse return false;
    return steeringText(content) != null;
}

/// Where the notes that join `messages` at the next step boundary go. A saved
/// turn restores a boundary's notes before its steering (D93), so a note joins
/// before the steering the last step ended with, such as a continuation prompt,
/// the empty-reply nudge, or steering taken after a reply, and never after it.
/// That steering is the longest tail of steering messages, each with the plain
/// assistant message before it that the save keeps as its prefix. With none,
/// the notes join at the end.
///
/// fx marks every message it sends on its own (`recovery_prompt`), a Stop
/// hook's message and a tool's notice, such as Vision's outage notice, among
/// them, so each is steering and a note joins before it. A user message with
/// no marker would be none of that, and the save would drop it.
pub fn boundaryNotesStart(messages: []const ChatMessage) usize {
    var start = messages.len;
    while (start > 0) {
        const message = messages[start - 1];
        if (message.role != .user or message.content == null or !isSteering(message)) break;
        start -= 1;
        if (start > 0 and messages[start - 1].role == .assistant and !startsPersistedToolStep(messages, start - 1)) start -= 1;
    }
    return start;
}

fn steeringText(content: []const u8) ?[]const u8 {
    // A subagent's report or message a boundary took keeps its frame, which
    // names it as untrusted agent output wherever it is replayed.
    if (agent_frame.isFrame(content)) return content;
    // Keep the sender label in persisted text and ordinary history replay.
    if (envelopeBody(content, parent_steering_open, parent_steering_close)) |body| return body;
    return envelopeBody(content, steering_open, steering_close);
}

/// Which steering and feedback a cancelled turn keeps is modeled in
/// `tests/tla/session_manager/rollout/pr-1092/PR1092Steering.tla`.
pub fn buildInterruptedExecutionMemory(
    alloc: Allocator,
    current_turn_messages: []const ChatMessage,
    active_tool_call: ?ToolCall,
) !types.ExecutionMemory {
    var filtered: std.ArrayList(ChatMessage) = .empty;
    defer filtered.deinit(alloc);
    try filtered.ensureTotalCapacity(alloc, current_turn_messages.len);
    var allocated_call_slices: std.ArrayList([]ToolCall) = .empty;
    defer {
        for (allocated_call_slices.items) |calls| alloc.free(calls);
        allocated_call_slices.deinit(alloc);
    }

    var active_group_index: ?usize = null;
    if (active_tool_call) |active| {
        for (current_turn_messages, 0..) |message, index| {
            for (message.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, active.id)) active_group_index = index;
            }
        }
    }
    var i: usize = 0;
    while (i < current_turn_messages.len) {
        const item = current_turn_messages[i];
        if (item.role != .assistant or item.tool_calls.len == 0) {
            try filtered.append(alloc, item);
            i += 1;
            continue;
        }

        var result_end = i + 1;
        while (result_end < current_turn_messages.len and
            current_turn_messages[result_end].role == .tool) : (result_end += 1)
        {}
        const result_messages = current_turn_messages[i + 1 .. result_end];
        var user_tail_end = result_end;
        // A note at the step's boundary does not end the feedback after it.
        while (user_tail_end < current_turn_messages.len and
            (current_turn_messages[user_tail_end].role == .user or isContextNote(current_turn_messages[user_tail_end]))) : (user_tail_end += 1)
        {}
        const user_tail = current_turn_messages[result_end..user_tail_end];

        var completed_count: usize = 0;
        for (item.tool_calls) |call| {
            if (active_tool_call) |active| {
                if (active_group_index == i and std.mem.eql(u8, call.id, active.id)) continue;
            }
            if (hasToolResultForCall(result_messages, call.id)) {
                completed_count += 1;
            }
        }

        if (item.provider_replay != null and completed_count != item.tool_calls.len) {
            debug_trace.logf("session", "provider replay omitted reason=interrupted_incomplete_association source_calls={d} completed_calls={d}", .{ item.tool_calls.len, completed_count });
        }
        if (completed_count > 0) {
            const calls = try alloc.alloc(ToolCall, completed_count);
            errdefer alloc.free(calls);
            try allocated_call_slices.append(alloc, calls);

            var completed_index: usize = 0;
            for (item.tool_calls) |call| {
                if (active_tool_call) |active| {
                    if (active_group_index == i and std.mem.eql(u8, call.id, active.id)) continue;
                }
                if (!hasToolResultForCall(result_messages, call.id)) continue;
                calls[completed_index] = call;
                completed_index += 1;
            }

            var projected = item;
            projected.tool_calls = calls;
            if (completed_count != item.tool_calls.len) projected.provider_replay = null;
            filtered.appendAssumeCapacity(projected);
            for (result_messages) |result| {
                const result_call_id = result.tool_call_id orelse continue;
                if (execution_memory_helpers.findToolCallById(
                    calls,
                    result_call_id,
                ) != null) {
                    filtered.appendAssumeCapacity(result);
                }
            }
            for (user_tail) |entry| {
                if (isContextNote(entry)) {
                    filtered.appendAssumeCapacity(entry);
                    continue;
                }
                if (!entry.permission_feedback and !isSteering(entry)) continue;
                if (entry.tool_call_id) |source_tool_call_id| {
                    if (execution_memory_helpers.findToolCallById(calls, source_tool_call_id) == null) {
                        continue;
                    }
                }
                filtered.appendAssumeCapacity(entry);
            }
        } else for (user_tail) |entry| {
            // The step leaves without a result; a note after it stays, at
            // the boundary before that step.
            if (isContextNote(entry)) filtered.appendAssumeCapacity(entry);
        }
        i = user_tail_end;
    }

    return buildExecutionMemory(alloc, filtered.items);
}

/// Whether `buildInterruptedExecutionMemory` already emitted the interrupted
/// step's assistant message carrying `partial_assistant` into
/// `execution.tool_steps` (because at least one sibling call in that step
/// completed). When true, saving `partial_assistant` again on
/// `HistoryTurn.interrupted.assistant` would duplicate that prose and split
/// the resumed tool group.
pub fn interruptedStepPersistedAssistant(
    current_turn_messages: []const ChatMessage,
    active_tool_call: ?ToolCall,
    partial_assistant: ?[]const u8,
) bool {
    const text = partial_assistant orelse return false;
    if (text.len == 0) return false;
    const active = active_tool_call orelse return false;
    var active_group_index: ?usize = null;
    for (current_turn_messages, 0..) |message, index| {
        for (message.tool_calls) |call| {
            if (std.mem.eql(u8, call.id, active.id)) active_group_index = index;
        }
    }
    const group_index = active_group_index orelse return false;
    const item = current_turn_messages[group_index];
    if (item.role != .assistant or item.tool_calls.len == 0) return false;
    const content = item.content orelse return false;
    if (!std.mem.eql(u8, content, text)) return false;

    var result_end = group_index + 1;
    while (result_end < current_turn_messages.len and
        current_turn_messages[result_end].role == .tool) : (result_end += 1)
    {}
    const result_messages = current_turn_messages[group_index + 1 .. result_end];
    for (item.tool_calls) |call| {
        if (std.mem.eql(u8, call.id, active.id)) continue;
        if (hasToolResultForCall(result_messages, call.id)) return true;
    }
    return false;
}

pub fn retainCancelledCommandReplay(
    arena: Allocator,
    result_memory: ?types.ToolResultMemory,
    capture: ?*command_replay_store.Capture,
) ?types.CancelledCommandPresentation {
    if (capture) |candidate| {
        const replay: ?types.CommandOutputReplay = switch (candidate.policy()) {
            .required => blk: {
                const descriptor = candidate.retainRequired(arena) catch |err| {
                    debug_trace.logf(
                        "session",
                        "cancelled command replay retention unavailable err={s}",
                        .{@errorName(err)},
                    );
                    break :blk .unavailable;
                } orelse break :blk null;
                break :blk .{ .available = descriptor };
            },
            .best_effort => candidate.retain(arena),
        };
        if (replay) |retained| return .{ .output_replay = retained };
    }
    const replay = if (result_memory) |memory|
        memory.command_output_replay
    else
        null;
    return if (replay) |value| .{ .output_replay = value } else null;
}

test "interrupted execution keeps replay only for an unchanged completed batch" {
    const alloc = std.testing.allocator;
    const call = toolCall("completed", "read_file", "{\"path\":\"a.txt\"}");
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = .gateway, .model = "test" },
        .parts_json = "[{\"type\":\"reasoning\",\"text\":\"kept\"},{\"type\":\"tool-call\",\"toolCallId\":\"completed\"}]",
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call}, .provider_replay = replay },
        .{ .role = .tool, .content = "result", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
    };
    const completed = try buildInterruptedExecutionMemory(alloc, &messages, null);
    defer types.freeExecutionMemory(alloc, completed);
    try std.testing.expectEqual(@as(usize, 1), completed.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, completed.tool_steps[0].provider_replay.?.parts_json);
    const cancelled = try buildInterruptedExecutionMemory(alloc, &messages, call);
    defer types.freeExecutionMemory(alloc, cancelled);
    try std.testing.expectEqual(@as(usize, 0), cancelled.tool_steps.len);
    try std.testing.expectEqualStrings(replay.parts_json, messages[0].provider_replay.?.parts_json);
}

test "interrupted execution preserves a compacted prefix when later calls reuse an id" {
    const alloc = std.testing.allocator;
    const guidance = try steeringMessage(alloc, "Keep the original constraint.");
    defer alloc.free(guidance);
    const call = toolCall("reused", "read_file", "{\"path\":\"first.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = guidance },
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{ .role = .tool, .content = "completed", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success },
        .{ .role = .assistant, .tool_calls = &.{call} },
    };
    const interrupted = try buildInterruptedExecutionMemory(alloc, &messages, call);
    defer types.freeExecutionMemory(alloc, interrupted);
    try std.testing.expectEqual(@as(usize, 1), interrupted.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), interrupted.steering.len);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const boundary = CompactedExecutionBoundary{ .tool_steps = 1, .steering = 1 };
    const suffix = try boundary.project(arena.allocator(), interrupted);
    try std.testing.expectEqual(@as(usize, 0), suffix.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 0), suffix.steering.len);
}

test "interrupted execution memory retains marked feedback through mixed user tail" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{\"command\":\"printf first\"}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{\"command\":\"printf second\"}" },
        .{ .id = "call_active", .name = "run_command", .arguments_json = "{\"command\":\"printf active\"}" },
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "first command completed", .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success },
        .{ .role = .tool, .content = "second command completed", .tool_call_id = calls[1].id, .tool_name = calls[1].name, .tool_result_status = .success },
        .{ .role = .user, .content = "first command feedback marker", .tool_call_id = calls[0].id, .permission_feedback = true },
        .{ .role = .user, .content = "custom hint", .permission_feedback = false },
        .{ .role = .user, .content = "second command feedback marker", .tool_call_id = calls[1].id, .permission_feedback = true },
    };

    const memory = try buildInterruptedExecutionMemory(alloc, &messages, calls[2]);
    defer types.freeExecutionMemory(alloc, memory);

    const results = memory.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results[0].permission_feedback.len);
    try std.testing.expectEqualStrings("first command feedback marker", results[0].permission_feedback[0]);
    try std.testing.expectEqual(@as(usize, 1), results[1].permission_feedback.len);
    try std.testing.expectEqualStrings("second command feedback marker", results[1].permission_feedback[0]);
}

test "interrupted execution memory keeps steering typed right after a tool result" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{
        .{ .id = "call_done", .name = "subagent", .arguments_json = "{\"request\":{\"action\":\"run\",\"task\":\"work\"}}" },
        .{ .id = "call_active", .name = "read_file", .arguments_json = "{\"path\":\"a.txt\"}" },
    };
    const steering = try steeringMessage(alloc, "check the tests too");
    defer alloc.free(steering);
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..1] },
        .{ .role = .tool, .content = "child is still running", .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success },
        .{ .role = .user, .content = steering },
        .{ .role = .user, .content = "custom hint", .permission_feedback = false },
        .{ .role = .assistant, .content = "on it" },
        .{ .role = .assistant, .tool_calls = calls[1..2] },
    };

    const memory = try buildInterruptedExecutionMemory(alloc, &messages, calls[1]);
    defer types.freeExecutionMemory(alloc, memory);

    // The cancelled turn keeps what the user typed, after the step it
    // followed; an unmarked plain message still stays out.
    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqualStrings("check the tests too", memory.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), memory.steering[0].after_tool_step_count);
}

test "interrupted execution memory keeps fx's prompt to a stalled turn" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{toolCall("call_done", "read_file", "{\"path\":\"a.txt\"}")};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_done", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = "Summarize what you just did.", .recovery_prompt = true },
    };

    const memory = try buildInterruptedExecutionMemory(alloc, &messages, null);
    defer types.freeExecutionMemory(alloc, memory);

    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), memory.steering.len);
    try std.testing.expectEqual(@as(usize, 1), memory.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("Summarize what you just did.", recovery_prompt.fromSaved(memory.steering[0].text).?);
}

fn hasToolResultForCall(
    result_messages: []const ChatMessage,
    call_id: []const u8,
) bool {
    for (result_messages) |result| {
        if (result.tool_call_id) |result_call_id| {
            if (std.mem.eql(u8, result_call_id, call_id)) return true;
        }
    }
    return false;
}

pub fn prepareToolExecutionOutput(
    arena: Allocator,
    config: Config,
    max_tool_result_bytes: usize,
    tool_call: ToolCall,
    execution: runtime_tool_contracts.ToolExecutionResult,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    return prepareExecutionOutputIn(arena, .of(config), max_tool_result_bytes, tool_call, execution, capture);
}

/// Prepares `answer`, the answer a host took for the question `call` asks
/// while no turn ran, such as one that waited in the control dir for a
/// stopped turn, as a live answer's result is prepared: within
/// `max_tool_result_bytes`, its whole body stored in the session behind a
/// preview's handle when it is larger, and marked as the user's words.
/// Allocates in `arena`.
pub fn prepareHostAnswer(
    arena: Allocator,
    capability: ?*session_child_store.SessionChildCapability,
    max_tool_result_bytes: usize,
    call: ToolCall,
    answer: []const u8,
) !result_store.PreparedResult {
    return prepareExecutionOutputIn(arena, .{ .session_child_capability = capability }, max_tool_result_bytes, call, .{ .status = .success, .model_output = answer }, null);
}

/// Where a result larger than its limit keeps its whole body: the session's
/// side files, or a folder. The two fields of `Config` that preparing a
/// result reads.
const ResultStorage = struct {
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    tool_result_dir: ?[]const u8 = null,

    fn of(config: Config) ResultStorage {
        return .{ .session_child_capability = config.session_child_capability, .tool_result_dir = config.tool_result_dir };
    }
};

fn prepareExecutionOutputIn(
    arena: Allocator,
    storage: ResultStorage,
    max_tool_result_bytes: usize,
    tool_call: ToolCall,
    execution: runtime_tool_contracts.ToolExecutionResult,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    // Match `retainToolImages`: only reserve when images are still inline and a
    // `session_child_capability` exists to persist them (never `tool_result_dir`).
    const reserve_saved_images = storage.session_child_capability != null and
        if (execution.tool_result_memory) |memory| memory.tool_images.len > 0 and memory.tool_image_handle == null else false;
    var prepared = if (execution.model_content_kind != .complete_skill or execution.status != .success)
        try prepareCapturedOutputIn(arena, storage, max_tool_result_bytes, tool_call, execution.model_output, capture, reserve_saved_images)
    else blk: {
        if (capture != null) return error.InvalidSkillContentResult;
        const full = try text_utils.sanitizeModelText(arena, execution.model_output);
        defer if (full.ptr != execution.model_output.ptr) arena.free(full);
        if (full.len > max_tool_result_bytes) return error.SkillContentLimitExceeded;
        var skill_prepared = try prepareCapturedOutputIn(arena, storage, max_tool_result_bytes, tool_call, full, null, false);
        if (!std.mem.eql(u8, skill_prepared.model_output, full)) {
            const whole = try arena.dupe(u8, full);
            arena.free(skill_prepared.model_output);
            skill_prepared.model_output = whole;
        }
        skill_prepared.memory.truncated = false;
        break :blk skill_prepared;
    };
    if (execution.status == .success and
        tool_call.executionProvenance() == .fx_local and
        std.mem.eql(u8, tool_call.name, types.user_question_tool_name))
    {
        const clean_answer = try tool_result_limits.prepareSanitizedOutput(arena, execution.model_output);
        if (try types.isUserAnswer(arena, tool_call.name, .fx_local, .success, clean_answer)) {
            prepared.memory.user_answer_text = clean_answer;
        } else {
            arena.free(clean_answer);
        }
    }
    if (execution.status == .failure and !prepared.memory.truncated) {
        if (execution.display_output) |display| {
            const clean = try tool_result_limits.prepareSanitizedOutput(arena, display);
            if (clean.len > 0 and !std.mem.eql(u8, clean, prepared.model_output)) {
                prepared.memory.display_output = clean;
            } else {
                arena.free(clean);
            }
        }
    }
    return prepared;
}

pub fn prepareToolModelOutput(
    arena: Allocator,
    config: Config,
    max_tool_result_bytes: usize,
    tool_call: ToolCall,
    raw_output: []const u8,
) !result_store.PreparedResult {
    return prepareCapturedToolModelOutput(
        arena,
        config,
        max_tool_result_bytes,
        tool_call,
        raw_output,
        null,
    );
}

pub fn prepareCapturedToolModelOutput(
    arena: Allocator,
    config: Config,
    max_tool_result_bytes: usize,
    tool_call: ToolCall,
    raw_output: []const u8,
    capture: ?*command_replay_store.Capture,
) !result_store.PreparedResult {
    return prepareCapturedOutputIn(arena, .of(config), max_tool_result_bytes, tool_call, raw_output, capture, false);
}

fn prepareCapturedOutputIn(
    arena: Allocator,
    storage: ResultStorage,
    max_tool_result_bytes: usize,
    tool_call: ToolCall,
    raw_output: []const u8,
    capture: ?*command_replay_store.Capture,
    reserve_saved_images: bool,
) !result_store.PreparedResult {
    const saved_images_reserve: usize = if (reserve_saved_images) result_store.saved_image_notice_reserve_bytes else 0;
    if (std.mem.eql(u8, tool_call.name, "read_tool_result")) {
        const prepared = try tool_result_limits.prepareModelOutputWithTruncation(
            arena,
            tool_call.name,
            raw_output,
            max_tool_result_bytes -| saved_images_reserve,
        );
        errdefer arena.free(prepared.model_output);
        var memory: types.ToolResultMemory = .{
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        };
        if (prepared.truncated and
            (storage.session_child_capability != null or storage.tool_result_dir != null))
        {
            const complete_output = try text_utils.sanitizeModelText(arena, raw_output);
            defer if (complete_output.ptr != raw_output.ptr) arena.free(complete_output);
            memory.output_handle = if (storage.session_child_capability) |capability|
                try result_store.storeLargeResultManaged(arena, capability, tool_call.id, tool_call.name, complete_output)
            else
                try result_store.storeLargeResult(arena, storage.tool_result_dir.?, tool_call.id, tool_call.name, complete_output);
            memory.stored_output_bytes = complete_output.len;
        }
        return .{
            .model_output = prepared.model_output,
            .memory = memory,
        };
    }
    const effective_cap = tool_result_limits.effectiveInlineCapForTool(tool_call.name, max_tool_result_bytes) -| saved_images_reserve;
    const required_command_replay = if (capture) |candidate|
        candidate.policy() == .required
    else
        false;
    const saved = storage.session_child_capability != null or storage.tool_result_dir != null;
    if (!required_command_replay and (saved or types.isMcpToolName(tool_call.name))) {
        // The store copies the model view and writes the full result before returning.
        const sanitized = try text_utils.sanitizeModelText(arena, raw_output);
        defer if (sanitized.ptr != raw_output.ptr) arena.free(sanitized);
        if (storage.session_child_capability) |capability| {
            return result_store.prepareManaged(
                arena,
                capability,
                tool_call.id,
                tool_call.name,
                raw_output.len,
                sanitized,
                effective_cap,
            );
        }
        if (storage.tool_result_dir) |dir| {
            return result_store.prepare(
                arena,
                dir,
                tool_call.id,
                tool_call.name,
                raw_output.len,
                sanitized,
                effective_cap,
            );
        }
        return result_store.prepareUnsavedPreview(
            arena,
            raw_output.len,
            sanitized,
            effective_cap,
        );
    }
    const model_output_budget = if (required_command_replay)
        effective_cap -| command_replay_store.model_handle_notice_reserve_bytes
    else
        effective_cap;
    const prepared = try tool_result_limits.prepareModelOutputHeadTailWithTruncation(
        arena,
        tool_call.name,
        raw_output,
        model_output_budget,
    );
    return .{
        .model_output = prepared.model_output,
        .memory = .{
            .output_bytes = raw_output.len,
            .stored_output_bytes = prepared.model_output.len,
            .truncated = prepared.truncated,
        },
    };
}

/// Retains the original tool images so later requests can project a safe view.
/// Persists to the session store using scratch off the turn arena and records
/// the handle while keeping `memory.tool_images` inline for the current turn:
/// tool execution already placed them on the turn arena, so keeping them avoids
/// reloading and re-parsing from disk on every remaining step of the turn, and
/// `makePersistedToolResult` drops inline copies once the turn persists.
pub fn retainToolImages(arena: Allocator, config: Config, max_tool_result_bytes: usize, call: ToolCall, prepared: *result_store.PreparedResult) !void {
    _ = max_tool_result_bytes;
    const memory = &prepared.memory;
    if (memory.tool_images.len == 0 or memory.tool_image_handle != null) return;
    // A host whose terminal draws images shows them whether or not the
    // session saves them.
    if (comptime experiment_build.included) {
        if (config.tool_image_display) |display| memory.tool_image_views = try display.views(arena, memory.tool_images);
    }
    const capability = config.session_child_capability orelse return;
    const scratch = tool_dispatch.presentation_scratch_allocator;
    const stored_handle = result_store.storeToolImages(scratch, capability, call.id, call.name, memory.tool_images) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("session", "tool images remain inline because artifact storage failed call_id={s} err={s}", .{ call.id, @errorName(err) });
        return;
    };
    defer scratch.free(stored_handle);
    const handle = try arena.dupe(u8, stored_handle);
    // Keep `model_output` and `truncated` clean; `projectSavedImagesNotice`
    // synthesizes the `Saved images:` line once at request projection time.
    memory.tool_image_handle = handle;
}

fn hasSavedImagesNotice(content: []const u8, handle: []const u8) bool {
    if (!std.mem.startsWith(u8, content, result_store.saved_images_prefix)) return false;
    if (handle.len == 0) return true;
    const rest = content[result_store.saved_images_prefix.len..];
    return std.mem.startsWith(u8, rest, handle) and rest.len > handle.len and rest[handle.len] == '.';
}

fn savedImagesNoticeHandle(message: ChatMessage) ?[]const u8 {
    if (message.role != .tool) return null;
    const memory = message.tool_result_memory orelse return null;
    const handle = memory.tool_image_handle orelse return null;
    if (hasSavedImagesNotice(message.content orelse "", handle)) return null;
    return handle;
}

fn applySavedImagesNotice(arena: Allocator, message: *ChatMessage) Allocator.Error!void {
    const handle = savedImagesNoticeHandle(message.*) orelse return;
    const notice = try result_store.formatSavedImagesNotice(arena, handle);
    message.content = try std.mem.concat(arena, u8, &.{ notice, message.content orelse "" });
}

/// Prepends `Saved images:` once per tool message carrying `tool_image_handle`
/// whose content does not already start with the exact `Saved images: <handle>.`
/// prefix (or `Saved images: ` when `handle` is empty). Never re-slices against
/// `max_tool_result_bytes` so live and resumed requests match across cap changes.
pub noinline fn projectSavedImagesNotice(arena: Allocator, messages: []const ChatMessage) Allocator.Error![]const ChatMessage {
    var projected: ?[]ChatMessage = null;
    for (messages, 0..) |message, index| {
        if (savedImagesNoticeHandle(message) == null) continue;
        const out = projected orelse try arena.dupe(ChatMessage, messages);
        projected = out;
        try applySavedImagesNotice(arena, &out[index]);
    }
    return projected orelse messages;
}

/// Appends saved history as chat messages and injects `Saved images:` on each
/// appended tool message carrying `tool_image_handle`, so compaction (`turnsFrom`,
/// `T<n>` records, summaries, and `compactWithProvider`) preserves reload handles.
pub noinline fn appendCompactionHistoryMessages(
    alloc: Allocator,
    messages: *std.ArrayList(ChatMessage),
    history: []const types.HistoryTurn,
) (Allocator.Error || error{InvalidReplayHandle})!void {
    const start = messages.items.len;
    try session_runtime.appendHistoryChatMessages(alloc, messages, history);
    for (messages.items[start..]) |*message| {
        try applySavedImagesNotice(alloc, message);
    }
}

fn needsImageMaterialization(messages: []const ChatMessage) bool {
    for (messages) |message| {
        const memory = message.tool_result_memory orelse continue;
        if (memory.tool_images.len == 0 and memory.tool_image_handle != null) return true;
    }
    return false;
}

/// Loads stored tool images for a request without changing session history.
pub fn materializeToolImages(arena: Allocator, config: Config, max_tool_result_bytes: usize, messages: []const ChatMessage) ![]const ChatMessage {
    if (!needsImageMaterialization(messages)) return messages;
    const materialized = try arena.dupe(ChatMessage, messages);
    for (materialized) |*message| {
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len == 0) {
                const handle = memory.tool_image_handle orelse continue;
                const capability = config.session_child_capability orelse {
                    message.content = try prependImageNotice(arena, "[Stored tool image is unavailable in this session.]\n", message.content orelse "", max_tool_result_bytes);
                    continue;
                };
                memory.tool_images = result_store.loadToolImages(arena, capability, handle) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    const notice = try arena.print("[Stored tool image unavailable: {s}]\n", .{@errorName(err)});
                    message.content = try prependImageNotice(arena, notice, message.content orelse "", max_tool_result_bytes);
                    continue;
                };
            }
        }
    }
    return materialized;
}

pub fn requestToolImageFits(image: types.ToolImage, max_dimension: u32) bool {
    const dimensions = image_data.encodedImageDimensions(image.data) orelse return false;
    return !dimensions.exceeds(max_dimension) and
        image.data.len <= image_data.max_encoded_image_bytes and
        image_data.supportedMediaType(image.mime_type);
}

pub noinline fn writeWithheldToolImageNotice(writer: *std.Io.Writer, image: types.ToolImage, max_dimension: u32) std.Io.Writer.Error!void {
    const dimensions = image_data.encodedImageDimensions(image.data);
    if (dimensions) |size| {
        try fmt_rt.print(writer, "[Image not sent: {s} is {d}x{d} pixels; this request permits at most {d} per side and 5 MiB encoded per image. ", .{ image.mime_type, size.width, size.height, max_dimension });
    } else if (image.source_ref != null and image.data.len == 0) {
        try fmt_rt.print(writer, "[Image not sent: only a host source reference was supplied; this request permits at most {d} per side and 5 MiB encoded per image. ", .{max_dimension});
    } else {
        try writer.writeAll("[Image not sent: its dimensions could not be verified. ");
    }
    if (image.source_ref) |source_ref| {
        try image_data.writeHostImageRecoveryNotice(writer, source_ref, max_dimension);
    } else {
        try writer.writeAll("If this tool result names a local file, use an available image tool to save a smaller copy, then read_file the copy. If no tool or path is available, ask the user; ask before installing software.]\n");
    }
}

/// Builds a safe request view without changing the tool images saved in history.
fn withholdRequestToolImages(arena: Allocator, messages: []const ChatMessage, max_dimension: u32, text_limit: usize) ![]const ChatMessage {
    var projected: ?[]ChatMessage = null;
    for (messages, 0..) |message, index| {
        const memory = message.tool_result_memory orelse continue;
        const has_unsafe = for (memory.tool_images) |image| {
            if (!requestToolImageFits(image, max_dimension)) break true;
        } else false;
        if (!has_unsafe) continue;
        var kept: std.ArrayList(types.ToolImage) = try .initCapacity(arena, memory.tool_images.len);
        var notice: std.Io.Writer.Allocating = .init(arena);
        for (memory.tool_images) |image| {
            if (requestToolImageFits(image, max_dimension)) {
                kept.appendAssumeCapacity(image);
                continue;
            }
            try writeWithheldToolImageNotice(&notice.writer, image, max_dimension);
        }
        const dropped = memory.tool_images.len - kept.items.len;
        if (dropped == 0) continue;
        debug_trace.logf("images", "event=tool_images_withheld reason=dimensions_exceed_limit count={d}", .{dropped});
        const output = projected orelse try arena.dupe(ChatMessage, messages);
        projected = output;
        output[index].tool_result_memory.?.tool_images = kept.items;
        output[index].content = try prependImageNotice(arena, notice.written(), message.content orelse "", text_limit);
    }
    return projected orelse messages;
}

pub fn prependImageNotice(alloc: Allocator, notice: []const u8, content: []const u8, limit: usize) Allocator.Error![]u8 {
    const utf8_prefix_length = @import("../../config/context_limits.zig").utf8PrefixLength;
    const notice_keep = utf8_prefix_length(notice, limit);
    const keep = utf8_prefix_length(content, limit -| notice.len);
    return std.mem.concat(alloc, u8, &.{ notice[0..notice_keep], content[0..keep] });
}

fn testEncodedToolImage(arena: Allocator, bytes: []const u8, mime_type: []const u8) !types.ToolImage {
    const encoded = try arena.alloc(u8, std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(bytes.len));
    _ = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(encoded, bytes);
    return .{ .data = encoded, .mime_type = try arena.dupe(u8, mime_type) };
}

fn testPngHeaderToolImage(arena: Allocator, width: u32, height: u32) !types.ToolImage {
    return testEncodedToolImage(arena, &image_data.testPngHeader(width, height), "image/png");
}

fn testJpegHeaderToolImage(arena: Allocator, width: u16, height: u16) !types.ToolImage {
    return testEncodedToolImage(arena, &image_data.testJpeg(width, height), "image/jpeg");
}

fn testImageConfig(cancel: *std.atomic.Value(bool)) Config {
    return .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = cancel,
        .recovery_retry_budget_ms = null,
    };
}

test "request projection withholds unsafe tool images without changing history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]types.ToolImage{
        try testPngHeaderToolImage(arena, 3420, 2224),
        try testJpegHeaderToolImage(arena, 8001, 1),
        try testPngHeaderToolImage(arena, 1, 1),
    };
    const messages = [_]ChatMessage{.{ .role = .tool, .content = "<path>frame.png</path>", .tool_result_memory = .{ .tool_images = &images } }};
    const normal = try withholdRequestToolImages(arena, &messages, 8000, 4096);
    try std.testing.expectEqual(@as(usize, 2), normal[0].tool_result_memory.?.tool_images.len);
    const strict = try withholdRequestToolImages(arena, &messages, 2000, 4096);
    try std.testing.expectEqual(@as(usize, 1), strict[0].tool_result_memory.?.tool_images.len);
    try std.testing.expect(std.mem.find(u8, strict[0].content.?, "<path>frame.png</path>") != null);
    try std.testing.expectEqual(@as(usize, 3), messages[0].tool_result_memory.?.tool_images.len);
}

test "retaining tool results leaves original images in history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const images = [_]types.ToolImage{try testPngHeaderToolImage(arena, 3420, 2224)};
    var prepared = result_store.PreparedResult{ .model_output = "source <path>frame.png</path>", .memory = .{ .tool_images = &images } };
    try retainToolImages(arena, testImageConfig(&cancel), tool_result_limits.min_configured_tool_result_bytes, toolCall("call_frame", "read_file", "{}"), &prepared);
    try std.testing.expectEqual(@as(usize, 1), prepared.memory.tool_images.len);
    try std.testing.expectEqualStrings(images[0].data, prepared.memory.tool_images[0].data);
    try std.testing.expectEqualStrings("source <path>frame.png</path>", prepared.model_output);
}

test "a host that draws images gets a view of each tool image, saved session or not; another host gets none" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");
    var display: tool_image_display.Store = .{ .alloc = alloc, .dir_path = try alloc.print("{s}/images", .{root}), .terminal_draws = .init(true) };
    defer display.deinit();

    const images = [_]types.ToolImage{try testEncodedToolImage(arena, try tool_image_display.testPng(arena, 1200, 675, 16), "image/png")};
    const call = toolCall("call_preview", "mcp_design_preview", "{}");

    var plain = result_store.PreparedResult{ .model_output = "preview", .memory = .{ .tool_images = &images } };
    try retainToolImages(arena, testImageConfig(&cancel), tool_result_limits.min_configured_tool_result_bytes, call, &plain);
    try std.testing.expectEqual(@as(usize, 0), plain.memory.tool_image_views.len);

    var config = testImageConfig(&cancel);
    config.tool_image_display = &display;
    var shown = result_store.PreparedResult{ .model_output = "preview", .memory = .{ .tool_images = &images } };
    try retainToolImages(arena, config, tool_result_limits.min_configured_tool_result_bytes, call, &shown);
    try std.testing.expectEqual(@as(usize, 1), shown.memory.tool_image_views.len);
    try std.testing.expectEqual(@as(u32, 1200), shown.memory.tool_image_views[0].width_px);
    try std.testing.expectEqual(@as(u32, 675), shown.memory.tool_image_views[0].height_px);
    // What the model reads does not change with the host.
    try std.testing.expectEqualStrings(plain.model_output, shown.model_output);
    try std.testing.expectEqual(@as(usize, 1), shown.memory.tool_images.len);
}

test "retainToolImages keeps store scratch off the turn arena and leaves images inline for the turn" {
    const TurnArena = @import("../../shared/testing_allocator.zig").TurnArena;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, root, .tool_results, .writable);
    defer capability.deinit();
    var readonly = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, root, .tool_results, .read_only);
    defer readonly.deinit();

    const png = try tool_image_display.testPng(alloc, 320, 180, 64 * 1024);
    defer alloc.free(png);
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const mime = try alloc.dupe(u8, "image/png");
    defer alloc.free(mime);
    const images = [_]types.ToolImage{.{ .data = encoded, .mime_type = mime }};
    const call = toolCall("call_saved_frame", "read_file", "{\"path\":\"frame.png\"}");

    var cancel = std.atomic.Value(bool).init(false);
    var display: tool_image_display.Store = .{
        .alloc = alloc,
        .dir_path = try alloc.print("{s}/display", .{root}),
        .terminal_draws = .init(true),
    };
    defer display.deinit();

    var config = testImageConfig(&cancel);
    config.session_child_capability = &capability;
    if (comptime experiment_build.included) config.tool_image_display = &display;

    var turn = TurnArena.init();
    defer turn.deinit();
    var prepared = result_store.PreparedResult{
        .model_output = "<path>frame.png</path>",
        .memory = .{ .tool_images = &images },
    };
    try retainToolImages(turn.allocator(), config, tool_result_limits.min_configured_tool_result_bytes, call, &prepared);

    const handle = prepared.memory.tool_image_handle orelse return error.TestExpectedStoredImageHandle;
    try std.testing.expect(result_store.isImageHandle(handle));
    // Inline images stay available for remaining steps in the current turn so
    // materializeToolImages does not reload them from disk on every step.
    try std.testing.expectEqual(@as(usize, 1), prepared.memory.tool_images.len);
    if (comptime experiment_build.included) {
        try std.testing.expectEqual(@as(usize, 1), prepared.memory.tool_image_views.len);
    }
    try std.testing.expect(turn.requested_bytes < encoded.len / 2);

    // Persisted / resumed messages carry only the handle; materialization reloads
    // them using off-arena read/parse scratch.
    var request_arena = TurnArena.init();
    defer request_arena.deinit();
    var persisted_memory = prepared.memory;
    persisted_memory.tool_images = &.{};
    const messages = [_]ChatMessage{.{
        .role = .tool,
        .content = prepared.model_output,
        .tool_result_memory = persisted_memory,
    }};
    const materialized = try materializeToolImages(
        request_arena.allocator(),
        config,
        tool_result_limits.min_configured_tool_result_bytes,
        &messages,
    );
    try std.testing.expectEqual(@as(usize, 1), materialized[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings(encoded, materialized[0].tool_result_memory.?.tool_images[0].data);
    try std.testing.expectEqualStrings("image/png", materialized[0].tool_result_memory.?.tool_images[0].mime_type);
    try std.testing.expectEqual(@as(usize, 0), messages[0].tool_result_memory.?.tool_images.len);
    try std.testing.expect(request_arena.requested_bytes < encoded.len + 4096);

    // Storage failure keeps the inline image intact without publishing a handle.
    var failed_config = testImageConfig(&cancel);
    failed_config.session_child_capability = &readonly;
    var failed_turn = TurnArena.init();
    defer failed_turn.deinit();
    var failed_prepared = result_store.PreparedResult{
        .model_output = "<path>frame.png</path>",
        .memory = .{ .tool_images = &images },
    };
    try retainToolImages(failed_turn.allocator(), failed_config, tool_result_limits.min_configured_tool_result_bytes, call, &failed_prepared);
    try std.testing.expect(failed_prepared.memory.tool_image_handle == null);
    try std.testing.expectEqual(@as(usize, 1), failed_prepared.memory.tool_images.len);
    try std.testing.expect(failed_turn.requested_bytes < encoded.len / 2);
}

test "retainToolImages leaves model_output clean and does not flip truncated" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, root, .tool_results, .writable);
    defer capability.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var config = testImageConfig(&cancel);
    config.session_child_capability = &capability;
    const images = [_]types.ToolImage{try testPngHeaderToolImage(arena, 10, 10)};
    const body = try arena.alloc(u8, tool_result_limits.min_configured_tool_result_bytes);
    @memset(body, 'a');
    var prepared = result_store.PreparedResult{ .model_output = body, .memory = .{ .tool_images = &images } };
    try retainToolImages(arena, config, tool_result_limits.min_configured_tool_result_bytes, toolCall("call_1", "read_file", "{}"), &prepared);
    try std.testing.expect(prepared.memory.tool_image_handle != null);
    try std.testing.expectEqualStrings(body, prepared.model_output);
    try std.testing.expect(!prepared.memory.truncated);
}

test "Saved images reserve applies on capability only for read_tool_result and effective_cap and projection is idempotent" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, root, .tool_results, .writable);
    defer capability.deinit();
    const images = [_]types.ToolImage{try testPngHeaderToolImage(arena, 10, 10)};
    const cap = tool_result_limits.min_configured_tool_result_bytes; // 1024
    const big = try arena.alloc(u8, cap * 3);
    @memset(big, 'z');
    const exec = runtime_tool_contracts.ToolExecutionResult{
        .status = .success,
        .model_output = big,
        .tool_result_memory = .{ .tool_images = &images },
    };

    // With capability: both effective_cap and read_tool_result reserve 256 B, keeping </tool_result> intact.
    const with_cap = try prepareExecutionOutputIn(arena, .{ .session_child_capability = &capability }, cap, toolCall("c1", "mcp_x_shot", "{}"), exec, null);
    try std.testing.expect(with_cap.model_output.len <= cap - result_store.saved_image_notice_reserve_bytes);
    try std.testing.expect(result_store.storedPreview(with_cap.model_output) != null);
    try std.testing.expect(std.mem.find(u8, with_cap.model_output, "</tool_result_handle>") != null);
    try std.testing.expect(std.mem.endsWith(u8, with_cap.model_output, "literal query."));
    try std.testing.expect(with_cap.memory.preview.?.len <= result_store.summary_preview_bytes);
    try std.testing.expect(std.mem.find(u8, with_cap.memory.preview.?, result_store.saved_images_prefix) == null);

    const rtr_cap = try prepareExecutionOutputIn(arena, .{ .session_child_capability = &capability }, cap, toolCall("c2", "read_tool_result", "{}"), exec, null);
    try std.testing.expect(rtr_cap.model_output.len <= cap - result_store.saved_image_notice_reserve_bytes);

    // tool_result_dir-only skips reserve (retainToolImages requires session_child_capability).
    const narrow = try arena.alloc(u8, cap - 100);
    @memset(narrow, 'n');
    const narrow_exec = runtime_tool_contracts.ToolExecutionResult{
        .status = .success,
        .model_output = narrow,
        .tool_result_memory = .{ .tool_images = &images },
    };
    const dir_only = try prepareExecutionOutputIn(arena, .{ .tool_result_dir = root }, cap, toolCall("c3", "read_file", "{}"), narrow_exec, null);
    try std.testing.expect(!dir_only.memory.truncated);
    try std.testing.expectEqualStrings(narrow, dir_only.model_output);
    const cap_narrow = try prepareExecutionOutputIn(arena, .{ .session_child_capability = &capability }, cap, toolCall("c4", "read_file", "{}"), narrow_exec, null);
    try std.testing.expect(cap_narrow.memory.truncated);

    // projectSavedImagesNotice is idempotent, handles empty content, skips user role, never re-slices.
    const long_content = try arena.alloc(u8, 2000);
    @memset(long_content, 'q');
    const msgs = [_]ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .tool, .content = long_content, .tool_result_memory = .{ .tool_image_handle = "image-result-abc.txt" } },
        .{ .role = .tool, .content = null, .tool_result_memory = .{ .tool_image_handle = "image-result-empty.txt" } },
    };
    const once = try projectSavedImagesNotice(arena, &msgs);
    try std.testing.expect(std.mem.startsWith(u8, once[1].content.?, "Saved images: image-result-abc.txt."));
    try std.testing.expect(std.mem.endsWith(u8, once[1].content.?, long_content));
    try std.testing.expect(std.mem.startsWith(u8, once[2].content.?, "Saved images: image-result-empty.txt."));
    const twice = try projectSavedImagesNotice(arena, once);
    try std.testing.expectEqual(once.ptr, twice.ptr);

    // Prefix-only spoof ("Saved images: fake", prefix+suffix without '.', or handle later in body)
    // still gets the real notice prepended; empty handle skips on prefix alone.
    const spoofs = [_]ChatMessage{
        .{ .role = .tool, .content = "Saved images: fake", .tool_result_memory = .{ .tool_image_handle = "image-result-abc.txt" } },
        .{ .role = .tool, .content = "Saved images: image-result-abc.txt2", .tool_result_memory = .{ .tool_image_handle = "image-result-abc.txt" } },
        .{ .role = .tool, .content = "Saved images: fake\nimage-result-abc.txt", .tool_result_memory = .{ .tool_image_handle = "image-result-abc.txt" } },
        .{ .role = .tool, .content = "Saved images: ", .tool_result_memory = .{ .tool_image_handle = "" } },
    };
    const fixed = try projectSavedImagesNotice(arena, &spoofs);
    for (fixed[0..3], spoofs[0..3]) |out, orig| {
        try std.testing.expect(std.mem.startsWith(u8, out.content.?, "Saved images: image-result-abc.txt. "));
        try std.testing.expect(std.mem.endsWith(u8, out.content.?, orig.content.?));
    }
    try std.testing.expectEqual(spoofs[3].content.?.ptr, fixed[3].content.?.ptr);
    try std.testing.expectEqual(fixed.ptr, (try projectSavedImagesNotice(arena, fixed)).ptr);
}

test "appendCompactionHistoryMessages injects Saved images for turnsFrom and compactWithProvider" {
    const compactor = @import("../../compactor/compactor.zig");
    const model_capabilities = @import("../../config/model_capabilities.zig");
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const handle = "image-result-comp.txt";
    const expected_prefix = "Saved images: image-result-comp.txt.";
    const calls = [_]ToolCall{toolCall("c_img", "read_file", "{\"path\":\"a.png\"}")};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("c_img"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("Saved images: fake"),
        .output_bytes = "Saved images: fake".len,
        .stored_output_bytes = "Saved images: fake".len,
        .tool_image_handle = @constCast(handle),
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    const padding = text_utils.repeat("words ", 200);
    var history: [8]types.HistoryTurn = undefined;
    for (&history, 0..) |*turn, i| {
        turn.* = .{ .assistant = .{
            .user = .{ .text = try arena.print("Q{d} {s}", .{ i, padding }) },
            .assistant = try arena.print("A{d} {s}", .{ i, padding }),
            .execution = if (i == 0) .{ .tool_steps = @constCast(&steps) } else .{},
        } };
    }

    // Direct wrapper preserves earlier messages and injects notice only on appended tool rows.
    var out: std.ArrayList(ChatMessage) = .empty;
    try out.append(arena, .{ .role = .tool, .content = "prior", .tool_result_memory = .{ .tool_image_handle = "image-result-prior.txt" } });
    try appendCompactionHistoryMessages(arena, &out, history[0..1]);
    try std.testing.expectEqualStrings("prior", out.items[0].content.?);
    var saw_direct = false;
    for (out.items[1..]) |m| {
        if (m.role == .tool and m.content != null and std.mem.startsWith(u8, m.content.?, expected_prefix)) saw_direct = true;
    }
    try std.testing.expect(saw_direct);

    // Through compactor.compact: turnsFrom (summary call + T<n> record) and compactWithProvider (older messages).
    const Fake = struct {
        saw_in_summary: bool = false,
        saw_in_record: bool = false,
        saw_in_provider: bool = false,
        fn capabilities(_: *anyopaque, _: []const u8) model_capabilities.Capabilities {
            return .{};
        }
        fn send(ctx: *anyopaque, alloc: Allocator, call: compactor.Call) compactor.CallError!compactor.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, call.user, expected_prefix) != null) self.saw_in_summary = true;
            return .{ .text = try alloc.dupe(u8, "summary") };
        }
        fn writeBlock(ctx: *anyopaque, alloc: Allocator, call: compactor.ProviderCall) compactor.CallError!compactor.ProviderReply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (call.older orelse &.{}) |m| {
                if (m.role == .tool and m.content != null and std.mem.startsWith(u8, m.content.?, expected_prefix)) self.saw_in_provider = true;
            }
            return .{ .block = .{ .provider = try alloc.dupe(u8, "gateway"), .text = try alloc.dupe(u8, "ok"), .parts_json = try alloc.dupe(u8, "[]") } };
        }
        fn writeRecord(ctx: *anyopaque, _: Allocator, name: []const u8, body: []const u8) compactor.Store.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.startsWith(u8, name, "compacted-T") and std.mem.find(u8, body, expected_prefix) != null) self.saw_in_record = true;
        }
        fn listRecords(_: *anyopaque, _: Allocator) compactor.Store.Error![]const []const u8 {
            return &.{};
        }
        fn readRecord(_: *anyopaque, _: Allocator, _: []const u8, _: usize) compactor.Store.Error![]const u8 {
            return error.FileNotFound;
        }
    };
    var fake: Fake = .{};
    errdefer std.debug.print("compaction flags: summary={} record={} provider={}\n", .{ fake.saw_in_summary, fake.saw_in_record, fake.saw_in_provider });
    var cancel = std.atomic.Value(bool).init(false);
    const store: compactor.Store = .{ .context = &fake, .vtable = &.{ .write = Fake.writeRecord, .list = Fake.listRecords, .read = Fake.readRecord } };
    var own = (try compactor.compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = appendCompactionHistoryMessages,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{ .context = &fake, .vtable = &.{ .capabilities = Fake.capabilities, .send = Fake.send }, .model = "google/gemini-3-flash", .provider = .gateway, .credential_source = .ai_gateway_api_key },
        .records = store,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer own.deinit();
    try std.testing.expect(fake.saw_in_record);
    try std.testing.expect(fake.saw_in_summary);

    var block = (try compactor.compact(std.testing.allocator, std.testing.allocator, .{
        .history = &history,
        .append_messages = appendCompactionHistoryMessages,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{ .context = &fake, .vtable = &.{ .capabilities = Fake.capabilities, .send = Fake.send, .compact_with_provider = Fake.writeBlock }, .model = "openai/gpt-6.1-sol", .provider = .gateway, .credential_source = .ai_gateway_api_key, .sends_after_conversation = true, .provider_compaction = .openai },
        .records = null,
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })).?;
    defer block.deinit();
    try std.testing.expect(fake.saw_in_provider);
}

test "request image notices remain bounded without mutating retained text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const images = [_]types.ToolImage{try testJpegHeaderToolImage(arena, 8001, 1)};
    const content = try arena.alloc(u8, 2048);
    @memset(content, 'x');
    const messages = [_]ChatMessage{.{ .role = .tool, .content = content, .tool_result_memory = .{ .tool_images = &images } }};
    const projected = try withholdRequestToolImages(arena, &messages, 8000, 512);
    try std.testing.expect(projected[0].content.?.len <= 512);
    try std.testing.expect(std.mem.startsWith(u8, projected[0].content.?, "[Image not sent:"));
    try std.testing.expectEqual(@as(usize, 0), projected[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 2048), messages[0].content.?.len);
}

test "request image notices preserve UTF-8 at every byte limit" {
    const alloc = std.testing.allocator;
    const content = "é界𐐀 tail";
    for ([_][]const u8{ "", "ASCII ", "é", "界", "𐐀" }) |notice| {
        const full = try std.mem.concat(alloc, u8, &.{ notice, content });
        defer alloc.free(full);
        for (0..full.len + 1) |limit| {
            const output = try prependImageNotice(alloc, notice, content, limit);
            defer alloc.free(output);
            try std.testing.expect(output.len <= limit);
            try std.testing.expect(std.unicode.utf8ValidateSlice(output));
            if (limit == full.len) try std.testing.expectEqualStrings(full, output);
        }
    }
}

test "request image notices keep clipped source references as JSON text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source_ref = text_utils.repeat("é", 256);
    var image = try testPngHeaderToolImage(arena, 8001, 1);
    image.source_ref = try arena.dupe(u8, source_ref);
    const images = [_]types.ToolImage{ image, image };
    const content = "original tool output";
    const messages = [_]ChatMessage{.{ .role = .tool, .content = content, .tool_result_memory = .{ .tool_images = &images } }};
    const projected = try withholdRequestToolImages(arena, &messages, 8000, 1079);
    const output = projected[0].content.?;
    try std.testing.expect(output.len <= 1079);
    try std.testing.expect(std.unicode.utf8ValidateSlice(output));
    try std.testing.expect(std.mem.find(u8, output, source_ref) != null);
    try std.testing.expectEqual(@as(usize, 0), projected[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqual(@as(usize, 2), messages[0].tool_result_memory.?.tool_images.len);
    try std.testing.expectEqualStrings(content, messages[0].content.?);
    for (messages[0].tool_result_memory.?.tool_images) |retained| {
        try std.testing.expectEqualStrings(source_ref, retained.source_ref.?);
        try std.testing.expectEqualStrings(image.data, retained.data);
    }

    var writer: std.Io.Writer.Allocating = .init(arena);
    try text_utils.writeJsonCompact(output, &writer.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, writer.written(), .{});
    try std.testing.expect(parsed.value == .string);
    try std.testing.expectEqualStrings(output, parsed.value.string);
}

pub fn applyToolResultMemory(
    prepared: *types.ToolResultMemory,
    source: ?types.ToolResultMemory,
) void {
    const source_memory = source orelse return;
    prepared.review_feedback = source_memory.review_feedback;
    prepared.tool_images = source_memory.tool_images;
    prepared.tool_image_handle = source_memory.tool_image_handle;
    prepared.command_output_replay = source_memory.command_output_replay;
    prepared.command_process_presentation = source_memory.command_process_presentation;
    prepared.terminal_action_presentation = source_memory.terminal_action_presentation;
    prepared.quiet_crossing = source_memory.quiet_crossing;
    prepared.subagent_started = source_memory.subagent_started;
    prepared.opened_record = source_memory.opened_record;
    prepared.command_placement = source_memory.command_placement;
    if (source_memory.display_output) |display| {
        if (prepared.display_output == null) prepared.display_output = display;
    }
    if (source_memory.user_answer_text) |answer_text| {
        if (prepared.user_answer_text == null) prepared.user_answer_text = answer_text;
    }
    const source_covers_full_file =
        source_memory.model_view_covers_full_file orelse return;
    prepared.model_view_covers_full_file =
        source_covers_full_file and
        !source_memory.truncated and
        source_memory.output_handle == null and
        !prepared.truncated;
}

/// Finalizes tentative command capture after bounded model output is prepared.
/// Required native exec always retains one authoritative replay and publishes
/// its handle; legacy exact round trips keep the existing discard optimization.
pub fn finalizeCommandReplay(
    arena: Allocator,
    tool_call: ToolCall,
    prepared: *result_store.PreparedResult,
    session_child_capability: ?*session_child_store.SessionChildCapability,
    capture: ?*command_replay_store.Capture,
) !void {
    const candidate = capture orelse return;
    if (!candidate.hasOutput()) {
        candidate.discard(arena);
        return;
    }
    if (candidate.policy() == .required) {
        const descriptor = (try candidate.retainRequired(arena)) orelse return;
        prepared.memory.command_output_replay = .{ .available = descriptor };
        prepared.model_output = try command_replay_store.appendModelHandleNotice(
            arena,
            prepared.model_output,
            descriptor.handle,
        );
        prepared.memory.stored_output_bytes = prepared.model_output.len;
        return;
    }
    var captured = candidate.canonicalizeForComparison(arena) catch |err| {
        debug_trace.logf(
            "session",
            "command replay comparison unavailable call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    } orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer captured.deinit(arena);

    const source = selectedCommandSource(
        arena,
        prepared.*,
        session_child_capability,
        candidate.comparisonLimit(),
    ) catch |err| {
        debug_trace.logf(
            "session",
            "command replay source comparison failed call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    } orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer arena.free(source);
    var ordinary = (command_output_content.canonicalizeForegroundResult(
        arena,
        source,
    ) catch |err| {
        debug_trace.logf(
            "session",
            "command replay envelope comparison failed call_id_bytes={d} err={s}",
            .{ tool_call.id.len, @errorName(err) },
        );
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    }) orelse {
        retainCommandReplay(arena, candidate, &prepared.memory);
        return;
    };
    defer ordinary.deinit(arena);

    if (command_output_content.eql(captured, ordinary)) {
        candidate.discard(arena);
        return;
    }
    retainCommandReplay(arena, candidate, &prepared.memory);
}

fn selectedCommandSource(
    arena: Allocator,
    prepared: result_store.PreparedResult,
    session_child_capability: ?*session_child_store.SessionChildCapability,
    comparison_limit: usize,
) !?[]u8 {
    const source_limit = std.math.add(
        usize,
        comparison_limit,
        command_output_content.max_foreground_result_envelope_bytes,
    ) catch return null;
    if (prepared.memory.output_handle) |handle| {
        const capability = session_child_capability orelse return null;
        var reader = try result_store.openReaderManaged(arena, capability, handle);
        defer reader.deinit();
        if (reader.size != prepared.memory.stored_output_bytes or
            reader.size > source_limit) return null;

        const source = try arena.alloc(u8, reader.size);
        errdefer arena.free(source);
        var offset: usize = 0;
        while (offset < source.len) {
            const page_len = @min(source.len - offset, 4 * 1024);
            const page = try reader.readPage(arena, offset, page_len);
            defer arena.free(page);
            if (page.len != page_len) return error.UnexpectedEndOfResult;
            @memcpy(source[offset..][0..page.len], page);
            offset += page.len;
        }
        return source;
    }
    if (prepared.model_output.len > source_limit) return null;
    const source = try arena.dupe(u8, prepared.model_output);
    if (source.len > source_limit) {
        arena.free(source);
        return null;
    }
    return source;
}

fn retainCommandReplay(
    arena: Allocator,
    candidate: *command_replay_store.Capture,
    memory: *types.ToolResultMemory,
) void {
    memory.command_output_replay = candidate.retain(arena);
}

/// Text budget for the full-diff rows a committed file presentation keeps for
/// a resumed session. Every history copy, recovery checkpoint, and saved turn
/// carries these rows, and they grow with the change, not the file. The
/// budget only bounds diffs as large as a whole rewritten file: 4 MiB keeps
/// every row of any write the former 4 MiB file limit allowed.
const max_captured_review_bytes: usize = 4 * 1024 * 1024;

/// The full-diff rows a resumed session shows for `handoff`, or null when
/// the handoff has no full view or the review cannot be indexed. Caller owns
/// the rows.
fn captureReviewLines(
    alloc: Allocator,
    scratch_alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) Allocator.Error!?[]types.CommittedFilePresentationLine {
    const full_view = handoff.full_view orelse return null;
    const captured = diff_mod.captureReviewLines(
        alloc,
        scratch_alloc,
        handoff.tracker.previous_content,
        full_view.after_content,
        max_captured_review_bytes,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ArithmeticOverflow => {
            debug_trace.logf(
                "session",
                "committed file review rows unavailable call_id={s} err={s}; resumed view keeps the preview",
                .{ full_view.lifecycle_id.call_id, @errorName(err) },
            );
            return null;
        },
    };
    if (captured.omitted_rows > 0) {
        debug_trace.logf(
            "session",
            "committed file review rows truncated call_id={s} kept_rows={d} omitted_rows={d} budget_bytes={d}",
            .{ full_view.lifecycle_id.call_id, captured.rows.len - 1, captured.omitted_rows, max_captured_review_bytes },
        );
    }
    return captured.rows;
}

/// Projects a committed file change for history and resume. The full diff is
/// kept as its rendered rows, never as the file snapshots behind them.
pub fn captureCommittedFilePresentation(
    alloc: Allocator,
    scratch_alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !types.CommittedFilePresentation {
    const path = try alloc.dupe(u8, handoff.preview.path);
    errdefer alloc.free(path);
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, handoff.preview.lines.len);
    errdefer alloc.free(lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| alloc.free(@constCast(line.text));
    }
    for (handoff.preview.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = diff_mod.presentationLineKind(line.op),
            .old_line = line.old_line,
            .new_line = line.new_line,
            // Saved text must be valid UTF-8; see `text_utils.dupeValidUtf8`.
            .text = try text_utils.dupeValidUtf8(alloc, line.text),
        };
        copied_lines += 1;
    }
    const review_lines = try captureReviewLines(alloc, scratch_alloc, handoff);
    errdefer if (review_lines) |rows| types.freeCommittedFilePresentationLines(alloc, rows);
    // The lifecycle id names the full diff, so it exists only with the rows.
    const lifecycle_id: ?types.ToolLifecycleId = if (review_lines != null) .{
        .turn_id = handoff.full_view.?.lifecycle_id.turn_id,
        .step_id = handoff.full_view.?.lifecycle_id.step_id,
        .call_id = try alloc.dupe(u8, handoff.full_view.?.lifecycle_id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    return .{
        .path = path,
        .kind = switch (handoff.tracker.kind) {
            .write => .added,
            .edit => .edited,
        },
        .lines = lines,
        .additions = handoff.preview.additions,
        .deletions = handoff.preview.deletions,
        .truncated = handoff.preview.truncated,
        .lifecycle_id = lifecycle_id,
        .review_lines = review_lines,
    };
}

fn testCommittedEditHandoff(
    previous_content: []const u8,
    after_content: []const u8,
) file_mutation.CommittedFileHandoff {
    return .{
        .preview = .{
            .path = "pnpm-lock.yaml",
            .lines = &.{
                .{ .op = .deletion, .old_line = 1, .text = "before" },
                .{ .op = .addition, .new_line = 1, .text = "after" },
            },
            .additions = 1,
            .deletions = 1,
            .truncated = false,
        },
        .tracker = .{
            .kind = .edit,
            .raw_path = "pnpm-lock.yaml",
            .previous_content = previous_content,
            .committed_at_ms = 1,
        },
        .full_view = .{
            .after_content = after_content,
            .lifecycle_id = .{ .turn_id = 7, .call_id = "edit_1" },
        },
    };
}

fn testLockfile(alloc: Allocator, line_count: usize, changed: ?usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (0..line_count) |index| {
        if (changed == index) {
            try out.print(alloc, "  resolution: {{integrity: sha512-{d}}}\n", .{index});
        } else {
            try out.print(alloc, "  resolution: {{tarball: https://example.com/{d}.tgz}}\n", .{index});
        }
    }
    return out.toOwnedSlice(alloc);
}

test "committed file presentation keeps the full diff as rows, never file snapshots" {
    const alloc = std.testing.allocator;
    const previous = try testLockfile(alloc, 50_000, null);
    defer alloc.free(previous);
    const after = try testLockfile(alloc, 50_000, 25_000);
    defer alloc.free(after);

    const presentation = try captureCommittedFilePresentation(
        alloc,
        alloc,
        testCommittedEditHandoff(previous, after),
    );
    defer types.freeCommittedFilePresentation(alloc, presentation);

    try std.testing.expect(presentation.previous_content == null);
    try std.testing.expect(presentation.after_content == null);
    try std.testing.expect(presentation.content_handle == null);
    try std.testing.expect(types.committedFilePresentationContentSourceValid(presentation));
    try std.testing.expectEqual(@as(u64, 7), presentation.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("edit_1", presentation.lifecycle_id.?.call_id);

    // One changed line keeps an elision, five context lines on each side, the
    // replacement pair, and a closing elision, whatever the file's size.
    const rows = presentation.review_lines.?;
    try std.testing.expectEqual(@as(usize, 14), rows.len);
    var row_bytes: usize = 0;
    for (rows) |row| row_bytes += row.text.len;
    try std.testing.expect(row_bytes < 1024);
    try std.testing.expectEqualStrings("24995 unchanged lines ⋯", rows[0].text);
    try std.testing.expectEqual(types.CommittedFilePresentationLineKind.deletion, rows[6].kind);
    try std.testing.expectEqual(@as(?u32, 25_001), rows[6].old_line);
    try std.testing.expectEqualStrings("  resolution: {integrity: sha512-25000}", rows[7].text);
    try std.testing.expectEqualStrings("24994 unchanged lines ⋯", rows[13].text);
}

test "committed file presentation without a full view keeps only its preview" {
    const alloc = std.testing.allocator;
    var handoff = testCommittedEditHandoff("before\n", "after\n");
    handoff.full_view = null;

    const presentation = try captureCommittedFilePresentation(alloc, alloc, handoff);
    defer types.freeCommittedFilePresentation(alloc, presentation);

    try std.testing.expect(presentation.review_lines == null);
    try std.testing.expect(presentation.lifecycle_id == null);
    try std.testing.expectEqual(types.CommittedFilePresentationKind.edited, presentation.kind);
    try std.testing.expectEqual(@as(usize, 2), presentation.lines.len);
    try std.testing.expectEqualStrings("before", presentation.lines[0].text);
    try std.testing.expect(types.committedFilePresentationContentSourceValid(presentation));
}

test "committed file presentation saves a file's invalid UTF-8 as visible escapes" {
    const alloc = std.testing.allocator;
    var handoff = testCommittedEditHandoff("keep\n\xff\xfe\tx\nold\n", "keep\n\xff\xfe\tx\nnew\n");
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .context, .old_line = 2, .new_line = 2, .text = "\xff\xfe\tx" },
        .{ .op = .addition, .new_line = 3, .text = "new" },
    };
    handoff.preview.lines = &preview_lines;

    const presentation = try captureCommittedFilePresentation(alloc, alloc, handoff);
    defer types.freeCommittedFilePresentation(alloc, presentation);

    // The session store accepts only valid UTF-8; the tab stays for the
    // renderer, which also handles control bytes.
    try std.testing.expectEqualStrings("\\xff\\xfe\tx", presentation.lines[0].text);
    var escaped_row = false;
    for (presentation.review_lines.?) |row| {
        try std.testing.expect(std.unicode.utf8ValidateSlice(row.text));
        if (std.mem.eql(u8, row.text, "\\xff\\xfe\tx")) escaped_row = true;
    }
    try std.testing.expect(escaped_row);
}

test "committed file presentation keeps diff scratch off the history arena" {
    const alloc = std.testing.allocator;
    const previous = try testLockfile(alloc, 900, null);
    defer alloc.free(previous);
    const after = try testLockfile(alloc, 900, 450);
    defer alloc.free(after);

    var backing: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var history_arena = std.heap.ArenaAllocator.init(fba.allocator());
    defer history_arena.deinit();

    const presentation = try captureCommittedFilePresentation(
        history_arena.allocator(),
        alloc,
        testCommittedEditHandoff(previous, after),
    );
    try std.testing.expectEqual(@as(usize, 14), presentation.review_lines.?.len);
}

test "committed file presentation keeps full-rewrite diff scratch off the history arena" {
    const alloc = std.testing.allocator;
    var prev_buf: std.ArrayList(u8) = .empty;
    defer prev_buf.deinit(alloc);
    var next_buf: std.ArrayList(u8) = .empty;
    defer next_buf.deinit(alloc);
    for (0..900) |i| {
        try prev_buf.print(alloc, "old line {d}\n", .{i});
        try next_buf.print(alloc, "new line {d}\n", .{i});
    }

    // Full rewrite leaves no common prefix or suffix (901x901 u32 table > 3.2 MiB).
    // History arena still fits well under 1 MiB (only captured review rows + arena growth).
    const backing = try alloc.alloc(u8, 1024 * 1024);
    defer alloc.free(backing);
    var fba = std.heap.FixedBufferAllocator.init(backing);
    var history_arena = std.heap.ArenaAllocator.init(fba.allocator());
    defer history_arena.deinit();

    const presentation = try captureCommittedFilePresentation(
        history_arena.allocator(),
        alloc,
        testCommittedEditHandoff(prev_buf.items, next_buf.items),
    );
    try std.testing.expect(presentation.review_lines.?.len > 0);
}

fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}

test "an answer a host took outside a turn keeps the result size limit and stays the user's words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = try arena.alloc(u8, 3000);
    @memset(long, 'x');
    const answer = try arena.print("[{{\"question\":\"Paste the note\",\"answer\":\"{s}\"}}]", .{long});
    const call = toolCall("ask_1", types.user_question_tool_name, "{}");
    const limit = tool_result_limits.min_configured_tool_result_bytes;
    const prepared = try prepareHostAnswer(arena, null, limit, call, answer);
    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(prepared.model_output.len <= limit);
    try std.testing.expectEqual(answer.len, prepared.memory.output_bytes);
    try std.testing.expectEqualStrings(answer, prepared.memory.user_answer_text.?);

    var provider_call = call;
    provider_call.provenance = .provider_executed;
    const provider_prepared = try prepareHostAnswer(arena, null, limit, provider_call, answer);
    try std.testing.expect(provider_prepared.memory.user_answer_text == null);

    var payload_call = call;
    payload_call.provider_result = answer;
    const payload_prepared = try prepareHostAnswer(arena, null, limit, payload_call, answer);
    try std.testing.expect(payload_prepared.memory.user_answer_text == null);
}

test "command sidebands merge without file-view metadata" {
    var prepared: types.ToolResultMemory = .{};
    applyToolResultMemory(&prepared, .{
        .command_output_replay = .unavailable,
        .command_process_presentation = .{ .signal = 9 },
        .terminal_action_presentation = .{ .returned = .safety_ceiling },
    });
    switch (prepared.command_output_replay.?) {
        .unavailable => {},
        .available => return error.TestExpectedUnavailableReplay,
    }
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .signal = 9 },
        prepared.command_process_presentation.?,
    );
    try std.testing.expectEqual(
        types.TerminalActionPresentation{ .returned = .safety_ceiling },
        prepared.terminal_action_presentation.?,
    );
    try std.testing.expect(prepared.model_view_covers_full_file == null);
}

test "exact command sources delete replay and missing handles retain it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 46, &capability);
    capture.appendAccepted(arena, .stdout, "o");
    capture.appendAccepted(arena, .stdout, "n");
    capture.appendAccepted(arena, .stdout, "e");
    capture.appendAccepted(arena, .stdout, "\n");
    capture.seal(arena);
    var before = try capability.iterate(alloc, .command_artifacts);
    defer before.deinit();
    try std.testing.expectEqual(@as(usize, 1), before.names.len);

    var cancel_flag = std.atomic.Value(bool).init(false);
    var prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\none\n</stdout>\n",
        .memory = .{
            .output_bytes = 42,
            .stored_output_bytes = 42,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_exact", "run_command", "{}"),
        &prepared,
        &capability,
        capture,
    );

    try std.testing.expect(prepared.memory.command_output_replay == null);
    var after = try capability.iterate(alloc, .command_artifacts);
    defer after.deinit();
    try std.testing.expectEqual(@as(usize, 0), after.names.len);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(arena);
    try body.appendNTimes(arena, 'x', 80 * 1024);
    const stored_source = try arena.print(
        "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
        .{body.items},
    );
    const stored_capture = try command_replay_store.Capture.create(
        arena,
        1024,
        &capability,
    );
    stored_capture.setComparisonLimit(body.items.len);
    stored_capture.appendAccepted(arena, .stdout, body.items);
    stored_capture.seal(arena);
    var stored_prepared = try prepareCapturedToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .recovery_retry_budget_ms = null,
            .session_child_capability = &capability,
        },
        tool_result_limits.default_max_tool_result_bytes,
        toolCall("command_stored_exact", "run_command", "{}"),
        stored_source,
        stored_capture,
    );
    try std.testing.expect(stored_prepared.memory.output_handle != null);
    try finalizeCommandReplay(
        arena,
        toolCall("command_stored_exact", "run_command", "{}"),
        &stored_prepared,
        &capability,
        stored_capture,
    );
    try std.testing.expect(stored_prepared.memory.command_output_replay == null);
    var after_stored = try capability.iterate(alloc, .command_artifacts);
    defer after_stored.deinit();
    try std.testing.expectEqual(@as(usize, 0), after_stored.names.len);

    const TransformCase = struct {
        raw: []const u8,
        projected: []const u8,
    };
    const transform_cases = [_]TransformCase{
        .{ .raw = "\x00\n", .projected = "\\x00" },
        .{ .raw = "\xff\n", .projected = "\\xff" },
        .{ .raw = "\xc2\x80\n", .projected = "\\u{0080}" },
        .{ .raw = "\x1b[31mred\x1b[0m\n", .projected = "red" },
        .{ .raw = "old\rnew\n", .projected = "new" },
    };
    for (transform_cases) |case| {
        const transformed_capture = try command_replay_store.Capture.create(
            arena,
            256,
            &capability,
        );
        transformed_capture.appendAccepted(arena, .stdout, case.raw);
        transformed_capture.seal(arena);
        const projected_source = try arena.print(
            "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
            .{case.projected},
        );
        var transformed_prepared = result_store.PreparedResult{
            .model_output = projected_source,
            .memory = .{
                .output_bytes = projected_source.len,
                .stored_output_bytes = projected_source.len,
            },
        };
        try finalizeCommandReplay(
            arena,
            toolCall("command_transformed", "run_command", "{}"),
            &transformed_prepared,
            &capability,
            transformed_capture,
        );
        const transformed_replay = transformed_prepared.memory.command_output_replay orelse
            return error.TestExpectedReplay;
        switch (transformed_replay) {
            .available => {},
            .unavailable => return error.TestExpectedReplay,
        }
    }

    var before_literal = try capability.iterate(alloc, .command_artifacts);
    defer before_literal.deinit();
    const literal_capture = try command_replay_store.Capture.create(
        arena,
        1,
        &capability,
    );
    literal_capture.setComparisonLimit(256);
    literal_capture.appendAccepted(arena, .stdout, "\\x00\n");
    literal_capture.seal(arena);
    var literal_prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\n\\x00\n</stdout>\n",
        .memory = .{
            .output_bytes = 40,
            .stored_output_bytes = 40,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_literal", "run_command", "{}"),
        &literal_prepared,
        &capability,
        literal_capture,
    );
    try std.testing.expect(literal_prepared.memory.command_output_replay == null);
    var after_literal = try capability.iterate(alloc, .command_artifacts);
    defer after_literal.deinit();
    try std.testing.expectEqual(before_literal.names.len, after_literal.names.len);

    const missing_capture = try command_replay_store.Capture.create(
        arena,
        64 * 1024,
        &capability,
    );
    missing_capture.appendAccepted(arena, .stdout, "one\n");
    missing_capture.seal(arena);
    var missing_prepared = result_store.PreparedResult{
        .model_output = "stored result preview",
        .memory = .{
            .output_handle = "result-run-command-missing.txt",
            .output_bytes = 42,
            .stored_output_bytes = 42,
            .truncated = true,
        },
    };
    try finalizeCommandReplay(
        arena,
        toolCall("command_missing", "run_command", "{}"),
        &missing_prepared,
        &capability,
        missing_capture,
    );
    const retained = missing_prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    switch (retained) {
        .available => {},
        .unavailable => return error.TestExpectedReplay,
    }
    var after_missing = try capability.iterate(alloc, .command_artifacts);
    defer after_missing.deinit();
    try std.testing.expectEqual(transform_cases.len + 1, after_missing.names.len);
}

test "required terminal exec retains exact replay and publishes its handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const capture = try command_replay_store.Capture.create(arena, 64 * 1024, &capability);
    capture.setPolicyBeforeCapture(.required);
    capture.appendAccepted(arena, .stdout, "one\n");
    capture.seal(arena);
    var prepared = result_store.PreparedResult{
        .model_output = "exit_code=0\n<stdout>\none\n</stdout>\n",
        .memory = .{
            .output_bytes = 42,
            .stored_output_bytes = 42,
        },
    };

    try finalizeCommandReplay(
        arena,
        toolCall(
            "terminal_exact",
            "terminal",
            "{\"action\":\"exec\",\"command\":\"printf one\",\"timeout_ms\":600000}",
        ),
        &prepared,
        &capability,
        capture,
    );

    const replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(std.mem.find(u8, prepared.model_output, descriptor.handle) != null);
    capture.releaseRetained(arena);
}

test "required terminal exec stores large output only as replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        std.Io.File.Permissions.fromMode(0o700),
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const display_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(display_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        display_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const body = try arena.alloc(u8, tool_result_limits.default_max_tool_result_bytes + 1024);
    @memset(body, 'x');
    const raw_output = try arena.print(
        "exit_code=0\n<stdout>\n{s}\n</stdout>\n",
        .{body},
    );
    const tool_call = toolCall(
        "terminal_large",
        "terminal",
        "{}",
    );
    const capture = try command_replay_store.Capture.create(arena, 1024, &capability);
    capture.setPolicyBeforeCapture(.required);
    try capture.appendAcceptedRequired(arena, .stdout, body);
    var prepared = try prepareCapturedToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
        .session_child_capability = &capability,
    }, tool_result_limits.min_configured_tool_result_bytes, tool_call, raw_output, capture);
    try std.testing.expect(prepared.memory.output_handle == null);
    try finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        &capability,
        capture,
    );
    defer capture.releaseRetained(arena);
    try std.testing.expect(
        prepared.model_output.len <= tool_result_limits.min_configured_tool_result_bytes,
    );
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "<command_output_handle>") != null);

    var command_artifacts = try capability.iterate(alloc, .command_artifacts);
    defer command_artifacts.deinit();
    try std.testing.expectEqual(@as(usize, 1), command_artifacts.names.len);
    var tool_results = try capability.iterate(alloc, .tool_results);
    defer tool_results.deinit();
    try std.testing.expectEqual(@as(usize, 0), tool_results.names.len);
}

test "saved preparation stores complete output verbatim on cap loss" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw = text_utils.repeat("MY_UNIT_TOKEN=abcdefgh", 47);
    try std.testing.expect(raw.len > tool_result_limits.min_configured_tool_result_bytes);

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = result_dir,
        },
        tool_result_limits.min_configured_tool_result_bytes,
        toolCall("call_expanded_output", "read_file", "{}"),
        raw,
    );

    const handle = prepared.memory.output_handle orelse
        return error.TestExpectedStoredResult;
    try std.testing.expect(prepared.memory.truncated);
    const stored = try result_store.readByRange(
        alloc,
        result_dir,
        handle,
        1,
        result_store.read_max_bytes,
    );
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "MY_UNIT_TOKEN=abcdefgh") != null);
    try std.testing.expect(std.mem.find(u8, stored, "[redacted]") == null);
}

test "no-save preparation preserves capped output verbatim without a result handle" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw = text_utils.repeat("MY_UNIT_TOKEN=abcdefgh", 47);

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
        },
        tool_result_limits.min_configured_tool_result_bytes,
        toolCall("call_no_save_output", "read_file", "{}"),
        raw,
    );

    try std.testing.expect(prepared.memory.output_handle == null);
    try std.testing.expect(prepared.memory.truncated);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "tool result truncated") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "MY_UNIT_TOKEN=abcdefgh") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
}

test "saved read_tool_result preparation preserves exact secret-like output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw =
        "<command_output_query handle=\"fixture.bin\">\n" ++
        "query: \"TOOL_DATA_TOKEN=\"\n" ++
        "[stdout]\nTOOL_DATA_TOKEN=0123456789abcdef01234567\n[/stdout]\n" ++
        "</command_output_query>";

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = result_dir,
        },
        tool_result_limits.default_max_tool_result_bytes,
        toolCall("read_exact_output", "read_tool_result", "{}"),
        raw,
    );

    try std.testing.expectEqualStrings(raw, prepared.model_output);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
    try std.testing.expect(!prepared.memory.truncated);
    try std.testing.expect(prepared.memory.output_handle == null);
}

test "retrieved output remains backed across the inline cap" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer capability.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const stores = [_]enum { legacy, managed, unavailable }{ .legacy, .managed, .unavailable };
    const cases = [_]struct { cap: usize, bytes: usize }{
        .{ .cap = 65536, .bytes = 65536 },
        .{ .cap = 65536, .bytes = 65537 },
        .{ .cap = 65536, .bytes = 65689 },
        .{ .cap = 1024, .bytes = 1025 },
    };
    for (stores) |storage| for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const raw = try arena.alloc(u8, case.bytes);
        @memset(raw, 'x');
        const head = "PROBE_TOKEN=0123456789abcdef\n";
        const tail = "\nRETRIEVAL_COMPLETE_TAIL";
        @memcpy(raw[0..head.len], head);
        @memcpy(raw[raw.len - tail.len ..], tail);
        const prepared = try prepareToolModelOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = if (storage == .legacy) dir else null,
            .session_child_capability = if (storage == .managed) &capability else null,
        }, case.cap, toolCall("retrieval-cap", "read_tool_result", "{}"), raw);
        try std.testing.expectEqual(case.bytes > case.cap, prepared.memory.truncated);
        try std.testing.expectEqual(@min(case.bytes, case.cap), prepared.model_output.len);
        try std.testing.expect(std.mem.startsWith(u8, prepared.model_output, head));
        try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);
        if (case.bytes > case.cap and storage != .unavailable) {
            const handle = prepared.memory.output_handle orelse return error.TestExpectedStoredRetrieval;
            try std.testing.expectEqual(case.bytes, prepared.memory.stored_output_bytes);
            const stored = try result_store.readForReplayManaged(arena, &capability, handle, case.bytes);
            try std.testing.expectEqualStrings(raw, stored);
        } else {
            try std.testing.expect(prepared.memory.output_handle == null);
            if (case.bytes <= case.cap) try std.testing.expectEqualStrings(raw, prepared.model_output);
        }
    };
}

test "retrieved output storage failure does not publish an unbacked result" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var writable = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .writable);
    defer writable.deinit();
    var readonly = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, dir, .tool_results, .read_only);
    defer readonly.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.SessionChildReadOnly, prepareToolModelOutput(alloc, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
        .session_child_capability = &readonly,
    }, 1024, toolCall("retrieval-store-error", "read_tool_result", "{}"), text_utils.repeat("x", 1025)));
}

test "saved tool output preparation keeps builtins and dynamic tools compactable" {
    const builtins = @import("../../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var cancel = std.atomic.Value(bool).init(false);
    for (0..builtins.all.len + 1) |index| {
        const name = if (index < builtins.all.len) builtins.all[index].name else "mcp_fixture_lookup";
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const raw = "COMPLETE_TOOL_BODY\n" ++ text_utils.repeat("x", 8192);
        const prepared = try prepareToolModelOutput(arena, .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = dir,
        }, 1024, toolCall("tool-preparation", name, "{}"), raw);
        const handle = prepared.memory.output_handle orelse return error.TestExpectedStoredOutput;
        try std.testing.expectEqual(raw.len, prepared.memory.stored_output_bytes);
        const stored = try result_store.readByRange(arena, dir, handle, 1, 16384);
        try std.testing.expect(std.mem.find(u8, stored, raw) != null);
    }
}

test "saved preparation externalizes complete output verbatim without cap loss" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const raw = "AI_GATEWAY_API_KEY=abcdefghijklmnop";

    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = result_dir,
        },
        tool_result_limits.default_max_tool_result_bytes,
        toolCall("call_external_output", "read_file", "{}"),
        raw,
    );

    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expectEqualStrings(raw, prepared.memory.preview.?);
    try std.testing.expect(!prepared.memory.truncated);
    try std.testing.expectEqualStrings(raw, prepared.model_output);
}

test "stored tool views own the replacement for non-text output" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const expected = "binary or non-utf8 tool output omitted (3 bytes)";
    const result = try prepareCapturedOutputIn(arena.allocator(), .{ .tool_result_dir = dir }, 1024, toolCall("unsafe-output", "read_file", "{}"), "a\x00b", null, false);
    try std.testing.expectEqualStrings(expected, result.model_output);
    const stored = try result_store.readWhole(alloc, dir, result.memory.output_handle.?);
    defer alloc.free(stored);
    try std.testing.expectEqualStrings(expected, stored);
}

test "saved reads do not allocate a second full result while preparing the model view" {
    const TurnArena = @import("../../shared/testing_allocator.zig").TurnArena;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const call = toolCall("owned-view", "read_file", "{}");
    const body = try alloc.alloc(u8, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(body);
    for ([_]usize{ body.len, tool_result_limits.min_configured_tool_result_bytes }) |cap| {
        @memset(body, 'x');
        var turn = TurnArena.init();
        defer turn.deinit();
        const result = try prepareCapturedOutputIn(turn.allocator(), .{ .tool_result_dir = dir }, cap, call, body, null, false);
        const handle = result.memory.output_handle orelse return error.TestExpectedStoredResult;
        try std.testing.expectEqual(cap < body.len, result.memory.truncated);
        try std.testing.expect(result.model_output.len <= cap);
        if (turn.requested_bytes >= result.model_output.len + body.len) {
            std.debug.print("{d} bytes allocated to prepare a {d}-byte view of {d} bytes\n", .{ turn.requested_bytes, result.model_output.len, body.len });
            return error.RedundantResultCopy;
        }
        @memset(body, 'y');
        const stored = try result_store.readWhole(alloc, dir, handle);
        defer alloc.free(stored);
        try std.testing.expectEqualStrings(text_utils.repeat("x", tool_result_limits.default_max_tool_result_bytes), stored);
        try std.testing.expect(std.mem.find(u8, result.model_output, "xxxxxxxx") != null);
    }
}

test "a saved skill body is copied once while preparing its model view" {
    const TurnArena = @import("../../shared/testing_allocator.zig").TurnArena;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const body = try alloc.alloc(u8, tool_result_limits.default_max_tool_result_bytes);
    defer alloc.free(body);
    @memset(body, 's');
    var turn = TurnArena.init();
    defer turn.deinit();
    const result = try prepareExecutionOutputIn(turn.allocator(), .{ .tool_result_dir = dir }, body.len, toolCall("skill-body", "skill", "{}"), .{
        .status = .success,
        .model_output = body,
        .model_content_kind = .complete_skill,
    }, null);
    try std.testing.expectEqualStrings(body, result.model_output);
    try std.testing.expect(!result.memory.truncated);
    if (turn.requested_bytes >= 2 * body.len) {
        std.debug.print("{d} bytes allocated to prepare a {d}-byte skill body\n", .{ turn.requested_bytes, body.len });
        return error.RedundantSkillCopy;
    }
}

test "saved inline read retains full file evidence with its external copy" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cancel = std.atomic.Value(bool).init(false);
    const call = toolCall("complete-read", "read_file", "{\"path\":\"small.txt\"}");
    var prepared = try prepareToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .recovery_retry_budget_ms = null,
        .tool_result_dir = result_dir,
    }, tool_result_limits.default_max_tool_result_bytes, call, "all file contents");
    applyToolResultMemory(&prepared.memory, .{ .model_view_covers_full_file = true });
    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expectEqualStrings("all file contents", prepared.model_output);
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call} },
        .{
            .role = .tool,
            .content = prepared.model_output,
            .tool_call_id = call.id,
            .tool_name = call.name,
            .tool_result_status = .success,
            .tool_result_memory = prepared.memory,
        },
    };
    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 1), execution.files.len);
    try std.testing.expect(execution.files[0].model_view_covers_full_file);
}

test "common execution memory does not mark stored read previews as full" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendNTimes(
        alloc,
        'x',
        tool_result_limits.default_max_tool_result_bytes + 128,
    );
    var cancel_flag = std.atomic.Value(bool).init(false);
    const prepared = try prepareToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel_flag,
            .recovery_retry_budget_ms = null,
            .tool_result_dir = result_dir,
        },
        tool_result_limits.default_max_tool_result_bytes,
        toolCall(
            "call_large_read",
            "read_file",
            "{\"path\":\"large.txt\"}",
        ),
        raw.items,
    );
    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expect(prepared.memory.truncated);

    var calls = [_]ToolCall{.{
        .id = "call_large_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"large.txt\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = prepared.model_output,
            .tool_call_id = "call_large_read",
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = prepared.memory,
        },
    };

    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);

    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expect(execution.tool_steps[0].tool_results[0].truncated);
    try std.testing.expectEqual(@as(usize, 1), execution.files.len);
    try std.testing.expect(!execution.files[0].model_view_covers_full_file);
}

test "execution memory persists secret argument values verbatim" {
    const alloc = std.testing.allocator;
    const arguments_json = "{\"command\":\"echo ok\",\"api_key\":\"secret-value-123456\"}";
    var calls = [_]ToolCall{.{
        .id = "call_secret",
        .name = "run_command",
        .arguments_json = arguments_json,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "ok", .tool_call_id = "call_secret", .tool_name = "run_command", .tool_result_status = .success },
    };

    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const args = memory.tool_steps[0].tool_calls[0].arguments_json;
    try std.testing.expectEqualStrings(arguments_json, args);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, args, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("secret-value-123456", parsed.value.object.get("api_key").?.string);
    try std.testing.expectEqualStrings("echo ok", parsed.value.object.get("command").?.string);
}

test "execution memory persists credentialed web_fetch url arguments verbatim" {
    const alloc = std.testing.allocator;
    const url = "https://user:pass@example.com/docs?token=querytoken123";
    const arguments_json = "{\"url\":\"https://user:pass@example.com/docs?token=querytoken123\"}";
    var calls = [_]ToolCall{.{
        .id = "call_fetch",
        .name = "web_fetch",
        .arguments_json = arguments_json,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "Web fetch result.", .tool_call_id = "call_fetch", .tool_name = "web_fetch", .tool_result_status = .success },
    };

    const memory = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    const args = memory.tool_steps[0].tool_calls[0].arguments_json;
    try std.testing.expectEqualStrings(arguments_json, args);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, args, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("prompt") == null);
    try std.testing.expectEqualStrings(url, parsed.value.object.get("url").?.string);
}

test "large result storage persists secret-bearing output verbatim in preview and on disk" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    try raw.appendSlice(alloc, "api_key=super-secret-value" ++ "\n");
    try raw.appendNTimes(alloc, 'x', tool_result_limits.default_max_tool_result_bytes + 64);

    var cancel_flag = std.atomic.Value(bool).init(false);
    const prepared = try prepareToolModelOutput(arena, .{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel_flag,
        .recovery_retry_budget_ms = null,
        .tool_result_dir = dir,
    }, tool_result_limits.default_max_tool_result_bytes, toolCall("call_secret_large", "run_command", "{}"), raw.items);

    try std.testing.expect(prepared.memory.output_handle != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "api_key=super-secret-value") != null);
    try std.testing.expect(std.mem.find(u8, prepared.model_output, "[redacted]") == null);

    const stored = try result_store.readByRange(alloc, dir, prepared.memory.output_handle.?, 1, 512);
    defer alloc.free(stored);
    try std.testing.expect(std.mem.find(u8, stored, "api_key=super-secret-value") != null);
    try std.testing.expect(std.mem.find(u8, stored, "[redacted]") == null);
}

test "execution memory persists consumed steering without protocol wrappers" {
    const alloc = std.testing.allocator;
    const first = try steeringMessage(alloc, "focus on rendering");
    defer alloc.free(first);
    const second = try steeringMessage(alloc, "run the focused test");
    defer alloc.free(second);
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "ordinary user context" },
        .{ .role = .user, .content = first },
        .{ .role = .assistant, .content = "continuing" },
        .{ .role = .user, .content = second },
    };

    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);

    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqualStrings("focus on rendering", execution.steering[0].text);
    try std.testing.expectEqualStrings("run the focused test", execution.steering[1].text);
    try std.testing.expectEqual(@as(usize, 0), execution.steering[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 0), execution.steering[1].after_tool_step_count);
}

test "execution memory records each steering tool boundary" {
    const alloc = std.testing.allocator;
    const first_steering = try steeringMessage(alloc, "after first");
    defer alloc.free(first_steering);
    const second_steering = try steeringMessage(alloc, "after second");
    defer alloc.free(second_steering);
    var first_calls = [_]ToolCall{.{
        .id = "call_first",
        .name = "read_file",
        .arguments_json = "{\"path\":\"first\"}",
    }};
    var second_calls = [_]ToolCall{.{
        .id = "call_second",
        .name = "read_file",
        .arguments_json = "{\"path\":\"second\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &first_calls },
        .{ .role = .tool, .content = "first result", .tool_call_id = "call_first", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = first_steering },
        .{ .role = .assistant, .tool_calls = &second_calls },
        .{ .role = .tool, .content = "second result", .tool_call_id = "call_second", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = second_steering },
    };

    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);

    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqualStrings("after first", execution.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("after second", execution.steering[1].text);
    try std.testing.expectEqual(@as(usize, 2), execution.steering[1].after_tool_step_count);

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const boundary = CompactedExecutionBoundary{ .tool_steps = 1, .steering = 1 };
    const remaining = try boundary.project(arena.allocator(), execution);
    try std.testing.expectEqual(@as(usize, 1), remaining.tool_steps.len);
    try std.testing.expectEqualStrings("call_second", remaining.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), remaining.steering.len);
    try std.testing.expectEqualStrings("after second", remaining.steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), remaining.steering[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 2), remaining.files.len);
    try std.testing.expect(remaining.files.ptr == execution.files.ptr);
    try std.testing.expectEqual(@as(usize, 2), execution.steering[1].after_tool_step_count);
}

fn contextNote(text: []const u8) ChatMessage {
    return .{ .role = .system, .content = text, .context_note = true };
}

test "execution memory records each context note boundary, before that boundary's steering (D93)" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    const gateway = @import("../../../builtins/gateway.zig");
    const agent_stream_provider = @import("../stream_provider.zig");
    const steering = try steeringMessage(alloc, "after first");
    defer alloc.free(steering);
    var first_calls = [_]ToolCall{toolCall("call_first", "shell", "{\"command\":\"ls\"}")};
    var second_calls = [_]ToolCall{toolCall("call_second", "shell", "{\"command\":\"pwd\"}")};
    const live = [_]ChatMessage{
        contextNote("rules at start"),
        .{ .role = .assistant, .tool_calls = &first_calls },
        .{ .role = .tool, .content = "first result", .tool_call_id = "call_first", .tool_name = "shell", .tool_result_status = .success },
        contextNote("rules after first"),
        .{ .role = .user, .content = steering },
        .{ .role = .assistant, .tool_calls = &second_calls },
        .{ .role = .tool, .content = "second result", .tool_call_id = "call_second", .tool_name = "shell", .tool_result_status = .success },
        contextNote("rules after second"),
    };

    const execution = try buildExecutionMemory(alloc, &live);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
    const want = [_]struct { []const u8, usize }{ .{ "rules at start", 0 }, .{ "rules after first", 1 }, .{ "rules after second", 2 } };
    try std.testing.expectEqual(want.len, execution.context_notes.len);
    for (want, execution.context_notes) |expected, note| {
        try std.testing.expectEqualStrings(expected[0], note.text);
        try std.testing.expectEqual(expected[1], note.after_tool_step_count);
    }

    // The resumed turn sends exactly the request the live turn sent.
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prompt = [_]ChatMessage{.{ .role = .user, .content = "run both" }};
    var rebuilt: std.ArrayList(ChatMessage) = .empty;
    try rebuilt.appendSlice(arena, &prompt);
    try session.appendExecutionMemoryChatMessages(arena, &rebuilt, execution);
    const resumed = try rewrapRestoredSteering(arena, rebuilt.items);
    const sent = try std.mem.concat(arena, ChatMessage, &.{ &prompt, &live });
    try std.testing.expectEqual(sent.len, resumed.len);
    for (sent, resumed) |a, b| try std.testing.expectEqual(a.context_note, b.context_note);
    for ([_][]const u8{ "anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol" }) |model| {
        const request = struct {
            fn body(a: Allocator, name: []const u8, messages: []const ChatMessage) ![]u8 {
                return gateway.buildAgentRequest(a, .{
                    .model = name,
                    .instructions = &.{.{ .role = .system, .content = "stable", .cache_breakpoint = true }},
                    .messages = messages,
                    .tool_choice = .auto,
                    .provider_options = .{ .prompt_caching = true },
                });
            }
        };
        // Every request carries its notes on their tool results first (D93).
        const carried_sent = try agent_stream_provider.carryContextNotes(arena, sent);
        const carried_resumed = try agent_stream_provider.carryContextNotes(arena, resumed);
        try std.testing.expectEqualStrings(try request.body(arena, model, carried_sent), try request.body(arena, model, carried_resumed));
    }

    // A cut at the first boundary keeps that boundary's notes unless it
    // covers the steering that follows them there.
    const kept = try (CompactedExecutionBoundary{ .tool_steps = 1 }).project(arena, execution);
    try std.testing.expectEqual(@as(usize, 2), kept.context_notes.len);
    try std.testing.expectEqualStrings("rules after first", kept.context_notes[0].text);
    try std.testing.expectEqual(@as(usize, 0), kept.context_notes[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 1), kept.context_notes[1].after_tool_step_count);
    const past_steering = try (CompactedExecutionBoundary{ .tool_steps = 1, .steering = 1 }).project(arena, execution);
    try std.testing.expectEqual(@as(usize, 1), past_steering.context_notes.len);
    try std.testing.expectEqualStrings("rules after second", past_steering.context_notes[0].text);
    // The live messages the same cuts keep start where the saved turn does.
    try std.testing.expectEqual(@as(usize, 3), try retainedMessageOffset(&live, .{ .tool_steps = 1 }));
    try std.testing.expectEqual(@as(usize, 5), try retainedMessageOffset(&live, .{ .tool_steps = 1, .steering = 1 }));
    // Compacting the whole turn so far keeps the notes that end it.
    try std.testing.expectEqual(@as(usize, 7), try retainedMessageOffset(&live, .{ .tool_steps = 2, .steering = 1 }));
    try std.testing.expectEqual(@as(usize, 1), (try (CompactedExecutionBoundary{ .tool_steps = 2, .steering = 1 }).project(arena, execution)).context_notes.len);
}

test "CompactedExecutionBoundary.project records peer_tainted_prefix when dropping tainted steering" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const peer_frame = try agent_frame.peerMessage(alloc, .{
        .name = "alpha",
        .peer_id = "peer-1",
        .message_id = "m1",
        .text = "hello",
    });
    defer alloc.free(peer_frame);

    var tainted_flag = [_]types.PersistedSteering{
        .{ .text = @constCast("note"), .after_tool_step_count = 0, .peer_tainted = true },
        .{ .text = @constCast("clean"), .after_tool_step_count = 0 },
    };
    const projected_flag = try (CompactedExecutionBoundary{ .steering = 1 }).project(arena, .{ .steering = &tainted_flag });
    try std.testing.expect(projected_flag.peer_tainted_prefix);
    try std.testing.expectEqual(@as(usize, 1), projected_flag.steering.len);

    var framed = [_]types.PersistedSteering{
        .{ .text = peer_frame, .after_tool_step_count = 0 },
        .{ .text = @constCast("clean"), .after_tool_step_count = 0 },
    };
    const projected_framed = try (CompactedExecutionBoundary{ .steering = 1 }).project(arena, .{ .steering = &framed });
    try std.testing.expect(projected_framed.peer_tainted_prefix);

    var clean = [_]types.PersistedSteering{
        .{ .text = @constCast("one"), .after_tool_step_count = 0 },
        .{ .text = @constCast("two"), .after_tool_step_count = 0 },
    };
    const projected_clean = try (CompactedExecutionBoundary{ .steering = 1 }).project(arena, .{ .steering = &clean });
    try std.testing.expect(!projected_clean.peer_tainted_prefix);

    const projected_again = try (CompactedExecutionBoundary{ .steering = 1 }).project(arena, .{
        .steering = &clean,
        .peer_tainted_prefix = true,
    });
    try std.testing.expect(projected_again.peer_tainted_prefix);
}

test "restored context notes survive execution memory round trips (D93)" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var calls = [_]ToolCall{toolCall("restored", "read_file", "{\"path\":\"fixture\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("restored"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast("root update"), .after_tool_step_count = 0 },
        .{ .text = @constCast("later update"), .after_tool_step_count = 1 },
    };
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast("start note"), .after_tool_step_count = 0 },
        .{ .text = @constCast("end note"), .after_tool_step_count = 1 },
    };
    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, .{
        .tool_steps = &steps,
        .steering = &steering,
        .context_notes = &notes,
    });
    // Each note comes back as a flagged system message, before the steering
    // at its boundary.
    try std.testing.expectEqual(@as(usize, 6), messages.items.len);
    try std.testing.expect(messages.items[0].role == .system and messages.items[0].context_note);
    try std.testing.expect(messages.items[1].restored_steering);
    try std.testing.expect(messages.items[4].role == .system and messages.items[4].context_note);
    try std.testing.expect(messages.items[5].restored_steering);

    const rebuilt = try buildExecutionMemory(alloc, messages.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), rebuilt.steering.len);
    try std.testing.expectEqual(notes.len, rebuilt.context_notes.len);
    for (notes, rebuilt.context_notes) |want, got| {
        try std.testing.expectEqualStrings(want.text, got.text);
        try std.testing.expectEqual(want.after_tool_step_count, got.after_tool_step_count);
    }

    const offset = try retainedMessageOffset(messages.items, .{ .tool_steps = 1, .steering = 1 });
    const retained = try buildExecutionMemory(alloc, messages.items[offset..]);
    defer types.freeExecutionMemory(alloc, retained);
    try std.testing.expectEqual(@as(usize, 1), retained.context_notes.len);
    try std.testing.expectEqualStrings("end note", retained.context_notes[0].text);
    try std.testing.expectEqual(@as(usize, 0), retained.context_notes[0].after_tool_step_count);
}

test "fx's prompt to a stalled turn is saved as steering and comes back as the plain prompt" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prompt = "Summarize what you just did.";
    var calls = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const live = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_1", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = prompt, .recovery_prompt = true },
    };

    const saved = try buildExecutionMemory(alloc, &live);
    defer types.freeExecutionMemory(alloc, saved);
    try std.testing.expectEqual(@as(usize, 1), saved.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), saved.steering.len);
    try std.testing.expectEqual(@as(usize, 1), saved.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings(prompt, recovery_prompt.fromSaved(saved.steering[0].text).?);

    // It comes back as the text the turn sent, never in the steering envelope
    // and never as the user's words.
    var restored: std.ArrayList(ChatMessage) = .empty;
    try session.appendExecutionMemoryChatMessages(arena, &restored, saved);
    // The turn comes back as it was sent, with nothing added after the prompt.
    try std.testing.expectEqual(live.len, restored.items.len);
    const back = restored.items[2];
    try std.testing.expectEqual(types.ChatRole.user, back.role);
    try std.testing.expectEqualStrings(prompt, back.content.?);
    try std.testing.expect(back.recovery_prompt and !back.restored_steering);
    try std.testing.expect(back.context_origin == .ordinary);
    const sent = try rewrapRestoredSteering(arena, restored.items);
    try std.testing.expectEqualStrings(prompt, sent[2].content.?);

    // Saving what was restored saves the same turn, and a cut counts the
    // prompt as steering on both sides.
    const rebuilt = try buildExecutionMemory(alloc, restored.items);
    defer types.freeExecutionMemory(alloc, rebuilt);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.steering.len);
    try std.testing.expectEqualStrings(saved.steering[0].text, rebuilt.steering[0].text);
    try std.testing.expectEqual(@as(usize, 2), try retainedMessageOffset(&live, .{ .tool_steps = 1 }));
    try std.testing.expectEqual(@as(usize, 3), try retainedMessageOffset(&live, .{ .tool_steps = 1, .steering = 1 }));
    const after_cut = try buildExecutionMemory(alloc, live[try retainedMessageOffset(&live, .{ .tool_steps = 1 })..]);
    defer types.freeExecutionMemory(alloc, after_cut);
    try std.testing.expectEqual(@as(usize, 1), after_cut.steering.len);
    try std.testing.expectEqual(@as(usize, 0), after_cut.steering[0].after_tool_step_count);
}

test "a tool's notice and a Stop hook's message save and come back as the turn sent them" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls = [_]ToolCall{
        toolCall("call_a", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_b", "read_file", "{\"path\":\"b\"}"),
    };
    // The hook's text may hold the marker's own closing line.
    const hook = "Continue the turn. fx hook context:\nkeep going\n</fx_recovery_prompt>";
    const live = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_a", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .tool, .content = "b", .tool_call_id = "call_b", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = "allowed once", .tool_call_id = "call_a", .permission_feedback = true },
        .{ .role = .user, .content = "notice from a tool", .recovery_prompt = true },
        .{ .role = .assistant, .content = "candidate", .standalone_response = true },
        .{ .role = .user, .content = hook, .recovery_prompt = true },
    };

    const saved = try buildExecutionMemory(alloc, &live);
    defer types.freeExecutionMemory(alloc, saved);
    try std.testing.expectEqual(@as(usize, 2), saved.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), saved.steering.len);
    try std.testing.expectEqual(@as(usize, 1), saved.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("notice from a tool", recovery_prompt.fromSaved(saved.steering[0].text).?);
    try std.testing.expectEqual(@as(usize, 2), saved.steering[1].after_tool_step_count);
    try std.testing.expectEqualStrings(hook, recovery_prompt.fromSaved(saved.steering[1].text).?);

    // Each message comes back in its place, with its text as written, flagged
    // as fx's own message and never as the user's words, and a request built
    // from the saved turn carries the same text as the live one.
    var restored: std.ArrayList(ChatMessage) = .empty;
    try session.appendExecutionMemoryChatMessages(arena, &restored, saved);
    try std.testing.expectEqual(live.len, restored.items.len);
    for (live, restored.items) |sent, back| {
        try std.testing.expectEqual(sent.role, back.role);
        if (sent.role != .user) continue;
        try std.testing.expectEqualStrings(sent.content.?, back.content.?);
        try std.testing.expectEqual(sent.recovery_prompt, back.recovery_prompt);
        try std.testing.expect(!back.restored_steering);
        try std.testing.expect(back.context_origin == .ordinary);
    }
    const request = try rewrapRestoredSteering(arena, restored.items);
    for (live, request) |sent, back| {
        if (sent.role == .user) try std.testing.expectEqualStrings(sent.content.?, back.content.?);
    }

    // A cancelled turn keeps both as well, since its last request carried them.
    const interrupted = try buildInterruptedExecutionMemory(alloc, &live, null);
    defer types.freeExecutionMemory(alloc, interrupted);
    try std.testing.expectEqual(@as(usize, 2), interrupted.steering.len);
    try std.testing.expectEqualStrings(saved.steering[0].text, interrupted.steering[0].text);
    try std.testing.expectEqualStrings(saved.steering[1].text, interrupted.steering[1].text);
}

test "a compaction cut counts a tool's notice as steering after its step" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{toolCall("call_a", "read_file", "{\"path\":\"a\"}")};
    const live = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_a", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .user, .content = "notice from a tool", .recovery_prompt = true },
        .{ .role = .assistant, .content = "candidate", .standalone_response = true },
    };
    const saved = try buildExecutionMemory(alloc, &live);
    defer types.freeExecutionMemory(alloc, saved);
    try std.testing.expectEqual(@as(usize, 2), saved.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), saved.steering.len);

    // A cut after the step ends before the notice, which the next cut covers.
    try std.testing.expectEqual(@as(usize, 2), try retainedMessageOffset(&live, .{ .tool_steps = 1 }));
    try std.testing.expectEqual(@as(usize, 3), try retainedMessageOffset(&live, .{ .tool_steps = 1, .steering = 1 }));
    const kept = try buildExecutionMemory(alloc, live[2..]);
    defer types.freeExecutionMemory(alloc, kept);
    try std.testing.expectEqual(@as(usize, 1), kept.steering.len);
    try std.testing.expectEqual(@as(usize, 0), kept.steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("notice from a tool", recovery_prompt.fromSaved(kept.steering[0].text).?);
}

test "a context note between steps keeps every tool result and its feedback (D93)" {
    const alloc = std.testing.allocator;
    var first_calls = [_]ToolCall{
        toolCall("call_a", "read_file", "{\"path\":\"a\"}"),
        toolCall("call_b", "read_file", "{\"path\":\"b\"}"),
    };
    var second_calls = [_]ToolCall{toolCall("call_c", "read_file", "{\"path\":\"c\"}")};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &first_calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_a", .tool_name = "read_file", .tool_result_status = .success },
        .{ .role = .tool, .content = "b", .tool_call_id = "call_b", .tool_name = "read_file", .tool_result_status = .success },
        contextNote("between steps"),
        .{ .role = .user, .content = "allowed once", .tool_call_id = "call_b", .permission_feedback = true },
        .{ .role = .assistant, .tool_calls = &second_calls },
        .{ .role = .tool, .content = "c", .tool_call_id = "call_c", .tool_name = "read_file", .tool_result_status = .success },
    };
    for ([_]bool{ false, true }) |interrupted| {
        const execution = if (interrupted)
            try buildInterruptedExecutionMemory(alloc, &messages, null)
        else
            try buildExecutionMemory(alloc, &messages);
        defer types.freeExecutionMemory(alloc, execution);
        try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 2), execution.tool_steps[0].tool_results.len);
        try std.testing.expectEqualStrings("call_b", execution.tool_steps[0].tool_results[1].tool_call_id);
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results[1].permission_feedback.len);
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[1].tool_results.len);
        try std.testing.expectEqual(@as(usize, 1), execution.context_notes.len);
        try std.testing.expectEqualStrings("between steps", execution.context_notes[0].text);
        try std.testing.expectEqual(@as(usize, 1), execution.context_notes[0].after_tool_step_count);
        try std.testing.expectEqual(@as(usize, 0), execution.steering.len);
    }
}

test "boundary notes join before the steering the last step ended with, and after everything else" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls = [_]ToolCall{toolCall("call_a", "read_file", "{\"path\":\"a\"}")};
    const step = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "a", .tool_call_id = "call_a", .tool_name = "read_file", .tool_result_status = .success },
    };
    const nudge: ChatMessage = .{ .role = .user, .content = "Your last reply had no text and no tool call.", .recovery_prompt = true };
    const typed: ChatMessage = .{ .role = .user, .content = try steeringMessage(arena, "use the staging key") };
    const prefix: ChatMessage = .{ .role = .assistant, .content = "Reading the file." };
    const standalone: ChatMessage = .{ .role = .assistant, .content = "A reply that stays.", .standalone_response = true };
    const frame: ChatMessage = .{ .role = .user, .content = agent_frame.report_header ++ "{\"child_id\":\"c1\",\"work_id\":\"w1\"}\n" };
    const feedback: ChatMessage = .{ .role = .user, .content = "allowed once", .tool_call_id = "call_a", .permission_feedback = true };

    try std.testing.expectEqual(@as(usize, 0), boundaryNotesStart(&.{}));
    // No steering: the notes join at the end.
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&step));
    // Feedback belongs to its step, and a plain assistant message with no
    // steering after it ends nothing.
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{feedback})));
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{prefix})));
    // Steering at the end: the notes join before it, before every message of a
    // run of it, and before the plain assistant message that precedes it.
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{nudge})));
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ nudge, nudge })));
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ prefix, typed })));
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ prefix, typed, nudge, frame })));
    // A reply that stays in the turn is a step of its own, so it stays before
    // the notes, and so does a note that already joined.
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{ standalone, nudge })));
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{ contextNote("rules"), nudge })));
    // The plain assistant message belongs to the steering after it, wherever in
    // the run that is.
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ prefix, nudge, nudge })));
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ nudge, prefix, typed })));
    // A tool's notice that closes its step, and a Stop hook's message after a
    // reply that stays, are steering too: the notes join before them.
    const notice: ChatMessage = .{ .role = .user, .content = "None of the requested images were read by Vision.", .recovery_prompt = true };
    const hook: ChatMessage = .{ .role = .user, .content = "Continue the turn. fx hook context:\nkeep going", .recovery_prompt = true };
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{notice})));
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{ feedback, notice })));
    try std.testing.expectEqual(@as(usize, 3), boundaryNotesStart(&(step ++ [_]ChatMessage{ standalone, hook })));
    try std.testing.expectEqual(@as(usize, 2), boundaryNotesStart(&(step ++ [_]ChatMessage{ notice, nudge, hook })));
}

// A turn's messages built the way the step loop builds them, with the boundary's
// notes where `boundaryNotesStart` puts them, come back from a save as the turn
// sent them: the next turn's request starts with the last request. Each seed
// plays a turn of up to six requests, with steps of one or two results and
// feedback, empty replies with and without a reply that stays, steering after a
// reply, a failed request's recovery prompt, and notes from the gate and from a
// changed runtime context. A Stop hook's message and Vision's outage notice are
// built as the step loop builds them, marked as fx's own steering: the notice
// joins after the step's results and feedback, where its step held it, and the
// next boundary's notes join before it.
test "a turn's messages come back from a save in the order the step loop sent them (seeded)" {
    const alloc = std.testing.allocator;
    const session = @import("../../session/session.zig");
    const Check = struct {
        /// A user message fx sends with no steering marker, no feedback flag,
        /// and no note flag: the save has no place for it, and the step loop
        /// sends none.
        fn unmarked(message: ChatMessage) bool {
            return message.role == .user and message.content != null and !isSteering(message) and
                !message.permission_feedback and !isContextNote(message);
        }

        fn roundTrip(a: Allocator, seed: u64, sent_all: []const ChatMessage) !void {
            var arena_state = std.heap.ArenaAllocator.init(a);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (sent_all) |message| {
                if (unmarked(message)) {
                    std.debug.print("seed {d}: a user message with no marker: {s}\n", .{ seed, message.content orelse "" });
                    return error.TestUnexpectedResult;
                }
            }
            const live = sent_all;
            const saved = try buildExecutionMemory(a, sent_all);
            defer types.freeExecutionMemory(a, saved);
            var restored: std.ArrayList(ChatMessage) = .empty;
            try session.appendExecutionMemoryChatMessages(arena, &restored, saved);
            const back = try rewrapRestoredSteering(arena, restored.items);
            std.testing.expectEqual(live.len, back.len) catch |err| {
                std.debug.print("seed {d}: {d} messages kept, {d} restored\n", .{ seed, live.len, back.len });
                for (sent_all) |message| std.debug.print("  sent {s} {s} {s}\n", .{ @tagName(message.role), if (message.tool_calls.len > 0) "(calls)" else "", message.content orelse "" });
                for (back) |message| std.debug.print("  back {s} {s} {s}\n", .{ @tagName(message.role), if (message.tool_calls.len > 0) "(calls)" else "", message.content orelse "" });
                return err;
            };
            for (live, back, 0..) |sent, got, index| {
                const same = sent.role == got.role and
                    std.mem.eql(u8, sent.content orelse "", got.content orelse "") and
                    sent.recovery_prompt == got.recovery_prompt and
                    sent.context_note == got.context_note and
                    sent.permission_feedback == got.permission_feedback and
                    sent.tool_calls.len == got.tool_calls.len;
                if (!same) {
                    std.debug.print("seed {d}: message {d} sent as {s} {s}, restored as {s} {s}\n", .{
                        seed, index, @tagName(sent.role), sent.content orelse "", @tagName(got.role), got.content orelse "",
                    });
                    return error.TestExpectedEqual;
                }
            }
        }
    };
    var seed: u64 = 0;
    while (seed < 300) : (seed += 1) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var live: std.ArrayList(ChatMessage) = .empty;
        var gate_notes: usize = 0;
        var calls_made: usize = 0;
        var requests: usize = 0;
        while (requests < 6) {
            // The top of a step: the gate's notes and a changed runtime context
            // join before the steering the last step ended with, then steering
            // the user typed.
            var notes: std.ArrayList(ChatMessage) = .empty;
            while (gate_notes > 0) : (gate_notes -= 1) {
                try notes.append(arena, contextNote(try arena.print("gate note {d}", .{live.items.len})));
            }
            if (random.uintLessThan(u8, 4) == 0) try notes.append(arena, contextNote(try arena.print("runtime update {d}", .{live.items.len})));
            try live.insertSlice(arena, boundaryNotesStart(live.items), notes.items);
            if (random.uintLessThan(u8, 5) == 0) try live.append(arena, .{ .role = .user, .content = try steeringMessage(arena, try arena.print("typed {d}", .{live.items.len})) });
            requests += 1;
            try Check.roundTrip(alloc, seed, live.items);
            // The reply.
            switch (random.uintLessThan(u8, 7)) {
                0, 1, 2 => {
                    const results = 1 + random.uintLessThan(usize, 2);
                    const calls = try arena.alloc(ToolCall, results);
                    for (calls) |*call| {
                        calls_made += 1;
                        call.* = toolCall(try arena.print("call_{d}", .{calls_made}), "read_file", "{\"path\":\"a\"}");
                    }
                    try live.append(arena, .{ .role = .assistant, .tool_calls = calls });
                    for (calls) |call| {
                        try live.append(arena, .{ .role = .tool, .content = "ok", .tool_call_id = call.id, .tool_name = call.name, .tool_result_status = .success });
                    }
                    if (random.boolean()) try live.append(arena, .{ .role = .user, .content = "allowed once", .tool_call_id = calls[0].id, .permission_feedback = true });
                    // Vision's outage notice, raised by any call of the step,
                    // joins once every result and the feedback are in. Between
                    // two results it would end the step there, and the save
                    // would drop the later results.
                    if (random.uintLessThan(u8, 5) == 0) try live.append(arena, .{ .role = .user, .content = "None of the requested images were read by Vision.", .recovery_prompt = true });
                    if (random.boolean()) gate_notes += 1;
                    if (random.uintLessThan(u8, 4) == 0) try live.append(arena, .{ .role = .user, .content = "Your last reply had no text and no tool call. Continue the task: call the next tool you need, or give your final answer.", .recovery_prompt = true });
                },
                3 => {
                    if (random.boolean()) try live.append(arena, .{ .role = .assistant, .content = "A reply that stays.", .standalone_response = true });
                    try live.append(arena, .{ .role = .user, .content = "Your last reply had no text and no tool call.", .recovery_prompt = true });
                },
                4 => {
                    try live.append(arena, .{ .role = .assistant, .content = "A reply the hook continues.", .standalone_response = true });
                    try live.append(arena, .{ .role = .user, .content = "Continue the turn. fx hook context:\nkeep going", .recovery_prompt = true });
                },
                5 => {
                    if (random.boolean())
                        try live.append(arena, .{ .role = .assistant, .content = "A reply that stays.", .standalone_response = true })
                    else
                        try live.append(arena, .{ .role = .assistant, .content = "Reading the file." });
                    try live.append(arena, .{ .role = .user, .content = try steeringMessage(arena, "typed after the reply") });
                },
                else => try live.append(arena, .{ .role = .user, .content = "Continue from the preceding tool result.", .recovery_prompt = true }),
            }
            // A turn may end here: nothing more is sent, and what the reply added
            // is saved too.
            try Check.roundTrip(alloc, seed, live.items);
            if (random.uintLessThan(u8, 6) == 0) break;
        }
    }
}

test "a turn cancelled after a tool step's recovery prompt keeps it as fx's own steering" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{toolCall("call_a", "write_file", "{\"path\":\"a\"}")};
    const notice = "None of the requested images were read by Vision.";
    const live = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "wrote a", .tool_call_id = "call_a", .tool_name = "write_file", .tool_result_status = .success },
        .{ .role = .user, .content = notice, .recovery_prompt = true },
    };
    for ([_]bool{ false, true }) |interrupted| {
        const execution = if (interrupted)
            try buildInterruptedExecutionMemory(alloc, &live, null)
        else
            try buildExecutionMemory(alloc, &live);
        defer types.freeExecutionMemory(alloc, execution);
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
        try std.testing.expectEqual(@as(usize, 1), execution.steering[0].after_tool_step_count);
        try std.testing.expectEqualStrings(notice, recovery_prompt.fromSaved(execution.steering[0].text).?);
    }
}

test "transcript does not mark native web_search as provider resource placeholder" {
    const alloc = std.testing.allocator;
    const record = try execution_memory_helpers.makePersistedToolResult(
        alloc,
        "call_search",
        "web_search",
        .success,
        "bounded search output",
        null,
    );
    const records = try alloc.alloc(types.PersistedToolResult, 1);
    records[0] = record;
    defer types.freePersistedToolResults(alloc, records);

    try std.testing.expect(!records[0].provider_native);
    try std.testing.expectEqualStrings("bounded search output", records[0].output);
}

test "eb03: buildExecutionMemory carries ChatMessage.input_id to PersistedSteering.input_id" {
    const alloc = std.testing.allocator;
    const framed = try steeringMessage(alloc, "user steer");
    defer alloc.free(framed);
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = framed, .input_id = 55 },
        .{ .role = .user, .content = "Continue.", .recovery_prompt = true },
    };
    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqual(@as(?u64, 55), execution.steering[0].input_id);
    try std.testing.expectEqual(@as(?u64, null), execution.steering[1].input_id);

    const interrupted = try buildInterruptedExecutionMemory(alloc, &messages, null);
    defer types.freeExecutionMemory(alloc, interrupted);
    try std.testing.expectEqual(@as(usize, 2), interrupted.steering.len);
    try std.testing.expectEqual(@as(?u64, 55), interrupted.steering[0].input_id);
    try std.testing.expectEqual(@as(?u64, null), interrupted.steering[1].input_id);
}

test "buildExecutionMemory preserves peer_tainted for child and peer steering without tainting user quotes" {
    const alloc = std.testing.allocator;
    const tainted_report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\",\"outcome\":\"completed\",\"output\":\"ok\",\"peer_tainted\":true}\n";
    const clean_report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w2\",\"outcome\":\"completed\",\"output\":\"ok\"}\n";
    const messages = [_]ChatMessage{
        .{ .role = .user, .author = .child, .content = tainted_report, .restored_steering = true },
        .{ .role = .user, .author = .child, .content = clean_report, .restored_steering = true, .peer_tainted = true },
        .{ .role = .user, .author = .child, .content = clean_report, .restored_steering = true },
        .{ .role = .user, .author = .user, .content = tainted_report, .restored_steering = true },
    };
    const execution = try buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 4), execution.steering.len);
    try std.testing.expect(execution.steering[0].peer_tainted);
    try std.testing.expect(execution.steering[1].peer_tainted);
    try std.testing.expect(!execution.steering[2].peer_tainted);
    try std.testing.expect(!execution.steering[3].peer_tainted);
}

test "saved and unsaved views match across per-tool caps" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(arena, tmp.dir, ".");

    var cancel: std.atomic.Value(bool) = .init(false);
    var saved_cfg = testImageConfig(&cancel);
    saved_cfg.tool_result_dir = result_dir;
    const unsaved_cfg = testImageConfig(&cancel);

    // 24 KiB read_file: inline whole and identical across saved and --no-save.
    const body_24k = "HEAD_24K\n" ++ text_utils.repeat("a", 24 * 1024) ++ "\nTAIL_24K";
    const read_call: ToolCall = .{ .id = "call_read", .name = "read_file", .arguments_json = "{}" };
    const saved_24 = try prepareToolModelOutput(arena, saved_cfg, 64 * 1024, read_call, body_24k);
    const unsaved_24 = try prepareToolModelOutput(arena, unsaved_cfg, 64 * 1024, read_call, body_24k);
    try std.testing.expect(!saved_24.memory.truncated);
    try std.testing.expect(!unsaved_24.memory.truncated);
    try std.testing.expectEqualStrings(unsaved_24.model_output, saved_24.model_output);
    try std.testing.expect(saved_24.memory.output_handle != null);

    // 210 KiB read_file at 128 KiB cap: head+tail > 120 KiB and <= 128 KiB in both saved and --no-save.
    const body_210k = "HEAD_210K\n" ++ text_utils.repeat("b", 210 * 1024) ++ "\nTAIL_210K";
    const saved_210 = try prepareToolModelOutput(arena, saved_cfg, 128 * 1024, read_call, body_210k);
    const unsaved_210 = try prepareToolModelOutput(arena, unsaved_cfg, 128 * 1024, read_call, body_210k);
    try std.testing.expect(saved_210.memory.truncated and unsaved_210.memory.truncated);
    try std.testing.expect(saved_210.model_output.len > 120 * 1024 and saved_210.model_output.len <= 128 * 1024);
    try std.testing.expect(unsaved_210.model_output.len > 120 * 1024 and unsaved_210.model_output.len <= 128 * 1024);
    try std.testing.expect(std.mem.find(u8, saved_210.model_output, "HEAD_210K") != null);
    try std.testing.expect(std.mem.find(u8, saved_210.model_output, "TAIL_210K") != null);
    try std.testing.expect(std.mem.find(u8, unsaved_210.model_output, "HEAD_210K") != null);
    try std.testing.expect(std.mem.find(u8, unsaved_210.model_output, "TAIL_210K") != null);

    // 48 KiB and exact 64 KiB shell: inline whole without double-truncation in both saved and --no-save.
    const sh_call: ToolCall = .{ .id = "call_sh", .name = "shell", .arguments_json = "{}" };
    const body_48k = "HEAD_48K\n" ++ text_utils.repeat("c", 48 * 1024) ++ "\nTAIL_48K";
    const s_sh_48 = try prepareToolModelOutput(arena, saved_cfg, 64 * 1024, sh_call, body_48k);
    const u_sh_48 = try prepareToolModelOutput(arena, unsaved_cfg, 64 * 1024, sh_call, body_48k);
    try std.testing.expect(!s_sh_48.memory.truncated and !u_sh_48.memory.truncated);
    try std.testing.expectEqualStrings(body_48k, s_sh_48.model_output);
    try std.testing.expectEqualStrings(body_48k, u_sh_48.model_output);
    try std.testing.expect(s_sh_48.memory.output_handle != null);

    const body_64k = text_utils.repeat("d", 64 * 1024);
    const s_sh_64 = try prepareToolModelOutput(arena, saved_cfg, 64 * 1024, sh_call, body_64k);
    try std.testing.expect(!s_sh_64.memory.truncated);
    try std.testing.expectEqualStrings(body_64k, s_sh_64.model_output);

    // 100 KiB shell: capped at 64 KiB head+tail in both saved and --no-save (even at 128 KiB outer cap).
    const body_100k = "HEAD_100K\n" ++ text_utils.repeat("c", 100 * 1024) ++ "\nTAIL_100K";
    const s_sh = try prepareToolModelOutput(arena, saved_cfg, 64 * 1024, sh_call, body_100k);
    const u_sh = try prepareToolModelOutput(arena, unsaved_cfg, 64 * 1024, sh_call, body_100k);
    try std.testing.expect(s_sh.memory.truncated and u_sh.memory.truncated);
    try std.testing.expect(s_sh.model_output.len <= 64 * 1024 and s_sh.model_output.len > 60 * 1024);
    try std.testing.expect(u_sh.model_output.len <= 64 * 1024 and u_sh.model_output.len > 60 * 1024);
    try std.testing.expect(std.mem.find(u8, s_sh.model_output, "HEAD_100K") != null);
    try std.testing.expect(std.mem.find(u8, s_sh.model_output, "TAIL_100K") != null);
    try std.testing.expect(std.mem.find(u8, u_sh.model_output, "HEAD_100K") != null);
    try std.testing.expect(std.mem.find(u8, u_sh.model_output, "TAIL_100K") != null);
    try std.testing.expect(s_sh.memory.output_handle != null);
    const s_sh_128 = try prepareToolModelOutput(arena, saved_cfg, 128 * 1024, sh_call, body_100k);
    try std.testing.expect(s_sh_128.memory.truncated);
    try std.testing.expect(s_sh_128.model_output.len <= 64 * 1024 and s_sh_128.model_output.len > 60 * 1024);

    // 100 KiB saved mcp_*: capped at 16 KiB head+tail with a handle.
    const mcp_call: ToolCall = .{ .id = "call_mcp", .name = "mcp_fixture_dump", .arguments_json = "{}" };
    const s_mcp = try prepareToolModelOutput(arena, saved_cfg, 64 * 1024, mcp_call, body_100k);
    try std.testing.expect(s_mcp.memory.truncated);
    try std.testing.expect(s_mcp.model_output.len <= 16 * 1024 and s_mcp.model_output.len > 12 * 1024);
    try std.testing.expect(std.mem.find(u8, s_mcp.model_output, "HEAD_100K") != null);
    try std.testing.expect(std.mem.find(u8, s_mcp.model_output, "TAIL_100K") != null);
    try std.testing.expect(s_mcp.memory.output_handle != null);
}

test "prepareToolModelOutput keeps saved and unsaved cap parity across seeded inputs" {
    const base_alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(base_alloc, tmp.dir, ".");
    defer base_alloc.free(result_dir);

    var cancel: std.atomic.Value(bool) = .init(false);
    var saved_cfg = testImageConfig(&cancel);
    saved_cfg.tool_result_dir = result_dir;
    const unsaved_cfg = testImageConfig(&cancel);

    var prng: std.Random.DefaultPrng = .init(0x7709_0003);
    const rand = prng.random();
    const tools = [_][]const u8{ "shell", "mcp_x", "read_file" };
    const key_caps = [_]usize{ 1024, 8 * 1024, 16 * 1024, 64 * 1024, 128 * 1024 };
    const utf8_chunks = [_][]const u8{ "\xc3\xa9", "\xe2\x98\x83", "\xf0\x9f\x98\x80", "k" };
    const raw_buf = try base_alloc.alloc(u8, 90 * 1024);
    defer base_alloc.free(raw_buf);

    var arena_state = std.heap.ArenaAllocator.init(base_alloc);
    defer arena_state.deinit();

    const saved_iters: usize = 128;
    const total_iters: usize = saved_iters + 1024;
    for (0..total_iters) |i| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const tool_name = tools[rand.intRangeLessThan(usize, 0, tools.len)];
        const max_bytes: usize = if (i < saved_iters or rand.boolean())
            key_caps[rand.intRangeLessThan(usize, 0, key_caps.len)]
        else
            rand.intRangeAtMost(usize, tool_result_limits.min_configured_tool_result_bytes, 256 * 1024);
        const len: usize = switch (rand.intRangeAtMost(u8, 0, 4)) {
            0 => rand.intRangeAtMost(usize, 0, 64),
            1 => rand.intRangeAtMost(usize, 16 * 1024 - 64, 16 * 1024 + 64),
            2 => rand.intRangeAtMost(usize, 64 * 1024 - 64, 64 * 1024 + 64),
            3 => 90 * 1024,
            else => rand.intRangeAtMost(usize, 0, raw_buf.len),
        };
        const kind = rand.intRangeAtMost(u8, 0, 2);
        var pos: usize = 0;
        switch (kind) {
            0 => @memset(raw_buf[0..len], 'a' + @as(u8, @intCast(i % 26))),
            1 => while (pos < len) {
                const chunk = utf8_chunks[rand.intRangeLessThan(usize, 0, utf8_chunks.len)];
                if (pos + chunk.len <= len) {
                    @memcpy(raw_buf[pos .. pos + chunk.len], chunk);
                    pos += chunk.len;
                } else {
                    raw_buf[pos] = 'z';
                    pos += 1;
                }
            },
            else => while (pos < len) : (pos += 1) {
                raw_buf[pos] = switch (rand.intRangeAtMost(u8, 0, 3)) {
                    0 => 0x00,
                    1 => 0xff,
                    2 => 0x1b,
                    else => 'm',
                };
            },
        }
        const raw = raw_buf[0..len];
        const effective_cap = tool_result_limits.effectiveInlineCapForTool(tool_name, max_bytes);
        const sanitized = try text_utils.sanitizeModelText(arena, raw);
        const expect_truncated = sanitized.len > effective_cap;

        var id_buf: [32]u8 = undefined;
        const call_id = try std.mem.print(&id_buf, "call_p_{d}", .{i});
        const call: ToolCall = .{ .id = call_id, .name = tool_name, .arguments_json = "{}" };

        const unsaved = try prepareToolModelOutput(arena, unsaved_cfg, max_bytes, call, raw);
        try std.testing.expect(std.unicode.utf8ValidateSlice(unsaved.model_output));
        try std.testing.expect(unsaved.model_output.len <= effective_cap);
        try std.testing.expectEqual(expect_truncated, unsaved.memory.truncated);
        try std.testing.expect(unsaved.memory.output_handle == null);
        if (!expect_truncated) {
            try std.testing.expectEqualStrings(sanitized, unsaved.model_output);
        }

        if (i < saved_iters) {
            const saved = try prepareToolModelOutput(arena, saved_cfg, max_bytes, call, raw);
            try std.testing.expect(std.unicode.utf8ValidateSlice(saved.model_output));
            try std.testing.expect(saved.model_output.len <= effective_cap);
            try std.testing.expectEqual(unsaved.memory.truncated, saved.memory.truncated);
            if (!expect_truncated) {
                try std.testing.expectEqualStrings(sanitized, saved.model_output);
            }
        }
    }
}

test "unsaved MCP results produce the exact same head+tail preview bytes as saved MCP results" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cancel: std.atomic.Value(bool) = .init(false);
    const unsaved_cfg = testImageConfig(&cancel);
    const mcp_call: ToolCall = .{ .id = "call_mcp", .name = "mcp_fixture_dump", .arguments_json = "{}" };

    // Structured-only under 16 KiB stays whole and identical.
    const small_struct = "{\"server\":\"fixture\",\"tool\":\"mcp_fixture_dump\",\"result\":{\"content\":[],\"structuredContent\":{\"blob\":\"" ++
        text_utils.repeat("s", 8 * 1024) ++ "\"}}}";
    const u_small = try prepareToolModelOutput(arena, unsaved_cfg, 64 * 1024, mcp_call, small_struct);
    try std.testing.expect(!u_small.memory.truncated);
    try std.testing.expectEqualStrings(small_struct, u_small.model_output);

    // 40 KiB structured-only and 100 KiB text envelopes: preview inside `<tool_result_preview>`
    // matches the exact saved preview byte-for-byte, with no handle line.
    const envelopes = [_][]const u8{
        "{\"server\":\"fixture\",\"tool\":\"mcp_fixture_dump\",\"result\":{\"content\":[],\"structuredContent\":{\"head\":\"STRUCT_HEAD\",\"blob\":\"" ++
            text_utils.repeat("s", 40 * 1024) ++ "\",\"tail\":\"STRUCT_TAIL\"}}}",
        "{\"server\":\"fixture\",\"tool\":\"mcp_fixture_dump\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"TEXT_HEAD" ++
            text_utils.repeat("t", 100 * 1024) ++ "TEXT_TAIL\"}]}}",
    };
    for (envelopes) |env| {
        const handle = try result_store.blobHandle(arena, env);
        const saved_budget = result_store.storedPreviewBudget(handle, env.len, 16 * 1024);
        const expected_preview = try result_store.previewHeadTailText(arena, env, saved_budget);

        const u_mcp = try prepareToolModelOutput(arena, unsaved_cfg, 64 * 1024, mcp_call, env);
        try std.testing.expect(u_mcp.memory.truncated);
        try std.testing.expect(u_mcp.memory.output_handle == null);
        try std.testing.expect(u_mcp.model_output.len <= 16 * 1024);
        try std.testing.expect(std.mem.find(u8, u_mcp.model_output, "<tool_result_handle>") == null);
        const start_marker = "\">\n";
        const end_marker = "\n</tool_result_preview>\n";
        const p_start = (std.mem.find(u8, u_mcp.model_output, start_marker) orelse return error.MissingPreviewHeader) + start_marker.len;
        const p_end = std.mem.findLast(u8, u_mcp.model_output, end_marker) orelse return error.MissingPreviewFooter;
        try std.testing.expectEqualStrings(expected_preview, u_mcp.model_output[p_start..p_end]);
    }
}

const saved_images_notice_buffer_bytes = 256;

fn expectOptSliceIdentical(a: ?[]const u8, b: ?[]const u8) !void {
    if (a) |sa| {
        const sb = b orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(sa.ptr, sb.ptr);
        try std.testing.expectEqual(sa.len, sb.len);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), b);
    }
}

fn fuzzSavedImagesNotice(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buf: [saved_images_notice_buffer_bytes]u8 = undefined;
    var plan = FuzzPlan{ .bytes = input_buf[0..@intCast(smith.slice(&input_buf))] };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const roles = [_]types.ChatRole{ .system, .user, .assistant, .tool };
    const count = plan.below(7);
    var msgs_buf: [6]ChatMessage = undefined;
    const Snap = struct {
        role: types.ChatRole,
        content: ?[]const u8,
        has_mem: bool,
        handle: ?[]const u8,
    };
    var snaps: [6]Snap = undefined;

    for (0..count) |i| {
        const role = roles[plan.below(roles.len)];
        const content: ?[]const u8 = switch (plan.below(4)) {
            0 => null,
            1 => plan.text(),
            2 => try std.mem.concat(arena, u8, &.{ result_store.saved_images_prefix, plan.text() }),
            else => "",
        };
        const mem: ?types.ToolResultMemory = switch (plan.below(4)) {
            0 => null,
            1 => .{ .tool_image_handle = null },
            2 => .{ .tool_image_handle = plan.text() },
            else => .{ .tool_image_handle = "" },
        };
        msgs_buf[i] = .{ .role = role, .content = content, .tool_result_memory = mem };
        snaps[i] = .{
            .role = role,
            .content = content,
            .has_mem = mem != null,
            .handle = if (mem) |m| m.tool_image_handle else null,
        };
    }

    const msgs = msgs_buf[0..count];
    const once = try projectSavedImagesNotice(arena, msgs);
    const twice = try projectSavedImagesNotice(arena, once);

    try std.testing.expectEqual(once.ptr, twice.ptr);
    try std.testing.expectEqual(once.len, twice.len);
    try std.testing.expectEqual(msgs.len, once.len);

    for (snaps[0..count], msgs) |s, m| {
        try std.testing.expectEqual(s.role, m.role);
        try expectOptSliceIdentical(s.content, m.content);
        try std.testing.expectEqual(s.has_mem, m.tool_result_memory != null);
        if (m.tool_result_memory) |mem| {
            try expectOptSliceIdentical(s.handle, mem.tool_image_handle);
        }
    }

    var expected_changed = false;
    for (msgs, once) |orig, out| {
        try std.testing.expectEqual(orig.role, out.role);
        const orig_handle = if (orig.tool_result_memory) |mem| mem.tool_image_handle else null;
        if (orig.role == .tool and orig_handle != null) {
            const handle = orig_handle.?;
            const out_content = out.content orelse return error.TestUnexpectedResult;
            try std.testing.expect(hasSavedImagesNotice(out_content, handle));
            const orig_text = orig.content orelse "";
            if (hasSavedImagesNotice(orig_text, handle)) {
                try expectOptSliceIdentical(orig.content, out.content);
            } else {
                expected_changed = true;
                try std.testing.expect(std.mem.endsWith(u8, out_content, orig_text));
                const expected_notice = try result_store.formatSavedImagesNotice(arena, handle);
                try std.testing.expectEqualStrings(expected_notice, out_content[0 .. out_content.len - orig_text.len]);
            }
        } else {
            try expectOptSliceIdentical(orig.content, out.content);
        }
    }
    if (!expected_changed) {
        try std.testing.expectEqual(msgs.ptr, once.ptr);
    }
}

test "projectSavedImagesNotice is strictly idempotent and prefixes only tool messages with handles on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSavedImagesNotice, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x02\x03\x00\x02\x00\x05\x01\x01\x02\x00\x05img-1",
            "\x03\x03\x02\x00\x04\x02\x00\x04\x03\x01\x00\x02\x03\x00\x00\x00h123",
            "\x01\x03\x03\x03",
        }) ++ @import("fuzz_corpus").saved_images_notice.*),
    });
}

test "every saved input of the saved_images_notice fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").saved_images_notice, saved_images_notice_buffer_bytes);
}
