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

const Allocator = std.mem.Allocator;

const single_transport_attempt: usize = 1;
const reviewer_model = "openai/gpt-5.6-luna";

const StreamFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    ?[]const u8,
    []const u8,
    usize,
    []const u8,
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
    chat_url: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The session's routing; the review sends what a side request sends.
    routing: model_capabilities.GatewayRouting = .{},
    /// Optional reasoning effort resolved for the selected reviewer model.
    reasoning: ?types.ReasoningEffort = null,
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
    // skips `Classifier.withProvider` (R4.8). The Jev route below can send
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
        .chat_url = input.endpoint,
        .cancel_flag = input.cancel_flag,
        .routing = input.gateway_routing,
        .reasoning = reviewerReasoning(input.available_capabilities, selected),
        .stream_ctx = stream_ctx,
        .stream_fn = stream_fn,
    }, alloc, request, selected);
}

/// Turns reasoning off when the selected AI Gateway reviewer model lists
/// `none`; otherwise omits the field so the provider keeps its default.
fn reviewerReasoning(
    lookup: ?permission_auto_classifier.AvailableLookup,
    model: []const u8,
) ?types.ReasoningEffort {
    const available = lookup orelse return null;
    const lowest = model_capabilities.lowestReasoningEffort(available.lookup(model)) orelse return null;
    return if (lowest.eql(.literal("none"))) lowest else null;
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
            .reasoning = config.reasoning,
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
        config.api_key orelse "",
        config.team,
        model,
        single_transport_attempt,
        config.chat_url,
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
    api_key: []const u8,
    team: ?[]const u8,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
    deadline: std.Io.Clock.Timestamp,
    delivery: *gateway_client.DeliveryCertainty,
    cancel_flag: *std.atomic.Value(bool),
) !gateway_client.StreamResult {
    const stream_ctx: *const ReviewerStreamContext = @ptrCast(@alignCast(raw_ctx));
    return gateway_client.streamGatewayRequiredToolCompletionBounded(
        alloc,
        .{
            .api_key = if (api_key.len > 0) api_key else null,
            .team = team,
            .model = model,
            .retry_count = retry_count,
            .chat_url = chat_url,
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
    malformed,
    transient_error,
    permanent_error,
    ambiguous_error,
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
    reasoning_seen: enum { absent, none, other } = .absent,
    deadlines: [2]?std.Io.Clock.Timestamp = .{ null, null },

    fn execute(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        _: []const u8,
        _: ?[]const u8,
        model: []const u8,
        retry_count: usize,
        _: []const u8,
        payload: []const u8,
        deadline: std.Io.Clock.Timestamp,
        delivery: *gateway_client.DeliveryCertainty,
        _: *std.atomic.Value(bool),
    ) anyerror!gateway_client.StreamResult {
        const self: *FakeStream = @ptrCast(@alignCast(raw_ctx));
        if (self.calls < self.deadlines.len) self.deadlines[self.calls] = deadline;
        self.saw_single_attempt_only = self.saw_single_attempt_only and retry_count == 1;
        self.saw_expected_model_only = self.saw_expected_model_only and std.mem.eql(u8, model, self.expected_model);
        self.saw_required_tool_payload = self.saw_required_tool_payload and
            std.mem.find(u8, payload, "permission_decision") != null;
        self.saw_read_tool = self.saw_read_tool or std.mem.find(u8, payload, "\"name\":\"read_prior_result\"") != null;
        if (std.mem.find(u8, payload, "\"reasoning\":") != null) {
            self.reasoning_seen = if (std.mem.find(u8, payload, "\"reasoning\":\"none\"") != null) .none else .other;
        }
        if (self.calls == 0) self.first_offers_decision = std.mem.find(u8, payload, "\"name\":\"permission_decision\"") != null;
        const outcome = self.outcomes[@min(self.calls, self.outcomes.len - 1)];
        self.calls += 1;
        return switch (outcome) {
            .valid => validStream(alloc),
            .malformed => malformedStream(alloc),
            .transient_error => error.ConnectionResetByPeer,
            .permanent_error => error.AccessDenied,
            .ambiguous_error => {
                delivery.markPossiblySent();
                return error.ConnectionResetByPeer;
            },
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

test "gateway reviewer sends reasoning none only when the selected model lists none" {
    const alloc = std.testing.allocator;
    const e = types.ReasoningEffort.literal;
    const Lookup = struct {
        queried: ?[]const u8 = null,

        fn available(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.queried = model;
            if (std.mem.eql(u8, model, reviewer_model)) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("high"), e("low"), e("none") }) };
            }
            if (std.mem.eql(u8, model, "openai/gpt-5")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("none"), e("low") }) };
            }
            if (std.mem.eql(u8, model, "zai/glm-5.3")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("low"), e("high") }) };
            }
            if (std.mem.eql(u8, model, "openai/minimal-only")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("minimal"), e("low") }) };
            }
            if (std.mem.eql(u8, model, "deepseek/deepseek-v4.1-flash")) {
                return .{ .reasoning_efforts = .fromSlice(&.{ e("low"), e("high") }) };
            }
            return .{};
        }
    };

    const cases = [_]struct {
        override: []const u8,
        with_lookup: bool,
        expected_model: []const u8,
        expect_none: bool,
    }{
        .{ .override = "", .with_lookup = true, .expected_model = reviewer_model, .expect_none = true },
        .{ .override = "zai/glm-5.3", .with_lookup = true, .expected_model = "zai/glm-5.3", .expect_none = false },
        .{ .override = "openai/minimal-only", .with_lookup = true, .expected_model = "openai/minimal-only", .expect_none = false },
        .{ .override = "", .with_lookup = false, .expected_model = reviewer_model, .expect_none = false },
    };
    for (cases) |case| {
        var lookup_state: Lookup = .{};
        const lookup: ?permission_auto_classifier.AvailableLookup = if (case.with_lookup)
            .{ .context = @ptrCast(&lookup_state), .available_fn = Lookup.available }
        else
            null;
        var fake = FakeStream{ .outcomes = &.{.valid}, .expected_model = case.expected_model };
        var outcome = try reviewGatewayWithStream(alloc, .{
            .credential = "tok_test_123",
            .credential_source = .ai_gateway_api_key,
            .endpoint = "https://example.test/chat",
            .reviewer_model = case.override,
            .available_capabilities = lookup,
        }, testRequest(), @ptrCast(&fake), FakeStream.execute);
        defer outcome.deinit(alloc);
        try std.testing.expect(outcome == .valid);
        try std.testing.expect(fake.saw_expected_model_only);
        if (case.with_lookup) {
            try std.testing.expectEqualStrings(case.expected_model, lookup_state.queried.?);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), lookup_state.queried);
        }
        const expected_seen: @TypeOf(fake.reasoning_seen) = if (case.expect_none) .none else .absent;
        try std.testing.expectEqual(expected_seen, fake.reasoning_seen);
    }

    // Token Pass switches selected model from default `reviewer_model` (lists
    // `none`) to `deepseek/deepseek-v4.1-flash` (does not): resolve on the
    // selected model, never the pre-switch default.
    var team: token_pass.Team = .{ .has_pass = true };
    for ([_][]const u8{ "zai/glm-5.3", "deepseek/deepseek-v4.1-flash" }) |id| try std.testing.expect(team.models.add(id));
    const selected = selectedReviewerModel("", "zai/glm-5.3", &team);
    var tp_lookup: Lookup = .{};
    try std.testing.expectEqual(
        @as(?types.ReasoningEffort, null),
        reviewerReasoning(.{ .context = @ptrCast(&tp_lookup), .available_fn = Lookup.available }, selected),
    );
    try std.testing.expectEqualStrings("deepseek/deepseek-v4.1-flash", tp_lookup.queried.?);
}

test "fuzz gateway reviewer reasoning selection and request invariants" {
    const builtin_gateway = @import("../gateway.zig");
    const model_catalog = @import("../../core/gateway/model_catalog.zig");
    const model_catalog_metadata = @import("../../core/gateway/model_catalog_metadata.zig");

    const alloc = std.testing.allocator;
    const e = types.ReasoningEffort.literal;
    const none_effort = comptime e("none");
    const tp_review_model = "deepseek/deepseek-v4.1-flash";
    const model_pool = comptime [_][]const u8{
        reviewer_model,
        tp_review_model,
        "zai/glm-5.3",
        "openai/gpt-5",
        "openai/gpt-6.1-sol",
        "anthropic/claude-haiku-5.5",
        "alibaba/qwen3.8-max",
        "amazon/nova-pro",
        "google/gemini-4-neon",
        "missing/model",
    };
    const override_pool = [_][]const u8{
        "",
        reviewer_model,
        tp_review_model,
        "zai/glm-5.3",
        "openai/gpt-5",
        "openai/gpt-6.1-sol",
        "anthropic/claude-haiku-5.5",
        "alibaba/qwen3.8-max",
        "amazon/nova-pro",
        "google/gemini-4-neon",
        "missing/model",
        "typesafeai/jev",
        "typesafe-ai/jev",
        " typesafeai/jev ",
        "\ttypesafe-ai/jev\n",
    };
    const token_pool = comptime [_]types.ReasoningEffort{
        none_effort,
        e("minimal"),
        e("low"),
        e("medium"),
        e("high"),
        e("xhigh"),
        e("max"),
        e("NONE"),
        e("None"),
        e("NoNe"),
        e("fast"),
        e("deep"),
        e("custom-1"),
        .auto,
    };
    const routing_order = [_][]const u8{ "azure", "anthropic" };
    const tools_json = "[{\"type\":\"function\",\"name\":\"permission_decision\",\"description\":\"Decide\",\"inputSchema\":{\"type\":\"object\"}}]";
    const instructions = comptime [_]types.ChatMessage{
        .{ .role = .system, .content = "Review the pending call.", .cache_breakpoint = true },
        .{ .role = .system, .content = "Review policy details." },
    };
    const messages = comptime [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "shell", .arguments_json = "{}" }} },
    };

    const Helpers = struct {
        fn hasNone(caps: model_capabilities.Capabilities) bool {
            for (caps.reasoning_efforts.slice()) |opt| {
                if (opt.eql(none_effort)) return true;
            }
            return false;
        }

        fn indexOfModel(id: []const u8) ?usize {
            for (model_pool, 0..) |candidate, idx| {
                if (std.mem.eql(u8, candidate, id)) return idx;
            }
            return null;
        }

        fn isJevOracle(model: []const u8) bool {
            const trimmed = std.mem.trim(u8, model, " \t\r\n");
            return std.mem.eql(u8, trimmed, "typesafeai/jev") or std.mem.eql(u8, trimmed, "typesafe-ai/jev");
        }

        fn randomCapabilities(rng: std.Random) model_capabilities.Capabilities {
            const shape = rng.uintLessThan(usize, 14);
            return switch (shape) {
                0 => .{},
                1 => .{ .supports_reasoning = true },
                2 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ none_effort, e("low"), e("high") }) },
                3 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("high"), e("low"), none_effort }) },
                4 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("max"), e("xhigh"), e("high"), e("medium"), e("low"), e("minimal"), none_effort }) },
                5 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("low"), none_effort, e("low"), none_effort, e("high") }) },
                6 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("minimal"), e("low") }) },
                7 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("low"), e("high") }) },
                8 => .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ e("NONE"), e("None"), e("NoNe"), e("fast"), .auto }) },
                9 => blk: {
                    var wide: [types.ReasoningEffort.max_options + 1]types.ReasoningEffort = @splat(e("low"));
                    wide[types.ReasoningEffort.max_options] = none_effort;
                    break :blk .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&wide) };
                },
                else => blk: {
                    const count = rng.uintLessThan(usize, types.ReasoningEffort.max_options + 1);
                    var buf: [types.ReasoningEffort.max_options]types.ReasoningEffort = undefined;
                    for (0..count) |slot| {
                        buf[slot] = token_pool[rng.uintLessThan(usize, token_pool.len)];
                    }
                    break :blk .{
                        .supports_reasoning = count > 0 or rng.boolean(),
                        .reasoning_efforts = .fromSlice(buf[0..count]),
                    };
                },
            };
        }

        fn checkBuildInvariants(
            gpa: Allocator,
            model: []const u8,
            reasoning: ?types.ReasoningEffort,
            routing: model_capabilities.GatewayRouting,
            expect_none: bool,
            deadline: std.Io.Clock.Timestamp,
            cancel: *std.atomic.Value(bool),
        ) !void {
            var config: GatewayConfig = .{
                .api_key = null,
                .chat_url = "",
                .routing = routing,
                .reasoning = reasoning,
            };
            const body = try buildGatewayReview(
                @ptrCast(&config),
                gpa,
                model,
                tools_json,
                &instructions,
                &messages,
                &.{},
                "call",
                deadline,
                cancel,
            );
            defer gpa.free(body);

            const reasoning_count = std.mem.count(u8, body, "\"reasoning\":");
            try std.testing.expectEqual(@as(usize, if (expect_none) 1 else 0), reasoning_count);
            try std.testing.expectEqual(expect_none, std.mem.find(u8, body, "\"reasoning\":\"none\"") != null);
            try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":2048") != null);
            try std.testing.expect(std.mem.find(u8, body, "\"toolChoice\":{\"type\":\"required\"}") != null);
            try std.testing.expect(std.mem.find(u8, body, "\"name\":\"permission_decision\"") != null);
            try std.testing.expect(std.mem.find(u8, body, "\"caching\"") == null);
            try std.testing.expect(std.mem.find(u8, body, "\"order\":") == null);
            try std.testing.expectEqual(routing.restricts(), std.mem.find(u8, body, "\"only\":[\"azure\",\"anthropic\"]") != null);

            switch (vercel_model_policy.cacheMarkers(model)) {
                .openai => {
                    try std.testing.expect(std.mem.find(u8, body, "\"promptCacheOptions\":{\"mode\":\"explicit\"}") != null);
                    try std.testing.expect(std.mem.find(u8, body, "\"promptCacheBreakpoint\":{\"mode\":\"explicit\"}") != null);
                },
                .anthropic => {
                    try std.testing.expect(std.mem.find(u8, body, "\"promptCacheOptions\"") == null);
                    try std.testing.expect(std.mem.find(u8, body, "\"cacheControl\":{\"type\":\"ephemeral\"}") != null);
                },
                .bedrock => {
                    try std.testing.expect(std.mem.find(u8, body, "\"promptCacheOptions\"") == null);
                    try std.testing.expect(std.mem.find(u8, body, "\"cachePoint\":{\"type\":\"default\"}") != null);
                },
                .none => {
                    try std.testing.expect(std.mem.find(u8, body, "\"promptCacheOptions\"") == null);
                    try std.testing.expect(std.mem.find(u8, body, "promptCacheBreakpoint") == null);
                    try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
                    try std.testing.expect(std.mem.find(u8, body, "cachePoint") == null);
                },
            }
            const expected_systems: usize = if (vercel_model_policy.singleSystemMessage(model)) 1 else 2;
            try std.testing.expectEqual(expected_systems, std.mem.count(u8, body, "{\"role\":\"system\""));
        }
    };

    const MapLookup = struct {
        entries: *const [model_pool.len]model_capabilities.Capabilities,
        calls: usize = 0,
        queried: ?[]const u8 = null,

        fn available(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.queried = model;
            if (Helpers.indexOfModel(model)) |idx| return self.entries[idx];
            // Advertise `none` for unlisted IDs (including Jev aliases) so a
            // skipped early return would emit `none` and fail the assertion.
            return .{ .reasoning_efforts = .fromSlice(&.{none_effort}) };
        }
    };

    const CatalogLookup = struct {
        entries: []const model_catalog.ModelCatalogEntry,
        fallback_with_none: bool,
        calls: usize = 0,
        queried: ?[]const u8 = null,

        fn available(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.queried = model;
            var fallback = vercel_model_policy.capabilitiesForModel(model);
            if (self.fallback_with_none) {
                fallback.reasoning_efforts = .fromSlice(&.{none_effort});
            }
            if (model_catalog.findEntry(self.entries, model)) |entry| {
                return model_capabilities.mergeCapabilities(
                    fallback,
                    model_catalog_metadata.fromCatalogEntry(entry.*),
                );
            }
            return fallback;
        }
    };

    token_pass_team.clear();
    defer token_pass_team.clear();

    var prng = std.Random.DefaultPrng.init(0x7332_c0de_2026);
    const random = prng.random();
    var cancel = std.atomic.Value(bool).init(false);
    var pre_cancelled = std.atomic.Value(bool).init(true);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(60_000),
    });

    // Phase 1: 1,000 fixed-seed iterations over Token Pass team sets, overrides,
    // session models, null vs non-null lookups, reasoning effort shapes,
    // `reviewerReasoning`, `buildGatewayReview`, and sampled `reviewGatewayWithStream`.
    var jev_stream_checks: usize = 0;
    for (0..1_000) |iter| {
        var caps_table: [model_pool.len]model_capabilities.Capabilities = undefined;
        for (0..model_pool.len) |idx| {
            caps_table[idx] = Helpers.randomCapabilities(random);
        }

        var team: token_pass.Team = .{ .has_pass = random.boolean() };
        var tp_flags: [model_pool.len]bool = @splat(false);
        for (model_pool, 0..) |id, idx| {
            if (random.boolean()) {
                try std.testing.expect(team.models.add(id));
                tp_flags[idx] = true;
            }
        }

        const override = if (random.boolean())
            ""
        else
            override_pool[random.uintLessThan(usize, override_pool.len)];
        const session_idx = random.uintLessThan(usize, model_pool.len);
        const session_model = model_pool[session_idx];
        const with_lookup = random.uintLessThan(usize, 5) != 0;
        const routing: model_capabilities.GatewayRouting = .{
            .order = if (random.boolean()) &routing_order else &.{},
            .strict = random.boolean(),
        };

        const tp_review_idx = Helpers.indexOfModel(tp_review_model).?;
        const expected_selected = if (override.len > 0)
            override
        else if (team.has_pass and tp_flags[session_idx] and tp_flags[tp_review_idx])
            tp_review_model
        else
            reviewer_model;
        const selected = selectedReviewerModel(override, session_model, &team);
        try std.testing.expectEqualStrings(expected_selected, selected);

        const is_jev = Helpers.isJevOracle(selected);
        try std.testing.expectEqual(is_jev, typesafe_permission_reviewer.isJevModelId(selected));

        const selected_has_none = if (Helpers.indexOfModel(selected)) |idx|
            Helpers.hasNone(caps_table[idx])
        else
            true;
        const expect_none = with_lookup and !is_jev and selected_has_none;

        if (!is_jev) {
            var lookup_state: MapLookup = .{ .entries = &caps_table };
            const lookup: ?permission_auto_classifier.AvailableLookup = if (with_lookup)
                .{ .context = @ptrCast(&lookup_state), .available_fn = MapLookup.available }
            else
                null;
            const got = reviewerReasoning(lookup, selected);
            try std.testing.expectEqual(@as(usize, if (with_lookup) 1 else 0), lookup_state.calls);
            if (with_lookup) {
                try std.testing.expectEqualStrings(selected, lookup_state.queried.?);
            } else {
                try std.testing.expectEqual(@as(?[]const u8, null), lookup_state.queried);
            }
            if (expect_none) {
                const eff = got orelse return error.TestUnexpectedResult;
                try std.testing.expect(eff.eql(none_effort));
                try std.testing.expectEqualStrings("none", eff.gatewayValue().?);
            } else {
                try std.testing.expectEqual(@as(?types.ReasoningEffort, null), got);
            }
            try Helpers.checkBuildInvariants(alloc, selected, got, routing, expect_none, deadline, &cancel);
        }

        if (iter % 8 == 0 or (is_jev and jev_stream_checks < 24)) {
            if (is_jev) jev_stream_checks += 1;
            var entries: [model_pool.len]model_catalog.ModelCatalogEntry = undefined;
            var entry_count: usize = 0;
            for (model_pool, 0..) |id, idx| {
                if (!tp_flags[idx]) continue;
                entries[entry_count] = .{
                    .id = @constCast(id),
                    .model_type = @constCast("language"),
                    .token_pass = true,
                };
                entry_count += 1;
            }
            token_pass_team.clear();
            token_pass_team.publishAnswer(if (team.has_pass) .has_pass else .no_pass, true);
            token_pass_team.publishCatalog(entries[0..entry_count]);

            var lookup_state: MapLookup = .{ .entries = &caps_table };
            const lookup: ?permission_auto_classifier.AvailableLookup = if (with_lookup)
                .{ .context = @ptrCast(&lookup_state), .available_fn = MapLookup.available }
            else
                null;
            var fake = FakeStream{ .outcomes = &.{.valid}, .expected_model = selected };
            var req = testRequest();
            req.review_turn.model = session_model;
            const input: permission_auto_classifier.ProviderInput = .{
                .credential = "tok_test_123",
                .credential_source = .ai_gateway_api_key,
                .endpoint = "https://example.test/chat",
                .reviewer_model = override,
                .gateway_routing = routing,
                .available_capabilities = lookup,
                // Pre-cancel Jev reviews so a host with TYPESAFE_API_KEY set
                // returns `error.Cancelled` without attempting network I/O.
                .cancel_flag = if (is_jev) &pre_cancelled else &cancel,
            };
            if (is_jev) {
                if (reviewGatewayWithStream(alloc, input, req, @ptrCast(&fake), FakeStream.execute)) |outcome| {
                    var owned = outcome;
                    defer owned.deinit(alloc);
                    try std.testing.expectEqual(
                        permission_auto_classifier.ParseOutcome{ .invalid = .transport_unconfigured },
                        owned,
                    );
                } else |err| {
                    try std.testing.expect(err == error.Cancelled);
                }
                try std.testing.expectEqual(@as(usize, 0), fake.calls);
                try std.testing.expectEqual(@as(usize, 0), lookup_state.calls);
            } else {
                var outcome = try reviewGatewayWithStream(alloc, input, req, @ptrCast(&fake), FakeStream.execute);
                defer outcome.deinit(alloc);
                try std.testing.expect(outcome == .valid);
                try std.testing.expectEqual(@as(usize, 1), fake.calls);
                try std.testing.expect(fake.saw_expected_model_only);
                try std.testing.expect(fake.saw_required_tool_payload);
                try std.testing.expectEqual(@as(usize, if (with_lookup) 1 else 0), lookup_state.calls);
                if (with_lookup) {
                    try std.testing.expectEqualStrings(selected, lookup_state.queried.?);
                }
                const expected_seen: @TypeOf(fake.reasoning_seen) = if (expect_none) .none else .absent;
                try std.testing.expectEqual(expected_seen, fake.reasoning_seen);
            }
        }
    }

    // Phase 2: 200 fixed-seed `/models` JSON payloads parsed through the real
    // gateway catalog parser and metadata merger.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const raw_json_tokens = [_]struct { json: []const u8, accepted: bool, is_none: bool }{
        .{ .json = "\"none\"", .accepted = true, .is_none = true },
        .{ .json = "\"minimal\"", .accepted = true, .is_none = false },
        .{ .json = "\"low\"", .accepted = true, .is_none = false },
        .{ .json = "\"medium\"", .accepted = true, .is_none = false },
        .{ .json = "\"high\"", .accepted = true, .is_none = false },
        .{ .json = "\"xhigh\"", .accepted = true, .is_none = false },
        .{ .json = "\"max\"", .accepted = true, .is_none = false },
        .{ .json = "\"NONE\"", .accepted = true, .is_none = false },
        .{ .json = "\"None\"", .accepted = true, .is_none = false },
        .{ .json = "\"fast\"", .accepted = true, .is_none = false },
        .{ .json = "\"auto\"", .accepted = false, .is_none = false },
        .{ .json = "\"default\"", .accepted = false, .is_none = false },
        .{ .json = "\"adaptive\"", .accepted = false, .is_none = false },
        .{ .json = "\"bad value\"", .accepted = false, .is_none = false },
        .{ .json = "7", .accepted = false, .is_none = false },
        .{ .json = "null", .accepted = false, .is_none = false },
    };

    for (0..200) |_| {
        out.clearRetainingCapacity();
        var order: [model_pool.len]usize = undefined;
        for (0..model_pool.len) |i| order[i] = i;
        var i: usize = model_pool.len;
        while (i > 1) {
            i -= 1;
            const j = random.uintLessThan(usize, i + 1);
            std.mem.swap(usize, &order[i], &order[j]);
        }
        const entry_count = random.uintLessThan(usize, model_pool.len + 1);

        var in_catalog: [model_pool.len]bool = @splat(false);
        var catalog_has_none: [model_pool.len]bool = @splat(false);
        var catalog_tp: [model_pool.len]bool = @splat(false);

        try out.writer.writeAll("{\"object\":\"list\",\"data\":[");
        for (0..entry_count) |pos| {
            if (pos > 0) try out.writer.writeByte(',');
            const idx = order[pos];
            const id = model_pool[idx];
            try out.writer.writeAll("{\"id\":\"");
            try out.writer.writeAll(id);
            try out.writer.writeByte('"');

            const type_kind = random.uintLessThan(usize, 6);
            var kept = true;
            switch (type_kind) {
                0 => try out.writer.writeAll(",\"type\":\"language\""),
                1 => try out.writer.writeAll(",\"type\":\"router\""),
                2 => try out.writer.writeAll(",\"type\":\"virtual\""),
                3 => {},
                4 => {
                    try out.writer.writeAll(",\"type\":\"embedding\"");
                    kept = false;
                },
                else => {
                    try out.writer.writeAll(",\"type\":\"image\"");
                    kept = false;
                },
            }

            const tp = random.boolean();
            if (tp) try out.writer.writeAll(",\"token_pass\":true");

            var entry_has_none = false;
            const opt_kind = random.uintLessThan(usize, 17);
            switch (opt_kind) {
                0 => {},
                1 => try out.writer.writeAll(",\"reasoning_options\":null"),
                2 => try out.writer.writeAll(",\"reasoning_options\":[]"),
                3 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"toggle\"}]"),
                4 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"toggle\",\"values\":[\"none\"]}]"),
                5 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"budget_tokens\",\"min\":1,\"max\":1024}]"),
                6 => {
                    try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"none\"]}]");
                    entry_has_none = true;
                },
                7 => {
                    try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"none\",\"low\",\"high\"]}]");
                    entry_has_none = true;
                },
                8 => {
                    try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"max\",\"xhigh\",\"high\",\"medium\",\"low\",\"minimal\",\"none\"]}]");
                    entry_has_none = true;
                },
                9 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"minimal\",\"low\"]}]"),
                10 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"low\",\"high\"]}]"),
                11 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"NONE\",\"None\",\"NoNe\",\"auto\",\"default\",\"adaptive\",\"fast\"]}]"),
                12 => {
                    try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[");
                    for (0..types.ReasoningEffort.max_options) |slot| {
                        if (slot > 0) try out.writer.writeByte(',');
                        try out.writer.writeAll("\"low\"");
                    }
                    try out.writer.writeAll(",\"none\"]}]");
                },
                13 => try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[\"low\"]},{\"type\":\"effort\",\"values\":[\"none\"]}]"),
                14 => {
                    try out.writer.writeAll(",\"reasoning_options\":[42,{\"type\":\"toggle\"},{\"type\":\"effort\",\"values\":[\"bad value\",7,null,\"auto\",\"none\",\"low\"]}]");
                    entry_has_none = true;
                },
                15 => try out.writer.writeAll(",\"reasoning_options\":{\"type\":\"effort\",\"values\":[\"none\"]}"),
                else => {
                    try out.writer.writeAll(",\"reasoning_options\":[{\"type\":\"effort\",\"values\":[");
                    const val_count = random.uintLessThan(usize, types.ReasoningEffort.max_options + 5);
                    var accepted: usize = 0;
                    for (0..val_count) |slot| {
                        if (slot > 0) try out.writer.writeByte(',');
                        const tok = raw_json_tokens[random.uintLessThan(usize, raw_json_tokens.len)];
                        try out.writer.writeAll(tok.json);
                        if (accepted < types.ReasoningEffort.max_options and tok.accepted) {
                            if (tok.is_none) entry_has_none = true;
                            accepted += 1;
                        }
                    }
                    try out.writer.writeAll("]}]");
                },
            }
            try out.writer.writeByte('}');

            if (kept) {
                in_catalog[idx] = true;
                catalog_has_none[idx] = entry_has_none;
                catalog_tp[idx] = tp;
            }
        }
        try out.writer.writeAll("]}");

        var catalog = try builtin_gateway.parseModelCatalogForView(alloc, out.written(), .full);
        defer model_catalog.freeModelCatalog(alloc, &catalog);

        var team: token_pass.Team = .{ .has_pass = random.boolean() };
        for (catalog.items) |entry| {
            if (entry.token_pass) try std.testing.expect(team.models.add(entry.id));
        }
        const override = if (random.boolean())
            ""
        else
            override_pool[random.uintLessThan(usize, override_pool.len)];
        const session_idx = random.uintLessThan(usize, model_pool.len);
        const session_model = model_pool[session_idx];
        const selected = selectedReviewerModel(override, session_model, &team);
        if (Helpers.isJevOracle(selected)) continue;

        const tp_review_idx = Helpers.indexOfModel(tp_review_model).?;
        const expected_selected = if (override.len > 0)
            override
        else if (team.has_pass and catalog_tp[session_idx] and catalog_tp[tp_review_idx])
            tp_review_model
        else
            reviewer_model;
        try std.testing.expectEqualStrings(expected_selected, selected);

        const sel_idx = Helpers.indexOfModel(selected).?;
        const fallback_with_none = random.boolean();
        const with_lookup = random.uintLessThan(usize, 5) != 0;
        const expect_none = with_lookup and (if (in_catalog[sel_idx]) catalog_has_none[sel_idx] else fallback_with_none);

        var cat_lookup: CatalogLookup = .{
            .entries = catalog.items,
            .fallback_with_none = fallback_with_none,
        };
        const lookup: ?permission_auto_classifier.AvailableLookup = if (with_lookup)
            .{ .context = @ptrCast(&cat_lookup), .available_fn = CatalogLookup.available }
        else
            null;
        const got = reviewerReasoning(lookup, selected);
        try std.testing.expectEqual(@as(usize, if (with_lookup) 1 else 0), cat_lookup.calls);
        if (with_lookup) {
            try std.testing.expectEqualStrings(selected, cat_lookup.queried.?);
        }
        if (expect_none) {
            const eff = got orelse return error.TestUnexpectedResult;
            try std.testing.expect(eff.eql(none_effort));
        } else {
            try std.testing.expectEqual(@as(?types.ReasoningEffort, null), got);
        }
        try Helpers.checkBuildInvariants(
            alloc,
            selected,
            got,
            .{ .order = if (random.boolean()) &routing_order else &.{}, .strict = random.boolean() },
            expect_none,
            deadline,
            &cancel,
        );
    }
}
