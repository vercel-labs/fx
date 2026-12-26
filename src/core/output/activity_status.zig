const std = @import("std");
const types = @import("../shared/types.zig");

pub const StreamState = types.StreamState;
const compaction_activity = @import("compaction_activity.zig");
const turn_clock = @import("turn_clock.zig");
const ActivityProjection = @import("activity_runtime.zig").ActivityProjection;

/// A compaction's own clock, which starts at zero whatever started it. The
/// turn clock holds still meanwhile (`syncWaitingClock`), so the turn goes on
/// from the time it showed before compaction began.
pub fn compactionClock(operation: compaction_activity.Operation) StreamState {
    return .{ .turn_started_ms = turn_clock.compactionMarks(operation).started_ms };
}

/// Borrows either static feedback or the caller's label buffer.
pub fn compactionProjection(
    buf: []u8,
    snapshot: compaction_activity.Snapshot,
    now_ms: i64,
) ActivityProjection {
    const op = snapshot.operation orelse return .none;
    if (!op.visible(now_ms)) return .none;
    const label: []const u8, const percent: ?u8 = switch (op.phase) {
        .preparing, .running => .{ "• Compacting", op.percent() },
        .stopping => .{ "• Stopping compaction", null },
        .terminal => |feedback| return .{ .turn_thinking = .{
            .label = compactionFeedbackLabel(feedback),
            .tone = switch (feedback.outcome) {
                .failed => .danger,
                .busy => .warning,
                .succeeded, .no_op, .cancelled => .neutral,
            },
        } },
    };
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(label) catch return .{ .turn_thinking = .{ .label = label } };
    if (percent) |value| out.print(" {d}%", .{value}) catch return .{ .turn_thinking = .{ .label = label } };
    appendTurnElapsedSuffix(&out, compactionClock(op), now_ms) catch return .{ .turn_thinking = .{ .label = out.buffered() } };
    return .{ .turn_thinking = .{ .label = out.buffered() } };
}

/// The transcript line a successful compaction leaves, with the time its row
/// showed last, such as `Context compacted (2m10s)`. Null for any other
/// outcome, and when `buf` cannot hold the whole line.
pub fn compactionDoneNotice(buf: []u8, op: compaction_activity.Operation) ?[]const u8 {
    const feedback = switch (op.phase) {
        .terminal => |value| value,
        .preparing, .running, .stopping => return null,
    };
    if (feedback.outcome != .succeeded) return null;
    const seconds = turn_clock.seconds(turn_clock.compactionMarks(op), op.settled_at_ms) orelse return null;
    return compactionDoneText(buf, seconds);
}

/// The words of a finished compaction's line for `seconds` of its time, such as
/// `Context compacted (2m10s)`. The terminal's line and ACP's done notice both
/// use it, so the words have one owner. Null when `buf` cannot hold the line.
pub fn compactionDoneText(buf: []u8, seconds: i64) ?[]const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll("Context compacted (") catch return null;
    writeElapsed(&out, seconds) catch return null;
    out.writeByte(')') catch return null;
    return out.buffered();
}

fn compactionFailureMessage(feedback: compaction_activity.Feedback, comptime retry_hint: bool) []const u8 {
    if (feedback.publication == .uncertain)
        return "Compaction could not confirm saved context. Reopen the session before retrying.";
    if (feedback.publication == .committed)
        return "Compaction saved context, but could not finish. Reopen the session before retrying.";
    if (feedback.err) |err| {
        switch (err) {
            error.CompactionAuthenticationRejected, error.ContextCompactionUnavailable => return if (retry_hint)
                "Compaction was not started. Check authentication and try /compact again."
            else
                "Compaction was not started. Check authentication.",
            error.ContextCapacityExceeded => return "Context is too large to compact. Choose a model with a larger context window.",
            // The summary request never reached the provider, so no other
            // model was asked either (`compactor/model.zig` summarizeWith).
            error.SummaryUnreachable => return if (retry_hint)
                "Compaction failed: fx couldn't reach the provider. Check your connection and try /compact again."
            else
                "Compaction failed: fx couldn't reach the provider. Check your connection.",
            else => {},
        }
    }
    return if (feedback.stage == .preparation)
        (if (retry_hint) "Compaction was not started. Try /compact again." else "Compaction was not started.")
    else
        (if (retry_hint) "Compaction failed. Try /compact again." else "Compaction failed.");
}

/// A failed compaction's error text without the terminal's `/compact` advice,
/// for surfaces such as ACP `compaction_update`.
pub fn compactionFailureText(feedback: compaction_activity.Feedback) []const u8 {
    return compactionFailureMessage(feedback, false);
}

/// What a finished compaction says to the person, the same in the terminal
/// app and over ACP.
pub fn compactionFeedbackLabel(feedback: compaction_activity.Feedback) []const u8 {
    if (feedback.stopped_by_hook) return "";
    if (feedback.declined) return "Compaction cancelled.";
    if (feedback.publication == .uncertain or feedback.publication == .committed)
        return compactionFailureMessage(feedback, true);
    return switch (feedback.outcome) {
        .succeeded => "",
        .no_op => "No context to compact.",
        .busy => "Wait for the active work to finish before compacting context.",
        .cancelled => "Compaction cancelled. Try /compact again when ready.",
        .failed => compactionFailureMessage(feedback, true),
    };
}

test "compaction feedback distinguishes authentication and capacity from other setup failures" {
    try std.testing.expectEqualStrings(
        "Compaction was not started. Check authentication and try /compact again.",
        compactionFeedbackLabel(compaction_activity.failure(error.CompactionAuthenticationRejected, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction was not started. Check authentication.",
        compactionFailureText(compaction_activity.failure(error.CompactionAuthenticationRejected, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction was not started. Check authentication.",
        compactionFailureText(compaction_activity.failure(error.ContextCompactionUnavailable, .summary, false)),
    );
    try std.testing.expectEqualStrings(
        "Context is too large to compact. Choose a model with a larger context window.",
        compactionFailureText(compaction_activity.failure(error.ContextCapacityExceeded, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction was not started.",
        compactionFailureText(compaction_activity.failure(error.OutOfMemory, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction failed.",
        compactionFailureText(compaction_activity.failure(error.Timeout, .summary, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction could not confirm saved context. Reopen the session before retrying.",
        compactionFailureText(compaction_activity.failure(error.SessionPersistenceUncertain, .publication, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction saved context, but could not finish. Reopen the session before retrying.",
        compactionFailureText(.{ .outcome = .failed, .stage = .publication, .publication = .committed }),
    );
    var state: compaction_activity.State = .{};
    var buf: [64]u8 = undefined;
    var words: [64]u8 = undefined;
    const id = state.begin(.automatic, 1, 1_000);
    state.running(id, .summary);
    state.settle(id, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed }, 131_400);
    try std.testing.expectEqualStrings(
        compactionDoneNotice(&buf, state.snapshot.operation.?).?,
        compactionDoneText(&words, 130).?,
    );
    try std.testing.expectEqualStrings("Context compacted (1h2m3s)", compactionDoneText(&words, 3723).?);
    var small: [8]u8 = undefined;
    try std.testing.expect(compactionDoneText(&small, 12) == null);
    try std.testing.expectEqualStrings(
        "Context is too large to compact. Choose a model with a larger context window.",
        compactionFeedbackLabel(compaction_activity.failure(error.ContextCapacityExceeded, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction was not started. Try /compact again.",
        compactionFeedbackLabel(compaction_activity.failure(error.OutOfMemory, .preparation, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction failed: fx couldn't reach the provider. Check your connection and try /compact again.",
        compactionFeedbackLabel(compaction_activity.failure(error.SummaryUnreachable, .summary, false)),
    );
    try std.testing.expectEqualStrings(
        "Compaction failed: fx couldn't reach the provider. Check your connection.",
        compactionFailureText(compaction_activity.failure(error.SummaryUnreachable, .summary, false)),
    );
    try std.testing.expectEqualStrings("Compaction failed. Try /compact again.", compactionFeedbackLabel(compaction_activity.failure(error.ModelFailed, .summary, false)));
    // The compactor refuses a credential its provider does not take, which
    // another try cannot change (`compactor.compact`).
    try std.testing.expectEqualStrings(
        "Compaction was not started. Check authentication and try /compact again.",
        compactionFeedbackLabel(compaction_activity.failure(error.ContextCompactionUnavailable, .summary, false)),
    );
}

test "a compaction stopped by a PreCompact hook has no label, and a plain no-op keeps its own" {
    try std.testing.expectEqualStrings("", compactionFeedbackLabel(.{ .outcome = .no_op, .stopped_by_hook = true }));
    try std.testing.expectEqualStrings("No context to compact.", compactionFeedbackLabel(.{ .outcome = .no_op }));
    // The compactor found no turns to compact (`compactor.compact`), the same
    // as a compaction that chose none.
    try std.testing.expectEqualStrings("No context to compact.", compactionFeedbackLabel(compaction_activity.failure(error.NothingToCompact, .summary, false)));
}

test "a /compact the person answered No to says it was cancelled, with no try-again" {
    try std.testing.expectEqualStrings("Compaction cancelled.", compactionFeedbackLabel(.{ .outcome = .no_op, .declined = true }));
}

const ActivityPart = struct {
    count: usize,
    singular: []const u8,
    plural: []const u8,
    verb: []const u8,
};

fn streamStatusVerb(stream: StreamState) []const u8 {
    return switch (stream.last_activity_kind orelse return "thinking") {
        .list => "listing",
        .read => "reading",
        .write => "writing",
        .edit => "editing",
        .command => "running",
        .subagent => "delegating",
        .open => "opening",
        .ask => "asking",
        .mcp => "calling",
    };
}

/// The phase the activity row shows when `next` arrives while it shows
/// `shown`. Each step after a step that ran tools begins as working, before
/// its model shows anything; the row keeps Running until the model thinks,
/// writes, or calls again, so a burst of calls never flips Running, Working,
/// Running (`tests/tla/activity_row/ActivityRow.tla` NoWorkingInBurst).
pub fn shownTurnPhase(shown: types.TurnPhase, next: types.TurnPhase) types.TurnPhase {
    const shows_running = shown == .running or shown == .waiting_for_subagent;
    if (next == .working and shows_running) return shown;
    return next;
}

pub fn markedTurnPhaseLabel(phase: types.TurnPhase) []const u8 {
    return switch (phase) {
        .working => "• Working",
        .thinking => "• Thinking",
        .generating => "• Generating",
        .running, .waiting_for_subagent => "• Running",
    };
}

pub fn formatHeldBlockLabel(buf: []u8, held: types.HeldBlockProgress) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    switch (held.kind) {
        .code => {
            if (held.lines == 0) {
                out.writeAll("• Writing code") catch return "• Writing code";
            } else if (held.lines == 1) {
                out.writeAll("• Writing code… 1 line") catch return "• Writing code";
            } else {
                out.print("• Writing code… {d} lines", .{held.lines}) catch return "• Writing code";
            }
        },
        .table => {
            if (held.lines == 0) {
                out.writeAll("• Writing table") catch return "• Writing table";
            } else if (held.lines == 1) {
                out.writeAll("• Writing table… 1 row") catch return "• Writing table";
            } else {
                out.print("• Writing table… {d} rows", .{held.lines}) catch return "• Writing table";
            }
        },
    }
    return out.buffered();
}

pub fn buildTurnLabel(buf: []u8, stream: StreamState, now_ms: i64) ?[]const u8 {
    if (stream.last_activity_kind != null) return null;
    var out: std.Io.Writer = .fixed(buf);
    var held_buf: [64]u8 = undefined;
    const marked_phase = if (stream.phase == .generating and stream.held_block != null)
        formatHeldBlockLabel(&held_buf, stream.held_block.?)
    else
        markedTurnPhaseLabel(stream.phase);
    out.writeAll(marked_phase) catch return marked_phase;
    appendTurnElapsedSuffix(&out, stream, now_ms) catch return out.buffered();
    appendTurnTokenSuffix(&out, stream) catch return out.buffered();
    return out.buffered();
}

/// The activity row while a prompt or a switch the person started waits to
/// start, such as `• Working (2s)`, on `clock` from its Enter: one word for
/// every setup wait fx does on its own. Borrows `buf`.
pub fn waitingProjection(buf: []u8, clock: turn_clock.Marks, now_ms: i64) ActivityProjection {
    const stream = waitingStream(clock);
    const label = buildTurnLabel(buf, stream, now_ms) orelse markedTurnPhaseLabel(.working);
    return .{ .turn_thinking = .{ .label = label, .tone = .live } };
}

/// `clock` as a working turn's stream, which the row and its blink read.
pub fn waitingStream(clock: turn_clock.Marks) StreamState {
    return .{ .active = true, .turn_started_ms = clock.started_ms, .waiting_since_ms = clock.waiting_since_ms };
}

/// When a waiting row on `clock` next looks different after `now_ms`: its
/// bullet's next edge, on the blink's beat from the clock's start, which is
/// also when its seconds change. Null while the clock holds still or before
/// it starts, when the row has nothing to move.
pub fn nextBeatMs(clock: turn_clock.Marks, now_ms: i64) ?i64 {
    if (clock.started_ms <= 0 or clock.waiting_since_ms > 0) return null;
    if (now_ms < clock.started_ms) return clock.started_ms;
    const edges_passed = @divFloor(now_ms - clock.started_ms, activity_blink_half_period_ms);
    return clock.started_ms + (edges_passed + 1) * activity_blink_half_period_ms;
}

pub const activity_blink_half_period_ms: i64 = 500;
/// One displayed second of an activity clock spans exactly one on/off blink
/// period, so the marker relights when the seconds digit advances.
pub const activity_clock_ms_per_second: i64 = 2 * activity_blink_half_period_ms;
comptime {
    // The turn and compaction clocks count seconds in `turn_clock.zig`.
    std.debug.assert(activity_clock_ms_per_second == std.time.ms_per_s);
}

fn turnMarks(stream: StreamState) turn_clock.Marks {
    return .{ .started_ms = stream.turn_started_ms, .waiting_since_ms = stream.waiting_since_ms };
}

/// Whole seconds the turn clock of `stream` shows at `now_ms`, or null when
/// no turn is timed (`turn_clock.seconds`).
pub fn turnSeconds(stream: StreamState, now_ms: i64) ?i64 {
    return turn_clock.seconds(turnMarks(stream), now_ms);
}

/// Marker visibility locked to the elapsed counter's clock: on for the first
/// half of every elapsed second, so the marker relights exactly when the
/// seconds digit advances. Steady on while waiting on user input (a frozen
/// clock would otherwise strand the marker dark). Null when no turn is being
/// timed.
pub fn activityBlinkVisible(stream: StreamState, now_ms: i64) ?bool {
    if (stream.turn_started_ms <= 0 or now_ms < stream.turn_started_ms) return null;
    if (stream.waiting_since_ms > 0) return true;
    const half_periods = @divTrunc(now_ms - stream.turn_started_ms, activity_blink_half_period_ms);
    return @mod(half_periods, 2) == 0;
}

fn appendTurnElapsedSuffix(writer: *std.Io.Writer, stream: StreamState, now_ms: i64) !void {
    // A wall clock that stepped back behind the start shows (0s): the row
    // never shows a word with no clock once one runs.
    const seconds = turnSeconds(stream, now_ms) orelse if (stream.turn_started_ms > 0) 0 else return;
    try writer.writeAll(" (");
    try writeElapsed(writer, seconds);
    try writer.writeByte(')');
}

/// Formats an elapsed duration as `1h2m3s`, dropping leading units that are
/// zero so short turns stay `5s` while long ones read `18m0s` instead of a
/// wall of seconds.
pub fn writeElapsed(writer: *std.Io.Writer, seconds: i64) !void {
    const secs = @mod(seconds, 60);
    const total_minutes = @divTrunc(seconds, 60);
    const mins = @mod(total_minutes, 60);
    const hours = @divTrunc(total_minutes, 60);
    if (hours > 0) {
        try writer.print("{d}h{d}m{d}s", .{ hours, mins, secs });
    } else if (mins > 0) {
        try writer.print("{d}m{d}s", .{ mins, secs });
    } else {
        try writer.print("{d}s", .{secs});
    }
}

/// Keeps the turn clock honest while the turn waits, on user input (an
/// approval or a question) or on a compaction (`turn_clock.waits`): the clock
/// freezes when the wait begins, and when it ends the whole wait is excluded
/// by moving turn_started_ms forward. Call whenever the waiting state may
/// have changed.
pub fn syncWaitingClock(stream: *StreamState, waiting: bool, now_ms: i64) void {
    const marks = turn_clock.sync(turnMarks(stream.*), stream.active, waiting, now_ms);
    stream.turn_started_ms = marks.started_ms;
    stream.waiting_since_ms = marks.waiting_since_ms;
}

// Width of the "• " marker every other activity row carries.
const marker_indent = "  ";

// The completed turn summary occupies the same marker column without retaining
// the active phase label or blink.
pub fn buildCompletedTurnLabel(buf: []u8, stream: StreamState) []const u8 {
    const progress = stream.token_progress;
    if (progress.input_tokens == 0 and progress.output_tokens == 0) return marker_indent;
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(marker_indent) catch return marker_indent;
    writeTokenProgress(&out, progress) catch return out.buffered();
    return out.buffered();
}

pub fn buildProgressLabel(buf: []u8, stream: StreamState) ?[]const u8 {
    if (!stream.active) return null;
    return buildThinkingLabelFull(buf, stream);
}

fn buildThinkingLabelFull(buf: []u8, stream: StreamState) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    out.writeAll(streamStatusVerb(stream)) catch return streamStatusVerb(stream);

    const parts = activityParts(stream);
    if (!hasActivityParts(&parts)) {
        appendTurnTokenSuffix(&out, stream) catch return out.buffered();
        return out.buffered();
    }

    out.writeAll(" | ") catch return out.buffered();

    var first = true;
    for (parts) |part| {
        if (part.count == 0) continue;
        writeActivityPart(&out, &first, part) catch return out.buffered();
    }

    appendTurnTokenSuffix(&out, stream) catch return out.buffered();
    return out.buffered();
}

fn activityParts(stream: StreamState) [8]ActivityPart {
    return .{
        .{ .count = stream.read_count, .singular = "file", .plural = "files", .verb = "read" },
        .{ .count = stream.list_count, .singular = "directory", .plural = "directories", .verb = "listed" },
        .{ .count = stream.write_count, .singular = "file", .plural = "files", .verb = "wrote" },
        .{ .count = stream.edit_count, .singular = "file", .plural = "files", .verb = "edited" },
        .{ .count = stream.command_count, .singular = "command", .plural = "commands", .verb = "started" },
        .{ .count = stream.subagent_count, .singular = "subagent", .plural = "subagents", .verb = "created" },
        .{ .count = stream.open_count, .singular = "file", .plural = "files", .verb = "opened" },
        .{ .count = stream.mcp_count, .singular = "MCP call", .plural = "MCP calls", .verb = "made" },
    };
}

fn hasActivityParts(parts: []const ActivityPart) bool {
    for (parts) |part| {
        if (part.count > 0) return true;
    }
    return false;
}

fn writeActivityPart(writer: *std.Io.Writer, first: *bool, part: ActivityPart) !void {
    if (!first.*) try writer.writeAll(", ");
    first.* = false;
    try writer.print("{d} {s} {s}", .{ part.count, if (part.count == 1) part.singular else part.plural, part.verb });
}

fn formatTokenCountCompact(buf: []u8, tokens: u64) []const u8 {
    if (tokens < 1000) return std.mem.print(buf, "{d}", .{tokens}) catch "0";

    const whole = tokens / 1000;
    const tenths = (tokens % 1000) / 100;
    if (whole < 10 and tenths > 0) {
        return std.mem.print(buf, "{d}.{d}k", .{ whole, tenths }) catch "1k";
    }
    return std.mem.print(buf, "{d}k", .{whole}) catch "1k";
}

fn writeTokenProgress(writer: *std.Io.Writer, progress: types.TurnTokenProgress) !void {
    var input_buf: [24]u8 = undefined;
    var output_buf: [24]u8 = undefined;
    try writer.print("(↑{s} ↓{s})", .{
        formatTokenCountCompact(&input_buf, progress.input_tokens),
        formatTokenCountCompact(&output_buf, progress.output_tokens),
    });
}

pub fn appendTokenProgressSuffix(writer: *std.Io.Writer, progress: types.TurnTokenProgress) !void {
    if (progress.input_tokens == 0 and progress.output_tokens == 0) return;
    try writer.writeByte(' ');
    try writeTokenProgress(writer, progress);
}

pub fn appendTurnTokenSuffix(writer: *std.Io.Writer, stream: StreamState) !void {
    try appendTokenProgressSuffix(writer, stream.token_progress);
}

test "every compaction counts its own time from zero and shows how much of the summary is written" {
    var state: compaction_activity.State = .{};
    var buf: [256]u8 = undefined;
    for ([_]compaction_activity.Origin{ .manual, .automatic, .provider_overflow }) |origin| {
        const id = state.begin(origin, 1, 3_500);
        try std.testing.expectEqualStrings("• Compacting 0% (0s)", compactionProjection(&buf, state.snapshot, 3_500).turn_thinking.label);
        // A count that arrives before the summary starts is kept for it.
        state.running(id, .summary);
        try std.testing.expectEqualStrings("• Compacting 0% (0s)", compactionProjection(&buf, state.snapshot, 4_000).turn_thinking.label);
        state.written(id, 66, 65_500);
        try std.testing.expectEqualStrings("• Compacting 66% (1m2s)", compactionProjection(&buf, state.snapshot, 65_500).turn_thinking.label);
        // A lower count, from a fallback model or a follow-up, changes nothing.
        state.written(id, 40, 3_603_500);
        try std.testing.expectEqualStrings("• Compacting 66% (1h0m0s)", compactionProjection(&buf, state.snapshot, 3_603_500).turn_thinking.label);
        try std.testing.expectEqual(@as(?bool, false), activityBlinkVisible(compactionClock(state.snapshot.operation.?), 4_000));
        try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(compactionClock(state.snapshot.operation.?), 4_500));
        state.running(id, .publication);
        try std.testing.expectEqualStrings("• Compacting 100% (2s)", compactionProjection(&buf, state.snapshot, 5_500).turn_thinking.label);
        state.stopping(id);
        try std.testing.expectEqualStrings("• Stopping compaction (2s)", compactionProjection(&buf, state.snapshot, 5_500).turn_thinking.label);
        state.settle(id, .{ .outcome = .succeeded }, 5_500);
        try std.testing.expect(compactionProjection(&buf, state.snapshot, 5_500) == .none);
    }
}

test "the compaction row moves while the model reads and goes on to 99% as the notes arrive" {
    var state: compaction_activity.State = .{};
    var buf: [256]u8 = undefined;
    const id = state.begin(.automatic, 1, 1_000);
    state.running(id, .summary);
    state.asked(id, 1_000);
    try std.testing.expectEqualStrings("• Compacting 0% (0s)", compactionProjection(&buf, state.snapshot, 1_000).turn_thinking.label);
    state.observed(11_000);
    try std.testing.expectEqualStrings("• Compacting 7% (10s)", compactionProjection(&buf, state.snapshot, 11_000).turn_thinking.label);
    state.observed(54_000);
    try std.testing.expectEqualStrings("• Compacting 23% (53s)", compactionProjection(&buf, state.snapshot, 54_000).turn_thinking.label);
    // The tick goes on handing in the time while the model reads.
    state.observed(114_000);
    state.written(id, 50, 126_000);
    try std.testing.expectEqualStrings("• Compacting 66% (2m5s)", compactionProjection(&buf, state.snapshot, 126_000).turn_thinking.label);
    state.written(id, 99, 250_000);
    try std.testing.expectEqualStrings("• Compacting 99% (4m9s)", compactionProjection(&buf, state.snapshot, 250_000).turn_thinking.label);
}

test "the turn row goes on after a compaction from the time it showed before" {
    var state: compaction_activity.State = .{};
    var stream: StreamState = .{
        .active = true,
        .phase = .running,
        .turn_started_ms = 1_000,
        .token_progress = .{ .input_tokens = 100, .output_tokens = 20 },
    };
    var buf: [256]u8 = undefined;
    // 10m15s into the turn, a compaction starts and runs for 40 s.
    const began = 1_000 + 615_000;
    const id = state.begin(.automatic, 1, began);
    syncWaitingClock(&stream, turn_clock.waits(false, state.snapshot), began);
    state.running(id, .summary);
    try std.testing.expectEqualStrings("• Compacting 0% (40s)", compactionProjection(&buf, state.snapshot, began + 40_000).turn_thinking.label);
    state.settle(id, .{ .outcome = .succeeded, .publication = .committed }, began + 40_000);
    syncWaitingClock(&stream, turn_clock.waits(false, state.snapshot), began + 40_000);
    try std.testing.expectEqualStrings("• Running (10m15s) (↑100 ↓20)", buildTurnLabel(&buf, stream, began + 40_000).?);
    try std.testing.expectEqualStrings("• Running (10m20s) (↑100 ↓20)", buildTurnLabel(&buf, stream, began + 45_000).?);
    try std.testing.expectEqual(@as(u64, 100), stream.token_progress.input_tokens);
}

test "a finished compaction leaves a line with its own time, only when it succeeded" {
    var state: compaction_activity.State = .{};
    var buf: [64]u8 = undefined;
    const id = state.begin(.automatic, 1, 1_000);
    try std.testing.expect(compactionDoneNotice(&buf, state.snapshot.operation.?) == null);
    state.running(id, .summary);
    try std.testing.expect(compactionDoneNotice(&buf, state.snapshot.operation.?) == null);
    state.settle(id, .{ .outcome = .succeeded, .stage = .publication, .publication = .committed }, 131_400);
    try std.testing.expectEqualStrings("Context compacted (2m10s)", compactionDoneNotice(&buf, state.snapshot.operation.?).?);
    const quick = state.begin(.manual, null, 5_000);
    state.settle(quick, .{ .outcome = .succeeded, .publication = .committed }, 5_400);
    try std.testing.expectEqualStrings("Context compacted (0s)", compactionDoneNotice(&buf, state.snapshot.operation.?).?);
    for ([_]compaction_activity.Feedback{
        .{ .outcome = .no_op },
        .{ .outcome = .busy },
        .{ .outcome = .cancelled },
        .{ .outcome = .failed, .stage = .summary },
    }) |feedback| {
        const other = state.begin(.manual, null, 6_000);
        state.settle(other, feedback, 9_000);
        try std.testing.expect(compactionDoneNotice(&buf, state.snapshot.operation.?) == null);
    }
    // A buffer too small for the line gives no line, not a cut one.
    const long = state.begin(.automatic, 1, 1_000);
    state.settle(long, .{ .outcome = .succeeded, .publication = .committed }, 131_000);
    try std.testing.expect(compactionDoneNotice(&buf, state.snapshot.operation.?) != null);
    var small: [10]u8 = undefined;
    try std.testing.expect(compactionDoneNotice(&small, state.snapshot.operation.?) == null);
}

test "compaction terminal feedback is static scoped and publication honest" {
    var state: compaction_activity.State = .{};
    var buf: [256]u8 = undefined;
    const id = state.begin(.manual, null, 1_000);
    try std.testing.expectEqualStrings("• Compacting 0% (0s)", compactionProjection(&buf, state.snapshot, 1_000).turn_thinking.label);
    state.settle(id, .{ .outcome = .failed, .stage = .publication, .publication = .uncertain }, 1_500);
    const failed = compactionProjection(&buf, state.snapshot, 9_000).turn_thinking;
    try std.testing.expectEqual(ActivityProjection.Tone.danger, failed.tone);
    try std.testing.expectEqualStrings("Compaction could not confirm saved context. Reopen the session before retrying.", failed.label);
    try std.testing.expect(state.dismiss(id, state.snapshot.revision));
    try std.testing.expect(compactionProjection(&buf, state.snapshot, 9_000) == .none);
    const next = state.begin(.manual, null, 10_000);
    state.settle(next, .{ .outcome = .no_op }, 10_000);
    try std.testing.expectEqual(ActivityProjection.Tone.neutral, compactionProjection(&buf, state.snapshot, 11_499).turn_thinking.tone);
    try std.testing.expect(compactionProjection(&buf, state.snapshot, 11_500) == .none);
}

test "subagent wait label preserves turn time and token accounting" {
    var buf: [128]u8 = undefined;
    const stream: StreamState = .{
        .active = true,
        .phase = .waiting_for_subagent,
        .turn_started_ms = 1_000,
        .token_progress = .{ .input_tokens = 32, .output_tokens = 253 },
    };
    try std.testing.expectEqualStrings("• Running (30s) (↑32 ↓253)", buildTurnLabel(&buf, stream, 31_000).?);
    var resumed = stream;
    resumed.phase = .generating;
    try std.testing.expectEqualStrings("• Generating (31s) (↑32 ↓253)", buildTurnLabel(&buf, resumed, 32_000).?);
}

test "a turn whose model has not reasoned, written, or called a tool says Working" {
    var buf: [32]u8 = undefined;
    const label = buildTurnLabel(&buf, .{ .active = true }, 0);
    try std.testing.expectEqualStrings("• Working", label.?);
}

test "each turn phase has its word" {
    const cases = [_]struct { types.TurnPhase, []const u8 }{
        .{ .working, "• Working" },
        .{ .thinking, "• Thinking" },
        .{ .generating, "• Generating" },
        .{ .running, "• Running" },
        .{ .waiting_for_subagent, "• Running" },
    };
    var buf: [32]u8 = undefined;
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], buildTurnLabel(&buf, .{ .active = true, .phase = case[0] }, 0).?);
    }
}

test "buildTurnLabel renders turn token suffix with input only" {
    var buf: [64]u8 = undefined;
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .token_progress = .{ .input_tokens = 10 },
    }, 0);
    try std.testing.expectEqualStrings("• Working (↑10 ↓0)", label.?);
}

test "buildTurnLabel renders turn token suffix with input and output" {
    var buf: [64]u8 = undefined;
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    }, 0);
    try std.testing.expectEqualStrings("• Working (↑10 ↓20)", label.?);
}

test "buildTurnLabel renders elapsed seconds for the running turn" {
    var buf: [64]u8 = undefined;
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .turn_started_ms = 1_000,
    }, 6_500);
    try std.testing.expectEqualStrings("• Working (5s)", label.?);
}

test "buildTurnLabel renders elapsed minutes and seconds for long turns" {
    var buf: [64]u8 = undefined;
    // 1080s of blink periods elapsed → 18m0s instead of a raw second count.
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .turn_started_ms = 1_000,
    }, 1_000 + 1_080 * 1_000);
    try std.testing.expectEqualStrings("• Working (18m0s)", label.?);
}

test "buildTurnLabel renders elapsed hours for very long turns" {
    var buf: [64]u8 = undefined;
    // 3663s → 1h1m3s.
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .turn_started_ms = 1_000,
    }, 1_000 + 3_663 * 1_000);
    try std.testing.expectEqualStrings("• Working (1h1m3s)", label.?);
}

test "buildTurnLabel renders elapsed seconds before the token suffix" {
    var buf: [64]u8 = undefined;
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .turn_started_ms = 1_000,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    }, 13_000);
    try std.testing.expectEqualStrings("• Working (12s) (↑10 ↓20)", label.?);
}

test "activity blink relights exactly when the seconds digit advances" {
    const stream: StreamState = .{ .active = true, .turn_started_ms = 1_000 };
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(stream, 1_000));
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(stream, 1_499));
    try std.testing.expectEqual(@as(?bool, false), activityBlinkVisible(stream, 1_500));
    try std.testing.expectEqual(@as(?bool, false), activityBlinkVisible(stream, 1_999));
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(stream, 2_000));

    var label_buf: [64]u8 = undefined;
    const at_relight = buildTurnLabel(&label_buf, stream, 2_000).?;
    try std.testing.expectEqualStrings("• Working (1s)", at_relight);
}

test "activity blink has no clock without a running turn" {
    try std.testing.expectEqual(@as(?bool, null), activityBlinkVisible(.{ .active = true }, 5_000));
    try std.testing.expectEqual(
        @as(?bool, null),
        activityBlinkVisible(.{ .active = true, .turn_started_ms = 6_000 }, 5_000),
    );
}

test "turn clock freezes while waiting on user input and excludes the wait" {
    var stream: StreamState = .{ .active = true, .turn_started_ms = 1_000 };
    var buf: [64]u8 = undefined;

    syncWaitingClock(&stream, true, 5_000);
    try std.testing.expectEqual(@as(i64, 5_000), stream.waiting_since_ms);

    try std.testing.expectEqualStrings("• Working (4s)", buildTurnLabel(&buf, stream, 900_000).?);
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(stream, 900_000));

    syncWaitingClock(&stream, false, 900_000);
    try std.testing.expectEqual(@as(i64, 0), stream.waiting_since_ms);
    try std.testing.expectEqualStrings("• Working (4s)", buildTurnLabel(&buf, stream, 900_000).?);
    try std.testing.expectEqualStrings("• Working (7s)", buildTurnLabel(&buf, stream, 903_000).?);
}

test "waiting clock accumulates across repeated prompts in one turn" {
    var stream: StreamState = .{ .active = true, .turn_started_ms = 0 };
    syncWaitingClock(&stream, true, 1_000);
    syncWaitingClock(&stream, false, 9_000);
    try std.testing.expectEqual(@as(i64, 0), stream.turn_started_ms);
    try std.testing.expectEqual(@as(i64, 0), stream.waiting_since_ms);

    stream = .{ .active = true, .turn_started_ms = 1_000 };
    syncWaitingClock(&stream, true, 2_000);
    syncWaitingClock(&stream, false, 10_000);
    syncWaitingClock(&stream, true, 11_000);
    syncWaitingClock(&stream, false, 20_000);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("• Working (2s)", buildTurnLabel(&buf, stream, 20_000).?);
}

test "waiting clock does not start without an active stream" {
    var stream: StreamState = .{ .active = false };
    syncWaitingClock(&stream, true, 5_000);
    try std.testing.expectEqual(@as(i64, 0), stream.waiting_since_ms);
}

test "buildTurnLabel shows zero seconds, never a bare word, when the clock runs behind the mark" {
    var buf: [64]u8 = undefined;
    const label = buildTurnLabel(&buf, .{
        .active = true,
        .turn_started_ms = 2_000,
    }, 1_000);
    try std.testing.expectEqualStrings("• Working (0s)", label.?);
}

test "a waiting row says Working on its clock from Enter, and moves only on the blink's beat" {
    var buf: [64]u8 = undefined;
    const clock: turn_clock.Marks = .{ .started_ms = 10_000 };
    try std.testing.expectEqualStrings("• Working (0s)", waitingProjection(&buf, clock, 10_000).turn_thinking.label);
    try std.testing.expectEqual(ActivityProjection.Tone.live, waitingProjection(&buf, clock, 10_000).turn_thinking.tone);
    try std.testing.expectEqualStrings("• Working (1m15s)", waitingProjection(&buf, clock, 85_000).turn_thinking.label);
    // One blink cycle from Enter: lit for the first half of each second.
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(waitingStream(clock), 10_000));
    try std.testing.expectEqual(@as(?bool, false), activityBlinkVisible(waitingStream(clock), 10_500));
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(waitingStream(clock), 11_000));
    try std.testing.expectEqual(@as(?i64, 10_500), nextBeatMs(clock, 10_000));
    try std.testing.expectEqual(@as(?i64, 11_000), nextBeatMs(clock, 10_500));
    try std.testing.expectEqual(@as(?i64, 12_500), nextBeatMs(clock, 12_499));
    // Before its start the row waits for the start; a held clock and no clock never move.
    try std.testing.expectEqual(@as(?i64, 10_000), nextBeatMs(clock, 9_000));
    try std.testing.expectEqual(@as(?i64, null), nextBeatMs(.{ .started_ms = 10_000, .waiting_since_ms = 12_000 }, 13_000));
    try std.testing.expectEqual(@as(?i64, null), nextBeatMs(.{}, 13_000));
    // A held clock keeps its seconds and a steady bullet.
    const held: turn_clock.Marks = .{ .started_ms = 10_000, .waiting_since_ms = 12_400 };
    try std.testing.expectEqualStrings("• Working (2s)", waitingProjection(&buf, held, 60_000).turn_thinking.label);
    try std.testing.expectEqual(@as(?bool, true), activityBlinkVisible(waitingStream(held), 60_700));
}

test "buildCompletedTurnLabel renders token progress without approximation markers" {
    var buf: [64]u8 = undefined;
    const label = buildCompletedTurnLabel(&buf, .{
        .active = true,
        .token_progress = .{
            .input_tokens = 1_500,
            .output_tokens = 20,
            .input_exact = false,
            .output_exact = false,
        },
    });
    try std.testing.expectEqualStrings("  (↑1.5k ↓20)", label);
}

test "buildCompletedTurnLabel holds the marker column before the first usage report" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("  ", buildCompletedTurnLabel(&buf, .{ .active = true }));
}

test "buildTurnLabel returns null when tool activity is set" {
    var buf: [32]u8 = undefined;
    const label = buildTurnLabel(&buf, .{ .active = true, .last_activity_kind = .write }, 0);
    try std.testing.expect(label == null);
}

test "buildThinkingLabelFull renders ordered activity counts" {
    var buf: [256]u8 = undefined;
    const label = buildThinkingLabelFull(&buf, .{
        .active = true,
        .last_activity_kind = .list,
        .read_count = 2,
        .list_count = 3,
        .write_count = 4,
        .edit_count = 5,
        .command_count = 6,
        .subagent_count = 7,
        .open_count = 8,
    });

    try std.testing.expectEqualStrings(
        "listing | 2 files read, 3 directories listed, 4 files wrote, 5 files edited, 6 commands started, 7 subagents created, 8 files opened",
        label,
    );
}

test "buildProgressLabel surfaces active phase and command count" {
    var buf: [256]u8 = undefined;
    const label = buildProgressLabel(&buf, .{
        .active = true,
        .last_activity_kind = .command,
        .command_count = 1,
    });

    try std.testing.expectEqualStrings("running | 1 command started", label.?);
}

test "buildProgressLabel keeps ask status semantic" {
    var buf: [256]u8 = undefined;
    const label = buildProgressLabel(&buf, .{
        .active = true,
        .last_activity_kind = .ask,
    });

    try std.testing.expectEqualStrings("asking", label.?);
}

test "buildProgressLabel appends turn token suffix after activity list" {
    var buf: [256]u8 = undefined;
    const label = buildProgressLabel(&buf, .{
        .active = true,
        .last_activity_kind = .list,
        .read_count = 2,
        .list_count = 3,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    });

    try std.testing.expectEqualStrings("listing | 2 files read, 3 directories listed (↑10 ↓20)", label.?);
}

test "buildProgressLabel keeps worst case activity and token suffix within buffer" {
    var buf: [256]u8 = undefined;
    const label = buildProgressLabel(&buf, .{
        .active = true,
        .last_activity_kind = .command,
        .read_count = 9,
        .list_count = 9,
        .write_count = 9,
        .edit_count = 9,
        .command_count = 9,
        .subagent_count = 9,
        .open_count = 9,
        .token_progress = .{ .input_tokens = 999_999, .output_tokens = 999_999 },
    });

    try std.testing.expect(std.mem.find(u8, label.?, "(↑999k ↓999k)") != null);
    try std.testing.expect(!std.mem.eql(u8, label.?, "running"));
}

test "token progress suffix abbreviates values without exactness markers" {
    var buf: [64]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try appendTokenProgressSuffix(&out, .{
        .input_tokens = 50_000,
        .output_tokens = 1_250,
        .input_exact = true,
        .output_exact = false,
    });
    try std.testing.expectEqualStrings(" (↑50k ↓1.2k)", out.buffered());
}

test "buildTurnLabel shows held code and table progress during generation" {
    var buf: [128]u8 = undefined;
    const base_stream = StreamState{
        .active = true,
        .phase = .generating,
        .turn_started_ms = 1_000,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 80 },
    };

    var s = base_stream;
    s.held_block = .{ .kind = .code, .lines = 0 };
    try std.testing.expectEqualStrings("• Writing code (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    s.held_block = .{ .kind = .code, .lines = 1 };
    try std.testing.expectEqualStrings("• Writing code… 1 line (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    s.held_block = .{ .kind = .code, .lines = 42 };
    try std.testing.expectEqualStrings("• Writing code… 42 lines (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    s.held_block = .{ .kind = .table, .lines = 0 };
    try std.testing.expectEqualStrings("• Writing table (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    s.held_block = .{ .kind = .table, .lines = 1 };
    try std.testing.expectEqualStrings("• Writing table… 1 row (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    s.held_block = .{ .kind = .table, .lines = 12 };
    try std.testing.expectEqualStrings("• Writing table… 12 rows (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);

    // Non-generating phases keep their own phase label.
    s.phase = .thinking;
    try std.testing.expectEqualStrings("• Thinking (2s) (↑12 ↓80)", buildTurnLabel(&buf, s, 3_000).?);
}

test "a step after tools keeps the row's Running until its model shows what it does" {
    try std.testing.expectEqual(types.TurnPhase.running, shownTurnPhase(.running, .working));
    try std.testing.expectEqual(types.TurnPhase.waiting_for_subagent, shownTurnPhase(.waiting_for_subagent, .working));
    try std.testing.expectEqual(types.TurnPhase.thinking, shownTurnPhase(.running, .thinking));
    try std.testing.expectEqual(types.TurnPhase.generating, shownTurnPhase(.running, .generating));
    try std.testing.expectEqual(types.TurnPhase.running, shownTurnPhase(.working, .running));
    // Before any call the turn works, as it says.
    try std.testing.expectEqual(types.TurnPhase.working, shownTurnPhase(.working, .working));
    try std.testing.expectEqual(types.TurnPhase.working, shownTurnPhase(.generating, .working));
    try std.testing.expectEqual(types.TurnPhase.working, shownTurnPhase(.thinking, .working));
}
