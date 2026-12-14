//! ask_user_question's questions as one form that a host shows the user,
//! such as an ACP client's `elicitation/create` form, and the form's reply as
//! the tool's answers. Each question is one required field that takes one of
//! its options; the option descriptions are in the form's message, since a
//! form's choices carry only a title. The form shows every word of the
//! questions or is not sent: an answer is saved with its question, and the
//! safety review reads it as the user's answer to that whole question.

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// The key the form has in the `{key: request}` text a host's input
/// responder reads, and in its reply.
pub const request_key = "\"questions\"";

/// How long a host that shows the form waits for the user's reply.
pub const answer_limit_ms: i64 = 15 * 60 * 1000;

/// The most bytes of the form's message, which holds every question with its
/// option descriptions, well under the 8 KiB a form request may carry with
/// the host's own words before it.
pub const max_message_bytes = 4096;
/// The most bytes of a question or an option label, each of which is a title
/// in the form, as a form takes it.
pub const max_title_bytes = 1024;

pub const RequestError = Allocator.Error || error{
    /// A question, an option label, or the message is longer than the form
    /// shows in full.
    QuestionsTooLong,
};

/// The `{"questions": {"method": "elicitation/create", "params": ...}}` text
/// for `entries`. Caller owns the returned text.
pub fn requestsJson(alloc: Allocator, entries: []const types.QuestionBatchEntry) RequestError![]u8 {
    for (entries) |entry| {
        if (entry.question.len > max_title_bytes) return error.QuestionsTooLong;
        for (entry.options) |option| if (option.label.len > max_title_bytes) return error.QuestionsTooLong;
    }
    const message = try messageText(alloc, entries);
    defer alloc.free(message);
    if (message.len > max_message_bytes) return error.QuestionsTooLong;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeRequests(&out.writer, message, entries) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRequests(writer: *std.Io.Writer, message: []const u8, entries: []const types.QuestionBatchEntry) !void {
    try writer.writeAll("{" ++ request_key ++ ":{\"method\":\"elicitation/create\",\"params\":{\"mode\":\"form\",\"message\":");
    try text_utils.writeJsonCompact(message, writer);
    try writer.writeAll(",\"requestedSchema\":{\"type\":\"object\",\"properties\":{");
    for (entries, 1..) |entry, number| {
        if (number > 1) try writer.writeByte(',');
        try writeFieldName(writer, number);
        try writer.writeAll(":{\"type\":\"string\",\"title\":");
        try text_utils.writeJsonCompact(entry.question, writer);
        try writer.writeAll(",\"oneOf\":[");
        for (entry.options, 0..) |option, index| {
            if (index > 0) try writer.writeByte(',');
            try writer.writeAll("{\"const\":");
            try text_utils.writeJsonCompact(option.label, writer);
            try writer.writeAll(",\"title\":");
            try text_utils.writeJsonCompact(option.label, writer);
            try writer.writeByte('}');
        }
        try writer.writeAll("]}");
    }
    try writer.writeAll("},\"required\":[");
    for (1..entries.len + 1) |number| {
        if (number > 1) try writer.writeByte(',');
        try writeFieldName(writer, number);
    }
    try writer.writeAll("]}}}}");
}

fn writeFieldName(writer: *std.Io.Writer, number: usize) !void {
    try writer.print("\"answer_{d}\"", .{number});
}

/// Each question with its options and their descriptions. Caller owns the
/// returned text.
fn messageText(alloc: Allocator, entries: []const types.QuestionBatchEntry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeMessage(&out.writer, entries) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeMessage(writer: *std.Io.Writer, entries: []const types.QuestionBatchEntry) std.Io.Writer.Error!void {
    for (entries, 1..) |entry, number| {
        if (number > 1) try writer.writeAll("\n\n");
        if (entries.len > 1) try writer.print("{d}. ", .{number});
        try writer.writeAll(entry.question);
        for (entry.options) |option| {
            const description = option.description orelse continue;
            try writer.print("\n- {s}: {s}", .{ option.label, description });
        }
    }
}

pub const Reply = union(enum) {
    /// One answer for each question, in order, owned by the caller.
    answered: [][]u8,
    /// The user declined or cancelled the form.
    dismissed,
};

/// The answers in `reply_json`, the `{"questions": {"action": ...}}` reply a
/// host's input responder gives for `requestsJson(entries)`. An answer the
/// form does not name is an error, since the form requires every field.
pub fn readReply(alloc: Allocator, entries: []const types.QuestionBatchEntry, reply_json: []const u8) (Allocator.Error || error{InvalidAnswer})!Reply {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, reply_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAnswer,
    };
    defer parsed.deinit();
    const response = objectField(parsed.value, request_key[1 .. request_key.len - 1]) orelse return error.InvalidAnswer;
    const action = stringField(response, "action") orelse return error.InvalidAnswer;
    if (!std.mem.eql(u8, action, "accept")) return .dismissed;
    const content = objectField(response, "content") orelse return error.InvalidAnswer;

    const answers = try alloc.alloc([]u8, entries.len);
    var filled: usize = 0;
    errdefer {
        for (answers[0..filled]) |answer| alloc.free(answer);
        alloc.free(answers);
    }
    var name_buffer: [32]u8 = undefined;
    while (filled < entries.len) : (filled += 1) {
        const name = std.mem.print(&name_buffer, "answer_{d}", .{filled + 1}) catch return error.InvalidAnswer;
        const answer = stringField(content, name) orelse return error.InvalidAnswer;
        answers[filled] = try alloc.dupe(u8, answer);
    }
    return .{ .answered = answers };
}

fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .object) field else null;
}

fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

const elicitation = @import("../mcp/elicitation.zig");

const test_entries = [_]types.QuestionBatchEntry{
    .{ .question = "Which branch?", .options = &.{ .{ .label = "main", .description = "The release branch" }, .{ .label = "dev" } } },
    .{ .question = "Run the tests?", .options = &.{ .{ .label = "Yes" }, .{ .label = "No" } } },
};

test "the questions form is one required choice for each question, which the form rules accept" {
    const alloc = std.testing.allocator;
    const text = try requestsJson(alloc, &test_entries);
    defer alloc.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const params = parsed.value.object.get("questions").?.object.get("params").?;
    const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{});
    defer alloc.free(params_json);
    var request = try elicitation.parseRequest(alloc, .modern_mcp, params_json, .{});
    defer request.deinit(alloc);
    try std.testing.expectEqual(elicitation.Mode.form, request.mode);
    try std.testing.expectEqualStrings("1. Which branch?\n- main: The release branch\n\n2. Run the tests?", request.message);
    var schema = try elicitation.parseFormSchema(alloc, .modern_mcp, request.requested_schema_json.?, .{});
    defer schema.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), schema.fields.len);
    try std.testing.expectEqualStrings("answer_1", schema.fields[0].name);
    try std.testing.expect(schema.fields[0].required);
    try std.testing.expectEqual(@as(usize, 2), schema.fields[0].choices.len);

    const answer = "{\"action\":\"accept\",\"content\":{\"answer_1\":\"dev\",\"answer_2\":\"Yes\"}}";
    _ = try elicitation.validateResponse(alloc, request, answer, .{});
    try std.testing.expectError(error.InvalidResponse, elicitation.validateResponse(alloc, request, "{\"action\":\"accept\",\"content\":{\"answer_1\":\"staging\",\"answer_2\":\"Yes\"}}", .{}));
}

test "questions as long as the form shows in full make a form the form rules accept, and a byte more is refused" {
    const alloc = std.testing.allocator;
    const title: [max_title_bytes]u8 = @splat('q');
    // "q...?" and "- A: " with a description that fills the message.
    const description: [max_message_bytes - max_title_bytes - "\n- A: ".len]u8 = @splat('d');
    const fits = [_]types.QuestionBatchEntry{.{ .question = &title, .options = &.{ .{ .label = "A", .description = &description }, .{ .label = &title } } }};
    const text = try requestsJson(alloc, &fits);
    defer alloc.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer parsed.deinit();
    const params_json = try std.json.Stringify.valueAlloc(alloc, parsed.value.object.get("questions").?.object.get("params").?, .{});
    defer alloc.free(params_json);
    var request = try elicitation.parseRequest(alloc, .modern_mcp, params_json, .{});
    defer request.deinit(alloc);
    try std.testing.expectEqual(@as(usize, max_message_bytes), request.message.len);
    try std.testing.expect(std.mem.endsWith(u8, request.message, &description));
    var schema = try elicitation.parseFormSchema(alloc, .modern_mcp, request.requested_schema_json.?, .{});
    defer schema.deinit(alloc);
    try std.testing.expectEqualStrings(&title, schema.fields[0].title.?);
    try std.testing.expectEqualStrings(&title, schema.fields[0].choices[1].title);

    const long: [max_title_bytes + 1]u8 = @splat('q');
    const longer_description: [description.len + 1]u8 = @splat('d');
    for ([_]types.QuestionBatchEntry{
        .{ .question = &long, .options = &.{ .{ .label = "A" }, .{ .label = "B" } } },
        .{ .question = "Which?", .options = &.{ .{ .label = &long }, .{ .label = "B" } } },
        .{ .question = &title, .options = &.{ .{ .label = "A", .description = &longer_description }, .{ .label = "B" } } },
    }) |entry| try std.testing.expectError(error.QuestionsTooLong, requestsJson(alloc, &.{entry}));
}

test "a form's reply gives each answer in order, a decline or cancel dismisses, and a missing answer is an error" {
    const alloc = std.testing.allocator;
    const reply = try readReply(alloc, &test_entries, "{\"questions\":{\"action\":\"accept\",\"content\":{\"answer_2\":\"No\",\"answer_1\":\"main\"}}}");
    defer {
        for (reply.answered) |answer| alloc.free(answer);
        alloc.free(reply.answered);
    }
    try std.testing.expectEqualStrings("main", reply.answered[0]);
    try std.testing.expectEqualStrings("No", reply.answered[1]);
    for ([_][]const u8{ "decline", "cancel" }) |action| {
        const text = try alloc.print("{{\"questions\":{{\"action\":\"{s}\"}}}}", .{action});
        defer alloc.free(text);
        try std.testing.expectEqual(Reply.dismissed, try readReply(alloc, &test_entries, text));
    }
    for ([_][]const u8{
        "{\"questions\":{\"action\":\"accept\",\"content\":{\"answer_1\":\"main\"}}}",
        "{\"questions\":{\"action\":\"accept\"}}",
        "{\"other\":{\"action\":\"accept\"}}",
        "not json",
    }) |text| try std.testing.expectError(error.InvalidAnswer, readReply(alloc, &test_entries, text));
}

test "reading a form's reply frees what it took when memory runs out" {
    try std.testing.checkAllAllocationFailures(@import("../shared/testing_allocator.zig").no_resize, struct {
        fn run(alloc: Allocator) !void {
            const reply = try readReply(alloc, &test_entries, "{\"questions\":{\"action\":\"accept\",\"content\":{\"answer_1\":\"main\",\"answer_2\":\"No\"}}}");
            for (reply.answered) |answer| alloc.free(answer);
            alloc.free(reply.answered);
            const text = try requestsJson(alloc, &test_entries);
            alloc.free(text);
        }
    }.run, .{});
}

/// The most bytes of an input that `fuzzReply` reads. A saved input past it
/// reads as empty.
const question_form_reply_buffer_bytes = 2048;

fn fuzzReply(_: void, smith: *std.testing.Smith) !void {
    var buffer: [question_form_reply_buffer_bytes]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    const reply = readReply(std.testing.allocator, &test_entries, text) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidAnswer => return,
    };
    switch (reply) {
        .answered => |answers| {
            defer {
                for (answers) |answer| std.testing.allocator.free(answer);
                std.testing.allocator.free(answers);
            }
            try std.testing.expectEqual(test_entries.len, answers.len);
        },
        .dismissed => {},
    }
}

test "a form's reply reads as answers, a dismissal, or an error, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzReply, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"questions\":{\"action\":\"accept\",\"content\":{\"answer_1\":\"main\",\"answer_2\":\"No\"}}}",
            "{\"questions\":{\"action\":\"accept\",\"content\":{\"answer_1\":\"main\",\"answer_2\":7}}}",
            "{\"questions\":{\"action\":\"decline\"}}",
            "{\"questions\":[]}",
            "[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]",
            "{",
        }) ++ @import("fuzz_corpus").question_form_reply.*),
    });
}

test "every saved input of the question_form_reply fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").question_form_reply, question_form_reply_buffer_bytes);
}
