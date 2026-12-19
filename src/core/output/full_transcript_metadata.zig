//! The gray metadata lines of the Ctrl+O full transcript: when something
//! happened, and for a model call what it cost and the id its provider gave
//! it. Pure formatting; the screen places the lines.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const local_time = @import("../shared/local_time.zig");
const types = @import("../shared/types.zig");
const error_words = @import("../shared/error_words.zig");

/// The topic of the full-only notice that carries one model call record,
/// live and when a saved session is replayed.
pub const model_call_topic = "model call";

/// `10:42:07`, the local clock time of `timestamp_ms`. Null for timestamps
/// outside the supported range or when `buf` is too small.
fn formatClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    return fmt_rt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ reading.hour, reading.minute, reading.second }) catch null;
}

/// `Nov 4 10:42:07`, the local date and clock time of `timestamp_ms`.
pub fn formatDateClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    const month = @tagName(reading.month);
    return fmt_rt.bufPrint(buf, "{c}{s} {d} {d:0>2}:{d:0>2}:{d:0>2}", .{
        std.ascii.toUpper(month[0]),
        month[1..],
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch null;
}

/// The time a line shows: its clock, with the date first when its local
/// day isn't that of `previous_ms`, the line before it. With no line before
/// it to go by, the clock alone.
pub fn formatLineTime(buf: []u8, timestamp_ms: i64, previous_ms: ?i64) ?[]const u8 {
    const previous = previous_ms orelse return formatClock(buf, timestamp_ms);
    const day = local_time.local(timestamp_ms) orelse return null;
    const before = local_time.local(previous) orelse return formatClock(buf, timestamp_ms);
    const same_day = day.year == before.year and day.month == before.month and day.day == before.day;
    return if (same_day) formatClock(buf, timestamp_ms) else formatDateClock(buf, timestamp_ms);
}

/// `0.4 s`, `41.8 s`, `2m 44s`, `1h 3m`.
fn writeDuration(writer: *std.Io.Writer, elapsed_ms: u64) !void {
    if (elapsed_ms < std.time.ms_per_min) {
        return fmt_rt.print(writer, "{d}.{d} s", .{ elapsed_ms / std.time.ms_per_s, elapsed_ms % std.time.ms_per_s / 100 });
    }
    const seconds = elapsed_ms / std.time.ms_per_s;
    if (seconds < std.time.s_per_hour) return fmt_rt.print(writer, "{d}m {d}s", .{ seconds / 60, seconds % 60 });
    return fmt_rt.print(writer, "{d}h {d}m", .{ seconds / std.time.s_per_hour, seconds % std.time.s_per_hour / 60 });
}

/// `33,542`.
pub fn writeCount(writer: *std.Io.Writer, count: u64) !void {
    var digits: [20]u8 = undefined;
    const text = fmt_rt.bufPrint(&digits, "{d}", .{count}) catch unreachable;
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

/// The model's name without its provider: `claude-opus-4.8`.
fn bareModel(model: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, model, '/') orelse return model;
    return model[slash + 1 ..];
}

/// The text after a call record's time. A finished call is one line:
/// `claude-opus-4.8 · 2.1 s · in 1,204 · out 188 · gen_01…`, with what the
/// call was for when it wasn't the turn's own, and the try that worked after
/// failed ones. A failed call is two: what failed, with the try fx sends the
/// request again as in the status line's words, then where it went. A call
/// fx sends again on its own names its failure as the status row did,
/// `Gateway error · retrying (try 2)`, and the second line names the
/// failure's kind after the model.
pub fn writeModelCallText(writer: *std.Io.Writer, record: types.ModelCallRecord) !void {
    const model = bareModel(record.model);
    if (record.outcome == .failed) {
        const failure = record.failure orelse "request failed";
        const cause = retryCause(record);
        if (cause) |words| try writer.writeAll(words) else try writeFailureLabel(writer, failure);
        if (record.next_try) |try_number| try fmt_rt.print(writer, " · retrying (try {d})", .{try_number});
        try fmt_rt.print(writer, "\n{s} · {s}", .{ record.provider, model });
        if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
        if (cause != null) {
            try writer.writeAll(" · ");
            try writeFailureLabel(writer, failure);
        }
        // The server's wait, in its own words: only the first line says
        // whether fx sent the request again, and fx waits 30 s at most.
        if (record.retry_after_s) |seconds| try fmt_rt.print(writer, " · server asked to wait {d} s", .{seconds});
        try writeGenerationId(writer, record);
        return;
    }
    try writer.writeAll(model);
    // As the status line, no arrow to a name that reads as nothing or as the model itself.
    if (record.routed_model) |routed| {
        const routed_name = bareModel(routed);
        if (routed_name.len > 0 and !std.mem.eql(u8, routed_name, model)) try fmt_rt.print(writer, " → {s}", .{routed_name});
    }
    if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
    try writer.writeAll(" · ");
    try writeDuration(writer, record.elapsed_ms);
    if (record.input_tokens) |count| {
        try writer.writeAll(" · in ");
        try writeCount(writer, count);
    }
    if (record.output_tokens) |count| {
        try writer.writeAll(" · out ");
        try writeCount(writer, count);
    }
    if (record.recovered_on_try) |try_number| try fmt_rt.print(writer, " · recovered on try {d}", .{try_number});
    try writeGenerationId(writer, record);
    if (record.outcome == .cancelled) try writer.writeAll(" · cancelled");
    if (record.purpose != .turn) try fmt_rt.print(writer, " ({s})", .{purposeLabel(record.purpose)});
}

/// The call's gen ID after a separator; nothing when the provider sent none.
fn writeGenerationId(writer: *std.Io.Writer, record: types.ModelCallRecord) !void {
    if (record.generation_id) |id| try fmt_rt.print(writer, " · {s}", .{id});
}

/// The status row's words a failed call fx sends again on its own shows in
/// place of its failure: only beside `next_try`, and only text a call
/// record may show (`types.validModelCallText`), so no escape reaches the
/// screen whoever wrote the record.
fn retryCause(record: types.ModelCallRecord) ?[]const u8 {
    if (record.next_try == null) return null;
    const cause = record.retry_cause orelse return null;
    return if (types.validModelCallText(cause)) cause else null;
}

/// How Ctrl+O shows a call record live and in a replay. A failed call that
/// fx sends again on its own is a warning; only a failure it does not send
/// again is an error.
pub fn modelCallTone(record: types.ModelCallRecord) types.NoticeTone {
    if (record.outcome != .failed) return .neutral;
    return if (record.next_try != null) .warning else .@"error";
}

fn purposeLabel(purpose: types.ModelCallPurpose) []const u8 {
    return switch (purpose) {
        .turn => "turn",
        .compaction => "compaction",
        .permission_review => "permission review",
    };
}

/// A step's call records, split where Ctrl+O shows them.
pub const StepCalls = struct {
    /// Before the step's text: failed attempts, and calls made for the step
    /// ahead of the one that wrote it, such as a compaction.
    before: []const types.ModelCallRecord = &.{},
    /// After the step's text: the call that wrote it.
    after: []const types.ModelCallRecord = &.{},
    /// Every record of the step: `before`, then `after`.
    all: []const types.ModelCallRecord = &.{},
};

/// The records of step `step` from a turn's records in step order, split at
/// the step's text: the call that wrote it and every call after it show
/// under it, as they did live (`tests/tla/full_detail/FullDetailOrder.tla`
/// ReplayMatchesSaved).
pub fn stepModelCalls(records: []const types.ModelCallRecord, step: usize) StepCalls {
    var start: usize = 0;
    while (start < records.len and records[start].after_tool_step_count < step) start += 1;
    var end = start;
    while (end < records.len and records[end].after_tool_step_count == step) end += 1;
    const own = records[start..end];
    const writer = textWriter(own) orelse return .{ .before = own, .all = own };
    return .{ .before = own[0..writer], .after = own[writer..], .all = own };
}

/// Whether Ctrl+O shows `record`. Automatic permission reviews stay in the
/// local session log only, never in live or resumed Ctrl+O.
pub fn isVisibleInFullTranscript(record: types.ModelCallRecord) bool {
    return record.purpose != .permission_review;
}

/// The call whose text a step kept: the last visible one that showed text,
/// since an attempt's text gives way only to the text of a later one
/// (`StreamChunkContext.interruption_source_or`). With none, the last visible
/// call, unless it failed and so wrote nothing. A failed call that showed text,
/// such as a blocked reply, shows under its text like any other.
fn textWriter(own: []const types.ModelCallRecord) ?usize {
    var index = own.len;
    while (index > 0) {
        index -= 1;
        if (!isVisibleInFullTranscript(own[index])) continue;
        if (own[index].showed_text) return index;
    }
    var last = own.len;
    while (last > 0) {
        last -= 1;
        if (!isVisibleInFullTranscript(own[last])) continue;
        return if (own[last].outcome == .failed) null else last;
    }
    return null;
}

/// The try a saved failed turn call's request was sent again as: the next
/// turn call of its step says so when fx made it on its own
/// (`resent_as_try`). Null when the user sent it again, when nothing did, and
/// for every other record.
pub fn savedNextTry(records: []const types.ModelCallRecord, index: usize) ?u32 {
    const later = nextTurnCall(records, index) orelse return null;
    return later.resent_as_try;
}

/// The status row's words for the failure of a saved failed turn call that
/// fx sent again on its own, from the same later call as `savedNextTry`
/// (`resent_cause`). Null wherever `savedNextTry` is, and when that call
/// names none, as an older fx's does.
pub fn savedRetryCause(records: []const types.ModelCallRecord, index: usize) ?[]const u8 {
    const later = nextTurnCall(records, index) orelse return null;
    if (later.resent_as_try == null) return null;
    return later.resent_cause;
}

/// The turn call after a failed turn call, in the same step.
fn nextTurnCall(records: []const types.ModelCallRecord, index: usize) ?types.ModelCallRecord {
    const record = records[index];
    if (record.outcome != .failed or record.purpose != .turn) return null;
    for (records[index + 1 ..]) |later| {
        if (later.after_tool_step_count != record.after_tool_step_count) return null;
        if (later.purpose == .turn) return later;
    }
    return null;
}

/// A failure's kind in words: a kind's tag, such as rate_limited, or an
/// older record's error name, such as ReadFailed (`error_words`).
fn writeFailureLabel(writer: *std.Io.Writer, kind: []const u8) !void {
    try error_words.write(writer, kind);
}

test "full transcript metadata formats clock and date in local time" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("03:04:05", formatClock(&buf, 1_704_164_645_006).?);
    try std.testing.expectEqualStrings("Jan 2 03:04:05", formatDateClock(&buf, 1_704_164_645_006).?);
    local_time.test_zone = .{ .offset_s = -5 * 3600, .name = "EST" };
    defer local_time.test_zone = .utc;
    try std.testing.expectEqualStrings("Jan 1 22:04:05", formatDateClock(&buf, 1_704_164_645_006).?);
}

test "a line shows the date only when its day isn't the line before's" {
    var buf: [32]u8 = undefined;
    const evening: i64 = 1_704_236_398_000; // 2024-01-02 22:59:58 UTC
    try std.testing.expectEqualStrings("22:59:58", formatLineTime(&buf, evening, evening - 60_000).?);
    try std.testing.expectEqualStrings("22:59:58", formatLineTime(&buf, evening, null).?);
    // An hour and five seconds later it is the next day.
    try std.testing.expectEqualStrings("Jan 3 00:00:03", formatLineTime(&buf, evening + 3_605_000, evening).?);
}

test "full transcript metadata rejects unsupported timestamps" {
    var buf: [32]u8 = undefined;
    try std.testing.expect(formatClock(&buf, 0) == null);
    try std.testing.expect(formatClock(&buf, -1) == null);
    try std.testing.expect(formatDateClock(&buf, local_time.max_timestamp_ms + 1) == null);
    var tiny: [4]u8 = undefined;
    try std.testing.expect(formatClock(&tiny, 1_704_164_645_006) == null);
}

test "full transcript metadata formats durations and counts" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    for ([_]u64{ 0, 380, 2_140, 41_800, 164_000, 3_780_000 }) |ms| {
        try writeDuration(&out.writer, ms);
        try out.writer.writeAll("|");
    }
    for ([_]u64{ 0, 188, 1_204, 33_542, 1_000_000 }) |count| {
        try writeCount(&out.writer, count);
        try out.writer.writeAll("|");
    }
    try std.testing.expectEqualStrings(
        "0.0 s|0.3 s|2.1 s|41.8 s|2m 44s|1h 3m|0|188|1,204|33,542|1,000,000|",
        out.written(),
    );
}

test "full transcript metadata writes a call record's text" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .elapsed_ms = 2_140,
        .provider = "gateway",
        .model = "anthropic/claude-opus-4.8",
        .generation_id = "gen_01JC7P5XQ2M8VZ",
        .input_tokens = 1_204,
        .output_tokens = 188,
    });
    try out.writer.writeAll("|");
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .elapsed_ms = 9_700,
        .purpose = .compaction,
        .provider = "gateway",
        .model = "anthropic/claude-opus-4.8",
        .input_tokens = 141_880,
    });
    try out.writer.writeAll("|");
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .outcome = .failed,
        .provider = "gateway",
        .model = "anthropic/claude-opus-4.8",
        .failure = "rate_limited",
        .retry_after_s = 12,
    });
    try std.testing.expectEqualStrings(
        "claude-opus-4.8 · 2.1 s · in 1,204 · out 188 · gen_01JC7P5XQ2M8VZ|" ++
            "claude-opus-4.8 · 9.7 s · in 141,880 (compaction)|" ++
            "rate limited\ngateway · claude-opus-4.8 · server asked to wait 12 s",
        out.written(),
    );
}

test "a call to an alias names the model it was routed to before the provider" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .elapsed_ms = 2_140,
        .provider = "gateway",
        .model = "vmc/team-alias",
        .served_by = "anthropic",
        .routed_model = "anthropic/claude-sonnet-4.5",
        .generation_id = "gen_01JC7P5XQ2M8VZ",
    });
    try std.testing.expectEqualStrings("team-alias → claude-sonnet-4.5 via anthropic · 2.1 s · gen_01JC7P5XQ2M8VZ", out.written());
}

test "a call line names no routed model that reads as the model itself or as nothing, as the status line does" {
    const Case = struct { model: []const u8, routed: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .model = "vmc/gpt-5", .routed = "openai/gpt-5", .expected = "gpt-5 via openai · 2.1 s" },
        .{ .model = "vmc/team-alias", .routed = "openai/", .expected = "team-alias via openai · 2.1 s" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s} -> {s}\n", .{ case.model, case.routed });
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeModelCallText(&out.writer, .{
            .at_ms = 1,
            .elapsed_ms = 2_140,
            .provider = "gateway",
            .model = case.model,
            .served_by = "openai",
            .routed_model = case.routed,
        });
        try std.testing.expectEqualStrings(case.expected, out.written());
    }
}

test "a failed call's second line names the server's wait, retried or not, and says retrying nowhere" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const failed: types.ModelCallRecord = .{
        .at_ms = 1,
        .outcome = .failed,
        .provider = "gateway",
        .model = "openai/gpt-5.5",
        .failure = "unavailable",
        .retry_after_s = 600,
    };
    var retried = failed;
    retried.next_try = 2;
    retried.retry_cause = "Gateway error";
    try writeModelCallText(&out.writer, retried);
    try out.writer.writeAll("|");
    try writeModelCallText(&out.writer, failed);
    // fx waits at most 30 s whatever the server asks, so only the first
    // line says what fx did.
    try std.testing.expectEqualStrings(
        "Gateway error · retrying (try 2)\ngateway · gpt-5.5 · unavailable · server asked to wait 600 s|" ++
            "unavailable\ngateway · gpt-5.5 · server asked to wait 600 s",
        out.written(),
    );
}

test "a retried call names its failure as the status row did, and its kind after the model" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const retried: types.ModelCallRecord = .{
        .at_ms = 1,
        .outcome = .failed,
        .provider = "gateway",
        .model = "openai/gpt-5.5",
        .served_by = "openai",
        .failure = "rate_limited",
        .generation_id = "gen_01",
        .next_try = 3,
        .retry_cause = "Rate limited",
    };
    try writeModelCallText(&out.writer, retried);
    try out.writer.writeAll("|");
    // Words beside no next try name nothing: the call is an error.
    var final = retried;
    final.next_try = null;
    try writeModelCallText(&out.writer, final);
    try out.writer.writeAll("|");
    // Words that are not text a record may show leave the failure's name.
    var unsafe = retried;
    unsafe.retry_cause = "Gateway\x1b[2J error";
    try writeModelCallText(&out.writer, unsafe);
    try out.writer.writeAll("|");
    // A record with no words, as an older fx's, keeps the failure's name.
    var older = retried;
    older.retry_cause = null;
    try writeModelCallText(&out.writer, older);
    try std.testing.expectEqualStrings(
        "Rate limited · retrying (try 3)\ngateway · gpt-5.5 via openai · rate limited · gen_01|" ++
            "rate limited\ngateway · gpt-5.5 via openai · gen_01|" ++
            "rate limited · retrying (try 3)\ngateway · gpt-5.5 via openai · gen_01|" ++
            "rate limited · retrying (try 3)\ngateway · gpt-5.5 via openai · gen_01",
        out.written(),
    );
}

test "a failed call fx sends again names the try, and the call that worked says so" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .outcome = .failed,
        .provider = "gateway",
        .model = "google/gemini-4-neon",
        .failure = "ReadFailed",
        .next_try = 2,
        .retry_cause = "Connection lost",
    });
    try out.writer.writeAll("|");
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .elapsed_ms = 38_700,
        .provider = "gateway",
        .model = "google/gemini-4-neon",
        .generation_id = "gen_01M8Q9D4BJ47",
        .input_tokens = 11_396,
        .output_tokens = 1_650,
        .recovered_on_try = 3,
    });
    try std.testing.expectEqualStrings(
        "Connection lost · retrying (try 2)\ngateway · gemini-4-neon · read failed|" ++
            "gemini-4-neon · 38.7 s · in 11,396 · out 1,650 · recovered on try 3 · gen_01M8Q9D4BJ47",
        out.written(),
    );
}

test "a saved failed call reads its next try from the call fx resent on its own" {
    const call = struct {
        fn at(step: usize, outcome: types.ModelCallOutcome, purpose: types.ModelCallPurpose, resent_as_try: ?u32) types.ModelCallRecord {
            return .{ .at_ms = 1, .provider = "gateway", .model = "m", .after_tool_step_count = step, .outcome = outcome, .purpose = purpose, .resent_as_try = resent_as_try };
        }
    }.at;
    const records = [_]types.ModelCallRecord{
        call(0, .failed, .turn, null),
        call(0, .failed, .turn, 2),
        call(0, .completed, .turn, 3),
        call(1, .failed, .turn, null),
        call(1, .completed, .compaction, null),
        call(1, .completed, .turn, 2),
        // The user sent this one again, so its failure stays final.
        call(2, .failed, .turn, null),
        call(2, .completed, .turn, null),
        // The turn's last call failed, and nothing sent it again.
        call(3, .failed, .turn, null),
    };
    const expected = [_]?u32{ 2, 3, null, 2, null, null, null, null, null };
    for (expected, 0..) |next_try, index| {
        try std.testing.expectEqual(next_try, savedNextTry(&records, index));
    }
}

test "a saved failed call reads its retry cause from the call fx resent on its own, and an older one reads none" {
    const call = struct {
        fn at(outcome: types.ModelCallOutcome, resent_as_try: ?u32, resent_cause: ?[]const u8) types.ModelCallRecord {
            return .{ .at_ms = 1, .provider = "gateway", .model = "m", .outcome = outcome, .resent_as_try = resent_as_try, .resent_cause = resent_cause };
        }
    }.at;
    const records = [_]types.ModelCallRecord{
        call(.failed, null, null),
        call(.failed, 2, "Gateway error"),
        // An older fx saved the try alone.
        call(.failed, 3, null),
        // Words on a call that was no resend name nothing.
        call(.completed, null, "Connection lost"),
    };
    const expected = [_]?[]const u8{ "Gateway error", null, null, null };
    for (expected, 0..) |cause, index| {
        if (cause) |words| {
            try std.testing.expectEqualStrings(words, savedRetryCause(&records, index).?);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), savedRetryCause(&records, index));
        }
    }
    try std.testing.expectEqual(@as(?u32, 3), savedNextTry(&records, 1));
}

test "a step's failed attempts show before its text and the call that wrote it after" {
    const call = struct {
        fn at(step: usize, outcome: types.ModelCallOutcome, purpose: types.ModelCallPurpose) types.ModelCallRecord {
            return .{ .at_ms = 1, .provider = "gateway", .model = "m", .after_tool_step_count = step, .outcome = outcome, .purpose = purpose };
        }
    }.at;
    const records = [_]types.ModelCallRecord{
        call(0, .completed, .turn),
        call(1, .failed, .turn),
        call(1, .completed, .compaction),
        call(1, .completed, .turn),
        call(3, .failed, .turn),
        call(4, .cancelled, .turn),
    };
    const first = stepModelCalls(&records, 0);
    try std.testing.expectEqual(@as(usize, 0), first.before.len);
    try std.testing.expectEqual(@as(usize, 1), first.after.len);

    const retried = stepModelCalls(&records, 1);
    try std.testing.expectEqual(@as(usize, 2), retried.before.len);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, retried.before[0].outcome);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, retried.before[1].purpose);
    try std.testing.expectEqual(types.ModelCallPurpose.turn, retried.after[0].purpose);

    // A step with no calls, and one whose only call failed.
    try std.testing.expectEqual(@as(usize, 0), stepModelCalls(&records, 2).before.len + stepModelCalls(&records, 2).after.len);
    try std.testing.expectEqual(@as(usize, 1), stepModelCalls(&records, 3).before.len);
    try std.testing.expectEqual(@as(usize, 0), stepModelCalls(&records, 3).after.len);
    // A cancelled call still wrote what text the step has.
    try std.testing.expectEqual(@as(usize, 1), stepModelCalls(&records, 4).after.len);
    try std.testing.expectEqual(@as(usize, 0), stepModelCalls(&records, 9).after.len);
}

test "a step's text goes above the last call that showed text, even one that failed" {
    const call = struct {
        fn at(outcome: types.ModelCallOutcome, showed_text: bool) types.ModelCallRecord {
            return .{ .at_ms = 1, .provider = "gateway", .model = "m", .outcome = outcome, .showed_text = showed_text };
        }
    }.at;
    // Blocked three times, then a block that kept its text and the user's Esc.
    const kept = stepModelCalls(&.{ call(.failed, true), call(.failed, true), call(.failed, true), call(.failed, true) }, 0);
    try std.testing.expectEqual(@as(usize, 3), kept.before.len);
    try std.testing.expectEqual(@as(usize, 1), kept.after.len);
    // A reply cut off after some text, then a resend Esc stopped before any:
    // the step keeps the first reply's text, so both calls go under it.
    const cut = stepModelCalls(&.{ call(.failed, true), call(.cancelled, false) }, 0);
    try std.testing.expectEqual(@as(usize, 0), cut.before.len);
    try std.testing.expectEqual(@as(usize, 2), cut.after.len);
    // A failure that showed nothing still goes above the answer's text.
    const answered = stepModelCalls(&.{ call(.failed, false), call(.completed, true) }, 0);
    try std.testing.expectEqual(@as(usize, 1), answered.before.len);
    try std.testing.expectEqual(@as(usize, 1), answered.after.len);
}

test "permission_review call label renders permission review" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeModelCallText(&out.writer, .{
        .at_ms = 1,
        .elapsed_ms = 250,
        .purpose = .permission_review,
        .provider = "gateway",
        .model = "openai/gpt-5.6-luna",
        .input_tokens = 120,
        .output_tokens = 18,
        .generation_id = "gen_rev_1",
    });
    try std.testing.expectEqualStrings(
        "gpt-5.6-luna · 0.2 s · in 120 · out 18 · gen_rev_1 (permission review)",
        out.written(),
    );

    const records = [_]types.ModelCallRecord{
        .{ .at_ms = 1, .provider = "gateway", .model = "m", .outcome = .failed },
        .{ .at_ms = 2, .provider = "gateway", .model = "openai/gpt-5.6-luna", .purpose = .permission_review },
        .{ .at_ms = 3, .provider = "gateway", .model = "m", .resent_as_try = 2, .resent_cause = "Gateway error" },
    };
    try std.testing.expectEqual(@as(?u32, 2), savedNextTry(&records, 0));
    try std.testing.expectEqualStrings("Gateway error", savedRetryCause(&records, 0).?);
}

test "permission_review records are hidden from Ctrl+O and skipped by textWriter" {
    const turn_ok: types.ModelCallRecord = .{ .at_ms = 1, .provider = "gateway", .model = "m", .showed_text = false };
    const turn_failed: types.ModelCallRecord = .{ .at_ms = 1, .provider = "gateway", .model = "m", .outcome = .failed, .showed_text = false };
    const compaction: types.ModelCallRecord = .{ .at_ms = 1, .provider = "gateway", .model = "m", .purpose = .compaction };
    const review_ok: types.ModelCallRecord = .{ .at_ms = 2, .provider = "gateway", .model = "r", .purpose = .permission_review };
    const review_failed: types.ModelCallRecord = .{ .at_ms = 2, .provider = "gateway", .model = "r", .purpose = .permission_review, .outcome = .failed, .failure = "server" };
    const review_text: types.ModelCallRecord = .{ .at_ms = 2, .provider = "gateway", .model = "r", .purpose = .permission_review, .showed_text = true };

    try std.testing.expect(isVisibleInFullTranscript(turn_ok));
    try std.testing.expect(isVisibleInFullTranscript(compaction));
    try std.testing.expect(!isVisibleInFullTranscript(review_ok));
    try std.testing.expect(!isVisibleInFullTranscript(review_failed));

    // A trailing failed review must not push a legacy completed turn (showed_text = false) into `before`.
    const trailing_failed = stepModelCalls(&.{ turn_ok, review_failed }, 0);
    try std.testing.expectEqual(@as(usize, 0), trailing_failed.before.len);
    try std.testing.expectEqual(@as(usize, 2), trailing_failed.after.len);
    try std.testing.expectEqual(types.ModelCallPurpose.turn, trailing_failed.after[0].purpose);

    const trailing_text = stepModelCalls(&.{ turn_ok, review_text }, 0);
    try std.testing.expectEqual(@as(usize, 0), trailing_text.before.len);
    try std.testing.expectEqual(types.ModelCallPurpose.turn, trailing_text.after[0].purpose);

    const after_failed_turn = stepModelCalls(&.{ turn_failed, review_ok }, 0);
    try std.testing.expectEqual(@as(usize, 2), after_failed_turn.before.len);
    try std.testing.expectEqual(@as(usize, 0), after_failed_turn.after.len);

    const retried_then_failed_review = stepModelCalls(&.{ turn_failed, turn_ok, review_failed }, 0);
    try std.testing.expectEqual(@as(usize, 1), retried_then_failed_review.before.len);
    try std.testing.expectEqual(@as(usize, 2), retried_then_failed_review.after.len);
    try std.testing.expectEqual(types.ModelCallPurpose.turn, retried_then_failed_review.after[0].purpose);

    const only_review = stepModelCalls(&.{review_ok}, 0);
    try std.testing.expectEqual(@as(usize, 1), only_review.before.len);
    try std.testing.expectEqual(@as(usize, 0), only_review.after.len);
    try std.testing.expect(!isVisibleInFullTranscript(only_review.before[0]));
}
