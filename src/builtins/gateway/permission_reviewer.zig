const std = @import("std");
const gateway_client = @import("../../gateway/client.zig");
const permission_auto_classifier = @import("../../core/permissions/auto_classifier.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const http_pool = @import("../../core/shared/http_pool.zig");
const types = @import("../../core/shared/types.zig");
const vercel_protocol = @import("../../gateway/vercel_protocol.zig");
const vercel_model_policy = @import("../../gateway/vercel_model_policy.zig");
const model_capabilities = @import("../../core/config/model_capabilities.zig");
const typesafe_permission_reviewer = @import("typesafe_permission_reviewer.zig");
const token_pass = @import("../../core/gateway/token_pass.zig");
const token_pass_team = @import("../../core/gateway/token_pass_team.zig");
const refusal_reason = @import("refusal_reason.zig");
const stream_provider = @import("../../core/agent/stream_provider.zig");

const Allocator = std.mem.Allocator;

const single_transport_attempt: usize = 1;
const reviewer_model = "openai/gpt-5.6-luna";

const StreamFn = *const fn (
    *anyopaque,
    Allocator,
    *const GatewayConfig,
    []const u8,
    usize,
    []const u8,
    std.Io.Clock.Timestamp,
    *gateway_client.DeliveryCertainty,
    *std.atomic.Value(bool),
) anyerror!gateway_client.StreamResult;

const ReviewerStreamContext = struct {
    shared_pool: ?*http_pool.HttpPool = null,
};

var default_stream_ctx: ReviewerStreamContext = .{};

const GatewayConfig = struct {
    api_key: ?[]const u8,
    credential_source: ?types.CredentialSource = null,
    team: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    agent_trace: ?stream_provider.AgentTrace = null,
    chat_url: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The session's routing; the review sends what a side request sends.
    routing: model_capabilities.GatewayRouting = .{},
    stream_ctx: *anyopaque = @ptrCast(&default_stream_ctx),
    stream_fn: StreamFn = streamGatewayReviewer,
};

pub const provider = permission_auto_classifier.Provider{ .review_fn = reviewGateway };

fn reviewGateway(
    context: ?*anyopaque,
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
) anyerror!permission_auto_classifier.ParseOutcome {
    var stream_ctx: ReviewerStreamContext = .{
        .shared_pool = if (context) |ctx| @ptrCast(@alignCast(ctx)) else null,
    };
    return reviewGatewayWithStream(alloc, input, request, @ptrCast(&stream_ctx), streamGatewayReviewer);
}

fn reviewGatewayWithStream(
    alloc: Allocator,
    input: permission_auto_classifier.ProviderInput,
    request: permission_auto_classifier.ReviewRequest,
    stream_ctx: *anyopaque,
    stream_fn: StreamFn,
) anyerror!permission_auto_classifier.ParseOutcome {
    // AI Gateway gets only a sign-in it takes, even from a caller that
    // skips `Classifier.withProvider` (RULES S3). The Jev route below can send
    // the same sign-in through AI Gateway, so the check comes first.
    if (permission_auto_classifier.refusedSignIn(.gateway, input.credential_source)) |refused| return refused;
    // The review_model setting (or FX_REVIEW_MODEL) overrides the reviewer
    // model. typesafeai/jev selects the TypeSafe System One reviewer; any
    // other value stays on this gateway chat path with that model id. Every
    // composition site selects this provider, so the override covers
    // interactive, ask, and subagent reviews uniformly. Without one, a
    // session on a Token Pass model of a team with Token Pass is reviewed by
    // a Token Pass model, so its reviews stay on Token Pass credit too.
    const team = token_pass_team.snapshot();
    const selected = selectedReviewerModel(input.reviewer_model, request.review_turn.model, &team);
    if (typesafe_permission_reviewer.isJevModelId(selected)) {
        debug_trace.logf("permission", "event=auto_review_provider_selected provider={s}", .{typesafe_permission_reviewer.review_model_id});
        return typesafe_permission_reviewer.review(null, alloc, input, request);
    }
    return reviewGatewayConfig(.{
        .api_key = if (input.credential_source == .host_managed) null else input.credential,
        .credential_source = input.credential_source,
        .team = input.tenant,
        .session_id = input.session_id,
        .agent_trace = input.agent_trace,
        .chat_url = input.endpoint,
        .cancel_flag = input.cancel_flag,
        .routing = input.gateway_routing,
        .stream_ctx = stream_ctx,
        .stream_fn = stream_fn,
    }, alloc, request, selected);
}

fn selectedReviewerModel(override: []const u8, session_model: []const u8, team: *const token_pass.Team) []const u8 {
    if (override.len > 0) return override;
    return token_pass.modelForSideCall(.review, session_model, reviewer_model, team);
}

test "the reviewer follows the override, then Token Pass, then the default" {
    var team: token_pass.Team = .{ .has_pass = true };
    for ([_][]const u8{ "zai/glm-5.3", "deepseek/deepseek-v4.1-flash" }) |id| try std.testing.expect(team.models.add(id));
    try std.testing.expectEqualStrings("openai/gpt-5.6-luna", selectedReviewerModel("", "anthropic/claude-opus-4.8", &team));
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", selectedReviewerModel("", "zai/glm-5.3", &team));
    try std.testing.expectEqualStrings("openai/gpt-6-sol", selectedReviewerModel("openai/gpt-6-sol", "zai/glm-5.3", &team));
    // A team without Token Pass keeps the default reviewer.
    team.has_pass = false;
    try std.testing.expectEqualStrings("openai/gpt-5.6-luna", selectedReviewerModel("", "zai/glm-5.3", &team));
}

fn reviewGatewayConfig(
    config: GatewayConfig,
    alloc: Allocator,
    request: permission_auto_classifier.ReviewRequest,
    model: []const u8,
) !permission_auto_classifier.ParseOutcome {
    var local = config;
    var reviewer = permission_auto_classifier.Reviewer.withTransportModel(
        .{
            .context = @ptrCast(&local),
            .send_fn = sendGatewayReview,
            .build_fn = buildGatewayReview,
        },
        local.cancel_flag,
        permission_auto_classifier.Reviewer.default_timeout_ms,
        model,
    );
    // Only the gateway chat reviewer reads the user's stored answers by handle.
    reviewer.reads_stored_results = true;
    return reviewer.review(alloc, request);
}

fn buildGatewayReview(
    raw_config: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    tools_json: []const u8,
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
    follow_up: []const types.ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]u8 {
    const config: *const GatewayConfig = @ptrCast(@alignCast(raw_config));
    // The system policy is identical across reviews; cache only that prefix
    // without Gateway automatic tail writes on per-action data.
    return vercel_protocol.buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
        alloc,
        tools_json,
        instructions,
        messages,
        follow_up,
        target_call_id,
        config.routing.apply(.{
            .explicit_prefix_caching = true,
            .cache_markers = vercel_model_policy.cacheMarkers(model),
            .single_system_message = vercel_model_policy.singleSystemMessage(model),
        }, .side),
        2048,
        deadline,
        cancel_flag,
    );
}

const OwnedStream = struct {
    stream: gateway_client.StreamResult,
};

fn deinitOwnedStream(raw_ctx: *anyopaque, alloc: Allocator) void {
    const owned: *OwnedStream = @ptrCast(@alignCast(raw_ctx));
    owned.stream.deinit(alloc);
    alloc.destroy(owned);
}

fn sendGatewayReview(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    model: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) error{OutOfMemory}!permission_auto_classifier.TransportOutcome {
    const config: *GatewayConfig = @ptrCast(@alignCast(raw_ctx));
    debug_trace.logf(
        "permission",
        "event=auto_review_transport_start model={s} retry_count={d}",
        .{ model, single_transport_attempt },
    );
    if (cancel_flag.load(.seq_cst)) return .cancelled;
    if ((config.api_key == null and config.credential_source != .host_managed) or config.chat_url.len == 0) {
        debug_trace.logf("permission", "event=auto_review_transport result=failed kind=sign_in reason=missing_gateway_config", .{});
        return .{ .failed = .{ .kind = .sign_in, .error_name = "missing_gateway_config" } };
    }

    var delivery = gateway_client.DeliveryCertainty.init();
    var stream = config.stream_fn(
        config.stream_ctx,
        alloc,
        config,
        model,
        single_transport_attempt,
        payload,
        deadline,
        &delivery,
        cancel_flag,
    ) catch |err| return mapTransportError(err, delivery.load(), cancel_flag);
    var stream_owned = true;
    defer if (stream_owned) stream.deinit(alloc);

    if (cancel_flag.load(.seq_cst)) {
        return .cancelled;
    }
    if (stream.status != .ok) {
        var failure = permission_auto_classifier.TransportFailure.ofHttpStatus(@backingInt(stream.status), stream.retry_after_seconds);
        failure.gateway_reason = try refusal_reason.of(alloc, stream.status, stream.err_body, config.api_key);
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} http_status={d}",
            .{ @tagName(failure.kind), failure.http_status },
        );
        return .{ .failed = failure };
    }
    if (permission_auto_classifier.TransportFailure.ofFinishReason(stream.completion.finish_reason)) |failure| {
        debug_trace.logf(
            "permission",
            "event=auto_review_transport result=failed kind={s} reason={s}",
            .{ @tagName(failure.kind), failure.error_name },
        );
        return .{ .failed = failure };
    }
    debug_trace.logf(
        "permission",
        "event=auto_review_transport result=completion finish_reason={s} tool_calls={d} content_bytes={d}",
        .{
            if (stream.completion.finish_reason) |reason| @tagName(reason) else "absent",
            stream.completion.tool_calls.len,
            if (stream.completion.content) |content| content.len else 0,
        },
    );

    const owned = try alloc.create(OwnedStream);
    owned.* = .{ .stream = stream };
    stream_owned = false;
    return .{ .completion = .{
        .completion = owned.stream.completion,
        .context = @ptrCast(owned),
        .deinit_fn = deinitOwnedStream,
    } };
}

fn mapTransportError(
    err: anyerror,
    delivery: gateway_client.DeliveryCertainty.State,
    cancel_flag: *std.atomic.Value(bool),
) error{OutOfMemory}!permission_auto_classifier.TransportOutcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const cause = if (gateway_client.networkFailureEvidence(err, delivery)) |evidence| evidence.cause else null;
    const outcome = permission_auto_classifier.TransportOutcome.ofSendError(err, cancel_flag.load(.seq_cst), cause);
    const failure = switch (outcome) {
        .failed => |failure| failure,
        else => return outcome,
    };
    debug_trace.logf(
        "permission",
        "event=auto_review_transport result=failed kind={s} reason=transport_error error={s}",
        .{ @tagName(failure.kind), @errorName(err) },
    );
    return .{ .failed = failure };
}

fn streamGatewayReviewer(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    config: *const GatewayConfig,
    model: []const u8,
    retry_count: usize,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    delivery: *gateway_client.DeliveryCertainty,
    cancel_flag: *std.atomic.Value(bool),
) !gateway_client.StreamResult {
    const stream_ctx: *const ReviewerStreamContext = @ptrCast(@alignCast(raw_ctx));
    return gateway_client.streamGatewayRequiredToolCompletionBounded(
        alloc,
        .{
            .api_key = if (config.api_key) |k| if (k.len > 0) k else null else null,
            .team = config.team,
            .session_id = config.session_id,
            .agent_trace = config.agent_trace,
            .model = model,
            .retry_count = retry_count,
            .chat_url = config.chat_url,
            .payload = payload,
            .delivery = delivery,
            .shared_pool = stream_ctx.shared_pool,
            .pool_drain_budget_ms = gateway_client.side_call_pool_drain_budget_ms,
        },
        deadline,
        cancel_flag,
    );
}

const FakeOutcome = enum {
    valid,
    proven_caution,
    unproven_caution,
    read_prior,
    malformed,
    transient_error,
    permanent_error,
    timeout,
    cancelled,
    /// A cancel that the proxy tunnel hands on, spelled `Canceled`.
    proxy_canceled,
    transient_http,
    permanent_http,
    /// No connection opened in time: the path to the gateway is down.
    offline_error,
    /// Dead-peer timeout after the request left.
    post_send_timeout_error,
    unauthorized_http,
    /// AI Gateway's answer once the key's user budget is spent.
    budget_http,
    /// A refusal whose message quotes the key the request sent.
    key_quoting_http,
};

const budget_exceeded_body =
    \\{"error":{"code":"quota_for_entity_exceeded","message":"User budget exceeded."}}
;

const RecordedConfig = struct {
    has_team: bool = false,
    team_buf: [64]u8 = @splat(0),
    team_len: usize = 0,
    has_session_id: bool = false,
    session_id_buf: [160]u8 = @splat(0),
    session_id_len: usize = 0,
    has_trace: bool = false,
    trace_kind: stream_provider.AgentTrace.Kind = .main,
    has_parent: bool = false,
    parent_buf: [160]u8 = @splat(0),
    parent_len: usize = 0,

    fn capture(config: *const GatewayConfig) RecordedConfig {
        var rec: RecordedConfig = .{};
        if (config.team) |t| {
            std.debug.assert(t.len <= rec.team_buf.len);
            rec.has_team = true;
            @memcpy(rec.team_buf[0..t.len], t);
            rec.team_len = t.len;
        }
        if (config.session_id) |sid| {
            std.debug.assert(sid.len <= rec.session_id_buf.len);
            rec.has_session_id = true;
            @memcpy(rec.session_id_buf[0..sid.len], sid);
            rec.session_id_len = sid.len;
        }
        if (config.agent_trace) |trace| {
            rec.has_trace = true;
            rec.trace_kind = trace.kind;
            if (trace.parent_session_id) |p| {
                std.debug.assert(p.len <= rec.parent_buf.len);
                rec.has_parent = true;
                @memcpy(rec.parent_buf[0..p.len], p);
                rec.parent_len = p.len;
            }
        }
        return rec;
    }

    fn team(self: *const RecordedConfig) ?[]const u8 {
        return if (self.has_team) self.team_buf[0..self.team_len] else null;
    }

    fn sessionId(self: *const RecordedConfig) ?[]const u8 {
        return if (self.has_session_id) self.session_id_buf[0..self.session_id_len] else null;
    }

    fn agentTrace(self: *const RecordedConfig) ?stream_provider.AgentTrace {
        if (!self.has_trace) return null;
        return .{
            .kind = self.trace_kind,
            .parent_session_id = if (self.has_parent) self.parent_buf[0..self.parent_len] else null,
        };
    }
};

const FakeStream = struct {
    outcomes: []const FakeOutcome,
    calls: usize = 0,
    expected_model: []const u8 = reviewer_model,
    saw_single_attempt_only: bool = true,
    saw_expected_model_only: bool = true,
    saw_required_tool_payload: bool = true,
    saw_read_tool: bool = false,
    first_offers_decision: bool = false,
    deadlines: [2]?std.Io.Clock.Timestamp = .{ null, null },
    records: [8]RecordedConfig = undefined,
    record_count: usize = 0,

    fn execute(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        config: *const GatewayConfig,
        model: []const u8,
        retry_count: usize,
        payload: []const u8,
        deadline: std.Io.Clock.Timestamp,
        delivery: *gateway_client.DeliveryCertainty,
        _: *std.atomic.Value(bool),
    ) anyerror!gateway_client.StreamResult {
        const self: *FakeStream = @ptrCast(@alignCast(raw_ctx));
        if (self.calls < self.deadlines.len) self.deadlines[self.calls] = deadline;
        if (self.record_count < self.records.len) {
            self.records[self.record_count] = RecordedConfig.capture(config);
            self.record_count += 1;
        }
        self.saw_single_attempt_only = self.saw_single_attempt_only and retry_count == 1;
        self.saw_expected_model_only = self.saw_expected_model_only and std.mem.eql(u8, model, self.expected_model);
        self.saw_required_tool_payload = self.saw_required_tool_payload and
            std.mem.find(u8, payload, "permission_decision") != null;
        self.saw_read_tool = self.saw_read_tool or std.mem.find(u8, payload, "\"name\":\"read_prior_result\"") != null;
        if (self.calls == 0) self.first_offers_decision = std.mem.find(u8, payload, "\"name\":\"permission_decision\"") != null;
        const outcome = self.outcomes[@min(self.calls, self.outcomes.len - 1)];
        self.calls += 1;
        return switch (outcome) {
            .valid => validStream(alloc),
            .proven_caution => toolCallStream(
                alloc,
                "review_caution",
                permission_auto_classifier.tool_name,
                "{\"risk\":\"high\",\"decision\":\"caution\",\"category\":\"system_harm\",\"evidence\":\"glob_files\",\"rationale\":\"Blocked by fixture.\"}",
            ),
            .unproven_caution => toolCallStream(
                alloc,
                "review_unproven",
                permission_auto_classifier.tool_name,
                "{\"risk\":\"high\",\"decision\":\"caution\",\"rationale\":\"No quote provided.\"}",
            ),
            .read_prior => toolCallStream(
                alloc,
                "read_1",
                "read_prior_result",
                "{\"handle\":\"answers-1\",\"start_byte\":1,\"byte_count\":100}",
            ),
            .malformed => malformedStream(alloc),
            .transient_error => error.ConnectionResetByPeer,
            .permanent_error => error.AccessDenied,
            .timeout => error.Timeout,
            .cancelled => error.Cancelled,
            .proxy_canceled => error.Canceled,
            .transient_http => .{ .status = @fromBackingInt(@intCast(429)) },
            .permanent_http => .{ .status = @fromBackingInt(@intCast(400)) },
            .offline_error => error.ConnectionSetupTimedOut,
            .post_send_timeout_error => {
                delivery.markPossiblySent();
                return error.ConnectionTimedOut;
            },
            .unauthorized_http => .{ .status = @fromBackingInt(@intCast(401)) },
            .budget_http => .{ .status = .payment_required, .err_body = try alloc.dupe(u8, budget_exceeded_body) },
            .key_quoting_http => .{ .status = .payment_required, .err_body = try alloc.dupe(u8, "{\"error\":{\"message\":\"Key test-key has no budget left.\"}}") },
        };
    }
};

fn validStream(alloc: Allocator) !gateway_client.StreamResult {
    const generation_id = try alloc.dupe(u8, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV");
    errdefer alloc.free(generation_id);
    const id = try alloc.dupe(u8, "review_1");
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, permission_auto_classifier.tool_name);
    errdefer alloc.free(name);
    const arguments = try alloc.dupe(
        u8,
        "{\"risk\":\"low\",\"decision\":\"clear\",\"rationale\":\"Narrow authorized action.\"}",
    );
    errdefer alloc.free(arguments);
    const tool_calls = try alloc.alloc(types.ToolCall, 1);
    errdefer alloc.free(tool_calls);
    tool_calls[0] = .{
        .id = id,
        .name = name,
        .arguments_json = arguments,
    };
    return .{
        .status = .ok,
        .completion = .{
            .tool_calls = tool_calls,
            .finish_reason = .tool_calls,
            .generation_id = generation_id,
        },
    };
}

fn malformedStream(alloc: Allocator) !gateway_client.StreamResult {
    return .{
        .status = .ok,
        .completion = .{
            .content = try alloc.dupe(u8, "not a structured decision"),
            .finish_reason = .stop,
        },
    };
}

fn testRequest() permission_auto_classifier.ReviewRequest {
    const pending = types.ChatMessage{
        .role = .assistant,
        .tool_calls = &.{.{
            .id = "call_1",
            .name = "glob_files",
            .arguments_json = "{\"pattern\":\"*\"}",
        }},
    };
    return .{
        .review_turn = .{
            .model = "openai/gpt-5",
            .pending_assistant = pending,
            .target_call_id = "call_1",
            .origin = .root,
            .trusted_root_context = "User asked to inspect the repository.",
        },
        .targets = &.{},
        .action = .{ .tool = .{
            .tool_name = "glob_files",
            .arguments_json = "{\"pattern\":\"*\"}",
        } },
    };
}

fn testConfig(fake: *FakeStream, cancel_flag: ?*std.atomic.Value(bool)) GatewayConfig {
    return .{
        .api_key = "test-key",
        .chat_url = "https://example.test/chat",
        .cancel_flag = cancel_flag,
        .stream_ctx = @ptrCast(fake),
        .stream_fn = FakeStream.execute,
    };
}

test "gateway review sends the read turns after the pending results" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review the pending call." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "shell", .arguments_json = "{}" }} },
    };
    const read_calls = [_]types.ToolCall{
        .{ .id = "read_1", .name = "read_prior_result", .arguments_json = "{\"handle\":\"answers-1\",\"start_byte\":1,\"byte_count\":100}" },
    };
    const follow_up = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &read_calls },
        .{ .role = .tool, .content = "read-result-marker", .tool_call_id = "read_1", .tool_name = "read_prior_result" },
    };
    var config: GatewayConfig = .{ .api_key = null, .chat_url = "" };
    const body = try buildGatewayReview(@ptrCast(&config), std.testing.allocator, reviewer_model, "[]", &instructions, &messages, &follow_up, "call", deadline, &cancel);
    defer std.testing.allocator.free(body);
    const pending = std.mem.find(u8, body, "Tool call has not executed").?;
    const read_call = std.mem.find(u8, body, "read_prior_result").?;
    const read_result = std.mem.find(u8, body, "read-result-marker").?;
    try std.testing.expect(pending < read_call);
    try std.testing.expect(read_call < read_result);
}

fn unusedStoredRead(_: *anyopaque, _: Allocator, _: []const u8) anyerror![]u8 {
    return error.StoredResultMissing;
}

test "gateway review offers the read tool only when the review has stored answers" {
    var cancel = std.atomic.Value(bool).init(false);
    var unused: u8 = 0;
    const entries = [_]permission_auto_classifier.PriorToolResultEntry{.{
        .tool_call_id = "ask",
        .tool_name = "ask_user_question",
        .content = "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]",
        .user_answer = true,
        .stored_answers = .{ .handle = "answers-1", .read_handle = "answers-1", .bytes = 40 },
    }};
    var with_answers = testRequest();
    with_answers.prior_tool_results = .{ .entries = &entries };
    with_answers.stored_results = .{ .context = @ptrCast(&unused), .read_fn = unusedStoredRead };
    var fake = FakeStream{ .outcomes = &.{.valid} };
    var held = try reviewGatewayConfig(testConfig(&fake, &cancel), std.testing.allocator, with_answers, reviewer_model);
    defer held.deinit(std.testing.allocator);
    try std.testing.expect(fake.saw_read_tool);
    try std.testing.expect(!fake.first_offers_decision);

    var plain = FakeStream{ .outcomes = &.{.valid} };
    var cleared = try reviewGatewayConfig(testConfig(&plain, &cancel), std.testing.allocator, testRequest(), reviewer_model);
    defer cleared.deinit(std.testing.allocator);
    try std.testing.expect(!plain.saw_read_tool);
    try std.testing.expect(plain.first_offers_decision);
}

test "gateway review caches only the static policy prefix per model family" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review the pending call.", .cache_breakpoint = true }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "shell", .arguments_json = "{}" }} },
    };
    for ([_]struct { model: []const u8, openai_mode: bool, marker: ?[]const u8 }{
        .{ .model = reviewer_model, .openai_mode = true, .marker = "\"promptCacheBreakpoint\":{\"mode\":\"explicit\"}" },
        .{ .model = "openai/gpt-6.1-sol", .openai_mode = true, .marker = "\"promptCacheBreakpoint\":{\"mode\":\"explicit\"}" },
        .{ .model = "openai/gpt-5", .openai_mode = false, .marker = null },
        .{ .model = "anthropic/claude-haiku-5.5", .openai_mode = false, .marker = "\"cacheControl\":{\"type\":\"ephemeral\"}" },
        .{ .model = "amazon/nova-pro", .openai_mode = false, .marker = "\"cachePoint\":{\"type\":\"default\"}" },
    }) |case| {
        var config: GatewayConfig = .{ .api_key = null, .chat_url = "" };
        const body = try buildGatewayReview(@ptrCast(&config), std.testing.allocator, case.model, "[]", &instructions, &messages, &.{}, "call", deadline, &cancel);
        defer std.testing.allocator.free(body);
        try std.testing.expectEqual(case.openai_mode, std.mem.find(u8, body, "\"promptCacheOptions\":{\"mode\":\"explicit\"}") != null);
        if (case.marker) |needle| {
            try std.testing.expect(std.mem.find(u8, body, needle) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, body, "promptCacheBreakpoint") == null);
            try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
            try std.testing.expect(std.mem.find(u8, body, "cachePoint") == null);
        }
        // A review never asks the Gateway for automatic tail caching.
        try std.testing.expect(std.mem.find(u8, body, "\"caching\"") == null);
    }
}

test "gateway review sends Qwen its instructions as one system message" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]types.ChatMessage{
        .{ .role = .system, .content = "Review the pending call." },
        .{ .role = .system, .content = "Review policy details." },
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "shell", .arguments_json = "{}" }} },
    };
    for ([_]struct { model: []const u8, systems: usize }{
        .{ .model = "alibaba/qwen3.8-max", .systems = 1 },
        .{ .model = "zai/glm-5.3", .systems = 2 },
    }) |case| {
        var config: GatewayConfig = .{ .api_key = null, .chat_url = "" };
        const body = try buildGatewayReview(@ptrCast(&config), std.testing.allocator, case.model, "[]", &instructions, &messages, &.{}, "call", deadline, &cancel);
        defer std.testing.allocator.free(body);
        try std.testing.expectEqual(case.systems, std.mem.count(u8, body, "{\"role\":\"system\""));
    }
}

test "a gateway review sends the session's provider list only under provider_strict" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review the pending call." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "shell", .arguments_json = "{}" }} },
    };
    const order = [_][]const u8{ "azure", "anthropic" };
    for ([_]bool{ false, true }) |strict| {
        var config: GatewayConfig = .{ .api_key = null, .chat_url = "", .routing = .{ .order = &order, .strict = strict } };
        const body = try buildGatewayReview(@ptrCast(&config), std.testing.allocator, reviewer_model, "[]", &instructions, &messages, &.{}, "call", deadline, &cancel);
        defer std.testing.allocator.free(body);
        try std.testing.expectEqual(strict, std.mem.find(u8, body, "\"only\":[\"azure\",\"anthropic\"]") != null);
        // The order alone is a preference for the agent's model.
        try std.testing.expect(std.mem.find(u8, body, "\"order\":") == null);
    }
}

test "gateway reviewer transport carries the resolved review-model override" {
    var fake = FakeStream{ .outcomes = &.{.valid}, .expected_model = "openai/test-review-model" };
    const config = testConfig(&fake, null);
    var outcome = try reviewGatewayConfig(config, std.testing.allocator, testRequest(), "openai/test-review-model");
    defer outcome.deinit(std.testing.allocator);

    switch (outcome) {
        .valid => |result| try std.testing.expectEqual(permission_auto_classifier.Decision.clear, result.decision),
        .evidence_incomplete, .invalid => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(fake.saw_expected_model_only);
    try std.testing.expect(fake.saw_required_tool_payload);
}

test "gateway automatic reviewer transport is single-attempt" {
    var fake = FakeStream{ .outcomes = &.{.valid} };
    const config = testConfig(&fake, null);
    var outcome = try reviewGatewayConfig(config, std.testing.allocator, testRequest(), reviewer_model);
    defer outcome.deinit(std.testing.allocator);

    switch (outcome) {
        .valid => |result| try std.testing.expectEqual(permission_auto_classifier.Decision.clear, result.decision),
        .evidence_incomplete, .invalid => return error.TestExpectedEqual,
    }
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expect(fake.saw_single_attempt_only);
    try std.testing.expect(fake.saw_expected_model_only);
    try std.testing.expect(fake.saw_required_tool_payload);
}

test "the gateway reviewer sends nothing with a sign-in AI Gateway does not take" {
    const alloc = std.testing.allocator;
    for ([_]?types.CredentialSource{ .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription, .configured, null }) |source| {
        var fake = FakeStream{ .outcomes = &.{.valid} };
        const outcome = try reviewGatewayWithStream(alloc, .{
            .credential = "tok_test_other",
            .credential_source = source,
            .endpoint = "https://example.test/chat",
        }, testRequest(), @ptrCast(&fake), FakeStream.execute);
        try std.testing.expectEqual(permission_auto_classifier.ParseOutcome{ .invalid = .provider_context_missing }, outcome);
        try std.testing.expectEqual(@as(usize, 0), fake.calls);
    }

    // AI Gateway's own sign-ins, and one the host manages, are still reviewed.
    for ([_]types.CredentialSource{ .ai_gateway_api_key, .fx_login, .host_managed }) |source| {
        var fake = FakeStream{ .outcomes = &.{.valid} };
        var outcome = try reviewGatewayWithStream(alloc, .{
            .credential = "tok_test_123",
            .credential_source = source,
            .endpoint = "https://example.test/chat",
        }, testRequest(), @ptrCast(&fake), FakeStream.execute);
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .valid);
        try std.testing.expectEqual(permission_auto_classifier.Decision.clear, outcome.valid.decision);
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
    }
}

test "permission reviewer sends again after a lost connection with a fresh deadline" {
    var fake = FakeStream{ .outcomes = &.{ .transient_error, .malformed } };
    const config = testConfig(&fake, null);
    const outcome = try reviewGatewayConfig(config, std.testing.allocator, testRequest(), reviewer_model);

    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.ParseOutcome).invalid,
        std.meta.activeTag(outcome),
    );
    // One send after the lost connection, then one malformed-completion retry.
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expect(fake.saw_single_attempt_only);
    try std.testing.expect(fake.deadlines[0] != null);
    try std.testing.expect(fake.deadlines[1] != null);
    try std.testing.expect(fake.deadlines[1].?.raw.nanoseconds > fake.deadlines[0].?.raw.nanoseconds);
}

test "gateway automatic reviewer distinguishes transient and permanent HTTP failures" {
    var transient_fake = FakeStream{ .outcomes = &.{ .transient_http, .valid } };
    const transient_config = testConfig(&transient_fake, null);
    var transient = try reviewGatewayConfig(transient_config, std.testing.allocator, testRequest(), reviewer_model);
    defer transient.deinit(std.testing.allocator);
    // Transient failures retry once and can recover.
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.ParseOutcome).valid,
        std.meta.activeTag(transient),
    );
    try std.testing.expectEqual(
        permission_auto_classifier.Decision.clear,
        transient.valid.decision,
    );
    try std.testing.expectEqual(@as(usize, 2), transient_fake.calls);

    var permanent_fake = FakeStream{ .outcomes = &.{ .permanent_http, .valid } };
    const permanent_config = testConfig(&permanent_fake, null);
    const permanent = try reviewGatewayConfig(permanent_config, std.testing.allocator, testRequest(), reviewer_model);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.ParseOutcome).invalid,
        std.meta.activeTag(permanent),
    );
    try std.testing.expectEqual(
        permission_auto_classifier.InvalidReason.transport_permanent,
        permanent.invalid,
    );
    try std.testing.expectEqual(@as(usize, 1), permanent_fake.calls);
}

test "gateway transport preserves cancellation timeout transient and permanent outcomes" {
    var fake = FakeStream{ .outcomes = &.{
        .cancelled,
        .proxy_canceled,
        .timeout,
        .transient_error,
        .permanent_error,
        .offline_error,
        .post_send_timeout_error,
    } };
    var config = GatewayConfig{
        .api_key = "test-key",
        .chat_url = "https://example.test/chat",
        .stream_ctx = @ptrCast(&fake),
        .stream_fn = FakeStream.execute,
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(100),
    });
    const expected = [_]?permission_auto_classifier.TransportFailure.Kind{ null, null, .timed_out, .dropped, .rejected, .offline, .dropped };
    for (expected) |expected_kind| {
        const outcome = try sendGatewayReview(
            @ptrCast(&config),
            std.testing.allocator,
            "openai/gpt-5",
            "{}",
            deadline,
            &cancel_flag,
        );
        if (expected_kind) |kind| {
            try std.testing.expectEqual(kind, outcome.failed.kind);
        } else {
            try std.testing.expect(outcome == .cancelled);
        }
    }
    try std.testing.expectEqual(expected.len, fake.calls);
}

test "gateway automatic reviewer distinguishes timeout permanent failure and cancellation" {
    var timeout_fake = FakeStream{ .outcomes = &.{.timeout} };
    const timeout_config = testConfig(&timeout_fake, null);
    const timed_out = try reviewGatewayConfig(timeout_config, std.testing.allocator, testRequest(), reviewer_model);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.ParseOutcome).invalid,
        std.meta.activeTag(timed_out),
    );
    try std.testing.expectEqual(
        permission_auto_classifier.InvalidReason.transport_timed_out,
        timed_out.invalid,
    );
    // Timeouts are sent again on the jittered backoff until two minutes
    // pass: 8 or 9 sends.
    try std.testing.expect(timeout_fake.calls == 8 or timeout_fake.calls == 9);

    var permanent_fake = FakeStream{ .outcomes = &.{ .permanent_error, .valid } };
    const permanent_config = testConfig(&permanent_fake, null);
    const permanent = try reviewGatewayConfig(permanent_config, std.testing.allocator, testRequest(), reviewer_model);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.ParseOutcome).invalid,
        std.meta.activeTag(permanent),
    );
    try std.testing.expectEqual(
        permission_auto_classifier.InvalidReason.transport_permanent,
        permanent.invalid,
    );
    try std.testing.expectEqual(@as(usize, 1), permanent_fake.calls);

    var cancelled_fake = FakeStream{ .outcomes = &.{.cancelled} };
    const cancelled_config = testConfig(&cancelled_fake, null);
    try std.testing.expectError(
        error.Cancelled,
        reviewGatewayConfig(cancelled_config, std.testing.allocator, testRequest(), reviewer_model),
    );
    try std.testing.expectEqual(@as(usize, 1), cancelled_fake.calls);

    var cancel_flag = std.atomic.Value(bool).init(true);
    var pre_cancelled_fake = FakeStream{ .outcomes = &.{.valid} };
    const pre_cancelled_config = testConfig(&pre_cancelled_fake, &cancel_flag);
    try std.testing.expectError(
        error.Cancelled,
        reviewGatewayConfig(pre_cancelled_config, std.testing.allocator, testRequest(), reviewer_model),
    );
    try std.testing.expectEqual(@as(usize, 0), pre_cancelled_fake.calls);
}

test "gateway reviewer sends again when no connection opens, and never after a sign-in failure" {
    var offline_fake = FakeStream{ .outcomes = &.{ .offline_error, .valid } };
    var offline = try reviewGatewayConfig(testConfig(&offline_fake, null), std.testing.allocator, testRequest(), reviewer_model);
    defer offline.deinit(std.testing.allocator);
    try std.testing.expect(offline == .valid);
    try std.testing.expectEqual(permission_auto_classifier.Decision.clear, offline.valid.decision);
    try std.testing.expectEqual(@as(usize, 2), offline_fake.calls);

    var unauthorized_fake = FakeStream{ .outcomes = &.{ .unauthorized_http, .valid } };
    var log: permission_auto_classifier.AttemptLog = .{};
    var request = testRequest();
    request.attempt_log = &log;
    const unauthorized = try reviewGatewayConfig(testConfig(&unauthorized_fake, null), std.testing.allocator, request, reviewer_model);
    try std.testing.expectEqual(permission_auto_classifier.InvalidReason.transport_permanent, unauthorized.invalid);
    try std.testing.expectEqual(@as(usize, 1), unauthorized_fake.calls);
    try std.testing.expectEqual(@as(u16, 401), log.last().?.http_status);
}

test "a refused review keeps AI Gateway's reason for the person" {
    var fake = FakeStream{ .outcomes = &.{ .budget_http, .valid } };
    var log: permission_auto_classifier.AttemptLog = .{};
    var request = testRequest();
    request.attempt_log = &log;
    const outcome = try reviewGatewayConfig(testConfig(&fake, null), std.testing.allocator, request, reviewer_model);
    try std.testing.expectEqual(permission_auto_classifier.InvalidReason.transport_permanent, outcome.invalid);
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    const attempt = log.last().?;
    try std.testing.expectEqual(@as(u16, 402), attempt.http_status);
    try std.testing.expectEqualStrings("User budget exceeded. (HTTP 402 · quota_for_entity_exceeded)", attempt.gateway_reason.text());
}

test "a refused review's reason masks the key the body quotes" {
    var fake = FakeStream{ .outcomes = &.{.key_quoting_http} };
    var log: permission_auto_classifier.AttemptLog = .{};
    var request = testRequest();
    request.attempt_log = &log;
    _ = try reviewGatewayConfig(testConfig(&fake, null), std.testing.allocator, request, reviewer_model);
    const attempt = log.last().?;
    const reason = attempt.gateway_reason.text();
    try std.testing.expect(std.mem.find(u8, reason, "has no budget left") != null);
    try std.testing.expect(std.mem.find(u8, reason, "test-key") == null);
}

test "a refused review without a body keeps no reason" {
    var fake = FakeStream{ .outcomes = &.{.permanent_http} };
    var log: permission_auto_classifier.AttemptLog = .{};
    var request = testRequest();
    request.attempt_log = &log;
    _ = try reviewGatewayConfig(testConfig(&fake, null), std.testing.allocator, request, reviewer_model);
    const attempt = log.last().?;
    try std.testing.expectEqual(@as(u16, 400), attempt.http_status);
    try std.testing.expectEqualStrings("", attempt.gateway_reason.text());
}

test "gateway reviewer reuses one TCP connection across sequential reviews on side_call pool" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const testing_listener = @import("../../core/shared/testing_listener.zig");
    const alloc = std.testing.allocator;
    const sse =
        "data: {\"type\":\"tool-input-start\",\"id\":\"review_1\",\"toolName\":\"permission_decision\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"review_1\",\"toolName\":\"permission_decision\",\"input\":{\"risk\":\"low\",\"decision\":\"clear\",\"rationale\":\"Narrow authorized action.\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const answer = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n",
        .{sse.len},
    ) ++ sse;
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(usize) = .init(0),
        served: std.atomic.Value(usize) = .init(0),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            while (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) |stream| {
                defer stream.close(zio);
                _ = self.accepted.fetchAdd(1, .seq_cst);
                var read_buf: [8192]u8 = undefined;
                var reader = stream.reader(zio, &read_buf);
                var write_buf: [1024]u8 = undefined;
                var writer = stream.writer(zio, &write_buf);
                conn_loop: while (true) {
                    var content_length: usize = 0;
                    const prefix = "content-length:";
                    while (true) {
                        const line = reader.interface.takeDelimiterInclusive('\n') catch break :conn_loop;
                        if (line.len <= 2) break;
                        if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                            const raw = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
                            content_length = try std.fmt.parseInt(usize, raw, 10);
                        }
                    }
                    if (content_length > 0) reader.interface.discardAll(content_length) catch break :conn_loop;
                    try writer.interface.writeAll(answer);
                    try writer.interface.flush();
                    _ = self.served.fetchAdd(1, .seq_cst);
                }
            }
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var thread_joined = false;
    defer if (!thread_joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try alloc.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer alloc.free(url);

    var side_pool: http_pool.HttpPool = undefined;
    side_pool.init(alloc);
    defer _ = side_pool.deinit();

    var cancel = std.atomic.Value(bool).init(false);
    for (0..4) |_| {
        var outcome = try reviewGateway(@ptrCast(&side_pool), alloc, .{
            .credential = "tok_test_123",
            .credential_source = .ai_gateway_api_key,
            .endpoint = url,
            .cancel_flag = &cancel,
        }, testRequest());
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .valid);
        try std.testing.expectEqual(permission_auto_classifier.Decision.clear, outcome.valid.decision);
        try std.testing.expectEqual(@as(usize, 1), side_pool.freeConnectionCount());
    }
    try std.testing.expectEqual(@as(usize, 1), server.accepted.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 4), server.served.load(.seq_cst));

    _ = side_pool.deinit();
    server.stopping.store(true, .seq_cst);
    thread.join();
    thread_joined = true;
    if (server.failure) |err| return err;
}

fn toolCallStream(alloc: Allocator, call_id: []const u8, tool_name: []const u8, arguments_json: []const u8) !gateway_client.StreamResult {
    const generation_id = try alloc.dupe(u8, "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV");
    errdefer alloc.free(generation_id);
    const id = try alloc.dupe(u8, call_id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, tool_name);
    errdefer alloc.free(name);
    const arguments = try alloc.dupe(u8, arguments_json);
    errdefer alloc.free(arguments);
    const tool_calls = try alloc.alloc(types.ToolCall, 1);
    errdefer alloc.free(tool_calls);
    tool_calls[0] = .{ .id = id, .name = name, .arguments_json = arguments };
    return .{
        .status = .ok,
        .completion = .{
            .tool_calls = tool_calls,
            .finish_reason = .tool_calls,
            .generation_id = generation_id,
        },
    };
}

fn expectOptStr(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected) |exp| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualStrings(exp, actual.?);
    } else {
        try std.testing.expect(actual == null);
    }
}

fn expectOptTrace(expected: ?stream_provider.AgentTrace, actual: ?stream_provider.AgentTrace) !void {
    if (expected) |exp| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqual(exp.kind, actual.?.kind);
        try expectOptStr(exp.parent_session_id, actual.?.parent_session_id);
    } else {
        try std.testing.expect(actual == null);
    }
}

fn rawHeaderValue(raw_headers: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, raw_headers, "\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn isExpectedGatewayTraceId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |b| {
        const ok = std.ascii.isAlphanumeric(b) or b == '.' or b == '_' or b == ':' or b == '-';
        if (!ok) return false;
    }
    return true;
}

test "permission reviewer wire headers forward session id and agent trace" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const testing_listener = @import("../../core/shared/testing_listener.zig");
    const alloc = std.testing.allocator;
    const clear_sse =
        "data: {\"type\":\"tool-input-start\",\"id\":\"r1\",\"toolName\":\"permission_decision\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"r1\",\"toolName\":\"permission_decision\",\"input\":{\"risk\":\"low\",\"decision\":\"clear\",\"rationale\":\"ok\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const caution_sse =
        "data: {\"type\":\"tool-input-start\",\"id\":\"r2\",\"toolName\":\"permission_decision\"}\n\n" ++
        "data: {\"type\":\"tool-call\",\"toolCallId\":\"r2\",\"toolName\":\"permission_decision\",\"input\":{\"risk\":\"high\",\"decision\":\"caution\",\"category\":\"system_harm\",\"evidence\":\"glob_files\",\"rationale\":\"held\"}}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const clear_answer = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{clear_sse.len},
    ) ++ clear_sse;
    const caution_answer = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{caution_sse.len},
    ) ++ caution_sse;

    const ReplyMode = enum(u8) { clear, caution };
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        reply_mode: std.atomic.Value(u8) = .init(@backingInt(ReplyMode.clear)),
        accepted: std.atomic.Value(usize) = .init(0),
        served: usize = 0,
        headers_buf: [16][4096]u8 = undefined,
        headers_len: [16]usize = @splat(0),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            while (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) |stream| {
                defer stream.close(zio);
                _ = self.accepted.fetchAdd(1, .seq_cst);
                var read_buf: [8192]u8 = undefined;
                var reader = stream.reader(zio, &read_buf);
                var write_buf: [1024]u8 = undefined;
                var writer = stream.writer(zio, &write_buf);
                var content_length: usize = 0;
                const prefix = "content-length:";
                const slot = self.served;
                var pos: usize = 0;
                var got_request_line = false;
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch break;
                    if (!got_request_line) {
                        got_request_line = true;
                        continue;
                    }
                    if (line.len <= 2) break;
                    if (slot < self.headers_buf.len and pos + line.len <= self.headers_buf[slot].len) {
                        @memcpy(self.headers_buf[slot][pos..][0..line.len], line);
                        pos += line.len;
                    }
                    if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                        const raw = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
                        content_length = try std.fmt.parseInt(usize, raw, 10);
                    }
                }
                if (!got_request_line) continue;
                if (content_length > 0) reader.interface.discardAll(content_length) catch continue;
                if (slot < self.headers_buf.len) self.headers_len[slot] = pos;
                self.served += 1;
                const answer = if (self.reply_mode.load(.acquire) == @backingInt(ReplyMode.caution)) caution_answer else clear_answer;
                try writer.interface.writeAll(answer);
                try writer.interface.flush();
            }
        }
    };

    const Case = struct {
        name: []const u8,
        credential: []const u8 = "tok_test_123",
        session_id: ?[]const u8,
        agent_trace: ?stream_provider.AgentTrace,
        reply: ReplyMode = .clear,
        expect_rejected: bool = false,
        expect_requests: usize = 1,
        expect_auth: ?[]const u8 = "Bearer tok_test_123",
        expect_sid: ?[]const u8,
        expect_trace_id: ?[]const u8,
        expect_trace_kind: ?[]const u8,
        expect_parent: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{
            .name = "main clear",
            .session_id = "sess_main_1",
            .agent_trace = .{ .kind = .main },
            .expect_sid = "sess_main_1",
            .expect_trace_id = "sess_main_1",
            .expect_trace_kind = "main",
        },
        .{
            .name = "subagent clear",
            .session_id = "child_sub_2",
            .agent_trace = .{ .kind = .subagent, .parent_session_id = "parent_main_0" },
            .expect_sid = "child_sub_2",
            .expect_trace_id = "child_sub_2",
            .expect_trace_kind = "subagent",
            .expect_parent = "parent_main_0",
        },
        .{
            .name = "main proven caution",
            .session_id = "sess_caution_3",
            .agent_trace = .{ .kind = .main },
            .reply = .caution,
            .expect_requests = 2,
            .expect_sid = "sess_caution_3",
            .expect_trace_id = "sess_caution_3",
            .expect_trace_kind = "main",
        },
        .{
            .name = "null session main trace",
            .session_id = null,
            .agent_trace = .{ .kind = .main },
            .expect_sid = null,
            .expect_trace_id = null,
            .expect_trace_kind = "main",
        },
        .{
            .name = "empty session null trace",
            .session_id = "",
            .agent_trace = null,
            .expect_sid = null,
            .expect_trace_id = null,
            .expect_trace_kind = null,
        },
        .{
            .name = "space session id omitted from trace id",
            .session_id = "has space",
            .agent_trace = .{ .kind = .main },
            .expect_sid = "has space",
            .expect_trace_id = null,
            .expect_trace_kind = "main",
        },
        .{
            .name = "empty credential omits authorization",
            .credential = "",
            .session_id = "sess_empty_cred",
            .agent_trace = .{ .kind = .main },
            .expect_auth = null,
            .expect_sid = "sess_empty_cred",
            .expect_trace_id = "sess_empty_cred",
            .expect_trace_kind = "main",
        },
        .{
            .name = "crlf session id rejected before send",
            .session_id = "bad\r\nx-injected: 1",
            .agent_trace = .{ .kind = .main },
            .expect_rejected = true,
            .expect_requests = 0,
            .expect_sid = null,
            .expect_trace_id = null,
            .expect_trace_kind = null,
        },
    };

    var trace = try debug_trace.TestTraceFile.start(alloc, "reviewer-wire.log", "permission");
    defer trace.deinit(alloc);

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var joined = false;
    defer if (!joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try alloc.print("http://127.0.0.1:{d}/v4/ai/language-model", .{server.server.socket.address.getPort()});
    defer alloc.free(url);

    var cancel = std.atomic.Value(bool).init(false);
    var total_expected_requests: usize = 0;
    var expected_cautions: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("failed wire case: {s}\n", .{case.name});
        server.reply_mode.store(@backingInt(case.reply), .release);
        var outcome = try reviewGateway(null, alloc, .{
            .credential = case.credential,
            .credential_source = .ai_gateway_api_key,
            .account_id = "acct-other",
            .tenant = "team-review",
            .session_id = case.session_id,
            .agent_trace = case.agent_trace,
            .endpoint = url,
            .cancel_flag = &cancel,
        }, testRequest());
        defer outcome.deinit(alloc);
        if (case.expect_rejected) {
            try std.testing.expect(outcome == .invalid);
        } else {
            try std.testing.expect(outcome == .valid);
            const expected_decision: permission_auto_classifier.Decision = if (case.reply == .caution) .caution else .clear;
            try std.testing.expectEqual(expected_decision, outcome.valid.decision);
            if (case.reply == .caution) expected_cautions += 1;
        }
        total_expected_requests += case.expect_requests;
    }

    server.stopping.store(true, .seq_cst);
    thread.join();
    joined = true;
    if (server.failure) |err| return err;

    try std.testing.expectEqual(total_expected_requests, server.served);
    try std.testing.expectEqual(total_expected_requests, server.accepted.load(.seq_cst));
    var cursor: usize = 0;
    for (cases) |case| {
        errdefer std.debug.print("failed header check: {s}\n", .{case.name});
        for (0..case.expect_requests) |_| {
            const raw = server.headers_buf[cursor][0..server.headers_len[cursor]];
            cursor += 1;
            try expectOptStr(case.expect_auth, rawHeaderValue(raw, "authorization"));
            try expectOptStr("team-review", rawHeaderValue(raw, "x-vercel-ai-gateway-team"));
            try expectOptStr(case.expect_sid, rawHeaderValue(raw, "x-session-id"));
            try expectOptStr(case.expect_sid, rawHeaderValue(raw, "x-session-affinity"));
            try expectOptStr(case.expect_trace_id, rawHeaderValue(raw, "x-ai-trace-id"));
            try expectOptStr(case.expect_trace_kind, rawHeaderValue(raw, "x-ai-trace-kind"));
            try expectOptStr(case.expect_parent, rawHeaderValue(raw, "x-ai-parent-trace-id"));
            try std.testing.expect(rawHeaderValue(raw, "x-injected") == null);
        }
    }

    const trace_bytes = try trace.finish(alloc, 256 * 1024);
    defer alloc.free(trace_bytes);
    const transport_starts = std.mem.count(u8, trace_bytes, "event=auto_review_transport_start ");
    try std.testing.expect(transport_starts >= total_expected_requests);
    try std.testing.expectEqual(total_expected_requests, std.mem.count(u8, trace_bytes, "event=auto_review_transport result=completion "));
    try std.testing.expectEqual(expected_cautions, std.mem.count(u8, trace_bytes, "event=auto_review_confirm_start "));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace_bytes, "event=auto_review_provider_selected "));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, trace_bytes, "event=auto_review_typesafe_transport_start "));
}

fn readStoredAnswersForTest(_: *anyopaque, alloc: Allocator, handle: []const u8) anyerror![]u8 {
    if (!std.mem.eql(u8, handle, "answers-1")) return error.StoredResultMissing;
    return alloc.dupe(u8, "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]");
}

test "permission reviewer preserves session id across retries and follow-ups" {
    const alloc = std.testing.allocator;
    const expected_trace: stream_provider.AgentTrace = .{ .kind = .subagent, .parent_session_id = "parent_main_0" };
    const input: permission_auto_classifier.ProviderInput = .{
        .credential = "tok_test_123",
        .credential_source = .ai_gateway_api_key,
        .account_id = "acct-other",
        .tenant = "team-review",
        .session_id = "child_sub_9",
        .agent_trace = expected_trace,
        .endpoint = "https://example.test/chat",
    };

    // Case A: transient error -> clear (2 calls).
    {
        var trace = try debug_trace.TestTraceFile.start(alloc, "reviewer-retry.log", "permission");
        defer trace.deinit(alloc);
        var fake = FakeStream{ .outcomes = &.{ .transient_error, .valid } };
        var outcome = try reviewGatewayWithStream(alloc, input, testRequest(), @ptrCast(&fake), FakeStream.execute);
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .valid and outcome.valid.decision == .clear);
        try std.testing.expectEqual(@as(usize, 2), fake.calls);
        for (fake.records[0..fake.record_count]) |rec| {
            try expectOptStr("team-review", rec.team());
            try expectOptStr("child_sub_9", rec.sessionId());
            try expectOptTrace(expected_trace, rec.agentTrace());
        }
        const bytes = try trace.finish(alloc, 256 * 1024);
        defer alloc.free(bytes);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "event=auto_review_transport_start "));
    }

    // Case B: read_prior_result -> proven caution -> confirmCaution (3 calls).
    {
        var trace = try debug_trace.TestTraceFile.start(alloc, "reviewer-followup.log", "permission");
        defer trace.deinit(alloc);
        var unused: u8 = 0;
        const answer_json = "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]";
        const entries = [_]permission_auto_classifier.PriorToolResultEntry{.{
            .tool_call_id = "ask",
            .tool_name = "ask_user_question",
            .content = answer_json,
            .user_answer = true,
            .stored_answers = .{ .handle = "answers-1", .read_handle = "answers-1", .bytes = answer_json.len },
        }};
        var req = testRequest();
        req.prior_tool_results = .{ .entries = &entries };
        req.stored_results = .{ .context = @ptrCast(&unused), .read_fn = readStoredAnswersForTest };
        var fake = FakeStream{ .outcomes = &.{ .read_prior, .proven_caution, .proven_caution } };
        var outcome = try reviewGatewayWithStream(alloc, input, req, @ptrCast(&fake), FakeStream.execute);
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .valid and outcome.valid.decision == .caution);
        try std.testing.expectEqual(@as(usize, 3), fake.calls);
        for (fake.records[0..fake.record_count]) |rec| {
            try expectOptStr("team-review", rec.team());
            try expectOptStr("child_sub_9", rec.sessionId());
            try expectOptTrace(expected_trace, rec.agentTrace());
        }
        const bytes = try trace.finish(alloc, 256 * 1024);
        defer alloc.free(bytes);
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, bytes, "event=auto_review_transport_start "));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "event=auto_review_confirm_start "));
    }
}

test "permission reviewer session id and trace headers fuzz" {
    const alloc = std.testing.allocator;
    const seeds = [_]u64{
        0x2026_0101_a1b2_c3d4,
        0x2026_0202_5e6f_7081,
        0x2026_0303_9a8b_7c6d,
        0x2026_0404_dead_beef,
    };
    const exact_128: [128]u8 = @splat('a');
    const over_129: [129]u8 = @splat('b');
    const presets = [_]?[]const u8{
        null,
        "",
        "   ",
        "\t",
        "has space",
        "has/slash",
        "a\r\nb",
        "\x00",
        "\xff\xfe",
        "utf8-λ-cafe",
        &exact_128,
        &over_129,
    };
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:- /";

    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        for (0..48) |iter| {
            errdefer std.debug.print("failed seed=0x{x} iter={d}\n", .{ seed, iter });
            var sid_buf: [64]u8 = undefined;
            const session_id: ?[]const u8 = if (rng.boolean())
                presets[rng.uintLessThan(usize, presets.len)]
            else blk: {
                const len = 1 + rng.uintLessThan(usize, sid_buf.len);
                for (sid_buf[0..len]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
                break :blk sid_buf[0..len];
            };
            const parent_id: ?[]const u8 = presets[rng.uintLessThan(usize, presets.len)];
            const agent_trace: ?stream_provider.AgentTrace = switch (rng.uintLessThan(u8, 3)) {
                0 => null,
                1 => .{ .kind = .main, .parent_session_id = parent_id },
                else => .{ .kind = .subagent, .parent_session_id = parent_id },
            };

            // 1. Check gateway_client.agentTraceHeaders invariants.
            var hdr_buf: [gateway_client.agent_trace_headers_max]std.http.Header = undefined;
            const headers = gateway_client.agentTraceHeaders(&hdr_buf, session_id, agent_trace);
            try std.testing.expect(headers.len <= gateway_client.agent_trace_headers_max);
            var seen_tid: ?[]const u8 = null;
            var seen_kind: ?[]const u8 = null;
            var seen_parent: ?[]const u8 = null;
            for (headers, 0..) |h, i| {
                for (headers[0..i]) |prev| try std.testing.expect(!std.ascii.eqlIgnoreCase(prev.name, h.name));
                try std.testing.expect(std.mem.findScalar(u8, h.value, '\r') == null);
                try std.testing.expect(std.mem.findScalar(u8, h.value, '\n') == null);
                if (std.ascii.eqlIgnoreCase(h.name, "x-ai-trace-id")) seen_tid = h.value;
                if (std.ascii.eqlIgnoreCase(h.name, "x-ai-trace-kind")) seen_kind = h.value;
                if (std.ascii.eqlIgnoreCase(h.name, "x-ai-parent-trace-id")) seen_parent = h.value;
            }
            const expect_tid = if (session_id) |id| if (isExpectedGatewayTraceId(id)) id else null else null;
            try expectOptStr(expect_tid, seen_tid);
            const expect_kind = if (agent_trace) |t| @tagName(t.kind) else null;
            try expectOptStr(expect_kind, seen_kind);
            const expect_parent = if (agent_trace) |t|
                if (t.kind == .subagent)
                    if (t.parent_session_id) |p| if (isExpectedGatewayTraceId(p)) p else null else null
                else
                    null
            else
                null;
            try expectOptStr(expect_parent, seen_parent);

            // 2. Check reviewGatewayWithStream forwarding and trace counts.
            const mode = rng.uintLessThan(u8, 4);
            const refused = mode == 3;
            const outcomes: []const FakeOutcome = switch (mode) {
                0 => &.{.valid},
                1 => &.{ .proven_caution, .proven_caution },
                2 => &.{.unproven_caution},
                else => &.{.valid},
            };
            var fake = FakeStream{ .outcomes = outcomes };
            var trace = try debug_trace.TestTraceFile.start(alloc, "reviewer-fuzz.log", "permission");
            defer trace.deinit(alloc);
            var outcome = try reviewGatewayWithStream(alloc, .{
                .credential = "tok_test_123",
                .credential_source = if (refused) .chatgpt_subscription else .ai_gateway_api_key,
                .account_id = "acct-other",
                .tenant = "team-review",
                .session_id = session_id,
                .agent_trace = agent_trace,
                .endpoint = "https://example.test/chat",
            }, testRequest(), @ptrCast(&fake), FakeStream.execute);
            defer outcome.deinit(alloc);
            if (refused) {
                try std.testing.expectEqual(@as(usize, 0), fake.calls);
            } else {
                const expected_calls: usize = if (mode == 1) 2 else 1;
                try std.testing.expectEqual(expected_calls, fake.calls);
                for (fake.records[0..fake.record_count]) |rec| {
                    try expectOptStr("team-review", rec.team());
                    try expectOptStr(session_id, rec.sessionId());
                    try expectOptTrace(agent_trace, rec.agentTrace());
                }
            }
            const bytes = try trace.finish(alloc, 256 * 1024);
            defer alloc.free(bytes);
            try std.testing.expectEqual(fake.calls, std.mem.count(u8, bytes, "event=auto_review_transport_start "));
            const expected_refused: usize = if (refused) 1 else 0;
            try std.testing.expectEqual(expected_refused, std.mem.count(u8, bytes, "event=auto_review_refused "));
        }
    }
}
