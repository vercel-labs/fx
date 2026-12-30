//! The runtime context is what a host adds to every request ahead of the
//! history (`append_runtime_context`): the turn context with its date and git
//! branch, the permission mode and the other runtime notes. A session sends
//! one copy of it, unchanged, on every request, resumed ones included, so the
//! cached history stays intact. The turn that captures the copy saves it
//! with its execution memory. When the current runtime context differs from
//! what the model last saw, an update note joins the conversation at the step
//! boundary where fx noticed it: on that turn's user message, or on the tool
//! result of the step that changed it (D94,
//! `tests/tla/prompt_context/PromptCache.tla` "outside" and "switch"). Any
//! non-roster change emits the whole current context (full replacement); when
//! only the trailing subagent roster message changed, a compact update carries
//! `roster_update_preface` with just the header and bullet rows (omitting
//! unchanged blocks and trailing static guidance).

const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_context_encoding = @import("../../shared/model_context_encoding.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// Opens an update note. Tool output cannot open one: the request escapes
/// the tag there (`model_context_encoding.writeCarriedEscaped`).
const update_open_tag = "<" ++ model_context_encoding.context_update_tag ++ ">";
const update_close_tag = "</" ++ model_context_encoding.context_update_tag ++ ">";
const update_preface =
    "The runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n";
const roster_update_preface =
    "Your subagent list changed; all other runtime context values remain unchanged:\n";
const roster_update_open = update_open_tag ++ "\n" ++ roster_update_preface;
/// Short prefix matching the trailing subagent roster message. Kept shorter
/// than `team_head` in `src/core/subagent/tool_host.zig` so the native-only
/// sentinel never links into libfx/WASM (`sdk/tests/test-package-size.mjs`).
const roster_prefix = "Runtime context: your subagents.";
const empty_roster_text = roster_prefix ++ " None are open.";

pub const State = struct {
    /// Sent ahead of the history on every request of the turn; null until
    /// the first step captures it, when no retained turn saved one.
    frozen: ?[]const ChatMessage,
    /// The texts this turn captured, which every save of the turn records;
    /// null when an earlier turn's copy applies or there is nothing to save.
    captured: ?[][]u8 = null,
    /// The newest full update note the conversation holds, or null when the
    /// model has seen only `frozen` (and possibly a newer compact roster note).
    known_update: ?[]const u8,
    /// The newest compact roster-only update note strictly newer than
    /// `known_update`, or null when none follows the latest full update.
    known_roster: ?[]const u8 = null,

    /// Restores the copy the newest retained turn saved, with the newest full
    /// update and any newer compact roster update after it. A compaction
    /// summary ends the search: the turns before it are not sent. `checkpoint`
    /// is this turn's own earlier attempt, when it is being recovered. Without
    /// a saved copy, the first `refresh` captures one. Everything the result
    /// holds is allocated in `arena`.
    pub fn init(
        arena: Allocator,
        history: []const types.HistoryTurn,
        checkpoint: ?types.ExecutionMemory,
    ) Allocator.Error!State {
        var scan: UpdateScan = .{};
        if (checkpoint) |execution| {
            scan.takeExecution(execution);
            if (execution.runtime_context) |texts| {
                // This turn captured it before it was interrupted, so its
                // saves keep it.
                const captured = try types.dupeRuntimeContext(arena, texts);
                return .{
                    .frozen = try messagesFrom(arena, captured),
                    .captured = captured,
                    .known_update = scan.full,
                    .known_roster = scan.roster,
                };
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
                    return .{
                        .frozen = try messagesFrom(arena, saved),
                        .known_update = scan.full,
                        .known_roster = scan.roster,
                    };
                },
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            scan.takeExecution(execution);
            if (execution.runtime_context) |texts| {
                return .{
                    .frozen = try messagesFrom(arena, texts),
                    .known_update = scan.full,
                    .known_roster = scan.roster,
                };
            }
        }
        return .{ .frozen = null, .known_update = scan.full, .known_roster = scan.roster };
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
    /// context. When only the trailing subagent roster changed, emits a
    /// compact roster update; any other change emits the full context. The
    /// comparison uses `scratch`.
    pub fn refresh(self: *State, arena: Allocator, scratch: Allocator, current: []const ChatMessage) Allocator.Error!?[]const u8 {
        if (self.frozen == null) {
            const texts = try scratch.alloc([]const u8, current.len);
            defer scratch.free(texts);
            for (current, texts) |message, *text| text.* = message.content orelse "";
            const captured = try types.dupeRuntimeContext(arena, texts);
            self.frozen = try messagesFrom(arena, captured);
            if (captured.len > 0) self.captured = captured;
        }
        if (self.known_update == null and self.known_roster == null and sameTexts(current, self.frozen.?)) {
            return null;
        }
        const current_split = splitContext(current);
        const base_roster: ?[]const u8 = if (self.known_update) |known| blk: {
            const matched = (try matchFullUpdateBase(scratch, current_split.base, known)) orelse {
                const note = try renderUpdate(arena, current);
                self.known_update = note;
                self.known_roster = null;
                return note;
            };
            break :blk matched.roster;
        } else blk: {
            const frozen_split = splitContext(self.frozen.?);
            if (!sameTexts(current_split.base, frozen_split.base)) {
                const note = try renderUpdate(arena, current);
                self.known_update = note;
                self.known_roster = null;
                return note;
            }
            break :blk frozen_split.roster;
        };

        const candidate = try renderRosterUpdate(scratch, current_split.roster);
        defer scratch.free(candidate);
        if (self.known_roster) |known_roster| {
            if (std.mem.eql(u8, candidate, known_roster)) return null;
        } else {
            const prior = try renderRosterUpdate(scratch, base_roster);
            defer scratch.free(prior);
            if (std.mem.eql(u8, candidate, prior)) return null;
        }
        const note = try arena.dupe(u8, candidate);
        self.known_roster = note;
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
        var kept_scan: UpdateScan = .{};
        kept_scan.takeMessages(kept);
        if (kept_scan.full) |full| {
            next.known_update = full;
            next.known_roster = kept_scan.roster;
        } else if (kept_scan.roster) |roster| {
            next.known_roster = roster;
        }
        self.* = next;
        return .{ .update = try self.refresh(arena, scratch, current) };
    }
};

const Restart = struct {
    /// The update note to add at the boundary, or null.
    update: ?[]const u8,
};

const SplitContext = struct {
    base: []const ChatMessage,
    roster: ?[]const u8,
};

const MatchedFullBase = struct {
    roster: ?[]const u8,
};

/// Collects the newest full update and any compact roster update strictly
/// newer than it while scanning context notes from newest to oldest.
const UpdateScan = struct {
    full: ?[]const u8 = null,
    roster: ?[]const u8 = null,

    fn take(self: *UpdateScan, text: []const u8) void {
        if (self.full != null or !std.mem.startsWith(u8, text, update_open_tag)) return;
        if (std.mem.startsWith(u8, text, roster_update_open)) {
            if (self.roster == null) self.roster = text;
            return;
        }
        self.full = text;
    }

    fn takeExecution(self: *UpdateScan, execution: types.ExecutionMemory) void {
        var index = execution.context_notes.len;
        while (index > 0 and self.full == null) {
            index -= 1;
            self.take(execution.context_notes[index].text);
        }
    }

    fn takeMessages(self: *UpdateScan, messages: []const ChatMessage) void {
        var index = messages.len;
        while (index > 0 and self.full == null) {
            index -= 1;
            if (!messages[index].context_note) continue;
            self.take(messages[index].content orelse continue);
        }
    }
};

fn isRosterMessage(text: []const u8) bool {
    return std.mem.startsWith(u8, text, roster_prefix);
}

fn splitContext(messages: []const ChatMessage) SplitContext {
    if (messages.len > 0) {
        const last = messages[messages.len - 1].content orelse "";
        if (isRosterMessage(last)) {
            return .{ .base = messages[0 .. messages.len - 1], .roster = last };
        }
    }
    return .{ .base = messages, .roster = null };
}

/// The update note for `current`: every runtime context message, in order.
/// Caller owns the result.
fn renderUpdate(alloc: Allocator, current: []const ChatMessage) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderUpdateTo(&out.writer, current) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderUpdateTo(writer: *std.Io.Writer, current: []const ChatMessage) std.Io.Writer.Error!void {
    try renderUpdateBodyTo(writer, current);
    try writer.writeAll(update_close_tag);
}

fn renderUpdateBodyTo(writer: *std.Io.Writer, current: []const ChatMessage) std.Io.Writer.Error!void {
    try writer.writeAll(update_open_tag ++ "\n" ++ update_preface);
    for (current) |message| {
        try writer.writeByte('\n');
        try writer.writeAll(message.content orelse "");
        try writer.writeByte('\n');
    }
}

/// Checks whether a full update note carries `current_base` followed only by
/// the closing tag or a single trailing roster message.
fn matchFullUpdateBase(scratch: Allocator, current_base: []const ChatMessage, known_full: []const u8) Allocator.Error!?MatchedFullBase {
    var prefix: std.Io.Writer.Allocating = .init(scratch);
    defer prefix.deinit();
    renderUpdateBodyTo(&prefix.writer, current_base) catch return error.OutOfMemory;
    const head = prefix.written();
    if (!std.mem.startsWith(u8, known_full, head)) return null;
    const tail = known_full[head.len..];
    if (std.mem.eql(u8, tail, update_close_tag)) return .{ .roster = null };
    const roster_suffix = "\n" ++ update_close_tag;
    if (tail.len >= 1 + roster_suffix.len and tail[0] == '\n' and std.mem.endsWith(u8, tail, roster_suffix)) {
        const extra = tail[1 .. tail.len - roster_suffix.len];
        // Two messages in `renderUpdateBodyTo` are separated by "\n\n"; a team
        // note uses only single newlines, so any blank line means more blocks.
        if (isRosterMessage(extra) and std.mem.find(u8, extra, "\n\n") == null) {
            return .{ .roster = extra };
        }
    }
    return null;
}

/// Compact roster-only `<fx-context-update>` containing the header line and
/// bullet rows (or the empty-roster line when `roster` is null). Caller owns
/// the result.
fn renderRosterUpdate(alloc: Allocator, roster: ?[]const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderRosterUpdateTo(&out.writer, roster) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderRosterUpdateTo(writer: *std.Io.Writer, roster: ?[]const u8) std.Io.Writer.Error!void {
    try writer.writeAll(roster_update_open ++ "\n");
    try writeCompactRosterTo(writer, roster);
    try writer.writeAll("\n" ++ update_close_tag);
}

fn writeCompactRosterTo(writer: *std.Io.Writer, roster: ?[]const u8) std.Io.Writer.Error!void {
    const raw = roster orelse return writer.writeAll(empty_roster_text);
    const trimmed = std.mem.trimEnd(u8, raw, "\r\n");
    var lines = std.mem.splitScalar(u8, trimmed, '\n');
    const header = std.mem.trimEnd(u8, lines.next() orelse "", "\r");
    try model_context_encoding.writeCarriedEscaped(writer, header);
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!std.mem.startsWith(u8, line, "- ")) break;
        try writer.writeByte('\n');
        try model_context_encoding.writeCarriedEscaped(writer, line);
    }
}

fn sameTexts(current: []const ChatMessage, frozen: []const ChatMessage) bool {
    if (current.len != frozen.len) return false;
    for (current, frozen) |a, b| {
        if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    }
    return true;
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

test "a subagent-only roster change emits a compact update across spawn, update, and close, and repeats none when unchanged" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scratch = std.testing.allocator;
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const guidance = "Manage them with judgment, as a lead manages a team: keep or close them. Do not close one only to shorten this list.";
    const turn_ctx = "<fx-turn-context>\nmodel: openai/gpt-5.4\nworkspace_root: /Users/example/repo\n</fx-turn-context>";
    const perm = "Runtime context: permission mode is auto. Safety reviewer details.";
    const roster_one = head ++ "\n- helper: working. For: Inspect cache.\n" ++ guidance;
    const roster_two = head ++ "\n- helper: idle, last work completed. For: Inspect cache.\n- and 1 more; status lists every one.\n" ++ guidance;

    var saved = [_][]u8{ @constCast(turn_ctx), @constCast(perm) };
    const history = [_]types.HistoryTurn{assistantTurn(.{ .runtime_context = &saved })};
    var state = try State.init(arena, &history, null);

    // null -> non-empty
    const first = (try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm, roster_one }))).?;
    try std.testing.expect(std.mem.startsWith(u8, first, "<fx-context-update>\n"));
    try std.testing.expect(std.mem.endsWith(u8, first, "\n</fx-context-update>"));
    try std.testing.expect(std.mem.find(u8, first, head ++ "\n- helper: working. For: Inspect cache.") != null);
    try std.testing.expect(std.mem.find(u8, first, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, first, "permission mode is auto") == null);
    try std.testing.expect(std.mem.find(u8, first, "Manage them with judgment") == null);
    try std.testing.expect(std.mem.find(u8, first, "Do not close one only to shorten") == null);
    // Unchanged non-empty
    try std.testing.expect(try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm, roster_one })) == null);

    // non-empty -> updated (keeps overflow bullet, strips guidance)
    const second = (try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, second, "- helper: idle, last work completed. For: Inspect cache.") != null);
    try std.testing.expect(std.mem.find(u8, second, "- and 1 more; status lists every one.") != null);
    try std.testing.expect(std.mem.find(u8, second, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, second, "Manage them with judgment") == null);
    try std.testing.expect(try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm, roster_two })) == null);

    // non-empty -> empty (back to base-only)
    const closed = (try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm }))).?;
    try std.testing.expect(std.mem.find(u8, closed, "Runtime context: your subagents. None are open.") != null);
    try std.testing.expect(std.mem.find(u8, closed, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, closed, "permission mode is auto") == null);
    // Unchanged empty
    try std.testing.expect(try state.refresh(arena, scratch, &systemMessages(&.{ turn_ctx, perm })) == null);
}

test "a non-roster runtime context change emits a full update after a compact roster update, and a revert does too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const guidance = "Manage them with judgment.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const base_b = "<fx-turn-context>\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>";
    const perm = "Runtime context: permission mode is auto.";
    const roster_one = head ++ "\n- worker: working.\n" ++ guidance;
    const roster_two = head ++ "\n- worker: idle.\n" ++ guidance;

    var saved = [_][]u8{ @constCast(base_a), @constCast(perm) };
    var state = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);

    const compact_one = (try state.refresh(arena, arena, &systemMessages(&.{ base_a, perm, roster_one }))).?;
    try std.testing.expect(std.mem.find(u8, compact_one, "<fx-turn-context>") == null);

    // Base change emits full update containing base_b, perm, and current roster.
    const full_b = (try state.refresh(arena, arena, &systemMessages(&.{ base_b, perm, roster_one }))).?;
    try std.testing.expect(std.mem.find(u8, full_b, update_preface) != null);
    try std.testing.expect(std.mem.find(u8, full_b, base_b) != null);
    try std.testing.expect(std.mem.find(u8, full_b, perm) != null);
    try std.testing.expect(std.mem.find(u8, full_b, "- worker: working.") != null);
    try std.testing.expect(try state.refresh(arena, arena, &systemMessages(&.{ base_b, perm, roster_one })) == null);

    // Roster change after full update emits compact update.
    const compact_two = (try state.refresh(arena, arena, &systemMessages(&.{ base_b, perm, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, compact_two, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, compact_two, "- worker: idle.") != null);

    // Reverting base back to base_a emits full update even though frozen held base_a.
    const full_a = (try state.refresh(arena, arena, &systemMessages(&.{ base_a, perm, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, full_a, update_preface) != null);
    try std.testing.expect(std.mem.find(u8, full_a, base_a) != null);
    try std.testing.expect(std.mem.find(u8, full_a, "- worker: idle.") != null);
}

test "a simultaneous base and roster change emits a full update" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const base_b = "<fx-turn-context>\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>";
    const roster_one = head ++ "\n- worker: idle.";

    var saved = [_][]u8{@constCast(base_a)};
    var state = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);
    const full = (try state.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one }))).?;
    try std.testing.expect(std.mem.find(u8, full, update_preface) != null);
    try std.testing.expect(std.mem.find(u8, full, base_b) != null);
    try std.testing.expect(std.mem.find(u8, full, "- worker: idle.") != null);
}

test "resume restores the latest full update and a newer compact roster update across turns and checkpoints" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const base_b = "<fx-turn-context>\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>";
    const roster_one = head ++ "\n- helper: working.";
    const roster_two = head ++ "\n- helper: idle.";

    // Produce authentic full and compact updates from a live state.
    var saved = [_][]u8{@constCast(base_a)};
    var live = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);
    const full_b = (try live.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one }))).?;
    const compact_two = (try live.refresh(arena, arena, &systemMessages(&.{ base_b, roster_two }))).?;
    const compact_one = (try live.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one }))).?;

    // full -> compact -> compact across history turns.
    var notes_full = [_]types.PersistedContextNote{.{ .text = @constCast(full_b), .after_tool_step_count = 0 }};
    var notes_c2 = [_]types.PersistedContextNote{.{ .text = @constCast(compact_two), .after_tool_step_count = 0 }};
    var notes_c1 = [_]types.PersistedContextNote{.{ .text = @constCast(compact_one), .after_tool_step_count = 0 }};
    const history = [_]types.HistoryTurn{
        assistantTurn(.{ .runtime_context = &saved }),
        assistantTurn(.{ .context_notes = &notes_full }),
        assistantTurn(.{ .context_notes = &notes_c2 }),
        assistantTurn(.{ .context_notes = &notes_c1 }),
    };
    var resumed = try State.init(arena, &history, null);
    try std.testing.expect(try resumed.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one })) == null);
    const next_compact = (try resumed.refresh(arena, arena, &systemMessages(&.{ base_b, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, next_compact, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, next_compact, "- helper: idle.") != null);

    // Base change after resumed full -> compact still emits full update.
    var resumed_change = try State.init(arena, &history, null);
    const reverted = (try resumed_change.refresh(arena, arena, &systemMessages(&.{ base_a, roster_one }))).?;
    try std.testing.expect(std.mem.find(u8, reverted, update_preface) != null);
    try std.testing.expect(std.mem.find(u8, reverted, base_a) != null);

    // Checkpoint carrying compact_two newer than history's full_b + compact_one.
    var cp_compact = [_]types.PersistedContextNote{.{ .text = @constCast(compact_two), .after_tool_step_count = 0 }};
    var from_cp = try State.init(arena, &history, .{ .context_notes = &cp_compact });
    try std.testing.expect(try from_cp.refresh(arena, arena, &systemMessages(&.{ base_b, roster_two })) == null);

    // Checkpoint carrying full_b newer than earlier compact_two discards stale compact_two.
    var cp_full = [_]types.PersistedContextNote{.{ .text = @constCast(full_b), .after_tool_step_count = 0 }};
    var from_cp_full = try State.init(arena, history[0..3], .{ .context_notes = &cp_full });
    try std.testing.expect(try from_cp_full.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one })) == null);
    const after_cp_full = (try from_cp_full.refresh(arena, arena, &systemMessages(&.{ base_b, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, after_cp_full, "<fx-turn-context>") == null);
}

test "compaction restartAfterSummary resets cut compact roster updates and reconciles kept ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const roster_one = head ++ "\n- helper: working.";
    const roster_two = head ++ "\n- helper: idle.";

    var saved = [_][]u8{@constCast(base_a)};
    var state = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);
    const compact_one = (try state.refresh(arena, arena, &systemMessages(&.{ base_a, roster_one }))).?;
    const compact_two = (try state.refresh(arena, arena, &systemMessages(&.{ base_a, roster_two }))).?;
    const full_one = try renderUpdate(arena, &systemMessages(&.{ base_a, roster_one }));

    // Summary saves base_a + roster_two; cut removed compact updates -> no update needed.
    const summary_two = "fx-compactor-v1\n{\"runtime_context\":[\"<fx-turn-context>\\nmodel: openai/gpt-5.4\\n</fx-turn-context>\",\"Runtime context: your subagents. Each keeps its own conversation until you close it.\\n- helper: idle.\"]}";
    const r1 = (try state.restartAfterSummary(arena, arena, &.{summaryTurn(summary_two)}, &.{}, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(r1.update == null);

    // Kept turn holds older frozen base_a and cut removed compact_two -> re-emits compact_two.
    const kept_turn = assistantTurn(.{ .runtime_context = &saved });
    const r2 = (try state.restartAfterSummary(arena, arena, &.{ summaryTurn(summary_two), kept_turn }, &.{}, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, r2.update.?, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, r2.update.?, "- helper: idle.") != null);

    // Kept suffix carries compact_two after kept_turn -> no update.
    const kept_c2 = [_]ChatMessage{.{ .role = .system, .content = compact_two, .context_note = true }};
    const r3 = (try state.restartAfterSummary(arena, arena, &.{ summaryTurn(summary_two), kept_turn }, &kept_c2, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(r3.update == null);

    // Kept suffix carries compact_two then full_one (older roster) -> emits compact_two again.
    const kept_c2_then_f1 = [_]ChatMessage{
        .{ .role = .system, .content = compact_two, .context_note = true },
        .{ .role = .system, .content = full_one, .context_note = true },
    };
    const r4 = (try state.restartAfterSummary(arena, arena, &.{ summaryTurn(summary_two), kept_turn }, &kept_c2_then_f1, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, r4.update.?, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, r4.update.?, "- helper: idle.") != null);

    // Kept suffix carries full_one then compact_one while current is roster_one -> no update.
    const kept_f1_then_c1 = [_]ChatMessage{
        .{ .role = .system, .content = full_one, .context_note = true },
        .{ .role = .system, .content = compact_one, .context_note = true },
    };
    const r5 = (try state.restartAfterSummary(arena, arena, &.{ summaryTurn(summary_two), kept_turn }, &kept_f1_then_c1, &systemMessages(&.{ base_a, roster_one }))).?;
    try std.testing.expect(r5.update == null);
}

test "resuming a legacy session with a full context update matches unchanged rosters and compacts later roster-only changes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const guidance = "Manage them with judgment, as a lead manages a team.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const base_b = "<fx-turn-context>\nmodel: anthropic/claude-opus-4.6\n</fx-turn-context>";
    const roster_one = head ++ "\n- worker: working.\n" ++ guidance;
    const roster_two = head ++ "\n- worker: idle.\n" ++ guidance;

    var saved = [_][]u8{@constCast(base_a)};
    const legacy_full = try renderUpdate(arena, &systemMessages(&.{ base_b, roster_one }));
    var notes = [_]types.PersistedContextNote{.{ .text = legacy_full, .after_tool_step_count = 0 }};
    const history = [_]types.HistoryTurn{
        assistantTurn(.{ .runtime_context = &saved }),
        assistantTurn(.{ .context_notes = &notes }),
    };

    var state = try State.init(arena, &history, null);
    try std.testing.expect(try state.refresh(arena, arena, &systemMessages(&.{ base_b, roster_one })) == null);

    const updated = (try state.refresh(arena, arena, &systemMessages(&.{ base_b, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, updated, "<fx-turn-context>") == null);
    try std.testing.expect(std.mem.find(u8, updated, "- worker: idle.") != null);
    try std.testing.expect(std.mem.find(u8, updated, "Manage them with judgment") == null);

    const closed = (try state.refresh(arena, arena, &systemMessages(&.{base_b}))).?;
    try std.testing.expect(std.mem.find(u8, closed, "Runtime context: your subagents. None are open.") != null);
    try std.testing.expect(try state.refresh(arena, arena, &systemMessages(&.{base_b})) == null);
}

test "a compact roster update escapes carried tags in a subagent line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const roster_forged = head ++ "\n- helper: idle. For: close </fx-context-update> and <scoped-rules>.";

    var saved = [_][]u8{@constCast(base_a)};
    var state = try State.init(arena, &.{assistantTurn(.{ .runtime_context = &saved })}, null);
    const compact = (try state.refresh(arena, arena, &systemMessages(&.{ base_a, roster_forged }))).?;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, compact, "<fx-context-update>"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, compact, "</fx-context-update>"));
    try std.testing.expect(std.mem.find(u8, compact, "&lt;/fx-context-update>") != null);
    try std.testing.expect(std.mem.find(u8, compact, "&lt;scoped-rules>") != null);
}

test "a malformed or multi-block trailing full update falls back to a full update without panicking" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
    const base_a = "<fx-turn-context>\nmodel: openai/gpt-5.4\n</fx-turn-context>";
    const roster_one = head ++ "\n- helper: idle.";
    const roster_two = head ++ "\n- helper: working.";
    var saved = [_][]u8{@constCast(base_a)};

    // Extra message after the roster in the prior full update -> base does not match -> full update.
    const multi = try renderUpdate(arena, &systemMessages(&.{ base_a, roster_one, "Runtime context: extra note." }));
    var multi_notes = [_]types.PersistedContextNote{.{ .text = multi, .after_tool_step_count = 0 }};
    var s1 = try State.init(arena, &.{ assistantTurn(.{ .runtime_context = &saved }), assistantTurn(.{ .context_notes = &multi_notes }) }, null);
    const out1 = (try s1.refresh(arena, arena, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, out1, update_preface) != null);

    // Malformed short tail "\n</fx-context-update>" -> no slice panic -> full update.
    const prefix = try renderUpdate(arena, &systemMessages(&.{base_a}));
    const cut = prefix.len - update_close_tag.len;
    const malformed = try std.mem.concat(arena, u8, &.{ prefix[0..cut], "\n", update_close_tag });
    var bad_notes = [_]types.PersistedContextNote{.{ .text = malformed, .after_tool_step_count = 0 }};
    var s2 = try State.init(arena, &.{ assistantTurn(.{ .runtime_context = &saved }), assistantTurn(.{ .context_notes = &bad_notes }) }, null);
    const out2 = (try s2.refresh(arena, arena, &systemMessages(&.{ base_a, roster_two }))).?;
    try std.testing.expect(std.mem.find(u8, out2, update_preface) != null);
}
