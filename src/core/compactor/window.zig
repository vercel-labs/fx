//! Which part of the conversation fx-compactor compacts. The 4 latest turns,
//! the one in progress counted, stay unchanged while the request right after
//! compaction stays below the compaction point; when they do not fit, the
//! oldest of them is compacted first. Everything older is compacted. The
//! compacted part keeps every user message and final reply, so a long
//! session may need more than its room.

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

/// Right after compaction the newest step of a turn in progress may use the
/// room the request aims for: at most this share of the usable input, and at
/// most half of the compaction point.
const after_percent: usize = 20;
/// Share of the post-compaction conversation room that a split turn's kept
/// suffix may use when retaining steps before its newest one.
const kept_step_percent: usize = 40;
/// The latest turns a compaction keeps unchanged when they fit.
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
    const Correction = struct { estimated: usize, measured: usize };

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

    /// The request size at which automatic compaction is due (`due`): the
    /// conversation fills `compact_at_tokens`' share of the room the fixed
    /// part leaves. Without a measured fixed part, `compact_at_tokens`.
    fn duePoint(self: Size) ?usize {
        const at = self.compact_at_tokens orelse return null;
        const usable = self.usable_tokens orelse return at;
        const fixed = self.fixed_tokens orelse return at;
        if (fixed >= usable) return at;
        const share = (@as(u128, at) * (usable - fixed) + usable - 1) / usable;
        return std.math.cast(usize, fixed + share) orelse std.math.maxInt(usize);
    }

    /// The size the request right after compaction stays below: the point
    /// where compaction is due, and after an overflow the rejected request
    /// too, so the conversation does not compact again at once.
    fn afterLimit(self: Size) usize {
        var limit = self.duePoint() orelse self.request_tokens orelse return std.math.maxInt(usize);
        if (self.overflow) if (self.request_tokens) |rejected| {
            limit = @min(limit, rejected);
        };
        return limit;
    }

    /// Unscaled tokens the compacted text may use: half of `afterLimit` less
    /// the fixed part, never below a quarter of that half.
    fn compactedRoom(self: Size, limit: usize) usize {
        const half = limit / 2;
        const fixed = self.fixed_tokens orelse half / 4;
        return @max(half -| fixed, half / 4);
    }

    /// Estimated tokens the compacted text may use.
    pub fn compactedTokens(self: Size) usize {
        const limit = self.afterLimit();
        if (limit == std.math.maxInt(usize)) return limit;
        return self.estimate(self.compactedRoom(limit));
    }

    /// Estimated tokens the turns kept unchanged may use: what `afterLimit`
    /// leaves after the fixed part and the compacted text's room, so the
    /// request after compaction stays below it. After an overflow fx's
    /// estimate ran low by an unknown amount, so they get only the room after
    /// compaction (`conversationTokens`), as the newest step does.
    fn keptTokens(self: Size) usize {
        if (self.overflow) return self.conversationTokens();
        const limit = self.afterLimit();
        if (limit == std.math.maxInt(usize)) return limit;
        const fixed = self.fixed_tokens orelse limit / 8;
        return self.estimate(limit -| fixed -| self.compactedRoom(limit));
    }

    /// The request has reached the automatic compaction point: its
    /// conversation, the part compaction can shrink, fills the set share of
    /// the room the fixed part leaves, which is `compact_at_tokens`' share of
    /// the usable input. Measuring the whole request against it would compact
    /// at every turn once the instructions and tools fill most of the room.
    /// Without a measured fixed part, the whole request counts.
    pub fn due(self: Size) bool {
        const point = self.duePoint() orelse return false;
        const request = self.request_tokens orelse return false;
        return request >= point;
    }

    pub fn softDue(self: Size) bool {
        const at = self.duePoint() orelse return false;
        const request = self.request_tokens orelse return false;
        return request >= at / 8 * 7 + at % 8 * 7 / 8;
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
const Next = enum {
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

    pub fn compactedBackground(self: Headway, pre_splice_tokens: usize) Headway {
        var after = self;
        after.before_tokens = pre_splice_tokens;
        return after;
    }

    pub fn isHeldOrStopped(self: Headway, request_tokens: usize) bool {
        if (self.hold_until_tokens) |until| if (request_tokens < until) return true;
        return self.no_progress >= max_no_progress_compactions;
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

/// Where the kept part starts: the newest turns, at most `max_turns` of them,
/// each kept whole while their estimated tokens stay within `target`. The
/// first that does not fit, and every older one, is compacted, so the oldest
/// of the latest turns goes first. The oldest raw turn is compacted whenever
/// a newer one stays, so a compaction always has something to compact. A
/// turn as large as `input_capacity` is never kept. Payloads are measured,
/// never shortened.
///
/// With a nonzero `open_target`, the last of `history` is a turn in progress
/// (`keptSteps`): when it does not fit whole, a bounded suffix of its newest
/// steps stays within `@min(target, step_target)` (with its newest step allowed
/// up to `@max(target, open_target)`) and no older turn does. So does the only
/// raw turn when nothing newer stays, without the `open_target` boost when
/// already finished.
fn selectRecentContext(
    history: []const HistoryTurn,
    target: usize,
    open_target: usize,
    step_target: usize,
    input_capacity: ?usize,
    provider: ?model_provider.ProviderSelection,
    max_turns: usize,
) Recent {
    var raw_count = history_range.rawHistoryTurnCount(history);
    var selected = Recent{ .cut = .{ .turns = raw_count } };
    var turns_used: usize = 0;
    var index = history.len;
    while (index > 0 and turns_used < max_turns) {
        index -= 1;
        const turn = history[index];
        if (turn == .compacted_summary) continue;
        raw_count -= 1;
        // The turn in progress, or the only raw turn left with nothing newer
        // kept, keeps a bounded suffix of its newest steps when it cannot stay
        // whole, so a compaction always has something to compact.
        const in_progress = open_target > 0 and index + 1 == history.len;
        if (in_progress or (turns_used == 0 and raw_count == 0)) {
            const steps = keptSteps(turn, raw_count, target, if (in_progress) open_target else 0, step_target, input_capacity, provider);
            if (steps.tokens == 0) return selected;
            selected = steps;
            if (steps.cut.tool_steps > 0 or steps.cut.steering > 0) return selected;
            turns_used += 1;
            continue;
        }
        if (turns_used > 0 and raw_count == 0) break;
        const cost = turnTokens(turn, provider);
        if (selected.tokens +| cost > target) break;
        if (input_capacity) |capacity| if (cost >= capacity) break;
        selected = .{ .cut = .{ .turns = raw_count }, .tokens = selected.tokens +| cost };
        turns_used += 1;
    }
    return selected;
}

/// What stays of `turn`, the turn in progress or the only raw turn left, and
/// the `raw_index`th raw turn: all of it when it fits `target` and an older
/// raw turn is left to compact, else a suffix starting from its newest step. In
/// a turn in progress that newest step holds results the model has not answered
/// yet, so it stays within `open_target`, the room after compaction, even past
/// `target`; summarized, its results would reach the model only as notes. A
/// newest step past `@max(target, open_target)`, or as large as
/// `input_capacity`, keeps nothing (tokens 0). Earlier steps are prepended
/// while the suffix stays within `@min(target, step_target)` and strictly below
/// `input_capacity`, stopping before step 0 on the oldest raw turn so a
/// compaction always has something to compact. A turn without steps is only its
/// messages, which stay.
fn keptSteps(
    turn: HistoryTurn,
    raw_index: usize,
    target: usize,
    open_target: usize,
    step_target: usize,
    input_capacity: ?usize,
    provider: ?model_provider.ProviderSelection,
) Recent {
    const nothing = Recent{ .cut = .{ .turns = raw_index + 1 } };
    const parts = turnParts(turn);
    const execution = parts.execution;
    const whole = turnTokens(turn, provider);
    const capacity = input_capacity orelse std.math.maxInt(usize);
    if (execution.tool_steps.len == 0 or (raw_index > 0 and whole <= target)) {
        if (whole >= capacity) return nothing;
        return .{ .cut = .{ .turns = raw_index }, .tokens = whole };
    }
    const step_budget = @min(target, step_target);
    var base = textTokens(parts.user) +| textTokens(parts.reply) +| replay_tokens(parts.replay, provider) +| 8;
    var steering_index = execution.steering.len;
    var note_index = execution.context_notes.len;
    var step_index = execution.tool_steps.len;
    var selected = nothing;
    var selected_any = false;
    while (step_index > 0) {
        step_index -= 1;
        if (selected_any and raw_index == 0 and step_index == 0) break;
        var cost = base +| executionStepTokens(execution.tool_steps[step_index], provider);
        var next_steering = steering_index;
        while (next_steering > 0 and execution.steering[next_steering - 1].after_tool_step_count >= step_index) {
            next_steering -= 1;
            cost +|= textTokens(execution.steering[next_steering].text);
            if (execution.steering[next_steering].assistant_prefix) |prefix| cost +|= textTokens(prefix);
        }
        // A cut here keeps the notes at and after this boundary (D93), scanning
        // in step order to match `history_range.coveredContextNotes`.
        while (note_index > 0 and execution.context_notes[note_index - 1].after_tool_step_count >= step_index) {
            note_index -= 1;
            cost +|= textTokens(execution.context_notes[note_index].text);
        }
        const next_total = selected.tokens +| cost;
        if (!selected_any) {
            if (next_total > @max(target, open_target) or next_total >= capacity) return nothing;
        } else if (next_total > step_budget or next_total >= capacity) {
            break;
        }
        selected = .{ .cut = .{ .turns = raw_index, .tool_steps = step_index, .steering = next_steering }, .tokens = next_total };
        selected_any = true;
        steering_index = next_steering;
        base = 0;
    }
    return selected;
}

const TurnParts = struct {
    user: []const u8,
    reply: []const u8,
    execution: types.ExecutionMemory,
    replay: ?types.ProviderReplay,
};

fn turnParts(turn: HistoryTurn) TurnParts {
    return switch (turn) {
        .assistant => |entry| .{ .user = entry.user.text, .reply = entry.assistant, .execution = entry.execution, .replay = entry.provider_replay },
        .interrupted => |entry| .{ .user = entry.user.text, .reply = entry.assistant orelse "", .execution = entry.execution, .replay = null },
        .compacted_summary => unreachable,
    };
}

/// Estimated tokens of a whole raw turn, as `keptSteps` counts its parts.
fn turnTokens(turn: HistoryTurn, provider: ?model_provider.ProviderSelection) usize {
    const parts = turnParts(turn);
    var total = textTokens(parts.user) +| textTokens(parts.reply) +| replay_tokens(parts.replay, provider) +| 8;
    for (parts.execution.tool_steps) |step| total +|= executionStepTokens(step, provider);
    for (parts.execution.steering) |entry| {
        total +|= textTokens(entry.text);
        if (entry.assistant_prefix) |prefix| total +|= textTokens(prefix);
    }
    for (parts.execution.context_notes) |note| total +|= textTokens(note.text);
    return total;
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
    var kept = size.keptTokens();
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
/// compacted. When a turn splits, earlier steps share `kept_step_percent` of
/// `room` (clamped by `kept_tokens`), while the newest step of the turn in
/// progress, `active`, may use `room` itself (`selectRecentContext`).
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
        selectRecentContext(combined.items, kept_tokens, if (active != null) room else 0, percentOf(room, kept_step_percent), input_capacity, route, max_kept_turns);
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

/// `chosen` for a compaction the provider writes. The provider reads the
/// older part as the conversation up to the cut, so what stays after its
/// block starts with a user message, or is only the first message of the turn
/// in progress: a step kept after the block would follow a block that covers
/// it too (`tests/tla/compaction/ProviderCompaction.tla` KeepCompaction and
/// WholeCompaction). Finished turns are kept whole (`selectRecentContext`),
/// so only a cut inside the turn in progress moves: the block covers all of
/// its finished steps.
pub fn atTurnStart(
    arena: Allocator,
    history: []const HistoryTurn,
    active: ?types.AssistantHistoryTurn,
    chosen: Window,
) !Window {
    if (chosen.cut.tool_steps == 0 and chosen.cut.steering == 0) return chosen;
    const turn = active.?;
    const active_index = history_range.rawHistoryTurnCount(history);
    std.debug.assert(chosen.cut.turns == active_index);
    var combined: std.ArrayList(HistoryTurn) = .empty;
    try combined.appendSlice(arena, history);
    try combined.append(arena, .{ .assistant = turn });
    const cut: types.ContextHistoryCut = .{
        .turns = active_index,
        .tool_steps = turn.execution.tool_steps.len,
        .steering = turn.execution.steering.len,
    };
    return fromCut(arena, history, combined.items, cut, chosen.kept_tokens, chosen.kept_used);
}

/// The window that compacts nothing and keeps everything after the summary
/// where the context starts (`compactor.Request.drop_block`). Null without a
/// summary.
pub fn fromContextStart(arena: Allocator, history: []const HistoryTurn, active: ?types.AssistantHistoryTurn) !?Window {
    const start = checkpoint.contextStart(history) orelse return null;
    var combined: std.ArrayList(HistoryTurn) = .empty;
    try combined.appendSlice(arena, history);
    if (active) |turn| try combined.append(arena, .{ .assistant = turn });
    return try fromCut(arena, history, combined.items, .{ .turns = history_range.rawHistoryTurnCount(history[0..start]) }, 0, 0);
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
    // Counted for the model that wrote it, the replay makes the turn larger
    // than the kept budget, so all of it is compacted.
    const step_target = percentOf(5_990, kept_step_percent);
    const same_model: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture/model" };
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, selectRecentContext(&history, 5_990, 0, step_target, 119_808, same_model, max_kept_turns).cut);
    // Another model never receives it, so the steps are small. As the only
    // turn, its newest steps stay within the step budget and step 0 is
    // compacted, so the compaction has something to compact.
    const other_model: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "fixture/other" };
    const kept = selectRecentContext(&history, 5_990, 0, step_target, 119_808, other_model, max_kept_turns);
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 1 }, kept.cut);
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
    // Each turn's replay is past the kept budget, so none stays.
    try testing.expectEqual(@as(usize, 3), selectRecentContext(&history, 5_990, 0, 0, 119_808, same_model, max_kept_turns).cut.turns);
    // Within a budget for two of them, the two newest stay.
    const one = turnTokens(history[0], same_model);
    try testing.expectEqual(@as(usize, 1), selectRecentContext(&history, one * 2, 0, 0, 119_808, same_model, max_kept_turns).cut.turns);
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
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, selectRecentContext(&history, 100_000, 0, 0, null, selection, max_kept_turns).cut);
    // Too little room for both compacts the exchange whole, never one result
    // of it, and so does a model that could not take it.
    try testing.expectEqual(Recent{ .cut = .{ .turns = 2 } }, selectRecentContext(&history, 5000, 0, 0, null, selection, max_kept_turns));
    try testing.expectEqual(Recent{ .cut = .{ .turns = 2 } }, selectRecentContext(&history, 100_000, 0, 0, 10_000, selection, max_kept_turns));
    try testing.expectEqualStrings(body, results[0].output);
    try testing.expectEqualStrings(body, results[1].output);
}

test "retained context keeps at most the requested number of turns" {
    var history: [6]HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    // The oldest turn is always compacted.
    try testing.expectEqual(@as(usize, 1), selectRecentContext(&history, 100_000, 0, 0, null, selection, 6).cut.turns);
    try testing.expectEqual(@as(usize, 2), selectRecentContext(&history, 100_000, 0, 0, null, selection, 4).cut.turns);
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

test "the compacted text may use half the compaction point less the fixed part, and the kept turns the rest" {
    // Compaction is due at 10,000 + 80% of the 115,000 the fixed part leaves:
    // 102,000.
    const size: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 10_000 };
    try testing.expectEqual(@as(usize, 41_000), size.compactedTokens());
    try testing.expectEqual(@as(usize, 51_000), size.keptTokens());
    // A fixed part that fills the half leaves the compacted text a quarter of
    // it, and the kept turns what the due point still leaves (due at
    // 112,000).
    const crowded: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 60_000 };
    try testing.expectEqual(@as(usize, 14_000), crowded.compactedTokens());
    try testing.expectEqual(@as(usize, 38_000), crowded.keptTokens());
    // A fixed part as large as the compaction point still leaves the
    // conversation its share before compaction is due (at 120,000).
    const full: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 100_000 };
    try testing.expectEqual(@as(usize, 5_000), full.keptTokens());
    // After an overflow the rejected request bounds the compacted text, and
    // the kept turns get only the room after compaction: fx's estimate ran
    // low, so 20% of the 60,000 rejected, less the fixed part, at least a
    // quarter of it.
    const rejected: Size = .{ .compact_at_tokens = 100_000, .usable_tokens = 125_000, .fixed_tokens = 10_000, .request_tokens = 60_000, .overflow = true };
    try testing.expectEqual(@as(usize, 20_000), rejected.compactedTokens());
    try testing.expectEqual(@as(usize, 3_000), rejected.keptTokens());
    try testing.expectEqual(rejected.conversationTokens(), rejected.keptTokens());
    const unknown: Size = .{ .compact_at_tokens = null, .usable_tokens = null };
    try testing.expectEqual(std.math.maxInt(usize), unknown.compactedTokens());
    try testing.expectEqual(std.math.maxInt(usize), unknown.keptTokens());
}

test "the room after compaction is a fifth of the usable input, less the fixed part" {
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
    // The kept turns get what the compaction point leaves after the fixed
    // part and the compacted text's room.
    try testing.expectEqual(large.keptTokens(), window.kept_tokens);
    try testing.expectEqual(@as(usize, 401_200), window.kept_tokens);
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
/// provider counting a quarter more than fx. The kept turns may use about
/// 27,000 tokens; the conversation may use about 8,800 after compaction.
const long_turn_size: Size = .{
    .compact_at_tokens = 67_200,
    .usable_tokens = 84_000,
    .fixed_tokens = 5_839,
    .request_tokens = 71_197,
    .correction = .{ .estimated = 53_494, .measured = 66_650 },
};

/// The same model with instructions and tools filling 68,000 tokens: the
/// kept turns get about 2,200 tokens, less than the room after compaction,
/// about 3,400.
const crowded_turn_size: Size = .{
    .compact_at_tokens = 67_200,
    .usable_tokens = 84_000,
    .fixed_tokens = 68_000,
    .request_tokens = 71_197,
    .correction = .{ .estimated = 53_494, .measured = 66_650 },
};

test "a turn in progress whose newest step exceeds the step budget keeps only its newest step" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 15_000);
    try testing.expect(turnTokens(.{ .assistant = active }, selection) > long_turn_size.keptTokens());
    const window = (try choose(arena, &.{}, active, long_turn_size, selection, .{})).?;
    // Its newest step stays word for word; the steps before it are
    // compacted because the newest step alone exceeds the 40% share of the
    // room after compaction, even though earlier steps would fit the kept
    // turns' room.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 12 }, window.cut);
    const kept_steps = window.kept[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 1), kept_steps.len);
    try testing.expectEqualStrings("call-12", kept_steps[0].tool_calls[0].id);
    try testing.expectEqual(@as(usize, 15_000), kept_steps[0].tool_results[0].output.len);
    // A provider's block still covers every finished step of the turn.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, (try atTurnStart(arena, &.{}, active, window)).cut);
}

test "a turn in progress that fits stays whole, with the turns before it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 15_000);
    try testing.expect(turnTokens(.{ .assistant = active }, selection) < two_hundred_k.keptTokens());
    const history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("old request") }, .assistant = @constCast("old answer") } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent answer") } },
    };
    const window = (try choose(arena, &history, active, two_hundred_k, selection, .{})).?;
    // The oldest turn is compacted; the recent one and all 13 steps stay.
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, window.cut);
    try testing.expectEqual(@as(usize, 2), window.kept.len);
    try testing.expectEqual(@as(usize, 13), window.kept[1].assistant.execution.tool_steps.len);
    // A provider's block keeps the same.
    try testing.expectEqual(window.cut, (try atTurnStart(arena, &history, active, window)).cut);
}

test "the newest step of a turn in progress stays when it fits the room after compaction, though not the kept turns' room" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 9_000);
    const newest = executionStepTokens(active.execution.tool_steps[12], selection);
    try testing.expect(newest > crowded_turn_size.keptTokens());
    try testing.expect(newest < crowded_turn_size.conversationTokens());
    const window = (try choose(arena, &.{}, active, crowded_turn_size, selection, .{})).?;
    // The steps before it are compacted, since the kept turns' room is used
    // up; the newest step stays word for word.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 12 }, window.cut);
    try testing.expect(window.splitsLastTurn());
    const kept_steps = window.kept[0].assistant.execution.tool_steps;
    try testing.expectEqual(@as(usize, 1), kept_steps.len);
    try testing.expectEqualStrings("call-12", kept_steps[0].tool_calls[0].id);
    try testing.expectEqual(@as(usize, 9_000), kept_steps[0].tool_results[0].output.len);
    try testing.expect(window.kept_used >= newest and window.kept_used > window.kept_tokens);
    // A provider's block still covers every finished step of the turn.
    const provider = try atTurnStart(arena, &.{}, active, window);
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, provider.cut);
    // So does a compaction that keeps nothing.
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, (try chooseEverything(arena, &.{}, active, crowded_turn_size, selection)).?.cut);
}

test "the newest step of a turn in progress past the room after compaction is compacted, as before" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const active = try openTurnOfReads(arena, 40_000);
    try testing.expect(executionStepTokens(active.execution.tool_steps[12], selection) > crowded_turn_size.conversationTokens());
    const window = (try choose(arena, &.{}, active, crowded_turn_size, selection, .{})).?;
    try testing.expectEqual(types.ContextHistoryCut{ .tool_steps = 13 }, window.cut);
    try testing.expectEqual(@as(usize, 0), window.kept_used);
    // Never shortened: the step is compacted whole.
    try testing.expectEqual(@as(usize, 40_000), active.execution.tool_steps[12].tool_results[0].output.len);
}

test "only the newest step of a turn in progress gets the room after compaction, not a finished turn's" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const finished = try openTurnOfReads(arena, 9_000);
    const history = [_]HistoryTurn{ .{ .assistant = .{ .user = .{ .text = @constCast("old request") }, .assistant = @constCast("old answer") } }, .{ .assistant = finished } };
    const window = (try choose(arena, &history, null, crowded_turn_size, selection, .{})).?;
    // The finished turn is past the kept turns' room, so it is compacted
    // whole.
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 2 }, window.cut);
}

fn uniformToolSteps(arena: Allocator, count: usize, output: []const u8) ![]types.ToolExecutionStep {
    const steps = try arena.alloc(types.ToolExecutionStep, count);
    for (steps, 0..) |*step, index| {
        const id = try arena.print("step-{d}", .{index});
        const calls = try arena.alloc(types.ToolCall, 1);
        calls[0] = .{ .id = id, .name = "read_file", .arguments_json = "{}" };
        const results = try arena.alloc(types.PersistedToolResult, 1);
        results[0] = .{
            .tool_call_id = id,
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast(output),
            .output_bytes = output.len,
            .stored_output_bytes = output.len,
        };
        step.* = .{ .tool_calls = calls, .tool_results = results };
    }
    return steps;
}

fn roomForStepBudget(budget: usize) usize {
    return @divCeil(budget * 100, 40);
}

test "compaction step tail keeps multiple recent steps within 40 percent of room on a later active turn" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = text_utils.repeat("step output token ", 150);
    const steps = try uniformToolSteps(arena, 6, body);
    const step_cost = executionStepTokens(steps[0], selection);
    for (steps) |step| try testing.expectEqual(step_cost, executionStepTokens(step, selection));
    const active = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("inspect each file") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
    const base = textTokens(active.user.text) + 8;
    const whole = turnTokens(.{ .assistant = active }, selection);
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("earlier request") },
        .assistant = @constCast("earlier answer"),
    } }};
    // Both target and full room can hold 5 of 6 steps, while 40% of room holds
    // exactly 3 steps plus turn base.
    const want_three = base + 3 * step_cost;
    const room = roomForStepBudget(want_three);
    const target = whole - 1;
    try testing.expect(percentOf(room, 40) == want_three);
    try testing.expect(base + 5 * step_cost <= target);
    try testing.expect(base + 5 * step_cost <= room);
    const kept_three = try split(arena, &history, active, target, room, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1, .tool_steps = 3 }, kept_three.cut);
    try testing.expectEqual(want_three, kept_three.kept_used);
    try testing.expectEqual(@as(usize, 3), kept_three.kept[0].assistant.execution.tool_steps.len);
    // One fewer token in the 40% share drops the third-newest step.
    try testing.expect(percentOf(room - 1, 40) == want_three - 1);
    const kept_two = try split(arena, &history, active, target, room - 1, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1, .tool_steps = 4 }, kept_two.cut);
    try testing.expectEqual(base + 2 * step_cost, kept_two.kept_used);
    // Public `choose` applies the same 40% share of `conversationTokens`.
    const size: Size = .{
        .compact_at_tokens = room * 2,
        .usable_tokens = room * 5,
        .fixed_tokens = 0,
        .request_tokens = room * 2,
    };
    const more_steps = try uniformToolSteps(arena, 9, body);
    const large_active = types.AssistantHistoryTurn{
        .user = active.user,
        .assistant = active.assistant,
        .execution = .{ .tool_steps = more_steps },
    };
    try testing.expect(turnTokens(.{ .assistant = large_active }, selection) > size.keptTokens());
    const chosen = (try choose(arena, &history, large_active, size, selection, .{})).?;
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1, .tool_steps = 6 }, chosen.cut);
    try testing.expectEqual(want_three, chosen.kept_used);
}

test "compaction step tail guards step zero on a lone turn and omits open boost when finished" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = text_utils.repeat("lone turn data ", 120);
    const steps = try uniformToolSteps(arena, 4, body);
    const step_cost = executionStepTokens(steps[0], selection);
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("work alone") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
    const base = textTokens(turn.user.text) + 8;
    const huge = base + 20 * step_cost;
    // Active lone turn: even when every step fits 40% of room, step 0 stays in `older`.
    const active_all = try split(arena, &.{}, turn, huge, roomForStepBudget(huge), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 1 }, active_all.cut);
    try testing.expectEqual(base + 3 * step_cost, active_all.kept_used);
    try testing.expectEqual(@as(usize, 1), active_all.older[0].assistant.execution.tool_steps.len);
    // Active lone turn with room for 2 steps stops at the 40% share.
    const active_two = try split(arena, &.{}, turn, huge, roomForStepBudget(base + 2 * step_cost), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2 }, active_two.cut);
    try testing.expectEqual(base + 2 * step_cost, active_two.kept_used);
    // Finished lone turn: keeps the bounded suffix and still stops before step 0.
    const history = [_]HistoryTurn{.{ .assistant = turn }};
    const finished_all = try split(arena, &history, null, huge, roomForStepBudget(huge), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 1 }, finished_all.cut);
    try testing.expectEqual(base + 3 * step_cost, finished_all.kept_used);
    // Finished lone turn does not receive the open-turn room boost on its newest step.
    const tight_target = base + step_cost - 1;
    const wide_room = base + 3 * step_cost;
    const finished_tight = try split(arena, &history, null, tight_target, wide_room, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 1 }, finished_tight.cut);
    try testing.expectEqual(@as(usize, 0), finished_tight.kept_used);
    const active_tight = try split(arena, &.{}, turn, tight_target, wide_room, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 3 }, active_tight.cut);
    // Boundary length of 2 steps still compacts step 0.
    var pair_turn = turn;
    pair_turn.execution.tool_steps = steps[0..2];
    const pair_kept = try split(arena, &.{.{ .assistant = pair_turn }}, null, huge, roomForStepBudget(huge), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 1 }, pair_kept.cut);
}

test "compaction step tail stops before an earlier step that reaches input capacity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try uniformToolSteps(arena, 4, text_utils.repeat("cap check ", 120));
    const step_cost = executionStepTokens(steps[0], selection);
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("stay under capacity") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
    const base = textTokens(turn.user.text) + 8;
    const three_cost = base + 3 * step_cost;
    const huge = base + 20 * step_cost;
    const at_cap = try split(arena, &.{}, turn, huge, roomForStepBudget(huge), three_cost, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2 }, at_cap.cut);
    try testing.expectEqual(base + 2 * step_cost, at_cap.kept_used);
    const above_cap = try split(arena, &.{}, turn, huge, roomForStepBudget(huge), three_cost + 1, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 1 }, above_cap.cut);
    try testing.expectEqual(three_cost, above_cap.kept_used);
}

test "compaction step tail accumulates steering and context notes while charging turn base once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try uniformToolSteps(arena, 4, "short output");
    var steering = [_]types.PersistedSteering{
        .{ .text = @constCast(text_utils.repeat("steer0 ", 200)), .after_tool_step_count = 0 },
        .{ .text = @constCast(text_utils.repeat("steer2 ", 40)), .assistant_prefix = @constCast(text_utils.repeat("prefix2 ", 30)), .after_tool_step_count = 2 },
        .{ .text = @constCast(text_utils.repeat("steer3 ", 25)), .after_tool_step_count = 3 },
        .{ .text = @constCast(text_utils.repeat("steer4 ", 15)), .after_tool_step_count = 4 },
    };
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast(text_utils.repeat("note0 ", 200)), .after_tool_step_count = 0 },
        .{ .text = @constCast(text_utils.repeat("note1 ", 100)), .after_tool_step_count = 1 },
        .{ .text = @constCast(text_utils.repeat("note2 ", 35)), .after_tool_step_count = 2 },
        .{ .text = @constCast(text_utils.repeat("note3 ", 20)), .after_tool_step_count = 3 },
    };
    const replay = types.ProviderReplay{
        .source = selection,
        .parts_json = text_utils.repeat("replay ", 200),
    };
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast(text_utils.repeat("user prompt ", 80)) },
        .assistant = @constCast(text_utils.repeat("reply text ", 60)),
        .provider_replay = replay,
        .execution = .{ .tool_steps = steps, .steering = &steering, .context_notes = &notes },
    };
    const base = textTokens(turn.user.text) + textTokens(turn.assistant) + replay_tokens(replay, selection) + 8;
    const cost_3 = base + executionStepTokens(steps[3], selection) +
        textTokens(steering[2].text) + textTokens(steering[3].text) +
        textTokens(notes[3].text);
    const cost_2 = cost_3 + executionStepTokens(steps[2], selection) +
        textTokens(steering[1].text) + textTokens(steering[1].assistant_prefix.?) +
        textTokens(notes[2].text);
    const cost_1 = cost_2 + executionStepTokens(steps[1], selection) +
        textTokens(notes[1].text);
    // Double-charging `base` on step 2 would exceed `cost_2`.
    try testing.expect(cost_2 < cost_3 + base);
    const huge = cost_1 * 4;
    // One token under `cost_2` keeps only step 3.
    const only_three = try split(arena, &.{}, turn, huge, roomForStepBudget(cost_2 - 1), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 3, .steering = 2 }, only_three.cut);
    try testing.expectEqual(cost_3, only_three.kept_used);
    // Exact `cost_2` keeps steps 2 and 3, steering 1..3, and notes 2..3.
    const exact_two = try split(arena, &.{}, turn, huge, roomForStepBudget(cost_2), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2, .steering = 1 }, exact_two.cut);
    try testing.expectEqual(cost_2, exact_two.kept_used);
    try testing.expectEqual(@as(usize, 3), exact_two.kept[0].assistant.execution.steering.len);
    try testing.expectEqual(@as(usize, 2), exact_two.kept[0].assistant.execution.context_notes.len);
    // One token under `cost_1` rejects step 1 because its note at boundary 1 pushes over budget.
    const before_one = try split(arena, &.{}, turn, huge, roomForStepBudget(cost_1 - 1), null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2, .steering = 1 }, before_one.cut);
    try testing.expectEqual(cost_2, before_one.kept_used);
}

test "compaction step tail clamps earlier steps to target when below 40 percent of room" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try uniformToolSteps(arena, 5, text_utils.repeat("clamp data ", 120));
    const step_cost = executionStepTokens(steps[0], selection);
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("clamp earlier steps") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
    const base = textTokens(turn.user.text) + 8;
    const room = roomForStepBudget(base + 10 * step_cost);
    const target_two = base + 2 * step_cost;
    try testing.expect(target_two < percentOf(room, 40));
    const kept_two = try split(arena, &.{}, turn, target_two, room, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 3 }, kept_two.cut);
    try testing.expectEqual(target_two, kept_two.kept_used);
    const kept_one = try split(arena, &.{}, turn, target_two - 1, room, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 4 }, kept_one.cut);
    try testing.expectEqual(base + step_cost, kept_one.kept_used);
}

test "compaction step tail allows the newest step up to the larger of target and room" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps = try uniformToolSteps(arena, 3, "tiny");
    const big_body = text_utils.repeat("large newest step ", 400);
    steps[2].tool_results[0].output = @constCast(big_body);
    steps[2].tool_results[0].output_bytes = big_body.len;
    steps[2].tool_results[0].stored_output_bytes = big_body.len;
    const turn = types.AssistantHistoryTurn{
        .user = .{ .text = @constCast("keep newest") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps },
    };
    const base = textTokens(turn.user.text) + 8;
    const newest_cost = base + executionStepTokens(steps[2], selection);
    // Allowed up to full `room` even when larger than both `target` and 40% of `room`.
    try testing.expect(newest_cost > percentOf(newest_cost, 40));
    const by_room = try split(arena, &.{}, turn, 10, newest_cost, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2 }, by_room.cut);
    try testing.expectEqual(newest_cost, by_room.kept_used);
    const over_room = try split(arena, &.{}, turn, 10, newest_cost - 1, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 3 }, over_room.cut);
    try testing.expectEqual(@as(usize, 0), over_room.kept_used);
    // Allowed up to `target` when `target` exceeds `room`, while still rejecting earlier steps.
    const by_target = try split(arena, &.{}, turn, newest_cost, 100, null, selection);
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 0, .tool_steps = 2 }, by_target.cut);
    try testing.expectEqual(newest_cost, by_target.kept_used);
}

/// `count` finished turns, each one read whose result is `result_bytes`
/// long, then a turn in progress with one small read. Arena-owned.
fn turnsOfReads(arena: Allocator, count: usize, result_bytes: usize) !struct { history: []HistoryTurn, active: types.AssistantHistoryTurn } {
    const history = try arena.alloc(HistoryTurn, count);
    for (history, 0..) |*turn, index| {
        const id = try arena.print("read-{d}", .{index});
        const body = try arena.alloc(u8, result_bytes);
        for (body, 0..) |*byte, at| byte.* = if (at % 7 == 6) ' ' else 'r';
        const calls = try arena.alloc(types.ToolCall, 1);
        calls[0] = .{ .id = id, .name = "read_file", .arguments_json = "{}" };
        const results = try arena.alloc(types.PersistedToolResult, 1);
        results[0] = .{ .tool_call_id = id, .tool_name = @constCast("read_file"), .status = .success, .output = body, .output_bytes = body.len, .stored_output_bytes = body.len };
        const steps = try arena.alloc(types.ToolExecutionStep, 1);
        steps[0] = .{ .tool_calls = calls, .tool_results = results };
        turn.* = .{ .assistant = .{ .user = .{ .text = try arena.print("TURN {d}: read the next file", .{index + 1}) }, .assistant = @constCast("Read it."), .execution = .{ .tool_steps = steps } } };
    }
    const calls = try arena.alloc(types.ToolCall, 1);
    calls[0] = .{ .id = "read-now", .name = "read_file", .arguments_json = "{}" };
    const results = try arena.alloc(types.PersistedToolResult, 1);
    results[0] = .{ .tool_call_id = @constCast("read-now"), .tool_name = @constCast("read_file"), .status = .success, .output = @constCast("checksum=1B808"), .output_bytes = 14, .stored_output_bytes = 14 };
    const steps = try arena.alloc(types.ToolExecutionStep, 1);
    steps[0] = .{ .tool_calls = calls, .tool_results = results };
    return .{ .history = history, .active = .{ .user = .{ .text = @constCast("TURN now: read the next file") }, .assistant = @constCast(""), .execution = .{ .tool_steps = steps } } };
}

/// The live setup of `docs`' kept-thinking runs: a 200,000-token window with
/// 16,000 for output, compacting at 80% of the 184,000 usable, a fixed part
/// of 7,100, at a request of 150,000.
const two_hundred_k: Size = .{ .compact_at_tokens = 147_200, .usable_tokens = 184_000, .fixed_tokens = 7_100, .request_tokens = 150_000 };

test "a compaction keeps the 4 latest turns unchanged while the request after it stays below the compaction point" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Turns of 10,000 to 13,000 tokens, as measured live.
    const session = try turnsOfReads(arena, 11, 40_000);
    const turn_tokens = executionStepTokens(session.history[0].assistant.execution.tool_steps[0], selection);
    try testing.expect(turn_tokens > 10_000 and turn_tokens < 13_000);
    const window = (try choose(arena, session.history, session.active, two_hundred_k, selection, .{})).?;
    // The three newest finished turns and the turn in progress stay whole.
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 8 }, window.cut);
    try testing.expectEqual(@as(usize, 4), window.kept.len);
    try testing.expectEqual(@as(usize, 3), window.retained_history.len);
    // The request after compaction stays below the compaction point, the
    // compacted text getting its whole room.
    try testing.expect(two_hundred_k.fixed_tokens.? + two_hundred_k.compactedTokens() + window.kept_used < two_hundred_k.compact_at_tokens.?);
    // A provider's block keeps the same turns after it.
    try testing.expectEqual(window.cut, (try atTurnStart(arena, session.history, session.active, window)).cut);
}

test "when the 4 latest turns do not fit, the oldest of them is compacted first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Turns of about 26,000 tokens: three finished ones would pass the room
    // the compaction point leaves, so two stay with the turn in progress.
    const session = try turnsOfReads(arena, 11, 90_000);
    const turn_tokens = turnTokens(session.history[0], selection);
    try testing.expect(turn_tokens * 2 < two_hundred_k.keptTokens() and turn_tokens * 3 > two_hundred_k.keptTokens());
    const window = (try choose(arena, session.history, session.active, two_hundred_k, selection, .{})).?;
    try testing.expectEqual(types.ContextHistoryCut{ .turns = 9 }, window.cut);
    try testing.expectEqual(@as(usize, 3), window.kept.len);
    // A turn is kept whole or not at all, never from a step inside it.
    try testing.expectEqual(@as(usize, 0), window.cut.tool_steps);
}

test "a fixed part past the compaction share still leaves the kept turns the room before compaction is due again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Compacting at 10% of 36,800 usable tokens, with instructions and tools
    // of 4,659: compaction is due again once the conversation fills 10% of
    // the 32,141 they leave.
    const crowded: Size = .{ .compact_at_tokens = 3_680, .usable_tokens = 36_800, .fixed_tokens = 4_659, .request_tokens = 9_959 };
    const limit = crowded.afterLimit();
    var at_limit = crowded;
    at_limit.request_tokens = limit;
    try testing.expect(at_limit.due());
    at_limit.request_tokens = limit - 1;
    try testing.expect(!at_limit.due());
    try testing.expect(crowded.keptTokens() > 2_000);
    var history: [5]HistoryTurn = undefined;
    for (&history) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("TURN: continue") }, .assistant = @constCast("Done.") } };
    const active: types.AssistantHistoryTurn = .{ .user = .{ .text = @constCast("TURN: continue") }, .assistant = @constCast("") };
    const window = (try choose(arena, &history, active, crowded, selection, .{})).?;
    // The small latest turns stay: three finished and the turn in progress.
    try testing.expectEqual(@as(usize, 4), window.kept.len);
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
