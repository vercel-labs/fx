//! The records the engine writes for `/trace`, and the process-wide sink that
//! takes them. Like `debug_trace`, the sink is one per process: the host
//! installs it once, before any model call (fx's host keeps the records in
//! `src/core/workspace/diagnostics.zig`). Until a host installs one, and in a
//! host that installs none, such as the SDK's roots, the records go nowhere.
//! The engine never reads them back.
const std = @import("std");
const builtin = @import("builtin");
const text_utils = @import("shared").text_utils;
const types = @import("shared").types;

pub const max_model_len: usize = 64;
pub const max_error_len: usize = 48;
pub const max_stop_reason_len: usize = 48;
pub const max_gateway_schema_diagnostic_len: usize = 160;
pub const max_gateway_request_shape_len: usize = 512;
/// The gateway's own words for a failed call, so a trace says why it failed.
pub const max_gateway_error_message_len: usize = 200;
/// The gateway's generation ID and the provider that served the call, cut to
/// the same limit a model call record uses.
pub const max_generation_id_len: usize = types.model_call_text_max_bytes;
pub const max_served_by_len: usize = types.model_call_text_max_bytes;
/// The reasoning effort the request sent, cut to the name limit.
pub const max_effort_len: usize = types.ReasoningEffort.max_name_bytes;
/// Fits a custom connection's id (`configured_provider.max_id_bytes`, checked
/// where the agent runtime records a call).
pub const max_provider_len: usize = 64;

pub const NetworkCallKind = enum {
    gateway,
    web_search,
    web_fetch_target,
};

pub const NetworkCall = struct {
    kind: NetworkCallKind = .gateway,
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    status: u16 = 0,
    response_bytes: u32 = 0,
    input_tokens: u32 = 0,
    output_tokens: u32 = 0,
    /// Input tokens the provider read from its prompt cache and wrote to it;
    /// null when the reply reported none.
    cache_read_tokens: ?u32 = null,
    cache_write_tokens: ?u32 = null,
    /// Milliseconds from the call's start to its first streamed output; null
    /// when none arrived.
    first_output_ms: ?u32 = null,
    is_web_search: bool = false,
    web_search_requests: u32 = 0,
    turn_id: u64 = 0,
    step_id: u64 = 0,
    subagent_id: u64 = 0,
    model_buf: [max_model_len]u8 = @splat(0),
    model_len: u8 = 0,
    error_buf: [max_error_len]u8 = @splat(0),
    error_len: u8 = 0,
    stop_reason_buf: [max_stop_reason_len]u8 = @splat(0),
    stop_reason_len: u8 = 0,
    /// The provider's own reason behind the unified stop reason, such as
    /// Gemini's UNEXPECTED_TOOL_CALL behind `other`.
    provider_stop_reason_buf: [max_stop_reason_len]u8 = @splat(0),
    provider_stop_reason_len: u8 = 0,
    gateway_schema_diagnostic_buf: [max_gateway_schema_diagnostic_len]u8 = @splat(0),
    gateway_schema_diagnostic_len: u16 = 0,
    gateway_request_shape_buf: [max_gateway_request_shape_len]u8 = @splat(0),
    gateway_request_shape_len: u16 = 0,
    gateway_error_message_buf: [max_gateway_error_message_len]u8 = @splat(0),
    gateway_error_message_len: u16 = 0,
    generation_id_buf: [max_generation_id_len]u8 = @splat(0),
    generation_id_len: u16 = 0,
    served_by_buf: [max_served_by_len]u8 = @splat(0),
    served_by_len: u16 = 0,
    effort_buf: [max_effort_len]u8 = @splat(0),
    effort_len: u8 = 0,
    /// The provider a model call went to, such as `google`. Web search and
    /// fetch calls have none.
    provider_buf: [max_provider_len]u8 = @splat(0),
    provider_len: u8 = 0,

    pub fn model(self: *const NetworkCall) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    pub fn errorName(self: *const NetworkCall) []const u8 {
        return self.error_buf[0..self.error_len];
    }

    pub fn terminalStopReason(self: *const NetworkCall) []const u8 {
        return self.stop_reason_buf[0..self.stop_reason_len];
    }

    pub fn providerStopReason(self: *const NetworkCall) []const u8 {
        return self.provider_stop_reason_buf[0..self.provider_stop_reason_len];
    }

    pub fn gatewaySchemaDiagnostic(self: *const NetworkCall) []const u8 {
        return self.gateway_schema_diagnostic_buf[0..self.gateway_schema_diagnostic_len];
    }

    pub fn gatewayRequestShape(self: *const NetworkCall) []const u8 {
        return self.gateway_request_shape_buf[0..self.gateway_request_shape_len];
    }

    pub fn gatewayErrorMessage(self: *const NetworkCall) []const u8 {
        return self.gateway_error_message_buf[0..self.gateway_error_message_len];
    }

    pub fn generationId(self: *const NetworkCall) []const u8 {
        return self.generation_id_buf[0..self.generation_id_len];
    }

    pub fn servedBy(self: *const NetworkCall) []const u8 {
        return self.served_by_buf[0..self.served_by_len];
    }

    pub fn effort(self: *const NetworkCall) []const u8 {
        return self.effort_buf[0..self.effort_len];
    }

    pub fn setModel(self: *NetworkCall, name: []const u8) void {
        self.model_len = @intCast(keepPrefix(&self.model_buf, name));
    }

    pub fn setError(self: *NetworkCall, name: []const u8) void {
        self.error_len = @intCast(keepPrefix(&self.error_buf, name));
    }

    pub fn setTerminalStopReason(self: *NetworkCall, reason: []const u8) void {
        self.stop_reason_len = @intCast(keepPrefix(&self.stop_reason_buf, reason));
    }

    pub fn setProviderStopReason(self: *NetworkCall, reason: []const u8) void {
        self.provider_stop_reason_len = @intCast(keepPrefix(&self.provider_stop_reason_buf, reason));
    }

    pub fn setGatewaySchemaDiagnostic(self: *NetworkCall, diagnostic: []const u8) void {
        self.gateway_schema_diagnostic_len = @intCast(keepPrefix(&self.gateway_schema_diagnostic_buf, diagnostic));
    }

    pub fn setGatewayRequestShape(self: *NetworkCall, shape: []const u8) void {
        self.gateway_request_shape_len = @intCast(keepPrefix(&self.gateway_request_shape_buf, shape));
    }

    pub fn setGenerationId(self: *NetworkCall, id: []const u8) void {
        self.generation_id_len = @intCast(keepPrefix(&self.generation_id_buf, id));
    }

    pub fn setServedBy(self: *NetworkCall, provider: []const u8) void {
        self.served_by_len = @intCast(keepPrefix(&self.served_by_buf, provider));
    }

    pub fn setEffort(self: *NetworkCall, name: []const u8) void {
        self.effort_len = @intCast(keepPrefix(&self.effort_buf, name));
    }

    pub fn providerName(self: *const NetworkCall) []const u8 {
        return self.provider_buf[0..self.provider_len];
    }

    pub fn setProvider(self: *NetworkCall, name: []const u8) void {
        self.provider_len = @intCast(keepPrefix(&self.provider_buf, name));
    }

    /// Keeps `message` as one line the trace can quote: control bytes and
    /// double quotes become spaces and single quotes, and a cut never splits
    /// a UTF-8 sequence. Bytes that are not UTF-8 become `?`. The cut also
    /// keeps no part of a secret it splits, since `/trace` masks the kept
    /// text only when it finds a secret whole.
    pub fn setGatewayErrorMessage(self: *NetworkCall, message: []const u8) void {
        const kept = message[0..text_utils.secretSafePrefixLen(message, max_gateway_error_message_len)];
        var out: usize = 0;
        var at: usize = 0;
        while (at < kept.len) {
            const byte = kept[at];
            const width: usize = std.unicode.utf8ByteSequenceLength(byte) catch 0;
            const valid = width > 0 and at + width <= kept.len and
                (width == 1 or std.unicode.utf8ValidateSlice(kept[at .. at + width]));
            if (!valid) {
                if (out + 1 > max_gateway_error_message_len) break;
                self.gateway_error_message_buf[out] = '?';
                out += 1;
                at += 1;
                continue;
            }
            if (out + width > max_gateway_error_message_len) break;
            if (width == 1) {
                self.gateway_error_message_buf[out] = switch (byte) {
                    0...0x1f, 0x7f => ' ',
                    '"' => '\'',
                    else => byte,
                };
            } else {
                @memcpy(self.gateway_error_message_buf[out .. out + width], kept[at .. at + width]);
            }
            out += width;
            at += width;
        }
        self.gateway_error_message_len = @intCast(out);
    }

    /// Failure predicate shared by the /trace renderer and the lifetime
    /// counters so the window and the session totals never disagree.
    pub fn isError(self: *const NetworkCall) bool {
        return self.error_len > 0 or (self.status != 0 and self.status >= 400);
    }
};

/// Copies the longest prefix of `value` that fits `buf` and does not end
/// inside a UTF-8 sequence, and returns its length.
fn keepPrefix(buf: []u8, value: []const u8) usize {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    return kept.len;
}

pub const OutputLimitAction = enum {
    ran_complete_calls,
    asked_smaller_steps,
    /// The reply was cut before any tool call; the model goes on from its text.
    continued_text,
    /// The reply was cut before any text or tool call; the model takes a
    /// smaller step.
    asked_to_act,
    ended_turn,
};

/// What the caller reports. Strings are copied, and cut on a UTF-8 boundary.
pub const OutputLimitRecord = struct {
    model: []const u8,
    subagent_id: u64 = 0,
    turn_id: u64,
    step_id: u64,
    /// The limit the request asked for, or null when fx sent none.
    output_limit: ?u32,
    /// The limit fx raised the rest of the turn to, if it did.
    raised_to: ?u32,
    output_tokens: ?u64,
    complete_calls: usize,
    cut_calls: usize,
    /// Cut replies in a row, this one included.
    in_a_row: usize,
    /// The tool the first cut call named.
    cut_tool: ?[]const u8,
    action: OutputLimitAction,
};

pub const SubagentTurnStart = struct {
    subagent_id: u64,
    session_id: []const u8,
    model: []const u8,
    effort: []const u8,
    prompt: []const u8,
    started_at_ms: i64,
};

pub const ModelCatalogKind = enum {
    load,
    lookup,
    image_gate,
};

/// Bytes a catalog event's detail keeps (`model_catalog_metrics.zig`).
pub const model_catalog_detail_bytes: usize = 256;

/// Where the records go. Each function copies what it keeps before it
/// returns.
/// An automatic review's `/trace` record: the engine sends one when the turn
/// reuses a hold from an earlier review (the host records its own reviews).
/// Bytes kept of a failed send's error name, such as `ConnectionRefused`.
pub const auto_review_max_error_name_len: usize = 40;

/// What one send to the reviewer returned.
pub const AutoReviewAttemptResult = enum(u8) { answered, malformed, timed_out, transient_failure, permanent_failure, call_failed, cancelled };

/// One send to the reviewer: its result, how long it took, and for a failed
/// send what failed.
pub const AutoReviewAttempt = struct {
    result: AutoReviewAttemptResult,
    elapsed_ms: u32,
    error_name_buf: [auto_review_max_error_name_len]u8 = @splat(0),
    error_name_len: u8 = 0,
    /// The reviewer's HTTP status, or 0 when none came.
    http_status: u16 = 0,

    pub fn init(result: AutoReviewAttemptResult, elapsed_ms: u32, error_name: []const u8, http_status: u16) AutoReviewAttempt {
        var attempt: AutoReviewAttempt = .{ .result = result, .elapsed_ms = elapsed_ms, .http_status = http_status };
        attempt.error_name_len = @intCast(autoReviewCopyInto(&attempt.error_name_buf, error_name));
        return attempt;
    }

    /// The error or condition that failed the send; empty otherwise.
    pub fn errorName(self: *const AutoReviewAttempt) []const u8 {
        return self.error_name_buf[0..self.error_name_len];
    }
};

pub const AutoReviewOutcome = enum(u8) {
    /// The reviewer cleared the action, and fx ran it.
    clear,
    /// The reviewer cautioned, and fx held the action.
    caution,
    /// No decision: no reviewer, no review context, a spent review budget,
    /// or a reviewer request that failed. fx held the action.
    unavailable,
    /// The reviewer couldn't check the evidence, and fx held the action.
    held,
    /// The review ended with an error, such as a cancel.
    @"error",
};

pub const AutoReviewOrigin = enum(u8) { root, subagent };

/// The reviewer's risk, or `none` when it gave no decision.
pub const AutoReviewRisk = enum(u8) { none, low, medium, high, critical };

pub const AutoReviewRecord = struct {
    outcome: AutoReviewOutcome,
    risk: AutoReviewRisk = .none,
    origin: AutoReviewOrigin = .root,
    reused: bool = false,
    elapsed_ms: u32 = 0,
    call_id: []const u8,
    tool_name: []const u8,
    action_kind: []const u8 = "",
    action: []const u8 = "",
    reason: []const u8 = "",
    rationale: []const u8 = "",
    attempts: []const AutoReviewAttempt = &.{},
    attempts_omitted: u16 = 0,
    at_ms: i64,
};

fn autoReviewCopyInto(buf: []u8, value: []const u8) usize {
    const kept = @import("shared").text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    return kept.len;
}

pub const Sink = struct {
    network_call: *const fn (call: NetworkCall) void,
    subagent_turn_start: *const fn (start: SubagentTurnStart) void,
    subagent_turn_end: *const fn (subagent_id: u64, outcome: []const u8) void,
    /// `detail` is the formatted text, at most one byte past
    /// `model_catalog_detail_bytes`; `cut` is true when the text did not fit.
    model_catalog_event: *const fn (failed: bool, kind: ModelCatalogKind, detail: []const u8, cut: bool) void,
    output_limit_stop: *const fn (stop: OutputLimitRecord) void,
    auto_review: *const fn (record: AutoReviewRecord) void,
};

const NoSink = struct {
    fn networkCall(_: NetworkCall) void {}
    fn subagentTurnStart(_: SubagentTurnStart) void {}
    fn subagentTurnEnd(_: u64, _: []const u8) void {}
    fn modelCatalogEvent(_: bool, _: ModelCatalogKind, _: []const u8, _: bool) void {}
    fn outputLimitStop(_: OutputLimitRecord) void {}
    fn autoReview(_: AutoReviewRecord) void {}
};

const no_sink = Sink{
    .network_call = NoSink.networkCall,
    .subagent_turn_start = NoSink.subagentTurnStart,
    .subagent_turn_end = NoSink.subagentTurnEnd,
    .model_catalog_event = NoSink.modelCatalogEvent,
    .output_limit_stop = NoSink.outputLimitStop,
    .auto_review = NoSink.autoReview,
};

var installed: std.atomic.Value(*const Sink) = .init(&no_sink);

/// Installs the process's sink and returns the one it replaces. The host calls
/// it once, before any thread that can make a model call starts; a second,
/// different sink is a bug outside tests. A test that installs a sink puts the
/// old one back with this same call, in a `defer`.
pub fn install(sink: *const Sink) *const Sink {
    const old = installed.swap(sink, .acq_rel);
    if (!builtin.is_test) std.debug.assert(old == &no_sink or old == sink);
    return old;
}

fn current() *const Sink {
    return installed.load(.acquire);
}

pub fn recordNetworkCall(call: NetworkCall) void {
    current().network_call(call);
}

pub fn recordSubagentTurnStart(start: SubagentTurnStart) void {
    current().subagent_turn_start(start);
}

/// Records how subagent turn `subagent_id` ended.
pub fn recordSubagentTurnEnd(subagent_id: u64, outcome: []const u8) void {
    current().subagent_turn_end(subagent_id, outcome);
}

/// Formats one catalog event's detail as the host's record did, into a buffer
/// one byte past what it keeps, so the host's cut sees the same bytes.
pub fn recordModelCatalogEvent(failed: bool, kind: ModelCatalogKind, comptime fmt: []const u8, args: anytype) void {
    var buf: [model_catalog_detail_bytes + 1]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    var cut = false;
    writer.print(fmt, args) catch {
        cut = true;
    };
    current().model_catalog_event(failed, kind, writer.buffered(), cut);
}

pub fn recordOutputLimitStop(stop: OutputLimitRecord) void {
    current().output_limit_stop(stop);
}

pub fn recordAutoReview(record: AutoReviewRecord) void {
    current().auto_review(record);
}
