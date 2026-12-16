//! What a Fast Talker reply may be, on any provider, and the decoder that
//! reads it from a provider's completion. A reply is one of:
//!
//!   - text that is one JSON object, `{"intent":"status","reply":"..."}` or
//!     `{"intent":"redirect","reply":"..."}`, maybe in a ```json fence, with a
//!     reply of 1 to `max_reply_bytes` bytes after trimming;
//!   - exactly one `ask_user_question` call whose arguments that tool would
//!     ask (`clarify`); text beside the call is ignored.
//!
//! Anything else is malformed: a call of another tool, two calls, a cut or
//! filtered reply, text that is no such object, or an intent of `clarify` in
//! text, since only the tool asks the person. Fields beside `intent` and
//! `reply` are ignored. The reply text is the provider's, so a host makes it
//! terminal-safe before it draws it (`text_utils.terminalSafe`).

const std = @import("std");
const types = @import("../shared/types.zig");
const live_steering = @import("../live_steering/live_steering.zig");
const ask_user_question = @import("../../tools/agent/ask_user_question.zig");

const Allocator = std.mem.Allocator;

/// The longest reply text kept, after trimming.
pub const max_reply_bytes: usize = 4 * 1024;
/// The longest text a reply's JSON object may come in.
pub const max_reply_json_bytes: usize = 16 * 1024;
/// The longest `ask_user_question` arguments kept.
pub const max_question_bytes: usize = 16 * 1024;

pub const ask_tool_name = "ask_user_question";

pub const Reply = struct {
    intent: live_steering.Intent,
    /// With `status` or `redirect`, the text to show. With `clarify`, the
    /// `ask_user_question` arguments, as JSON. Owned by the reply's allocator.
    text: []u8,

    pub fn deinit(self: *Reply, alloc: Allocator) void {
        alloc.free(self.text);
        self.text = &.{};
    }
};

/// The reply in `completion`, or null when it is malformed. The caller owns
/// the reply's text.
pub fn decode(alloc: Allocator, completion: types.ModelCompletion) Allocator.Error!?Reply {
    if (completion.finish_reason) |reason| switch (reason) {
        .length, .content_filter, .provider_error => return null,
        .stop, .tool_calls, .other => {},
    };
    if (completion.tool_calls.len > 0) return decodeQuestion(alloc, completion.tool_calls);
    return decodeText(alloc, completion.content orelse return null);
}

fn decodeQuestion(alloc: Allocator, calls: []const types.ToolCall) Allocator.Error!?Reply {
    if (calls.len != 1) return null;
    const call = calls[0];
    if (!std.mem.eql(u8, call.name, ask_tool_name)) return null;
    if (call.arguments_json.len > max_question_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(call.arguments_json)) return null;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    if (!try ask_user_question.validBatch(scratch.allocator(), call.arguments_json)) return null;
    return .{ .intent = .clarify, .text = try alloc.dupe(u8, call.arguments_json) };
}

const whitespace = " \t\r\n";

fn decodeText(alloc: Allocator, content: []const u8) Allocator.Error!?Reply {
    const json = unfenced(std.mem.trim(u8, content, whitespace));
    if (json.len == 0 or json.len > max_reply_json_bytes) return null;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .object) return null;
    const intent: live_steering.Intent = intent: {
        const named = value.object.get("intent") orelse return null;
        if (named != .string) return null;
        if (std.mem.eql(u8, named.string, "status")) break :intent .status;
        if (std.mem.eql(u8, named.string, "redirect")) break :intent .redirect;
        return null;
    };
    const reply = value.object.get("reply") orelse return null;
    if (reply != .string) return null;
    const text = std.mem.trim(u8, reply.string, whitespace);
    if (text.len == 0 or text.len > max_reply_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    return .{ .intent = intent, .text = try alloc.dupe(u8, text) };
}

/// The text inside one ```json (or ```) fence, or the text itself.
fn unfenced(text: []const u8) []const u8 {
    const fence = "```";
    if (!std.mem.startsWith(u8, text, fence) or !std.mem.endsWith(u8, text, fence)) return text;
    if (text.len < 2 * fence.len) return text;
    var inner = text[fence.len .. text.len - fence.len];
    if (std.mem.startsWith(u8, inner, "json")) inner = inner["json".len..];
    return std.mem.trim(u8, inner, whitespace);
}

const testing = std.testing;

fn expectReply(completion: types.ModelCompletion, intent: live_steering.Intent, text: []const u8) !void {
    var reply = (try decode(testing.allocator, completion)) orelse return error.TestExpectedReply;
    defer reply.deinit(testing.allocator);
    try testing.expectEqual(intent, reply.intent);
    try testing.expectEqualStrings(text, reply.text);
}

fn expectMalformed(completion: types.ModelCompletion) !void {
    var reply = (try decode(testing.allocator, completion)) orelse return;
    reply.deinit(testing.allocator);
    return error.TestExpectedMalformed;
}

const question_args =
    \\{"questions":[{"question":"Compare the databases or switch to Postgres?","options":[{"label":"Compare them"},{"label":"Switch to Postgres"}]}]}
;

test "a status or redirect reply comes as one JSON object, maybe fenced" {
    try expectReply(.{ .content = "{\"intent\":\"status\",\"reply\":\"It's still running.\"}" }, .status, "It's still running.");
    try expectReply(.{
        .content = "```json\n{\"intent\":\"redirect\",\"reply\":\"  I'll switch to Postgres. \",\"note\":1}\n```",
        .finish_reason = .stop,
    }, .redirect, "I'll switch to Postgres.");
}

test "only one ask_user_question call clarifies, by the tool's own rules" {
    const ask: types.ToolCall = .{ .id = "call_1", .name = ask_tool_name, .arguments_json = question_args };
    try expectReply(.{ .content = "Let me ask.", .tool_calls = &.{ask}, .finish_reason = .tool_calls }, .clarify, question_args);

    const other: types.ToolCall = .{ .id = "call_2", .name = "permission_decision", .arguments_json = "{}" };
    try expectMalformed(.{ .tool_calls = &.{other} });
    try expectMalformed(.{ .tool_calls = &.{ ask, ask } });
    // One option only: the tool would refuse to ask it.
    const thin: types.ToolCall = .{ .id = "call_3", .name = ask_tool_name, .arguments_json = "{\"questions\":[{\"question\":\"Which?\",\"options\":[{\"label\":\"A\"}]}]}" };
    try expectMalformed(.{ .tool_calls = &.{thin} });
}

test "an ask_user_question call with a field the tool refuses is malformed" {
    const refused = [_][]const u8{
        // The legacy permission field the tool sends back to the agent.
        "{\"permission_request_id\":\"perm_1\",\"questions\":[{\"question\":\"Which?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}",
        // A field outside the schema, on the batch, a question, or an option.
        "{\"multi_select\":true,\"questions\":[{\"question\":\"Which?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}",
        "{\"questions\":[{\"question\":\"Which?\",\"multi_select\":true,\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]}",
        "{\"questions\":[{\"question\":\"Which?\",\"options\":[{\"label\":\"A\",\"value\":1},{\"label\":\"B\"}]}]}",
    };
    for (refused, 0..) |arguments_json, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const call: types.ToolCall = .{ .id = "call_1", .name = ask_tool_name, .arguments_json = arguments_json };
        try expectMalformed(.{ .tool_calls = &.{call}, .finish_reason = .tool_calls });
    }
}

test "anything else is malformed" {
    const cases = [_]types.ModelCompletion{
        .{},
        .{ .content = "" },
        .{ .content = "Sure, I'll do that." },
        .{ .content = "{\"intent\":\"clarify\",\"reply\":\"Compare or switch?\"}" },
        .{ .content = "{\"intent\":\"status\"}" },
        .{ .content = "{\"intent\":\"status\",\"reply\":\"   \"}" },
        .{ .content = "{\"intent\":\"status\",\"reply\":7}" },
        .{ .content = "[\"status\"]" },
        .{ .content = "{\"intent\":\"status\",\"reply\":\"Half a sente", .finish_reason = .length },
        .{ .content = "{\"intent\":\"status\",\"reply\":\"ok\"}", .finish_reason = .content_filter },
    };
    for (cases, 0..) |completion, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try expectMalformed(completion);
    }
}

test "a reply past its limit is malformed, and one at the limit is kept" {
    const at_limit: [max_reply_bytes]u8 = @splat('a');
    const fits = try testing.allocator.print("{{\"intent\":\"status\",\"reply\":\"{s}\"}}", .{&at_limit});
    defer testing.allocator.free(fits);
    try expectReply(.{ .content = fits }, .status, &at_limit);

    const past_limit: [max_reply_bytes + 1]u8 = @splat('a');
    const too_long = try testing.allocator.print("{{\"intent\":\"status\",\"reply\":\"{s}\"}}", .{&past_limit});
    defer testing.allocator.free(too_long);
    try expectMalformed(.{ .content = too_long });
}

/// The bytes the fuzz test reads into its text buffer.
const fuzz_text_bytes = max_reply_json_bytes + 64;

fn fuzzDecode(_: void, smith: *testing.Smith) !void {
    var content_buf: [fuzz_text_bytes]u8 = undefined;
    var args_buf: [1024]u8 = undefined;
    const content = content_buf[0..smith.slice(&content_buf)];
    const calls = smith.value(u2);
    const args = args_buf[0..smith.slice(&args_buf)];
    const name = if (smith.value(bool)) ask_tool_name else "other";
    const call: types.ToolCall = .{ .id = "call_1", .name = name, .arguments_json = args };
    const pair = [_]types.ToolCall{ call, call };
    var reply = (try decode(testing.allocator, .{ .content = content, .tool_calls = pair[0..@min(calls, 2)] })) orelse return;
    defer reply.deinit(testing.allocator);
    switch (reply.intent) {
        .status, .redirect => {
            try testing.expect(reply.text.len > 0 and reply.text.len <= max_reply_bytes);
            try testing.expect(calls == 0);
        },
        .clarify => try testing.expect(calls == 1 and std.mem.eql(u8, name, ask_tool_name)),
    }
    try testing.expect(std.unicode.utf8ValidateSlice(reply.text));
}

test "a Talker reply decodes or is refused on fuzzed bytes" {
    try testing.fuzz({}, fuzzDecode, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"intent\":\"status\",\"reply\":\"It's still running.\"}",
            "```json\n{\"intent\":\"redirect\",\"reply\":\"Switching.\"}\n```",
            "{\"intent\":\"clarify\",\"reply\":\"Which?\"}",
        }) ++ @import("fuzz_corpus").talker_reply.*),
    });
}

test "the saved Talker reply inputs fit the fuzz test's buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").talker_reply, fuzz_text_bytes);
}
