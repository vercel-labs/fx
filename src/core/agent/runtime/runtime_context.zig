//! The runtime context is what a host adds to every request ahead of the
//! history (`append_runtime_context`): the turn context with its date and git
//! branch, the permission mode and the other runtime notes. A session sends
//! one copy of it, unchanged, on every request, resumed ones included, so the
//! cached history stays intact. The turn that captures the copy saves it
//! with its execution memory. When the current runtime context differs from
//! what the model last saw, an update note with the whole current context
//! joins the conversation at the step boundary where fx noticed it: on that
//! turn's user message, or on the tool result of the step that changed it
//! (D94, `tests/tla/prompt_context/PromptCache.tla` "outside" and "switch").

const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_context_encoding = @import("../../shared/model_context_encoding.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// Opens an update note. Tool output cannot open one: the request escapes
/// the tag there (`model_context_encoding.writeCarriedEscaped`).
pub const update_open_tag = "<" ++ model_context_encoding.context_update_tag ++ ">";
const update_close_tag = "</" ++ model_context_encoding.context_update_tag ++ ">";
const update_preface =
    "The runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n";

pub const State = struct {
    /// Sent ahead of the history on every request of the turn; null until
    /// the first step captures it, when no retained turn saved one.
    frozen: ?[]const ChatMessage,
    /// The texts this turn captured, which every save of the turn records;
    /// null when an earlier turn's copy applies or there is nothing to save.
    captured: ?[][]u8 = null,
    /// The newest update note the conversation holds, or null when the model
    /// has seen only `frozen`.
    known_update: ?[]const u8,

    /// Restores the copy the newest retained turn saved, with the newest
    /// update after it. A compaction summary ends the search: the turns before
    /// it are not sent. `checkpoint` is this turn's own earlier attempt, when
    /// it is being recovered. Without a saved copy, the first `refresh`
    /// captures one. Everything the result holds is allocated in `arena`.
    pub fn init(
        arena: Allocator,
        history: []const types.HistoryTurn,
        checkpoint: ?types.ExecutionMemory,
    ) Allocator.Error!State {
        var known_update: ?[]const u8 = null;
        if (checkpoint) |execution| {
            known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                // This turn captured it before it was interrupted, so its
                // saves keep it.
                const captured = try types.dupeRuntimeContext(arena, texts);
                return .{ .frozen = try messagesFrom(arena, captured), .captured = captured, .known_update = known_update };
            }
        }
        const context_start = compactor.contextStart(history);
        var index = history.len;
        while (index > 0) {
            index -= 1;
            const execution = switch (history[index]) {
                // A provider's compaction block keeps the copy the turns after
                // it were sent with, so nothing before them changes; fx's own
                // summary keeps the new copy the turn that wrote it started,
                // or none, and then the next turn starts one. A note beside
                // the summary where the context starts changes nothing.
                .compacted_summary => |entry| {
                    if (index != context_start) continue;
                    const saved = try compactor.savedRuntimeContext(arena, entry.summary);
                    if (saved.len == 0) break;
                    return .{ .frozen = try messagesFrom(arena, saved), .known_update = known_update };
                },
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            if (known_update == null) known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                return .{ .frozen = try messagesFrom(arena, texts), .known_update = known_update };
            }
        }
        return .{ .frozen = null, .known_update = known_update };
    }

    /// The runtime context to send ahead of the history. Valid after the
    /// first `refresh`.
    pub fn messages(self: State) []const ChatMessage {
        return self.frozen orelse &.{};
    }

    /// Captures `current` on the turn's first step when no retained turn
    /// saved a copy, then compares it with what the model last saw. Returns
    /// the update note to add at this boundary, allocated in `arena` for the
    /// rest of the turn, or null when the model already has the current
    /// context. The comparison uses `scratch`.
    pub fn refresh(self: *State, arena: Allocator, scratch: Allocator, current: []const ChatMessage) Allocator.Error!?[]const u8 {
        if (self.frozen == null) {
            const texts = try scratch.alloc([]const u8, current.len);
            defer scratch.free(texts);
            for (current, texts) |message, *text| text.* = message.content orelse "";
            const captured = try types.dupeRuntimeContext(arena, texts);
            self.frozen = try messagesFrom(arena, captured);
            if (captured.len > 0) self.captured = captured;
        }
        if (self.known_update) |known| {
            if (try matchesUpdate(scratch, current, known)) return null;
        } else if (sameTexts(current, self.frozen.?)) {
            return null;
        }
        const note = try renderUpdate(arena, current);
        self.known_update = note;
        return note;
    }

    /// Sends what later turns will send after fx's own summary, written in
    /// this turn: the copy `init` finds after it, which is a kept turn's own
    /// copy when one holds it, or else the current runtime context the
    /// summary saved (D94, `compactor.Request.summary_runtime_context`). The
    /// turn's own record does not change, so nothing it already saved is
    /// written again. An update the cut removed no longer counts as seen; one
    /// kept after the summary, in a kept turn or in `kept`, the running
    /// turn's messages after the cut, still does. A provider's block keeps
    /// the copy it was sent with, a turn that captured its own copy keeps it,
    /// and a summary that saved none changes nothing. `history` is the
    /// history after the summary, the summary first. Returns null when the
    /// copy stays; otherwise the update note to add at this boundary, as
    /// `refresh` returns it.
    pub fn restartAfterSummary(
        self: *State,
        arena: Allocator,
        scratch: Allocator,
        history: []const types.HistoryTurn,
        kept: []const ChatMessage,
        current: []const ChatMessage,
    ) Allocator.Error!?Restart {
        if (self.captured != null) return null;
        if (history.len == 0) return null;
        const summary = switch (history[0]) {
            .compacted_summary => |entry| entry.summary,
            .assistant, .interrupted => return null,
        };
        if (try compactor.providerBlock(arena, summary)) |block| {
            if (block.runtime_context.len > 0) return null;
        }
        var next = try State.init(arena, history, null);
        if (next.frozen == null) return null;
        if (newestUpdateIn(kept)) |note| next.known_update = note;
        self.* = next;
        return .{ .update = try self.refresh(arena, scratch, current) };
    }
};

const Restart = struct {
    /// The update note to add at the boundary, or null.
    update: ?[]const u8,
};

/// The update note for `current`: every runtime context message, in order.
/// Caller owns the result.
pub fn renderUpdate(alloc: Allocator, current: []const ChatMessage) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderUpdateTo(&out.writer, current) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderUpdateTo(writer: *std.Io.Writer, current: []const ChatMessage) std.Io.Writer.Error!void {
    try writer.writeAll(update_open_tag ++ "\n" ++ update_preface);
    for (current) |message| {
        try writer.writeByte('\n');
        try writer.writeAll(message.content orelse "");
        try writer.writeByte('\n');
    }
    try writer.writeAll(update_close_tag);
}

fn matchesUpdate(scratch: Allocator, current: []const ChatMessage, known: []const u8) Allocator.Error!bool {
    const rendered = try renderUpdate(scratch, current);
    defer scratch.free(rendered);
    return std.mem.eql(u8, rendered, known);
}

fn sameTexts(current: []const ChatMessage, frozen: []const ChatMessage) bool {
    if (current.len != frozen.len) return false;
    for (current, frozen) |a, b| {
        if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    }
    return true;
}

fn newestUpdate(execution: types.ExecutionMemory) ?[]const u8 {
    var index = execution.context_notes.len;
    while (index > 0) {
        index -= 1;
        const text = execution.context_notes[index].text;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

/// The newest update note among `messages`, the running turn's messages a
/// compaction kept.
fn newestUpdateIn(messages: []const ChatMessage) ?[]const u8 {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (!messages[index].context_note) continue;
        const text = messages[index].content orelse continue;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

fn messagesFrom(arena: Allocator, texts: []const []const u8) Allocator.Error![]ChatMessage {
    const messages = try arena.alloc(ChatMessage, texts.len);
    for (texts, messages) |text, *message| message.* = .{ .role = .system, .content = text };
    return messages;
}

fn systemMessages(comptime texts: []const []const u8) [texts.len]ChatMessage {
    var messages: [texts.len]ChatMessage = undefined;
    for (texts, &messages) |text, *message| message.* = .{ .role = .system, .content = text };
    return messages;
}

fn assistantTurn(execution: types.ExecutionMemory) types.HistoryTurn {
    return .{ .assistant = .{
        .user = .{ .text = @constCast("question") },
        .assistant = @constCast("answer"),
        .execution = execution,
    } };
}

test "a session without a saved runtime context captures the current one and sends it as it is" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const current = systemMessages(&.{ "<fx-turn-context>\ngit_branch: main\n</fx-turn-context>", "Runtime context: permission mode is ask." });

    var state = try State.init(arena, &.{}, null);
    try std.testing.expect(state.frozen == null);
    try std.testing.expect(try state.refresh(arena, arena, &current) == null);
    try std.testing.expectEqual(@as(usize, 2), state.captured.?.len);
    try std.testing.expectEqual(@as(usize, 2), state.messages().len);
    for (current, state.messages()) |want, got| {
        try std.testing.expectEqual(types.ChatRole.system, got.role);
        try std.testing.expectEqualStrings(want.content.?, got.content.?);
    }
    try std.testing.expect(try state.refresh(arena, arena, &current) == null);
}

test "a later turn sends the saved runtime context and notes a change once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{ @constCast("<fx-turn-context>\ngit_branch: main\n</fx-turn-context>"), @constCast("Runtime context: permission mode is ask.") };
    const history = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    const current = systemMessages(&.{ "<fx-turn-context>\ngit_branch: feature\n</fx-turn-context>", "Runtime context: permission mode is ask." });

    var state = try State.init(arena, &history, null);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);

    const note = (try state.refresh(arena, arena, &current)).?;
    try std.testing.expectEqualStrings(
        "<fx-context-update>\nThe runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n" ++
            "\n<fx-turn-context>\ngit_branch: feature\n</fx-turn-context>\n\nRuntime context: permission mode is ask.\n</fx-context-update>",
        note,
    );
    try std.testing.expect(try state.refresh(arena, arena, &current) == null);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);
}

test "the newest saved update counts as seen, and a change back to the saved copy is noted" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    const ask = systemMessages(&.{"Runtime context: permission mode is ask."});
    const update = try renderUpdate(arena, &auto);
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast("<scoped-rules from=\"sub/AGENTS.md\" scope=\"sub\">\nrule\n</scoped-rules>"), .after_tool_step_count = 0 },
        .{ .text = update, .after_tool_step_count = 1 },
    };
    const history = [_]types.HistoryTurn{
        assistantTurn(.{ .runtime_context = &saved }),
        assistantTurn(.{ .context_notes = &notes }),
    };

    var state = try State.init(arena, &history, null);
    try std.testing.expect(try state.refresh(arena, arena, &auto) == null);
    const back = (try state.refresh(arena, arena, &ask)).?;
    try std.testing.expect(std.mem.endsWith(u8, back, "\nRuntime context: permission mode is ask.\n</fx-context-update>"));
}

test "a compaction summary ends the search, and an update kept after it still counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    const full = systemMessages(&.{"Runtime context: permission mode is full access."});
    var notes = [_]types.PersistedContextNote{.{ .text = try renderUpdate(arena, &auto), .after_tool_step_count = 0 }};
    const history = [_]types.HistoryTurn{
        assistantTurn(.{ .runtime_context = &saved }),
        .{ .compacted_summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 } },
        assistantTurn(.{ .context_notes = &notes }),
    };

    var state = try State.init(arena, &history, null);
    try std.testing.expect(state.frozen == null);
    // The kept update says auto after the new copy in the request, so the
    // model hears the current mode once more.
    const note = (try state.refresh(arena, arena, &full)).?;
    try std.testing.expectEqualStrings(full[0].content.?, state.captured.?[0]);
    try std.testing.expectEqualStrings(full[0].content.?, state.messages()[0].content.?);
    try std.testing.expect(std.mem.endsWith(u8, note, "\nRuntime context: permission mode is full access.\n</fx-context-update>"));
}

test "a recovered turn keeps the runtime context its first attempt captured" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var older = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    var attempt = [_][]u8{@constCast("Runtime context: permission mode is auto.")};
    const history = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &older })};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});

    var state = try State.init(arena, &history, .{ .runtime_context = &attempt });
    try std.testing.expectEqualStrings(attempt[0], state.captured.?[0]);
    try std.testing.expect(try state.refresh(arena, arena, &auto) == null);
}

test "an empty runtime context is sent as nothing and not saved" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try State.init(arena, &.{}, null);
    try std.testing.expect(try state.refresh(arena, arena, &.{}) == null);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqual(@as(usize, 0), state.messages().len);
}

test "when only the model changes between two turns, refresh keeps frozen text and produces one update" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{
        @constCast("<fx-turn-context>\ndate_utc: 2026-11-27\nmodel: openai/gpt-5.4\n</fx-turn-context>"),
        @constCast("Runtime context: permission mode is ask."),
    };
    const history = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    const next = systemMessages(&.{
        "<fx-turn-context>\ndate_utc: 2026-11-27\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>",
        "Runtime context: permission mode is ask.",
    });

    var state = try State.init(arena, &history, null);
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);

    const note = (try state.refresh(arena, arena, &next)).?;
    try std.testing.expectEqualStrings(
        "<fx-context-update>\nThe runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n" ++
            "\n<fx-turn-context>\ndate_utc: 2026-11-27\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>\n\nRuntime context: permission mode is ask.\n</fx-context-update>",
        note,
    );
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);
    try std.testing.expect(try state.refresh(arena, arena, &next) == null);
}

test "a pre-change saved turn without a model line emits one update on first resume and none on the next" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{
        @constCast("<fx-turn-context>\ndate_utc: 2026-11-27\n</fx-turn-context>"),
        @constCast("Runtime context: permission mode is ask."),
    };
    const history = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    const current = systemMessages(&.{
        "<fx-turn-context>\ndate_utc: 2026-11-27\nmodel: openai/gpt-5.4\n</fx-turn-context>",
        "Runtime context: permission mode is ask.",
    });

    var state = try State.init(arena, &history, null);
    const note = (try state.refresh(arena, arena, &current)).?;
    try std.testing.expect(std.mem.find(u8, note, "model: openai/gpt-5.4\n") != null);
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);
    try std.testing.expect(try state.refresh(arena, arena, &current) == null);
}

fn summaryTurn(summary: []const u8) types.HistoryTurn {
    return .{ .compacted_summary = .{ .summary = @constCast(summary), .removed_turn_count = 1, .compaction_count = 1 } };
}

const claude_summary = "fx-compactor-v1\n{\"earlier\":\"e\",\"runtime_context\":[\"<fx-turn-context>\\nmodel: anthropic/claude-fable-5.2\\n</fx-turn-context>\"]}";

test "a later turn sends the runtime context fx's own summary saved" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("<fx-turn-context>\nmodel: openai/gpt-6.1-sol\n</fx-turn-context>")};
    const claude = systemMessages(&.{"<fx-turn-context>\nmodel: anthropic/claude-fable-5.2\n</fx-turn-context>"});
    const history = [_]types.HistoryTurn{ assistantTurn(.{ .runtime_context = &saved }), summaryTurn(claude_summary), assistantTurn(.{}) };

    var state = try State.init(arena, &history, null);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(claude[0].content.?, state.messages()[0].content.?);
    try std.testing.expect(try state.refresh(arena, arena, &claude) == null);
    try std.testing.expect(state.captured == null);
}

test "a note beside fx's own summary, as an open that cut a cycle adds, keeps the runtime context the summary saved" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claude = systemMessages(&.{"<fx-turn-context>\nmodel: anthropic/claude-fable-5.2\n</fx-turn-context>"});
    const note = "Older turns of this conversation were not loaded because they are too large. Ask the person if you need them.";
    const history = [_]types.HistoryTurn{ summaryTurn(claude_summary), summaryTurn(note), assistantTurn(.{}) };

    var state = try State.init(arena, &history, null);
    try std.testing.expectEqualStrings(claude[0].content.?, state.messages()[0].content.?);
}

test "fx's own summary in a turn that sent an earlier turn's copy sends the copy it saved and forgets the update it cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("<fx-turn-context>\nmodel: openai/gpt-6.1-sol\n</fx-turn-context>")};
    const claude = systemMessages(&.{"<fx-turn-context>\nmodel: anthropic/claude-fable-5.2\n</fx-turn-context>"});
    const before = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};

    var state = try State.init(arena, &before, null);
    try std.testing.expect((try state.refresh(arena, arena, &claude)) != null);
    try std.testing.expect(state.known_update != null);

    const after = [_]types.HistoryTurn{summaryTurn(claude_summary)};
    const restart = (try state.restartAfterSummary(arena, arena, &after, &.{}, &claude)).?;
    try std.testing.expect(restart.update == null);
    try std.testing.expect(state.known_update == null);
    // The summary holds the copy, so the turn saves none of its own.
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(claude[0].content.?, state.messages()[0].content.?);
    try std.testing.expect(try state.refresh(arena, arena, &claude) == null);
}

test "an update kept after fx's own summary still counts, so a turn that takes the summary's copy notes the current context once more" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    const full = systemMessages(&.{"Runtime context: permission mode is full access."});
    var notes = [_]types.PersistedContextNote{.{ .text = try renderUpdate(arena, &auto), .after_tool_step_count = 0 }};
    const before = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    var state = try State.init(arena, &before, null);
    _ = try state.refresh(arena, arena, &full);

    const summary = "fx-compactor-v1\n{\"runtime_context\":[\"Runtime context: permission mode is full access.\"]}";
    const after = [_]types.HistoryTurn{ summaryTurn(summary), assistantTurn(.{ .context_notes = &notes }) };
    const restart = (try state.restartAfterSummary(arena, arena, &after, &.{}, &full)).?;
    try std.testing.expect(std.mem.endsWith(u8, restart.update.?, "\nRuntime context: permission mode is full access.\n</fx-context-update>"));
    try std.testing.expectEqualStrings(full[0].content.?, state.messages()[0].content.?);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(restart.update.?, state.known_update.?);
}

test "a provider's block, a turn's own copy, and a summary that saved none keep the copy after a compaction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("ctx")};
    const current = systemMessages(&.{"Runtime context: permission mode is auto."});
    const before = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    const block = "fx-compactor-v1\n{\"entries\":[],\"used\":[],\"earlier\":\"\",\"turns\":[],\"provider\":{\"provider\":\"gateway\",\"model\":\"anthropic/claude-fable-5.2\",\"text\":\"sum\",\"parts_json\":\"[]\",\"kept_turns\":3,\"runtime_context\":[\"ctx\"]}}";

    var borrowed = try State.init(arena, &before, null);
    const note = (try borrowed.refresh(arena, arena, &current)).?;
    try std.testing.expect(try borrowed.restartAfterSummary(arena, arena, &.{summaryTurn(block)}, &.{}, &current) == null);
    try std.testing.expectEqualStrings("ctx", borrowed.messages()[0].content.?);
    try std.testing.expectEqualStrings(note, borrowed.known_update.?);
    try std.testing.expect(borrowed.captured == null);

    // A summary written before the copy was saved with it, or by a host
    // that passed none, leaves the turn as it was; the next turn captures.
    try std.testing.expect(try borrowed.restartAfterSummary(arena, arena, &.{summaryTurn("fx-compactor-v1\n{\"earlier\":\"e\"}")}, &.{}, &current) == null);
    try std.testing.expectEqualStrings("ctx", borrowed.messages()[0].content.?);
    try std.testing.expect(borrowed.captured == null);

    var own = try State.init(arena, &.{}, null);
    _ = try own.refresh(arena, arena, &systemMessages(&.{"Runtime context: permission mode is ask."}));
    try std.testing.expect(try own.restartAfterSummary(arena, arena, &.{summaryTurn(claude_summary)}, &.{}, &current) == null);
    try std.testing.expectEqualStrings("Runtime context: permission mode is ask.", own.captured.?[0]);
    try std.testing.expectEqualStrings("Runtime context: permission mode is ask.", own.messages()[0].content.?);
}

test "a turn kept after fx's own summary with its own copy keeps sending it, and the summary's copy goes unused" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Turn K captured A and is kept after the summary; the running turn
    // sent A too and noted the change to B.
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    const kept_turn = assistantTurn(.{ .runtime_context = &saved });
    var state = try State.init(arena, &.{kept_turn}, null);
    try std.testing.expect(state.captured == null);
    _ = (try state.refresh(arena, arena, &auto)).?;

    const summary = "fx-compactor-v1\n{\"runtime_context\":[\"Runtime context: permission mode is auto.\"]}";
    const after = [_]types.HistoryTurn{ summaryTurn(summary), kept_turn };
    const restart = (try state.restartAfterSummary(arena, arena, &after, &.{}, &auto)).?;
    // The requests after the summary and every later turn send A, which
    // the kept turn was sent with; the change to B is noted again, since
    // the cut removed the earlier note.
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);
    try std.testing.expect(std.mem.endsWith(u8, restart.update.?, "\nRuntime context: permission mode is auto.\n</fx-context-update>"));
    var later = try State.init(arena, &after, null);
    try std.testing.expectEqualStrings(saved[0], later.messages()[0].content.?);
    try std.testing.expect((try later.refresh(arena, arena, &auto)) != null);
}

test "an update the running turn kept after fx's own summary is not noted again" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    const kept_turn = assistantTurn(.{ .runtime_context = &saved });
    var state = try State.init(arena, &.{kept_turn}, null);
    const note = (try state.refresh(arena, arena, &auto)).?;

    // The note this step queued comes after the steps the cut summarized,
    // so the request after the summary still sends it.
    const kept = [_]ChatMessage{
        .{ .role = .tool, .content = "result of a kept step" },
        .{ .role = .system, .content = note, .context_note = true },
    };
    const summary = "fx-compactor-v1\n{\"runtime_context\":[\"Runtime context: permission mode is auto.\"]}";
    const after = [_]types.HistoryTurn{ summaryTurn(summary), kept_turn };
    const restart = (try state.restartAfterSummary(arena, arena, &after, &kept, &auto)).?;
    try std.testing.expect(restart.update == null);
    try std.testing.expectEqualStrings(note, state.known_update.?);
    try std.testing.expect(try state.refresh(arena, arena, &auto) == null);
}

test "an empty history after fx's own summary gives no restart and leaves the turn's state as it was" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const auto = systemMessages(&.{"Runtime context: permission mode is auto."});
    var state = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);
    const note = (try state.refresh(arena, arena, &auto)).?;
    const before = state;

    try std.testing.expect(try state.restartAfterSummary(arena, arena, &.{}, &.{}, &auto) == null);
    try std.testing.expectEqual(before.frozen.?.ptr, state.frozen.?.ptr);
    try std.testing.expect(state.captured == null);
    try std.testing.expectEqualStrings(note, state.known_update.?);
    try std.testing.expectEqualStrings(saved[0], state.messages()[0].content.?);
}
