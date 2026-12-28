//! Merges every answer of one hook run into the outcome of its event.

const std = @import("std");
const answer = @import("answer.zig");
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
/// freed.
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

/// Merges the answers of one run, in hook order, into the outcome for `tag`.
/// One deny or blocking broken hook or changed hook makes the outcome deny on
/// PreToolUse and UserPromptSubmit; allow wins only when nothing denies;
/// broken hooks continue when `if_broken` is `.continue`; context is joined
/// and cut to limits.max_text_chars; cut notices and continued-without-it
/// messages go in `messages`. `answers` and every hook it points to are
/// borrowed for the call. Every slice in the returned outcome is allocated in
/// `arena`; the caller frees them by freeing `arena`. Implementation in slice
/// 5.
pub fn merge(
    arena: Allocator,
    comptime tag: types.Tag,
    answers: []const Answered,
) Allocator.Error!Outcome(tag) {
    _ = arena;
    _ = answers;
    @panic("built in slice 5");
}
