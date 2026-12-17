//! The history a model that refuses tools can read. Such a model also
//! refuses tool calls and tool results in its messages, so they go to it as
//! plain text: each call joins its assistant message, and each run of results
//! becomes one user message.

const std = @import("std");
const types = @import("../../shared/types.zig");

const Allocator = std.mem.Allocator;

/// The longest arguments text a call keeps; longer arguments end in a marker.
const max_call_arguments_bytes: usize = 2_000;

/// Returns `messages` with tool calls and tool results as text. Returns
/// `messages` itself when it holds neither. The result and the text it holds
/// live in `arena`; other fields borrow from `messages`.
pub fn asText(arena: Allocator, messages: []const types.ChatMessage) Allocator.Error![]const types.ChatMessage {
    if (!holdsTools(messages)) return messages;
    var out: std.ArrayList(types.ChatMessage) = .empty;
    var index: usize = 0;
    while (index < messages.len) {
        const message = messages[index];
        if (message.role == .tool) {
            const end = resultRunEnd(messages, index);
            try out.append(arena, try resultsMessage(arena, messages[index..end]));
            index = end;
            continue;
        }
        if (message.role == .assistant and (message.tool_calls.len > 0 or message.provider_replay != null)) {
            try out.append(arena, try callsMessage(arena, message));
        } else {
            try out.append(arena, message);
        }
        index += 1;
    }
    return out.items;
}

fn holdsTools(messages: []const types.ChatMessage) bool {
    for (messages) |message| {
        if (message.role == .tool) return true;
        if (message.role == .assistant and (message.tool_calls.len > 0 or message.provider_replay != null)) return true;
    }
    return false;
}

fn resultRunEnd(messages: []const types.ChatMessage, start: usize) usize {
    var end = start;
    while (end < messages.len and messages[end].role == .tool) end += 1;
    return end;
}

/// An assistant message with its calls written after its text. Provider
/// replay data belongs to the provider that made it, so it stays out.
fn callsMessage(arena: Allocator, message: types.ChatMessage) Allocator.Error!types.ChatMessage {
    var text: std.Io.Writer.Allocating = .init(arena);
    const writer = &text.writer;
    if (message.content) |content| if (content.len > 0) writer.writeAll(content) catch return error.OutOfMemory;
    for (message.tool_calls) |call| {
        if (text.written().len > 0) writer.writeAll("\n") catch return error.OutOfMemory;
        const arguments = call.arguments_json[0..@min(call.arguments_json.len, max_call_arguments_bytes)];
        const cut = if (arguments.len < call.arguments_json.len) " [arguments cut]" else "";
        writer.print("[called {s} {s}{s}]", .{ call.name, arguments, cut }) catch return error.OutOfMemory;
    }
    return .{
        .role = .assistant,
        .content = text.written(),
        .images = message.images,
    };
}

/// One user message for a run of tool results, each named by its tool. The
/// results keep their images, so a model with image input still sees them.
fn resultsMessage(arena: Allocator, results: []const types.ChatMessage) Allocator.Error!types.ChatMessage {
    var text: std.Io.Writer.Allocating = .init(arena);
    const writer = &text.writer;
    var images: std.ArrayList(types.ImageAttachment) = .empty;
    for (results, 0..) |result, position| {
        if (position > 0) writer.writeAll("\n\n") catch return error.OutOfMemory;
        const output = result.content orelse "";
        writer.print("[result of {s}]\n{s}", .{ result.tool_name orelse "tool", if (output.len > 0) output else "(no output)" }) catch return error.OutOfMemory;
        try images.appendSlice(arena, result.images);
    }
    return .{
        .role = .user,
        .content = text.written(),
        .images = images.items,
    };
}

test "a history without tools comes back as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "hello" },
    };
    const out = try asText(arena_state.allocator(), &messages);
    try std.testing.expectEqual(@as([*]const types.ChatMessage, &messages), out.ptr);
}

test "tool calls and their results go to a model that refuses tools as text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const calls = [_]types.ToolCall{
        .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"main.js\"}" },
        .{ .id = "call_2", .name = "glob_files", .arguments_json = "{\"pattern\":\"*.md\"}" },
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Read main.js" },
        .{ .role = .assistant, .content = "Reading it.", .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "console.log(1);" },
        .{ .role = .tool, .tool_call_id = "call_2", .tool_name = "glob_files", .content = "" },
        .{ .role = .assistant, .content = "It logs 1." },
        .{ .role = .user, .content = "What does it log?" },
    };

    const out = try asText(arena_state.allocator(), &messages);

    try std.testing.expectEqual(@as(usize, 5), out.len);
    for (out) |message| {
        try std.testing.expect(message.role != .tool);
        try std.testing.expectEqual(@as(usize, 0), message.tool_calls.len);
        try std.testing.expect(message.tool_call_id == null);
    }
    try std.testing.expectEqual(types.ChatRole.assistant, out[1].role);
    try std.testing.expectEqualStrings(
        "Reading it.\n[called read_file {\"path\":\"main.js\"}]\n[called glob_files {\"pattern\":\"*.md\"}]",
        out[1].content.?,
    );
    try std.testing.expectEqual(types.ChatRole.user, out[2].role);
    try std.testing.expectEqualStrings("[result of read_file]\nconsole.log(1);\n\n[result of glob_files]\n(no output)", out[2].content.?);
    try std.testing.expectEqualStrings("It logs 1.", out[3].content.?);
    try std.testing.expectEqualStrings("What does it log?", out[4].content.?);
}

test "long call arguments are cut with a marker" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = try arena.alloc(u8, max_call_arguments_bytes + 10);
    @memset(long, 'a');
    const calls = [_]types.ToolCall{.{ .id = "call_1", .name = "write_file", .arguments_json = long }};
    const messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};

    const out = try asText(arena, &messages);

    try std.testing.expect(std.mem.endsWith(u8, out[0].content.?, " [arguments cut]]"));
    try std.testing.expect(out[0].content.?.len < max_call_arguments_bytes + 64);
}
