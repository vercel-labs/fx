const std = @import("std");
const gateway_client = @import("../../gateway/client.zig");
const auth_runtime = @import("../../core/auth/auth_runtime.zig");
const credentials = @import("../../core/auth/credentials.zig");
const secret = @import("../../core/auth/secret.zig");
const gateway_endpoint = @import("../../core/gateway_endpoint/gateway_endpoint.zig");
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

const ReloadFn = *const fn (*anyopaque, Allocator, *const GatewayConfig, []const u8) Allocator.Error!?[]u8;

const ReviewerStreamContext = struct {
    shared_pool: ?*http_pool.HttpPool = null,
};

var default_stream_ctx: ReviewerStreamContext = .{};

const GatewayConfig = struct {
    api_key: ?[]const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    team: ?[]const u8 = null,
    chat_url: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The session's routing; the review sends what a side request sends.
    routing: model_capabilities.GatewayRouting = .{},
    stream_ctx: *anyopaque = @ptrCast(&default_stream_ctx),
    stream_fn: StreamFn = streamGatewayReviewer,
    reload_ctx: *anyopaque = @ptrCast(&default_stream_ctx),
    reload_fn: ReloadFn = reloadStoredGatewayToken,
    /// Set when the caller provides a `credential_refresher` that owns the
    /// single stored-then-forced renewal and adopts the refreshed key.
    has_credential_refresher: bool = false,
    /// Replacement token adopted after a 401 rotation, kept across follow-up
    /// retries in the same review and wiped in `reviewGatewayConfig` (R4.8).
    rotated_api_key: ?[]u8 = null,
    rotated_key_alloc: ?Allocator = null,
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
        .account_id = input.account_id,
        .team = input.tenant,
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
    local.rotated_key_alloc = alloc;
    local.has_credential_refresher = local.has_credential_refresher or request.review_turn.credential_refresher != null;
    defer if (local.rotated_api_key) |key| secret.zeroAndFree(alloc, key);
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

fn reloadStoredGatewayToken(_: *anyopaque, alloc: Allocator, config: *const GatewayConfig, rejected: []const u8) Allocator.Error!?[]u8 {
    return reloadStoredGatewayTokenWith(alloc, config, rejected, auth_runtime.storedReplacement);
}

fn reloadStoredGatewayTokenWith(
    alloc: Allocator,
    config: *const GatewayConfig,
    rejected: []const u8,
    stored_fn: *const fn (Allocator, auth_runtime.SharedSignIn, []const u8) Allocator.Error!?credentials.Credential,
) Allocator.Error!?[]u8 {
    if (config.credential_source == .host_managed) return null;
    if (config.credential_source == null or config.credential_source == credentials.gateway_endpoint_source) {
        if (gateway_endpoint.requestFile()) |name| {
            return gateway_endpoint.replacement(alloc, name, rejected) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
    }
    if (config.has_credential_refresher) return null;
    const sign_in = auth_runtime.SharedSignIn.forSource(config.credential_source, config.account_id, config.team) orelse return null;
    var stored = (try stored_fn(alloc, sign_in, rejected)) orelse return null;
    defer stored.deinit(alloc);
    return try alloc.dupe(u8, stored.token);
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

    const Attempt = struct {
        config: *const GatewayConfig,
        alloc: Allocator,
        model: []const u8,
        payload: []const u8,
        deadline: std.Io.Clock.Timestamp,
        cancel_flag: *std.atomic.Value(bool),
        delivery: gateway_client.DeliveryCertainty = gateway_client.DeliveryCertainty.init(),
        stream: ?gateway_client.StreamResult = null,

        fn call(raw: *anyopaque, token: ?[]const u8) anyerror!gateway_client.AuthCallOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.stream) |*prev| {
                prev.deinit(self.alloc);
                self.stream = null;
            }
            self.delivery = gateway_client.DeliveryCertainty.init();
            const result = try self.config.stream_fn(
                self.config.stream_ctx,
                self.alloc,
                token orelse "",
                self.config.team,
                self.model,
                single_transport_attempt,
                self.config.chat_url,
                self.payload,
                self.deadline,
                &self.delivery,
                self.cancel_flag,
            );
            self.stream = result;
            return if (result.status == .unauthorized) .unauthorized else .done;
        }

        fn reload(raw: *anyopaque, a: Allocator, rejected: []const u8) anyerror!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.config.reload_fn(self.config.reload_ctx, a, self.config, rejected);
        }
    };
    var attempt: Attempt = .{
        .config = config,
        .alloc = alloc,
        .model = model,
        .payload = payload,
        .deadline = deadline,
        .cancel_flag = cancel_flag,
    };
    defer if (attempt.stream) |*s| s.deinit(alloc);
    const active_key: ?[]const u8 = if (config.rotated_api_key) |key| key else config.api_key;
    var retry = gateway_client.executeWithAuthRetry(alloc, active_key, .{
        .ctx = @ptrCast(&attempt),
        .call_fn = Attempt.call,
        .reload_fn = Attempt.reload,
        .cancel_flag = cancel_flag,
    }) catch |err| return mapTransportError(err, attempt.delivery.load(), cancel_flag);
    defer retry.deinit(alloc);
    const key_alloc = config.rotated_key_alloc orelse alloc;
    // Keep any superseded rotated key alive until return so `active_key` stays
    // valid during error-body redaction below, then wipe and release it (R4.8).
    var prev_rotated: ?[]u8 = null;
    defer if (prev_rotated) |prev| secret.zeroAndFree(key_alloc, prev);
    if (retry.retry_token) |next| if (next.len > 0) {
        const duped = try key_alloc.dupe(u8, next);
        prev_rotated = config.rotated_api_key;
        config.rotated_api_key = duped;
    };
    var stream = attempt.stream orelse unreachable;
    attempt.stream = null;
    var stream_owned = true;
    defer if (stream_owned) stream.deinit(alloc);

    if (cancel_flag.load(.seq_cst)) {
        return .cancelled;
    }
    if (stream.status != .ok) {
        var failure = permission_auto_classifier.TransportFailure.ofHttpStatus(@backingInt(stream.status), stream.retry_after_seconds);
        // A refusal after 401 rotation can echo the original, prior rotated, or newly rotated key (R4.8).
        var key_slots: [3][]const u8 = undefined;
        var key_count: usize = 0;
        for ([_]?[]const u8{ config.api_key, active_key, retry.retry_token }) |maybe_key| {
            const key = maybe_key orelse continue;
            if (key.len == 0) continue;
            var seen = false;
            for (key_slots[0..key_count]) |existing| {
                if (std.mem.eql(u8, existing, key)) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                key_slots[key_count] = key;
                key_count += 1;
            }
        }
        failure.gateway_reason = try refusal_reason.ofKeys(alloc, stream.status, stream.err_body, key_slots[0..key_count]);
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

test "gateway reviewer reloads stored token once on 401 and rejects identical token" {
    const FakeReload = struct {
        token: ?[]const u8,
        calls: usize = 0,

        fn run(raw: *anyopaque, alloc: Allocator, _: *const GatewayConfig, _: []const u8) Allocator.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const value = self.token orelse return null;
            return try alloc.dupe(u8, value);
        }
    };
    // Identical reloaded token does not retry.
    var same_stream = FakeStream{ .outcomes = &.{ .unauthorized_http, .valid } };
    var same_reload = FakeReload{ .token = "test-key" };
    var same_cfg = testConfig(&same_stream, null);
    same_cfg.reload_ctx = @ptrCast(&same_reload);
    same_cfg.reload_fn = FakeReload.run;
    const same_out = try reviewGatewayConfig(same_cfg, std.testing.allocator, testRequest(), reviewer_model);
    try std.testing.expectEqual(permission_auto_classifier.InvalidReason.transport_permanent, same_out.invalid);
    try std.testing.expectEqual(@as(usize, 1), same_stream.calls);
    try std.testing.expectEqual(@as(usize, 1), same_reload.calls);

    // Distinct reloaded token retries once and succeeds.
    var fresh_stream = FakeStream{ .outcomes = &.{ .unauthorized_http, .valid } };
    var fresh_reload = FakeReload{ .token = "test-key-fresh" };
    var fresh_cfg = testConfig(&fresh_stream, null);
    fresh_cfg.reload_ctx = @ptrCast(&fresh_reload);
    fresh_cfg.reload_fn = FakeReload.run;
    var fresh_out = try reviewGatewayConfig(fresh_cfg, std.testing.allocator, testRequest(), reviewer_model);
    defer fresh_out.deinit(std.testing.allocator);
    try std.testing.expect(fresh_out == .valid);
    try std.testing.expectEqual(@as(usize, 2), fresh_stream.calls);
    try std.testing.expectEqual(@as(usize, 1), fresh_reload.calls);
}

test "gateway reviewer retains a rotated token across retries after a transient failure" {
    const RecordingStream = struct {
        calls: usize = 0,
        keys: [4][32]u8 = undefined,
        key_lens: [4]usize = @splat(0),

        fn seen(self: *const @This(), index: usize) []const u8 {
            return self.keys[index][0..self.key_lens[index]];
        }

        fn execute(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            api_key: []const u8,
            _: ?[]const u8,
            _: []const u8,
            _: usize,
            _: []const u8,
            _: []const u8,
            _: std.Io.Clock.Timestamp,
            _: *gateway_client.DeliveryCertainty,
            _: *std.atomic.Value(bool),
        ) anyerror!gateway_client.StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            const idx = self.calls;
            self.calls += 1;
            if (idx < self.keys.len) {
                @memcpy(self.keys[idx][0..api_key.len], api_key);
                self.key_lens[idx] = api_key.len;
            }
            return switch (idx) {
                0 => .{ .status = .unauthorized },
                1 => .{ .status = .internal_server_error },
                else => validStream(alloc),
            };
        }
    };
    const FakeReload = struct {
        calls: usize = 0,

        fn run(raw: *anyopaque, alloc: Allocator, _: *const GatewayConfig, _: []const u8) Allocator.Error!?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return try alloc.dupe(u8, "rotated-key");
        }
    };
    var stream: RecordingStream = .{};
    var reload: FakeReload = .{};
    const cfg: GatewayConfig = .{
        .api_key = "initial-key",
        .chat_url = "https://example.test/chat",
        .stream_ctx = @ptrCast(&stream),
        .stream_fn = RecordingStream.execute,
        .reload_ctx = @ptrCast(&reload),
        .reload_fn = FakeReload.run,
    };
    var outcome = try reviewGatewayConfig(cfg, std.testing.allocator, testRequest(), reviewer_model);
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expect(outcome == .valid);
    try std.testing.expectEqual(@as(usize, 3), stream.calls);
    try std.testing.expectEqual(@as(usize, 1), reload.calls);
    try std.testing.expectEqualStrings("initial-key", stream.seen(0));
    try std.testing.expectEqualStrings("rotated-key", stream.seen(1));
    try std.testing.expectEqualStrings("rotated-key", stream.seen(2));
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

test "gateway reviewer skips stored replacement when a credential refresher owns renewal" {
    const FakeRefresher = struct {
        fn renew(
            _: *anyopaque,
            _: ?types.CredentialSource,
            _: ?[]const u8,
            _: []const u8,
        ) error{OutOfMemory}!?permission_auto_classifier.RefreshedCredential {
            return null;
        }
    };
    const FakeStored = struct {
        var calls: usize = 0;

        fn lookup(_: Allocator, _: auth_runtime.SharedSignIn, _: []const u8) Allocator.Error!?credentials.Credential {
            calls += 1;
            return null;
        }
    };
    const SpyReload = struct {
        fn run(_: *anyopaque, alloc: Allocator, cfg: *const GatewayConfig, rejected: []const u8) Allocator.Error!?[]u8 {
            return reloadStoredGatewayTokenWith(alloc, cfg, rejected, FakeStored.lookup);
        }
    };
    var dummy: u8 = 0;
    FakeStored.calls = 0;

    var with_stream = FakeStream{ .outcomes = &.{ .unauthorized_http, .valid } };
    var with_cfg = testConfig(&with_stream, null);
    with_cfg.credential_source = .fx_login;
    with_cfg.reload_ctx = @ptrCast(&dummy);
    with_cfg.reload_fn = SpyReload.run;
    var with_req = testRequest();
    with_req.review_turn.credential_refresher = .{ .context = @ptrCast(&dummy), .renew_fn = FakeRefresher.renew };
    const with_out = try reviewGatewayConfig(with_cfg, std.testing.allocator, with_req, reviewer_model);
    try std.testing.expectEqual(permission_auto_classifier.InvalidReason.transport_permanent, with_out.invalid);
    try std.testing.expectEqual(@as(usize, 1), with_stream.calls);
    try std.testing.expectEqual(@as(usize, 0), FakeStored.calls);

    var without_stream = FakeStream{ .outcomes = &.{ .unauthorized_http, .valid } };
    var without_cfg = testConfig(&without_stream, null);
    without_cfg.credential_source = .fx_login;
    without_cfg.reload_ctx = @ptrCast(&dummy);
    without_cfg.reload_fn = SpyReload.run;
    const without_out = try reviewGatewayConfig(without_cfg, std.testing.allocator, testRequest(), reviewer_model);
    try std.testing.expectEqual(permission_auto_classifier.InvalidReason.transport_permanent, without_out.invalid);
    try std.testing.expectEqual(@as(usize, 1), without_stream.calls);
    try std.testing.expectEqual(@as(usize, 1), FakeStored.calls);
}
