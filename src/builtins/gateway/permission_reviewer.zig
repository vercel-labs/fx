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
    rec: [8]struct { tb: [64]u8 = undefined, tl: ?usize = null, sb: [160]u8 = undefined, sl: ?usize = null, tk: ?stream_provider.AgentTrace.Kind = null, pb: [160]u8 = undefined, pl: ?usize = null } = @splat(.{}),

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
        const r = &self.rec[@min(self.calls, 7)];
        r.tl, r.sl, r.tk, r.pl = .{ if (config.team) |x| x.len else null, if (config.session_id) |x| x.len else null, if (config.agent_trace) |t| t.kind else null, if (config.agent_trace) |t| if (t.parent_session_id) |p| p.len else null else null };
        for ([_]struct { []u8, ?[]const u8 }{ .{ &r.tb, config.team }, .{ &r.sb, config.session_id }, .{ &r.pb, if (config.agent_trace) |t| t.parent_session_id else null } }) |p| if (p[1]) |x| @memcpy(p[0][0..x.len], x);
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
            .proven_caution => .{ .status = .ok, .completion = .{ .tool_calls = try types.dupeToolCallSlice(alloc, &.{.{ .id = "rc", .name = permission_auto_classifier.tool_name, .arguments_json = "{\"risk\":\"high\",\"decision\":\"caution\",\"category\":\"system_harm\",\"evidence\":\"glob_files\",\"rationale\":\"held\"}" }}), .finish_reason = .tool_calls } },
            .unproven_caution => .{ .status = .ok, .completion = .{ .tool_calls = try types.dupeToolCallSlice(alloc, &.{.{ .id = "ru", .name = permission_auto_classifier.tool_name, .arguments_json = "{\"risk\":\"high\",\"decision\":\"caution\",\"rationale\":\"none\"}" }}), .finish_reason = .tool_calls } },
            .read_prior => .{ .status = .ok, .completion = .{ .tool_calls = try types.dupeToolCallSlice(alloc, &.{.{ .id = "r1", .name = "read_prior_result", .arguments_json = "{\"handle\":\"answers-1\",\"start_byte\":1,\"byte_count\":100}" }}), .finish_reason = .tool_calls } },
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

test "gateway permission reviewer reuses one TCP connection across sequential reviews on side_call pool, forwards wire headers, retries, and fuzzes" {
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
    const cs = "data: {\"type\":\"tool-input-start\",\"id\":\"r2\",\"toolName\":\"permission_decision\"}\n\n" ++ "data: {\"type\":\"tool-call\",\"toolCallId\":\"r2\",\"toolName\":\"permission_decision\",\"input\":{\"risk\":\"high\",\"decision\":\"caution\",\"category\":\"system_harm\",\"evidence\":\"glob_files\",\"rationale\":\"held\"}}\n\n" ++ "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"tool-calls\"}}\n\n";
    const ca = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ cs.len, cs });
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(usize) = .init(0),
        served: std.atomic.Value(usize) = .init(0),
        failure: ?anyerror = null,
        cap: struct { caut: std.atomic.Value(bool) = .init(false), hb: [16][4096]u8 = undefined, hl: [16]usize = @splat(0) } = .{},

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
                    const slot, var pos: usize = .{ self.served.load(.acquire), 0 };
                    const prefix = "content-length:";
                    while (true) {
                        const line = reader.interface.takeDelimiterInclusive('\n') catch break :conn_loop;
                        if (line.len <= 2) break;
                        if (slot < 16) @memcpy(self.cap.hb[slot][pos..][0..@min(line.len, 4096 - pos)], line[0..@min(line.len, 4096 - pos)]);
                        pos = @min(4096, pos + line.len);
                        if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                            const raw = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
                            content_length = try std.fmt.parseInt(usize, raw, 10);
                        }
                    }
                    if (slot < 16) self.cap.hl[slot] = pos;
                    if (content_length > 0) reader.interface.discardAll(content_length) catch break :conn_loop;
                    try writer.interface.writeAll(if (self.cap.caut.load(.acquire)) ca else answer);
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
    var trace: ?debug_trace.TestTraceFile = null;
    defer if (trace) |*t| t.deinit(alloc);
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
    trace = try debug_trace.TestTraceFile.start(alloc, "reviewer-wire.log", "permission");
    const cases = [_]struct { cred: []const u8 = "tok_test_123", sid: ?[]const u8, tr: ?stream_provider.AgentTrace, caut: bool = false, rej: bool = false, auth: ?[]const u8 = "Bearer tok_test_123", esid: ?[]const u8 = null, tid: ?[]const u8 = null, kind: ?[]const u8 = null, par: ?[]const u8 = null }{ .{ .sid = "sess_main_1", .tr = .{ .kind = .main }, .esid = "sess_main_1", .tid = "sess_main_1", .kind = "main" }, .{ .sid = "child_sub_2", .tr = .{ .kind = .subagent, .parent_session_id = "parent_main_0" }, .esid = "child_sub_2", .tid = "child_sub_2", .kind = "subagent", .par = "parent_main_0" }, .{ .sid = "sess_caution_3", .tr = .{ .kind = .main }, .caut = true, .esid = "sess_caution_3", .tid = "sess_caution_3", .kind = "main" }, .{ .sid = null, .tr = .{ .kind = .main }, .kind = "main" }, .{ .sid = "", .tr = null }, .{ .sid = "has space", .tr = .{ .kind = .main }, .esid = "has space", .kind = "main" }, .{ .cred = "", .sid = "sess_empty_cred", .tr = .{ .kind = .main }, .auth = null, .esid = "sess_empty_cred", .tid = "sess_empty_cred", .kind = "main" }, .{ .sid = "bad\r\nx-injected: 1", .tr = .{ .kind = .main }, .rej = true } };
    for (cases) |c| {
        server.cap.caut.store(c.caut, .release);
        var o = try reviewGateway(null, alloc, .{ .credential = c.cred, .credential_source = .ai_gateway_api_key, .account_id = "acct-other", .tenant = "team-review", .session_id = c.sid, .agent_trace = c.tr, .endpoint = url, .cancel_flag = &cancel }, testRequest());
        defer o.deinit(alloc);
        try std.testing.expect(if (c.rej) o == .invalid else o == .valid and o.valid.decision == (if (c.caut) permission_auto_classifier.Decision.caution else .clear));
    }
    server.stopping.store(true, .seq_cst);
    thread.join();
    thread_joined = true;
    if (server.failure) |err| return err;
    try std.testing.expect(server.served.load(.seq_cst) == 12 and server.accepted.load(.seq_cst) == 9);
    var cur: usize, var arena: std.heap.ArenaAllocator, var u: u8 = .{ 4, .init(alloc), 0 };
    defer arena.deinit();
    for (cases) |c| for (0..@as(usize, if (c.rej) 0 else if (c.caut) 2 else 1)) |_| {
        defer cur += 1;
        try std.testing.expectEqualDeep([_]?[]const u8{ c.auth, "team-review", c.esid, c.esid, c.tid, c.kind, c.par, null }, [_]?[]const u8{ hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "authorization"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-vercel-ai-gateway-team"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-session-id"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-session-affinity"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-ai-trace-id"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-ai-trace-kind"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-ai-parent-trace-id"), hdrVal(server.cap.hb[cur][0..server.cap.hl[cur]], "x-injected") });
    };
    const tb = try trace.?.read(arena.allocator(), 256 * 1024);
    try std.testing.expect(std.mem.count(u8, tb, "event=auto_review_transport_start ") >= 8 and std.mem.count(u8, tb, "event=auto_review_transport result=completion ") == 8 and std.mem.count(u8, tb, "event=auto_review_confirm_start ") == 1 and std.mem.count(u8, tb, "event=auto_review_provider_selected ") == 0 and std.mem.count(u8, tb, "event=auto_review_typesafe_transport_start ") == 0);
    var pos = tb.len;
    const pre = [_]?[]const u8{ null, "", "   ", "\t", "has space", "has/slash", "a\r\nb", "\x00", "\xff\xfe", "utf8-λ-cafe", &@as([128]u8, @splat('a')), &@as([129]u8, @splat('b')) };
    for ([_]u64{ 0, 0x2026_0101_a1b2_c3d4, 0x2026_0202_5e6f_7081, 0x2026_0303_9a8b_7c6d, 0x2026_0404_dead_beef }) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        for (0..@as(usize, if (seed == 0) 2 else 48)) |iter| {
            var sb: [64]u8, var hb: [gateway_client.agent_trace_headers_max]std.http.Header, var seen: [3]?[]const u8 = .{ undefined, undefined, .{ null, null, null } };
            const sl, const tk, const m = .{ 1 + prng.random().uintLessThan(usize, 64), prng.random().uintLessThan(u8, 3), if (seed == 0) @as(u8, @intCast(4 + iter)) else prng.random().uintLessThan(u8, 4) };
            for (sb[0..sl]) |*b| b.* = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:- /"[prng.random().uintLessThan(usize, 68)];
            const sid: ?[]const u8, const par: ?[]const u8 = .{ if (seed == 0) "child_sub_9" else if (prng.random().boolean()) pre[prng.random().uintLessThan(usize, pre.len)] else @as([]const u8, sb[0..sl]), if (seed == 0) "parent_main_0" else pre[prng.random().uintLessThan(usize, pre.len)] };
            const at: ?stream_provider.AgentTrace = if (seed != 0 and tk == 0) null else .{ .kind = if (seed == 0 or tk == 2) .subagent else .main, .parent_session_id = par };
            const hs = gateway_client.agentTraceHeaders(&hb, sid, at);
            for (hs, 0..) |h, i| for (hs[0..i]) |p| try std.testing.expect(!std.ascii.eqlIgnoreCase(p.name, h.name));
            for (hs) |h| try std.testing.expect(std.mem.findScalar(u8, h.value, '\r') == null and std.mem.findScalar(u8, h.value, '\n') == null);
            for (hs) |h| seen = .{ if (std.ascii.eqlIgnoreCase(h.name, "x-ai-trace-id")) h.value else seen[0], if (std.ascii.eqlIgnoreCase(h.name, "x-ai-trace-kind")) h.value else seen[1], if (std.ascii.eqlIgnoreCase(h.name, "x-ai-parent-trace-id")) h.value else seen[2] };
            try std.testing.expectEqualDeep([_]?[]const u8{ if (sid) |x| if (okTid(x)) x else null else null, if (at) |t| @tagName(t.kind) else null, if (at) |t| if (t.kind == .subagent) (if (t.parent_session_id) |p| if (okTid(p)) p else null else null) else null else null }, seen);
            var req, var f: FakeStream = .{ testRequest(), .{ .outcomes = ([_][]const FakeOutcome{ &.{.valid}, &.{ .proven_caution, .proven_caution }, &.{.unproven_caution}, &.{.valid}, &.{ .transient_error, .valid }, &.{ .read_prior, .proven_caution, .proven_caution } })[m] } };
            req.prior_tool_results, req.stored_results = .{ if (m == 5) .{ .entries = &.{.{ .tool_call_id = "ask", .tool_name = "ask_user_question", .content = "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]", .user_answer = true, .stored_answers = .{ .handle = "answers-1", .read_handle = "answers-1", .bytes = "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]".len } }} } else .{}, .{ .context = @ptrCast(&u), .read_fn = readAns } };
            var o = try reviewGatewayWithStream(alloc, .{ .credential = "tok_test_123", .credential_source = if (m == 3) .chatgpt_subscription else .ai_gateway_api_key, .account_id = "acct-other", .tenant = "team-review", .session_id = sid, .agent_trace = at, .endpoint = "https://example.test/chat" }, req, @ptrCast(&f), FakeStream.execute);
            defer o.deinit(alloc);
            const rb, const w = .{ try trace.?.read(arena.allocator(), 4 * 1024 * 1024), ([_]usize{ 1, 2, 1, 0, 2, 3 })[m] };
            try std.testing.expect(hs.len <= hb.len and f.calls == w and (seed != 0 or (o == .valid and o.valid.decision == (if (m == 5) permission_auto_classifier.Decision.caution else .clear))) and std.mem.count(u8, rb[pos..], "event=auto_review_transport_start ") == w and std.mem.count(u8, rb[pos..], "event=auto_review_refused ") == @intFromBool(m == 3) and (seed != 0 or std.mem.count(u8, rb[pos..], "event=auto_review_confirm_start ") == @intFromBool(m == 5)));
            pos = rb.len;
            for (f.rec[0..w]) |r| try std.testing.expectEqualDeep([_]?[]const u8{ "team-review", sid, if (at) |t| t.parent_session_id else null }, [_]?[]const u8{ if (r.tl) |l| r.tb[0..l] else null, if (r.sl) |l| r.sb[0..l] else null, if (r.pl) |l| r.pb[0..l] else null });
            for (f.rec[0..w]) |r| try std.testing.expectEqual(@as(?stream_provider.AgentTrace.Kind, if (at) |t| t.kind else null), r.tk);
        }
    }
}
fn hdrVal(raw: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, raw, "\r\n");
    while (it.next()) |ln| if (std.mem.findScalar(u8, ln, ':')) |c| if (std.ascii.eqlIgnoreCase(ln[0..c], name)) return std.mem.trim(u8, ln[c + 1 ..], " \t");
    return null;
}
fn okTid(s: []const u8) bool {
    for (s) |b| if (!(std.ascii.isAlphanumeric(b) or std.mem.findScalar(u8, "._:-", b) != null)) return false;
    return s.len > 0 and s.len <= 128;
}
fn readAns(_: *anyopaque, a: Allocator, h: []const u8) anyerror![]u8 {
    return if (std.mem.eql(u8, h, "answers-1")) a.dupe(u8, "[{\"question\":\"Delete?\",\"answer\":\"Yes\"}]") else error.StoredResultMissing;
}
