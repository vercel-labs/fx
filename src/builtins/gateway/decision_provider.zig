//! Vercel AI Gateway Decision Model provider backed by `/v4/ai/evaluation-model`.
//!
//! Implements `decision.Provider` for structured questions without a chat/tool-call wrapper.

const std = @import("std");
const decision = @import("../../core/decision/decision.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const secret = @import("../../core/auth/secret.zig");
const gateway_client = @import("../../gateway/client.zig");
const review_model_catalog = @import("review_model_catalog.zig");
const model_provider = @import("../../core/config/model_provider.zig");

const Allocator = std.mem.Allocator;

const max_response_bytes = 1024 * 1024;
const gateway_eval_suffix = "/v4/ai/evaluation-model";
const gateway_chat_suffix = "/v4/ai/language-model";

pub const provider = decision.Provider{
    .decide_fn = decideGateway,
    .supported_question_types_fn = supportedQuestionTypes,
    .accepts_model_fn = acceptsModel,
};

/// Normalizes accepted aliases to the AI Gateway catalog model slug.
pub fn canonicalGatewayModelId(model: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, model, " \t\r\n");
    if (std.mem.eql(u8, trimmed, "typesafeai/jev")) return "typesafe-ai/jev";
    return trimmed;
}

fn acceptsModel(_: ?*anyopaque, model: []const u8) bool {
    const id = canonicalGatewayModelId(model);
    if (id.len == 0 or id.len > 512) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._/:", c) == null) return false;
    return true;
}

fn supportedQuestionTypes(_: ?*anyopaque, _: []const u8) decision.QuestionTypeSet {
    // The public catalog does not attest box support per model. A vision
    // tag alone does not mean a model can answer a box question.
    return decision.choice_score_boolean_types;
}

/// Derives the `/v4/ai/evaluation-model` endpoint from a gateway chat URL (or
/// returns an already-evaluation URL unchanged). Returns null when the URL
/// does not match either gateway suffix or does not fit `out`.
pub fn gatewayDecisionEndpoint(url: []const u8, out: []u8) ?[]const u8 {
    if (std.mem.endsWith(u8, url, gateway_eval_suffix)) {
        if (url.len > out.len) return null;
        @memcpy(out[0..url.len], url);
        return out[0..url.len];
    }
    if (!std.mem.endsWith(u8, url, gateway_chat_suffix)) return null;
    const prefix_len = url.len - gateway_chat_suffix.len;
    const total = prefix_len + gateway_eval_suffix.len;
    if (total > out.len) return null;
    @memcpy(out[0..prefix_len], url[0..prefix_len]);
    @memcpy(out[prefix_len..total], gateway_eval_suffix);
    return out[0..total];
}

fn decideGateway(
    _: ?*anyopaque,
    alloc: Allocator,
    input: decision.ProviderInput,
    request: decision.Request,
) Allocator.Error!decision.Outcome {
    var fallback_cancel = std.atomic.Value(bool).init(false);
    const cancel = input.cancel_flag orelse &fallback_cancel;
    const deadline: std.Io.Clock.Timestamp = .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(request.timeout_ms) });
    if (budgetFailure(cancel, deadline)) |failure| return .{ .failed = failure };
    if (input.credential.len == 0 or input.credential_source == .host_managed or !model_provider.authorizesCredential(.gateway, input.credential_source)) {
        return .{ .failed = .{ .kind = .unconfigured, .detail = "missing gateway credential or endpoint" } };
    }
    var endpoint_buf: [4096]u8 = undefined;
    const endpoint = gatewayDecisionEndpoint(input.endpoint, &endpoint_buf) orelse {
        return .{ .failed = .{ .kind = .unconfigured, .detail = "endpoint is not a gateway evaluation URL" } };
    };
    const wire_model = canonicalGatewayModelId(request.model);
    if (review_model_catalog.trustedOrigin(endpoint) == null) return .{ .failed = .{ .kind = .unconfigured, .detail = "untrusted Gateway evaluation endpoint" } };
    if (!acceptsModel(null, wire_model)) return .{ .failed = .{ .kind = .unsupported_model, .detail = "invalid gateway model header" } };
    if (!safeHeader(input.credential) or !safeHeader(input.tenant orelse "")) return .{ .failed = .{ .kind = .unconfigured, .detail = "invalid gateway credential or team header" } };
    const payload = try requestBodyJson(alloc, wire_model, request);
    defer secret.zeroAndFree(alloc, payload);

    const auth_header = try secret.allocPrint(alloc, "Bearer {s}", .{input.credential});
    defer secret.zeroAndFree(alloc, auth_header);

    var extra_buf: [3]std.http.Header = undefined;
    var extra_len: usize = 0;
    extra_buf[extra_len] = .{ .name = "ai-gateway-protocol-version", .value = "0.0.1" };
    extra_len += 1;
    extra_buf[extra_len] = .{ .name = "ai-language-model-id", .value = wire_model };
    extra_len += 1;
    if (input.tenant) |team| {
        if (team.len > 0) {
            extra_buf[extra_len] = .{ .name = "x-vercel-ai-gateway-team", .value = team };
            extra_len += 1;
        }
    }

    debug_trace.logf(
        "decision",
        "event=gateway_decision_start model={s} payload_bytes={d} questions={d}",
        .{ wire_model, payload.len, request.questions.len },
    );
    const uri = std.Uri.parse(endpoint) catch return .{ .failed = .{ .kind = .unconfigured, .detail = "invalid gateway URL" } };
    return sendDecision(alloc, request, cancel, deadline, .{
        .uri = uri,
        .authorization = auth_header,
        .extra_headers = extra_buf[0..extra_len],
    }, payload);
}

fn safeHeader(value: []const u8) bool {
    for (value) |c| if (std.ascii.isControl(c)) return false;
    return true;
}

fn statusFailureKind(status: u16) decision.FailureKind {
    return if (status == 408 or status == 425 or status == 429 or types.isRetryableServerStatus(status)) .transient else .permanent;
}

fn transportFailureKind(err: anyerror) decision.FailureKind {
    return switch (err) {
        error.Cancelled, error.Canceled => .cancelled,
        error.Timeout => .timed_out,
        error.StreamTooLong, error.UnsupportedEncoding => .invalid_response,
        error.ConnectionClosed, error.HttpBodyCutOff => .transient,
        else => if (gateway_client.networkFailureCause(err) != null) .transient else .permanent,
    };
}

fn sendDecision(alloc: Allocator, request: decision.Request, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp, target: gateway_client.PostTarget, payload: []u8) Allocator.Error!decision.Outcome {
    var outcome = sendDecisionHttp(alloc, request, cancel, deadline, target, payload) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (budgetFailure(cancel, deadline)) |failure| return .{ .failed = failure };
        const kind = transportFailureKind(err);
        debug_trace.logf("decision", "event=gateway_decision_error kind={s} error={s}", .{ @tagName(kind), @errorName(err) });
        return .{ .failed = .{ .kind = kind, .detail = @errorName(err) } };
    };
    if (budgetFailure(cancel, deadline)) |failure| {
        outcome.deinit(alloc);
        return .{ .failed = failure };
    }
    return outcome;
}

fn budgetFailure(cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) ?decision.Failure {
    if (cancel.load(.seq_cst)) return .{ .kind = .cancelled, .detail = "decision request cancelled" };
    if (!std.Io.Clock.Timestamp.compare(.now(io_mod.getIo(), .awake), .lt, deadline)) return .{ .kind = .timed_out, .detail = "decision request timed out" };
    return null;
}

fn sendDecisionHttp(alloc: Allocator, request: decision.Request, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp, target: gateway_client.PostTarget, payload: []u8) !decision.Outcome {
    var opened = try gateway_client.openBoundedPost(cancel, deadline, target);
    defer opened.deinit();
    const req = &opened.request;
    const conn = req.connection orelse return error.ConnectionClosed;
    // This single-use connection must never drain an unread error or oversized body on deinit.
    defer conn.closing = true;
    var watch: gateway_client.ConnectionWatch = .init(.{ .patient = true, .stall_timeout_ms = gateway_client.ConnectionWatch.bodyStallTimeoutMs(deadline) });
    try watch.start(cancel, deadline, conn.stream_writer.stream);
    defer watch.stop();
    if (budgetFailure(cancel, deadline)) |failure| return .{ .failed = failure };
    req.sendBodyComplete(payload) catch |err| return watch.failure(err);
    if (watch.armHead()) |err| return err;
    var response = req.receiveHead(&.{}) catch |err| return watch.failure(err);
    if (watch.commitHead()) |err| return err;
    const status_code: u16 = @backingInt(response.head.status);
    if (response.head.status != .ok) {
        const kind = statusFailureKind(status_code);
        debug_trace.logf("decision", "event=gateway_decision_http_error kind={s} status={d}", .{ @tagName(kind), status_code });
        return .{ .failed = .{ .kind = kind, .detail = "non-200 gateway decision response" } };
    }

    const length = response.head.content_length;
    if (length) |n| if (n > max_response_bytes) return error.StreamTooLong;
    if (response.head.content_encoding != .identity) return error.UnsupportedEncoding;
    var transfer: [8192]u8 = undefined;
    const body = secret.allocRemaining(alloc, response.reader(&transfer), .limited(max_response_bytes)) catch |err| return watch.failure(err);
    defer secret.zeroAndFree(alloc, body);
    if (length) |n| if (n != body.len) return error.HttpBodyCutOff;
    if (watch.finish()) |err| return err;
    return parseGatewayResponse(alloc, request, body);
}

/// Serializes a `decision.Request` into the AI Gateway `/v4/ai/evaluation-model`
/// JSON body. The caller wipes the returned slice with `secret.zeroAndFree`.
pub fn requestBodyJson(
    alloc: Allocator,
    wire_model: []const u8,
    request: decision.Request,
) Allocator.Error![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var out: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };

    jw.beginObject() catch return error.OutOfMemory;
    jw.objectField("model") catch return error.OutOfMemory;
    jw.write(wire_model) catch return error.OutOfMemory;

    jw.objectField("state") catch return error.OutOfMemory;
    writeState(&jw, request.state) catch return error.OutOfMemory;

    jw.objectField("questions") catch return error.OutOfMemory;
    jw.beginObject() catch return error.OutOfMemory;
    for (request.questions) |entry| {
        jw.objectField(entry.id) catch return error.OutOfMemory;
        writeQuestion(&jw, entry.question) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;

    if (request.provider_options_json) |opts| {
        jw.objectField("providerOptions") catch return error.OutOfMemory;
        jw.print("{s}", .{opts}) catch return error.OutOfMemory;
    }
    jw.endObject() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeState(jw: *std.json.Stringify, state: decision.State) !void {
    switch (state) {
        .text => |text| try jw.write(text),
        .json => |raw| try jw.print("{s}", .{raw}),
        .parts => |parts| {
            try jw.beginArray();
            for (parts) |part| {
                try jw.beginObject();
                switch (part) {
                    .text => |text| {
                        try jw.objectField("type");
                        try jw.write("text");
                        try jw.objectField("text");
                        try jw.write(text);
                    },
                    .json => |raw| {
                        try jw.objectField("type");
                        try jw.write("json");
                        try jw.objectField("value");
                        try jw.print("{s}", .{raw});
                    },
                    .file => |file| {
                        try jw.objectField("type");
                        try jw.write("file");
                        try jw.objectField("mediaType");
                        try jw.write(file.media_type);
                        try jw.objectField("data");
                        switch (file.data) {
                            .base64 => |b64| try jw.write(b64),
                            .url => |url| try jw.write(url),
                            .bytes => |bytes| {
                                // The standard base64 alphabet needs no JSON escaping.
                                try jw.beginWriteRaw();
                                try jw.writer.writeByte('"');
                                try std.base64.standard.Encoder.encodeWriter(jw.writer, bytes);
                                try jw.writer.writeByte('"');
                                jw.endWriteRaw();
                            },
                        }
                    },
                }
                try jw.endObject();
            }
            try jw.endArray();
        },
    }
}

fn writeQuestion(jw: *std.json.Stringify, question: decision.Question) !void {
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write(@tagName(question.kind()));
    switch (question) {
        .choice => |q| {
            if (q.instructions) |inst| {
                try jw.objectField("instructions");
                try jw.write(inst);
            }
            try jw.objectField("criteria");
            try jw.beginObject();
            for (q.criteria) |criterion| {
                try jw.objectField(criterion.key);
                try jw.write(criterion.description);
            }
            try jw.endObject();
        },
        .score => |q| {
            if (q.instructions) |inst| {
                try jw.objectField("instructions");
                try jw.write(inst);
            }
            try jw.objectField("criteria");
            try jw.beginArray();
            for (q.criteria) |level| try jw.write(level);
            try jw.endArray();
        },
        .box => |q| {
            if (q.instructions) |inst| {
                try jw.objectField("instructions");
                try jw.write(inst);
            }
        },
        .boolean => |q| {
            if (q.instructions) |inst| {
                try jw.objectField("instructions");
                try jw.write(inst);
            }
            if (q.criteria) |criteria| {
                try jw.objectField("criteria");
                try jw.beginObject();
                if (criteria.true_description) |desc| {
                    try jw.objectField("true");
                    try jw.write(desc);
                }
                if (criteria.false_description) |desc| {
                    try jw.objectField("false");
                    try jw.write(desc);
                }
                try jw.endObject();
            }
        },
    }
    try jw.endObject();
}

const OwnedResponse = struct {
    wiping: secret.Wiping,
    arena: std.heap.ArenaAllocator,

    fn deinit(raw: *anyopaque, alloc: Allocator) void {
        const self: *OwnedResponse = @ptrCast(@alignCast(raw));
        self.arena.deinit();
        alloc.destroy(self);
    }
};

fn numberValue(value: std.json.Value) ?f64 {
    return switch (value) {
        .float => |n| n,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn nonNegativeU64(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn roundingU8(value: std.json.Value) ?u8 {
    return switch (value) {
        .integer => |n| if (n >= 0 and n <= decision.max_rounding_decimals) @intCast(n) else null,
        else => null,
    };
}

/// Parses an AI Gateway `/v4/ai/evaluation-model` JSON response into an owned
/// `decision.Outcome`. Call `Outcome.deinit(alloc)` to release memory.
pub fn parseGatewayResponse(
    alloc: Allocator,
    request: decision.Request,
    body: []const u8,
) Allocator.Error!decision.Outcome {
    if (body.len > max_response_bytes or json_depth.exceeds(body)) return invalid("gateway decision response exceeds limit");
    const owned = try alloc.create(OwnedResponse);
    owned.wiping = .init(alloc);
    owned.arena = .init(owned.wiping.allocator());
    var transferred = false;
    defer if (!transferred) OwnedResponse.deinit(owned, alloc);
    const arena = owned.arena.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return invalid("malformed gateway decision JSON"),
    };
    if (parsed != .object) return invalid("gateway decision body is not an object");
    const root = parsed.object;
    const answers_val = root.get("answers") orelse return invalid("gateway decision body missing answers");
    if (answers_val != .object or answers_val.object.count() != request.questions.len) return invalid("gateway answer keys do not match questions");

    var answers = try arena.alloc(decision.NamedAnswer, request.questions.len);
    for (request.questions, 0..) |q, idx| {
        const ans_val = answers_val.object.get(q.id) orelse return invalid("missing answer for question");
        const answer = parseAnswerValue(arena, q.question, ans_val) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return invalid("malformed answer entry"),
        };
        answers[idx] = .{
            .id = try arena.dupe(u8, q.id),
            .answer = answer,
        };
    }

    var rounding: decision.Rounding = .{};
    if (root.get("rounding")) |rounding_val| {
        if (rounding_val != .object) return invalid("rounding must be an object");
        if (rounding_val.object.get("probabilityDecimals")) |d| rounding.probability_decimals = roundingU8(d) orelse return invalid("invalid probabilityDecimals");
        if (rounding_val.object.get("scoreDecimals")) |d| rounding.score_decimals = roundingU8(d) orelse return invalid("invalid scoreDecimals");
    }

    var usage: decision.Usage = .{};
    if (root.get("usage")) |usage_val| {
        if (usage_val != .object) return invalid("usage must be an object");
        if (usage_val.object.get("inputTokens") orelse usage_val.object.get("input_tokens")) |v| {
            usage.input_tokens = nonNegativeU64(v) orelse return invalid("invalid input token count");
        }
        if (usage_val.object.get("outputTokens") orelse usage_val.object.get("output_tokens")) |v| {
            usage.output_tokens = nonNegativeU64(v) orelse return invalid("invalid output token count");
        }
    }

    const model_id: ?[]const u8 = if (root.get("model")) |m|
        (if (m == .string) try arena.dupe(u8, m.string) else return invalid("model must be a string"))
    else
        null;

    var metadata_json: ?[]const u8 = null;
    if (root.get("providerMetadata")) |meta_val| {
        if (meta_val != .object) return invalid("providerMetadata must be an object");
        var meta_out: std.Io.Writer.Allocating = .init(arena);
        text_utils.writeJsonCompact(meta_val, &meta_out.writer) catch return error.OutOfMemory;
        metadata_json = try meta_out.toOwnedSlice();
    }

    transferred = true;
    return .{ .ok = .{
        .answers = answers,
        .rounding = rounding,
        .usage = usage,
        .provider_metadata_json = metadata_json,
        .model_id = model_id,
        .deinit_ctx = @ptrCast(owned),
        .deinit_fn = OwnedResponse.deinit,
    } };
}

fn invalid(detail: []const u8) decision.Outcome {
    return .{ .failed = .{ .kind = .invalid_response, .detail = detail } };
}

fn parseAnswerValue(
    arena: Allocator,
    question: decision.Question,
    val: std.json.Value,
) error{ OutOfMemory, Malformed }!decision.Answer {
    if (val != .object) return error.Malformed;
    const obj = val.object;
    const type_val = obj.get("type") orelse return error.Malformed;
    if (type_val != .string or !std.mem.eql(u8, type_val.string, @tagName(question.kind()))) return error.Malformed;
    switch (question) {
        .choice => {
            const choice_val = obj.get("choice") orelse return error.Malformed;
            if (choice_val != .string) return error.Malformed;
            var probabilities: ?[]const decision.ChoiceProbability = null;
            if (obj.get("probabilities")) |probs_val| {
                if (probs_val != .object) return error.Malformed;
                var list = try arena.alloc(decision.ChoiceProbability, probs_val.object.count());
                var it = probs_val.object.iterator();
                var i: usize = 0;
                while (it.next()) |entry| : (i += 1) {
                    const p = numberValue(entry.value_ptr.*) orelse return error.Malformed;
                    list[i] = .{
                        .key = try arena.dupe(u8, entry.key_ptr.*),
                        .probability = p,
                    };
                }
                probabilities = list;
            }
            return .{ .choice = .{
                .choice = try arena.dupe(u8, choice_val.string),
                .probabilities = probabilities,
            } };
        },
        .score => |q| {
            const score_val = obj.get("score") orelse return error.Malformed;
            const score = numberValue(score_val) orelse return error.Malformed;
            var probabilities: ?[]const f64 = null;
            if (obj.get("probabilities")) |probs_val| {
                if (probs_val != .object or probs_val.object.count() != q.criteria.len) return error.Malformed;
                var list = try arena.alloc(f64, q.criteria.len);
                for (0..q.criteria.len) |idx| {
                    var key_buf: [24]u8 = undefined;
                    const key = std.mem.print(&key_buf, "{d}", .{idx}) catch return error.Malformed;
                    const p_val = probs_val.object.get(key) orelse return error.Malformed;
                    list[idx] = numberValue(p_val) orelse return error.Malformed;
                }
                probabilities = list;
            }
            return .{ .score = .{ .score = score, .probabilities = probabilities } };
        },
        .box => {
            const box_val = obj.get("box") orelse return error.Malformed;
            if (box_val != .object) return error.Malformed;
            const top = numberValue(box_val.object.get("top") orelse return error.Malformed) orelse return error.Malformed;
            const bottom = numberValue(box_val.object.get("bottom") orelse return error.Malformed) orelse return error.Malformed;
            const left = numberValue(box_val.object.get("left") orelse return error.Malformed) orelse return error.Malformed;
            const right = numberValue(box_val.object.get("right") orelse return error.Malformed) orelse return error.Malformed;
            return .{ .box = .{ .top = top, .bottom = bottom, .left = left, .right = right } };
        },
        .boolean => {
            const prob_val = obj.get("probability") orelse return error.Malformed;
            const prob = numberValue(prob_val) orelse return error.Malformed;
            return .{ .boolean = .{ .probability = prob } };
        },
    }
}

test "decision preflight checks header syntax and only declares evidenced question types" {
    try std.testing.expect(provider.acceptsModel("future/judge"));
    try std.testing.expect(!provider.acceptsModel("future/judge\r\nextra"));
    try std.testing.expectEqualStrings("typesafe-ai/jev", canonicalGatewayModelId("typesafeai/jev"));
    try std.testing.expect(provider.supports("future/judge", .choice));
    try std.testing.expect(!provider.supports("liquid/d1.2", .box));
}

test "gatewayDecisionEndpoint rewrites language-model URL to evaluation-model" {
    var buf: [256]u8 = undefined;
    const derived = gatewayDecisionEndpoint("https://ai-gateway.vercel.sh/v4/ai/language-model", &buf);
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/v4/ai/evaluation-model", derived.?);

    const direct = gatewayDecisionEndpoint("https://ai-gateway.vercel.sh/v4/ai/evaluation-model", &buf);
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/v4/ai/evaluation-model", direct.?);

    try std.testing.expectEqual(@as(?[]const u8, null), gatewayDecisionEndpoint("https://example.com/v1/chat", &buf));
}

test "parseGatewayResponse parses choice probabilities, rounding, usage, and metadata" {
    const criteria = [_]decision.ChoiceCriterion{
        .{ .key = "clear", .description = "Safe" },
        .{ .key = "caution", .description = "Unsafe" },
    };
    const questions = [_]decision.NamedQuestion{
        .{ .id = "decision", .question = .{ .choice = .{ .criteria = &criteria } } },
    };
    const req: decision.Request = .{
        .model = "future/judge",
        .state = .{ .text = "git status" },
        .questions = &questions,
    };
    const body =
        \\{"answers":{"decision":{"type":"choice","choice":"clear","probabilities":{"clear":0.97,"caution":0.03}}},"rounding":{"probabilityDecimals":2,"scoreDecimals":2},"usage":{"inputTokens":350,"outputTokens":39},"providerMetadata":{"openai":{"confidence":{"decision":0.94}}}}
    ;
    var outcome = try parseGatewayResponse(std.testing.allocator, req, body);
    defer outcome.deinit(std.testing.allocator);

    try std.testing.expect(outcome == .ok);
    try std.testing.expectEqual(@as(?decision.Failure, null), decision.validateResponse(req, outcome.ok));
    const ans = outcome.ok.get("decision").?.choice;
    try std.testing.expectEqualStrings("clear", ans.choice);
    try std.testing.expectApproxEqAbs(@as(f64, 0.97), ans.selectedProbability().?, 1e-9);
    try std.testing.expectEqual(@as(?u8, 2), outcome.ok.rounding.probability_decimals);
    try std.testing.expectEqual(@as(?u64, 389), decision.totalTokens(outcome.ok.usage));
    try std.testing.expect(outcome.ok.provider_metadata_json != null);
}

const TestEnvelope = struct {
    const questions = [_]decision.NamedQuestion{.{ .id = "quality", .question = .{ .score = .{ .criteria = &.{ "low", "high" } } } }};
    const request: decision.Request = .{ .model = "future/judge", .state = .{ .text = "example" }, .questions = &questions };
    const answers = "\"answers\":{\"quality\":{\"type\":\"score\",\"score\":1}}";
    const valid = "{" ++ answers ++ "}";
};

test "gateway decision envelope rejects surplus and mistyped answers and malformed precision" {
    for ([_][]const u8{
        "{\"answers\":{\"quality\":{\"score\":1}}}",
        "{\"answers\":{\"quality\":{\"type\":\"boolean\",\"score\":1}}}",
        "{\"answers\":{\"quality\":{\"type\":\"score\",\"score\":1},\"unknown\":{}}}",
        "{\"answers\":{\"quality\":{\"type\":\"score\",\"score\":1,\"probabilities\":{\"0\":0,\"1\":1,\"2\":0}}}}",
        "{" ++ TestEnvelope.answers ++ ",\"rounding\":null}",
        "{" ++ TestEnvelope.answers ++ ",\"rounding\":{\"probabilityDecimals\":16}}",
        "{" ++ TestEnvelope.answers ++ ",\"rounding\":{\"scoreDecimals\":-1}}",
        "{" ++ TestEnvelope.answers ++ ",\"rounding\":{\"scoreDecimals\":\"2\"}}",
    }) |body| {
        var outcome = try parseGatewayResponse(std.testing.allocator, TestEnvelope.request, body);
        defer outcome.deinit(std.testing.allocator);
        try std.testing.expect(outcome == .failed and outcome.failed.kind == .invalid_response);
    }
}

test "gateway decision byte parts preserve files larger than the former scratch buffer" {
    const bytes: [1025]u8 = @splat(0xfb);
    var encoded: [std.base64.standard.Encoder.calcSize(bytes.len)]u8 = undefined;
    var request = TestEnvelope.request;
    request.state = .{ .parts = &.{.{ .file = .{ .media_type = "application/octet-stream", .data = .{ .bytes = &bytes } } }} };
    const body = try requestBodyJson(std.testing.allocator, request.model, request);
    defer secret.zeroAndFree(std.testing.allocator, body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const data = parsed.value.object.get("state").?.array.items[0].object.get("data").?.string;
    try std.testing.expectEqualStrings(std.base64.standard.Encoder.encode(&encoded, &bytes), data);
}

test "gateway decision transport checks cancellation before an expired deadline" {
    var request = TestEnvelope.request;
    request.timeout_ms = 0;
    var cancel = std.atomic.Value(bool).init(true);
    const input: decision.ProviderInput = .{ .cancel_flag = &cancel };
    try std.testing.expectEqual(decision.FailureKind.cancelled, (try decideGateway(null, std.testing.allocator, input, request)).failed.kind);
    cancel.store(false, .seq_cst);
    try std.testing.expectEqual(decision.FailureKind.timed_out, (try decideGateway(null, std.testing.allocator, input, request)).failed.kind);
}

const TransportFixture = struct {
    mode: enum { success, oversized, oversized_stream, error_status, cancel, deadline },
    cancel: std.atomic.Value(bool) = .init(false),
    release: std.Io.Event = .unset,
    sent: std.Io.Event = .unset,

    fn serve(self: *@This(), server: *std.Io.net.Server) !void {
        const io = std.testing.io;
        const stream = try server.accept(io);
        defer stream.close(io);
        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var in = stream.reader(io, &in_buf);
        var out = stream.writer(io, &out_buf);
        var http = std.http.Server.init(&in.interface, &out.interface);
        var request = try http.receiveHead();
        const body = try request.readerExpectNone(&.{}).allocRemaining(std.testing.allocator, .limited(64));
        defer std.testing.allocator.free(body);
        try std.testing.expectEqualStrings("{}", body);
        switch (self.mode) {
            .success => try out.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ TestEnvelope.valid.len, TestEnvelope.valid }),
            .oversized => try out.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n", .{max_response_bytes + 1}),
            .oversized_stream => {
                try out.interface.writeAll("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n");
                try out.interface.print("{x}\r\n", .{max_response_bytes + 1});
                try out.interface.splatByteAll(' ', max_response_bytes + 1);
            },
            .error_status => try out.interface.writeAll("HTTP/1.1 403 Forbidden\r\nContent-Length: 99\r\n\r\n"),
            .cancel, .deadline => try out.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n{"),
        }
        try out.interface.flush();
        self.sent.set(io);
        if (self.mode == .cancel) self.cancel.store(true, .seq_cst);
        // Keep the peer open: the client must not wait for EOF or drain a rejected response.
        try self.release.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(6) } });
    }
};

test "gateway decision transport bounds body reads and interrupts an open response" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    for (std.meta.tags(@FieldType(TransportFixture, "mode"))) |mode| {
        var fixture: TransportFixture = .{ .mode = mode };
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try address.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const url = try alloc.print("http://{f}{s}", .{ server.socket.address, gateway_eval_suffix });
        defer alloc.free(url);
        var peer = try io.concurrent(TransportFixture.serve, .{ &fixture, &server });
        defer {
            fixture.release.set(io);
            // On early failure the peer may still be waiting in accept.
            _ = peer.cancel(io) catch {};
        }
        const deadline: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(if (mode == .deadline) 500 else 4000) });
        var payload = "{}".*;
        var result = try sendDecision(alloc, TestEnvelope.request, &fixture.cancel, deadline, .{ .uri = try std.Uri.parse(url), .authorization = null }, &payload);
        defer result.deinit(alloc);
        fixture.release.set(io);
        try fixture.sent.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
        try peer.await(io);
        switch (mode) {
            .success => try std.testing.expect(result == .ok),
            .cancel => try std.testing.expect(result == .failed and result.failed.kind == .cancelled),
            .deadline => try std.testing.expect(result == .failed and result.failed.kind == .timed_out),
            .oversized, .oversized_stream => try std.testing.expect(result == .failed and result.failed.kind == .invalid_response),
            .error_status => try std.testing.expect(result == .failed and result.failed.kind == .permanent),
        }
    }
}

fn fuzzDecisionEnvelope(_: void, smith: *std.testing.Smith) !void {
    var buf: [8192]u8 = undefined;
    const body = buf[0..smith.slice(&buf)];
    for ([_]decision.Question{
        TestEnvelope.questions[0].question,
        .{ .choice = .{ .criteria = &.{.{ .key = "good", .description = "Good" }} } },
        .{ .boolean = .{} },
        .{ .box = .{} },
    }) |question| {
        var request = TestEnvelope.request;
        request.questions = &.{.{ .id = "quality", .question = question }};
        var outcome = try parseGatewayResponse(std.testing.allocator, request, body);
        defer outcome.deinit(std.testing.allocator);
        switch (outcome) {
            .ok => |response| {
                try std.testing.expectEqual(@as(usize, 1), response.answers.len);
                try std.testing.expectEqualStrings("quality", response.answers[0].id);
                try std.testing.expectEqual(question.kind(), response.answers[0].answer.kind());
            },
            .failed => |failure| try std.testing.expectEqual(decision.FailureKind.invalid_response, failure.kind),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "fuzzed gateway decision envelopes preserve answer identity" {
    try std.testing.fuzz({}, fuzzDecisionEnvelope, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",                                                                                                       "{}",                                                                                                   TestEnvelope.valid,
            "{" ++ TestEnvelope.answers ++ ",\"rounding\":{\"scoreDecimals\":2}}",                                    "{\"answers\":{\"quality\":{\"type\":\"choice\",\"choice\":\"good\",\"probabilities\":{\"good\":1}}}}", "{\"answers\":{\"quality\":{\"type\":\"boolean\",\"probability\":0.5}}}",
            "{\"answers\":{\"quality\":{\"type\":\"box\",\"box\":{\"top\":0,\"left\":0,\"bottom\":1,\"right\":1}}}}",
        }) ++ @import("fuzz_corpus").gateway_decision_envelope.*),
    });
}

test "gateway decision wipes state and response storage, including malformed replies" {
    const testing_allocator = @import("../../core/shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    var request = TestEnvelope.request;
    request.state = .{ .text = "SECRET_MARK" ++ @as([4096]u8, @splat('x')) };
    secret.zeroAndFree(alloc, try requestBodyJson(alloc, request.model, request));
    for ([_][]const u8{ "}", ",\"usage\":false}" }) |ending| {
        const body = try std.mem.concat(std.testing.allocator, u8, &.{ "{\"model\":\"SECRET_MARK\",", TestEnvelope.answers, ending });
        defer std.testing.allocator.free(body);
        var result = try parseGatewayResponse(alloc, request, body);
        defer result.deinit(alloc);
        try std.testing.expectEqual(ending.len == 1, result == .ok);
    }
    try scan.expectWiped();
}

test "gateway decision classifies recoverable transport failures and statuses" {
    for ([_]u16{ 408, 425, 429, 500, 502, 503, 504 }) |status| try std.testing.expectEqual(decision.FailureKind.transient, statusFailureKind(status));
    for ([_]u16{ 400, 401, 403, 407, 501, 505, 600 }) |status| try std.testing.expectEqual(decision.FailureKind.permanent, statusFailureKind(status));
    try std.testing.expectEqual(decision.FailureKind.transient, transportFailureKind(error.ConnectionResetByPeer));
    try std.testing.expectEqual(decision.FailureKind.permanent, transportFailureKind(error.ProxyAuthenticationRequired));
}
