//! Merges every answer of one hook run into the outcome of its event.

const std = @import("std");
const answer = @import("answer.zig");
const limits = @import("limits.zig");
const messages = @import("messages.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Why a PreToolUse or UserPromptSubmit run blocks its action.
pub const Denial = union(enum) {
    denied: struct { hook: []const u8, reason: []const u8 },
    broken: struct { hook: []const u8, cause: answer.Cause },
    changed: struct { hook: []const u8 },
};

/// What all hooks of one run decided for `tag`. The type depends on the
/// event, so an event that cannot deny has no `deny` field. Every slice in it
/// is allocated in the merge arena; the caller owns it until that arena is
/// freed. Text that came from a hook is not terminal-safe yet: the host makes
/// it safe before it shows it.
pub fn Outcome(comptime tag: types.Tag) type {
    return switch (tag) {
        .pre_tool_use => struct {
            deny: ?Denial = null,
            allow: bool = false,
            /// Messages the user must see, in hook order.
            messages: []const []const u8 = &.{},
        },
        .user_prompt_submit => struct {
            deny: ?Denial = null,
            context: ?[]const u8 = null,
            messages: []const []const u8 = &.{},
        },
        .post_tool_use, .session_start => struct {
            context: ?[]const u8 = null,
            messages: []const []const u8 = &.{},
        },
        .stop => struct {
            continue_reason: ?[]const u8 = null,
            messages: []const []const u8 = &.{},
        },
        .notification => struct {
            messages: []const []const u8 = &.{},
        },
    };
}

/// What one hook contributed to its run: an answer, or that it changed since
/// it was trusted and did not run.
pub const Verdict = union(enum) {
    answer: answer.Answer,
    changed,
};

/// One hook of a run and what it contributed. `hook` is borrowed and must
/// outlive the merge call.
pub const Answered = struct {
    hook: *const types.Hook,
    verdict: Verdict,
};

/// Where the user sees the messages, which picks how a changed hook says to
/// review it.
pub const Place = enum {
    /// The terminal: `/trust`.
    terminal,
    /// Every other surface: `fx hook trust`.
    elsewhere,

    pub fn reviewHint(self: Place) []const u8 {
        return switch (self) {
            .terminal => "/trust",
            .elsewhere => "fx hook trust",
        };
    }
};

/// The small context that the message texts of one run need.
pub const Options = struct {
    /// The tool name for a tool event. Borrowed, and ignored by other events.
    tool_name: []const u8 = "",
    /// Where the user sees the messages.
    place: Place = .elsewhere,
};

const Contribution = struct {
    hook: *const types.Hook,
    allow: bool = false,
    blocker: ?Denial = null,
    piece: ?[]const u8 = null,
    message: ?[]const u8 = null,
    cut: bool = false,
};

/// Merges the answers of one run, in hook order, into the outcome for `tag`.
/// One deny or blocking broken hook or changed hook makes the outcome deny on
/// PreToolUse and UserPromptSubmit; allow wins only when nothing denies;
/// broken hooks continue when `if_broken` is `.continue`, and on every event
/// that cannot deny; context and continue reasons are joined with a blank line.
/// Each hook's text is cut alone to limits.max_text_chars, and the joined text
/// is cut to limits.max_text_chars characters too, so the result keeps L7; a
/// hook whose text was cut, in either step, gets one cut notice. The first
/// blocking hook in file order is the `deny` reason for the model, and each
/// deny, broken hook, and changed hook gets a message for the user.
/// `answers` and every hook it points to are borrowed for the call. Every
/// slice in the returned outcome is allocated in `arena`; the caller frees
/// them by freeing `arena`. Text from hooks is not terminal-safe yet.
pub fn merge(
    arena: Allocator,
    comptime tag: types.Tag,
    answers: []const Answered,
    options: Options,
) Allocator.Error!Outcome(tag) {
    const contributions = try arena.alloc(Contribution, answers.len);
    for (answers, 0..) |item, index| {
        contributions[index] = try contribution(arena, tag, item, options);
    }
    return combine(arena, tag, contributions);
}

fn contribution(
    arena: Allocator,
    comptime tag: types.Tag,
    item: Answered,
    options: Options,
) Allocator.Error!Contribution {
    const hint = options.place.reviewHint();
    var added: Contribution = .{ .hook = item.hook };
    const id = item.hook.id;
    switch (item.verdict) {
        .changed => {
            added.message = try changedMessage(arena, tag, id, options.tool_name, hint);
            if (canDeny(tag)) {
                added.blocker = .{ .changed = .{ .hook = try arena.dupe(u8, id) } };
            }
        },
        .answer => |value| switch (value) {
            .none => {},
            .allow => added.allow = (tag == .pre_tool_use),
            .deny => |reason| if (canDeny(tag)) {
                const cut_reason = try cutText(arena, reason, &added.cut);
                added.message = try denyMessage(arena, tag, id, options.tool_name, cut_reason);
                added.blocker = .{ .denied = .{ .hook = try arena.dupe(u8, id), .reason = cut_reason } };
            },
            .context => |text| if (acceptsContext(tag)) {
                added.piece = try cutText(arena, text, &added.cut);
            },
            .@"continue" => |reason| if (tag == .stop) {
                added.piece = try cutText(arena, reason, &added.cut);
            },
            .broken => |cause| {
                if (canDeny(tag) and item.hook.if_broken == .block) {
                    added.message = try brokenBlockedMessage(arena, tag, id, options.tool_name, cause);
                    added.blocker = .{ .broken = .{
                        .hook = try arena.dupe(u8, id),
                        .cause = try copyCause(arena, cause),
                    } };
                } else {
                    added.message = try formatMessage(arena, messages.writeContinuedWithout, .{ id, cause });
                }
            },
        },
    }
    return added;
}

fn combine(arena: Allocator, comptime tag: types.Tag, added: []Contribution) Allocator.Error!Outcome(tag) {
    var outcome: Outcome(tag) = .{};
    switch (tag) {
        .pre_tool_use => {
            const blocker = firstBlocker(added);
            outcome.deny = blocker;
            outcome.allow = blocker == null and anyAllow(added);
        },
        .user_prompt_submit => {
            outcome.deny = firstBlocker(added);
            outcome.context = try joinPieces(arena, added);
        },
        .post_tool_use, .session_start => outcome.context = try joinPieces(arena, added),
        .stop => outcome.continue_reason = try joinPieces(arena, added),
        .notification => {},
    }
    outcome.messages = try collectMessages(arena, added);
    return outcome;
}

fn canDeny(comptime tag: types.Tag) bool {
    return tag == .pre_tool_use or tag == .user_prompt_submit;
}

fn acceptsContext(comptime tag: types.Tag) bool {
    return tag == .post_tool_use or tag == .session_start or tag == .user_prompt_submit;
}

fn firstBlocker(added: []const Contribution) ?Denial {
    for (added) |item| {
        if (item.blocker) |blocker| return blocker;
    }
    return null;
}

fn anyAllow(added: []const Contribution) bool {
    for (added) |item| {
        if (item.allow) return true;
    }
    return false;
}

fn changedMessage(arena: Allocator, comptime tag: types.Tag, id: []const u8, tool: []const u8, hint: []const u8) Allocator.Error![]const u8 {
    return switch (tag) {
        .pre_tool_use => try formatMessage(arena, messages.writeChangedTool, .{ id, tool, hint }),
        .user_prompt_submit => try formatMessage(arena, messages.writeChangedPrompt, .{ id, hint }),
        else => try formatMessage(arena, messages.writeChanged, .{ id, hint }),
    };
}

fn denyMessage(arena: Allocator, comptime tag: types.Tag, id: []const u8, tool: []const u8, reason: []const u8) Allocator.Error![]const u8 {
    return switch (tag) {
        .pre_tool_use => try formatMessage(arena, messages.writeDenyTool, .{ id, tool, reason }),
        .user_prompt_submit => try formatMessage(arena, messages.writeDenyPrompt, .{ id, reason }),
        else => unreachable,
    };
}

fn brokenBlockedMessage(arena: Allocator, comptime tag: types.Tag, id: []const u8, tool: []const u8, cause: answer.Cause) Allocator.Error![]const u8 {
    return switch (tag) {
        .pre_tool_use => try formatMessage(arena, messages.writeHookBlocked, .{ id, tool, cause }),
        .user_prompt_submit => try formatMessage(arena, messages.writePromptBlocked, .{ id, cause }),
        else => unreachable,
    };
}

fn formatMessage(arena: Allocator, comptime write: anytype, args: anytype) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    @call(.auto, write, .{&out.writer} ++ args) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

fn cutText(arena: Allocator, text: []const u8, cut: *bool) Allocator.Error![]const u8 {
    const prefix = prefixByChars(text, limits.max_text_chars);
    if (prefix.len < text.len) cut.* = true;
    return try arena.dupe(u8, prefix);
}

fn joinPieces(arena: Allocator, added: []Contribution) Allocator.Error!?[]const u8 {
    var joined: std.ArrayList(u8) = .empty;
    var any = false;
    for (added) |item| {
        const piece = item.piece orelse continue;
        if (any) try joined.appendSlice(arena, "\n\n");
        try joined.appendSlice(arena, piece);
        any = true;
    }
    if (!any) return null;
    const kept = prefixByChars(joined.items, limits.max_text_chars);
    if (kept.len < joined.items.len) {
        const kept_chars = countChars(kept);
        var used: usize = 0;
        for (added) |*item| {
            const piece = item.piece orelse continue;
            if (used > 0) used += 2;
            const piece_chars = countChars(piece);
            if (piece.len > 0 and used + piece_chars > kept_chars) item.cut = true;
            used += piece_chars;
        }
    }
    if (kept.len == 0) return "";
    return kept;
}

fn collectMessages(arena: Allocator, added: []const Contribution) Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (added) |item| {
        if (item.message) |text| try list.append(arena, text);
        if (item.cut) {
            const notice = try formatMessage(arena, messages.writeCutNotice, .{item.hook.id});
            try list.append(arena, notice);
        }
    }
    if (list.items.len == 0) return &.{};
    return try list.toOwnedSlice(arena);
}

fn copyCause(arena: Allocator, cause: answer.Cause) Allocator.Error!answer.Cause {
    return switch (cause) {
        .exit_code => |info| .{ .exit_code = .{
            .code = info.code,
            .stderr_first_line = try arena.dupe(u8, info.stderr_first_line),
        } },
        .signal => |signal| .{ .signal = signal },
        .timeout => |seconds| .{ .timeout = seconds },
        .not_one_object => .not_one_object,
        .empty_answer => .empty_answer,
        .unknown_key => |key| .{ .unknown_key = try arena.dupe(u8, key) },
        .missing_decision => .missing_decision,
        .not_text => |key| .{ .not_text = try arena.dupe(u8, key) },
        .duplicate_key => |key| .{ .duplicate_key = try arena.dupe(u8, key) },
        .wrong_decision => |value| .{ .wrong_decision = try arena.dupe(u8, value) },
        .no_reason => .no_reason,
        .not_utf8 => .not_utf8,
        .too_large => .too_large,
        .missing_program => |path| .{ .missing_program = try arena.dupe(u8, path) },
        .not_executable => |path| .{ .not_executable = try arena.dupe(u8, path) },
        .not_a_program => |path| .{ .not_a_program = try arena.dupe(u8, path) },
        .missing_interpreter => |path| .{ .missing_interpreter = try arena.dupe(u8, path) },
        .other => |name| .{ .other = try arena.dupe(u8, name) },
    };
}

fn charLength(bytes: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 1;
    if (length > bytes.len) return 1;
    if (!std.unicode.utf8ValidateSlice(bytes[0..length])) return 1;
    return length;
}

fn prefixByChars(text: []const u8, max_chars: usize) []const u8 {
    var index: usize = 0;
    var count: usize = 0;
    while (index < text.len and count < max_chars) : (count += 1) {
        index += charLength(text[index..]);
    }
    return text[0..index];
}

fn countChars(text: []const u8) usize {
    var index: usize = 0;
    var count: usize = 0;
    while (index < text.len) : (count += 1) index += charLength(text[index..]);
    return count;
}

test "merge shows a message for each deny, broken hook, and changed hook" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var first: types.Hook = .{ .event = .pre_tool_use, .id = "deny-one", .command = "x" };
    var second: types.Hook = .{ .event = .pre_tool_use, .id = "deny-two", .command = "x" };
    var broken: types.Hook = .{ .event = .pre_tool_use, .id = "broken", .command = "x", .if_broken = .@"continue" };
    const run = [_]Answered{
        .{ .hook = &first, .verdict = .{ .answer = .{ .deny = "first reason" } } },
        .{ .hook = &second, .verdict = .{ .answer = .{ .deny = "second reason" } } },
        .{ .hook = &broken, .verdict = .{ .answer = .{ .broken = .{ .exit_code = .{ .code = 1 } } } } },
    };
    const outcome = try merge(arena, .pre_tool_use, &run, .{ .tool_name = "shell" });
    try std.testing.expect(outcome.deny != null);
    try std.testing.expectEqualStrings("deny-one", outcome.deny.?.denied.hook);
    try std.testing.expectEqualStrings("first reason", outcome.deny.?.denied.reason);
    try std.testing.expect(!outcome.allow);
    try std.testing.expectEqual(@as(usize, 3), outcome.messages.len);
    try std.testing.expectEqualStrings("Hook deny-one blocked shell: first reason", outcome.messages[0]);
    try std.testing.expectEqualStrings("Hook deny-two blocked shell: second reason", outcome.messages[1]);
    try std.testing.expectEqualStrings("Hook broken could not run and fx continued without it: it exited with code 1", outcome.messages[2]);
}

test "merge reports a broken blocking hook and a continue broken hook" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var blocking: types.Hook = .{ .event = .pre_tool_use, .id = "no-rm", .command = "x" };
    var continuing: types.Hook = .{ .event = .pre_tool_use, .id = "look", .command = "x", .if_broken = .@"continue" };
    const blocked = [_]Answered{
        .{ .hook = &blocking, .verdict = .{ .answer = .{ .broken = .{ .timeout = 1 } } } },
    };
    const outcome = try merge(arena, .pre_tool_use, &blocked, .{ .tool_name = "shell" });
    try std.testing.expectEqualStrings(
        "Hook no-rm broke, so fx blocked shell: it did not finish in 1 second.\nTo continue without it, run: fx hook disable no-rm",
        outcome.messages[0],
    );
    try std.testing.expectEqualStrings("no-rm", outcome.deny.?.broken.hook);

    const continued = [_]Answered{
        .{ .hook = &continuing, .verdict = .{ .answer = .{ .broken = .{ .timeout = 1 } } } },
    };
    const outcome2 = try merge(arena, .pre_tool_use, &continued, .{ .tool_name = "shell" });
    try std.testing.expect(outcome2.deny == null);
    try std.testing.expectEqualStrings(
        "Hook look could not run and fx continued without it: it did not finish in 1 second",
        outcome2.messages[0],
    );

    var prompt_hook = blocking;
    prompt_hook.event = .user_prompt_submit;
    const prompt_run = [_]Answered{
        .{ .hook = &prompt_hook, .verdict = .{ .answer = .{ .broken = .{ .exit_code = .{ .code = 1 } } } } },
    };
    const prompt_outcome = try merge(arena, .user_prompt_submit, &prompt_run, .{});
    try std.testing.expectEqualStrings(
        "Hook no-rm broke, so fx blocked your prompt: it exited with code 1.\nTo continue without it, run: fx hook disable no-rm",
        prompt_outcome.messages[0],
    );
}

test "merge writes the changed-hook message for the surface and the event" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tool_hook: types.Hook = .{ .event = .pre_tool_use, .id = "no-rm", .command = "x" };
    const tool_run = [_]Answered{.{ .hook = &tool_hook, .verdict = .changed }};
    const other = try merge(arena, .pre_tool_use, &tool_run, .{ .tool_name = "shell", .place = .elsewhere });
    try std.testing.expectEqualStrings(
        "Hook no-rm changed since you trusted it, so fx blocked shell.\nRun fx hook trust to review it.",
        other.messages[0],
    );
    try std.testing.expectEqualStrings("no-rm", other.deny.?.changed.hook);
    const terminal = try merge(arena, .pre_tool_use, &tool_run, .{ .tool_name = "shell", .place = .terminal });
    try std.testing.expectEqualStrings(
        "Hook no-rm changed since you trusted it, so fx blocked shell.\nRun /trust to review it.",
        terminal.messages[0],
    );

    var prompt_hook: types.Hook = .{ .event = .user_prompt_submit, .id = "guard", .command = "x" };
    const prompt_run = [_]Answered{.{ .hook = &prompt_hook, .verdict = .changed }};
    const prompt_outcome = try merge(arena, .user_prompt_submit, &prompt_run, .{ .place = .elsewhere });
    try std.testing.expectEqualStrings(
        "Hook guard changed since you trusted it, so fx blocked your prompt.\nRun fx hook trust to review it.",
        prompt_outcome.messages[0],
    );

    var post_hook: types.Hook = .{ .event = .post_tool_use, .id = "note", .command = "x" };
    const post_run = [_]Answered{.{ .hook = &post_hook, .verdict = .changed }};
    const post_outcome = try merge(arena, .post_tool_use, &post_run, .{ .place = .elsewhere });
    try std.testing.expect(post_outcome.context == null);
    try std.testing.expectEqualStrings(
        "Hook note changed since you trusted it. Run fx hook trust to review it.",
        post_outcome.messages[0],
    );
}

test "merge cuts a long reason and context to 10,000 characters and names the hook" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reason = try repeatText(arena, "a", 10_000 + 1 + 1999);
    var hook: types.Hook = .{ .event = .pre_tool_use, .id = "big-reason", .command = "x" };
    const deny_run = [_]Answered{.{ .hook = &hook, .verdict = .{ .answer = .{ .deny = reason } } }};
    const denied = try merge(arena, .pre_tool_use, &deny_run, .{ .tool_name = "shell" });
    try std.testing.expectEqual(@as(usize, limits.max_text_chars), denied.deny.?.denied.reason.len);
    try std.testing.expectEqualStrings(reason[0..limits.max_text_chars], denied.deny.?.denied.reason);
    try std.testing.expectEqual(@as(usize, 2), denied.messages.len);
    try std.testing.expectEqualStrings("Hook big-reason: its text was cut to 10,000 characters.", denied.messages[1]);

    const context = try repeatText(arena, "中", 12_000);
    hook = .{ .event = .post_tool_use, .id = "big-context", .command = "x" };
    const post_run = [_]Answered{.{ .hook = &hook, .verdict = .{ .answer = .{ .context = context } } }};
    const post = try merge(arena, .post_tool_use, &post_run, .{});
    try std.testing.expectEqual(@as(usize, limits.max_text_chars), countChars(post.context.?));
    try std.testing.expect(std.unicode.utf8ValidateSlice(post.context.?));
    try std.testing.expectEqualStrings("Hook big-context: its text was cut to 10,000 characters.", post.messages[0]);
}

test "merge joins contexts and cuts the joined text to the limit" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first_text = try repeatText(arena, "a", 6_000);
    const second_text = try repeatText(arena, "b", 6_000);
    var first: types.Hook = .{ .event = .session_start, .id = "first", .command = "x" };
    var second: types.Hook = .{ .event = .session_start, .id = "second", .command = "x" };
    const run = [_]Answered{
        .{ .hook = &first, .verdict = .{ .answer = .{ .context = first_text } } },
        .{ .hook = &second, .verdict = .{ .answer = .{ .context = second_text } } },
    };
    const outcome = try merge(arena, .session_start, &run, .{});
    const joined = outcome.context.?;
    try std.testing.expectEqual(@as(usize, limits.max_text_chars), countChars(joined));
    try std.testing.expectEqual(@as(usize, 10_000), joined.len);
    try std.testing.expectEqualStrings(first_text, joined[0..6_000]);
    try std.testing.expectEqualStrings("\n\n", joined[6_000..6_002]);
    try std.testing.expectEqualStrings(second_text[0..3_998], joined[6_002..]);
    try std.testing.expectEqual(@as(usize, 1), outcome.messages.len);
    try std.testing.expectEqualStrings("Hook second: its text was cut to 10,000 characters.", outcome.messages[0]);
}

test "L1: if one answer blocks, the result is deny" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0001);
    const random = prng.random();
    const tags = [_]types.Tag{ .pre_tool_use, .user_prompt_submit };

    inline for (tags) |tag| {
        var iteration: usize = 0;
        while (iteration < 1500) : (iteration += 1) {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const count = 1 + random.uintAtMost(usize, 4);
            const items = try randomAnswers(arena, random, tag, count);
            const blocker_index = random.uintAtMost(usize, count - 1);
            @constCast(items[blocker_index].hook).if_broken = .block;
            items[blocker_index].verdict = switch (random.uintAtMost(u8, 2)) {
                0 => .{ .answer = .{ .deny = try arenaText(arena, random, 20) } },
                1 => .changed,
                else => .{ .answer = .{ .broken = .{ .exit_code = .{ .code = 1 } } } },
            };
            const outcome = try merge(arena, tag, items, .{ .tool_name = "shell" });
            try std.testing.expect(outcome.deny != null);
            if (tag == .pre_tool_use) try std.testing.expect(!outcome.allow);
        }
    }
}

test "L2: the order of the answers does not change the result, only the order of the messages" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0002);
    const random = prng.random();
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };

    inline for (tags) |tag| {
        var iteration: usize = 0;
        while (iteration < 600) : (iteration += 1) {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const count = random.uintAtMost(usize, 5);
            const items = try randomAnswers(arena, random, tag, count);
            const reversed = try arena.dupe(Answered, items);
            std.mem.reverse(Answered, reversed);

            const forward = try merge(arena, tag, items, .{ .tool_name = "shell" });
            const backward = try merge(arena, tag, reversed, .{ .tool_name = "shell" });
            try std.testing.expect(sameDecision(tag, forward, backward));
            try std.testing.expect(try sameMessages(arena, forward.messages, backward.messages));
        }
    }
}

test "L3: an extra answer none changes nothing" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0003);
    const random = prng.random();
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };

    inline for (tags) |tag| {
        var iteration: usize = 0;
        while (iteration < 500) : (iteration += 1) {
            var arena_state = std.heap.ArenaAllocator.init(alloc);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            const count = random.uintAtMost(usize, 4);
            const items = try randomAnswers(arena, random, tag, count);
            var hook: types.Hook = .{ .event = tag, .id = "extra", .command = "x" };
            const with_none = try arena.alloc(Answered, count + 1);
            const at = random.uintAtMost(usize, count);
            for (0..with_none.len) |index| {
                if (index == at) {
                    with_none[index] = .{ .hook = &hook, .verdict = .{ .answer = .none } };
                } else {
                    const source = if (index < at) index else index - 1;
                    with_none[index] = items[source];
                }
            }

            const without = try merge(arena, tag, items, .{ .tool_name = "shell" });
            const added = try merge(arena, tag, with_none, .{ .tool_name = "shell" });
            try std.testing.expect(outcomeEql(tag, without, added));
        }
    }
}

test "L4: a result is allow only if at least one answer is allow and no answer blocks" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0004);
    const random = prng.random();

    var iteration: usize = 0;
    while (iteration < 2000) : (iteration += 1) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const count = random.uintAtMost(usize, 5);
        const items = try randomAnswers(arena, random, .pre_tool_use, count);
        var has_allow = false;
        var blocks = false;
        for (items) |item| {
            switch (item.verdict) {
                .changed => blocks = true,
                .answer => |value| switch (value) {
                    .allow => has_allow = true,
                    .deny => blocks = true,
                    .broken => if (item.hook.if_broken == .block) {
                        blocks = true;
                    },
                    else => {},
                },
            }
        }
        const outcome = try merge(arena, .pre_tool_use, items, .{ .tool_name = "shell" });
        try std.testing.expectEqual(has_allow and !blocks, outcome.allow);
        if (outcome.allow) {
            try std.testing.expect(has_allow);
            try std.testing.expect(!blocks);
        }
    }
}

test "L5: with no answers, there is no result" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };

    inline for (tags) |tag| {
        const outcome = try merge(arena, tag, &.{}, .{ .tool_name = "shell" });
        try std.testing.expect(outcomeEql(tag, outcome, .{}));
    }
}

test "L6: the result has only what the event can have" {
    try std.testing.expect(@hasField(Outcome(.pre_tool_use), "deny"));
    try std.testing.expect(@hasField(Outcome(.pre_tool_use), "allow"));
    try std.testing.expect(@hasField(Outcome(.user_prompt_submit), "deny"));
    try std.testing.expect(@hasField(Outcome(.user_prompt_submit), "context"));
    try std.testing.expect(!@hasField(Outcome(.user_prompt_submit), "allow"));
    try std.testing.expect(!@hasField(Outcome(.pre_tool_use), "context"));
    try std.testing.expect(!@hasField(Outcome(.pre_tool_use), "continue_reason"));
    try std.testing.expect(!@hasField(Outcome(.post_tool_use), "deny"));
    try std.testing.expect(!@hasField(Outcome(.post_tool_use), "allow"));
    try std.testing.expect(!@hasField(Outcome(.post_tool_use), "continue_reason"));
    try std.testing.expect(!@hasField(Outcome(.session_start), "deny"));
    try std.testing.expect(!@hasField(Outcome(.session_start), "allow"));
    try std.testing.expect(!@hasField(Outcome(.stop), "deny"));
    try std.testing.expect(!@hasField(Outcome(.stop), "allow"));
    try std.testing.expect(!@hasField(Outcome(.stop), "context"));
    try std.testing.expect(!@hasField(Outcome(.notification), "deny"));
    try std.testing.expect(!@hasField(Outcome(.notification), "allow"));
    try std.testing.expect(!@hasField(Outcome(.notification), "context"));
    try std.testing.expect(!@hasField(Outcome(.notification), "continue_reason"));

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };

    inline for (tags) |tag| {
        var hooks: [4]types.Hook = undefined;
        for (&hooks, 0..) |*hook, index| {
            hook.* = .{ .event = tag, .id = if (index == 0) "a" else if (index == 1) "b" else if (index == 2) "c" else "d", .command = "x", .if_broken = .block };
        }
        const run = [_]Answered{
            .{ .hook = &hooks[0], .verdict = .{ .answer = .allow } },
            .{ .hook = &hooks[1], .verdict = .{ .answer = .{ .deny = "no" } } },
            .{ .hook = &hooks[2], .verdict = .{ .answer = .{ .@"continue" = "go" } } },
            .{ .hook = &hooks[3], .verdict = .{ .answer = .{ .context = "ctx" } } },
        };
        const outcome = try merge(arena, tag, &run, .{ .tool_name = "shell" });
        switch (tag) {
            .pre_tool_use => {
                try std.testing.expect(!outcome.allow);
                try std.testing.expectEqual(@as(usize, 1), outcome.messages.len);
            },
            .user_prompt_submit => {
                try std.testing.expect(outcome.deny != null);
                try std.testing.expect(outcome.context != null);
            },
            .post_tool_use, .session_start => try std.testing.expect(outcome.context != null),
            .stop => try std.testing.expectEqualStrings("go", outcome.continue_reason.?),
            .notification => try std.testing.expectEqual(@as(usize, 0), outcome.messages.len),
        }
    }
    {
        var hooks: [3]types.Hook = undefined;
        for (&hooks, 0..) |*hook, index| {
            hook.* = .{ .event = .post_tool_use, .id = if (index == 0) "a" else if (index == 1) "b" else "c", .command = "x" };
        }
        const run = [_]Answered{
            .{ .hook = &hooks[0], .verdict = .{ .answer = .allow } },
            .{ .hook = &hooks[1], .verdict = .{ .answer = .{ .deny = "no" } } },
            .{ .hook = &hooks[2], .verdict = .{ .answer = .{ .@"continue" = "go" } } },
        };
        const outcome = try merge(arena, .post_tool_use, &run, .{ .tool_name = "shell" });
        try std.testing.expect(outcome.context == null);
        try std.testing.expectEqual(@as(usize, 0), outcome.messages.len);
    }
    {
        var hooks: [3]types.Hook = undefined;
        for (&hooks, 0..) |*hook, index| {
            hook.* = .{ .event = .stop, .id = if (index == 0) "a" else if (index == 1) "b" else "c", .command = "x" };
        }
        const run = [_]Answered{
            .{ .hook = &hooks[0], .verdict = .{ .answer = .allow } },
            .{ .hook = &hooks[1], .verdict = .{ .answer = .{ .deny = "no" } } },
            .{ .hook = &hooks[2], .verdict = .{ .answer = .{ .context = "ctx" } } },
        };
        const outcome = try merge(arena, .stop, &run, .{ .tool_name = "shell" });
        try std.testing.expect(outcome.continue_reason == null);
        try std.testing.expectEqual(@as(usize, 0), outcome.messages.len);
    }
}

test "L7: no result text is longer than 10,000 characters and a cut never breaks a character" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1205_a11e_0007);
    const random = prng.random();
    const pieces = [_][]const u8{ "a", "é", "中", "😀" };
    const lengths = [_]usize{ 0, 1, 9_999, 10_000, 10_001, 12_000 };
    const tags = [_]types.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start };

    inline for (tags) |tag| {
        for (pieces) |piece| {
            for (lengths) |length| {
                var arena_state = std.heap.ArenaAllocator.init(alloc);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                const text = try repeatText(arena, piece, length);
                const total_chars = length;

                var hook: types.Hook = .{ .event = tag, .id = "big", .command = "x" };
                const verdict: Verdict = switch (tag) {
                    .pre_tool_use => .{ .answer = .{ .deny = text } },
                    .post_tool_use, .session_start => .{ .answer = .{ .context = text } },
                    .user_prompt_submit => if (random.boolean()) .{ .answer = .{ .context = text } } else .{ .answer = .{ .deny = text } },
                    .stop => .{ .answer = .{ .@"continue" = text } },
                    .notification => .{ .answer = .none },
                };
                const run = [_]Answered{.{ .hook = &hook, .verdict = verdict }};
                const outcome = try merge(arena, tag, &run, .{ .tool_name = "shell" });
                const result = switch (tag) {
                    .pre_tool_use => outcome.deny.?.denied.reason,
                    .post_tool_use, .session_start => outcome.context.?,
                    .user_prompt_submit => if (outcome.deny) |deny| deny.denied.reason else outcome.context.?,
                    .stop => outcome.continue_reason.?,
                    .notification => "",
                };
                if (tag == .notification) continue;
                try std.testing.expect(std.unicode.utf8ValidateSlice(result));
                try std.testing.expect(countChars(result) <= limits.max_text_chars);
                if (total_chars <= limits.max_text_chars) {
                    try std.testing.expectEqualStrings(text, result);
                    for (outcome.messages) |text_message| {
                        try std.testing.expect(!std.mem.startsWith(u8, text_message, "Hook big: its text was cut"));
                    }
                } else {
                    try std.testing.expectEqual(@as(usize, limits.max_text_chars), countChars(result));
                    try std.testing.expectEqualStrings(prefixByChars(text, limits.max_text_chars), result);
                    var found = false;
                    for (outcome.messages) |text_message| {
                        if (std.mem.eql(u8, text_message, "Hook big: its text was cut to 10,000 characters.")) found = true;
                    }
                    try std.testing.expect(found);
                }
            }
        }
    }

    var iteration: usize = 0;
    while (iteration < 400) : (iteration += 1) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        inline for (tags) |tag| {
            const count = random.uintAtMost(usize, 4);
            const items = try randomAnswers(arena, random, tag, count);
            const outcome = try merge(arena, tag, items, .{ .tool_name = "shell" });
            switch (tag) {
                .pre_tool_use => {
                    if (outcome.deny) |deny| switch (deny) {
                        .denied => |value| {
                            try std.testing.expect(std.unicode.utf8ValidateSlice(value.reason));
                            try std.testing.expect(countChars(value.reason) <= limits.max_text_chars);
                        },
                        .broken, .changed => {},
                    };
                },
                .user_prompt_submit => {
                    if (outcome.deny) |deny| switch (deny) {
                        .denied => |value| {
                            try std.testing.expect(std.unicode.utf8ValidateSlice(value.reason));
                            try std.testing.expect(countChars(value.reason) <= limits.max_text_chars);
                        },
                        .broken, .changed => {},
                    };
                    if (outcome.context) |context| {
                        try std.testing.expect(std.unicode.utf8ValidateSlice(context));
                        try std.testing.expect(countChars(context) <= limits.max_text_chars);
                    }
                },
                .post_tool_use, .session_start => if (outcome.context) |context| {
                    try std.testing.expect(std.unicode.utf8ValidateSlice(context));
                    try std.testing.expect(countChars(context) <= limits.max_text_chars);
                },
                .stop => if (outcome.continue_reason) |reason| {
                    try std.testing.expect(std.unicode.utf8ValidateSlice(reason));
                    try std.testing.expect(countChars(reason) <= limits.max_text_chars);
                },
                .notification => {},
            }
        }
    }
}

// Test helpers.

const test_ids = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon" };

fn repeatText(arena: Allocator, piece: []const u8, count: usize) ![]const u8 {
    if (count == 0) return "";
    const bytes = try arena.alloc(u8, piece.len * count);
    for (0..count) |index| {
        @memcpy(bytes[index * piece.len ..][0..piece.len], piece);
    }
    return bytes;
}

fn arenaText(arena: Allocator, random: std.Random, max_chars: usize) ![]const u8 {
    const pieces = [_][]const u8{ "a", "b", "é", "中", "😀", " ", "\n", "\"", "\\" };
    const count = random.uintAtMost(usize, max_chars);
    if (count == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| {
        try out.appendSlice(arena, pieces[random.uintAtMost(usize, pieces.len - 1)]);
    }
    return out.toOwnedSlice(arena);
}

fn randomCause(arena: Allocator, random: std.Random) !answer.Cause {
    return switch (random.uintAtMost(u8, 12)) {
        0 => .{ .exit_code = .{ .code = random.int(u8), .stderr_first_line = try arenaText(arena, random, 12) } },
        1 => .{ .signal = random.int(u8) },
        2 => .{ .timeout = random.uintAtMost(u32, 600) },
        3 => .{ .unknown_key = try arenaText(arena, random, 8) },
        4 => .{ .wrong_decision = try arenaText(arena, random, 8) },
        5 => .{ .missing_program = try arenaText(arena, random, 8) },
        6 => .{ .not_executable = try arenaText(arena, random, 8) },
        7 => .not_one_object,
        8 => .empty_answer,
        9 => .no_reason,
        10 => .{ .not_a_program = try arenaText(arena, random, 8) },
        11 => .{ .missing_interpreter = try arenaText(arena, random, 8) },
        else => .{ .other = try arenaText(arena, random, 8) },
    };
}

fn randomAnswer(arena: Allocator, random: std.Random) !answer.Answer {
    return switch (random.uintAtMost(u8, 9)) {
        0, 1 => .none,
        2, 3 => .allow,
        4 => .{ .deny = try arenaText(arena, random, 40) },
        5 => .{ .context = try arenaText(arena, random, 40) },
        6 => .{ .@"continue" = try arenaText(arena, random, 40) },
        else => .{ .broken = try randomCause(arena, random) },
    };
}

fn randomAnswers(arena: Allocator, random: std.Random, comptime tag: types.Tag, count: usize) ![]Answered {
    const hooks = try arena.alloc(types.Hook, count);
    const items = try arena.alloc(Answered, count);
    for (0..count) |index| {
        hooks[index] = .{
            .event = tag,
            .id = test_ids[index % test_ids.len],
            .command = "hook",
            .if_broken = if (random.boolean()) .block else .@"continue",
        };
        const verdict: Verdict = if (random.uintAtMost(u8, 6) == 0)
            .changed
        else
            .{ .answer = try randomAnswer(arena, random) };
        items[index] = .{ .hook = &hooks[index], .verdict = verdict };
    }
    return items;
}

fn sameDecision(comptime tag: types.Tag, a: Outcome(tag), b: Outcome(tag)) bool {
    return switch (tag) {
        .pre_tool_use => (a.deny == null) == (b.deny == null) and a.allow == b.allow,
        .user_prompt_submit => (a.deny == null) == (b.deny == null) and (a.context == null) == (b.context == null),
        .post_tool_use, .session_start => (a.context == null) == (b.context == null),
        .stop => (a.continue_reason == null) == (b.continue_reason == null),
        .notification => true,
    };
}

fn sameMessages(arena: Allocator, a: []const []const u8, b: []const []const u8) !bool {
    if (a.len != b.len) return false;
    const left = try arena.dupe([]const u8, a);
    const right = try arena.dupe([]const u8, b);
    std.mem.sort([]const u8, left, {}, lessThanString);
    std.mem.sort([]const u8, right, {}, lessThanString);
    for (left, right) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn messagesEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn optTextEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

fn outcomeEql(comptime tag: types.Tag, a: Outcome(tag), b: Outcome(tag)) bool {
    return switch (tag) {
        .pre_tool_use => denialEql(a.deny, b.deny) and a.allow == b.allow and messagesEql(a.messages, b.messages),
        .user_prompt_submit => denialEql(a.deny, b.deny) and optTextEql(a.context, b.context) and messagesEql(a.messages, b.messages),
        .post_tool_use, .session_start => optTextEql(a.context, b.context) and messagesEql(a.messages, b.messages),
        .stop => optTextEql(a.continue_reason, b.continue_reason) and messagesEql(a.messages, b.messages),
        .notification => messagesEql(a.messages, b.messages),
    };
}

fn denialEql(a: ?Denial, b: ?Denial) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    if (std.meta.activeTag(a.?) != std.meta.activeTag(b.?)) return false;
    return switch (a.?) {
        .denied => |left| std.mem.eql(u8, left.hook, b.?.denied.hook) and std.mem.eql(u8, left.reason, b.?.denied.reason),
        .broken => |left| std.mem.eql(u8, left.hook, b.?.broken.hook) and causeEql(left.cause, b.?.broken.cause),
        .changed => |left| std.mem.eql(u8, left.hook, b.?.changed.hook),
    };
}

fn causeEql(a: answer.Cause, b: answer.Cause) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .exit_code => |info| info.code == b.exit_code.code and
            std.mem.eql(u8, info.stderr_first_line, b.exit_code.stderr_first_line),
        .signal => |value| value == b.signal,
        .timeout => |value| value == b.timeout,
        .not_one_object, .empty_answer, .no_reason, .not_utf8, .too_large => true,
        .unknown_key => |key| std.mem.eql(u8, key, b.unknown_key),
        .missing_decision => true,
        .not_text => |key| std.mem.eql(u8, key, b.not_text),
        .duplicate_key => |key| std.mem.eql(u8, key, b.duplicate_key),
        .wrong_decision => |value| std.mem.eql(u8, value, b.wrong_decision),
        .missing_program => |path| std.mem.eql(u8, path, b.missing_program),
        .not_executable => |path| std.mem.eql(u8, path, b.not_executable),
        .not_a_program => |path| std.mem.eql(u8, path, b.not_a_program),
        .missing_interpreter => |path| std.mem.eql(u8, path, b.missing_interpreter),
        .other => |name| std.mem.eql(u8, name, b.other),
    };
}
