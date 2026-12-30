// In-memory ring buffer of recent gateway HTTP calls. Used by /trace
// to surface latency / error patterns without forcing a persistent trace
// log. Process-wide and lock-protected: callers do not need to plumb the
// buffer through their context.
//
// A second ring keeps only the calls that failed, so a failure stays in the
// report however many calls succeed after it.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const chat_totals = @import("../shared/chat_totals.zig");

pub const max_model_len: usize = 64;
const max_error_len: usize = 48;
const max_stop_reason_len: usize = 48;
const max_gateway_schema_diagnostic_len: usize = 160;
const max_gateway_request_shape_len: usize = 512;
/// The gateway's own words for a failed call, so a trace says why it failed.
const max_gateway_error_message_len: usize = 200;
/// The gateway's generation ID and the provider that served the call, cut to
/// the same limit a model call record uses.
const max_generation_id_len: usize = types.model_call_text_max_bytes;
const max_served_by_len: usize = types.model_call_text_max_bytes;
/// The reasoning effort the request sent, cut to the name limit.
const max_effort_len: usize = types.ReasoningEffort.max_name_bytes;
/// Fits a custom connection's id (`configured_provider.max_id_bytes`, checked
/// where the agent runtime records a call).
pub const max_provider_len: usize = 64;
const max_host_len: usize = 255;
const max_dns_error_len: usize = 24;
const max_so_error_len: usize = 24;
const max_x_vercel_id_len: usize = 64;
pub const ring_capacity: usize = if (builtin.target.cpu.arch.isWasm()) 16 else 128;
/// Failed calls kept apart from the window, so later successful calls never
/// push them out.
pub const failure_ring_capacity: usize = if (builtin.target.cpu.arch.isWasm()) 8 else 64;

pub const NetworkCallKind = enum {
    gateway,
    web_search,
    web_fetch_target,
    auto_review,
};

pub const Delivery = enum(u8) {
    definitely_unsent,
    possibly_sent,
};

pub const NetworkCall = struct {
    kind: NetworkCallKind = .gateway,
    started_at_ms: i64 = 0,
    duration_ms: u32 = 0,
    /// Elapsed awake milliseconds measured beside wall-clock `duration_ms`;
    /// null when not measured, so a sub-millisecond call still keeps `0`.
    awake_ms: ?u32 = null,
    status: u16 = 0,
    request_bytes: u32 = 0,
    response_bytes: u32 = 0,
    /// The input and output tokens the reply reported; null when it reported
    /// none, so a reply without usage is not read as one that used no tokens.
    input_tokens: ?u32 = null,
    output_tokens: ?u32 = null,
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
    /// The chat whose work sent the call (`diagnostics.openChat`); 0 when
    /// the sender named none.
    chat: u64 = 0,
    /// Which send of a turn's request the call was (`TraceContext.try_number`),
    /// or 0 for any other call.
    try_number: u16 = 0,
    /// How a reply that came back whole classifies
    /// (`types.classifyProviderCompletion`); null for a call that returned
    /// no reply, which `status` and `error` describe.
    disposition: ?types.ProviderCompletionDisposition = null,
    /// How the gateway classed the provider's error, such as `non_retryable`,
    /// which decides whether fx sends the request again; null when the reply
    /// carried no provider error.
    failure_cause: ?types.ProviderFailureCause = null,
    /// Steering cancelled the call and the turn went on with it
    /// (`markReplacedBySteering`): the call was replaced, not failed.
    replaced_by_steering: bool = false,
    /// Whether the request may have left this process before the call settled;
    /// null when the caller did not report delivery certainty.
    delivery: ?Delivery = null,
    /// Recovery backoff and offline probe steps on this send; null when unset.
    backoff_step: ?u8 = null,
    offline_step: ?u8 = null,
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
    /// Target hostname only (no scheme, credentials, path, or port).
    host_buf: [max_host_len]u8 = @splat(0),
    host_len: u8 = 0,
    dns_error_buf: [max_dns_error_len]u8 = @splat(0),
    dns_error_len: u8 = 0,
    so_error_buf: [max_so_error_len]u8 = @splat(0),
    so_error_len: u8 = 0,
    x_vercel_id_buf: [max_x_vercel_id_len]u8 = @splat(0),
    x_vercel_id_len: u8 = 0,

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

    pub fn host(self: *const NetworkCall) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    /// Keeps only the hostname portion of `value`, stripping any scheme,
    /// userinfo credentials, path, query, fragment, or port (RULES S3).
    pub fn setHost(self: *NetworkCall, value: []const u8) void {
        const clean = hostnameOnly(value);
        const safe = if (text_utils.textHoldsDelimitedKey(clean)) "[redacted]" else clean;
        self.host_len = @intCast(keepPrefix(&self.host_buf, safe));
    }

    pub fn dnsError(self: *const NetworkCall) []const u8 {
        return self.dns_error_buf[0..self.dns_error_len];
    }

    pub fn setDnsError(self: *NetworkCall, value: []const u8) void {
        self.dns_error_len = @intCast(keepPrefix(&self.dns_error_buf, value));
    }

    pub fn soError(self: *const NetworkCall) []const u8 {
        return self.so_error_buf[0..self.so_error_len];
    }

    pub fn setSoError(self: *NetworkCall, value: []const u8) void {
        self.so_error_len = @intCast(keepPrefix(&self.so_error_buf, value));
    }

    pub fn xVercelId(self: *const NetworkCall) []const u8 {
        return self.x_vercel_id_buf[0..self.x_vercel_id_len];
    }

    /// Validates an `x-vercel-id` header against the strict printable-ASCII
    /// allowlist (`[A-Za-z0-9:._-]`) and checks the full value for embedded
    /// secrets *before* truncating to `max_x_vercel_id_len`, failing closed to
    /// `[redacted]` (`text_utils.sanitizeHeaderForTrace`, RULES S3).
    pub fn setXVercelId(self: *NetworkCall, value: []const u8) void {
        self.x_vercel_id_len = @intCast(text_utils.sanitizeHeaderForTrace(&self.x_vercel_id_buf, value).len);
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
    /// counters so the window and the session totals never disagree. A reply
    /// that did not answer its request failed, though its status was 200.
    pub fn isError(self: *const NetworkCall) bool {
        if (self.replaced_by_steering) return false;
        return self.error_len > 0 or (self.status != 0 and self.status >= 400) or self.unanswered() != null;
    }

    /// How a reply that did not answer its request failed, or null for an
    /// answer, even one cut at its length limit, and for a call with no reply.
    pub fn unanswered(self: *const NetworkCall) ?types.ProviderCompletionDisposition {
        const disposition = self.disposition orelse return null;
        return switch (disposition) {
            .completed, .length_limited => null,
            .interrupted, .provider_failure, .invalid_completion => disposition,
            // Only a turn's finish takes these; a reply never does.
            .step_limited, .kept_failure => null,
        };
    }
};

/// Extracts the hostname portion of `raw`, omitting any scheme, userinfo,
/// path, query, fragment, port, or values with spaces or control characters.
fn hostnameOnly(raw: []const u8) []const u8 {
    var value = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.find(u8, value, "://")) |scheme_end| value = value[scheme_end + 3 ..];
    if (std.mem.findAny(u8, value, "/?#")) |path_start| value = value[0..path_start];
    if (std.mem.findScalarLast(u8, value, '@')) |at| value = value[at + 1 ..];
    if (value.len == 0) return "";
    if (value[0] == '[') {
        const close = std.mem.findScalar(u8, value, ']') orelse return "";
        value = if (close > 1) value[0 .. close + 1] else return "";
    } else if (std.mem.findScalar(u8, value, ':')) |first_colon| {
        if (std.mem.findScalarLast(u8, value, ':') == first_colon) {
            value = value[0..first_colon];
        }
    }
    for (value) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return "";
    }
    return value;
}

/// Copies the longest prefix of `value` that fits `buf` and does not end
/// inside a UTF-8 sequence, and returns its length.
fn keepPrefix(buf: []u8, value: []const u8) usize {
    const kept = text_utils.utf8PrefixByBytes(value, buf.len);
    @memcpy(buf[0..kept.len], kept);
    return kept.len;
}

var mutex: std.Io.Mutex = .init;
// All-zero so it lands in .bss; snapshots read only `stored` slots.
var ring: [ring_capacity]NetworkCall = std.mem.zeroes([ring_capacity]NetworkCall);
var head: usize = 0;
var stored: usize = 0;
// All-zero so it lands in .bss; snapshots read only `failures_stored` slots.
var failures: [failure_ring_capacity]NetworkCall = std.mem.zeroes([failure_ring_capacity]NetworkCall);
var failures_head: usize = 0;
var failures_stored: usize = 0;

/// Totals since fx started, and since each chat opened. Unlike the ring,
/// these never evict: the /trace report must answer "did anything fail all
/// session" even after the window slides.
pub const LifetimeStats = struct {
    total_calls: u64 = 0,
    ok_calls: u64 = 0,
    error_calls: u64 = 0,
    /// Calls that steering cancelled and replaced; neither ok nor errors.
    replaced_calls: u64 = 0,
    total_duration_ms: u64 = 0,
    /// Turn buckets dropped to make room for newer ones. Zero means the
    /// rendered turns list covers every tagged turn in the session.
    evicted_turns: u64 = 0,
};

/// Bounded per-turn accounting for model calls. Turn ids increase
/// monotonically within a process, so a full table evicts the coldest turn.
pub const turn_rollup_capacity: usize = 16;

pub const TurnRollup = struct {
    turn_id: u64 = 0,
    /// The chat of the turn's first call.
    chat: u64 = 0,
    calls: u32 = 0,
    error_calls: u32 = 0,
    subagent_calls: u32 = 0,
    total_duration_ms: u64 = 0,
    first_started_at_ms: i64 = 0,
};

var lifetime: LifetimeStats = .{};
/// The same totals for each open chat, so a chat's trace counts only its own calls.
var chat_lifetimes: chat_totals.ChatTotals(LifetimeStats) = .{};
var turn_rollups: [turn_rollup_capacity]TurnRollup = @splat(.{});
var turn_rollup_count: usize = 0;

pub fn record(call: NetworkCall) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    ring[head] = call;
    head = (head + 1) % ring_capacity;
    if (stored < ring_capacity) stored += 1;
    // Under the same lock, so a snapshot never sees a failure in the window
    // that the failure ring does not hold yet.
    if (call.isError()) {
        failures[failures_head] = call;
        failures_head = (failures_head + 1) % failure_ring_capacity;
        if (failures_stored < failure_ring_capacity) failures_stored += 1;
    }
    recordLifetime(call);
}

fn recordLifetime(call: NetworkCall) void {
    addCall(&lifetime, call);
    chat_lifetimes.add(call.chat, addCall, call);
    if (call.turn_id == 0) return;
    const rollup = turnRollupFor(call.turn_id, call.chat);
    rollup.calls += 1;
    if (call.isError()) rollup.error_calls += 1;
    if (call.subagent_id != 0) rollup.subagent_calls += 1;
    rollup.total_duration_ms += call.duration_ms;
    if (call.started_at_ms > 0 and
        (rollup.first_started_at_ms == 0 or call.started_at_ms < rollup.first_started_at_ms))
    {
        rollup.first_started_at_ms = call.started_at_ms;
    }
}

fn addCall(stats: *LifetimeStats, call: NetworkCall) void {
    stats.total_calls += 1;
    if (call.replaced_by_steering) {
        stats.replaced_calls += 1;
    } else if (call.isError()) {
        stats.error_calls += 1;
    } else {
        stats.ok_calls += 1;
    }
    stats.total_duration_ms += call.duration_ms;
}

/// Moves a counted failure to the replaced calls.
fn moveErrorToReplaced(stats: *LifetimeStats, _: void) void {
    stats.error_calls -|= 1;
    stats.replaced_calls += 1;
}

/// Marks the newest call of step `step_id` in turn `turn_id`, from `subagent_id`'s agent, that a cancel ended as
/// replaced by steering: steering cancelled it, and the turn went on with the steering. It leaves the failures,
/// in the window, the kept failures, and the totals, since nothing failed. A call the window no longer holds, or
/// one that ended any other way, stays as it is.
pub fn markReplacedBySteering(turn_id: u64, step_id: u64, subagent_id: u64) void {
    if (turn_id == 0) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    var offset: usize = 0;
    const slot = while (offset < stored) : (offset += 1) {
        const index = (head + ring_capacity - 1 - offset) % ring_capacity;
        const call = &ring[index];
        if (call.turn_id == turn_id and call.step_id == step_id and call.subagent_id == subagent_id) break call;
    } else return;
    if (slot.replaced_by_steering or !std.mem.eql(u8, slot.errorName(), "Cancelled")) return;
    const counted_as_error = slot.isError();
    slot.replaced_by_steering = true;
    if (!counted_as_error) return;
    moveErrorToReplaced(&lifetime, {});
    chat_lifetimes.add(slot.chat, moveErrorToReplaced, {});
    for (turn_rollups[0..turn_rollup_count]) |*rollup| {
        if (rollup.turn_id == turn_id) rollup.error_calls -|= 1;
    }
    dropKeptFailure(slot);
}

/// Removes `call`'s copy from the kept failures, keeping the others in order. It shifts the newer ones back in
/// place: a copy of the ring would hold `failure_ring_capacity` calls, more than the WebAssembly core's memory limit leaves room for.
fn dropKeptFailure(call: *const NetworkCall) void {
    const oldest = (failures_head + failure_ring_capacity - failures_stored) % failure_ring_capacity;
    var offset: usize = 0;
    const found = while (offset < failures_stored) : (offset += 1) {
        const entry = &failures[(oldest + offset) % failure_ring_capacity];
        if (entry.started_at_ms == call.started_at_ms and entry.turn_id == call.turn_id and
            entry.step_id == call.step_id and entry.subagent_id == call.subagent_id) break offset;
    } else return;
    var index = found;
    while (index + 1 < failures_stored) : (index += 1) {
        failures[(oldest + index) % failure_ring_capacity] = failures[(oldest + index + 1) % failure_ring_capacity];
    }
    failures_stored -= 1;
    failures_head = (failures_head + failure_ring_capacity - 1) % failure_ring_capacity;
}

fn addEvictedTurn(stats: *LifetimeStats, _: void) void {
    stats.evicted_turns += 1;
}

fn turnRollupFor(turn_id: u64, chat: u64) *TurnRollup {
    var oldest: usize = 0;
    var i: usize = 0;
    while (i < turn_rollup_count) : (i += 1) {
        if (turn_rollups[i].turn_id == turn_id) return &turn_rollups[i];
        if (turn_rollups[i].turn_id < turn_rollups[oldest].turn_id) oldest = i;
    }
    if (turn_rollup_count < turn_rollup_capacity) {
        defer turn_rollup_count += 1;
        turn_rollups[turn_rollup_count] = .{ .turn_id = turn_id, .chat = chat };
        return &turn_rollups[turn_rollup_count];
    }
    lifetime.evicted_turns += 1;
    chat_lifetimes.add(turn_rollups[oldest].chat, addEvictedTurn, {});
    turn_rollups[oldest] = .{ .turn_id = turn_id, .chat = chat };
    return &turn_rollups[oldest];
}

pub fn lifetimeStats() LifetimeStats {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return lifetime;
}

/// Starts counting the calls of `chat` from zero.
pub fn openChat(chat: u64) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_lifetimes.open(chat);
}

/// Stops counting the calls of `chat`; its records stay until newer ones replace them.
pub fn closeChat(chat: u64) void {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    chat_lifetimes.close(chat);
}

/// `chat`'s totals since it opened, or null when it keeps none
/// (`chat_totals.capacity`).
pub fn chatLifetimeStats(chat: u64) ?LifetimeStats {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return chat_lifetimes.get(chat);
}

/// Copies up to `out.len` most recent turn rollups, ascending by turn id.
pub fn snapshotTurnRollups(out: []TurnRollup) usize {
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    var all: [turn_rollup_capacity]TurnRollup = turn_rollups;
    const count = turn_rollup_count;
    var index: usize = 1;
    while (index < count) : (index += 1) {
        const candidate = all[index];
        var insertion = index;
        while (insertion > 0 and candidate.turn_id < all[insertion - 1].turn_id) : (insertion -= 1) {
            all[insertion] = all[insertion - 1];
        }
        all[insertion] = candidate;
    }
    const n = @min(count, out.len);
    @memcpy(out[0..n], all[count - n .. count]);
    return n;
}

pub fn snapshotRing(
    comptime T: type,
    comptime capacity: usize,
    lock: *std.Io.Mutex,
    buf: *const [capacity]T,
    ring_head: *const usize,
    ring_stored: *const usize,
    out: []T,
) usize {
    const zio = io_mod.getIo();
    lock.lockUncancelable(zio);
    defer lock.unlock(zio);
    const n = @min(ring_stored.*, out.len);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const idx = (ring_head.* + capacity - n + i) % capacity;
        out[i] = buf[idx];
    }
    return n;
}

pub fn snapshot(out: []NetworkCall) usize {
    return snapshotRing(NetworkCall, ring_capacity, &mutex, &ring, &head, &stored, out);
}

/// Copies the newest kept failed calls into `out`, oldest first. Later
/// successful calls never remove them; only newer failures and `reset` do.
pub fn snapshotFailures(out: []NetworkCall) usize {
    return snapshotRing(NetworkCall, failure_ring_capacity, &mutex, &failures, &failures_head, &failures_stored, out);
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    head = 0;
    stored = 0;
    failures_head = 0;
    failures_stored = 0;
    lifetime = .{};
    chat_lifetimes.chats = @splat(0);
    turn_rollups = @as([turn_rollup_capacity]TurnRollup, @splat(.{}));
    turn_rollup_count = 0;
}

test "ring keeps last N records in chronological order" {
    resetForTest();
    defer resetForTest();

    var i: u32 = 0;
    while (i < ring_capacity + 5) : (i += 1) {
        var call: NetworkCall = .{ .duration_ms = i };
        call.setModel("anthropic/claude-opus-4.6");
        record(call);
    }

    var buf: [ring_capacity]NetworkCall = undefined;
    const n = snapshot(&buf);
    try std.testing.expectEqual(ring_capacity, n);
    try std.testing.expectEqual(@as(u32, 5), buf[0].duration_ms);
    try std.testing.expectEqual(@as(u32, ring_capacity + 5 - 1), buf[ring_capacity - 1].duration_ms);
}

test "lifetime stats cover evicted calls and reset clears them" {
    resetForTest();
    defer resetForTest();

    var i: u32 = 0;
    while (i < ring_capacity + 5) : (i += 1) {
        var call: NetworkCall = .{ .duration_ms = 10, .started_at_ms = 1000 + @as(i64, i) * 100 };
        if (i % 7 == 0) call.status = 500;
        record(call);
    }

    const stats = lifetimeStats();
    try std.testing.expectEqual(@as(u64, ring_capacity + 5), stats.total_calls);
    try std.testing.expect(stats.error_calls > 0);
    try std.testing.expectEqual(@as(u64, (ring_capacity + 5) * 10), stats.total_duration_ms);

    var buf: [ring_capacity]NetworkCall = undefined;
    const n = snapshot(&buf);
    try std.testing.expect(stats.total_calls > n);

    resetForTest();
    const cleared = lifetimeStats();
    try std.testing.expectEqual(@as(u64, 0), cleared.total_calls);
    try std.testing.expectEqual(@as(u64, 0), cleared.total_duration_ms);
}

test "a call that steering replaced leaves the failures, the totals' errors, and its turn's errors" {
    resetForTest();
    defer resetForTest();
    openChat(4);
    defer closeChat(4);
    var cancelled: NetworkCall = .{ .started_at_ms = 1_000, .turn_id = 3, .step_id = 1, .chat = 4 };
    cancelled.setError("Cancelled");
    var failed: NetworkCall = .{ .started_at_ms = 1_500, .status = 503, .turn_id = 3, .step_id = 1, .subagent_id = 9, .chat = 4 };
    failed.setError("HttpError");
    record(cancelled);
    record(failed);
    record(.{ .started_at_ms = 2_000, .status = 200, .turn_id = 3, .step_id = 2, .chat = 4 });
    try std.testing.expectEqual(@as(u64, 2), lifetimeStats().error_calls);

    // The subagent's failure in the same step stays a failure; the main agent's cancelled call is replaced.
    markReplacedBySteering(3, 1, 0);
    var calls: [ring_capacity]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 3), snapshot(&calls));
    try std.testing.expect(calls[0].replaced_by_steering);
    try std.testing.expect(!calls[0].isError());
    try std.testing.expect(!calls[1].replaced_by_steering);
    var kept: [failure_ring_capacity]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));
    try std.testing.expectEqualStrings("HttpError", kept[0].errorName());
    inline for (.{ lifetimeStats(), chatLifetimeStats(4).? }) |totals| {
        try std.testing.expectEqual(@as(u64, 3), totals.total_calls);
        try std.testing.expectEqual(@as(u64, 1), totals.ok_calls);
        try std.testing.expectEqual(@as(u64, 1), totals.error_calls);
        try std.testing.expectEqual(@as(u64, 1), totals.replaced_calls);
    }
    var rollups: [turn_rollup_capacity]TurnRollup = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotTurnRollups(&rollups));
    try std.testing.expectEqual(@as(u32, 1), rollups[0].error_calls);

    // A second mark, and a mark of a step whose newest call did not end in a cancel, change nothing.
    markReplacedBySteering(3, 1, 0);
    markReplacedBySteering(3, 2, 0);
    markReplacedBySteering(3, 1, 9);
    try std.testing.expectEqual(@as(u64, 1), lifetimeStats().error_calls);
    try std.testing.expectEqual(@as(u64, 1), lifetimeStats().replaced_calls);
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));
}

test "turn rollups aggregate per turn and evict the coldest turn" {
    resetForTest();
    defer resetForTest();

    // Three calls on turn 2 (one error, one subagent) and one on turn 9.
    record(.{ .duration_ms = 10, .started_at_ms = 1000, .turn_id = 2 });
    var failed: NetworkCall = .{ .duration_ms = 20, .started_at_ms = 2000, .turn_id = 2, .subagent_id = 7 };
    failed.setError("Timeout");
    record(failed);
    record(.{ .duration_ms = 30, .started_at_ms = 3000, .turn_id = 2 });
    record(.{ .duration_ms = 40, .started_at_ms = 4000, .turn_id = 9 });
    // Untagged calls count toward lifetime only.
    record(.{ .duration_ms = 50, .started_at_ms = 5000 });

    var out: [turn_rollup_capacity]TurnRollup = undefined;
    const n = snapshotTurnRollups(&out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(u64, 2), out[0].turn_id);
    try std.testing.expectEqual(@as(u32, 3), out[0].calls);
    try std.testing.expectEqual(@as(u32, 1), out[0].error_calls);
    try std.testing.expectEqual(@as(u32, 1), out[0].subagent_calls);
    try std.testing.expectEqual(@as(u64, 60), out[0].total_duration_ms);
    try std.testing.expectEqual(@as(i64, 1000), out[0].first_started_at_ms);
    try std.testing.expectEqual(@as(u64, 9), out[1].turn_id);
    try std.testing.expectEqual(@as(u32, 1), out[1].calls);
    try std.testing.expectEqual(@as(u64, 0), lifetimeStats().evicted_turns);

    // Overflow the table: turn 2 and turn 9 must be evicted as the coldest.
    var t: u64 = 100;
    while (t < 100 + turn_rollup_capacity) : (t += 1) {
        record(.{ .duration_ms = 1, .started_at_ms = 6000, .turn_id = t });
    }
    const m = snapshotTurnRollups(&out);
    try std.testing.expectEqual(turn_rollup_capacity, m);
    for (out[0..m]) |rollup| {
        try std.testing.expect(rollup.turn_id != 2);
        try std.testing.expect(rollup.turn_id != 9);
    }
    for (out[1..m], 1..) |rollup, index| {
        try std.testing.expect(out[index - 1].turn_id < rollup.turn_id);
    }
    try std.testing.expectEqual(@as(u64, 2), lifetimeStats().evicted_turns);

    var recent: [3]TurnRollup = undefined;
    try std.testing.expectEqual(@as(usize, recent.len), snapshotTurnRollups(&recent));
    try std.testing.expectEqual(@as(u64, 113), recent[0].turn_id);
    try std.testing.expectEqual(@as(u64, 114), recent[1].turn_id);
    try std.testing.expectEqual(@as(u64, 115), recent[2].turn_id);
}

test "snapshot truncates to caller buffer" {
    resetForTest();
    defer resetForTest();

    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        record(.{ .duration_ms = i });
    }

    var small: [4]NetworkCall = undefined;
    const n = snapshot(&small);
    try std.testing.expectEqual(@as(usize, 4), n);
    try std.testing.expectEqual(@as(u32, 6), small[0].duration_ms);
    try std.testing.expectEqual(@as(u32, 9), small[3].duration_ms);
}

test "gateway diagnostics default empty truncate and survive snapshot" {
    resetForTest();
    defer resetForTest();

    var empty: NetworkCall = .{};
    try std.testing.expectEqualStrings("", empty.gatewaySchemaDiagnostic());
    try std.testing.expectEqualStrings("", empty.gatewayRequestShape());

    var long_schema: [max_gateway_schema_diagnostic_len + 8]u8 = undefined;
    @memset(long_schema[0..], 's');
    var long_shape: [max_gateway_request_shape_len + 8]u8 = undefined;
    @memset(long_shape[0..], 'r');

    var call: NetworkCall = .{ .status = 400 };
    call.setGatewaySchemaDiagnostic(&long_schema);
    call.setGatewayRequestShape(&long_shape);
    record(call);

    var buf: [1]NetworkCall = undefined;
    const n = snapshot(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(max_gateway_schema_diagnostic_len, buf[0].gatewaySchemaDiagnostic().len);
    try std.testing.expectEqual(max_gateway_request_shape_len, buf[0].gatewayRequestShape().len);
    try std.testing.expectEqual(@as(u8, 's'), buf[0].gatewaySchemaDiagnostic()[0]);
    try std.testing.expectEqual(@as(u8, 'r'), buf[0].gatewayRequestShape()[0]);
}

/// The most bytes of an input that `fuzzGatewayErrorMessage` reads. A saved input past it
/// reads as empty.
const network_error_message_buffer_bytes = 4096;

fn fuzzGatewayErrorMessage(_: void, smith: *std.testing.Smith) !void {
    var buffer: [network_error_message_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    var call: NetworkCall = .{};
    call.setGatewayErrorMessage(buffer[0..len]);
    const kept = call.gatewayErrorMessage();
    try std.testing.expect(kept.len <= max_gateway_error_message_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
    for (kept) |byte| {
        try std.testing.expect(byte >= 0x20 and byte != 0x7f and byte != '"');
    }
}

test "fuzzed gateway error messages stay one bounded line of UTF-8" {
    try std.testing.fuzz({}, fuzzGatewayErrorMessage, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "HTTP 401: token expired",
            "multi\nline \"quoted\" \x00\x7f",
            "caf\xc3\xa9 \xe2\x80",
            "\xff\xfe broken",
        }) ++ @import("fuzz_corpus").network_error_message.*),
    });
}

test "every saved input of the network_error_message fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").network_error_message, network_error_message_buffer_bytes);
}

const TextField = struct {
    set: *const fn (*NetworkCall, []const u8) void,
    get: *const fn (*const NetworkCall) []const u8,
    limit: usize,
};

/// The fields whose setters cut with `keepPrefix`.
const text_fields = [_]TextField{
    .{ .set = NetworkCall.setModel, .get = NetworkCall.model, .limit = max_model_len },
    .{ .set = NetworkCall.setError, .get = NetworkCall.errorName, .limit = max_error_len },
    .{ .set = NetworkCall.setTerminalStopReason, .get = NetworkCall.terminalStopReason, .limit = max_stop_reason_len },
    .{ .set = NetworkCall.setProviderStopReason, .get = NetworkCall.providerStopReason, .limit = max_stop_reason_len },
    .{ .set = NetworkCall.setGatewaySchemaDiagnostic, .get = NetworkCall.gatewaySchemaDiagnostic, .limit = max_gateway_schema_diagnostic_len },
    .{ .set = NetworkCall.setGatewayRequestShape, .get = NetworkCall.gatewayRequestShape, .limit = max_gateway_request_shape_len },
    .{ .set = NetworkCall.setGenerationId, .get = NetworkCall.generationId, .limit = max_generation_id_len },
    .{ .set = NetworkCall.setServedBy, .get = NetworkCall.servedBy, .limit = max_served_by_len },
    .{ .set = NetworkCall.setEffort, .get = NetworkCall.effort, .limit = max_effort_len },
    .{ .set = NetworkCall.setProvider, .get = NetworkCall.providerName, .limit = max_provider_len },
    .{ .set = NetworkCall.setDnsError, .get = NetworkCall.dnsError, .limit = max_dns_error_len },
    .{ .set = NetworkCall.setSoError, .get = NetworkCall.soError, .limit = max_so_error_len },
};

test "network call text cuts end on a UTF-8 boundary" {
    var call: NetworkCall = .{};
    var value: [max_gateway_request_shape_len + 4]u8 = undefined;
    const sequences = [_][]const u8{ "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x91\x8d" };
    for (text_fields) |field| {
        for (sequences) |sequence| {
            // The cut falls after the first byte of `sequence`.
            @memset(value[0 .. field.limit - 1], 'a');
            @memcpy(value[field.limit - 1 ..][0..sequence.len], sequence);
            field.set(&call, value[0 .. field.limit - 1 + sequence.len]);
            try std.testing.expectEqual(field.limit - 1, field.get(&call).len);
            try std.testing.expect(std.unicode.utf8ValidateSlice(field.get(&call)));
        }
        // A value that fits stays whole, and one byte more is cut there.
        @memset(value[0 .. field.limit + 1], 'b');
        field.set(&call, value[0..field.limit]);
        try std.testing.expectEqual(field.limit, field.get(&call).len);
        field.set(&call, value[0 .. field.limit + 1]);
        try std.testing.expectEqual(field.limit, field.get(&call).len);
    }
}

/// The most bytes of an input that `fuzzNetworkCallText` reads. A saved input past it
/// reads as empty.
const network_call_text_buffer_bytes = max_gateway_request_shape_len + 64;

fn fuzzNetworkCallText(_: void, smith: *std.testing.Smith) !void {
    var buffer: [network_call_text_buffer_bytes]u8 = undefined;
    const len = smith.slice(&buffer);
    const value = buffer[0..len];
    const valid = std.unicode.utf8ValidateSlice(value);
    var call: NetworkCall = .{};
    for (text_fields) |field| {
        field.set(&call, value);
        const kept = field.get(&call);
        try std.testing.expect(std.mem.startsWith(u8, value, kept));
        try std.testing.expect(kept.len <= field.limit);
        if (value.len <= field.limit) try std.testing.expectEqual(value.len, kept.len);
        if (valid) {
            try std.testing.expect(std.unicode.utf8ValidateSlice(kept));
            // A cut on valid text gives up at most the three bytes before it.
            try std.testing.expect(kept.len + 3 >= @min(value.len, field.limit));
        }
    }
}

test "generation id and served-by keep 256 bytes, and effort keeps its 64-byte name" {
    var call: NetworkCall = .{};
    const long: [300]u8 = @splat('g');
    call.setGenerationId(&long);
    call.setServedBy(&long);
    call.setEffort(&long);
    try std.testing.expectEqual(@as(usize, 256), call.generationId().len);
    try std.testing.expectEqual(@as(usize, 256), call.servedBy().len);
    try std.testing.expectEqual(@as(usize, 64), call.effort().len);
}

test "fuzzed network call text stays a bounded prefix that keeps UTF-8 whole" {
    try std.testing.fuzz({}, fuzzNetworkCallText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "openai/gpt-5",
            "\xc3\xa9\xc3\xa9\xc3\xa9",
            "\xf0\x9f\x91\x8d\xf0\x9f\x91\x8d",
            "\x80\x80\xff\xc3",
        }) ++ @import("fuzz_corpus").network_call_text.*),
    });
}

test "every saved input of the network_call_text fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").network_call_text, network_call_text_buffer_bytes);
}

/// Records one call whose `subagent_id` and `step_id` name it in tests.
fn recordTestCall(status: u16, error_name: []const u8, subagent_id: u64, step_id: u64) void {
    var call: NetworkCall = .{ .status = status, .subagent_id = subagent_id, .step_id = step_id, .duration_ms = 1 };
    if (error_name.len > 0) call.setError(error_name);
    record(call);
}

test "a failed call stays kept after later calls move it out of the window" {
    resetForTest();
    defer resetForTest();

    recordTestCall(503, "", 0, 1);
    var step: u64 = 2;
    while (step <= ring_capacity) : (step += 1) recordTestCall(200, "", 0, step);
    var window: [ring_capacity]NetworkCall = undefined;
    // `ring_capacity - 1` later calls: the failure is still the window's oldest call.
    try std.testing.expectEqual(ring_capacity, snapshot(&window));
    try std.testing.expectEqual(@as(u64, 1), window[0].step_id);

    recordTestCall(200, "", 0, step);
    const n = snapshot(&window);
    for (window[0..n]) |call| try std.testing.expect(!call.isError());
    var kept: [failure_ring_capacity]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), snapshotFailures(&kept));
    try std.testing.expectEqual(@as(u16, 503), kept[0].status);
    try std.testing.expectEqual(@as(u64, 1), kept[0].step_id);
    try std.testing.expectEqual(@as(u64, 1), lifetimeStats().error_calls);
}

test "only calls that count as errors enter the failure ring" {
    resetForTest();
    defer resetForTest();

    recordTestCall(399, "", 0, 1);
    recordTestCall(400, "", 0, 2);
    recordTestCall(200, "Timeout", 0, 3);
    recordTestCall(0, "", 0, 4);
    recordTestCall(0, "ConnectionRefused", 0, 5);
    var kept: [failure_ring_capacity]NetworkCall = undefined;
    const n = snapshotFailures(&kept);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(@as(u64, 2), kept[0].step_id);
    try std.testing.expectEqual(@as(u64, 3), kept[1].step_id);
    try std.testing.expectEqual(@as(u64, 5), kept[2].step_id);
    try std.testing.expectEqual(lifetimeStats().error_calls, n);
}

test "the failure ring keeps the newest failures in order and a reset clears it" {
    resetForTest();
    defer resetForTest();

    var step: u64 = 0;
    while (step < failure_ring_capacity + 1) : (step += 1) recordTestCall(500, "", 0, step);
    var kept: [failure_ring_capacity]NetworkCall = undefined;
    try std.testing.expectEqual(failure_ring_capacity, snapshotFailures(&kept));
    try std.testing.expectEqual(@as(u64, 1), kept[0].step_id);
    try std.testing.expectEqual(@as(u64, failure_ring_capacity), kept[failure_ring_capacity - 1].step_id);
    var small: [2]NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshotFailures(&small));
    try std.testing.expectEqual(@as(u64, failure_ring_capacity - 1), small[0].step_id);
    try std.testing.expectEqual(@as(usize, 0), snapshotFailures(&.{}));

    resetForTest();
    try std.testing.expectEqual(@as(usize, 0), snapshotFailures(&kept));
    try std.testing.expectEqual(@as(u64, 0), lifetimeStats().error_calls);
}

test "the network rings match a reference list on seeded random sequences" {
    resetForTest();
    defer resetForTest();

    var calls: std.ArrayList(u64) = .empty;
    defer calls.deinit(std.testing.allocator);
    var failed: std.ArrayList(u64) = .empty;
    defer failed.deinit(std.testing.allocator);
    var window: [ring_capacity]NetworkCall = undefined;
    var kept: [failure_ring_capacity]NetworkCall = undefined;

    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        resetForTest();
        calls.clearRetainingCapacity();
        failed.clearRetainingCapacity();
        const steps = random.uintAtMost(u64, 300);
        var step: u64 = 1;
        while (step <= steps) : (step += 1) {
            const roll = random.uintLessThan(u8, 100);
            if (roll == 0) {
                resetForTest();
                calls.clearRetainingCapacity();
                failed.clearRetainingCapacity();
                continue;
            }
            const status: u16 = if (roll < 30) 500 else if (roll < 40) 302 else 200;
            const error_name: []const u8 = if (roll >= 95) "Timeout" else "";
            recordTestCall(status, error_name, 0, step);
            try calls.append(std.testing.allocator, step);
            if (status >= 400 or error_name.len > 0) try failed.append(std.testing.allocator, step);
        }

        const window_n = snapshot(&window);
        const want_window = calls.items[calls.items.len - @min(calls.items.len, ring_capacity) ..];
        try std.testing.expectEqual(want_window.len, window_n);
        for (want_window, window[0..window_n]) |want, got| try std.testing.expectEqual(want, got.step_id);

        const kept_n = snapshotFailures(&kept);
        const want_kept = failed.items[failed.items.len - @min(failed.items.len, failure_ring_capacity) ..];
        try std.testing.expectEqual(want_kept.len, kept_n);
        for (want_kept, kept[0..kept_n]) |want, got| try std.testing.expectEqual(want, got.step_id);
        try std.testing.expectEqual(@as(u64, failed.items.len), lifetimeStats().error_calls);
    }
}

test "records from many threads keep both network rings bounded and in order" {
    resetForTest();
    defer resetForTest();

    const thread_count = 8;
    // 33,336 failed calls fill the failure ring over 500 times on native
    // (over 1,000 on wasm), and 100,000 calls fill the window over 780 times.
    const per_thread = 12_500;
    const Worker = struct {
        fn run(thread_index: usize, recorded: *std.atomic.Value(u32)) void {
            var seq: u64 = 0;
            while (seq < per_thread) : (seq += 1) {
                record(stressCall(thread_index + 1, seq));
                _ = recorded.fetchAdd(1, .release);
            }
        }
    };
    // One reader for each ring. A reader takes its next snapshot once a call
    // lands after its last one, so its snapshots overlap writes, and one
    // taken without the lock overlaps them unguarded. A reader that took the
    // lock again at once would starve the writers under ThreadSanitizer,
    // where its copy of a ring is slow: the test took minutes.
    const Reader = struct {
        fn run(
            takeSnapshot: *const fn ([]NetworkCall) usize,
            capacity: usize,
            failures_only: bool,
            done: *std.atomic.Value(bool),
            recorded: *std.atomic.Value(u32),
            errors: *std.atomic.Value(u32),
        ) void {
            // One slot past the ring, so a ring that held more than its
            // capacity shows it.
            var buf: [@max(ring_capacity, failure_ring_capacity) + 1]NetworkCall = undefined;
            var seen: u32 = 0;
            while (!done.load(.acquire)) {
                const now = recorded.load(.acquire);
                if (now == seen) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                seen = now;
                const n = takeSnapshot(&buf);
                if (n > capacity) _ = errors.fetchAdd(1, .monotonic);
                const calls = buf[0..@min(n, capacity)];
                if (!stepsAscendPerThread(calls)) _ = errors.fetchAdd(1, .monotonic);
                for (calls) |*call| {
                    if (!isWholeStressCall(call)) _ = errors.fetchAdd(1, .monotonic);
                    if (failures_only and !call.isError()) _ = errors.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var done = std.atomic.Value(bool).init(false);
    var recorded = std.atomic.Value(u32).init(0);
    var errors = std.atomic.Value(u32).init(0);
    var threads: [thread_count]std.Thread = undefined;
    // Every thread joins once when this block ends, so a failing assertion
    // below cannot join one twice. The readers' defers run after the workers'
    // because they are registered first, and each sets `done` before it joins.
    {
        const window_reader = try std.Thread.spawn(.{}, Reader.run, .{ &snapshot, ring_capacity, false, &done, &recorded, &errors });
        defer {
            done.store(true, .release);
            window_reader.join();
        }
        const failure_reader = try std.Thread.spawn(.{}, Reader.run, .{ &snapshotFailures, failure_ring_capacity, true, &done, &recorded, &errors });
        defer {
            done.store(true, .release);
            failure_reader.join();
        }
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, 0..) |*thread, index| {
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{ index, &recorded });
            started += 1;
        }
    }

    try std.testing.expectEqual(@as(u32, 0), errors.load(.monotonic));
    const stats = lifetimeStats();
    try std.testing.expectEqual(@as(u64, thread_count * per_thread), stats.total_calls);
    try std.testing.expectEqual(@as(u64, thread_count * ((per_thread + 2) / 3)), stats.error_calls);
    // One slot past each ring, as the readers' buffer.
    var window_buf: [ring_capacity + 1]NetworkCall = undefined;
    try std.testing.expectEqual(ring_capacity, snapshot(&window_buf));
    const window = window_buf[0..ring_capacity];
    try std.testing.expect(stepsAscendPerThread(window));
    for (window) |*call| try std.testing.expect(isWholeStressCall(call));
    var kept_buf: [failure_ring_capacity + 1]NetworkCall = undefined;
    try std.testing.expectEqual(failure_ring_capacity, snapshotFailures(&kept_buf));
    const kept = kept_buf[0..failure_ring_capacity];
    try std.testing.expect(stepsAscendPerThread(kept));
    for (kept) |*call| try std.testing.expect(call.isError() and isWholeStressCall(call));
}

/// Whether each thread's calls appear in the order it made them.
fn stepsAscendPerThread(calls: []const NetworkCall) bool {
    var last: [9]?u64 = @splat(null);
    for (calls) |call| {
        if (call.subagent_id >= last.len) return false;
        if (last[call.subagent_id]) |previous| if (call.step_id <= previous) return false;
        last[call.subagent_id] = call.step_id;
    }
    return true;
}

/// The length of the word that each call of the many-threads test repeats.
const stress_word_len = 15;

/// The most bytes that a text field keeps.
const stress_text_len = most: {
    var most: usize = 0;
    for (text_fields) |field| most = @max(most, field.limit);
    break :most most;
};

/// One call of the many-threads test: `subagent_id` names its thread, from
/// 1 to 8, and `step_id` its order. A third fail, and every text field but
/// the error name holds the call's own words (`stressText`).
fn stressCall(subagent_id: u64, step_id: u64) NetworkCall {
    var call: NetworkCall = .{
        .status = if (step_id % 3 == 0) 500 else 200,
        .subagent_id = subagent_id,
        .step_id = step_id,
        .duration_ms = 1,
    };
    var text: [stress_text_len]u8 = undefined;
    if (!stressText(subagent_id, step_id, &text)) unreachable;
    for (text_fields) |field| {
        if (field.set != &NetworkCall.setError) field.set(&call, &text);
    }
    call.setGatewayErrorMessage(&text);
    return call;
}

/// Fills `text` with the word of the many-threads test's call from thread
/// `subagent_id` with `step_id`, each copy followed by a space: the thread's
/// letter, the step in five digits, and the letter again to 15 bytes, such
/// as `c00017ccccccccc` for thread 3's step 17. Letters, digits, and spaces
/// only, so every cut keeps it whole. False for a thread outside 1 to 8 or a
/// step past 99,999.
fn stressText(subagent_id: u64, step_id: u64, text: []u8) bool {
    if (subagent_id < 1 or subagent_id > 8 or step_id > 99_999) return false;
    var word: [stress_word_len]u8 = undefined;
    @memset(&word, 'a' + @as(u8, @intCast(subagent_id - 1)));
    _ = std.mem.print(word[1..6], "{d:0>5}", .{step_id}) catch unreachable;
    for (text, 0..) |*byte, index| {
        const at = index % (word.len + 1);
        byte.* = if (at == word.len) ' ' else word[at];
    }
    return true;
}

/// Whether every field of `call` belongs to the many-threads test's call that
/// its `subagent_id` and `step_id` name: its status, no error name, each text
/// field whole, and the gateway error message a part of the call's own words
/// from their start (its setter cuts them at its own limit). So no slot
/// mixes two calls, also two calls of one thread, and none keeps a call's ids
/// without its text.
fn isWholeStressCall(call: *const NetworkCall) bool {
    var text: [stress_text_len]u8 = undefined;
    if (!stressText(call.subagent_id, call.step_id, &text)) return false;
    const status: u16 = if (call.step_id % 3 == 0) 500 else 200;
    if (call.status != status or call.duration_ms != 1 or call.errorName().len != 0) return false;
    for (text_fields) |field| {
        if (field.set == &NetworkCall.setError) continue;
        if (!std.mem.eql(u8, field.get(call), text[0..@min(text.len, field.limit)])) return false;
    }
    const message = call.gatewayErrorMessage();
    return message.len > 0 and std.mem.startsWith(u8, &text, message);
}

test "a many-threads slot must hold its own call's text, not another call's of the same thread" {
    const call = stressCall(3, 17);
    try std.testing.expect(isWholeStressCall(&call));
    try std.testing.expectEqualStrings("c00017ccccccccc c00017ccccccccc c00017ccccccccc c00017ccccccccc ", call.model());
    // Thread 3's step 16 under step 17's ids: the same letter, another call.
    var other = stressCall(3, 16);
    other.step_id = 17;
    other.status = call.status;
    try std.testing.expect(!isWholeStressCall(&other));
    // The ids land before the text.
    var bare: NetworkCall = .{ .status = call.status, .subagent_id = 3, .step_id = 17, .duration_ms = 1 };
    try std.testing.expect(!isWholeStressCall(&bare));
    // Ids that name no thread of the test.
    var torn = call;
    torn.subagent_id = 0;
    try std.testing.expect(!isWholeStressCall(&torn));
    // One field of another call.
    var mixed = call;
    mixed.setProvider(stressCall(3, 18).providerName());
    try std.testing.expect(!isWholeStressCall(&mixed));
    // The gateway error message of another call, or none.
    var other_message = call;
    other_message.setGatewayErrorMessage(stressCall(3, 18).gatewayErrorMessage());
    try std.testing.expect(!isWholeStressCall(&other_message));
    var no_message = call;
    no_message.setGatewayErrorMessage("");
    try std.testing.expect(!isWholeStressCall(&no_message));
}

test "a gateway error message keeps its words on one line and cuts at a character" {
    var call: NetworkCall = .{};
    call.setGatewayErrorMessage("HTTP 401: \"token\"\nexpired");
    try std.testing.expectEqualStrings("HTTP 401: 'token' expired", call.gatewayErrorMessage());
    var long: [max_gateway_error_message_len + 8]u8 = undefined;
    @memset(&long, 'a');
    // An e with an acute accent across the limit is dropped whole.
    @memcpy(long[max_gateway_error_message_len - 1 ..][0..2], "\xc3\xa9");
    call.setGatewayErrorMessage(&long);
    try std.testing.expectEqual(max_gateway_error_message_len - 1, call.gatewayErrorMessage().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(call.gatewayErrorMessage()));
    call.setGatewayErrorMessage("");
    try std.testing.expectEqualStrings("", call.gatewayErrorMessage());
}

test "a stored gateway error message keeps no part of a secret its cut splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token = "ghp_" ++ text_utils.repeat("A", 36);
    var value_buf: [max_gateway_error_message_len + token.len + 32]u8 = undefined;
    var call: NetworkCall = .{};

    var shift: usize = 0;
    while (shift < token.len) : (shift += 1) {
        const token_start = max_gateway_error_message_len - token.len + shift;
        for (value_buf[0..token_start], 0..) |*byte, index| byte.* = if (index % 2 == 0) 'x' else ' ';
        @memcpy(value_buf[token_start..][0..token.len], token);
        @memcpy(value_buf[token_start + token.len ..][0.." done".len], " done");
        const value = value_buf[0 .. token_start + token.len + " done".len];

        call.setGatewayErrorMessage(value);
        const masked = try text_utils.maskSecrets(arena, call.gatewayErrorMessage());
        try std.testing.expect(std.mem.find(u8, masked, "AAAAAA") == null);
    }
}

test "setHost strips schemes, credentials, paths, ports, and control bytes" {
    var call: NetworkCall = .{};
    call.setHost("ai-gateway.vercel.sh");
    try std.testing.expectEqualStrings("ai-gateway.vercel.sh", call.host());
    call.setHost("https://user:secret@example.com:8443/v1/chat?k=v#frag");
    try std.testing.expectEqualStrings("example.com", call.host());
    call.setHost("http://[::1]:4321/v1");
    try std.testing.expectEqualStrings("[::1]", call.host());
    call.setHost("::1");
    try std.testing.expectEqualStrings("::1", call.host());
    call.setHost("user:pass@");
    try std.testing.expectEqualStrings("", call.host());
    call.setHost("bad\nhost.example");
    try std.testing.expectEqualStrings("", call.host());
    const long_host: [max_host_len + 10]u8 = @splat('h');
    call.setHost(&long_host);
    try std.testing.expectEqual(max_host_len, call.host().len);
    call.setHost("https://api.vck_FakeKey0123456789abcdef.example.com:8443/v1");
    try std.testing.expectEqualStrings("[redacted]", call.host());
    call.setHost("AKIAIOSFODNN7EXAMPLE.example.com");
    try std.testing.expectEqualStrings("[redacted]", call.host());
    call.setHost("sk-docs.example.com");
    try std.testing.expectEqualStrings("sk-docs.example.com", call.host());
}

test "setXVercelId allows only clean ASCII IDs, fails closed on unsafe bytes or secrets, and stays bounded" {
    var call: NetworkCall = .{};
    call.setXVercelId("\x00sfo1::\x1b[31mabc\r\n-123\x7f");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::\x1b[31mvck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::foo\tv\x01ck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::vcp_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::vcr_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("Basic dXNlcjpwYXNzMTIzNDU2Nzg5MA==");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("Bearer short");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::caf\xc3\xa9");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::\u{009b}2J");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::\u{200b}vck_AAAAAAAAAAAAAAAA");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    var long: [max_x_vercel_id_len + 10]u8 = @splat('v');
    call.setXVercelId(&long);
    try std.testing.expectEqual(max_x_vercel_id_len, call.xVercelId().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(call.xVercelId()));
    // Keys spanning byte 64, after hyphen/underscore, or split by control bytes redact.
    call.setXVercelId("cle1::" ++ text_utils.repeat("a", 38) ++ "::AKIAIOSFODNN7EXAMPLE");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::" ++ text_utils.repeat("a", 44) ++ "::vck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::12345-vck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::vck_\x01SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("foo\tvck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("foo\x01vck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("foo\x7fvck_SecretToken0123456789abcdef");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::bearer  SecretBearerToken0123456789");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("cle1::BeArEr\tSecretBearerToken0123456789");
    try std.testing.expectEqualStrings("[redacted]", call.xVercelId());
    call.setXVercelId("iad1::cle1::abcde-1234567890-abcdef012345");
    try std.testing.expectEqualStrings("iad1::cle1::abcde-1234567890-abcdef012345", call.xVercelId());
}
