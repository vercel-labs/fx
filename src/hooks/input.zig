//! Builds the JSON object that fx writes to a hook's stdin.

const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

/// Encodes the stdin JSON object for one event from its payload, the main
/// session's ID, and the working folder. The top-level fields are
/// `hook_event_name`, `session_id`, `cwd`, and then the event's own fields:
/// `tool_use_id`, `tool_name`, `tool_input` (raw JSON, not a string) for tool
/// events, plus `tool_result` for PostToolUse; `prompt`; `continuation_active`;
/// or `notification_type` and `message`.
/// The caller masks secrets in `payload` before calling; this function masks
/// nothing. Returns bytes allocated in `arena`; the caller owns them until
/// `arena` is freed.
pub fn encodeInput(
    arena: Allocator,
    comptime tag: types.Tag,
    payload: types.Payload(tag),
    session_id: []const u8,
    cwd: []const u8,
) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(arena);
    defer out.deinit();
    writeInput(&out.writer, tag, payload, session_id, cwd) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeInput(
    writer: *Writer,
    comptime tag: types.Tag,
    payload: types.Payload(tag),
    session_id: []const u8,
    cwd: []const u8,
) Writer.Error!void {
    var first = true;
    try writer.writeAll("{");
    try fieldString(writer, &first, "hook_event_name", tag.fileName());
    try fieldString(writer, &first, "session_id", session_id);
    try fieldString(writer, &first, "cwd", cwd);
    switch (tag) {
        .pre_tool_use => {
            try fieldString(writer, &first, "tool_use_id", payload.tool_use_id);
            try fieldString(writer, &first, "tool_name", payload.tool_name);
            try fieldRaw(writer, &first, "tool_input", payload.tool_input);
        },
        .post_tool_use => {
            try fieldString(writer, &first, "tool_use_id", payload.tool_use_id);
            try fieldString(writer, &first, "tool_name", payload.tool_name);
            try fieldRaw(writer, &first, "tool_input", payload.tool_input);
            try fieldString(writer, &first, "tool_result", payload.tool_result);
        },
        .user_prompt_submit => try fieldString(writer, &first, "prompt", payload.prompt),
        .stop => try fieldBool(writer, &first, "continuation_active", payload.continuation_active or payload.continuations > 0),
        .session_start => {},
        .notification => {
            try fieldString(writer, &first, "notification_type", @tagName(payload.kind));
            try fieldString(writer, &first, "message", payload.message);
        },
    }
    try writer.writeAll("}");
}

fn fieldName(writer: *Writer, first: *bool, key: []const u8) Writer.Error!void {
    if (!first.*) try writer.writeAll(",");
    first.* = false;
    try writer.writeAll("\"");
    try writer.writeAll(key);
    try writer.writeAll("\":");
}

fn fieldString(writer: *Writer, first: *bool, key: []const u8, value: []const u8) Writer.Error!void {
    try fieldName(writer, first, key);
    try std.json.Stringify.encodeJsonString(value, .{}, writer);
}

fn fieldRaw(writer: *Writer, first: *bool, key: []const u8, raw: []const u8) Writer.Error!void {
    try fieldName(writer, first, key);
    try writer.writeAll(raw);
}

fn fieldBool(writer: *Writer, first: *bool, key: []const u8, value: bool) Writer.Error!void {
    try fieldName(writer, first, key);
    try writer.writeAll(if (value) "true" else "false");
}

test "encodeInput writes the exact fields of each event" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        tag: types.Tag,
        json: []const u8,
    }{
        .{
            .tag = .pre_tool_use,
            .json = "{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"s1\",\"cwd\":\"/p\"," ++
                "\"tool_use_id\":\"call_1\",\"tool_name\":\"shell\",\"tool_input\":{\"command\":\"ls\"}}",
        },
        .{
            .tag = .post_tool_use,
            .json = "{\"hook_event_name\":\"PostToolUse\",\"session_id\":\"s1\",\"cwd\":\"/p\"," ++
                "\"tool_use_id\":\"call_1\",\"tool_name\":\"shell\",\"tool_input\":{\"command\":\"ls\"}," ++
                "\"tool_result\":\"ok\"}",
        },
        .{
            .tag = .user_prompt_submit,
            .json = "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"s1\",\"cwd\":\"/p\"," ++
                "\"prompt\":\"hi\"}",
        },
        .{
            .tag = .session_start,
            .json = "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"s1\",\"cwd\":\"/p\"}",
        },
    };
    for (cases) |case| {
        const text = switch (case.tag) {
            .pre_tool_use => try encodeInput(alloc, .pre_tool_use, .{
                .tool_use_id = "call_1",
                .tool_name = "shell",
                .tool_input = "{\"command\":\"ls\"}",
            }, "s1", "/p"),
            .post_tool_use => try encodeInput(alloc, .post_tool_use, .{
                .tool_use_id = "call_1",
                .tool_name = "shell",
                .tool_input = "{\"command\":\"ls\"}",
                .tool_result = "ok",
            }, "s1", "/p"),
            .user_prompt_submit => try encodeInput(alloc, .user_prompt_submit, .{ .prompt = "hi" }, "s1", "/p"),
            .session_start => try encodeInput(alloc, .session_start, {}, "s1", "/p"),
            else => unreachable,
        };
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.json, text);
    }

    const stop = try encodeInput(alloc, .stop, .{ .continuation_active = true }, "s1", "/p");
    defer alloc.free(stop);
    try std.testing.expectEqualStrings(
        "{\"hook_event_name\":\"Stop\",\"session_id\":\"s1\",\"cwd\":\"/p\",\"continuation_active\":true}",
        stop,
    );

    const notify = try encodeInput(alloc, .notification, .{ .kind = .permission_prompt, .message = "Pick one" }, "s1", "/p");
    defer alloc.free(notify);
    try std.testing.expectEqualStrings(
        "{\"hook_event_name\":\"Notification\",\"session_id\":\"s1\",\"cwd\":\"/p\"," ++
            "\"notification_type\":\"permission_prompt\",\"message\":\"Pick one\"}",
        notify,
    );
    const question = try encodeInput(alloc, .notification, .{ .kind = .question, .message = "Q" }, "s1", "/p");
    defer alloc.free(question);
    try std.testing.expectEqualStrings(
        "{\"hook_event_name\":\"Notification\",\"session_id\":\"s1\",\"cwd\":\"/p\"," ++
            "\"notification_type\":\"question\",\"message\":\"Q\"}",
        question,
    );
}

test "encodeInput escapes strings and keeps tool_input raw" {
    const alloc = std.testing.allocator;
    const text = try encodeInput(alloc, .pre_tool_use, .{
        .tool_use_id = "call\"1",
        .tool_name = "shell",
        .tool_input = "{\"command\":\"echo \\\"x\\\"\\n\"}",
    }, "s\\1", "/a\nb");
    defer alloc.free(text);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("PreToolUse", object.get("hook_event_name").?.string);
    try std.testing.expectEqualStrings("s\\1", object.get("session_id").?.string);
    try std.testing.expectEqualStrings("/a\nb", object.get("cwd").?.string);
    try std.testing.expectEqualStrings("call\"1", object.get("tool_use_id").?.string);
    try std.testing.expectEqualStrings("shell", object.get("tool_name").?.string);
    try std.testing.expectEqual(std.json.Value.object, std.meta.activeTag(object.get("tool_input").?));
    try std.testing.expectEqualStrings("echo \"x\"\n", object.get("tool_input").?.object.get("command").?.string);

    const prompt = try encodeInput(alloc, .user_prompt_submit, .{ .prompt = "line\n\"quoted\"\t" }, "s", "/p");
    defer alloc.free(prompt);
    var prompt_parsed = try std.json.parseFromSlice(std.json.Value, alloc, prompt, .{});
    defer prompt_parsed.deinit();
    try std.testing.expectEqualStrings("line\n\"quoted\"\t", prompt_parsed.value.object.get("prompt").?.string);

    const result = try encodeInput(alloc, .post_tool_use, .{
        .tool_use_id = "c",
        .tool_name = "shell",
        .tool_input = "{}",
        .tool_result = "a\"b\\c\n",
    }, "s", "/p");
    defer alloc.free(result);
    var result_parsed = try std.json.parseFromSlice(std.json.Value, alloc, result, .{});
    defer result_parsed.deinit();
    try std.testing.expectEqualStrings("a\"b\\c\n", result_parsed.value.object.get("tool_result").?.string);
}
