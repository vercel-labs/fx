const std = @import("std");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const types = @import("../../core/shared/types.zig");

const Allocator = std.mem.Allocator;

/// Most questions one `ask_user_question` call may ask. The tool schema, the
/// argument parser, and saved-result decoding all share this bound.
pub const max_questions: u32 = 20;

/// The label of the row the question prompt adds to every question, so the
/// person can type an answer when none of the model's options fit. The
/// argument parser drops a model option with this label, because the prompt
/// adds its own row.
pub const freeform_option_label = "Other";

const EncodeError = Allocator.Error || error{
    AnswerCountMismatch,
};

fn writeEncodedJson(
    writer: *std.Io.Writer,
    entries: []const types.QuestionBatchEntry,
    answers: []const []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("[");
    for (entries, 0..) |entry, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"question\":");
        try std.json.Stringify.value(entry.question, .{}, writer);
        try writer.writeAll(",\"answer\":");
        try std.json.Stringify.value(answers[index], .{}, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

/// Encodes ordered question entries and answers as an owned JSON result.
/// The caller owns the returned slice and must free it with `alloc`.
pub fn encodeJson(
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    answers: []const []const u8,
) EncodeError![]u8 {
    if (entries.len != answers.len) return error.AnswerCountMismatch;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    writeEncodedJson(&out.writer, entries, answers) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };

    return out.toOwnedSlice();
}

/// Decodes a successful question result. Returned strings borrow from `output`
/// or allocations in `arena`; both must outlive the returned answers.
pub fn decodeJson(
    arena: Allocator,
    output: []const u8,
) Allocator.Error!?[]const types.QuestionAnswer {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        output,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    if (root != .array) return null;
    const items = root.array.items;
    if (items.len < 1 or items.len > max_questions) return null;

    const answers = try arena.alloc(types.QuestionAnswer, items.len);
    for (items, 0..) |item, index| {
        if (item != .object) return null;
        const question = item.object.get("question") orelse return null;
        const answer = item.object.get("answer") orelse return null;
        if (question != .string or answer != .string) return null;
        answers[index] = .{
            .question = question.string,
            .answer = answer.string,
        };
    }

    return answers;
}

test "question answers preserve order and JSON escaping" {
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which depth?", .options = &.{} },
        .{ .question = "Ship it?", .options = &.{} },
    };
    const answers = [_][]const u8{ "Thorough", "Yes\nnow" };

    const encoded = try encodeJson(std.testing.allocator, &entries, &answers);
    defer std.testing.allocator.free(encoded);

    try std.testing.expectEqualStrings(
        "[{\"question\":\"Which depth?\",\"answer\":\"Thorough\"},{\"question\":\"Ship it?\",\"answer\":\"Yes\\nnow\"}]",
        encoded,
    );

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const decoded = (try decodeJson(arena_state.allocator(), encoded)).?;
    try std.testing.expectEqual(@as(usize, 2), decoded.len);
    try std.testing.expectEqualStrings("Which depth?", decoded[0].question);
    try std.testing.expectEqualStrings("Thorough", decoded[0].answer);
    try std.testing.expectEqualStrings("Ship it?", decoded[1].question);
    try std.testing.expectEqualStrings("Yes\nnow", decoded[1].answer);
}

test "question answer decoding rejects non-result payloads" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect((try decodeJson(arena, "(user cancelled the question)")) == null);
    try std.testing.expect((try decodeJson(arena, "[]")) == null);
    try std.testing.expect((try decodeJson(arena, "[{\"question\":\"Q\"}]")) == null);
    try std.testing.expect((try decodeJson(arena, "[{\"question\":\"Q\",\"answer\":1}]")) == null);
    try std.testing.expect((try decodeJson(arena, "[{\"question\":\"Q\",\"answer\":\"A\"}] trailing")) == null);
}

test "question answers round-trip a full batch and reject one more" {
    const alloc = std.testing.allocator;
    const count = max_questions + 1;
    var question_bufs: [count][24]u8 = undefined;
    var answer_bufs: [count][24]u8 = undefined;
    var entries: [count]types.QuestionBatchEntry = undefined;
    var answers: [count][]const u8 = undefined;
    for (&entries, &answers, &question_bufs, &answer_bufs, 0..) |*entry, *answer, *question_buf, *answer_buf, index| {
        entry.* = .{ .question = try std.mem.print(question_buf, "Question {d}?", .{index + 1}), .options = &.{} };
        answer.* = try std.mem.print(answer_buf, "Answer {d}", .{index + 1});
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try encodeJson(alloc, entries[0..max_questions], answers[0..max_questions]);
    defer alloc.free(full);
    const decoded = (try decodeJson(arena, full)).?;
    try std.testing.expectEqual(@as(usize, max_questions), decoded.len);
    for (decoded, entries[0..max_questions], answers[0..max_questions]) |pair, entry, answer| {
        try std.testing.expectEqualStrings(entry.question, pair.question);
        try std.testing.expectEqualStrings(answer, pair.answer);
    }

    const oversized = try encodeJson(alloc, &entries, &answers);
    defer alloc.free(oversized);
    try std.testing.expect((try decodeJson(arena, oversized)) == null);
}

test "question answer codec exposes structural and allocation failures" {
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Continue?", .options = &.{} },
    };
    try std.testing.expectError(
        error.AnswerCountMismatch,
        encodeJson(std.testing.allocator, &entries, &.{}),
    );

    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        decodeJson(failing.allocator(), "[{\"question\":\"Q\",\"answer\":\"A\"}]"),
    );
}

test "FXC-2140: encodeJson allocation sweep returns OutOfMemory without leaks" {
    const entries = [_]types.QuestionBatchEntry{
        .{ .question = "Which depth?", .options = &.{} },
        .{ .question = "Ship \"it\"?", .options = &.{} },
    };
    const answers = [_][]const u8{ "Thorough", "Yes\nnow" };

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        const alloc = failing.allocator();
        const completed = if (encodeJson(alloc, &entries, &answers)) |encoded| blk: {
            alloc.free(encoded);
            break :blk !failing.has_induced_failure;
        } else |err| switch (err) {
            error.OutOfMemory => blk: {
                try std.testing.expect(failing.has_induced_failure);
                break :blk false;
            },
            else => return err,
        };
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (completed) break;
    }
    try std.testing.expect(fail_index > 0);
}
