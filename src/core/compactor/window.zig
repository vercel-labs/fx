//! Which part of the conversation fx-compactor compacts. The newest turns
//! stay unchanged within a share of the room the request aims for right
//! after compaction; everything older is compacted. The compacted part keeps
//! every user message and final reply, so a long session may need more than
//! that room.

const std = @import("std");
const settings = @import("../config/auto_compact_percent.zig");
const history_range = @import("../shared/history_range.zig");
const checkpoint = @import("checkpoint.zig");
const token_estimate = @import("../shared/token_estimate.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const trace = @import("trace.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;
const HistoryTurn = types.HistoryTurn;

/// Right after compaction the whole request aims for at most this share of
/// the usable input, and at most half of the compaction point.
const after_percent: usize = 20;
/// Of the room the compacted conversation gets, the newest turns kept
/// unchanged may use this share.
const kept_percent: usize = 40;
const max_kept_turns: usize = 4;

/// How large the conversation is and may be, in estimated tokens.
pub const Size = struct {
    /// Where automatic compaction starts, when the model's size is known.
    compact_at_tokens: ?usize,
    /// The model's usable input, when known.
    usable_tokens: ?usize,
    /// The request that needs the room, when there is one.
    request_tokens: ?usize = null,
    /// What compaction cannot shrink: the request's instructions and tool
    /// definitions, measured like the request. When unknown, half of the
    /// room after compaction is set aside for it.
    fixed_tokens: ?usize = null,
    /// How far fx's token estimate ran from the provider's count on a recent
    /// request. The compactor measures text with that estimate, so its room
    /// is scaled by the same ratio.
    correction: ?Correction = null,
    /// The provider rejected that request as too large, so the estimate was
    /// wrong and the room after compaction is bounded by the request instead.
    overflow: bool = false,

    /// The provider counted `measured` tokens for a request estimated at
    /// `estimated`.
    pub const Correction = struct { estimated: usize, measured: usize };

    /// `tokens` as the provider counts them, in fx's estimate.
    fn estimate(self: Size, tokens: usize) usize {
        const correction = self.correction orelse return tokens;
        if (correction.estimated == 0 or correction.measured == 0 or tokens == std.math.maxInt(usize)) return tokens;
        return std.math.cast(usize, @as(u128, tokens) * correction.estimated / correction.measured) orelse std.math.maxInt(usize);
    }

    /// The sizes for a model, compacting automatically at `percent` of its
    /// usable input.
    pub fn of(capabilities: model_capabilities.Capabilities, percent: u8) Size {
        return .{
            .compact_at_tokens = compactAtTokens(capabilities, percent),
            .usable_tokens = usableInputTokens(capabilities),
        };
    }

    /// Estimated tokens one summary request may use: the model's usable
    /// input. After the provider rejected a request as too large, estimates
    /// ran low, so a summary request stays well below the rejected one.
    pub fn summaryRequestTokens(self: Size) usize {
        var room = self.usable_tokens orelse std.math.maxInt(usize);
        if (self.overflow) if (self.request_tokens) |rejected| {
            room = @min(room, rejected / 4 * 3);
        };
        return self.estimate(room);
    }

    /// Estimated tokens a notes request may use when sent right after the
    /// conversation of `request_tokens`. Null when either size is unknown,
    /// nothing is left, or the provider rejected that conversation as too
    /// large.
    pub fn roomAfterConversation(self: Size) ?usize {
        const usable = self.usable_tokens orelse return null;
        const conversation = self.request_tokens orelse return null;
        if (self.overflow or conversation >= usable) return null;
        return self.estimate(usable - conversation);
    }

    /// Estimated tokens the whole request may use right after compaction.
    pub fn afterTokens(self: Size) usize {
        const point = self.compact_at_tokens orelse self.request_tokens orelse return std.math.maxInt(usize);
        var after = point / 2;
        if (self.usable_tokens) |usable| after = @min(after, percentOf(usable, after_percent));
        if (self.overflow) if (self.request_tokens) |rejected| {
            after = @min(after, percentOf(rejected, after_percent));
        };
        return after;
    }

    /// Estimated tokens the compacted conversation may use: the room after
    /// compaction less the fixed part. Never below a quarter of that room,
    /// so compaction still keeps something when the fixed part alone fills
    /// it.
    fn conversationTokens(self: Size) usize {
        const after = self.afterTokens();
        if (after == std.math.maxInt(usize)) return after;
        const fixed = self.fixed_tokens orelse after / 2;
        return self.estimate(@max(after -| fixed, after / 4));
    }

    /// Estimated tokens the compacted text may use so compaction still frees
    /// at least half the room: half the compaction point less the fixed part
    /// and `kept_used`, the turns kept unchanged. Past it, the conversation
    /// would compact again right away and soon not fit at all.
    pub fn compactedTokens(self: Size, kept_used: usize) usize {
        const point = self.compact_at_tokens orelse self.request_tokens orelse return std.math.maxInt(usize);
        var most = point / 2;
        if (self.overflow) if (self.request_tokens) |rejected| {
            most = @min(most, rejected / 2);
        };
        const fixed = self.fixed_tokens orelse most / 4;
        return self.estimate(@max(most -| fixed, most / 4)) -| kept_used;
    }

    /// The request has reached the automatic compaction point: its
    /// conversation, the part compaction can shrink, fills the set share of
    /// the room the fixed part leaves, which is `compact_at_tokens`' share of
    /// the usable input. Measuring the whole request against it would compact
    /// at every turn once the instructions and tools fill most of the room.
    /// Without a measured fixed part, the whole request counts.
    pub fn due(self: Size) bool {
        const at = self.compact_at_tokens orelse return false;
        const request = self.request_tokens orelse return false;
        const usable = self.usable_tokens orelse return request >= at;
        const fixed = self.fixed_tokens orelse return request >= at;
        if (fixed >= usable) return request >= at;
        return @as(u128, request -| fixed) * usable >= @as(u128, at) * (usable - fixed);
    }

    /// Compaction must free room: without it the request cannot be sent.
    fn required(self: Size) bool {
        const request = self.request_tokens orelse return self.overflow;
        return self.overflow or request > (self.usable_tokens orelse std.math.maxInt(usize));
    }
};

/// An automatic compaction that left the request after it at this share of
/// the last request sent before it, or more, made no progress.
const no_progress_percent: usize = 90;
/// After such a compaction, automatic compaction waits until the request has
/// grown by this share of the usable input tokens.
const regrowth_percent: usize = 10;
/// After this many such compactions in one turn, the turn stops instead of
/// compacting again.
const max_no_progress_compactions: usize = 3;

/// What the turn does about compaction at a request
/// (`tests/tla/compaction/CompactionHold.tla`).
pub const Next = enum {
    /// Send the request as it is.
    send,
    compact,
    /// Compaction is due, but the last automatic one made no progress and
    /// the request has not grown enough since: send it as it is.
    hold,
    /// Compaction is due, but automatic compactions in this turn made no
    /// progress too often: end the turn.
    stop,
};

/// What one turn's automatic compactions achieved. The turn keeps it and
/// feeds it each request's size; every method is pure. Sizes are fx's own
/// estimate of a request, measured the same way before and after a
/// compaction, so the two compare in one unit.
pub const Headway = struct {
    /// Automatic compactions in this turn that made no progress.
    no_progress: usize = 0,
    /// The size of the last request sent before the last automatic
    /// compaction, until the request after it is measured.
    before_tokens: ?usize = null,
    /// While set, automatic compaction waits for a request of this size.
    hold_until_tokens: ?usize = null,
    /// The size of the last request the turn sent.
    sent_tokens: ?usize = null,

    /// After deciding to send a request of `request_tokens` as it is.
    pub fn sent(self: Headway, request_tokens: usize) Headway {
        var after = self;
        after.sent_tokens = request_tokens;
        return after;
    }

    /// After an automatic compaction of a request of `request_tokens`. It
    /// made progress only against the last request the turn sent: a
    /// compaction that removes no more than the newest step adds would run
    /// again at the next step. Without one, against `request_tokens`. A
    /// manual, overflow or refold compaction is not recorded.
    pub fn compacted(self: Headway, request_tokens: usize) Headway {
        var after = self;
        after.before_tokens = self.sent_tokens orelse request_tokens;
        return after;
    }

    /// After measuring the first request since the compaction, of
    /// `after_tokens`. Without a recorded automatic compaction, unchanged.
    pub fn measured(self: Headway, after_tokens: usize, size: Size) Headway {
        const before = self.before_tokens orelse return self;
        var after = self;
        after.before_tokens = null;
        if (@as(u128, after_tokens) * 100 < @as(u128, before) * no_progress_percent) {
            after.hold_until_tokens = null;
            return after;
        }
        after.no_progress += 1;
        const regrowth = if (size.usable_tokens) |usable| size.estimate(percentOf(usable, regrowth_percent)) else 0;
        after.hold_until_tokens = after_tokens +| regrowth;
        return after;
    }

    /// What to do at a request of `request_tokens`, measured as the
    /// compaction's own sizes are, with `size` measured for the same request.
    /// `forced` is a compaction the turn must run whatever came before: an
    /// overflow recovery, a manual `/compact`, or a refold of kept reasoning.
    /// A request that cannot be sent is not held, but still stops the turn
    /// once the compactions made no progress too often.
    pub fn next(self: Headway, size: Size, request_tokens: usize, forced: bool) Next {
        if (forced) return .compact;
        if (!size.due()) return .send;
        if (self.hold_until_tokens) |until| {
            if (request_tokens < until and !size.required()) return .hold;
        }
        if (self.no_progress >= max_no_progress_compactions) return .stop;
        return .compact;
    }
};

/// Request size, in tokens, at which automatic compaction starts: `percent`
/// of the model's usable input.
fn compactAtTokens(capabilities: model_capabilities.Capabilities, percent: u8) ?usize {
    const usable = usableInputTokens(capabilities) orelse return null;
    return percentOf(usable, @min(settings.max_percent, @max(settings.min_percent, percent)));
}

fn percentOf(tokens: usize, percent: usize) usize {
    return tokens / 100 * percent + tokens % 100 * percent / 100;
}

/// The model's input room: its context window less the room it keeps for
/// output.
fn usableInputTokens(capabilities: model_capabilities.Capabilities) ?usize {
    const context_window = capabilities.context_window orelse return null;
    const context_tokens: usize = @intCast(context_window);
    // Reserve exactly what the request asks for; that limit is always below
    // the window. Some providers, such as GLM-5, refuse a request whose input
    // and output limit exceed the window, so all of it stays reserved.
    const output_tokens: usize = model_capabilities.requestOutputTokens(capabilities) orelse
        replyRoomWithoutOutputLimit(context_window);
    return context_tokens - output_tokens;
}

/// The room a model whose catalog gives no output limit keeps for a reply:
/// what a limit as large as the window is bounded to. Such a request sends
/// no limit, so without this room a summary request could fill the window
/// and leave the reply nothing.
fn replyRoomWithoutOutputLimit(context_window: u32) usize {
    return model_capabilities.requestOutputTokens(.{ .context_window = context_window, .max_output_tokens = context_window }) orelse 0;
}

const textTokens = token_estimate.textTokens;

/// Where the kept part starts, and its estimated tokens.
const Recent = struct { cut: types.ContextHistoryCut, tokens: usize = 0 };

/// Where the kept part starts: the newest complete execution steps within
/// `target` tokens and `max_turns` turns. A newest step larger than `target`
/// is not kept. Payloads are measured, never shortened.
///
/// With a nonzero `open_target`, the last of `history` is a turn in progress
/// and its newest step holds results the model has not answered yet. That
/// step stays within `open_target`, the room after compaction, even past
/// `target`; summarized, its results would reach the model only as notes.
/// The steps before it still need `target`.
fn selectRecentContext(
    history: []const HistoryTurn,
    target: usize,
    open_target: usize,
    input_capacity: ?usize,
    provider: ?model_provider.ProviderSelection,
    max_turns: usize,
) Recent {
    var raw_count = history_range.rawHistoryTurnCount(history);
    var selected = Recent{ .cut = .{ .turns = raw_count } };
    var total: usize = 0;
    var selected_any = false;
    var turns_used: usize = 0;
    var index = history.len;
    history_scan: while (index > 0) {
        index -= 1;
        const turn = history[index];
        if (turn == .compacted_summary) continue;
        if (selected_any and turns_used >= max_turns) break;
        raw_count -= 1;
        const user = switch (turn) {
            .assistant => |entry| entry.user.text,
            .interrupted => |entry| entry.user.text,
            .compacted_summary => unreachable,
        };
        const reply = switch (turn) {
            .assistant => |entry| entry.assistant,
            .interrupted => |entry| entry.assistant orelse "",
            .compacted_summary => unreachable,
        };
        const execution = switch (turn) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            .compacted_summary => unreachable,
        };
        const replay = switch (turn) {
            .assistant => |entry| entry.provider_replay,
            .interrupted => null,
            .compacted_summary => unreachable,
        };
        var base = textTokens(user) +| textTokens(reply) +| replay_tokens(replay, provider) +| 8;
        var steering_index = execution.steering.len;
        var note_index = execution.context_notes.len;
        var step_index = execution.tool_steps.len;
        if (step_index == 0) {
            for (execution.steering) |entry| {
                base +|= textTokens(entry.text);
                if (entry.assistant_prefix) |prefix| base +|= textTokens(prefix);
            }
            for (execution.context_notes) |note| base +|= textTokens(note.text);
            if (input_capacity) |capacity| {
                if (!selected_any and base >= capacity) break :history_scan;
            }
            if (selected_any and (raw_count == 0 or total +| base > target)) break;
            total +|= base;
            selected = .{ .cut = .{ .turns = raw_count }, .tokens = total };
            selected_any = true;
            turns_used += 1;
            continue;
        }
        var turn_counted = false;
        while (step_index > 0) {
            step_index -= 1;
            var cost = base +| executionStepTokens(execution.tool_steps[step_index], provider);
            var next_steering = steering_index;
            while (next_steering > 0 and execution.steering[next_steering - 1].after_tool_step_count >= step_index) {
                next_steering -= 1;
                cost +|= textTokens(execution.steering[next_steering].text);
                if (execution.steering[next_steering].assistant_prefix) |prefix| cost +|= textTokens(prefix);
            }
            // A cut here keeps the notes at and after this boundary (D93).
            while (note_index > 0 and execution.context_notes[note_index - 1].after_tool_step_count >= step_index) {
                note_index -= 1;
                cost +|= textTokens(execution.context_notes[note_index].text);
            }
            const unanswered = open_target > 0 and index + 1 == history.len and step_index + 1 == execution.tool_steps.len;
            if (!selected_any and cost > (if (unanswered) @max(target, open_target) else target)) break :history_scan;
            if (input_capacity) |capacity| {
                if (!selected_any and cost >= capacity) break :history_scan;
            }
            if (selected_any and ((raw_count == 0 and step_index == 0) or total +| cost > target)) return selected;
            total +|= cost;
            selected = .{ .cut = .{ .turns = raw_count, .tool_steps = step_index, .steering = next_steering }, .tokens = total };
            selected_any = true;
            if (!turn_counted) turns_used += 1;
            turn_counted = true;
            steering_index = next_steering;
            base = 0;
        }
    }
    return selected;
}

fn replay_tokens(replay: ?types.ProviderReplay, provider: ?model_provider.ProviderSelection) usize {
    const value = replay orelse return 0;
    if (provider) |route| if (!value.matches(route)) return 0;
    return textTokens(value.parts_json);
}

fn executionStepTokens(step: types.ToolExecutionStep, provider: ?model_provider.ProviderSelection) usize {
    var total: usize = 8 +| replay_tokens(step.provider_replay, provider);
    if (step.assistant) |text| total +|= textTokens(text);
    for (step.tool_calls) |call| {
        total +|= textTokens(call.id) +| textTokens(call.name) +| textTokens(call.arguments_json) +| 8;
    }
    for (step.tool_results) |result| {
        total +|= textTokens(result.tool_call_id) +| textTokens(result.tool_name) +| textTokens(result.output) +| 8;
    }
    return total;
}

pub const Window = struct {
    /// The summary where the context before `older` starts
    /// (`checkpoint.contextStart`).
    earlier: ?[]const u8,
    /// Raw turns to compact, oldest first.
    older: []HistoryTurn,
    /// The raw part that stays after the checkpoint.
    retained_history: []HistoryTurn,
    /// What stays in the conversation after the cut: `retained_history` and
    /// the rest of the turn in progress, which lives outside the history.
    kept: []HistoryTurn,
    cut: types.ContextHistoryCut,
    /// Token budget of the part kept unchanged. The newest step of a turn in
    /// progress may use more, up to the room after compaction.
    kept_tokens: usize,
    /// Estimated tokens of the part kept unchanged.
    kept_used: usize = 0,

    /// True when the cut falls inside a turn: that turn's user message stays
    /// with the part kept after the checkpoint.
    pub fn splitsLastTurn(self: Window) bool {
        return self.older.len > 0 and (self.cut.tool_steps > 0 or self.cut.steering > 0);
    }
};

/// Chooses what to compact. Null when nothing needs compacting. When the
/// request cannot be sent otherwise, compacts everything before giving up
/// with `ContextCapacityExceeded`. Slices are arena-owned.
pub fn choose(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    size: Size,
    route: model_provider.ProviderSelection,
    trace_ctx: debug_trace.TraceContext,
) !?Window {
    const room = size.conversationTokens();
    var kept = percentOf(room, kept_percent);
    while (true) {
        const window = try split(arena, history, active, kept, room, size.usable_tokens, route);
        if (window.older.len > 0) return window;
        if (!size.required()) return null;
        if (kept == 0) {
            trace.failure(trace_ctx, .retention_exhausted, "estimated_tokens={d}", .{size.request_tokens orelse 0});
            return error.ContextCapacityExceeded;
        }
        trace.failure(trace_ctx, .retention_forced_zero, "estimated_tokens={d} kept_tokens={d}", .{ size.request_tokens orelse 0, kept });
        kept = 0;
    }
}

/// Compacts everything: no turn stays unchanged after the checkpoint, only
/// the first user message of a turn in progress. Null when nothing is older.
pub fn chooseEverything(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    size: Size,
    route: model_provider.ProviderSelection,
) !?Window {
    const window = try split(arena, history, active, 0, 0, size.usable_tokens, route);
    return if (window.older.len > 0) window else null;
}

/// Splits the context: the newest turns stay unchanged, at most
/// `max_kept_turns` of them within `kept_tokens`; everything older is
/// compacted. The newest step of the turn in progress, `active`, may use
/// `room`, the room after compaction, instead (`selectRecentContext`).
/// `kept_tokens == 0` keeps nothing.
fn split(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    kept_tokens: usize,
    room: usize,
    input_capacity: ?usize,
    route: model_provider.ProviderSelection,
) !Window {
    var combined: std.ArrayList(HistoryTurn) = .empty;
    try combined.appendSlice(arena, history);
    if (active) |turn| try combined.append(arena, .{ .assistant = turn });
    const recent: Recent = if (kept_tokens == 0)
        .{ .cut = .{ .turns = history_range.rawHistoryTurnCount(combined.items) } }
    else
        selectRecentContext(combined.items, kept_tokens, if (active != null) room else 0, input_capacity, route, max_kept_turns);
    var cut = recent.cut;
    if (active) |turn| {
        // The unfinished turn lives outside `history`; compacting all of it
        // means cutting after its last completed exchange.
        const active_index = history_range.rawHistoryTurnCount(history);
        if (cut.turns > active_index) cut = .{
            .turns = active_index,
            .tool_steps = turn.execution.tool_steps.len,
            .steering = turn.execution.steering.len,
        };
    }
    return fromCut(arena, history, combined.items, cut, kept_tokens, recent.tokens);
}

/// `chosen` with its cut moved to where a turn starts, for a compaction the
/// provider writes. The provider reads the older part as the conversation up
/// to the cut, so what stays after its block starts with a user message, or
/// is only the first message of the turn in progress: a step kept after the
/// block would follow a block that covers it too
/// (`tests/tla/compaction/ProviderCompaction.tla` KeepCompaction and
/// WholeCompaction). A cut inside a finished turn compacts that whole turn;
/// one inside the turn in progress compacts all of its finished steps.
pub fn atTurnStart(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    chosen: Window,
) !Window {
    if (chosen.cut.tool_steps == 0 and chosen.cut.steering == 0) return chosen;
    var combined: std.ArrayList(HistoryTurn) = .empty;
    try combined.appendSlice(arena, history);
    if (active) |turn| try combined.append(arena, .{ .assistant = turn });
    const active_index = history_range.rawHistoryTurnCount(history);
    const cut: types.ContextHistoryCut = if (active != null and chosen.cut.turns == active_index) .{
        .turns = active_index,
        .tool_steps = active.?.execution.tool_steps.len,
        .steering = active.?.execution.steering.len,
    } else .{ .turns = chosen.cut.turns + 1 };
    return fromCut(arena, history, combined.items, cut, chosen.kept_tokens, chosen.kept_used);
}

/// The window that keeps everything from `cut` on.
fn fromCut(
    arena: Allocator,
    history: []const HistoryTurn,
    combined: []const HistoryTurn,
    cut: types.ContextHistoryCut,
    kept_tokens: usize,
    kept_used: usize,
) !Window {
    return .{
        .earlier = if (checkpoint.contextStart(history)) |index| history[index].compacted_summary.summary else null,
        .older = try history_range.contextHistoryRange(arena, combined, .{}, cut),
        .retained_history = try history_range.contextHistoryRange(arena, history, cut, null),
        .kept = try history_range.contextHistoryRange(arena, combined, cut, null),
        .cut = cut,
        .kept_tokens = kept_tokens,
        .kept_used = kept_used,
    };
}

const testing = std.testing;
const selection: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture-model" };

test "compactor input budget follows normal model capacity" {
    try testing.expectEqual(@as(?usize, 296_816), usableInputTokens(.{ .context_window = 500_000, .max_output_tokens = 203_184 }));
    try testing.expectEqual(@as(?usize, 500_000 - 62_500), usableInputTokens(.{ .context_window = 500_000, .max_output_tokens = 500_000 }));
    try testing.expectEqual(@as(?usize, 1_000_000 - 65_536), usableInputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }));
    try testing.expectEqual(@as(?usize, null), usableInputTokens(.{}));
}

test "a model without an output limit keeps room for the summary reply" {
    // A catalog entry with a context window and no output limit, such as
    // 131,072 tokens and `max_tokens: 0`. The summary request sends no output
    // limit, so the provider stops where input and reply fill the window.
    var size = Size.of(.{ .context_window = 131_072 }, 80);
    size.request_tokens = 110_000;
    try testing.expectEqual(@as(?usize, 131_072 - 16_384), size.usable_tokens);
    const room = size.roomAfterConversation() orelse 0;
    try testing.expect(131_072 - 110_000 - room >= 16_384);
    try testing.expect(size.summaryRequestTokens() <= 131_072 - 16_384);
}

test "a model without an output limit reserves the full-window bound, growing with the window" {
    try testing.expectEqual(@as(?usize, 32_000 - 4_000), usableInputTokens(.{ .context_window = 32_000 }));
    try testing.expectEqual(@as(?usize, 131_072 - 16_384), usableInputTokens(.{ .context_window = 131_072 }));
    try testing.expectEqual(@as(?usize, 1_000_000 - 65_536), usableInputTokens(.{ .context_window = 1_000_000 }));
    var previous: usize = 0;
    var window: u32 = 8_000;
    while (window <= 2_000_000) : (window += 8_000) {
        const usable = usableInputTokens(.{ .context_window = window }).?;
        try testing.expect(usable >= previous);
        try testing.expect(usable < window);
        previous = usable;
    }
}

test "a model with an output limit keeps its reservation" {
    // Providers such as GLM-5 refuse a request whose input and output limit
    // exceed the window, so the full catalog limit stays reserved.
    try testing.expectEqual(@as(?usize, 202_800 - 131_100), usableInputTokens(.{ .context_window = 202_800, .max_output_tokens = 131_100 }));
    try testing.expectEqual(@as(?usize, 200_000 - 128_000), usableInputTokens(.{ .context_window = 200_000, .max_output_tokens = 128_000 }));
    try testing.expectEqual(@as(?usize, 128_000 - 16_000), usableInputTokens(.{ .context_window = 128_000, .max_output_tokens = 128_000 }));
    try testing.expectEqual(@as(?usize, 1_000_000 - 128_000), usableInputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 128_000 }));
    try testing.expectEqual(@as(?usize, 1_000_000 - 65_536), usableInputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }));
}

test "retained context budgets provider replay on completed exchanges" {
    const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "fixture/model" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"" ++ text_utils.repeat("r", 80_000) ++ "\"}}}]" };
    var steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("one"), .provider_replay = replay },
        .{ .assistant = @constCast("two"), .provider_replay = replay },
        .{ .assistant = @constCast("three"), .provider_replay = replay },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("continue") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } }};
    // Counted for the model that wrote it, the replay makes the newest step
    // larger than the kept budget, so all of it is compacted.
    const same_model: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture/model" };
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, selectRecentContext(&history, 5_990, 0, 119_808, same_model, max_kept_turns).cut);
    // Another model never receives it, so the steps are small and two stay.
    const other_model: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture/other" };
    const kept = selectRecentContext(&history, 5_990, 0, 119_808, other_model, max_kept_turns);
    try testing.expectEqual(@as(usize, 1), kept.cut.tool_steps);
    try testing.expect(kept.tokens > 0 and kept.tokens <= 5_990);
}

test "retained context budgets replay on standalone assistant replies" {
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("continue") },
        .assistant = @constCast("small reply"),
        .provider_replay = .{ .source = .{ .provider = .gateway, .model = "fixture/model" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"" ++ text_utils.repeat("r", 80_000) ++ "\"}}}]" },
    };
    const history = [_]HistoryTurn{ .{ .assistant = turn }, .{ .assistant = turn }, .{ .assistant = turn } };
    const same_model: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture/model" };
    try testing.expectEqual(@as(usize, 2), selectRecentContext(&history, 5_990, 0, 119_808, same_model, max_kept_turns).cut.turns);
}

test "retained context keeps or compacts a parallel tool exchange whole without shortening results" {
    const body = text_utils.repeat("large output ", 2000);
    const calls = [_]types.ToolCall{
        .{ .id = "one", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "two", .name = "read_file", .arguments_json = "{}" },
    };
    const results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("one"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast(body), .output_bytes = body.len, .stored_output_bytes = body.len },
        .{ .tool_call_id = @constCast("two"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast(body), .output_bytes = body.len, .stored_output_bytes = body.len },
    };
    const steps = [_]types.ToolExecutionStep{
        .{ .assistant = @constCast("earlier work") },
        .{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) },
    };
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("old request") }, .assistant = @constCast("old answer") } },
        .{ .assistant = .{ .user = .{ .text = @constCast("current request") }, .assistant = @constCast(""), .execution = .{ .tool_steps = @constCast(&steps) } } },
    };
    // Room for both results keeps the current turn; the oldest turn is
    // always compacted.
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, selectRecentContext(&history, 100_000, 0, null, selection, max_kept_turns).cut);
    // Too little room for both compacts the exchange whole, never one result
    // of it, and so does a model that could not take it.
    try testing.expectEqual(Recent{ .cut = .{ .turns = 2 } }, selectRecentContext(&history, 5000, 0, null, selection, max_kept_turns));
    try testing.expectEqual(Recent{ .cut = .{ .turns = 2 } }, selectRecentContext(&history, 100_000, 0, 10_000, selection, max_kept_turns));
    try testing.expectEqualStrings(body, results[0].output);
    try testing.expectEqualStrings(body, results[1].output);
}

test "retained context keeps at most the requested number of turns" {
    var history: [6]HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    // The oldest turn is always compacted.
    try testing.expectEqual(@as(usize, 1), selectRecentContext(&history, 100_000, 0, null, selection, 6).cut.turns);
    try testing.expectEqual(@as(usize, 2), selectRecentContext(&history, 100_000, 0, null, selection, 4).cut.turns);
}

test "automatic compaction starts at the configured share of usable input" {
    const capabilities = model_capabilities.Capabilities{ .context_window = 1_000_000, .max_output_tokens = 128_000 };
    try testing.expectEqual(@as(?usize, 697_600), compactAtTokens(capabilities, 80));
    try testing.expectEqual(@as(?usize, 87_200), compactAtTokens(capabilities, 10));
    try testing.expectEqual(@as(?usize, 697_600), compactAtTokens(capabilities, 100));
    try testing.expectEqual(@as(?usize, 87_200), compactAtTokens(capabilities, 1));
    try testing.expectEqual(@as(?usize, null), compactAtTokens(.{}, 80));
}

test "automatic compaction starts when the conversation fills the set share of the room the fixed part leaves" {
    // 7,600 usable at 80%, 5,850 of it instructions and tools: the
    // conversation may grow to 1,400 tokens, 80% of the 1,750 left, before
    // compaction starts, though the request passes 80% of the whole room at
    // a conversation of 230. Compacting sooner cannot free room it needs.
    const crowded: Size = .{ .compact_at_tokens = 6_080, .usable_tokens = 7_600, .fixed_tokens = 5_850, .request_tokens = 6_186 };
    try testing.expect(!crowded.due());
    var full = crowded;
    full.request_tokens = 5_850 + 1_400;
    try testing.expect(full.due());
    full.request_tokens = 5_850 + 1_399;
    try testing.expect(!full.due());
    // A request past the whole room is always due.
    full.request_tokens = 7_601;
    try testing.expect(full.due());
    // On a large window the point moves only by the fixed part's share:
    // 397,952 usable at 80%, 6,000 fixed, starts at 319,562, not 318,361.
    const large: Size = .{ .compact_at_tokens = 318_361, .usable_tokens = 397_952, .fixed_tokens = 6_000, .request_tokens = 318_361 };
    try testing.expect(!large.due());
    var later = large;
    later.request_tokens = 319_562;
    try testing.expect(later.due());
    later.request_tokens = 319_561;
    try testing.expect(!later.due());
    // Without a measured fixed part, or with one that fills the room, the
    // whole request counts, as before.
    const unmeasured: Size = .{ .compact_at_tokens = 6_080, .usable_tokens = 7_600, .request_tokens = 6_080 };
    try testing.expect(unmeasured.due());
    const overfull: Size = .{ .compact_at_tokens = 6_080, .usable_tokens = 7_600, .fixed_tokens = 7_600, .request_tokens = 6_080 };
    try testing.expect(overfull.due());
    const unknown: Size = .{ .compact_at_tokens = null, .usable_tokens = null, .request_tokens = 1_000_000 };
    try testing.expect(!unknown.due());
}

test "the compacted text may use half the compaction point, less the fixed part and the kept turns" {
    const size: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 10_000 };
    try testing.expectEqual(@as(usize, 35_000), size.compactedTokens(5_000));
    // A fixed part that fills the half leaves a quarter of it.
    const crowded: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 60_000 };
    try testing.expectEqual(@as(usize, 12_500), crowded.compactedTokens(0));
    const unknown: Size = .{ .compact_at_tokens = null, .usable_tokens = null };
    try testing.expectEqual(std.math.maxInt(usize), unknown.compactedTokens(0));
}

test "the kept turns get a share of a fifth of the usable input, less the fixed part" {
    // 1,000,000 usable, compacting at 80%: the whole request may then use
    // 200,000, of which 12,000 is fixed.
    const large = Size{ .compact_at_tokens = 800_000, .usable_tokens = 1_000_000, .fixed_tokens = 12_000 };
    try testing.expectEqual(@as(usize, 200_000), large.afterTokens());
    try testing.expectEqual(@as(usize, 188_000), large.conversationTokens());
    // A low compaction point keeps the room at half of it, so compaction
    // always frees room.
    try testing.expectEqual(@as(usize, 50_000), (Size{ .compact_at_tokens = 100_000, .usable_tokens = 1_000_000 }).afterTokens());
    // An unmeasured fixed part is taken as half the room, and a fixed part
    // that fills the room still leaves a quarter of it.
    try testing.expectEqual(@as(usize, 100_000), (Size{ .compact_at_tokens = 800_000, .usable_tokens = 1_000_000 }).conversationTokens());
    try testing.expectEqual(@as(usize, 50_000), (Size{ .compact_at_tokens = 800_000, .usable_tokens = 1_000_000, .fixed_tokens = 190_000 }).conversationTokens());
    try testing.expectEqual(std.math.maxInt(usize), (Size{ .compact_at_tokens = null, .usable_tokens = null }).conversationTokens());
    // When the provider counts a third more tokens than fx estimates, the
    // compactor's estimated room shrinks to match.
    var counted_more = large;
    counted_more.correction = .{ .estimated = 30_000, .measured = 40_000 };
    try testing.expectEqual(@as(usize, 141_000), counted_more.conversationTokens());
    try testing.expectEqual(@as(usize, 750_000), counted_more.summaryRequestTokens());

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var history: [6]HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    const window = (try choose(arena_state.allocator(), &history, null, large, selection, .{})).?;
    try testing.expectEqual(@as(usize, 75_200), window.kept_tokens);
    try testing.expect(window.kept_used > 0 and window.kept_used <= window.kept_tokens);
}

test "the window keeps the newest turns and compacts the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var history: [7]HistoryTurn = undefined;
    history[0] = .{ .compacted_summary = .{ .summary = @constCast("earlier checkpoint"), .removed_turn_count = 3, .compaction_count = 1 } };
    for (history[1..]) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    const window = try split(arena, &history, null, 100_000, 0, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 2 }, window.cut);
    try testing.expectEqualStrings("earlier checkpoint", window.earlier.?);
    try testing.expectEqual(@as(usize, 4), window.retained_history.len);
    const everything = try split(arena, &history, null, 0, 0, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 6 }, everything.cut);
    try testing.expectEqual(@as(usize, 0), everything.retained_history.len);
}

test "the window ends an unfinished turn at its completed exchange" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const calls = [_]types.ToolCall{.{ .id = "large-write", .name = "write_file", .arguments_json = text_utils.repeat("x", 32_000) }};
    const results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("large-write"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("written"),
        .output_bytes = 7,
        .stored_output_bytes = 7,
    }};
    const steps = [_]types.ToolExecutionStep{.{ .tool_calls = @constCast(&calls), .tool_results = @constCast(&results) }};
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("write once") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = @constCast(&steps) },
    };
    const active = try split(arena_state.allocator(), &.{}, turn, 800, 100_000, 4_000, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1 }, active.cut);
    try testing.expectEqual(@as(usize, 1), active.older.len);
    try testing.expectEqual(@as(usize, 0), active.retained_history.len);
    const saved = try split(arena_state.allocator(), &.{.{ .assistant = turn }}, null, 800, 0, 4_000, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, saved.cut);
    try testing.expectEqual(@as(usize, 0), saved.retained_history.len);
}

test "what stays after the cut includes the rest of an unfinished turn" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const calls = [_]types.ToolCall{
        .{ .id = "large-write", .name = "write_file", .arguments_json = text_utils.repeat("x", 32_000) },
        .{ .id = "small-read", .name = "read_file", .arguments_json = "{\"path\":\"src/a.zig\"}" },
    };
    const results = [_]types.PersistedToolResult{
        .{ .tool_call_id = @constCast("large-write"), .tool_name = @constCast("write_file"), .status = .success, .output = @constCast("written"), .output_bytes = 7, .stored_output_bytes = 7 },
        .{ .tool_call_id = @constCast("small-read"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("const a = 1;"), .output_bytes = 12, .stored_output_bytes = 12 },
    };
    const steps = [_]types.ToolExecutionStep{
        .{ .tool_calls = @constCast(calls[0..1]), .tool_results = @constCast(results[0..1]) },
        .{ .tool_calls = @constCast(calls[1..2]), .tool_results = @constCast(results[1..2]) },
    };
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("write, then read") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = @constCast(&steps) },
    };
    const window = try split(arena_state.allocator(), &.{}, turn, 800, 800, 4_000, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1 }, window.cut);
    // The unfinished turn is not in the history, so nothing of it is retained
    // there, but its newest call stays in the conversation.
    try testing.expectEqual(@as(usize, 0), window.retained_history.len);
    try testing.expectEqual(@as(usize, 1), window.kept.len);
    const kept_steps = window.kept[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 1), kept_steps.len);
    try testing.expectEqualStrings("small-read", kept_steps[0].tool_calls[0].id);
}

/// A turn in progress of 13 steps that alternate a file read and a short
/// shell command, the newest a read of `newest` bytes whose results the model
/// has not answered yet. Arena-owned.
fn openTurnOfReads(arena: Allocator, newest: usize) !types.AssistantHistoryTurn {
    const read = text_utils.repeat("record 0: regular line of the data file\n", 375);
    const steps = try arena.alloc(types.ToolExecutionStep, 13);
    for (steps, 0..) |*step, index| {
        const id = try arena.print("call-{d}", .{index});
        const name: []const u8 = if (index % 2 == 0) "read_file" else "shell";
        const body: []u8 = if (index + 1 == steps.len) newest_body: {
            const bytes = try arena.alloc(u8, newest);
            for (bytes, 0..) |*byte, at| byte.* = if (at % 6 == 5) ' ' else 'w';
            break :newest_body bytes;
        } else try arena.dupe(u8, if (index % 2 == 0) read else "data/f-01.txt 1B808");
        const calls = try arena.alloc(types.ToolCall, 1);
        calls[0] = .{ .id = id, .name = name, .arguments_json = "{}" };
        const results = try arena.alloc(types.PersistedToolResult, 1);
        results[0] = .{ .tool_call_id = id, .tool_name = @constCast(name), .status = .success, .output = body, .output_bytes = body.len, .stored_output_bytes = body.len };
        step.* = .{ .tool_calls = calls, .tool_results = results };
    }
    return .{
        .user = .{ .text = @constCast("Process the files in order, one per step.") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
}

/// The sizes of a long turn on a model with 84,000 tokens of usable input at
/// its second compaction: compacting at 67,200, a fixed part of 5,839, the
/// provider counting a quarter more than fx. The kept share is about 3,500
/// tokens; the conversation may use about 8,800 after compaction.
const long_turn_size: Size = .{
    .compact_at_tokens = 67_200,
    .usable_tokens = 84_000,
    .fixed_tokens = 5_839,
    .request_tokens = 71_197,
    .correction = .{ .estimated = 53_494, .measured = 66_650 },
};

test "the newest step of a turn in progress stays when it fits the room after compaction, though not the kept share" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 15_000);
    const newest = executionStepTokens(active.execution.tool_steps[12], selection);
    try testing.expect(newest > percentOf(long_turn_size.conversationTokens(), kept_percent));
    try testing.expect(newest < long_turn_size.conversationTokens());
    const window = (try choose(arena, &.{}, active, long_turn_size, selection, .{})).?;
    // The steps before it are compacted, since the kept share is used up;
    // the newest step stays word for word.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 12 }, window.cut);
    try testing.expect(window.splitsLastTurn());
    const kept_steps = window.kept[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 1), kept_steps.len);
    try testing.expectEqualStrings("call-12", kept_steps[0].tool_calls[0].id);
    try testing.expectEqual(@as(usize, 15_000), kept_steps[0].tool_results[0].output.len);
    try testing.expect(window.kept_used >= newest and window.kept_used > window.kept_tokens);
    // A provider's block still covers every finished step of the turn.
    const provider = try atTurnStart(arena, &.{}, active, window);
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, provider.cut);
    // So does a compaction that keeps nothing.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, (try chooseEverything(arena, &.{}, active, long_turn_size, selection)).?.cut);
}

test "the newest step of a turn in progress past the room after compaction is compacted, as before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 40_000);
    try testing.expect(executionStepTokens(active.execution.tool_steps[12], selection) > long_turn_size.conversationTokens());
    const window = (try choose(arena, &.{}, active, long_turn_size, selection, .{})).?;
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, window.cut);
    try testing.expectEqual(@as(usize, 0), window.kept_used);
    // Never shortened: the step is compacted whole.
    try testing.expectEqual(@as(usize, 40_000), active.execution.tool_steps[12].tool_results[0].output.len);
}

test "only the newest step of a turn in progress gets the room after compaction, not a finished turn's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const finished = try openTurnOfReads(arena, 15_000);
    const history = [_]HistoryTurn{ .{ .assistant = .{ .user = .{ .text = @constCast("old request") }, .assistant = @constCast("old answer") } }, .{ .assistant = finished } };
    const window = (try choose(arena, &history, null, long_turn_size, selection, .{})).?;
    // Its answered newest step is over the kept share, so it is compacted.
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 2 }, window.cut);
}

test "nothing is compacted unless it is due or required" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("hi") }, .assistant = @constCast("hello") } }};
    // One small turn fits the kept budget: nothing to compact.
    try testing.expect(try choose(arena, &history, null, .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 }, selection, .{}) == null);
    // A request the model cannot take forces everything into the summary.
    const forced = (try choose(arena, &history, null, .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000, .request_tokens = 130_000 }, selection, .{})).?;
    try testing.expectEqual(@as(usize, 0), forced.kept_tokens);
    try testing.expectEqual(@as(usize, 1), forced.older.len);
    // With nothing left to compact, the request cannot be sent.
    try testing.expectError(error.ContextCapacityExceeded, choose(arena, &.{}, null, .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000, .overflow = true, .request_tokens = 130_000 }, selection, .{}));
}

test "a summary request may use the usable input, less after an overflow" {
    try testing.expectEqual(std.math.maxInt(usize), (Size{ .compact_at_tokens = null, .usable_tokens = null }).summaryRequestTokens());
    try testing.expectEqual(@as(usize, 120_000), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 110_000 }).summaryRequestTokens());
    // The provider rejected an estimated 100,000 tokens.
    try testing.expectEqual(@as(usize, 75_000), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 100_000, .overflow = true }).summaryRequestTokens());
}

test "a request after the conversation gets what the conversation leaves" {
    try testing.expectEqual(@as(?usize, 10_000), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 110_000 }).roomAfterConversation());
    // In fx's estimate when the provider counts a third more.
    try testing.expectEqual(@as(?usize, 7_500), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 110_000, .correction = .{ .estimated = 30_000, .measured = 40_000 } }).roomAfterConversation());
    try testing.expectEqual(@as(?usize, null), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000 }).roomAfterConversation());
    try testing.expectEqual(@as(?usize, null), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 120_000 }).roomAfterConversation());
    try testing.expectEqual(@as(?usize, null), (Size{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .request_tokens = 100_000, .overflow = true }).roomAfterConversation());
}

test "an automatic compaction that left the request at 90% of its size or more holds the next until the request grows by a tenth of the usable input" {
    // 100,000 usable at 80%: compaction is due from 80,000.
    const size: Size = .{ .compact_at_tokens = 80_000, .usable_tokens = 100_000 };
    var due = size;
    due.request_tokens = 90_000;
    const fresh: Headway = .{};
    try testing.expectEqual(Next.compact, fresh.next(due, 90_000, false));
    var below = size;
    below.request_tokens = 79_999;
    try testing.expectEqual(Next.send, fresh.next(below, 79_999, false));

    // 89,999 after 100,000 is progress; 90,000 is not.
    const shrank = fresh.compacted(100_000).measured(89_999, size);
    try testing.expectEqual(@as(usize, 0), shrank.no_progress);
    try testing.expectEqual(@as(?usize, null), shrank.hold_until_tokens);
    try testing.expectEqual(@as(?usize, null), shrank.before_tokens);
    const stuck = fresh.compacted(100_000).measured(90_000, size);
    try testing.expectEqual(@as(usize, 1), stuck.no_progress);
    try testing.expectEqual(@as(?usize, 100_000), stuck.hold_until_tokens);

    // Held below 100,000, compacted from it.
    try testing.expectEqual(Next.hold, stuck.next(due, 99_999, false));
    var grown = size;
    grown.request_tokens = 100_000;
    try testing.expectEqual(Next.compact, stuck.next(grown, 100_000, false));
    // Not due: sent either way.
    try testing.expectEqual(Next.send, stuck.next(below, 79_999, false));
    // A shrinking compaction ends the hold.
    try testing.expectEqual(Next.compact, stuck.compacted(100_000).measured(50_000, size).next(due, 90_000, false));
    // A request measured with no automatic compaction before it changes nothing.
    try testing.expectEqual(stuck, stuck.measured(10, size));
}

test "overflow recovery, a manual compaction and a refold are never held or stopped" {
    const size: Size = .{ .compact_at_tokens = 80_000, .usable_tokens = 100_000, .request_tokens = 90_000 };
    const held: Headway = .{ .no_progress = 1, .hold_until_tokens = 100_000 };
    try testing.expectEqual(Next.hold, held.next(size, 90_000, false));
    try testing.expectEqual(Next.compact, held.next(size, 90_000, true));
    const spent: Headway = .{ .no_progress = 3 };
    try testing.expectEqual(Next.stop, spent.next(size, 90_000, false));
    try testing.expectEqual(Next.compact, spent.next(size, 90_000, true));
    // Forced also below the compaction point.
    try testing.expectEqual(Next.compact, (Headway{}).next(.{ .compact_at_tokens = 80_000, .usable_tokens = 100_000, .request_tokens = 10 }, 10, true));
}

test "the third automatic compaction without progress in a turn stops the turn at the next one due" {
    // A tenth of 1,000,000 usable is 100,000; every request here fits.
    const size: Size = .{ .compact_at_tokens = 50_000, .usable_tokens = 1_000_000 };
    var headway: Headway = .{};
    var request: usize = 50_000;
    for (0..3) |_| {
        var due = size;
        due.request_tokens = request;
        try testing.expectEqual(Next.compact, headway.next(due, request, false));
        headway = headway.compacted(request).measured(request, size);
        request += 100_000;
    }
    try testing.expectEqual(@as(usize, 3), headway.no_progress);
    var held = size;
    held.request_tokens = request - 1;
    try testing.expectEqual(Next.hold, headway.next(held, request - 1, false));
    var due = size;
    due.request_tokens = request;
    try testing.expectEqual(Next.stop, headway.next(due, request, false));
    // Two are not enough, and compactions that made progress do not count.
    const two: Headway = .{ .no_progress = 2 };
    try testing.expectEqual(Next.compact, two.next(due, request, false));
}

test "an automatic compaction made progress only against the last request sent" {
    const size: Size = .{ .compact_at_tokens = 80_000, .usable_tokens = 100_000 };
    // The turn sent 85,000, then a step added 10,000. A compaction back to
    // 85,000 left the request where it was: no progress, though it took
    // 10.5% off the request it compacted.
    const stuck = (Headway{}).sent(85_000).compacted(95_000).measured(85_000, size);
    try testing.expectEqual(@as(usize, 1), stuck.no_progress);
    // Below 90% of the request sent is progress.
    const shrank = (Headway{}).sent(85_000).compacted(95_000).measured(76_499, size);
    try testing.expectEqual(@as(usize, 0), shrank.no_progress);
    // At a turn's first request nothing was sent yet: the request itself counts.
    try testing.expectEqual(@as(usize, 0), (Headway{}).compacted(95_000).measured(85_000, size).no_progress);
}

test "a request that cannot be sent is not held" {
    const held: Headway = .{ .no_progress = 1, .hold_until_tokens = 200_000 };
    const over: Size = .{ .compact_at_tokens = 80_000, .usable_tokens = 100_000, .request_tokens = 100_001 };
    try testing.expectEqual(Next.compact, held.next(over, 100_001, false));
    const at: Size = .{ .compact_at_tokens = 80_000, .usable_tokens = 100_000, .request_tokens = 100_000 };
    try testing.expectEqual(Next.hold, held.next(at, 100_000, false));
}

test "the regrowth a hold waits for is in fx's estimate when the provider counts more" {
    // The provider counts a third more: a tenth of 120,000 usable is 9,000
    // estimated tokens.
    const size: Size = .{ .compact_at_tokens = 96_000, .usable_tokens = 120_000, .correction = .{ .estimated = 30_000, .measured = 40_000 } };
    const stuck = (Headway{}).compacted(80_000).measured(80_000, size);
    try testing.expectEqual(@as(?usize, 89_000), stuck.hold_until_tokens);
    // Without a usable size there is no compaction point, so nothing is due.
    const unknown = (Headway{}).compacted(80_000).measured(80_000, .{ .compact_at_tokens = null, .usable_tokens = null });
    try testing.expectEqual(@as(?usize, 80_000), unknown.hold_until_tokens);
}
