const std = @import("std");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const observation = @import("../../core/agent/runtime/observation.zig");
const question_answer = @import("../../core/agent/question_answer.zig");
const question_form = @import("../../core/agent/question_form.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const display_width = @import("../../core/shared/display_width.zig");
const core_types = @import("../../core/shared/types.zig");
const subagent_model_contract = @import("../../core/subagent/model_contract.zig");
const testing_allocator = @import("../../core/shared/testing_allocator.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const tool_args = @import("../../core/tooling/tool_args.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");

const Allocator = std.mem.Allocator;

const whitespace = " \t\r\n";
const legacy_permission_request_sentinel =
    "(ask_user_question: permission_request_id is no longer supported; use the safety review advice to choose a different action)";

pub const cancel_sentinel = "(user cancelled the question)";
/// What a subagent reads once its question went to its parent
/// (`tests/tla/subagent/QuestionRoute.tla` NoChildAsksUser).
pub const sent_to_parent_text = "fx sent your question to your parent, not to the user. Its answer arrives as a message from your parent, which starts your next turn once this one ends. End this turn now with a short status, unless other work in your task does not need the answer.";
const not_sent_lead = "fx could not send your question to your parent: ";
const not_sent_tail = " Decide from your task, or end your turn with the question as your report.";
/// What a call reads where no one can answer it, such as `fx ask`, which
/// does not offer the tool: from a session saved where it was offered, or a
/// model that calls it anyway.
pub const no_answer_route_text = "ask_user_question is not available in this run: no person or parent can answer a question here. Do not call it again. Decide from your task, or end your turn and ask your question in plain text in your final reply.";
/// What a call reads when the person gave no answer in the time the host
/// waits for one.
pub const timed_out_text = "The user did not answer your question in time. Decide from your task, or end your turn and ask your question in plain text in your final reply.";
/// What a call reads when the host's form cannot show its questions in full.
pub const too_long_text = std.fmt.comptimePrint(
    "Your questions are too long to show the user in full, so fx did not ask them. Ask again with fewer or shorter questions: each question and option label at most {d} bytes, and all questions with their option descriptions at most {d} bytes.",
    .{ question_form.max_title_bytes, question_form.max_message_bytes },
);

const invalid_args_sentinel = "(ask_user_question: invalid arguments; provide {questions})";
const question_count_sentinel = std.fmt.comptimePrint(
    "(ask_user_question: provide 1 to {d} questions)",
    .{question_answer.max_questions},
);

const QuestionBatchParseError = Allocator.Error || error{
    InvalidArguments,
    MissingQuestions,
    QuestionsNotArray,
    QuestionCount,
    QuestionNotObject,
    MissingQuestionText,
    QuestionTextNotString,
    EmptyQuestionText,
    MissingOptions,
    OptionsNotArray,
    OptionCount,
    OptionNotObject,
    MissingOptionLabel,
    OptionLabelNotString,
    EmptyOptionLabel,
    DuplicateOptionLabel,
};

/// Where a parse error sits in the batch, counted from 1; 0 is unset.
const ParsePosition = struct {
    question: usize = 0,
    option: usize = 0,
};

/// The fields of the batch, of each question, and of each option, in the
/// order its schema advertises them (`src/builtins/tools.zig` pins them equal).
pub const fields = [_][]const u8{"questions"};
pub const question_fields = [_][]const u8{ "question", "options" };
pub const option_fields = [_][]const u8{ "label", "description" };

pub const Input = struct {
    args_json: []u8,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        alloc.free(self.args_json);
        self.* = .{ .args_json = &.{} };
    }
};

pub const Requester = struct {
    observer: ?*observation.Observer = null,
    call_id: ?[]const u8 = null,
    ctx: ?*anyopaque,
    response_alloc: Allocator,
    request: tool_dispatch.AskQuestionBatchFn,
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .args_json = try ctx.allocator.dupe(u8, args_json) };
    errdefer input.deinit(ctx.allocator);

    return .{ .input = .{ .ptr = input, .deinit_fn = inputDeinit } };
}

fn inputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

pub fn validate(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!?[]u8 {
    // Where no one can answer, call says so before any field is read: a
    // refusal of a field would have the model fix it and call again.
    if (!canAsk(ctx)) return null;
    const input = erased.as(Input);
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refusal = try findFieldRefusal(arena, input.args_json) orelse return null;
    return switch (refusal) {
        .legacy_permission_request => try ctx.allocator.dupe(u8, legacy_permission_request_sentinel),
        .unknown_fields => |*unknown| try unknownFieldsText(ctx.allocator, unknown),
    };
}

/// Why `validate` refuses a batch by its fields, before call parses it.
const FieldRefusal = union(enum) {
    /// The legacy `permission_request_id` field, which the tool no longer takes.
    legacy_permission_request,
    unknown_fields: UnknownFields,
};

/// The field refusal for `args_json`, or null. A batch that is not an object
/// is left for call to explain. Scratch memory comes from `arena`, and the
/// names borrow from it.
fn findFieldRefusal(arena: Allocator, args_json: []const u8) Allocator.Error!?FieldRefusal {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    if (parsed.object.get("permission_request_id") != null) return .legacy_permission_request;
    const unknown = try findUnknownFields(arena, parsed.object);
    if (unknown.count == 0) return null;
    return .{ .unknown_fields = unknown };
}

/// The most places, the batch, a question, or an option, that one refusal
/// names; it counts the rest.
const max_named_places = 8;

/// The fields outside the schema at one place in the batch.
const PlaceUnknownFields = struct {
    names: tool_args.FieldNames,
    position: ParsePosition,
};

/// Every place in the batch that has fields outside the schema: the first
/// `max_named_places`, and how many there are in all.
const UnknownFields = struct {
    places: [max_named_places]PlaceUnknownFields = undefined,
    count: usize = 0,

    fn add(self: *UnknownFields, names: tool_args.FieldNames, position: ParsePosition) void {
        if (names.count == 0) return;
        if (self.count < max_named_places) self.places[self.count] = .{ .names = names, .position = position };
        self.count += 1;
    }

    fn named(self: *const UnknownFields) []const PlaceUnknownFields {
        return self.places[0..@min(self.count, max_named_places)];
    }
};

/// Every field outside the schema in the batch, each question, and each
/// option, so a field such as a multi-select flag never reads as if the call
/// had left it out, and one refusal names them all. Parts that are not
/// objects or arrays are skipped: call explains those. JSON text read on the
/// way is allocated in `arena`, and the names borrow from it and `args`.
fn findUnknownFields(arena: Allocator, args: std.json.ObjectMap) Allocator.Error!UnknownFields {
    var unknown: UnknownFields = .{};
    unknown.add(tool_args.unknownFields(args, &fields), .{});
    const questions = try arrayItems(arena, args.get("questions"));
    for (questions, 1..) |question, question_number| {
        if (question != .object) continue;
        unknown.add(tool_args.unknownFields(question.object, &question_fields), .{ .question = question_number });
        const options = try arrayItems(arena, question.object.get("options"));
        for (options, 1..) |option, option_number| {
            if (option != .object) continue;
            unknown.add(tool_args.unknownFields(option.object, &option_fields), .{ .question = question_number, .option = option_number });
        }
    }
    return unknown;
}

/// The items of an array, or of an array sent as JSON text, as
/// parseQuestionBatch reads them; none for any other value.
fn arrayItems(arena: Allocator, maybe_value: ?std.json.Value) Allocator.Error![]const std.json.Value {
    var value = maybe_value orelse return &.{};
    tool_args.normalizeCompositeArrayValue(arena, &value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    if (value != .array) return &.{};
    return value.array.items;
}

/// The refusal that names every place's unknown fields, such as
/// `ask_user_question has no field "a"; its fields are questions; question 2
/// has no field "b"; its fields are question, options`. Owned by the caller.
fn unknownFieldsText(alloc: Allocator, unknown: *const UnknownFields) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    writeUnknownFields(&out.writer, unknown) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn writeUnknownFields(out: *std.Io.Writer, unknown: *const UnknownFields) std.Io.Writer.Error!void {
    try out.writeAll("ask_user_question");
    for (unknown.named(), 0..) |place, index| {
        if (index > 0) try out.writeByte(';');
        try writePlaceUnknownFields(out, place);
    }
    const unnamed = unknown.count - unknown.named().len;
    if (unnamed == 1) try out.writeAll("; and 1 more question or option has fields it does not take");
    if (unnamed > 1) try out.print("; and {d} more questions or options have fields they do not take", .{unnamed});
}

fn writePlaceUnknownFields(out: *std.Io.Writer, place: PlaceUnknownFields) std.Io.Writer.Error!void {
    const position = place.position;
    if (position.option > 0) {
        return out.print(" question {d}, option {d} {s} {f}; its fields are {s}", .{
            position.question, position.option, place.names.hasNoText(), place.names, comptime tool_args.fieldList(&option_fields),
        });
    }
    if (position.question > 0) {
        return out.print(" question {d} {s} {f}; its fields are {s}", .{
            position.question, place.names.hasNoText(), place.names, comptime tool_args.fieldList(&question_fields),
        });
    }
    return out.print(" {s} {f}; its fields are {s}", .{ place.names.hasNoText(), place.names, comptime tool_args.fieldList(&fields) });
}

/// Whether someone can answer a question in `ctx`: the parent of a subagent,
/// or the person through the host's asker.
fn canAsk(ctx: tool_dispatch.DispatchContext) bool {
    return ctx.questions_go_to_parent or ctx.ask_question_batch != null;
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(Input);
    if (!canAsk(ctx)) return .{ .failure = try ctx.allocator.dupe(u8, no_answer_route_text) };
    if (ctx.questions_go_to_parent) return askParent(ctx, input.args_json);
    const request = ctx.ask_question_batch.?;
    const output = executeWithRequester(ctx.allocator, ctx.scratch_allocator, input.args_json, .{
        .observer = ctx.observer,
        .call_id = ctx.tool_call_id,
        .ctx = ctx.ask_question_ctx,
        .response_alloc = ctx.allocator,
        .request = request,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.QuestionTimedOut => return .{ .failure = try ctx.allocator.dupe(u8, timed_out_text) },
        error.QuestionsTooLong => return .{ .failure = try ctx.allocator.dupe(u8, too_long_text) },
        else => return tool_result_errors.failureForError(ctx, try fmt_rt.allocPrint(ctx.allocator, "ask_user_question failed: {s}", .{@errorName(err)}), err),
    };
    return .{ .success = output };
}

/// A subagent's questions go to its parent as its own message, the one
/// `message` to "parent" sends, and never to the user, on every surface. The
/// call returns at once: the parent's answer is a message back, which starts
/// the child's next turn (`tests/tla/subagent/QuestionRoute.tla`).
fn askParent(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var position: ParsePosition = .{};
    const entries = parseQuestionBatch(arena, args_json, &position) catch |err|
        return .{ .success = try invalidArgsBody(ctx.allocator, err, position) };
    const provider = ctx.subagent_provider orelse
        return .{ .success = try notSentBody(ctx.allocator, "this run has no way to reach it.") };
    const text = try parentQuestionText(arena, entries);
    // The limits a `message` to the parent keeps, from the one place that
    // defines them.
    var request = subagent_model_contract.validateRequest(arena, .{ .message = .{
        .agent = subagent_model_contract.parent_agent,
        .message = text,
    } }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .success = try notSentBody(ctx.allocator, "the question is too long to send; ask a shorter one.") },
    };
    const result = try provider.execute(arena, &request, ctx.tool_call_id);
    return switch (result.status) {
        .success => .{ .success = try ctx.allocator.dupe(u8, sent_to_parent_text) },
        .failure => .{ .success = try notSentBody(ctx.allocator, result.body) },
    };
}

fn notSentBody(alloc: Allocator, why: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(alloc, u8, &.{ not_sent_lead, why, not_sent_tail });
}

/// The child's message to its parent: each question with its options, and
/// how to answer. Allocated in `arena`.
fn parentQuestionText(arena: Allocator, entries: []const core_types.QuestionBatchEntry) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    writeParentQuestion(writer, entries) catch return error.OutOfMemory;
    return out.written();
}

fn writeParentQuestion(writer: *std.Io.Writer, entries: []const core_types.QuestionBatchEntry) std.Io.Writer.Error!void {
    try writer.writeAll(if (entries.len == 1) "I have a question for you. fx sends it to you instead of the user.\n" else "I have questions for you. fx sends them to you instead of the user.\n");
    for (entries, 1..) |entry, number| {
        try fmt_rt.print(writer, "\n{d}. {s}\n", .{ number, entry.question });
        for (entry.options) |option| {
            try fmt_rt.print(writer, "   - {s}", .{option.label});
            if (option.description) |description| try fmt_rt.print(writer, ": {s}", .{description});
            try writer.writeAll("\n");
        }
    }
    try writer.writeAll("\nAnswer with the subagent tool: action \"message\" to me, with the answer. If only the user can answer, ask the user, with ask_user_question if you have it, and tell them who asks and why, then send me their answer.");
}

/// The caller owns the returned text, allocated in `result_alloc`. The parsed
/// batch lives in `scratch_alloc` until this returns; the requester and the
/// observer only borrow it.
pub fn executeWithRequester(result_alloc: Allocator, scratch_alloc: Allocator, args_json: []const u8, requester: Requester) ![]u8 {
    var parse_arena_state = std.heap.ArenaAllocator.init(scratch_alloc);
    defer parse_arena_state.deinit();
    const parse_arena = parse_arena_state.allocator();

    var position: ParsePosition = .{};
    const entries = parseQuestionBatch(parse_arena, args_json, &position) catch |err| return invalidArgsBody(result_alloc, err, position);
    const wait = if (requester.observer) |observer| observer.beginWait(.{ .kind = .question, .call_id = requester.call_id, .questions = entries }) else null;
    const answers_opt = requester.request(requester.ctx, requester.response_alloc, entries) catch |err| {
        if (wait) |value| value.end(.failed, &.{}, @errorName(err));
        return err;
    };
    if (wait) |value| value.end(if (answers_opt == null) .cancelled else .accepted, answers_opt orelse &.{}, null);
    if (answers_opt) |answers| {
        defer freeAnswers(requester.response_alloc, answers);
        return question_answer.encodeJson(result_alloc, entries, answers);
    }
    return result_alloc.dupe(u8, cancel_sentinel);
}

test "question observer records answers cancellation and failure at the real requester" {
    const Fixture = struct {
        cancelled: bool = false,
        failure: bool = false,
        fn request(raw: ?*anyopaque, alloc: Allocator, _: []const core_types.QuestionBatchEntry) Allocator.Error!?[][]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.failure) return error.OutOfMemory;
            if (self.cancelled) return null;
            const answers = try alloc.alloc([]u8, 1);
            errdefer alloc.free(answers);
            answers[0] = try alloc.dupe(u8, "Yes");
            return answers;
        }
    };
    var fixture: Fixture = .{};
    var capture: @import("../../core/agent/runtime/observation_testing.zig").Capture = .{ .expected_call = "question-call" };
    var observer = capture.observer();
    for ([_]bool{ false, true }) |cancelled| {
        fixture.cancelled = cancelled;
        const output = try executeWithRequester(std.testing.allocator, std.testing.allocator, "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}", .{
            .ctx = &fixture,
            .response_alloc = std.testing.allocator,
            .request = Fixture.request,
            .observer = &observer,
            .call_id = "question-call",
        });
        defer std.testing.allocator.free(output);
        try std.testing.expect(if (cancelled) std.mem.eql(u8, output, cancel_sentinel) else std.mem.find(u8, output, "Yes") != null);
    }
    fixture.failure = true;
    try std.testing.expectError(error.OutOfMemory, executeWithRequester(std.testing.allocator, std.testing.allocator, "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}", .{
        .ctx = &fixture,
        .response_alloc = std.testing.allocator,
        .request = Fixture.request,
        .observer = &observer,
        .call_id = "question-call",
    }));
    try std.testing.expectEqual(@as(usize, 3), capture.count(.wait_start));
    try std.testing.expectEqual(capture.count(.wait_start), capture.count(.wait_end));
    try std.testing.expect(!capture.invalid);
}

test "a question batch is parsed in the scratch allocator and leaves only the answer in the turn" {
    const Fixture = struct {
        fn request(_: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
            const answers = try alloc.alloc([]u8, entries.len);
            for (answers) |*answer| answer.* = try alloc.dupe(u8, "Yes");
            return answers;
        }
    };
    const description_line = "a long note\n";
    const description_line_count = 32 * 1024 / description_line.len;
    var args: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer args.deinit();
    try args.writer.writeAll("{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\",\"description\":\"");
    for (0..description_line_count) |_| try args.writer.writeAll("a long note\\n");
    try args.writer.writeAll("\"},{\"label\":\"No\"}]}]}");
    const decoded = try decode(.{ .allocator = std.testing.allocator }, args.written());
    const input = decoded.input;
    defer input.deinit(std.testing.allocator);

    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const result = try call(.{
        .allocator = turn.allocator(),
        .scratch_allocator = std.testing.allocator,
        .ask_question_batch = Fixture.request,
    }, input);
    try std.testing.expectEqualStrings("[{\"question\":\"Continue?\",\"answer\":\"Yes\"}]", result.success);
    // The turn keeps the answer. The parsed batch, with its 32 KiB
    // description, went back when the call returned.
    try std.testing.expect(turn.requested_bytes < 4096);
}

test "validate looks for a legacy permission request in the scratch allocator, not in the turn" {
    const note = text_utils.repeat("a long note\\n", 2730);
    const batch = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\",\"description\":\"" ++ note ++ "\"},{\"label\":\"No\"}]}]";
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const ctx: tool_dispatch.DispatchContext = .{ .allocator = turn.allocator(), .scratch_allocator = std.testing.allocator, .ask_question_batch = requesterCancel };
    for ([_]struct { args: []const u8, refused: bool }{
        .{ .args = batch ++ "}", .refused = false },
        .{ .args = batch ++ ",\"permission_request_id\":\"p1\"}", .refused = true },
    }) |case| {
        const input = (try decode(.{ .allocator = std.testing.allocator }, case.args)).input;
        defer input.deinit(std.testing.allocator);
        const reason = try validate(ctx, input);
        try std.testing.expectEqual(case.refused, reason != null);
        if (reason) |text| try std.testing.expectEqualStrings(legacy_permission_request_sentinel, text);
    }
    // The turn keeps only the refusal. Each parse of the 32 KiB batch went
    // back when validate returned.
    try std.testing.expect(turn.requested_bytes < legacy_permission_request_sentinel.len + 1024);
}

test "validate refuses a field outside the schema in the batch, a question, or an option" {
    const yes_no = "[{\"label\":\"Yes\"},{\"label\":\"No\"}]";
    const question = "{\"question\":\"Q?\",\"options\":" ++ yes_no ++ "}";
    const Case = struct { args: []const u8, refusal: ?[]const u8 };
    for ([_]Case{
        .{ .args = "{\"questions\":[" ++ question ++ "]}", .refusal = null },
        .{
            .args = "{\"questions\":[" ++ question ++ "],\"multi_select\":true}",
            .refusal = "ask_user_question has no field \"multi_select\"; its fields are questions",
        },
        .{
            .args = "{\"questions\":[" ++ question ++ ",{\"question\":\"Q?\",\"header\":\"H\",\"options\":" ++ yes_no ++ "}]}",
            .refusal = "ask_user_question question 2 has no field \"header\"; its fields are question, options",
        },
        .{
            .args = "{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\",\"v\\u001b\":2}]}]}",
            .refusal = "ask_user_question question 1, option 2 has no field \"v\\u001b\"; its fields are label, description",
        },
        // The questions and each question's options can come as JSON text.
        .{
            .args = "{\"questions\":\"[{\\\"question\\\":\\\"Q?\\\",\\\"multiSelect\\\":true,\\\"options\\\":[{\\\"label\\\":\\\"Yes\\\"},{\\\"label\\\":\\\"No\\\"}]}]\"}",
            .refusal = "ask_user_question question 1 has no field \"multiSelect\"; its fields are question, options",
        },
        .{
            .args = "{\"questions\":[{\"question\":\"Q?\",\"options\":\"[{\\\"label\\\":\\\"Yes\\\",\\\"value\\\":1},{\\\"label\\\":\\\"No\\\"}]\"}]}",
            .refusal = "ask_user_question question 1, option 1 has no field \"value\"; its fields are label, description",
        },
        // A null asks for nothing, as in every other tool.
        .{
            .args = "{\"questions\":[{\"question\":\"Q?\",\"header\":null,\"options\":[{\"label\":\"Yes\",\"value\":null},{\"label\":\"No\"}]}],\"multi_select\":null}",
            .refusal = null,
        },
        // A batch call cannot read is left for call to explain.
        .{ .args = "not-json", .refusal = null },
        .{ .args = "{\"questions\":7}", .refusal = null },
        .{ .args = "{\"questions\":[1,{\"question\":\"Q?\",\"options\":[2,{\"label\":\"Yes\"}]}]}", .refusal = null },
        // The legacy field keeps its own advice.
        .{
            .args = "{\"questions\":[" ++ question ++ "],\"permission_request_id\":\"p1\",\"other\":1}",
            .refusal = legacy_permission_request_sentinel,
        },
    }) |case| {
        const input = (try decode(.{ .allocator = std.testing.allocator }, case.args)).input;
        defer input.deinit(std.testing.allocator);
        const reason = try validate(.{ .allocator = std.testing.allocator, .ask_question_batch = requesterCancel }, input);
        defer if (reason) |text| std.testing.allocator.free(text);
        if (case.refusal) |expected| {
            try std.testing.expectEqualStrings(expected, reason orelse return error.TestExpectedRefusal);
        } else {
            try std.testing.expectEqual(@as(?[]u8, null), reason);
        }
    }
}

test "FXC-4866: validate names every field outside the schema, in every place, in one refusal" {
    const Case = struct { args: []const u8, refusal: []const u8 };
    const ten_questions = "{\"question\":\"Q?\",\"x\":1,\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}" ++
        text_utils.repeat(",{\"question\":\"Q?\",\"x\":1,\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}", 9);
    for ([_]Case{
        .{
            .args = "{\"multi_select\":true,\"questions\":[{\"question\":\"Q?\",\"header\":\"H\",\"multiSelect\":true,\"options\":[{\"label\":\"Yes\",\"value\":1},{\"label\":\"No\"}]}],\"title\":\"T\"}",
            .refusal = "ask_user_question has no fields \"multi_select\", \"title\"; its fields are questions" ++
                "; question 1 has no fields \"header\", \"multiSelect\"; its fields are question, options" ++
                "; question 1, option 1 has no field \"value\"; its fields are label, description",
        },
        .{
            .args = "{\"questions\":[" ++ ten_questions ++ "]}",
            .refusal = "ask_user_question question 1 has no field \"x\"; its fields are question, options" ++
                "; question 2 has no field \"x\"; its fields are question, options" ++
                "; question 3 has no field \"x\"; its fields are question, options" ++
                "; question 4 has no field \"x\"; its fields are question, options" ++
                "; question 5 has no field \"x\"; its fields are question, options" ++
                "; question 6 has no field \"x\"; its fields are question, options" ++
                "; question 7 has no field \"x\"; its fields are question, options" ++
                "; question 8 has no field \"x\"; its fields are question, options" ++
                "; and 2 more questions or options have fields they do not take",
        },
    }) |case| {
        const input = (try decode(.{ .allocator = std.testing.allocator }, case.args)).input;
        defer input.deinit(std.testing.allocator);
        const reason = try validate(.{ .allocator = std.testing.allocator, .ask_question_batch = requesterCancel }, input);
        defer if (reason) |text| std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.refusal, reason orelse return error.TestExpectedRefusal);
    }
}

/// Whether `args_json` is a question batch this tool would ask, by the same
/// rules as `validate` and call. Scratch memory comes from `arena`.
pub fn validBatch(arena: Allocator, args_json: []const u8) Allocator.Error!bool {
    if (try findFieldRefusal(arena, args_json) != null) return false;
    var position: ParsePosition = .{};
    _ = parseQuestionBatch(arena, args_json, &position) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// Parses the batch into `arena`. On a question or option error, `position`
/// names the failing one.
fn parseQuestionBatch(
    arena: Allocator,
    args_json: []const u8,
    position: *ParsePosition,
) QuestionBatchParseError![]const core_types.QuestionBatchEntry {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidArguments,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidArguments;
    const args = parsed.value.object;

    var questions_value = args.get("questions") orelse return error.MissingQuestions;
    // Some models send the array as JSON text. It names the same batch.
    tool_args.normalizeCompositeArrayValue(arena, &questions_value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.QuestionsNotArray,
    };
    if (questions_value != .array) return error.QuestionsNotArray;

    const questions_arr = questions_value.array;
    if (questions_arr.items.len < 1 or questions_arr.items.len > question_answer.max_questions) return error.QuestionCount;

    var entries_buf: std.ArrayList(core_types.QuestionBatchEntry) = .empty;
    try entries_buf.ensureTotalCapacity(arena, questions_arr.items.len);

    for (questions_arr.items, 1..) |q_item, question_number| {
        position.* = .{ .question = question_number };
        if (q_item != .object) return error.QuestionNotObject;

        const question_value = q_item.object.get("question") orelse return error.MissingQuestionText;
        if (question_value != .string) return error.QuestionTextNotString;
        const question_trimmed = std.mem.trim(u8, question_value.string, whitespace);
        if (question_trimmed.len == 0) return error.EmptyQuestionText;
        const question_safe = try dupeQuestionMarkdown(arena, question_trimmed);

        var options_value = q_item.object.get("options") orelse return error.MissingOptions;
        // The options array can come as JSON text too, like questions.
        tool_args.normalizeCompositeArrayValue(arena, &options_value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.OptionsNotArray,
        };
        if (options_value != .array) return error.OptionsNotArray;

        const options_arr = options_value.array;
        if (options_arr.items.len < 2 or options_arr.items.len > 6) return error.OptionCount;

        var options_buf: std.ArrayList(core_types.QuestionOption) = .empty;
        try options_buf.ensureTotalCapacity(arena, options_arr.items.len);
        var saw_freeform_label = false;

        for (options_arr.items, 1..) |item, option_number| {
            position.option = option_number;
            if (item != .object) return error.OptionNotObject;
            const label_value = item.object.get("label") orelse return error.MissingOptionLabel;
            if (label_value != .string) return error.OptionLabelNotString;
            const label_trimmed = std.mem.trim(u8, label_value.string, whitespace);
            if (label_trimmed.len == 0) return error.EmptyOptionLabel;
            const label_safe = try dupeLabelText(arena, label_trimmed);

            // The prompt adds its own "Other" row for a typed answer, so a
            // second one from the model would only return the word itself.
            if (std.ascii.eqlIgnoreCase(label_safe, question_prompt.freeform_option_label)) {
                if (saw_freeform_label) return error.DuplicateOptionLabel;
                saw_freeform_label = true;
                continue;
            }
            for (options_buf.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing.label, label_safe)) return error.DuplicateOptionLabel;
            }

            var desc_slice: ?[]const u8 = null;
            if (item.object.get("description")) |desc_value| {
                if (desc_value == .string) {
                    const trimmed_desc = std.mem.trim(u8, desc_value.string, whitespace);
                    if (trimmed_desc.len > 0) desc_slice = try dupeDescriptionMarkdown(arena, trimmed_desc);
                }
            }

            options_buf.appendAssumeCapacity(.{
                .label = label_safe,
                .description = desc_slice,
            });
        }

        position.option = 0;
        entries_buf.appendAssumeCapacity(.{
            .question = question_safe,
            .markdown = true,
            .options = try options_buf.toOwnedSlice(arena),
        });
    }

    return entries_buf.toOwnedSlice(arena);
}

/// A label is one line: it names an option and comes back as the answer.
/// Line breaks and tabs become one space, and control bytes become visible
/// escapes, so model text cannot drive the terminal.
fn dupeLabelText(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (text_utils.isTerminalSafe(text)) return arena.dupe(u8, text);
    const encoded = try text_utils.encodeTerminalSafeInline(arena, text, std.math.maxInt(usize));
    return encoded.bytes;
}

/// A question keeps its lines. It is Markdown, which the prompt renders as
/// the transcript renders a reply.
fn dupeQuestionMarkdown(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (true) {
        const end = std.mem.findAny(u8, rest, "\r\n") orelse rest.len;
        try appendMarkdownLine(arena, &out, rest[0..end]);
        if (end == rest.len) return out.items;
        try out.append(arena, '\n');
        // A carriage return ends a line with or without a line feed after it.
        const crlf = rest[end] == '\r' and end + 1 < rest.len and rest[end + 1] == '\n';
        rest = rest[end + @as(usize, if (crlf) 2 else 1) ..];
    }
}

/// A description keeps its lines and is Markdown, as the question is.
/// Blank lines are dropped so an option's rows stay together.
fn dupeDescriptionMarkdown(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |raw_line| {
        // A line's indent can nest a list item, so only its end is trimmed.
        const line = std.mem.trimEnd(u8, raw_line, " \t");
        if (line.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try appendMarkdownLine(arena, &out, line);
    }
    return out.items;
}

/// Markdown reads a tab as the columns up to the next multiple of four.
const markdown_tab_stop = 4;

/// Appends one line of Markdown that holds only what the prompt can measure
/// and draw. Control bytes, invalid UTF-8, and non-printing code points such
/// as bidi overrides and zero-width characters become the visible escapes a
/// label gets, so model text cannot drive the terminal or show a question
/// other than the one it holds. Each tab becomes the spaces up to its tab
/// stop: a terminal draws a tab up to eight cells wide and the prompt
/// measures none, so a row with one would not fit where it is drawn.
fn appendMarkdownLine(
    arena: Allocator,
    out: *std.ArrayList(u8),
    line: []const u8,
) Allocator.Error!void {
    var column: usize = 0;
    var pieces = std.mem.splitScalar(u8, line, '\t');
    var first = true;
    while (pieces.next()) |piece| {
        if (!first) {
            const spaces = markdown_tab_stop - column % markdown_tab_stop;
            try out.appendNTimes(arena, ' ', spaces);
            column += spaces;
        }
        first = false;
        const piece_start = out.items.len;
        try text_utils.appendTerminalSafeLine(arena, out, piece);
        column += display_width.visibleWidth(out.items[piece_start..]);
    }
}

/// Explains a parse error to the model. An error inside a question or an
/// option leads with its position, so a long batch needs no search.
fn invalidArgsBody(
    alloc: Allocator,
    err: QuestionBatchParseError,
    position: ParsePosition,
) Allocator.Error![]u8 {
    const reason = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidArguments => return alloc.dupe(u8, invalid_args_sentinel),
        error.MissingQuestions => return alloc.dupe(u8, "(ask_user_question: missing required array \"questions\")"),
        error.QuestionsNotArray => return alloc.dupe(u8, "(ask_user_question: \"questions\" must be an array)"),
        error.QuestionCount => return alloc.dupe(u8, question_count_sentinel),
        error.QuestionNotObject => "must be an object with a \"question\" and \"options\"",
        error.MissingQuestionText => "requires a \"question\" string",
        error.QuestionTextNotString => "\"question\" must be a string",
        error.EmptyQuestionText => "question text must not be empty",
        error.MissingOptions => "requires an \"options\" array",
        error.OptionsNotArray => "\"options\" must be an array",
        error.OptionCount => "provide 2 to 6 options",
        error.OptionNotObject => "must be an object with a \"label\"",
        error.MissingOptionLabel => "requires a \"label\" string",
        error.OptionLabelNotString => "\"label\" must be a string",
        error.EmptyOptionLabel => "label must not be empty",
        error.DuplicateOptionLabel => "label repeats an earlier option; labels must be unique within a question",
    };
    if (position.option > 0) {
        return alloc.print("(ask_user_question: question {d}, option {d}: {s})", .{ position.question, position.option, reason });
    }
    return alloc.print("(ask_user_question: question {d}: {s})", .{ position.question, reason });
}

fn freeAnswers(alloc: Allocator, answers: [][]u8) void {
    for (answers) |answer| alloc.free(answer);
    alloc.free(answers);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn requesterCancel(_: ?*anyopaque, _: Allocator, _: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
    return null;
}

const FakeRequester = struct {
    called: bool = false,
    saw_trimmed: bool = false,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *FakeRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.called = true;
        if (entries.len == 1 and
            std.mem.eql(u8, entries[0].question, "Choose?") and
            entries[0].options.len == 2 and
            std.mem.eql(u8, entries[0].options[0].label, "Yes") and
            entries[0].options[0].description != null and
            std.mem.eql(u8, entries[0].options[0].description.?, "Go ahead") and
            entries[0].options[1].description == null)
        {
            self.saw_trimmed = true;
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < filled) : (i += 1) alloc.free(answers[i]);
        }
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

const TerminalSafeRequester = struct {
    called: bool = false,
    saw_terminal_safe: bool = false,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *TerminalSafeRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.called = true;
        if (entries.len == 1 and
            std.mem.eql(u8, entries[0].question, "Q\n\\x1b[31m?") and
            entries[0].markdown and
            entries[0].options.len == 2 and
            std.mem.eql(u8, entries[0].options[0].label, "Alpha Fake") and
            entries[0].options[0].description != null and
            std.mem.eql(u8, entries[0].options[0].description.?, "Desc    Gap") and
            std.mem.eql(u8, entries[0].options[1].label, "\\x1b[31mRed\\x1b[0m"))
        {
            self.saw_terminal_safe = true;
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer {
            var i: usize = 0;
            while (i < filled) : (i += 1) alloc.free(answers[i]);
        }
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

fn expectRequesterOutput(args_json: []const u8, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var fake = FakeRequester{};
    const output = try executeWithRequester(alloc, alloc, args_json, .{
        .ctx = &fake,
        .response_alloc = alloc,
        .request = FakeRequester.request,
    });
    defer alloc.free(output);
    try std.testing.expectEqualStrings(expected, output);
}

test "ask_user_question validates arguments and returns active sentinels" {
    try expectRequesterOutput("not-json", invalid_args_sentinel);
    try expectRequesterOutput("[]", invalid_args_sentinel);
    try expectRequesterOutput("{}", "(ask_user_question: missing required array \"questions\")");
    try expectRequesterOutput("{\"questions\":{}}", "(ask_user_question: \"questions\" must be an array)");
    try expectRequesterOutput("{\"questions\":[]}", "(ask_user_question: provide 1 to 20 questions)");
    try expectRequesterOutput("{\"questions\":[1]}", "(ask_user_question: question 1: must be an object with a \"question\" and \"options\")");
    try expectRequesterOutput("{\"questions\":[{}]}", "(ask_user_question: question 1: requires a \"question\" string)");
    try expectRequesterOutput("{\"questions\":[{\"question\":1}]}", "(ask_user_question: question 1: \"question\" must be a string)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"  \",\"options\":[]}]}", "(ask_user_question: question 1: question text must not be empty)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\"}]}", "(ask_user_question: question 1: requires an \"options\" array)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":1}]}", "(ask_user_question: question 1: \"options\" must be an array)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[]}]}", "(ask_user_question: question 1: provide 2 to 6 options)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[1,2]}]}", "(ask_user_question: question 1, option 1: must be an object with a \"label\")");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[{},{}]}]}", "(ask_user_question: question 1, option 1: requires a \"label\" string)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":1},{\"label\":\"No\"}]}]}", "(ask_user_question: question 1, option 1: \"label\" must be a string)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"\"},{\"label\":\"No\"}]}]}", "(ask_user_question: question 1, option 1: label must not be empty)");
    try expectRequesterOutput("{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\" yes \"}]}]}", "(ask_user_question: question 1, option 2: label repeats an earlier option; labels must be unique within a question)");
}

test "ask_user_question names the question and option an error is in" {
    const valid = "{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}";
    inline for (.{
        .{ "{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"}]}", "(ask_user_question: question 3: provide 2 to 6 options)" },
        .{ "{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"},\"Maybe\"]}", "(ask_user_question: question 3, option 3: must be an object with a \"label\")" },
        .{ "{\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}", "(ask_user_question: question 3: requires a \"question\" string)" },
    }) |case| {
        try expectRequesterOutput("{\"questions\":[" ++ valid ++ "," ++ valid ++ "," ++ case[0] ++ "]}", case[1]);
    }
}

const OtherLabelRequester = struct {
    option_counts: [2]usize = .{ 0, 0 },

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *OtherLabelRequester = @ptrCast(@alignCast(raw_ctx.?));
        for (entries, 0..) |entry, index| {
            self.option_counts[index] = entry.options.len;
            for (entry.options) |option| {
                if (std.ascii.eqlIgnoreCase(option.label, "Other")) return error.TestUnexpectedResult;
            }
        }
        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer for (answers[0..filled]) |answer| alloc.free(answer);
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[0].label);
        }
        return answers;
    }
};

test "ask_user_question leaves the Other row to the prompt" {
    const alloc = std.testing.allocator;
    var requester = OtherLabelRequester{};
    const output = try executeWithRequester(
        alloc,
        alloc,
        "{\"questions\":[" ++
            "{\"question\":\"First?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"},{\"label\":\" other \",\"description\":\"Something else\"}]}," ++
            "{\"question\":\"Second?\",\"options\":[{\"label\":\"Other\"},{\"label\":\"Keep\"}]}]}",
        .{ .ctx = &requester, .response_alloc = alloc, .request = OtherLabelRequester.request },
    );
    defer alloc.free(output);
    try std.testing.expectEqual([2]usize{ 2, 1 }, requester.option_counts);
    try std.testing.expectEqualStrings(
        "[{\"question\":\"First?\",\"answer\":\"Yes\"},{\"question\":\"Second?\",\"answer\":\"Keep\"}]",
        output,
    );

    try expectRequesterOutput(
        "{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Other\"},{\"label\":\"other\"}]}]}",
        "(ask_user_question: question 1, option 2: label repeats an earlier option; labels must be unique within a question)",
    );
}

test "ask_user_question normalizes descriptions and encodes ordered answers" {
    const alloc = std.testing.allocator;
    var fake = FakeRequester{};
    const output = try executeWithRequester(
        alloc,
        alloc,
        "{\"questions\":[{\"question\":\" Choose? \",\"options\":[{\"label\":\" Yes \",\"description\":\" Go ahead \"},{\"label\":\"No\",\"description\":3}]}]}",
        .{
            .ctx = &fake,
            .response_alloc = alloc,
            .request = FakeRequester.request,
        },
    );
    defer alloc.free(output);

    try std.testing.expect(fake.called);
    try std.testing.expect(fake.saw_trimmed);
    try std.testing.expectEqualStrings("[{\"question\":\"Choose?\",\"answer\":\"Yes\"}]", output);
}

test "ask_user_question accepts the questions array sent as JSON text" {
    const alloc = std.testing.allocator;
    var fake = FakeRequester{};
    const output = try executeWithRequester(
        alloc,
        alloc,
        "{\"questions\":\"[{\\\"question\\\":\\\" Choose? \\\",\\\"options\\\":[{\\\"label\\\":\\\" Yes \\\"},{\\\"label\\\":\\\"No\\\"}]}]\"}",
        .{
            .ctx = &fake,
            .response_alloc = alloc,
            .request = FakeRequester.request,
        },
    );
    defer alloc.free(output);

    try std.testing.expect(fake.called);
    try std.testing.expectEqualStrings("[{\"question\":\"Choose?\",\"answer\":\"Yes\"}]", output);
    try expectRequesterOutput("{\"questions\":\"not json\"}", "(ask_user_question: \"questions\" must be an array)");
    try expectRequesterOutput("{\"questions\":\"{}\"}", "(ask_user_question: \"questions\" must be an array)");
}

fn questionWithOptionsText(alloc: Allocator, options_text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{ .questions = .{.{ .question = "Choose?", .options = options_text }} }, .{});
}

test "ask_user_question accepts each question's options sent as JSON text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options_text = "[{\"label\":\" Yes \"},{\"label\":\"No\"}]";

    var fake = FakeRequester{};
    const output = try executeWithRequester(alloc, alloc, try questionWithOptionsText(arena, options_text), .{
        .ctx = &fake,
        .response_alloc = alloc,
        .request = FakeRequester.request,
    });
    defer alloc.free(output);
    try std.testing.expect(fake.called);
    try std.testing.expectEqualStrings("[{\"question\":\"Choose?\",\"answer\":\"Yes\"}]", output);

    // Both levels can be text.
    const batch_text = try std.json.Stringify.valueAlloc(arena, .{.{ .question = "Choose?", .options = options_text }}, .{});
    var nested_fake = FakeRequester{};
    const nested = try executeWithRequester(alloc, alloc, try std.json.Stringify.valueAlloc(arena, .{ .questions = batch_text }, .{}), .{
        .ctx = &nested_fake,
        .response_alloc = alloc,
        .request = FakeRequester.request,
    });
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("[{\"question\":\"Choose?\",\"answer\":\"Yes\"}]", nested);

    // Text that is not one array is refused as a value of the wrong type is,
    // including an array encoded twice and text nested deeper than tool input
    // may be.
    const not_array = "(ask_user_question: question 1: \"options\" must be an array)";
    const deep = text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300);
    for ([_][]const u8{ "not json", "{}", "2", "null", "", "\"[{\\\"label\\\":\\\"A\\\"},{\\\"label\\\":\\\"B\\\"}]\"", deep }) |text| {
        try expectRequesterOutput(try questionWithOptionsText(arena, text), not_array);
    }
    // The rules for the options themselves apply as they do to an array.
    try expectRequesterOutput(try questionWithOptionsText(arena, "[]"), "(ask_user_question: question 1: provide 2 to 6 options)");
    try expectRequesterOutput(
        try questionWithOptionsText(arena, "[{\"label\":\"A\"},{\"label\":2}]"),
        "(ask_user_question: question 1, option 2: \"label\" must be a string)",
    );
}

const max_fuzz_questions_text_bytes: usize = 16 * 1024;

/// The most bytes of an input that `fuzzQuestionsText` reads. A saved input past it
/// reads as empty.
const ask_questions_text_buffer_bytes = max_fuzz_questions_text_bytes + 1;

/// validate takes a batch, or refuses it only for a field outside the schema.
fn expectValidateTakesOrNamesField(args_json: []const u8) !void {
    const alloc = std.testing.allocator;
    const input = (try decode(.{ .allocator = alloc }, args_json)).input;
    defer input.deinit(alloc);
    const reason = (try validate(.{ .allocator = alloc, .ask_question_batch = requesterCancel }, input)) orelse return;
    defer alloc.free(reason);
    try std.testing.expect(std.mem.startsWith(u8, reason, "ask_user_question "));
    // " has no field " for one name, " has no fields " for more.
    try std.testing.expect(std.mem.find(u8, reason, " has no field ") != null or std.mem.find(u8, reason, " has no fields ") != null);
}

fn fuzzQuestionsText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [ask_questions_text_buffer_bytes]u8 = undefined;
    const text = buffer[0..smith.slice(&buffer)];
    // Text that is not UTF-8 fails the argument parse before questions is
    // read, so it never reaches the JSON-text decode this target covers.
    if (!std.unicode.utf8ValidateSlice(text)) return;

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args_json = try std.json.Stringify.valueAlloc(arena, .{ .questions = text }, .{});
    try expectValidateTakesOrNamesField(args_json);
    var position: ParsePosition = .{};
    if (parseQuestionBatch(arena, args_json, &position)) |entries| {
        try std.testing.expect(entries.len >= 1 and entries.len <= question_answer.max_questions);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }

    // The same bytes as one question's options text.
    const options_json = try questionWithOptionsText(arena, text);
    try expectValidateTakesOrNamesField(options_json);
    position = .{};
    if (parseQuestionBatch(arena, options_json, &position)) |entries| {
        try std.testing.expectEqual(@as(usize, 1), entries.len);
        try std.testing.expect(entries[0].options.len >= 2 and entries[0].options.len <= 6);
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => {},
    }
}

test "ask_user_question questions sent as JSON text decode or refuse arbitrary bytes" {
    try std.testing.fuzz({}, fuzzQuestionsText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "[{\"question\":\"Pick one?\",\"options\":[{\"label\":\"A\"},{\"label\":\"B\"}]}]",
            "[{\"question\":\"Pick one?\",\"options\":[{\"label\":\"A\"}]}]",
            "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]",
            "{}",
            "[",
        }) ++ @import("fuzz_corpus").ask_questions_text.*),
    });
}

test "every saved input of the ask_questions_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").ask_questions_text, ask_questions_text_buffer_bytes);
}

test "ask_user_question makes model-controlled prompt text safe for terminal display" {
    const alloc = std.testing.allocator;
    var requester = TerminalSafeRequester{};
    const output = try executeWithRequester(
        alloc,
        alloc,
        "{\"questions\":[{\"question\":\"Q\\n\\u001b[31m?\",\"options\":[{\"label\":\"Alpha\\nFake\",\"description\":\"Desc\\tGap\"},{\"label\":\"\\u001b[31mRed\\u001b[0m\"}]}]}",
        .{
            .ctx = &requester,
            .response_alloc = alloc,
            .request = TerminalSafeRequester.request,
        },
    );
    defer alloc.free(output);

    try std.testing.expect(requester.called);
    try std.testing.expect(requester.saw_terminal_safe);
    try std.testing.expectEqualStrings(
        "[{\"question\":\"Q\\n\\\\x1b[31m?\",\"answer\":\"Alpha Fake\"}]",
        output,
    );
}

const MultilineRequester = struct {
    question: []const u8 = "",
    descriptions: [3][]const u8 = .{ "", "", "" },
    labels: [3][]const u8 = .{ "", "", "" },
    markdown: bool = false,
    arena: Allocator,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *MultilineRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.question = try self.arena.dupe(u8, entries[0].question);
        self.markdown = entries[0].markdown;
        for (entries[0].options, 0..) |option, index| {
            self.labels[index] = try self.arena.dupe(u8, option.label);
            self.descriptions[index] = try self.arena.dupe(u8, option.description orelse "");
        }
        const answers = try alloc.alloc([]u8, 1);
        errdefer alloc.free(answers);
        answers[0] = try alloc.dupe(u8, entries[0].options[0].label);
        return answers;
    }
};

test "ask_user_question keeps the lines of a question and a description" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var requester = MultilineRequester{ .arena = arena_state.allocator() };

    const args = try std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .questions = .{.{
        .question = "\n  Two ways to migrate:\r\n\r\n- **online**\r- `offline`\n\n```sh\n\tfx migrate\n```\n\nWhich one?  \n",
        .options = .{
            .{ .label = "Online\nnow", .description = " No downtime.\n \t\n  Takes two\thours. \rSlow writes.\r\n" },
            .{ .label = "Offline", .description = "\n \n" },
            .{ .label = "Later", .description = "One line." },
        },
    }} }, .{});
    const output = try executeWithRequester(alloc, alloc, args, .{
        .ctx = &requester,
        .response_alloc = alloc,
        .request = MultilineRequester.request,
    });
    defer alloc.free(output);

    try std.testing.expect(requester.markdown);
    try std.testing.expectEqualStrings(
        "Two ways to migrate:\n\n- **online**\n- `offline`\n\n```sh\n    fx migrate\n```\n\nWhich one?",
        requester.question,
    );
    try std.testing.expectEqualStrings("Online now", requester.labels[0]);
    try std.testing.expectEqualStrings("No downtime.\n  Takes two hours.\nSlow writes.", requester.descriptions[0]);
    try std.testing.expectEqualStrings("", requester.descriptions[1]);
    try std.testing.expectEqualStrings("One line.", requester.descriptions[2]);

    // The result returns the question as it was shown, so a saved session
    // replays the same card.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(requester.question, parsed.value.array.items[0].object.get("question").?.string);
    try std.testing.expectEqualStrings("Online now", parsed.value.array.items[0].object.get("answer").?.string);
}

test "ask_user_question shows control bytes on every line of a question and a description" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var requester = MultilineRequester{ .arena = arena_state.allocator() };

    const args = try std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .questions = .{.{
        .question = "First \x1b[2J line\nSecond \x1b]0;title\x07 line\x08",
        .options = .{
            .{ .label = "Yes", .description = "Clear \x1b[2J\nscroll \x1b[3J back" },
            .{ .label = "No" },
        },
    }} }, .{});
    const output = try executeWithRequester(alloc, alloc, args, .{
        .ctx = &requester,
        .response_alloc = alloc,
        .request = MultilineRequester.request,
    });
    defer alloc.free(output);

    try std.testing.expectEqualStrings(
        "First \\x1b[2J line\nSecond \\x1b]0;title\\x07 line\\x08",
        requester.question,
    );
    try std.testing.expectEqualStrings("Clear \\x1b[2J\nscroll \\x1b[3J back", requester.descriptions[0]);
    for ([_][]const u8{ requester.question, requester.descriptions[0] }) |text| {
        try expectEveryLineTerminalSafe(text);
    }
}

fn expectEveryLineTerminalSafe(text: []const u8) !void {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| try std.testing.expect(text_utils.isTerminalSafe(line));
}

test "ask_user_question shows bidi overrides and zero-width characters as text" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var requester = MultilineRequester{ .arena = arena_state.allocator() };

    // U+202E reverses the text after it, U+2028 is a line separator, U+200B
    // and U+2060 are invisible, and U+FEFF is a byte order mark.
    const args = try std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .questions = .{.{
        .question = "Pay \u{202e}eteled\u{202c} now?\nSecond\u{2028}line with zero\u{200b}width and\u{feff} a mark",
        .options = .{
            .{ .label = "Ok\u{202e}", .description = "keeps \u{202e}reversed\u{202c} text\n- item\u{2060} two\u{200f}" },
            .{ .label = "No" },
        },
    }} }, .{});
    const output = try executeWithRequester(alloc, alloc, args, .{
        .ctx = &requester,
        .response_alloc = alloc,
        .request = MultilineRequester.request,
    });
    defer alloc.free(output);

    try std.testing.expectEqualStrings(
        "Pay \\u{202e}eteled\\u{202c} now?\nSecond\\u{2028}line with zero\\u{200b}width and\\u{feff} a mark",
        requester.question,
    );
    try std.testing.expectEqualStrings(
        "keeps \\u{202e}reversed\\u{202c} text\n- item\\u{2060} two\\u{200f}",
        requester.descriptions[0],
    );
    try std.testing.expectEqualStrings("Ok\\u{202e}", requester.labels[0]);
    for ([_][]const u8{ requester.question, requester.descriptions[0], requester.labels[0] }) |text| {
        try expectEveryLineTerminalSafe(text);
    }

    // The tool result carries the escaped question too, so the model and a
    // resumed session see what the prompt showed.
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    const result = parsed.value.array.items[0].object;
    try std.testing.expectEqualStrings(requester.question, result.get("question").?.string);
    try std.testing.expectEqualStrings("Ok\\u{202e}", result.get("answer").?.string);
}

test "ask_user_question writes each tab as the spaces up to its tab stop" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var requester = MultilineRequester{ .arena = arena_state.allocator() };

    // A tab nests a list item and indents code, so its columns stay. A tab
    // after an escape or a wide character counts the cells before it.
    const args = try std.json.Stringify.valueAlloc(arena_state.allocator(), .{ .questions = .{.{
        .question = "a\tb\n- item\n\t- nested\n```go\nfunc main() {\n\tif ok {\n\t\treturn\n\t}\n}\n```\n| x\ty |\n\u{65e5}\u{672c}\t\u{8a9e}\n[^n]: A\tB\tC",
        .options = .{
            .{ .label = "Go\tnow", .description = "run\x07\tnow\n- one\n\t- two\n\t\t\n[^d]: A\tB" },
            .{ .label = "No" },
        },
    }} }, .{});
    const output = try executeWithRequester(alloc, alloc, args, .{
        .ctx = &requester,
        .response_alloc = alloc,
        .request = MultilineRequester.request,
    });
    defer alloc.free(output);

    try std.testing.expectEqualStrings(
        "a   b\n- item\n    - nested\n```go\nfunc main() {\n    if ok {\n        return\n    }\n}\n```\n| x y |\n\u{65e5}\u{672c}    \u{8a9e}\n[^n]: A B   C",
        requester.question,
    );
    try std.testing.expectEqualStrings("run\\x07 now\n- one\n    - two\n[^d]: A B", requester.descriptions[0]);
    try std.testing.expectEqualStrings("Go now", requester.labels[0]);
    for ([_][]const u8{ requester.question, requester.descriptions[0], requester.labels[0], output }) |text| {
        try std.testing.expect(std.mem.findScalar(u8, text, '\t') == null);
    }
    try expectEveryLineTerminalSafe(requester.question);
    try expectEveryLineTerminalSafe(requester.descriptions[0]);
}

const batch_option_count = 6;

/// Writes `ask_user_question` arguments with `count` questions of six options
/// each. The caller owns the returned slice.
fn questionBatchArgs(alloc: Allocator, count: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"questions\":[");
    for (0..count) |question| {
        if (question > 0) try out.writer.writeByte(',');
        try out.writer.print("{{\"question\":\"Question {d}?\",\"options\":[", .{question + 1});
        for (0..batch_option_count) |option| {
            if (option > 0) try out.writer.writeByte(',');
            try out.writer.print(
                "{{\"label\":\"Q{d} option {d}\",\"description\":\"Consequence {d}.{d}\"}}",
                .{ question + 1, option + 1, question + 1, option + 1 },
            );
        }
        try out.writer.writeAll("]}");
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// Answers question `i` with option `i % 6` and records whether every entry
/// arrived in order with all of its options.
const FullBatchRequester = struct {
    calls: usize = 0,
    entry_count: usize = 0,
    entries_in_order: bool = true,

    fn request(raw_ctx: ?*anyopaque, alloc: Allocator, entries: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *FullBatchRequester = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        self.entry_count = entries.len;
        for (entries, 0..) |entry, index| {
            var expected_buf: [32]u8 = undefined;
            const expected = try std.mem.print(&expected_buf, "Question {d}?", .{index + 1});
            if (!std.mem.eql(u8, entry.question, expected) or entry.options.len != batch_option_count) {
                self.entries_in_order = false;
            }
        }

        const answers = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(answers);
        var filled: usize = 0;
        errdefer for (answers[0..filled]) |answer| alloc.free(answer);
        while (filled < entries.len) : (filled += 1) {
            answers[filled] = try alloc.dupe(u8, entries[filled].options[filled % batch_option_count].label);
        }
        return answers;
    }
};

test "ask_user_question accepts a full batch and rejects one more question" {
    const alloc = std.testing.allocator;
    const full_args = try questionBatchArgs(alloc, question_answer.max_questions);
    defer alloc.free(full_args);

    var requester = FullBatchRequester{};
    const output = try executeWithRequester(alloc, alloc, full_args, .{
        .ctx = &requester,
        .response_alloc = alloc,
        .request = FullBatchRequester.request,
    });
    defer alloc.free(output);

    try std.testing.expectEqual(@as(usize, 1), requester.calls);
    try std.testing.expectEqual(@as(usize, question_answer.max_questions), requester.entry_count);
    try std.testing.expect(requester.entries_in_order);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const answers = (try question_answer.decodeJson(arena_state.allocator(), output)).?;
    try std.testing.expectEqual(@as(usize, question_answer.max_questions), answers.len);
    for (answers, 0..) |pair, index| {
        var question_buf: [32]u8 = undefined;
        var answer_buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(
            try std.mem.print(&question_buf, "Question {d}?", .{index + 1}),
            pair.question,
        );
        try std.testing.expectEqualStrings(
            try std.mem.print(&answer_buf, "Q{d} option {d}", .{ index + 1, index % batch_option_count + 1 }),
            pair.answer,
        );
    }

    const oversized_args = try questionBatchArgs(alloc, question_answer.max_questions + 1);
    defer alloc.free(oversized_args);
    var oversized_requester = FullBatchRequester{};
    const rejected = try executeWithRequester(alloc, alloc, oversized_args, .{
        .ctx = &oversized_requester,
        .response_alloc = alloc,
        .request = FullBatchRequester.request,
    });
    defer alloc.free(rejected);
    try std.testing.expectEqualStrings("(ask_user_question: provide 1 to 20 questions)", rejected);
    try std.testing.expectEqual(@as(usize, 0), oversized_requester.calls);
}

test "ask_user_question full batch frees every allocation when any allocation fails" {
    const args = try questionBatchArgs(std.testing.allocator, question_answer.max_questions);
    defer std.testing.allocator.free(args);

    // Sweep each allocation of a full batch, parse through answer encoding,
    // until a run completes without an injected failure.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        var requester = FullBatchRequester{};
        const completed = if (executeWithRequester(alloc, alloc, args, .{
            .ctx = &requester,
            .response_alloc = alloc,
            .request = FullBatchRequester.request,
        })) |output| blk: {
            alloc.free(output);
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
    // The requester alone allocates one answer per question.
    try std.testing.expect(fail_index > question_answer.max_questions);
}

test "FXC-2231: ask_user_question.call allocation sweep returns OutOfMemory instead of invalid-arguments text" {
    const valid_args = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}";
    const decoded = try decode(.{ .allocator = std.testing.allocator }, valid_args);
    const input = switch (decoded) {
        .failure => |body| {
            defer std.testing.allocator.free(body);
            return error.TestExpectedEqual;
        },
        .input => |owned| owned,
    };
    defer input.deinit(std.testing.allocator);

    const CallSweep = struct {
        fn run(alloc: Allocator, in: tool_dispatch.ToolInput) !void {
            var fake = FakeRequester{};
            const result = try call(.{
                .allocator = alloc,
                .ask_question_ctx = &fake,
                .ask_question_batch = FakeRequester.request,
            }, in);
            defer result.deinit(alloc);
            switch (result) {
                .success => |body| {
                    try std.testing.expect(!std.mem.eql(u8, body, invalid_args_sentinel));
                    try std.testing.expectEqualStrings("[{\"question\":\"Continue?\",\"answer\":\"Yes\"}]", body);
                },
                .failure, .rich => return error.TestUnexpectedResult,
            }
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, CallSweep.run, .{input});

    // Also test a single-allocation failure (e.g. parse buffer fails while a small
    // invalid-arguments reply would succeed if OOM were turned into InvalidArguments).
    const SingleFail = struct {
        backing: Allocator,
        alloc_index: usize = 0,
        fail_index: usize,
        failed: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.alloc_index;
            self.alloc_index += 1;
            if (idx == self.fail_index) {
                self.failed = true;
                return null;
            }
            return self.backing.rawAlloc(len, alignment, ra);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ra);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ra);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ra);
        }
    };

    var count_probe = SingleFail{ .backing = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
    try CallSweep.run(count_probe.allocator(), input);
    for (0..count_probe.alloc_index) |fail_idx| {
        var single = SingleFail{ .backing = testing_allocator.no_resize, .fail_index = fail_idx };
        if (CallSweep.run(single.allocator(), input)) |_| {
            return error.SwallowedOutOfMemoryError;
        } else |err| switch (err) {
            error.OutOfMemory => try std.testing.expect(single.failed),
            else => return err,
        }
    }
}

test "ask_user_question cancellation returns sentinel" {
    const alloc = std.testing.allocator;
    const output = try executeWithRequester(
        alloc,
        alloc,
        "{\"questions\":[{\"question\":\"Q?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}",
        .{
            .ctx = null,
            .response_alloc = alloc,
            .request = requesterCancel,
        },
    );
    defer alloc.free(output);

    try std.testing.expectEqualStrings(cancel_sentinel, output);
}

test "ask_user_question validation rejects legacy permission references before prompting" {
    const alloc = std.testing.allocator;
    const decoded = try decode(
        .{ .allocator = alloc },
        "{\"permission_request_id\":\"legacy\",\"questions\":[]}",
    );
    const input = switch (decoded) {
        .failure => |body| {
            defer alloc.free(body);
            return error.TestExpectedEqual;
        },
        .input => |owned| owned,
    };
    defer input.deinit(alloc);
    const failure = (try validate(.{ .allocator = alloc, .ask_question_batch = requesterCancel }, input)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(failure);
    try std.testing.expectEqualStrings(legacy_permission_request_sentinel, failure);
}

test "ask_user_question with no one to answer fails before parsing, and one the user leaves too long or the form cannot show fails with why" {
    const alloc = std.testing.allocator;
    const Late = struct {
        fn request(_: ?*anyopaque, _: Allocator, _: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
            return error.QuestionTimedOut;
        }
    };
    const TooLong = struct {
        fn request(_: ?*anyopaque, _: Allocator, _: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
            return error.QuestionsTooLong;
        }
    };
    const cases = [_]struct { args: []const u8, ctx: tool_dispatch.DispatchContext, says: []const u8 }{
        .{ .args = "not-json", .ctx = .{ .allocator = alloc }, .says = no_answer_route_text },
        .{
            .args = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}",
            .ctx = .{ .allocator = alloc, .ask_question_batch = Late.request },
            .says = timed_out_text,
        },
        .{
            .args = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}",
            .ctx = .{ .allocator = alloc, .ask_question_batch = TooLong.request },
            .says = too_long_text,
        },
    };
    for (cases) |case| {
        const decoded = try decode(case.ctx, case.args);
        const input = switch (decoded) {
            .failure => |body| {
                defer alloc.free(body);
                return error.TestExpectedEqual;
            },
            .input => |owned| owned,
        };
        defer input.deinit(alloc);

        const result = try call(case.ctx, input);
        defer result.deinit(alloc);
        switch (result) {
            .failure => |body| try std.testing.expectEqualStrings(case.says, body),
            else => return error.TestExpectedEqual,
        }
    }
}

test "parseQuestionBatch returns OutOfMemory on parse OOM and InvalidArguments on malformed JSON" {
    const alloc = testing_allocator.no_resize;
    const valid_args = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}";
    const ParseCheck = struct {
        fn run(a: Allocator, raw: []const u8) !void {
            var arena_state = std.heap.ArenaAllocator.init(a);
            defer arena_state.deinit();
            var pos: ParsePosition = .{};
            const entries = try parseQuestionBatch(arena_state.allocator(), raw, &pos);
            try std.testing.expectEqual(@as(usize, 1), entries.len);
        }
    };
    try std.testing.checkAllAllocationFailures(alloc, ParseCheck.run, .{valid_args});

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var fake = FakeRequester{};
    try std.testing.expectError(error.OutOfMemory, executeWithRequester(failing.allocator(), failing.allocator(), valid_args, .{
        .ctx = &fake,
        .response_alloc = failing.allocator(),
        .request = FakeRequester.request,
    }));

    var position: ParsePosition = .{};
    try std.testing.expectError(error.InvalidArguments, parseQuestionBatch(alloc, "{not json", &position));
    try expectRequesterOutput("{not json", invalid_args_sentinel);
}

const ParentRouteFixture = struct {
    sent: ?[]u8 = null,
    agent: ?[]u8 = null,
    refuse: bool = false,
    /// A run with no subagent provider, which has no way to reach a parent.
    no_provider: bool = false,
    asked_user: bool = false,

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: *subagent_model_contract.Request, _: []const u8) @import("../../core/subagent/tool_provider.zig").ExecuteError!@import("../../core/subagent/tool_provider.zig").Result {
        const self: *ParentRouteFixture = @ptrCast(@alignCast(raw.?));
        self.agent = try std.testing.allocator.dupe(u8, request.message.agent);
        self.sent = try std.testing.allocator.dupe(u8, request.message.message);
        if (self.refuse) return .{ .status = .failure, .body = try alloc.dupe(u8, "{\"ok\":false,\"error\":\"queue_full\"}") };
        return .{ .status = .success, .body = try alloc.dupe(u8, "{\"ok\":true}") };
    }

    fn askUser(raw: ?*anyopaque, _: Allocator, _: []const core_types.QuestionBatchEntry) anyerror!?[][]u8 {
        const self: *ParentRouteFixture = @ptrCast(@alignCast(raw.?));
        self.asked_user = true;
        return error.TestUnexpectedQuestionBatch;
    }

    fn deinit(self: *ParentRouteFixture) void {
        if (self.sent) |text| std.testing.allocator.free(text);
        if (self.agent) |name| std.testing.allocator.free(name);
    }

    fn run(self: *ParentRouteFixture, args_json: []const u8) !tool_dispatch.ToolResult {
        const alloc = std.testing.allocator;
        const decoded = try decode(.{ .allocator = alloc }, args_json);
        const input = switch (decoded) {
            .failure => |body| {
                alloc.free(body);
                return error.TestExpectedEqual;
            },
            .input => |owned| owned,
        };
        defer input.deinit(alloc);
        return call(.{
            .allocator = alloc,
            .scratch_allocator = alloc,
            .tool_call_id = "child-ask",
            .ask_question_ctx = self,
            .ask_question_batch = askUser,
            .questions_go_to_parent = true,
            .subagent_provider = if (self.no_provider) null else .{ .context = self, .execute_fn = execute },
        }, input);
    }
};

test "a subagent's question goes to its parent as its message, with every option, and never to the user" {
    var fixture: ParentRouteFixture = .{};
    defer fixture.deinit();
    const result = try fixture.run("{\"questions\":[{\"question\":\"What should I inspect?\",\"options\":[{\"label\":\"The open file\",\"description\":\"Name it.\"},{\"label\":\"The workspace\"}]}]}");
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!fixture.asked_user);
    try std.testing.expectEqualStrings("parent", fixture.agent.?);
    try std.testing.expectEqualStrings(
        "I have a question for you. fx sends it to you instead of the user.\n\n1. What should I inspect?\n   - The open file: Name it.\n   - The workspace\n\n" ++
            "Answer with the subagent tool: action \"message\" to me, with the answer. If only the user can answer, ask the user, with ask_user_question if you have it, and tell them who asks and why, then send me their answer.",
        fixture.sent.?,
    );
    try std.testing.expectEqualStrings(sent_to_parent_text, result.success);
}

test "a subagent's question its parent cannot take reads why, and a bad batch reads what is wrong" {
    var refused: ParentRouteFixture = .{ .refuse = true };
    defer refused.deinit();
    const result = try refused.run("{\"questions\":[{\"question\":\"Proceed?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}");
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!refused.asked_user);
    try std.testing.expectEqualStrings(not_sent_lead ++ "{\"ok\":false,\"error\":\"queue_full\"}" ++ not_sent_tail, result.success);

    var bad: ParentRouteFixture = .{};
    defer bad.deinit();
    const invalid = try bad.run("{\"questions\":[{\"question\":\"Proceed?\",\"options\":[{\"label\":\"Yes\"}]}]}");
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expect(bad.sent == null and !bad.asked_user);
    try std.testing.expectEqualStrings("(ask_user_question: question 1: provide 2 to 6 options)", invalid.success);
}

test "a subagent's question with no way to its parent, or too long to send, reads why and is never sent" {
    var unreachable_parent: ParentRouteFixture = .{ .no_provider = true };
    defer unreachable_parent.deinit();
    const unreached = try unreachable_parent.run("{\"questions\":[{\"question\":\"Proceed?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}");
    defer unreached.deinit(std.testing.allocator);
    try std.testing.expect(unreachable_parent.sent == null and !unreachable_parent.asked_user);
    try std.testing.expectEqualStrings(not_sent_lead ++ "this run has no way to reach it." ++ not_sent_tail, unreached.success);

    // One question past the limit of a message to the parent.
    const alloc = std.testing.allocator;
    const long_question = try alloc.alloc(u8, subagent_model_contract.max_message_bytes + 1);
    defer alloc.free(long_question);
    @memset(long_question, 'q');
    const args = try std.mem.concat(alloc, u8, &.{ "{\"questions\":[{\"question\":\"", long_question, "\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}" });
    defer alloc.free(args);
    var long: ParentRouteFixture = .{};
    defer long.deinit();
    const too_long = try long.run(args);
    defer too_long.deinit(alloc);
    try std.testing.expect(long.sent == null and !long.asked_user);
    try std.testing.expectEqualStrings(not_sent_lead ++ "the question is too long to send; ask a shorter one." ++ not_sent_tail, too_long.success);
}
