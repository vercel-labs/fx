//! The record of one settled model request, which Ctrl+O shows where it
//! happened (`types.ModelCallRecord`). Pure: the caller says when the
//! request started and when it settled.

const std = @import("std");
const types = @import("../../shared/types.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const served_model = @import("../../config/served_model.zig");
const text_utils = @import("../../shared/text_utils.zig");

/// Takes each settled request's record from a caller that makes model
/// requests outside the turn loop, such as compaction. The record borrows
/// its strings for the call; a sink that keeps it copies it.
pub const Sink = struct {
    context: *anyopaque,
    record_fn: *const fn (context: *anyopaque, record: types.ModelCallRecord) void,
    /// Who the requests go to, as the record names it.
    provider: []const u8,
    /// Whether the requests go to a custom connection, the only kind whose
    /// reply's model name fx compares with the requested one.
    custom_connection: bool = false,

    pub fn record(self: Sink, value: types.ModelCallRecord) void {
        self.record_fn(self.context, value);
    }
};

/// Keeps a reply's model name on the record only for a custom connection.
/// AI Gateway and the built-in providers name their own models, which fx
/// does not compare.
pub fn gateServedModel(record: *types.ModelCallRecord, custom_connection: bool) void {
    if (!custom_connection or !record.purpose.affectsServedModel()) record.served_model = null;
}

/// `ofResult` for a request a sink makes, with its served model gated by the
/// sink's connection kind.
pub fn ofSinkResult(
    sink: Sink,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record = ofResult(sink.provider, model, purpose, started_ms, settled_ms, result, stop_requested);
    gateServedModel(&record, sink.custom_connection);
    return record;
}

/// The record of a request that settled with a result, borrowing its
/// strings. Provider text that `types.validModelCallText` refuses is left
/// out, so a record never fails its own checks when saved or replayed. A
/// stop asked for while it streamed (`stop_requested`) makes what came so
/// far a cancelled call.
pub fn ofResult(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    result: *const agent_stream_provider.Result,
    stop_requested: bool,
) types.ModelCallRecord {
    var record: types.ModelCallRecord = .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .provider = provider,
        .model = model,
    };
    switch (result.*) {
        .completed => |*completed| {
            const completion = completed.completion;
            record.generation_id = checked(completion.generation_id);
            record.served_by = checked(completion.resolved_provider);
            record.served_model = servedAnswer(model, completion.served_model);
            record.routed_model = checked(completion.routed_model);
            if (completion.finish_reason) |reason| record.finish = @tagName(reason);
            const receipt = completion.receipt();
            record.initial_input_tokens = types.continuedInitialInputTokens(completion.initial_input_tokens, completion.usage.input_tokens);
            record.input_tokens = receipt.usage.input_tokens;
            record.output_tokens = receipt.usage.output_tokens;
            record.cache_read_tokens = receipt.usage.cache_read_tokens;
            record.cache_write_tokens = receipt.usage.cache_write_tokens;
            record.reasoning_tokens = receipt.usage.reasoning_tokens;
            record.gateway_cost = switch (receipt.price) {
                .reported => |amount| if (amount.unit == .usd) amount.value else null,
                else => null,
            };
            if (stop_requested) record.outcome = .cancelled;
        },
        .failed => |*failure| {
            record.outcome = .failed;
            record.failure = @tagName(failure.kind);
            if (failure.retry_after_seconds) |seconds| record.retry_after_s = std.math.cast(u32, seconds);
        },
    }
    return record;
}

/// The record of a request that ended in an error instead of a result:
/// cancelled when it was stopped, failed otherwise.
pub fn ofError(
    provider: []const u8,
    model: []const u8,
    purpose: types.ModelCallPurpose,
    started_ms: i64,
    settled_ms: i64,
    cancelled: bool,
    err: anyerror,
) types.ModelCallRecord {
    return .{
        .at_ms = settled_ms,
        .elapsed_ms = elapsed(started_ms, settled_ms),
        .purpose = purpose,
        .outcome = if (cancelled) .cancelled else .failed,
        .provider = provider,
        .model = model,
        .failure = if (cancelled) null else @errorName(err),
    };
}

/// The provider's words on a failed call as its record keeps them
/// (`types.ModelCallRecord.failure_detail`): line breaks and tabs become
/// spaces, other control characters are left out, and the cut to
/// `types.model_call_text_max_bytes` keeps no part of a secret it splits.
/// `words` comes masked (`gateway_step.providerFailureWords`). Null when no
/// text is left. The result is in `arena`.
pub fn failureDetail(arena: std.mem.Allocator, words: []const u8) !?[]const u8 {
    const spaced = try arena.dupe(u8, words);
    for (spaced) |*byte| switch (byte.*) {
        '\n', '\r', '\t' => byte.* = ' ',
        else => {},
    };
    const visible = std.mem.trim(u8, try text_utils.dupeWithoutControls(arena, spaced), " ");
    const kept = visible[0..text_utils.secretSafePrefixLen(visible, types.model_call_text_max_bytes)];
    return checked(text_utils.utf8PrefixByBytes(kept, types.model_call_text_max_bytes));
}

test "a failed call's words are kept as one line a record may hold" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "cyber_policy: flagged. Try again.",
        (try failureDetail(arena, " cyber_policy: flagged.\nTry\tagain.\x1b ")).?,
    );
    const cut = (try failureDetail(arena, text_utils.repeat("word ", 80))).?;
    try std.testing.expect(cut.len <= types.model_call_text_max_bytes);
    try std.testing.expect(std.mem.startsWith(u8, cut, "word word"));
    // A token too long to tell from a key is not cut in two.
    const long_token: [400]u8 = @splat('w');
    try std.testing.expectEqual(@as(?[]const u8, null), try failureDetail(arena, &long_token));
    try std.testing.expectEqual(@as(?[]const u8, null), try failureDetail(arena, "\n\x1b\t"));
}

/// A clock that steps back never makes a negative duration.
fn elapsed(started_ms: i64, settled_ms: i64) u64 {
    return @intCast(@max(settled_ms - started_ms, 0));
}

fn checked(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (types.validModelCallText(value)) value else null;
}

/// The reply's model when it differs from the requested one, else null. The
/// record keeps only a different answer, as the notice and `fx ask --json` do.
fn servedAnswer(requested: []const u8, reply: ?[]const u8) ?[]const u8 {
    const served = checked(reply) orelse return null;
    return if (served_model.differs(requested, served)) served else null;
}

test "a settled request's record keeps its outcome, cost and checked provider ids" {
    var completed: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .stop,
        .generation_id = "gen_01JC7P5XQ2M8VZ",
        .resolved_provider = "bedrock",
        .usage = .{ .input_tokens = 1240, .output_tokens = 56, .cache_read_tokens = 900 },
    } } };
    const record = ofResult("gateway", "anthropic/claude-opus-4.8", .turn, 1_000, 3_140, &completed, false);
    try std.testing.expectEqual(@as(i64, 3_140), record.at_ms);
    try std.testing.expectEqual(@as(u64, 2_140), record.elapsed_ms);
    try std.testing.expectEqual(types.ModelCallOutcome.completed, record.outcome);
    try std.testing.expectEqualStrings("gen_01JC7P5XQ2M8VZ", record.generation_id.?);
    try std.testing.expectEqualStrings("bedrock", record.served_by.?);
    try std.testing.expectEqualStrings("stop", record.finish.?);
    try std.testing.expectEqual(@as(?u64, 1240), record.input_tokens);
    try std.testing.expectEqual(@as(?u64, 56), record.output_tokens);

    var failed: agent_stream_provider.Result = .{ .failed = .{ .kind = .rate_limited, .retry_after_seconds = 4 } };
    const refused = ofResult("codex", "gpt-5.2", .compaction, 5_000, 4_000, &failed, false);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, refused.outcome);
    try std.testing.expectEqualStrings("rate_limited", refused.failure.?);
    try std.testing.expectEqual(@as(?u32, 4), refused.retry_after_s);
    try std.testing.expectEqual(@as(u64, 0), refused.elapsed_ms);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, refused.purpose);

    // A result that comes back after a stop was asked for is a cancelled
    // call; a failure stays a failure.
    try std.testing.expectEqual(types.ModelCallOutcome.cancelled, ofResult("gateway", "m", .turn, 0, 0, &completed, true).outcome);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, ofResult("gateway", "m", .turn, 0, 0, &failed, true).outcome);
}

test "a settled request's record leaves out provider text that could forge a line" {
    var completed: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .generation_id = "gen_\x1b[2Jcleared",
        .resolved_provider = "line\nbreak",
    } } };
    const record = ofResult("gateway", "m", .turn, 0, 0, &completed, false);
    try std.testing.expect(record.generation_id == null);
    try std.testing.expect(record.served_by == null);
    try std.testing.expect(record.finish == null);
}

test "a served model is kept only for a custom connection" {
    var other: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .served_model = "llama3" } } };
    var gateway_record = ofResult("gateway", "gpt-4o", .turn, 0, 0, &other, false);
    gateServedModel(&gateway_record, false);
    try std.testing.expect(gateway_record.served_model == null);

    var custom_record = ofResult("host1", "gpt-4o", .turn, 0, 0, &other, false);
    gateServedModel(&custom_record, true);
    try std.testing.expectEqualStrings("llama3", custom_record.served_model.?);
}

test "a gateway reply's routed model stays on the record, and no served model notice comes of it" {
    var routed: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .routed_model = "anthropic/claude-sonnet-4.5" } } };
    var record = ofResult("gateway", "vmc/team-alias", .turn, 0, 0, &routed, false);
    gateServedModel(&record, false);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4.5", record.routed_model.?);
    try std.testing.expect(record.served_model == null);

    var unsafe: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .routed_model = "openai/gpt-5\x1b[2J" } } };
    try std.testing.expect(ofResult("gateway", "vmc/team-alias", .turn, 0, 0, &unsafe, false).routed_model == null);

    var failed: agent_stream_provider.Result = .{ .failed = .{ .kind = .server_error } };
    try std.testing.expect(ofResult("gateway", "vmc/team-alias", .turn, 0, 0, &failed, false).routed_model == null);
}

test "a record keeps the served model only when the reply named a different model" {
    var other: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .served_model = "llama3" } } };
    try std.testing.expectEqualStrings("llama3", ofResult("gateway", "gpt-4o", .turn, 0, 0, &other, false).served_model.?);

    var snapshot: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .served_model = "gpt-4o-2024-08-06" } } };
    try std.testing.expect(ofResult("gateway", "gpt-4o", .turn, 0, 0, &snapshot, false).served_model == null);

    var same: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .served_model = "GPT-4O" } } };
    try std.testing.expect(ofResult("gateway", "gpt-4o", .turn, 0, 0, &same, false).served_model == null);

    var unsafe: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .stop, .served_model = "llama\x1b[2J" } } };
    try std.testing.expect(ofResult("gateway", "gpt-4o", .turn, 0, 0, &unsafe, false).served_model == null);
}

test "a request that ends in an error is recorded as cancelled or failed" {
    const stopped = ofError("gateway", "m", .turn, 10, 25, true, error.Canceled);
    try std.testing.expectEqual(types.ModelCallOutcome.cancelled, stopped.outcome);
    try std.testing.expect(stopped.failure == null);
    try std.testing.expectEqual(@as(u64, 15), stopped.elapsed_ms);
    const broken = ofError("gateway", "m", .compaction, 10, 25, false, error.ConnectionResetByPeer);
    try std.testing.expectEqual(types.ModelCallOutcome.failed, broken.outcome);
    try std.testing.expectEqualStrings("ConnectionResetByPeer", broken.failure.?);
    try std.testing.expectEqual(types.ModelCallPurpose.compaction, broken.purpose);
}

test "ofResult stores initial_input_tokens only when strictly between zero and input_tokens" {
    const Case = struct { initial: ?u64, total: ?u64, expected: ?u64 };
    const cases = [_]Case{
        .{ .initial = 13_600, .total = 91_394, .expected = 13_600 },
        .{ .initial = 1, .total = 2, .expected = 1 },
        .{ .initial = 0, .total = 91_394, .expected = null },
        .{ .initial = 91_394, .total = 91_394, .expected = null },
        .{ .initial = 200_000, .total = 91_394, .expected = null },
        .{ .initial = 13_600, .total = 0, .expected = null },
        .{ .initial = 13_600, .total = null, .expected = null },
        .{ .initial = null, .total = 91_394, .expected = null },
    };
    for (cases) |case| {
        var result: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
            .finish_reason = .stop,
            .usage = .{ .input_tokens = case.total },
            .initial_input_tokens = case.initial,
        } } };
        const record = ofResult("gateway", "google/gemini-4-neon", .turn, 0, 10, &result, false);
        try std.testing.expectEqual(case.expected, record.initial_input_tokens);
        try std.testing.expectEqual(case.total, record.input_tokens);
    }

    var cancelled: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .stop,
        .usage = .{ .input_tokens = 91_394 },
        .initial_input_tokens = 200_000,
    } } };
    const cancelled_record = ofResult("gateway", "google/gemini-4-neon", .turn, 0, 10, &cancelled, true);
    try std.testing.expectEqual(types.ModelCallOutcome.cancelled, cancelled_record.outcome);
    try std.testing.expectEqual(@as(?u64, null), cancelled_record.initial_input_tokens);
}

test "ModelCallPurpose.vision does not affect served model and ofResult records cache, reasoning, and reported USD cost" {
    const session_usage = @import("../../session_usage/session_usage.zig");
    try std.testing.expect(types.ModelCallPurpose.turn.affectsServedModel());
    try std.testing.expect(types.ModelCallPurpose.compaction.affectsServedModel());
    try std.testing.expect(!types.ModelCallPurpose.vision.affectsServedModel());
    try std.testing.expect(types.ModelCallPurpose.turn.affectsServedBy());
    try std.testing.expect(types.ModelCallPurpose.compaction.affectsServedBy());
    try std.testing.expect(!types.ModelCallPurpose.vision.affectsServedBy());

    const usd = try session_usage.parseDecimal("0.005");
    var completed: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .stop,
        .served_model = "other-vision",
        .usage = .{ .input_tokens = 10, .output_tokens = 4, .cache_read_tokens = 3, .cache_write_tokens = 2, .reasoning_tokens = 1 },
        .price = .{ .reported = .{ .unit = .usd, .value = usd } },
    } } };
    var rec = ofResult("custom", "vision-m", .vision, 0, 5, &completed, false);
    try std.testing.expectEqual(@as(?u64, 3), rec.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 2), rec.cache_write_tokens);
    try std.testing.expectEqual(@as(?u64, 1), rec.reasoning_tokens);
    try std.testing.expectEqual(@as(?session_usage.Decimal, usd), rec.gateway_cost);
    gateServedModel(&rec, true);
    try std.testing.expect(rec.served_model == null);

    var credits: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .stop,
        .price = .{ .reported = .{ .unit = .credits, .value = usd } },
    } } };
    try std.testing.expect(ofResult("gateway", "m", .vision, 0, 1, &credits, false).gateway_cost == null);
    var estimated: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .stop,
        .price = .{ .estimated = .{ .unit = .usd, .value = usd } },
    } } };
    try std.testing.expect(ofResult("gateway", "m", .vision, 0, 1, &estimated, false).gateway_cost == null);
}
