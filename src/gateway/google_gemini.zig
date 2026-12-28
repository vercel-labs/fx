const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../core/shared/debug_trace.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const io_mod = @import("../core/shared/io.zig");
const testing_event = @import("../core/shared/testing_event.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const gemini_errors = @import("gemini_errors.zig");
const google_oauth = @import("../core/auth/google_oauth.zig");
const google_plan_pause = @import("../core/auth/google_plan_pause.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini_models = @import("google_gemini_models.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

const Allocator = std.mem.Allocator;

const default_base_url = "https://generativelanguage.googleapis.com";
const api_key_path = "/v1beta/interactions";
const plan_path = "/v1beta/interactions:createPerUserQuota";
const models_path = "/v1beta/models";
/// Google returns at most 1000 models a page; one page holds the whole list.
const models_page_size: u32 = 1000;
pub const base_url_env = "FX_TEST_GEMINI_BASE_URL";

pub const max_error_body_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;
const stream_stall_timeout_seconds: i64 = 3_600;
const stream_stall_timeout_ms: i64 = stream_stall_timeout_seconds * std.time.ms_per_s;

const send_buffer_bytes: usize = 8 * 1024;
const error_transfer_buffer_bytes: usize = 16 * 1024;
const stream_transfer_buffer_bytes: usize = 256 * 1024;
const max_refusal_parse_bytes: usize = 8 * 1024;
const refused_api_key_cli_message = "Google refused this Gemini API key. Paste a valid key: fx login google --api-key.";
const refused_api_key_tui_message = "Google refused this Gemini API key. Paste a valid key: /provider google api-key";
const plan_not_entitled_text = "Your Google account needs an active Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: " ++ google_oauth.plan_upgrade_url;
const plan_not_entitled_cli_message = plan_not_entitled_text ++ ". Or use a Gemini API key: fx login google --api-key.";
const plan_not_entitled_tui_message = plan_not_entitled_text ++ " \u{00b7} Use a Gemini API key: /provider google api-key";
const plan_allowance_used_up = "Monthly Google AI Ultra plan allowance used up";
const plan_allowance_shared = ". All Gemini models share it";
const plan_allowance_cli_suffix = plan_allowance_shared ++ ". Use a Gemini API key: fx login google --api-key. Help: " ++ google_oauth.plan_help_url;
const plan_allowance_tui_suffix = plan_allowance_shared ++ " \u{00b7} Use a Gemini API key: /provider google api-key \u{00b7} Help: " ++ google_oauth.plan_help_url;
/// Google's rule for the plan's 503 and 504: wait 2 s, then 4 s, and resend at
/// most twice, since every resend spends the per-minute burst quota.
const plan_unavailable_resend_waits_ms = [_]u32{ 2_000, 4_000 };

pub const bundle_capabilities: provider_set.Bundle.Capabilities = .{ .sends_output_limit = false };

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
    .build_request_fn = buildRequestForProvider,
    .project_replay_fn = gemini_interactions_protocol.project_replay,
    // Gemini's own replies bind nothing, but a session can keep Claude's or
    // GPT's from before a switch, and fx's own summary here keeps none of them.
    .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
    .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    .image_limits_fn = vercel_model_policy.geminiStudioImageLimits,
    .fixed_efforts_fn = fixedEfforts,
    .max_request_bytes = gemini_interactions_protocol.max_request_bytes,
    .fallback_models = &google_gemini_models.fallback_models,
};

/// The thinking levels Google's table fixes for `model`
/// (`google_gemini_models.fixedEfforts`).
pub fn fixedEfforts(_: ?*anyopaque, model: []const u8) model_capabilities.ReasoningEffortOptions {
    return .fromSlice(google_gemini_models.fixedEfforts(model));
}

test "Gemini replies bind no reasoning, but the kept replies of Claude 4.6 and GPT-6 on do" {
    // A session can hold replies other routes wrote before a switch to Gemini.
    for ([_][]const u8{ "gemini-4-hydrogen", "gemini-3.5-flash-lite", "google/gemini-3-flash", "grok-4.20", "claude-sonnet-4-5-20250929", "gpt-5.4-mini" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!agent_stream_provider.bindsReasoning(model));
    }
    for ([_][]const u8{ "anthropic/claude-opus-4.6", "claude-opus-4-6", "claude-sonnet-4.6", "openai/gpt-6.1-sol", "gpt-6.1-sol" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(agent_stream_provider.bindsReasoning(model));
    }
    try std.testing.expect(agent_stream_provider.providerCompaction("anthropic/claude-opus-4.6") == null);
}

pub fn validApiKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    return true;
}

pub fn resolveThinkingLevel(
    model_id: []const u8,
    reasoning: ?types.ReasoningEffort,
) error{UnsupportedGoogleThinkingLevel}!?gemini_interactions_protocol.ThinkingLevel {
    const effort = reasoning orelse return null;
    // Auto names no level, on every model, so Google uses the model's own
    // default; fx keeps no default level of its own.
    if (effort == .auto) return null;
    return google_gemini_models.thinkingLevel(model_id, effort) orelse error.UnsupportedGoogleThinkingLevel;
}

/// Caller owns the returned slice.
fn unsupportedThinkingLevelMessage(
    alloc: Allocator,
    model_id: []const u8,
    effort: types.ReasoningEffort,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeUnsupportedThinkingLevelMessage(&out.writer, model_id, effort) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeUnsupportedThinkingLevelMessage(
    writer: *std.Io.Writer,
    model_id: []const u8,
    effort: types.ReasoningEffort,
) std.Io.Writer.Error!void {
    try writer.print("{s} does not support reasoning effort \"{s}\"", .{ model_id, effort.label() });
    var count: usize = 0;
    for (std.meta.tags(gemini_interactions_protocol.ThinkingLevel)) |level| {
        const parsed = types.ReasoningEffort.parse(@tagName(level)) orelse continue;
        if (google_gemini_models.thinkingLevel(model_id, parsed) == null) continue;
        try writer.writeAll(if (count == 0) "; supported levels: " else ", ");
        try writer.writeAll(@tagName(level));
        count += 1;
    }
    if (count == 0) {
        try writer.writeAll("; model has no known thinking levels");
    }
}

fn traceUnsupportedThinkingLevel(alloc: Allocator, model_id: []const u8, effort: types.ReasoningEffort) void {
    if (!debug_trace.isScopeEnabled("gateway")) return;
    const detail = unsupportedThinkingLevelMessage(alloc, model_id, effort) catch return;
    defer alloc.free(detail);
    debug_trace.logf("gateway", "google_gemini_preflight_rejected detail={s}", .{detail});
}

fn resolveThinkingLevelOrTrace(
    alloc: Allocator,
    model_id: []const u8,
    reasoning: ?types.ReasoningEffort,
) error{UnsupportedGoogleThinkingLevel}!?gemini_interactions_protocol.ThinkingLevel {
    return resolveThinkingLevel(model_id, reasoning) catch |err| {
        if (reasoning) |effort| traceUnsupportedThinkingLevel(alloc, model_id, effort);
        return err;
    };
}

/// Caller owns the returned request body.
pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    const thinking_level = try resolveThinkingLevelOrTrace(alloc, request.model, request.provider_options.reasoning);
    var outbound = request;
    // Only auto resolves to no level: the request leaves the level to Google,
    // so it asks for no reasoning option.
    if (thinking_level == null) outbound.provider_options.reasoning = null;
    if (outbound.max_output_tokens) |limit| {
        if (limit != 0) outbound.max_output_tokens = null;
    }
    return gemini_interactions_protocol.build_request(alloc, outbound, .{
        .provider = .google,
        .thinking_level = thinking_level,
    });
}

fn buildRequestForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    return buildRequest(alloc, request);
}

fn selectBaseUrl(override_url: ?[]const u8) ![]const u8 {
    const base = if (override_url) |override| blk: {
        if (!gateway_client.isLoopbackHttpUrl(override)) return error.InvalidE2EGeminiBaseUrl;
        const uri = std.Uri.parse(override) catch return error.InvalidE2EGeminiBaseUrl;
        if (uri.query != null or uri.fragment != null) return error.InvalidE2EGeminiBaseUrl;
        break :blk override;
    } else default_base_url;
    return std.mem.trimEnd(u8, base, "/");
}

pub fn configuredBaseUrl() ![]const u8 {
    return selectBaseUrl(io_mod.getenv(base_url_env));
}

/// Caller owns the returned endpoint URL.
fn selectEndpointForRoute(alloc: Allocator, route: Route, override_url: ?[]const u8) ![]u8 {
    const path = switch (route) {
        .api_key => api_key_path,
        .plan => plan_path,
    };
    return std.mem.concat(alloc, u8, &.{ try selectBaseUrl(override_url), path });
}

/// The model list URL for one page; both routes list models at the same
/// path. `page_token` is percent-encoded. Caller owns the returned URL.
fn selectModelsUrl(alloc: Allocator, override_url: ?[]const u8, page_token: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.print("{s}{s}?pageSize={d}", .{ try selectBaseUrl(override_url), models_path, models_page_size }) catch return error.OutOfMemory;
    if (page_token) |token| {
        out.writer.writeAll("&pageToken=") catch return error.OutOfMemory;
        for (token) |byte| {
            const unreserved = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~';
            if (unreserved) {
                out.writer.writeByte(byte) catch return error.OutOfMemory;
            } else {
                out.writer.print("%{X:0>2}", .{byte}) catch return error.OutOfMemory;
            }
        }
    }
    return out.toOwnedSlice();
}

/// Caller owns the returned URL.
pub fn modelsUrl(alloc: Allocator, page_token: ?[]const u8) ![]u8 {
    return selectModelsUrl(alloc, io_mod.getenv(base_url_env), page_token);
}

/// Caller owns the returned endpoint URL.
fn selectInteractionsEndpoint(alloc: Allocator, override_url: ?[]const u8) ![]u8 {
    return selectEndpointForRoute(alloc, .api_key, override_url);
}

/// Caller owns the returned endpoint URL.
pub fn endpointForRoute(alloc: Allocator, route: Route) ![]u8 {
    return selectEndpointForRoute(alloc, route, io_mod.getenv(base_url_env));
}

pub const max_extra_headers = 2;

/// Writes Google Gemini API key headers into `buf` and returns the used prefix.
/// Values borrow from `api_key`. Never writes Authorization, DPoP, or X-Goog-User-Project.
pub fn extraHeaders(buf: *[max_extra_headers]std.http.Header, api_key: ?[]const u8) []std.http.Header {
    var count: usize = 0;
    buf[count] = .{ .name = "accept", .value = "text/event-stream" };
    count += 1;
    if (api_key) |key| {
        buf[count] = .{ .name = "x-goog-api-key", .value = key };
        count += 1;
    }
    return buf[0..count];
}

fn bodyStallTimeoutMs(deadline: ?std.Io.Clock.Timestamp) i64 {
    if (deadline != null) return std.math.maxInt(i64);
    if (comptime builtin.is_test) {
        if (gateway_client.test_body_stall_timeout_ms) |ms| return ms;
    }
    return stream_stall_timeout_ms;
}

pub const Route = enum {
    api_key,
    plan,
};

fn routeForCredential(source: ?types.CredentialSource) ?Route {
    const kind = source orelse return null;
    return switch (kind) {
        .gemini_api_key, .host_managed => .api_key,
        .google_subscription => .plan,
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
        .chatgpt_subscription,
        .grok_subscription,
        .configured,
        => null,
    };
}

fn validatedRoute(lease: stream_provider.CredentialLease) !Route {
    const route = routeForCredential(lease.credentialSource()) orelse return error.GeminiCredentialRequired;
    switch (route) {
        .api_key => {
            if (lease.credentialSource() == .host_managed) return .api_key;
            const key = lease.secret() orelse return error.GeminiCredentialRequired;
            if (!validApiKey(key)) return error.InvalidGeminiApiKey;
        },
        .plan => {
            const key = switch (lease) {
                .direct => |direct| direct.secret_bytes,
                .host_managed => return error.GeminiCredentialRequired,
            };
            if (!validApiKey(key)) return error.GeminiCredentialRequired;
        },
    }
    return route;
}

/// Formats a reset duration in whole days and hours, or hours and minutes
/// under a day. Caller owns the slice.
fn formatResetDuration(alloc: Allocator, seconds: u64) Allocator.Error![]u8 {
    if (seconds < 60) return alloc.dupe(u8, "under a minute");
    const days = seconds / std.time.s_per_day;
    const hours = (seconds % std.time.s_per_day) / std.time.s_per_hour;
    if (days > 0 and hours > 0) return alloc.print("{d} d {d} h", .{ days, hours });
    if (days > 0) return alloc.print("{d} d", .{days});
    const minutes = (seconds % std.time.s_per_hour) / std.time.s_per_min;
    if (hours > 0 and minutes > 0) {
        return alloc.print("{d} h {d} min", .{ hours, minutes });
    }
    if (hours > 0) {
        return alloc.print("{d} h", .{hours});
    }
    return alloc.print("{d} min", .{minutes});
}

const HttpFailurePlan = struct {
    kind: stream_provider.FailureKind,
    daily_limit: bool = false,
    needs_account_change: bool = false,
    message: []u8,
    /// Every class but `.other` names its own cause.
    image_refusal: stream_provider.ImageRefusal = .other_cause,
    interactive_message: ?[]u8 = null,
    retry_after_seconds: ?u64,
    resend_waits_ms: ?[]const u32 = null,
};

/// The plan's own resend waits for a 503 or 504, or null to keep fx's backoff.
fn resendWaitsForServerError(route: Route, status: std.http.Status) ?[]const u32 {
    if (route != .plan) return null;
    return switch (status) {
        .service_unavailable, .gateway_timeout => &plan_unavailable_resend_waits_ms,
        else => null,
    };
}

/// Maps an HTTP error response through `gemini_errors.classify` to fx's
/// `FailureKind`, a route-appropriate short user message, and preserved `Retry-After`.
/// Caller owns `message` and `interactive_message`. Both can quote the body,
/// as a model name or a plan link, so the caller frees them with
/// `secret.zeroAndFree`.
pub fn classifyHttpFailure(
    alloc: Allocator,
    route: Route,
    model: []const u8,
    status: std.http.Status,
    raw_body: []const u8,
    retry_after_header: ?[]const u8,
    credential_secret: ?[]const u8,
) Allocator.Error!HttpFailurePlan {
    const status_code = @backingInt(status);
    const parsed_retry_after = if (retry_after_header) |raw|
        std.fmt.parseInt(u64, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null
    else
        null;
    // The classify cuts the body's message at spaces and can quote a model
    // name from it, so the held key is masked over the whole body first: a
    // cut of a key that holds a space would leave a half no mask finds
    // (RULES.md S3). Every step below reads this copy.
    var key_slot: [1][]const u8 = undefined;
    const masked_body = try chat_completions_protocol.maskedForCut(alloc, raw_body, chat_completions_protocol.secretList(&key_slot, credential_secret));
    defer secret.zeroAndFree(alloc, masked_body);
    const body: []const u8 = masked_body;
    const classification = gemini_errors.classify(status_code, body, retry_after_header);
    return switch (classification) {
        .rate_limited => |limited| .{
            .kind = .rate_limited,
            .message = try alloc.print("Rate limited by Gemini; retry in {d} s.", .{limited.retry_after_s}),
            .retry_after_seconds = parsed_retry_after orelse @as(u64, limited.retry_after_s),
        },
        .allowance_limit => |limit| blk: {
            // Only the classifier's reset counts: a short Retry-After here is
            // Google's default wait, not when the allowance resets.
            const reset_s: ?u64 = if (limit.reset_after_s) |secs| @as(u64, secs) else null;
            const message = try formatAllowanceLimitMessage(alloc, route, limit.model, reset_s, false);
            errdefer secret.zeroAndFree(alloc, message);
            const interactive_message: ?[]u8 = if (route == .plan)
                try formatAllowanceLimitMessage(alloc, route, limit.model, reset_s, true)
            else
                null;
            break :blk .{
                .kind = .quota_exhausted,
                .daily_limit = true,
                .message = message,
                .interactive_message = interactive_message,
                .retry_after_seconds = reset_s,
            };
        },
        .model_unavailable => |unavail| .{
            .kind = .invalid_request,
            .message = if (unavail.model) |named|
                try secret.allocPrint(alloc, "Gemini model {s} is unavailable on this route. Switch to a supported Gemini model.", .{named})
            else
                try alloc.dupe(u8, "This Gemini model is unavailable on this route. Switch to a supported Gemini model."),
            .retry_after_seconds = parsed_retry_after,
        },
        .not_entitled => blk: {
            if (route == .api_key) {
                break :blk .{
                    .kind = .forbidden,
                    .message = try formatRefusedApiKeyMessage(alloc, status_code, body, credential_secret),
                    .retry_after_seconds = parsed_retry_after,
                };
            }
            break :blk try planRouteNotEntitledFailure(alloc, parsed_retry_after);
        },
        .api_key_invalid => blk: {
            if (route == .api_key) break :blk try refusedApiKeyFailure(alloc, parsed_retry_after);
            break :blk try planRouteNotEntitledFailure(alloc, parsed_retry_after);
        },
        .server_error => .{
            .kind = stream_provider.FailureKind.fromHttpStatus(status),
            .message = try alloc.print("Gemini service error (HTTP {d}); please retry.", .{status_code}),
            .retry_after_seconds = parsed_retry_after,
            .resend_waits_ms = resendWaitsForServerError(route, status),
        },
        .context_overflow => .{
            .kind = .invalid_request,
            .message = try alloc.dupe(u8, gemini_interactions_protocol.context_overflow_message),
            .retry_after_seconds = parsed_retry_after,
        },
        .request_too_large => .{
            .kind = .request_too_large,
            .message = try alloc.dupe(u8, "Gemini request is too large."),
            .retry_after_seconds = parsed_retry_after,
        },
        .other => |other| blk: {
            const kind = stream_provider.FailureKind.fromHttpStatus(status);
            const message = if (kind == .invalid_request and
                stream_provider.isContextOverflow(.{ .kind = .invalid_request, .detail = @constCast(body) }))
                try alloc.dupe(u8, gemini_interactions_protocol.context_overflow_message)
            else if (kind == .invalid_request and !other.blocked and google_gemini_models.isNonChat(model))
                try std.mem.concat(alloc, u8, &.{ model, " is not made for chat. Choose a chat model." })
            else
                try formatFailedRequestMessage(alloc, status_code, body, credential_secret);
            break :blk .{
                .kind = kind,
                .message = message,
                .image_refusal = other.image,
                .retry_after_seconds = parsed_retry_after,
            };
        },
        // Worded as `gateway_error_format.namesModelNotFound` reads it, so a
        // waiting chat goes on with the model the person picks.
        .model_not_found => .{
            .kind = .provider_error,
            .message = try alloc.print("The model {s} is not available on this Google account (HTTP {d}).", .{ model, status_code }),
            .retry_after_seconds = parsed_retry_after,
        },
        .scope_missing,
        .unauthenticated,
        .client_not_authorized,
        .plan_setup_pending,
        .service_disabled,
        .project_not_allowlisted,
        .unsupported_location,
        .stateless_required,
        => try simpleFailurePlan(
            alloc,
            std.meta.activeTag(classification),
            route,
            status_code,
            body,
            parsed_retry_after,
            credential_secret,
        ),
    };
}

fn simpleFailurePlan(
    alloc: Allocator,
    tag: std.meta.Tag(gemini_errors.Classification),
    route: Route,
    status_code: u16,
    body: []const u8,
    retry_after_seconds: ?u64,
    credential_secret: ?[]const u8,
) Allocator.Error!HttpFailurePlan {
    const spec: struct {
        kind: stream_provider.FailureKind,
        message: []const u8,
        refused_on_api_key: bool = false,
    } = switch (tag) {
        .scope_missing => .{ .kind = .forbidden, .message = "Sign in with Google again.", .refused_on_api_key = true },
        .unauthenticated => .{ .kind = .unauthorized, .message = "Google authentication failed. Sign in with Google again.", .refused_on_api_key = true },
        .client_not_authorized => .{ .kind = .forbidden, .message = "Google has turned off sign-in for fx. Use a Gemini API key, or update fx." },
        .plan_setup_pending => .{ .kind = .forbidden, .message = "Google is still setting up your plan for fx. Try again in a few minutes.", .refused_on_api_key = true },
        .service_disabled => .{ .kind = .forbidden, .message = "Generative Language API is disabled for this Google project." },
        .project_not_allowlisted => .{ .kind = .provider_error, .message = "Gemini endpoint or project is not allowlisted (HTTP 404)." },
        .unsupported_location => .{ .kind = .invalid_request, .message = "Gemini API is not available in your current location." },
        .stateless_required => .{ .kind = .invalid_request, .message = "Gemini rejected stored interaction state; stateless mode is required." },
        else => unreachable,
    };
    return .{
        .kind = spec.kind,
        .message = if (spec.refused_on_api_key and route == .api_key)
            try formatRefusedApiKeyMessage(alloc, status_code, body, credential_secret)
        else
            try alloc.dupe(u8, spec.message),
        .retry_after_seconds = retry_after_seconds,
    };
}

fn planRouteNotEntitledFailure(alloc: Allocator, retry_after_seconds: ?u64) Allocator.Error!HttpFailurePlan {
    const message = try alloc.dupe(u8, plan_not_entitled_cli_message);
    errdefer alloc.free(message);
    const interactive_message = try alloc.dupe(u8, plan_not_entitled_tui_message);
    return .{
        .kind = .forbidden,
        .needs_account_change = true,
        .message = message,
        .interactive_message = interactive_message,
        .retry_after_seconds = retry_after_seconds,
    };
}

fn refusedApiKeyFailure(alloc: Allocator, retry_after_seconds: ?u64) Allocator.Error!HttpFailurePlan {
    const message = try alloc.dupe(u8, refused_api_key_cli_message);
    errdefer alloc.free(message);
    const interactive_message = try alloc.dupe(u8, refused_api_key_tui_message);
    return .{
        .kind = .forbidden,
        .needs_account_change = true,
        .message = message,
        .interactive_message = interactive_message,
        .retry_after_seconds = retry_after_seconds,
    };
}

/// An HTTP 400 shows Google's own sentence, but only when fx holds the
/// credential and can mask it; a host's key could be quoted in it (RULES S3).
fn formatFailedRequestMessage(
    alloc: Allocator,
    status_code: u16,
    body: []const u8,
    credential_secret: ?[]const u8,
) Allocator.Error![]u8 {
    if (status_code == 400 and credential_secret != null) {
        const detail = try extractRedactedRefusalDetail(alloc, body, credential_secret, .sentence_only);
        defer if (detail) |text| secret.zeroAndFree(alloc, text);
        if (detail) |text| return std.mem.concat(alloc, u8, &.{ "Google says: ", text });
    }
    return alloc.print("Gemini request failed (HTTP {d}).", .{status_code});
}

fn formatRefusedApiKeyMessage(
    alloc: Allocator,
    status_code: u16,
    body: []const u8,
    credential_secret: ?[]const u8,
) Allocator.Error![]u8 {
    // With a key only the host holds, nothing masks the detail, so the copy
    // and the growing print go back wiped.
    const detail = try extractRedactedRefusalDetail(alloc, body, credential_secret, .or_whole_body);
    defer if (detail) |text| secret.zeroAndFree(alloc, text);
    if (detail) |text| {
        return secret.allocPrint(alloc, "Google refused this Gemini API key (HTTP {d}). {s}", .{ status_code, text });
    }
    return alloc.print("Google refused this Gemini API key (HTTP {d}).", .{status_code});
}

/// What of a refusal to show when its body holds no `error.message`.
const NoSentence = enum { sentence_only, or_whole_body };

fn extractRedactedRefusalDetail(
    alloc: Allocator,
    body: []const u8,
    credential_secret: ?[]const u8,
    no_sentence: NoSentence,
) Allocator.Error!?[]u8 {
    var key_slot: [1][]const u8 = undefined;
    const secrets = chat_completions_protocol.secretList(&key_slot, credential_secret);
    // The whole body is masked before the parse bound, the trim and the cut,
    // so none of them can split the key and leave its first bytes.
    const masked_body = try chat_completions_protocol.maskedForCut(alloc, body, secrets);
    defer secret.zeroAndFree(alloc, masked_body);
    // The bound keeps no start of a key fx does not hold, which only a mask
    // of the shown text can find, and only whole (RULES S3). The cut below adds
    // a `...` marker, by which that mask finds a key the cut splits.
    const bounded = masked_body[0..text_utils.secretSafePrefixLen(masked_body, max_refusal_parse_bytes)];
    // The parse decodes escapes, so it and the message it copies out can
    // still spell the key.
    var wiping: secret.Wiping = .init(alloc);
    const extracted = try extractErrorMessage(wiping.allocator(), bounded);
    defer if (extracted) |text| secret.zeroAndFree(alloc, text);
    const candidate = extracted orelse if (no_sentence == .or_whole_body) bounded else return null;
    // The decoded message is masked whole before its trim and its cut: a
    // key that starts or ends with a space would lose it to the trim, and
    // the rest of it would match no mask.
    const masked = try chat_completions_protocol.maskedForCut(alloc, candidate, secrets);
    defer secret.zeroAndFree(alloc, masked);
    const trimmed = std.mem.trim(u8, masked, " \t\r\n");
    if (trimmed.len == 0) return null;
    var cut_buf: [types.provider_failure_detail_max_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &cut_buf);
    const kept = text_utils.cutOutsideLinks(&cut_buf, trimmed);
    if (kept.len == 0) return null;
    const owned = try alloc.dupe(u8, kept);
    const redacted = try chat_completions_protocol.redactOwnedErrorBody(alloc, owned, credential_secret);
    if (redacted.len == 0) {
        alloc.free(redacted);
        return null;
    }
    return redacted;
}

/// The error's message as the server wrote it, edge spaces kept for the
/// mask, which runs before any trim. Null for no message or a blank one.
fn extractErrorMessage(alloc: Allocator, body: []const u8) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const err_val = parsed.value.object.get("error") orelse return null;
    if (err_val != .object) return null;
    const msg_val = err_val.object.get("message") orelse return null;
    if (msg_val != .string) return null;
    if (std.mem.trim(u8, msg_val.string, " \t\r\n").len == 0) return null;
    return try alloc.dupe(u8, msg_val.string);
}

/// The plan's allowance is one monthly pool for every Gemini model, so its
/// message names no model and offers no other model. An API key's quota is
/// daily and per model. Caller owns the slice and frees it wiped.
fn formatAllowanceLimitMessage(
    alloc: Allocator,
    route: Route,
    model: ?[]const u8,
    reset_after_s: ?u64,
    interactive: bool,
) Allocator.Error![]u8 {
    const reset_duration: ?[]u8 = if (reset_after_s) |secs| try formatResetDuration(alloc, secs) else null;
    defer if (reset_duration) |text| alloc.free(text);
    const reset_prefix = if (reset_duration != null) "; resets in " else "";
    const reset_text = reset_duration orelse "";
    switch (route) {
        .plan => return alloc.print("{s}{s}{s}{s}", .{
            plan_allowance_used_up,
            reset_prefix,
            reset_text,
            if (interactive) plan_allowance_tui_suffix else plan_allowance_cli_suffix,
        }),
        // The model name comes from the body, which can quote the credential.
        .api_key => return secret.allocPrint(alloc, "Daily limit reached for {s}{s}{s}. Switch models or try again after reset.", .{
            model orelse "Gemini",
            reset_prefix,
            reset_text,
        }),
    }
}

/// While the plan's monthly allowance is paused, a request fx sends on its
/// own fails here with the allowance message, and nothing goes to Google
/// (`google_plan_pause.zig`). Null sends the request. Caller owns the result.
fn failureWhileAllowancePaused(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) Allocator.Error!?stream_provider.Result {
    const now_ms = io_mod.milliTimestamp();
    const pause = google_plan_pause.current();
    const sender: google_plan_pause.Sender = if (request.starts_user_turn) .person else .automatic;
    const agent = if (request.agent_trace) |trace| @tagName(trace.kind) else "none";
    const reset_s = google_plan_pause.secondsUntilReset(pause, now_ms);
    switch (google_plan_pause.decide(pause, sender, now_ms)) {
        .send => {
            if (pause.paused and sender == .person) {
                debug_trace.logf("gateway", "google_plan_request_sent_while_paused reason=person_retry purpose={s} agent={s} reset_in_s={?d}", .{ @tagName(request.purpose), agent, reset_s });
            }
            return null;
        },
        .skip => {},
    }
    debug_trace.logf("gateway", "google_plan_request_skipped reason=monthly_allowance_paused purpose={s} agent={s} reset_in_s={?d}", .{ @tagName(request.purpose), agent, reset_s });
    const message = try formatAllowanceLimitMessage(alloc, .plan, null, reset_s, false);
    errdefer secret.zeroAndFree(alloc, message);
    const interactive_message = try formatAllowanceLimitMessage(alloc, .plan, null, reset_s, true);
    return .{ .failed = .{
        .kind = .quota_exhausted,
        .daily_limit = true,
        .detail = message,
        .interactive_detail = interactive_message,
        .retry_after_seconds = reset_s,
        .ownership = .owned,
    } };
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    _ = validatedRoute(request.credential) catch |err| return stream_provider.failResult(err);
    _ = resolveThinkingLevelOrTrace(alloc, request.model, request.provider_options.reasoning) catch |err| {
        return stream_provider.failResult(err);
    };
    const payload = request.prepared_request_body orelse
        try buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);

    var result = streamPrepared(alloc, request, payload) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        if (requestDeadlineExpired(request)) return stream_provider.failResult(error.Timeout);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
    if (requestDeadlineExpired(request)) {
        result.deinit(alloc);
        return stream_provider.failResult(error.Timeout);
    }
    return result;
}

fn requestDeadlineExpired(request: stream_provider.ModelRequest) bool {
    const deadline = request.deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), deadline.clock);
    return !std.Io.Clock.Timestamp.compare(now, .lt, deadline);
}

pub fn unavailableModel(route: Route, model: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, model, "google/")) return "Use the Google model ID without the google/ prefix, or select AI Gateway.";
    if (route == .plan and !google_gemini_models.planSupports(model)) return "This model is not available on the Google AI Ultra plan. Run fx models to see the available models.";
    return null;
}

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    const route = validatedRoute(request.credential) catch |err| return stream_provider.failResult(err);
    if (unavailableModel(route, request.model)) |message| {
        try request.admission.admit();
        return .{ .failed = .{ .kind = .invalid_request, .detail = @constCast(message) } };
    }
    const request_endpoint = endpointForRoute(alloc, route) catch |err| return stream_provider.failResult(err);
    defer alloc.free(request_endpoint);
    const uri = try std.Uri.parse(request_endpoint);

    const authorization: ?[]u8 = if (route == .plan)
        try secret.allocPrint(alloc, "Bearer {s}", .{request.credential.direct.secret_bytes})
    else
        null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);

    var extra_headers_buf: [max_extra_headers]std.http.Header = undefined;
    const api_key: ?[]const u8 = if (route == .api_key) request.credential.secret() else null;
    const extra_headers = extraHeaders(&extra_headers_buf, api_key);

    if (route == .plan) {
        if (try failureWhileAllowancePaused(alloc, request)) |paused| {
            var result = paused;
            // A failed result is always an admitted one (`gateway_step.zig`
            // streamModelCompletion), as Google's own answer would be; the
            // request stays definitely unsent.
            request.admission.admit() catch |err| {
                result.deinit(alloc);
                return err;
            };
            return result;
        }
    }

    const connect_clock: std.Io.Clock = if (request.deadline) |deadline| deadline.clock else .awake;
    var connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = connect_clock,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    if (request.deadline) |deadline| {
        if (std.Io.Clock.Timestamp.compare(deadline, .lt, connect_deadline)) {
            connect_deadline = deadline;
        }
    }
    try request.admission.admit();
    var opened = try gateway_client.openBoundedPost(request.cancel_flag, connect_deadline, .{
        .uri = uri,
        .authorization = authorization,
        .extra_headers = extra_headers,
    });
    defer opened.deinit();
    const http_request = &opened.request;
    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = bodyStallTimeoutMs(request.deadline),
    });
    defer watch.stop();
    if (http_request.connection) |connection| {
        try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [send_buffer_bytes]u8 = undefined;
    if (!request.delivery.beginDelivery()) return error.Cancelled;
    gateway_client.sendRequestBody(http_request, payload, &send_buffer) catch |err|
        return gateway_client.resolveTransportFailure(&watch, http_request, null, err, "request_send_error", request.trace_ctx);
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    if (watch.armHead()) |err| return err;
    var response = http_request.receiveHead(&.{}) catch |err|
        return gateway_client.resolveTransportFailure(&watch, http_request, null, err, "receive_head_error", request.trace_ctx);
    request.delivery.confirmDelivery();
    if (watch.commitHead()) |err| return err;

    if (response.head.status != .ok) {
        // Read Retry-After before reading the body, which reuses the head's buffer.
        const retry_after = gateway_client.retryAfterSeconds(response.head);
        var retry_after_buf: [32]u8 = undefined;
        const retry_after_str: ?[]const u8 = if (retry_after) |secs|
            std.mem.print(&retry_after_buf, "{d}", .{secs}) catch null
        else
            null;
        var transfer: [error_transfer_buffer_bytes]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
        const reader = response.reader(&transfer);
        const body: ?[]u8 = secret.allocRemaining(alloc, reader, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => null,
            else => return watch.failure(err),
        };
        defer if (body) |bytes| secret.zeroAndFree(alloc, bytes);
        const plan = try classifyHttpFailure(
            alloc,
            route,
            request.model,
            response.head.status,
            body orelse "",
            retry_after_str,
            request.credential.secret(),
        );
        if (route == .plan and plan.daily_limit) {
            google_plan_pause.pause(io_mod.milliTimestamp(), plan.retry_after_seconds);
            debug_trace.logf("gateway", "google_plan_paused reason=monthly_allowance reset_after_s={?d}", .{plan.retry_after_seconds});
        }
        var pending_interactive = plan.interactive_message;
        errdefer if (pending_interactive) |msg| secret.zeroAndFree(alloc, msg);
        const detail = try chat_completions_protocol.redactOwnedErrorBody(
            alloc,
            plan.message,
            request.credential.secret(),
        );
        errdefer secret.zeroAndFree(alloc, detail);
        const interactive_detail: ?[]u8 = if (pending_interactive) |msg| blk: {
            pending_interactive = null;
            break :blk try chat_completions_protocol.redactOwnedErrorBody(
                alloc,
                msg,
                request.credential.secret(),
            );
        } else null;
        return .{
            .failed = .{
                .kind = plan.kind,
                .daily_limit = plan.daily_limit,
                .needs_account_change = plan.needs_account_change,
                .http_status = response.head.status,
                .detail = detail,
                .interactive_detail = interactive_detail,
                .retry_after_seconds = plan.retry_after_seconds,
                .resend_waits_ms = plan.resend_waits_ms,
                .image_refusal = plan.image_refusal,
                .ownership = .owned,
            },
        };
    }
    // Google checks the allowance before it answers 200, so it is back.
    if (route == .plan) google_plan_pause.clear();

    // Its frames, an error event's too, can quote the key.
    var transfer_buffer: [stream_transfer_buffer_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &transfer_buffer);
    const consumed = gemini_interactions_protocol.consume_stream(
        alloc,
        response.reader(&transfer_buffer),
        request.data(),
        .{},
        request.events,
        request.cancel_flag,
        watch.progress(),
    ) catch |err| return gateway_client.resolveTransportFailure(&watch, http_request, &response, err, "sse_consume_error", request.trace_ctx);
    return finishConsumedStream(alloc, consumed, watch.finish(), request.credential.secret());
}

/// Ends a stream that `consume_stream` read whole. `watch_error`, the watch's
/// cause when it closed the connection first, wins over the stream's own
/// result. A failure the stream reported is masked before it leaves. Takes
/// ownership of `consumed`; caller owns the result.
fn finishConsumedStream(
    alloc: Allocator,
    consumed: stream_provider.Result,
    watch_error: ?anyerror,
    credential: ?[]const u8,
) anyerror!stream_provider.Result {
    var result = consumed;
    if (watch_error) |err| {
        // The failure is not masked yet; `deinit` frees its detail wiped.
        result.deinit(alloc);
        return err;
    }
    if (result == .failed) {
        if (result.failed.detail) |detail| {
            result.failed.detail = null;
            result.failed.detail = chat_completions_protocol.redactOwnedErrorBody(alloc, detail, credential) catch |err| {
                result.deinit(alloc);
                return err;
            };
        }
    }
    return result;
}

// Tests.

fn ignoreTestEvent(_: *anyopaque, _: stream_provider.Event) void {}

const AdmissionTracker = struct {
    calls: usize = 0,

    fn admit(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};

const TestRequestState = struct {
    cancelled: std.atomic.Value(bool) = .init(false),
    delivery: stream_provider.DeliveryCertainty = stream_provider.DeliveryCertainty.init(),
    evidence: stream_provider.AttemptEvidence = .{},
    callback_ctx: u8 = 0,
    admission: AdmissionTracker = .{},

    fn request(
        self: *@This(),
        secret_value: []const u8,
        source: types.CredentialSource,
    ) stream_provider.ModelRequest {
        return .{
            .credential = .{ .direct = .{
                .secret_bytes = secret_value,
                .source = source,
            } },
            .model = google_gemini_models.default_model,
            .retry_count = 1,
            .messages = &.{.{ .role = .user, .content = "hi" }},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &self.delivery,
            .attempt_evidence = &self.evidence,
            .events = .{ .context = &self.callback_ctx, .emit_fn = ignoreTestEvent },
            .admission = .{ .context = &self.admission, .admit_fn = AdmissionTracker.admit },
            .cancel_flag = &self.cancelled,
        };
    }
};

const TestResponseMode = union(enum) {
    ok_sse: []const u8,
    stalled_sse,
    truncated_chunked_sse,
    http_error: struct {
        status_line: []const u8,
        retry_after: ?[]const u8 = null,
        body: []const u8,
    },
    error_body_splat: usize,
};

const CapturedRequest = struct {
    method: []u8 = &.{},
    target: []u8 = &.{},
    headers_raw: []u8 = &.{},
    body: []u8 = &.{},

    fn deinit(self: *CapturedRequest, alloc: Allocator) void {
        alloc.free(self.method);
        alloc.free(self.target);
        alloc.free(self.headers_raw);
        alloc.free(self.body);
        self.* = .{};
    }

    fn headerValue(self: *const CapturedRequest, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers_raw, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

const TestResponseFixture = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    mode: TestResponseMode,
    thread: ?std.Thread = null,
    server_open: bool = true,
    stopping: std.atomic.Value(bool) = .init(false),
    reached_stage: std.atomic.Value(bool) = .init(false),
    stage_reached_event: std.Io.Event = .unset,
    stop_event: std.Io.Event = .unset,
    failure: ?anyerror = null,
    captured: CapturedRequest = .{},

    fn init(mode: TestResponseMode) !@This() {
        var fixture: @This() = .{
            .server = undefined,
            .mode = mode,
        };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *@This()) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn stop(self: *@This()) void {
        if (!self.server_open) return;
        self.stopping.store(true, .seq_cst);
        self.stop_event.set(io_mod.getIo());
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
        self.server_open = false;
    }

    fn deinit(self: *@This(), alloc: Allocator) void {
        self.stop();
        self.captured.deinit(alloc);
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn run(self: *@This()) void {
        self.runFallible() catch |err| {
            if (self.stopping.load(.seq_cst) and
                (err == error.BrokenPipe or err == error.ConnectionResetByPeer))
            {
                return;
            }
            self.failure = err;
        };
    }

    fn runFallible(self: *@This()) !void {
        const zio = self.io();
        var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
        defer stream.close(zio);
        self.captured = try readCapturedRequest(std.heap.c_allocator, zio, stream);
        var buffer: [16 * 1024]u8 = undefined;
        var writer = stream.writer(zio, &buffer);
        switch (self.mode) {
            .ok_sse => |sse_payload| {
                try writer.interface.print(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                    .{sse_payload.len},
                );
                try writer.interface.writeAll(sse_payload);
                try writer.interface.flush();
                self.reached_stage.store(true, .seq_cst);
                self.stage_reached_event.set(io_mod.getIo());
                return;
            },
            .truncated_chunked_sse => {
                try writer.interface.writeAll(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n20\r\ndata: {\"a\":",
                );
                try writer.interface.flush();
                return;
            },
            .stalled_sse => {
                try writer.interface.writeAll(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: text/event-stream\r\n" ++
                        "Connection: close\r\n\r\n" ++
                        "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_1\",\"status\":\"in_progress\"}}\n\n",
                );
                try writer.interface.flush();
            },
            .http_error => |resp| {
                try writer.interface.print("HTTP/1.1 {s}\r\nContent-Type: application/json\r\n", .{resp.status_line});
                if (resp.retry_after) |ra| {
                    try writer.interface.print("Retry-After: {s}\r\n", .{ra});
                }
                try writer.interface.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{resp.body.len});
                try writer.interface.writeAll(resp.body);
                try writer.interface.flush();
                self.reached_stage.store(true, .seq_cst);
                self.stage_reached_event.set(io_mod.getIo());
                return;
            },
            .error_body_splat => |body_bytes| {
                try writer.interface.print(
                    "HTTP/1.1 500 Internal Server Error\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
                    .{body_bytes},
                );
                try writer.interface.splatByteAll('e', body_bytes);
                try writer.interface.flush();
                self.reached_stage.store(true, .seq_cst);
                self.stage_reached_event.set(io_mod.getIo());
                return;
            },
        }
        self.reached_stage.store(true, .seq_cst);
        self.stage_reached_event.set(io_mod.getIo());
        while (!self.stopping.load(.seq_cst)) {
            self.stop_event.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            } }) catch |err| switch (err) {
                error.Timeout => break,
                error.Canceled => break,
            };
        }
    }
};

fn readCapturedRequest(alloc: Allocator, zio: std.Io, stream: std.Io.net.Stream) !CapturedRequest {
    var socket_buffer: [4096]u8 = undefined;
    var reader = stream.reader(zio, &socket_buffer);
    var head_buf: [16 * 1024]u8 = undefined;
    var head_len: usize = 0;
    while (head_len < head_buf.len) {
        head_buf[head_len] = try reader.interface.takeByte();
        head_len += 1;
        if (!std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) continue;
        const raw_head = head_buf[0 .. head_len - 4];
        const line_end = std.mem.find(u8, raw_head, "\r\n") orelse raw_head.len;
        const request_line = raw_head[0..line_end];
        var parts = std.mem.splitScalar(u8, request_line, ' ');
        const method = parts.next() orelse "";
        const target = parts.next() orelse "";
        const headers_slice = if (line_end + 2 <= raw_head.len) raw_head[line_end + 2 ..] else "";

        var content_length: usize = 0;
        var lines = std.mem.splitSequence(u8, headers_slice, "\r\n");
        while (lines.next()) |line| {
            const prefix = "content-length:";
            if (line.len < prefix.len or !std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) continue;
            content_length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10);
            break;
        }
        const body = try alloc.alloc(u8, content_length);
        errdefer alloc.free(body);
        if (content_length > 0) try reader.interface.readSliceAll(body);

        const owned_method = try alloc.dupe(u8, method);
        errdefer alloc.free(owned_method);
        const owned_target = try alloc.dupe(u8, target);
        errdefer alloc.free(owned_target);
        const owned_headers = try alloc.dupe(u8, headers_slice);
        return .{
            .method = owned_method,
            .target = owned_target,
            .headers_raw = owned_headers,
            .body = body,
        };
    }
    return error.TestRequestTooLarge;
}

const raw_answer_testing = @import("raw_answer_testing.zig");

const TestServerRun = struct {
    alloc: Allocator,
    fixture: TestResponseFixture,
    base_url: []u8,
    env: *raw_answer_testing.Env,
    state: TestRequestState = .{},

    fn start(alloc: Allocator, mode: TestResponseMode) !*@This() {
        const self = try alloc.create(@This());
        errdefer alloc.destroy(self);
        self.* = .{
            .alloc = alloc,
            .fixture = try TestResponseFixture.init(mode),
            .base_url = undefined,
            .env = undefined,
        };
        errdefer self.fixture.deinit(std.heap.c_allocator);
        try self.fixture.start();
        self.base_url = try alloc.print("http://127.0.0.1:{d}", .{self.fixture.port()});
        errdefer alloc.free(self.base_url);
        self.env = try raw_answer_testing.Env.install(alloc, &.{.{ base_url_env, self.base_url }});
        return self;
    }

    fn stream(self: *@This(), secret_value: []const u8, source: types.CredentialSource) !stream_provider.Result {
        var result = try agent_stream_provider.stream(self.alloc, self.state.request(secret_value, source));
        errdefer result.deinit(self.alloc);
        self.fixture.stop();
        if (self.fixture.failure) |err| return err;
        return result;
    }

    fn deinit(self: *@This()) void {
        self.env.deinit();
        self.alloc.free(self.base_url);
        self.fixture.deinit(std.heap.c_allocator);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn testInteractionSse(
    comptime id: []const u8,
    comptime text: []const u8,
    comptime output_tokens: []const u8,
) []const u8 {
    return "event: interaction.created\n" ++
        "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"" ++ id ++ "\",\"status\":\"in_progress\",\"object\":\"interaction\",\"model\":\"gemini-4-hydrogen\"}}\n\n" ++
        "event: step.start\n" ++
        "data: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"model_output\"}}\n\n" ++
        "event: step.delta\n" ++
        "data: {\"event_type\":\"step.delta\",\"index\":0,\"delta\":{\"type\":\"text\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "event: step.stop\n" ++
        "data: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
        "event: interaction.completed\n" ++
        "data: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"" ++ id ++ "\",\"status\":\"completed\",\"usage\":{\"total_input_tokens\":5,\"total_output_tokens\":" ++ output_tokens ++ "}}}\n\n" ++
        "event: done\n" ++
        "data: [DONE]\n\n";
}

test "only a gemini 400 with a sentence shows what Google says, and only when fx holds the key" {
    const alloc = std.testing.allocator;
    const refusal = "{\"error\":{\"message\":\"Function calling is not enabled for this model.\"}}";
    const Case = struct { status: u16 = 400, body: []const u8 = refusal, key: ?[]const u8 = "held-gemini-key", shows: []const u8 };
    for ([_]Case{
        .{ .shows = "Google says: Function calling is not enabled for this model." },
        .{ .key = null, .shows = "Gemini request failed (HTTP 400)." },
        .{ .status = 409, .shows = "Gemini request failed (HTTP 409)." },
        .{ .body = "", .shows = "Gemini request failed (HTTP 400)." },
        .{ .body = "<html>Bad Request</html>", .shows = "Gemini request failed (HTTP 400)." },
        .{ .body = "{\"error\":{\"code\":\"invalid_request\",\"message\":\" \"}}", .shows = "Gemini request failed (HTTP 400)." },
    }) |case| {
        const message = try formatFailedRequestMessage(alloc, case.status, case.body, case.key);
        defer alloc.free(message);
        try std.testing.expectEqualStrings(case.shows, message);
    }
}

test "Google Gemini constants match Google docs and 3600s stall budget" {
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com", default_base_url);
    try std.testing.expectEqualStrings("/v1beta/interactions", api_key_path);
    try std.testing.expectEqualStrings("/v1beta/interactions:createPerUserQuota", plan_path);
    try std.testing.expectEqual(@as(i64, 3_600), stream_stall_timeout_seconds);
    try std.testing.expectEqual(@as(i64, 3_600_000), bodyStallTimeoutMs(null));
    try std.testing.expect(!bundle_capabilities.sends_output_limit);
    try std.testing.expect(!bundle_capabilities.fx_search);
    try std.testing.expect(!bundle_capabilities.gateway_prompt_caching);
    try std.testing.expect(!bundle_capabilities.vision_fallback);
    try std.testing.expect(agent_stream_provider.project_replay_fn == gemini_interactions_protocol.project_replay);
}

test "Google Gemini base URL override accepts loopback HTTP only" {
    const alloc = std.testing.allocator;
    const default_url = try selectInteractionsEndpoint(alloc, null);
    defer alloc.free(default_url);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/interactions", default_url);

    for ([_][]const u8{
        "http://127.0.0.1:8080",
        "http://127.0.0.1:8080/",
        "http://localhost:9000",
        "http://[::1]:9001",
    }) |override| {
        errdefer std.debug.print("failed case: {s}\n", .{override});
        const url = try selectInteractionsEndpoint(alloc, override);
        defer alloc.free(url);
        try std.testing.expect(std.mem.endsWith(u8, url, "/v1beta/interactions"));
        try std.testing.expect(std.mem.find(u8, url, "?key=") == null);
    }

    for ([_][]const u8{
        "https://127.0.0.1:8080",
        "http://127.0.0.1",
        "http://evil.example.com:8080",
        "http://127.0.0.1:8080/?key=leak",
        "http://user@127.0.0.1:8080",
    }) |bad| {
        errdefer std.debug.print("failed case: {s}\n", .{bad});
        try std.testing.expectError(error.InvalidE2EGeminiBaseUrl, selectInteractionsEndpoint(alloc, bad));
    }
}

test "a model only the live list names sends no thinking level on auto and refuses a named one" {
    const alloc = std.testing.allocator;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hi." }};
    const body = try buildRequest(alloc, .{
        .model = "gemini-3.8-flash",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .reasoning = .auto },
    });
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gemini-3.8-flash\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "thinking_level") == null);
    try std.testing.expectError(
        error.UnsupportedGoogleThinkingLevel,
        resolveThinkingLevel("gemini-3.8-flash", types.ReasoningEffort.literal("high")),
    );
    const msg = try unsupportedThinkingLevelMessage(alloc, "gemini-3.8-flash", types.ReasoningEffort.literal("high"));
    defer alloc.free(msg);
    try std.testing.expectEqualStrings("gemini-3.8-flash does not support reasoning effort \"high\"; model has no known thinking levels", msg);
}

test "each Google model sends the exact thinking level for every fx effort or refuses it" {
    const alloc = std.testing.allocator;
    const literal = types.ReasoningEffort.literal;
    const efforts = [_]types.ReasoningEffort{
        .auto,             literal("none"), literal("minimal"), literal("low"),
        literal("medium"), literal("high"), literal("xhigh"),   literal("max"),
    };
    // One expected level for each effort above; "" means the body names no
    // level, so Google uses the model's own default, and null means fx
    // refuses the effort before it builds a body.
    const Row = struct { model: []const u8, levels: []const ?[]const u8 };
    const rows = [_]Row{
        .{ .model = "gemini-4-hydrogen", .levels = &.{ "", null, null, "low", "medium", "high", "xhigh", null } },
        .{ .model = "gemini-4-neon", .levels = &.{ "", null, null, "low", "medium", "high", "xhigh", null } },
        .{ .model = "gemini-4-carbon", .levels = &.{ "", null, null, "low", "medium", "high", null, null } },
        .{ .model = "gemini-3.5-flash-lite", .levels = &.{ "", null, "minimal", "low", "medium", "high", null, null } },
        .{ .model = "gemini-flash-lite-latest", .levels = &.{ "", null, "minimal", "low", "medium", "high", null, null } },
    };
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hi." }};
    for (rows) |row| {
        for (efforts, row.levels) |effort, level| {
            errdefer std.debug.print("failed case: model={s} effort={s}\n", .{ row.model, effort.label() });
            const request: stream_provider.RequestData = .{
                .model = row.model,
                .messages = &messages,
                .tool_choice = .none,
                .provider_options = .{ .reasoning = effort },
            };
            const expected = level orelse {
                if (buildRequest(alloc, request)) |body| {
                    alloc.free(body);
                    return error.TestExpectedUnsupportedGoogleThinkingLevel;
                } else |err| try std.testing.expectEqual(error.UnsupportedGoogleThinkingLevel, err);
                continue;
            };
            const body = try buildRequest(alloc, request);
            defer alloc.free(body);
            if (expected.len == 0) {
                try std.testing.expect(std.mem.find(u8, body, "thinking_level") == null);
                continue;
            }
            const field = try alloc.print("\"thinking_level\":\"{s}\"", .{expected});
            defer alloc.free(field);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"thinking_level\""));
            try std.testing.expect(std.mem.find(u8, body, field) != null);
        }
    }

    const live_only = try buildRequest(alloc, .{
        .model = "gemini-3.8-flash",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .reasoning = .auto },
    });
    defer alloc.free(live_only);
    try std.testing.expect(std.mem.find(u8, live_only, "thinking_level") == null);
}

test "the model list URL asks for one full page and percent-encodes the page token" {
    const alloc = std.testing.allocator;
    const first = try selectModelsUrl(alloc, null, null);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000", first);
    const next = try selectModelsUrl(alloc, "http://127.0.0.1:9/", "a/b+c=~");
    defer alloc.free(next);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1beta/models?pageSize=1000&pageToken=a%2Fb%2Bc%3D~", next);
    try std.testing.expectError(error.InvalidE2EGeminiBaseUrl, selectModelsUrl(alloc, "https://example.com", null));
}

test "Google Gemini buildRequest uses .google provider and validates thinking level" {
    const alloc = std.testing.allocator;
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read",
        .input_schema = .{},
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hi." }};
    const body = try buildRequest(alloc, .{
        .model = "gemini-4-hydrogen",
        .instructions = &instructions,
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = .auto },
        .max_output_tokens = 65_536,
    });
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gemini-4-hydrogen\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"store\":false") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"stream\":true") != null);
    // Auto names no level: Google uses the model's own default.
    try std.testing.expect(std.mem.find(u8, body, "thinking_level") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_output_tokens\"") == null);

    try std.testing.expectError(
        error.UnsupportedGoogleThinkingLevel,
        buildRequest(alloc, .{
            .model = "gemini-4-hydrogen",
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = .{ .reasoning = types.ReasoningEffort.literal("minimal") },
        }),
    );

    const msg = try unsupportedThinkingLevelMessage(alloc, "gemini-4-hydrogen", types.ReasoningEffort.literal("minimal"));
    defer alloc.free(msg);
    try std.testing.expect(std.mem.find(u8, msg, "gemini-4-hydrogen") != null);
    try std.testing.expect(std.mem.find(u8, msg, "low, medium, high, xhigh") != null);
}

test "Google Gemini unsupported effort fails before admission and before sending" {
    var state: TestRequestState = .{};
    var request = state.request("test-gemini-key", .gemini_api_key);
    request.model = "gemini-4-carbon";
    request.provider_options = .{ .reasoning = types.ReasoningEffort.literal("xhigh") };

    try std.testing.expectError(
        error.UnsupportedGoogleThinkingLevel,
        agent_stream_provider.stream(std.testing.allocator, request),
    );
    try std.testing.expectEqual(@as(usize, 0), state.admission.calls);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, state.delivery.load());
}

test "Google Gemini rejects non-Gemini credentials and invalid API keys before admission" {
    var state: TestRequestState = .{};
    try std.testing.expectError(
        error.GeminiCredentialRequired,
        agent_stream_provider.stream(std.testing.allocator, state.request("gateway-key", .ai_gateway_api_key)),
    );
    try std.testing.expectError(
        error.InvalidGeminiApiKey,
        agent_stream_provider.stream(std.testing.allocator, state.request("bad\r\nkey", .gemini_api_key)),
    );
    try std.testing.expectEqual(@as(usize, 0), state.admission.calls);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, state.delivery.load());
}

test "Google Gemini API key request goes to /v1beta/interactions with x-goog-api-key and no Authorization or DPoP" {
    const alloc = std.testing.allocator;
    const run = try TestServerRun.start(alloc, .{ .ok_sse = testInteractionSse("int_1", "hello from test", "3") });
    defer run.deinit();

    var result = try run.stream("test-gemini-secret-key", .gemini_api_key);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), run.state.admission.calls);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.possibly_sent, run.state.delivery.load());
    try std.testing.expectEqualStrings("hello from test", result.completed.completion.content.?);
    try std.testing.expectEqualStrings("POST", run.fixture.captured.method);
    try std.testing.expectEqualStrings("/v1beta/interactions", run.fixture.captured.target);
    try std.testing.expect(std.mem.find(u8, run.fixture.captured.target, "key=") == null);
    try std.testing.expectEqualStrings("test-gemini-secret-key", run.fixture.captured.headerValue("x-goog-api-key").?);
    try std.testing.expectEqualStrings("text/event-stream", run.fixture.captured.headerValue("accept").?);
    try std.testing.expectEqualStrings("application/json", run.fixture.captured.headerValue("content-type").?);
    try std.testing.expectEqualStrings(gateway_client.user_agent, run.fixture.captured.headerValue("user-agent").?);
    try std.testing.expect(run.fixture.captured.headerValue("authorization") == null);
    try std.testing.expect(run.fixture.captured.headerValue("dpop") == null);
    try std.testing.expect(run.fixture.captured.headerValue("x-goog-user-project") == null);
    try std.testing.expect(std.mem.find(u8, run.fixture.captured.body, "\"store\":false") != null);
    try std.testing.expect(std.mem.find(u8, run.fixture.captured.body, "\"stream\":true") != null);
}

test "Google Gemini 429 daily-limit and 403 plan errors map to quota_exhausted and forbidden" {
    const alloc = std.testing.allocator;
    const daily_body =
        \\{"error":{"code":"too_many_requests","message":"You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps. Your daily limit refreshes in 5 hours, 18 minutes. Until then, you can switch to other models."}}
    ;
    const plan_body =
        \\{"error":{"code":403,"message":"Your account is not eligible for this request. Secret test-gemini-secret-key echoed.","status":"PERMISSION_DENIED"}}
    ;

    {
        const run = try TestServerRun.start(alloc, .{ .http_error = .{
            .status_line = "429 Too Many Requests",
            .retry_after = "19104",
            .body = daily_body,
        } });
        defer run.deinit();

        var result = try run.stream("test-gemini-secret-key", .gemini_api_key);
        defer result.deinit(alloc);

        try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, result.failed.kind);
        try std.testing.expectEqual(std.http.Status.too_many_requests, result.failed.http_status.?);
        try std.testing.expectEqual(@as(?u64, 19104), result.failed.retry_after_seconds);
        try std.testing.expectEqualStrings(
            "Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min. Switch models or try again after reset.",
            result.failed.detail.?,
        );
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "Or use a Gemini API key") == null);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "one.google.com") == null);
    }

    {
        const run = try TestServerRun.start(alloc, .{ .http_error = .{
            .status_line = "403 Forbidden",
            .body = plan_body,
        } });
        defer run.deinit();

        var result = try run.stream("test-gemini-secret-key", .gemini_api_key);
        defer result.deinit(alloc);

        try std.testing.expectEqual(stream_provider.FailureKind.forbidden, result.failed.kind);
        try std.testing.expectEqual(std.http.Status.forbidden, result.failed.http_status.?);
        try std.testing.expect(std.mem.startsWith(u8, result.failed.detail.?, "Google refused this Gemini API key (HTTP 403)."));
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "Google AI Ultra plan") == null);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "test-gemini-secret-key") == null);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "***") != null);
    }
}

test "Google Gemini formatResetDuration formats seconds into days, hours, and minutes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        seconds: u64,
        expected: []const u8,
    }{
        .{ .seconds = 0, .expected = "under a minute" },
        .{ .seconds = 59, .expected = "under a minute" },
        .{ .seconds = 60, .expected = "1 min" },
        .{ .seconds = 3_599, .expected = "59 min" },
        .{ .seconds = 3_600, .expected = "1 h" },
        .{ .seconds = 19_104, .expected = "5 h 18 min" },
        .{ .seconds = 86_399, .expected = "23 h 59 min" },
        .{ .seconds = 86_400, .expected = "1 d" },
        .{ .seconds = 90_000, .expected = "1 d 1 h" },
        .{ .seconds = 2_591_999, .expected = "29 d 23 h" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {d} seconds\n", .{case.seconds});
        const formatted = try formatResetDuration(alloc, case.seconds);
        defer alloc.free(formatted);
        try std.testing.expectEqualStrings(case.expected, formatted);
    }
}

const monthly_allowance_body = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"You have reached your monthly allowance.\"}}";

test "Google Gemini classifyHttpFailure covers every gemini_errors Classification across routes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        route: Route = .api_key,
        status: std.http.Status,
        body: []const u8,
        retry_after: ?[]const u8 = null,
        secret_value: ?[]const u8 = null,
        kind: stream_provider.FailureKind,
        needle: []const u8,
        interactive_needle: ?[]const u8 = null,
        forbidden_needle: ?[]const u8 = null,
        interactive_forbidden_needle: ?[]const u8 = null,
        expected_retry_after: ?u64 = null,
        needs_account_change: bool = false,
    }{
        .{
            .status = .too_many_requests,
            .body = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"Requests per minute limit exceeded.\"}}",
            .retry_after = "7",
            .kind = .rate_limited,
            .needle = "Rate limited",
            .expected_retry_after = 7,
        },
        .{
            .route = .api_key,
            .status = .too_many_requests,
            .body = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps.\"}}",
            .retry_after = "19104",
            .kind = .quota_exhausted,
            .needle = "Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min. Switch models or try again after reset.",
            .forbidden_needle = "Or use a Gemini API key.",
            .expected_retry_after = 19104,
        },
        .{
            .route = .plan,
            .status = .too_many_requests,
            .body = monthly_allowance_body,
            .retry_after = "86400",
            .kind = .quota_exhausted,
            .needle = "Monthly Google AI Ultra plan allowance used up; resets in 1 d. All Gemini models share it. Use a Gemini API key: fx login google --api-key. Help: https://ai.dev/connect",
            .interactive_needle = "Monthly Google AI Ultra plan allowance used up; resets in 1 d. All Gemini models share it \u{00b7} Use a Gemini API key: /provider google api-key \u{00b7} Help: https://ai.dev/connect",
            .forbidden_needle = "Switch models",
            .interactive_forbidden_needle = "/model",
            .expected_retry_after = 86400,
        },
        .{
            .route = .plan,
            .status = .too_many_requests,
            .body = monthly_allowance_body,
            .retry_after = "30",
            .kind = .quota_exhausted,
            .needle = "Monthly Google AI Ultra plan allowance used up. All Gemini models share it. Use a Gemini API key: fx login google --api-key. Help: https://ai.dev/connect",
            .interactive_needle = "Monthly Google AI Ultra plan allowance used up. All Gemini models share it \u{00b7} Use a Gemini API key: /provider google api-key",
            .forbidden_needle = "resets in",
            .interactive_forbidden_needle = "resets in",
        },
        .{
            .route = .plan,
            .status = .too_many_requests,
            .body = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps.\"}}",
            .retry_after = "45",
            .kind = .quota_exhausted,
            .needle = "Monthly Google AI Ultra plan allowance used up. All Gemini models share it.",
            .interactive_needle = "Use a Gemini API key: /provider google api-key",
            .forbidden_needle = "gemini-4-hydrogen",
            .interactive_forbidden_needle = "/model",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"message\":\"gemini-3.5-flash is not supported for per-user quota.\"}}",
            .kind = .invalid_request,
            .needle = "unavailable on this route",
        },
        .{
            .route = .plan,
            .status = .payment_required,
            .body = "{\"error\":{\"message\":\"Plan required.\"}}",
            .kind = .forbidden,
            .needle = "Your Google account needs an active Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: https://ai.dev/ultra. Or use a Gemini API key: fx login google --api-key.",
            .interactive_needle = "Use a Gemini API key: /provider google api-key",
            .needs_account_change = true,
        },
        .{
            .route = .api_key,
            .status = .forbidden,
            .body = "{\"error\":{\"message\":\"API key expired for secret-k.\"}}",
            .secret_value = "secret-k",
            .kind = .forbidden,
            .needle = "Google refused this Gemini API key (HTTP 403).",
            .forbidden_needle = "secret-k",
        },
        .{
            .route = .plan,
            .status = .forbidden,
            .body = "{\"error\":{\"message\":\"insufficient authentication scopes\"}}",
            .kind = .forbidden,
            .needle = "Sign in with Google again.",
        },
        .{
            .route = .api_key,
            .status = .forbidden,
            .body = "{\"error\":{\"message\":\"insufficient authentication scopes\"}}",
            .kind = .forbidden,
            .needle = "Google refused this Gemini API key (HTTP 403).",
            .forbidden_needle = "Sign in with Google",
        },
        .{
            .status = .forbidden,
            .body = "{\"error\":{\"message\":\"OAuth client is not authorized.\"}}",
            .kind = .forbidden,
            .needle = "Google has turned off sign-in for fx. Use a Gemini API key, or update fx.",
            .forbidden_needle = "OAuth",
        },
        .{
            .status = .forbidden,
            .body = "{\"error\":{\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"SERVICE_DISABLED\"}]}}",
            .kind = .forbidden,
            .needle = "disabled for this Google project",
        },
        .{
            .status = .not_found,
            .body = "{\"error\":{\"message\":\"Not found.\"}}",
            .kind = .provider_error,
            .needle = "not allowlisted",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"message\":\"User location is not supported.\"}}",
            .kind = .invalid_request,
            .needle = "current location",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"message\":\"Stored interactions aren't supported.\"}}",
            .kind = .invalid_request,
            .needle = "stateless mode",
        },
        .{
            .route = .plan,
            .status = .unauthorized,
            .body = "{\"error\":{\"message\":\"Invalid token.\"}}",
            .kind = .unauthorized,
            .needle = "Sign in with Google again.",
        },
        .{
            .route = .api_key,
            .status = .unauthorized,
            .body = "{\"error\":{\"message\":\"API key not valid.\"}}",
            .kind = .unauthorized,
            .needle = "Google refused this Gemini API key (HTTP 401).",
            .forbidden_needle = "Sign in with Google",
        },
        .{
            .status = .service_unavailable,
            .body = "{\"error\":{\"message\":\"Unavailable.\"}}",
            .kind = .unavailable,
            .needle = "HTTP 503",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"message\":\"Invalid argument.\"}}",
            .kind = .invalid_request,
            .needle = "HTTP 400",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"code\":\"invalid_request\",\"message\":\"The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).\"}}",
            .kind = .invalid_request,
            .needle = "exceeds the context window",
        },
        .{
            .status = .bad_request,
            .body = "{\"error\":{\"message\":\"Input exceeds the context window.\"}}",
            .kind = .invalid_request,
            .needle = "exceeds the context window",
        },
        .{
            .route = .api_key,
            .status = .bad_request,
            .body = "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\",\"domain\":\"googleapis.com\"}]}}",
            .kind = .forbidden,
            .needle = "Google refused this Gemini API key. Paste a valid key: fx login google --api-key.",
            .interactive_needle = "Google refused this Gemini API key. Paste a valid key: /provider google api-key",
            .needs_account_change = true,
            .forbidden_needle = "API key not valid",
        },
        .{
            .route = .plan,
            .status = .bad_request,
            .body = "{\"error\":{\"code\":400,\"message\":\"API key not valid. Please pass a valid API key.\",\"status\":\"INVALID_ARGUMENT\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.ErrorInfo\",\"reason\":\"API_KEY_INVALID\",\"domain\":\"googleapis.com\"}]}}",
            .kind = .forbidden,
            .needle = "Your Google account needs an active Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: https://ai.dev/ultra. Or use a Gemini API key: fx login google --api-key.",
            .interactive_needle = "Use a Gemini API key: /provider google api-key",
            .needs_account_change = true,
        },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s} route, {s}, {s}\n", .{ @tagName(case.route), @tagName(case.status), case.body });
        const plan = try classifyHttpFailure(alloc, case.route, "gemini-4-hydrogen", case.status, case.body, case.retry_after, case.secret_value);
        defer alloc.free(plan.message);
        defer if (plan.interactive_message) |msg| alloc.free(msg);
        try std.testing.expectEqual(case.kind, plan.kind);
        try std.testing.expectEqual(case.needs_account_change, plan.needs_account_change);
        try std.testing.expectEqual(case.expected_retry_after, plan.retry_after_seconds);
        try std.testing.expect(std.mem.find(u8, plan.message, case.needle) != null);
        if (case.forbidden_needle) |forbidden| {
            try std.testing.expect(std.mem.find(u8, plan.message, forbidden) == null);
        }
        if (case.interactive_needle) |interactive| {
            try std.testing.expect(plan.interactive_message != null);
            try std.testing.expect(std.mem.find(u8, plan.interactive_message.?, interactive) != null);
            if (case.interactive_forbidden_needle) |forbidden| {
                try std.testing.expect(std.mem.find(u8, plan.interactive_message.?, forbidden) == null);
            }
        } else {
            try std.testing.expect(plan.interactive_message == null);
        }
    }
    const plan_not_entitled = try classifyHttpFailure(alloc, .plan, "gemini-4-hydrogen", .forbidden, "{\"error\":{\"message\":\"Plan required.\"}}", null, null);
    defer alloc.free(plan_not_entitled.message);
    defer if (plan_not_entitled.interactive_message) |msg| alloc.free(msg);
    try std.testing.expect(std.mem.endsWith(u8, plan_not_entitled.message, "Or use a Gemini API key: fx login google --api-key."));
    try std.testing.expect(std.mem.find(u8, plan_not_entitled.interactive_message.?, "Upgrade to Google AI Ultra: https://ai.dev/ultra \u{00b7} Use a Gemini API key: /provider google api-key") != null);
    try std.testing.expect(std.mem.find(u8, plan_not_entitled.interactive_message.?, "Google AI Ultra subscription") != null);
}

test "Google Gemini refused API key 400 tells the person which key to paste" {
    const alloc = std.testing.allocator;
    const invalid_key_body =
        \\{"error":{"code":400,"message":"API key not valid. Please pass a valid API key.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID","domain":"googleapis.com","metadata":{"service":"generativelanguage.googleapis.com"}}]}}
    ;
    const run = try TestServerRun.start(alloc, .{ .http_error = .{
        .status_line = "400 Bad Request",
        .body = invalid_key_body,
    } });
    defer run.deinit();

    var result = try run.stream("test-gemini-secret-key", .gemini_api_key);
    defer result.deinit(alloc);

    try std.testing.expectEqual(stream_provider.FailureKind.forbidden, result.failed.kind);
    try std.testing.expect(result.failed.needs_account_change);
    try std.testing.expectEqual(std.http.Status.bad_request, result.failed.http_status.?);
    try std.testing.expectEqualStrings(
        "Google refused this Gemini API key. Paste a valid key: fx login google --api-key.",
        result.failed.detail.?,
    );
    try std.testing.expectEqualStrings(
        "Google refused this Gemini API key. Paste a valid key: /provider google api-key",
        result.failed.interactive_detail.?,
    );
}

test "Google Gemini's refusal detail shows none of the bytes of a key that its cut splits" {
    const alloc = std.testing.allocator;
    const key = "SECRET_MARK_0123456789";
    const stars: [key.len]u8 = @splat('*');
    const kept_bytes = types.provider_failure_detail_max_bytes - "...".len;
    for ([_]bool{ false, true }) |escaped| for ([_]usize{ 1, 9, key.len - 1 }) |before_cut| {
        const message = try raw_answer_testing.messageQuotingAt(alloc, key, kept_bytes - before_cut, escaped, 40);
        defer alloc.free(message);
        const body = try alloc.print("{{\"error\":{{\"code\":403,\"message\":\"{s}\"}}}}", .{message});
        defer alloc.free(body);
        const detail = (try extractRedactedRefusalDetail(alloc, body, key, .or_whole_body)).?;
        defer secret.zeroAndFree(alloc, detail);
        try std.testing.expectEqual(types.provider_failure_detail_max_bytes, detail.len);
        try std.testing.expectEqualStrings(stars[0..before_cut], detail[kept_bytes - before_cut .. kept_bytes]);
        try std.testing.expectEqualStrings("...", detail[kept_bytes..]);
        try std.testing.expectEqual(@as(u8, ' '), detail[kept_bytes - before_cut - 1]);
    };
}

test "Google Gemini's refusal detail with no key near its cut keeps every byte before it" {
    const alloc = std.testing.allocator;
    const key = "SECRET_MARK_0123456789";
    const message = try raw_answer_testing.messageQuotingAt(alloc, key, 40, false, 800);
    defer alloc.free(message);
    const body = try alloc.print("{{\"error\":{{\"code\":403,\"message\":\"{s}\"}}}}", .{message});
    defer alloc.free(body);
    const detail = (try extractRedactedRefusalDetail(alloc, body, key, .or_whole_body)).?;
    defer secret.zeroAndFree(alloc, detail);
    const filler: [39]u8 = @splat('x');
    const stars: [key.len]u8 = @splat('*');
    const head = &filler ++ " " ++ &stars ++ " ";
    const tail: [types.provider_failure_detail_max_bytes - "...".len - head.len]u8 = @splat('y');
    try std.testing.expectEqualStrings(head ++ &tail ++ "...", detail);
}

test "Google Gemini's refusal detail keeps the shared limit and leaves out a link that its cut would split" {
    const alloc = std.testing.allocator;
    const filler = text_utils.repeat("x", types.provider_failure_detail_max_bytes - 40);
    const body = "{\"error\":{\"code\":403,\"message\":\"" ++ filler ++ " https://example.com/" ++ text_utils.repeat("a", 60) ++ " then retry.\"}}";
    const detail = (try extractRedactedRefusalDetail(alloc, body, null, .or_whole_body)).?;
    defer secret.zeroAndFree(alloc, detail);
    try std.testing.expectEqualStrings(filler ++ "...", detail);
}

test "Google Gemini's plain-text refusal shows none of a key that its parse bound splits" {
    const alloc = std.testing.allocator;
    const key = "AIza-hostile-key-0123456789abcdef";
    // The key runs from byte 8185 across the parse bound at 8192, so the
    // bound leaves out its 7 masked bytes, and only spaces are left.
    const spaces: [max_refusal_parse_bytes - 7]u8 = @splat(' ');
    const body = &spaces ++ key;
    const detail = try extractRedactedRefusalDetail(alloc, body, key, .or_whole_body);
    defer if (detail) |text| secret.zeroAndFree(alloc, text);
    try std.testing.expectEqual(@as(?[]u8, null), detail);
}

test "Google Gemini's refusal detail keeps no start of a key fx does not hold that its cut or its parse bound splits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const alloc = std.testing.allocator;
    // Neither key is the one fx sent, so only the shown text's mask can find
    // them: the first whole, the second by the `...` the provider cut it with.
    const kept_bytes = types.provider_failure_detail_max_bytes - "...".len;
    for ([_][]const u8{ "AIzaSyLeakWhole0123456789abcdefghijklm", "AIzaLeakCut..." }) |key| {
        for (1..key.len) |before_cut| {
            const message = try raw_answer_testing.messageQuotingAt(alloc, key, kept_bytes - before_cut, false, 40);
            defer alloc.free(message);
            const body = try alloc.print("{{\"error\":{{\"code\":403,\"message\":\"{s}\"}}}}", .{message});
            defer alloc.free(body);
            const detail = (try extractRedactedRefusalDetail(alloc, body, "held-gemini-key", .or_whole_body)).?;
            defer secret.zeroAndFree(alloc, detail);
            const shown = try text_utils.maskSecretsCutShort(arena, detail);
            try std.testing.expect(std.mem.find(u8, shown, "Leak") == null);
            try std.testing.expect(std.mem.startsWith(u8, detail, "xxxx"));
        }
    }

    // The parse bound splits a key the plain-text body leads with, and only
    // spaces come before it.
    const key = "AIzaSyLeakBound0123456789abcdefghijklm";
    const spaces: [max_refusal_parse_bytes - 7]u8 = @splat(' ');
    const detail = try extractRedactedRefusalDetail(alloc, &spaces ++ key, "held-gemini-key", .or_whole_body);
    defer if (detail) |text| secret.zeroAndFree(alloc, text);
    try std.testing.expectEqual(@as(?[]u8, null), detail);
}

test "a Gemini API key refusal masks a JSON-escaped key with an edge space before it trims the message" {
    const alloc = std.testing.allocator;
    const Case = struct { key: []const u8, body: []const u8, detail: []const u8 };
    const stars: [34]u8 = @splat('*');
    // The escape hides each key from the mask of the raw body, and its parse
    // decodes it whole, edge space and all.
    const cases = [_]Case{
        // The trailing space ends the message.
        .{
            .key = "AIza-hostile-key-0123456789abcdef ",
            .body = "{\"error\":{\"code\":403,\"message\":\"refused \\u0041Iza-hostile-key-0123456789abcdef \"}}",
            .detail = "refused " ++ &stars,
        },
        // The leading space starts it.
        .{
            .key = " AIza-hostile-key-0123456789abcdef",
            .body = "{\"error\":{\"code\":403,\"message\":\" \\u0041Iza-hostile-key-0123456789abcdef refused\"}}",
            .detail = &stars ++ " refused",
        },
    };
    for (cases) |case| {
        const message = try formatRefusedApiKeyMessage(alloc, 403, case.body, case.key);
        defer secret.zeroAndFree(alloc, message);
        try stream_fuzz.expectNoPieceOf(message, case.key);
        const expected = try alloc.print("Google refused this Gemini API key (HTTP 403). {s}", .{case.detail});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, message);
    }
}

test "a Gemini 429 allowance message shows no piece of a key with a space that its body quotes" {
    const alloc = std.testing.allocator;
    // The classify cuts a model name at a space, so it would keep only the
    // key's first half, which no mask after it finds.
    const key = "AIza-hostile kqx-0123456789abcdef";
    const bodies = [_][]const u8{
        "{\"error\":{\"message\":\"You've reached today's limit for AIza-hostile kqx-0123456789abcdef\"}}",
        // JSON-escaped, the classify reads a decoded copy, which it never quotes.
        "{\"error\":{\"message\":\"You've reached today's limit for \\u0041Iza-hostile kqx-0123456789abcdef\"}}",
    };
    for (bodies) |body| for ([_]Route{ .api_key, .plan }) |route| {
        const plan = try classifyHttpFailure(alloc, route, "gemini-4-hydrogen", .too_many_requests, body, null, key);
        defer secret.zeroAndFree(alloc, plan.message);
        defer if (plan.interactive_message) |text| secret.zeroAndFree(alloc, text);
        try std.testing.expect(plan.daily_limit);
        try stream_fuzz.expectNoPieceOf(plan.message, key);
        if (plan.interactive_message) |text| try stream_fuzz.expectNoPieceOf(text, key);
    };
}

const stream_fuzz = @import("stream_fuzz_testing.zig");

fn fuzzRefusalShowsNoKeyPiece(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try stream_fuzz.heldKeyText(arena, smith, max_refusal_parse_bytes + 512);
    const body = if (smith.boolWeighted(1, 1))
        try arena.print("{{\"error\":{{\"code\":403,\"message\":{f},\"status\":\"PERMISSION_DENIED\"}}}}", .{std.json.fmt(text, .{})})
    else
        text;
    const message = try formatRefusedApiKeyMessage(std.testing.allocator, 403, body, stream_fuzz.held_key);
    defer secret.zeroAndFree(std.testing.allocator, message);
    try stream_fuzz.expectNoPieceOf(message, stream_fuzz.held_key);
}

test "a Gemini API key refusal shows no piece of the key, wherever the key falls in its body" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        // Spaces push the key across the parse bound.
        fuzz_seed.encode(&.{ .{ .bytes = &@as([max_refusal_parse_bytes - 7]u8, @splat(0xc0)) }, .{ .int = 1 }, .{ .int = max_refusal_parse_bytes - 7 }, .{ .int = 0 } }),
        // The key across the detail's cut, in a JSON refusal.
        fuzz_seed.encode(&.{ .{ .bytes = &@as([700]u8, @splat('x')) }, .{ .int = 1 }, .{ .int = types.provider_failure_detail_max_bytes - 8 }, .{ .int = 1 } }),
    };
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzRefusalShowsNoKeyPiece, &seeds);
    try std.testing.fuzz({}, fuzzRefusalShowsNoKeyPiece, .{
        .corpus = &(.{""} ++ seeds ++ @import("fuzz_corpus").gemini_refusal_key.*),
    });
}

test "Google Gemini error body reader bounds oversized payloads" {
    const alloc = std.testing.allocator;
    inline for (.{ max_error_body_bytes, max_error_body_bytes + 1 }) |body_len| {
        errdefer std.debug.print("failed case: {d}\n", .{body_len});
        const run = try TestServerRun.start(alloc, .{ .error_body_splat = body_len });
        defer run.deinit();

        var result = try run.stream("test-gemini-key", .gemini_api_key);
        defer result.deinit(alloc);

        try std.testing.expectEqual(stream_provider.FailureKind.server_error, result.failed.kind);
        try std.testing.expectEqualStrings("Gemini service error (HTTP 500); please retry.", result.failed.detail.?);
    }
}

test "Google Gemini wipes an error body that quotes the key, its parse, and its copies, over the limit too" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // A short body fits the refusal parse, which copies its message out.
    for ([_]usize{ 64, 16 * 1024, max_error_body_bytes }) |pad| {
        errdefer std.debug.print("failed case: {d}\n", .{pad});
        const body = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", pad);
        defer std.testing.allocator.free(body);
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const run = try TestServerRun.start(scan.allocator(), .{ .http_error = .{
            .status_line = "401 Unauthorized",
            .body = body,
        } });
        defer run.deinit();

        var result = try run.stream("SECRET_MARK", .gemini_api_key);
        try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "SECRET_MARK") == null);
        result.deinit(scan.allocator());
        try scan.expectWiped();
    }
}

test "Google Gemini plan route wipes every block that held its bearer token" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The refusal does not quote the token, so only the bearer header's
    // blocks can hold it.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const run = try TestServerRun.start(scan.allocator(), .{ .http_error = .{
        .status_line = "402 Payment Required",
        .body = "{\"error\":{\"message\":\"Plan required.\"}}",
    } });
    defer run.deinit();

    var result = try run.stream("ya29.SECRET_MARK-plan-token", .google_subscription);
    try std.testing.expectEqual(stream_provider.FailureKind.forbidden, result.failed.kind);
    result.deinit(scan.allocator());
    try scan.expectWiped();
}

const quota_body_prefix = "{\"error\":{\"code\":429,\"message\":\"Quota exceeded.\",\"details\":[{\"@type\":\"type.googleapis.com/google.rpc.QuotaFailure\",\"violations\":[{\"quotaId\":\"GenerateContentRequestsPerDayPerUserPerProjectPerModel\",\"quotaDimensions\":{\"model\":\"SECRET_MARK\"},\"quotaValue\":\"";
const daily_limit_quoting_body = quota_body_prefix ++ "250\"}]}]}}";
const zero_quota_quoting_body = quota_body_prefix ++ "0\"}]}]}}";
const plan_link_quoting_body = "{\"error\":{\"code\":402,\"message\":\"Upgrade at https://one.google.com/ai?u=SECRET_MARK to continue.\"}}";

test "Google Gemini wipes every message it prints from a refusal's model or plan link" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // Google's refusal names the model and the plan link, and both can
    // quote the key or token the request sent.
    const cases = [_]struct {
        name: []const u8,
        source: types.CredentialSource,
        status_line: []const u8,
        body: []const u8,
        kind: stream_provider.FailureKind,
    }{
        .{ .name = "an API key's daily limit", .source = .gemini_api_key, .status_line = "429 Too Many Requests", .body = daily_limit_quoting_body, .kind = .quota_exhausted },
        .{ .name = "an API key with no quota", .source = .gemini_api_key, .status_line = "429 Too Many Requests", .body = zero_quota_quoting_body, .kind = .invalid_request },
        .{ .name = "a subscription's daily limit", .source = .google_subscription, .status_line = "429 Too Many Requests", .body = daily_limit_quoting_body, .kind = .quota_exhausted },
        .{ .name = "a subscription's plan link", .source = .google_subscription, .status_line = "402 Payment Required", .body = plan_link_quoting_body, .kind = .forbidden },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        // A subscription's allowance 429 pauses the plan; each case is a
        // fresh account.
        defer google_plan_pause.clear();
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const run = try TestServerRun.start(scan.allocator(), .{ .http_error = .{
            .status_line = case.status_line,
            .body = case.body,
        } });
        defer run.deinit();

        var result = try run.stream("SECRET_MARK", case.source);
        try std.testing.expectEqual(case.kind, result.failed.kind);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "SECRET_MARK") == null);
        result.deinit(scan.allocator());
        try scan.expectWiped();
    }
}

test "Google Gemini wipes a refusal's messages when it runs out of memory reading them" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The token is not the marker, so masking keeps the body's text in each
    // message; an allocation that fails partway frees them on error paths.
    for ([_]struct { name: []const u8, body: []const u8, status_line: []const u8 }{
        .{ .name = "a subscription's daily limit", .body = daily_limit_quoting_body, .status_line = "429 Too Many Requests" },
        .{ .name = "a subscription with no quota", .body = zero_quota_quoting_body, .status_line = "429 Too Many Requests" },
        .{ .name = "a subscription's plan link", .body = plan_link_quoting_body, .status_line = "402 Payment Required" },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const body = case.body;
        const status_line = case.status_line;
        var failed_runs: usize = 0;
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            errdefer std.debug.print("failing allocation: {d}\n", .{fail_index});
            // The plan token's allowance 429 pauses the plan; each run reads
            // the refusal from the server again.
            defer google_plan_pause.clear();
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            var once: testing_allocator.OneShotFailure = .{ .child = scan.allocator(), .fail_index = fail_index };
            const run = try TestServerRun.start(std.testing.allocator, .{ .http_error = .{
                .status_line = status_line,
                .body = body,
            } });
            defer run.deinit();
            var request = run.state.request("ya29.plan-token", .google_subscription);
            request.prepared_request_body = "{}";
            if (agent_stream_provider.stream(once.allocator(), request)) |finished| {
                var result = finished;
                result.deinit(once.allocator());
                run.fixture.stop();
                if (!once.induced) break;
            } else |_| {
                run.fixture.stop();
                failed_runs += 1;
                try std.testing.expectEqual(@as(usize, 0), scan.holding);
            }
        }
        try std.testing.expect(failed_runs > 0);
    }
}

test "Google Gemini wipes a stream's unmasked failure detail when a cancel or deadline ends the stream first" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The stream's own error is masked only after the watch lets the result
    // through, so the watch's error drops it as the server sent it.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const detail = try scan.allocator().dupe(u8, "{\"error\":{\"message\":\"refused SECRET_MARK\"}}");
    const consumed: stream_provider.Result = .{ .failed = .{ .kind = .unauthorized, .detail = detail, .ownership = .owned } };
    try std.testing.expectError(error.Cancelled, finishConsumedStream(scan.allocator(), consumed, error.Cancelled, "SECRET_MARK"));
    try std.testing.expectEqual(@as(usize, 1), scan.released);
    try scan.expectWiped();
}

fn expectStreamErrorWiped(comptime error_sse: []const u8) !void {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const run = try TestServerRun.start(scan.allocator(), .{ .ok_sse = interaction_created_sse ++ error_sse });
    defer run.deinit();

    var result = try run.stream("SECRET_MARK", .gemini_api_key);
    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
    try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "SECRET_MARK") == null);
    result.deinit(scan.allocator());
    try scan.expectWiped();
}

const interaction_created_sse = "event: interaction.created\n" ++
    "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_1\",\"status\":\"in_progress\"}}\n\n";

test "Google Gemini wipes every copy of the key that a stream's error event quotes" {
    // The event's frame, its parse, and its detail before the mask each hold the key.
    try expectStreamErrorWiped("event: error\n" ++
        "data: {\"event_type\":\"error\",\"error\":{\"message\":\"refused SECRET_MARK\",\n" ++
        "data: \"code\":\"unauthenticated\"}}\n\n");
}

test "Google Gemini wipes the key that a stream's error event writes as a JSON escape" {
    // Only the parse decodes `\u0053ECRET_MARK` into the key.
    try expectStreamErrorWiped("event: error\n" ++
        "data: {\"event_type\":\"error\",\"error\":{\"code\":\"unauthenticated\",\"message\":\"refused \\u0053ECRET_MARK\"}}\n\n");
}

test "Google Gemini cancel stops an open stream fast" {
    const alloc = std.testing.allocator;
    const server = try TestServerRun.start(alloc, .stalled_sse);
    defer server.deinit();
    const request = server.state.request("test-gemini-key", .gemini_api_key);

    const Canceller = struct {
        flag: *std.atomic.Value(bool),
        event: *std.Io.Event,
        reached: bool = false,
        fn run(self: *@This()) void {
            self.reached = testing_event.setInTime(self.event);
            self.flag.store(true, .seq_cst);
        }
    };
    var canceller: Canceller = .{ .flag = &server.state.cancelled, .event = &server.fixture.stage_reached_event };
    const cancel_thread = try std.Thread.spawn(.{}, Canceller.run, .{&canceller});
    var cancel_joined = false;
    defer if (!cancel_joined) cancel_thread.join();

    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = agent_stream_provider.stream(alloc, request);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
    server.fixture.stop();
    cancel_thread.join();
    cancel_joined = true;

    try std.testing.expect(canceller.reached);
    try std.testing.expectError(error.Cancelled, result);
    if (server.fixture.failure) |err| return err;
    try std.testing.expect(elapsed_ms < 2_000);
}

test "Google Gemini stalled SSE triggers StreamStalled when test stall timeout expires" {
    gateway_client.test_body_stall_timeout_ms = 80;
    defer gateway_client.test_body_stall_timeout_ms = null;

    const alloc = std.testing.allocator;
    const run = try TestServerRun.start(alloc, .stalled_sse);
    defer run.deinit();

    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = agent_stream_provider.stream(alloc, run.state.request("test-gemini-key", .gemini_api_key));
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
    run.fixture.stop();

    try std.testing.expectError(error.StreamStalled, result);
    if (run.fixture.failure) |err| return err;
    try std.testing.expect(run.fixture.reached_stage.load(.seq_cst));
    try std.testing.expect(elapsed_ms >= 70 and elapsed_ms < 2_000);
    try std.testing.expectEqual(stream_provider.NetworkFailureCause.stream_stalled, run.state.evidence.network_failure.?.cause);
}

test "Google Gemini routeForCredential maps only valid Google sources and fails closed on others" {
    try std.testing.expectEqual(@as(?Route, .api_key), routeForCredential(.gemini_api_key));
    try std.testing.expectEqual(@as(?Route, .api_key), routeForCredential(.host_managed));
    try std.testing.expectEqual(@as(?Route, .plan), routeForCredential(.google_subscription));
    for ([_]?types.CredentialSource{
        null,
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
        .chatgpt_subscription,
        .grok_subscription,
        .configured,
    }) |source| {
        errdefer std.debug.print("failed case: {s}\n", .{if (source) |s| @tagName(s) else "null"});
        try std.testing.expectEqual(@as(?Route, null), routeForCredential(source));
    }
}

test "Google Gemini unknown credential source fails closed before admission in stream and streamPrepared" {
    var state: TestRequestState = .{};
    for ([_]types.CredentialSource{ .grok_subscription, .ai_gateway_api_key, .fx_login, .configured }) |source| {
        errdefer std.debug.print("failed case: {s}\n", .{@tagName(source)});
        const request = state.request("secret-token", source);
        try std.testing.expectError(error.GeminiCredentialRequired, agent_stream_provider.stream(std.testing.allocator, request));
        try std.testing.expectError(error.GeminiCredentialRequired, streamPrepared(std.testing.allocator, request, "{}"));
    }
    try std.testing.expectEqual(@as(usize, 0), state.admission.calls);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, state.delivery.load());
}

test "Google Gemini plan request goes to createPerUserQuota with Bearer and no API key or DPoP" {
    const alloc = std.testing.allocator;
    const run = try TestServerRun.start(alloc, .{ .ok_sse = testInteractionSse("int_plan_1", "hello from ultra plan", "4") });
    defer run.deinit();

    var result = try run.stream("ya29.plan-access-token", .google_subscription);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), run.state.admission.calls);
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.possibly_sent, run.state.delivery.load());
    try std.testing.expectEqualStrings("hello from ultra plan", result.completed.completion.content.?);
    try std.testing.expectEqualStrings("POST", run.fixture.captured.method);
    try std.testing.expectEqualStrings(plan_path, run.fixture.captured.target);
    try std.testing.expect(std.mem.find(u8, run.fixture.captured.target, "key=") == null);
    try std.testing.expectEqualStrings("Bearer ya29.plan-access-token", run.fixture.captured.headerValue("authorization").?);
    try std.testing.expectEqualStrings("text/event-stream", run.fixture.captured.headerValue("accept").?);
    try std.testing.expectEqualStrings("application/json", run.fixture.captured.headerValue("content-type").?);
    try std.testing.expectEqualStrings(gateway_client.user_agent, run.fixture.captured.headerValue("user-agent").?);
    try std.testing.expect(run.fixture.captured.headerValue("x-goog-api-key") == null);
    try std.testing.expect(run.fixture.captured.headerValue("dpop") == null);
    try std.testing.expect(run.fixture.captured.headerValue("x-goog-user-project") == null);
}

const plan_allowance_429_body =
    \\{"error":{"code":"too_many_requests","message":"You've reached your monthly Google AI Ultra allowance in third-party apps. Switch to a Gemini API key (https://aistudio.google.com/apikey) or wait for it to reset."}}
;

test "Google Gemini unwraps truncated chunked SSE to HttpChunkTruncated" {
    const run = try TestServerRun.start(std.testing.allocator, .truncated_chunked_sse);
    defer run.deinit();
    try std.testing.expectError(error.HttpChunkTruncated, run.stream("ya29.plan-access-token", .google_subscription));
}

test "after the plan's monthly allowance 429, every request fx sends on its own fails with the allowance message and sends nothing" {
    const alloc = std.testing.allocator;
    defer google_plan_pause.clear();
    // The server answers once, then refuses connections, so a request that
    // is sent fails to connect instead of reaching any other host.
    const run = try TestServerRun.start(alloc, .{ .http_error = .{
        .status_line = "429 Too Many Requests",
        .retry_after = "86400",
        .body = plan_allowance_429_body,
    } });
    defer run.deinit();
    var limited = try run.stream("ya29.plan-access-token", .google_subscription);
    defer limited.deinit(alloc);
    try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, limited.failed.kind);

    const Purpose = @FieldType(stream_provider.ModelRequest, "purpose");
    for ([_]Purpose{ .agent, .title, .compaction, .permission_review, .vision, .auxiliary }) |purpose| {
        for ([_]?stream_provider.AgentTrace{ null, .{ .kind = .main }, .{ .kind = .subagent } }) |agent_trace| {
            errdefer std.debug.print("failed case: purpose={s} agent={s}\n", .{ @tagName(purpose), if (agent_trace) |trace| @tagName(trace.kind) else "none" });
            var state: TestRequestState = .{};
            var request = state.request("ya29.plan-access-token", .google_subscription);
            request.purpose = purpose;
            request.agent_trace = agent_trace;
            var skipped = try agent_stream_provider.stream(alloc, request);
            defer skipped.deinit(alloc);
            // Admitted, as Google's own refusal would be, and never sent.
            try std.testing.expectEqual(@as(usize, 1), state.admission.calls);
            try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, state.delivery.load());
            try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, skipped.failed.kind);
            try std.testing.expect(skipped.failed.daily_limit);
            try std.testing.expect(std.mem.startsWith(u8, skipped.failed.detail.?, "Monthly Google AI Ultra plan allowance used up; resets in "));
            try std.testing.expect(std.mem.find(u8, skipped.failed.detail.?, "fx login google --api-key") != null);
            try std.testing.expect(std.mem.find(u8, skipped.failed.interactive_detail.?, "/provider google api-key") != null);
            try std.testing.expect(skipped.failed.retry_after_seconds.? <= 86_400);
        }
    }
}

test "the person's new turn still goes to Google while the plan is paused, and its reply ends the pause" {
    const alloc = std.testing.allocator;
    defer google_plan_pause.clear();
    google_plan_pause.pause(io_mod.milliTimestamp(), 86_400);
    const run = try TestServerRun.start(alloc, .{ .ok_sse = testInteractionSse("int_plan_retry", "allowance is back", "3") });
    defer run.deinit();
    var request = run.state.request("ya29.plan-access-token", .google_subscription);
    request.starts_user_turn = true;
    var result = try agent_stream_provider.stream(alloc, request);
    defer result.deinit(alloc);
    run.fixture.stop();
    try std.testing.expectEqual(@as(usize, 1), run.state.admission.calls);
    try std.testing.expectEqualStrings("allowance is back", result.completed.completion.content.?);
    try std.testing.expectEqual(google_plan_pause.State{}, google_plan_pause.current());
}

test "a paused plan's skipped request frees its messages when memory runs out" {
    defer google_plan_pause.clear();
    google_plan_pause.pause(io_mod.milliTimestamp(), null);
    const Probe = struct {
        fn run(alloc: Allocator) !void {
            var state: TestRequestState = .{};
            const request = state.request("ya29.plan-access-token", .google_subscription);
            var result = (try failureWhileAllowancePaused(alloc, request)).?;
            result.deinit(alloc);
        }
    };
    try std.testing.checkAllAllocationFailures(@import("../core/shared/testing_allocator.zig").no_resize, Probe.run, .{});
}

test "the plan's 503 and 504 carry Google's 2 s and 4 s waits, and every other failure keeps fx's backoff" {
    const alloc = std.testing.allocator;
    const unavailable_body = "{\"error\":{\"code\":\"service_unavailable\",\"message\":\"Unable to verify your Google AI subscription.\"}}";
    const cases = [_]struct { route: Route, status: std.http.Status, waits: ?[]const u32 }{
        .{ .route = .plan, .status = .service_unavailable, .waits = &.{ 2_000, 4_000 } },
        .{ .route = .plan, .status = .gateway_timeout, .waits = &.{ 2_000, 4_000 } },
        .{ .route = .plan, .status = .internal_server_error, .waits = null },
        .{ .route = .plan, .status = .bad_gateway, .waits = null },
        .{ .route = .api_key, .status = .service_unavailable, .waits = null },
        .{ .route = .api_key, .status = .gateway_timeout, .waits = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: route={s} status={d}\n", .{ @tagName(case.route), @backingInt(case.status) });
        const plan = try classifyHttpFailure(alloc, case.route, "gemini-4-hydrogen", case.status, unavailable_body, "30", null);
        defer alloc.free(plan.message);
        try std.testing.expectEqual(case.waits == null, plan.resend_waits_ms == null);
        try std.testing.expectEqualSlices(u32, case.waits orelse &.{}, plan.resend_waits_ms orelse &.{});
    }
}

test "the plan's 503 reaches the agent with Google's waits" {
    const alloc = std.testing.allocator;
    const run = try TestServerRun.start(alloc, .{ .http_error = .{
        .status_line = "503 Service Unavailable",
        .retry_after = "30",
        .body = "{\"error\":{\"code\":\"service_unavailable\",\"message\":\"Unable to verify your Google AI subscription.\"}}",
    } });
    defer run.deinit();
    var result = try run.stream("ya29.plan-access-token", .google_subscription);
    defer result.deinit(alloc);
    try std.testing.expectEqual(stream_provider.FailureKind.unavailable, result.failed.kind);
    try std.testing.expectEqualSlices(u32, &.{ 2_000, 4_000 }, result.failed.resend_waits_ms orelse &.{});
}

test "a project permission 403 on the plan route says Google is still setting up the plan" {
    const alloc = std.testing.allocator;
    const body =
        \\{"error":{"message":"Caller does not have required permission to use project example-project-123. Grant the caller the roles/serviceusage.serviceUsageConsumer role, or a custom role with the serviceusage.services.use permission, by visiting https://console.developers.google.com/iam-admin/iam?project=example-project-123 and then retry. Propagation of the new permission may take a few minutes.","code":"permission_denied"}}
    ;
    const plan = try classifyHttpFailure(alloc, .plan, "gemini-4-hydrogen", .forbidden, body, null, null);
    defer alloc.free(plan.message);
    defer if (plan.interactive_message) |msg| alloc.free(msg);
    try std.testing.expectEqualStrings("Google is still setting up your plan for fx. Try again in a few minutes.", plan.message);
    try std.testing.expect(std.mem.find(u8, plan.message, "Ultra") == null);
}

test "traceUnsupportedThinkingLevel skips allocation when gateway scope is disabled or filtered out" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "trace.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    var off_fa = std.testing.FailingAllocator.init(std.testing.failing_allocator, .{ .fail_index = 0 });
    traceUnsupportedThinkingLevel(off_fa.allocator(), "gemini-2.5-flash", types.ReasoningEffort.literal("max"));
    try std.testing.expect(!off_fa.has_induced_failure);

    try debug_trace.configureForTestWithScopes(alloc, trace_path, "mcp");
    var filtered_fa = std.testing.FailingAllocator.init(std.testing.failing_allocator, .{ .fail_index = 0 });
    traceUnsupportedThinkingLevel(filtered_fa.allocator(), "gemini-2.5-flash", types.ReasoningEffort.literal("max"));
    try std.testing.expect(!filtered_fa.has_induced_failure);
    debug_trace.shutdown();
    const filtered_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(filtered_trace);
    try std.testing.expectEqualStrings("", filtered_trace);

    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "gateway");
    traceUnsupportedThinkingLevel(alloc, "gemini-2.5-flash", types.ReasoningEffort.literal("max"));
    debug_trace.shutdown();
    const enabled_trace = try tmp.dir.readFileAlloc(std.testing.io, "trace.log", alloc, .limited(1 << 16));
    defer alloc.free(enabled_trace);
    try std.testing.expect(std.mem.find(u8, enabled_trace, "[gateway] google_gemini_preflight_rejected detail=") != null);
}

// The Fast Talker of live steering v2 on the Google route: its requests go
// to the Gemini endpoint of the active API key or plan, with the Talker's
// own model and the thinking level that model takes
// (`tests/tla/talker/TalkerGoogle.tla`).
const talker_route = @import("talker_route_testing.zig");
const talker_module = @import("../core/talker/talker.zig");
const responses_test_server = @import("responses_test_server.zig");

/// Gemini Interactions event streams for the Talker's replies.
const talker_replies = struct {
    const status = text("{\"intent\":\"status\",\"reply\":\"It's still running.\"}");
    const bad = text("Sure, I'll switch to Postgres.");
    const question = call("ask_user_question", talker_module.fixtures.question_args);
    const other_tool = call("permission_decision", "{\"decision\":\"clear\"}");

    const created = "event: interaction.created\ndata: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"\",\"status\":\"in_progress\",\"object\":\"interaction\"}}\n\n";

    fn text(comptime reply: []const u8) []const u8 {
        return created ++ "event: step.start\ndata: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"model_output\"}}\n\n" ++
            "event: step.delta\ndata: {\"event_type\":\"step.delta\",\"index\":0,\"delta\":{\"type\":\"text\",\"text\":" ++ comptime responses_test_server.jsonString(reply) ++ "}}\n\n" ++
            "event: step.stop\ndata: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
            completed("completed");
    }

    fn call(comptime name: []const u8, comptime arguments: []const u8) []const u8 {
        return created ++ "event: step.start\ndata: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"" ++ name ++ "\",\"arguments\":" ++ arguments ++ "}}\n\n" ++
            "event: step.stop\ndata: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
            completed("requires_action");
    }

    fn completed(comptime status_name: []const u8) []const u8 {
        return "event: interaction.completed\ndata: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"\",\"status\":\"" ++ status_name ++ "\",\"usage\":{\"total_input_tokens\":120,\"total_output_tokens\":18}}}\n\n" ++
            "event: done\ndata: [DONE]\n\n";
    }
};

const talker_google_route: talker_route.Route = .{
    .provider = agent_stream_provider,
    .provider_id = .google,
    .endpoint_env = base_url_env,
    .endpoint_path = "",
    // No catalog has answered: Google's levels are known all the same.
    .catalog = null,
    .authoritative = bundle_capabilities.authoritative_model_catalog,
    .main_model = google_gemini_models.default_model,
};

fn apiKeySignIn(key: []const u8) types.CredentialLease {
    return .{ .direct = .{ .secret_bytes = key, .source = .gemini_api_key } };
}

fn planSignIn(token: []const u8) types.CredentialLease {
    return .{ .direct = .{ .secret_bytes = token, .source = .google_subscription } };
}

/// The thinking level a Gemini request body names, or null.
fn sentThinkingLevel(alloc: Allocator, body: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const config = parsed.value.object.get("generation_config") orelse return null;
    const level = config.object.get("thinking_level") orelse return null;
    return try alloc.dupe(u8, level.string);
}

fn expectThinkingLevel(body: []const u8, want: ?[]const u8) !void {
    const level = try sentThinkingLevel(std.testing.allocator, body);
    defer if (level) |name| std.testing.allocator.free(name);
    try std.testing.expectEqualDeep(want, level);
}

test "a Gemini API key Fast Talker request keeps the key, sends Helium at minimal before any catalog answers, and never reaches AI Gateway" {
    const alloc = std.testing.allocator;
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{.{ .events = talker_replies.status }});
    defer harness.stop();

    // The main agent's own effort is high; the Talker's entry reads only `google`.
    try harness.ask(1, "{\"gateway\":{\"model\":\"google/gemini-3.8-flash\",\"effort\":\"high\"}}", apiKeySignIn("gemini-key-1"));
    var report = harness.report(1);
    defer report.deinit(alloc);
    try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.status, report.outcome.reply.intent);
    try std.testing.expectEqual(@as(?u64, 18), report.usage.output_tokens);

    const request = harness.server.waitFor(1)[0];
    try std.testing.expect(std.mem.startsWith(u8, request.head, "POST /v1beta/interactions "));
    try std.testing.expectEqualStrings("gemini-key-1", request.header("x-goog-api-key").?);
    try std.testing.expectEqual(null, request.header("authorization"));
    const body = request.body;
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gemini-helium\"") != null);
    try expectThinkingLevel(body, "minimal");
    // A fresh interaction: nothing stored, no earlier one, one user input.
    try std.testing.expect(std.mem.find(u8, body, "\"store\":false") != null);
    try std.testing.expect(std.mem.find(u8, body, "previous_interaction_id") == null);
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"type\":\"user_input\""));
    try std.testing.expect(std.mem.find(u8, body, "Did the connection test pass?") != null);
    // ask_user_question alone, and no AI Gateway routing.
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"type\":\"function\""));
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"ask_user_question\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "azure") == null);
    try harness.expectNoGatewayRequest();
}

test "a Gemini plan Fast Talker request goes to the plan with its token, at the level the Talker model takes" {
    const alloc = std.testing.allocator;
    const status: talker_route.Reply = .{ .events = talker_replies.status };
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{ status, status, status, status, status });
    defer harness.stop();
    const plan = planSignIn("plan-token-1");

    const Case = struct { settings: []const u8, model: []const u8, level: ?[]const u8 };
    const cases = [_]Case{
        // Flash-Lite takes minimal, so its default is minimal.
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.5-flash-lite\"}}", .model = "gemini-3.5-flash-lite", .level = "minimal" },
        .{ .settings = "{\"google\":{\"effort\":\"high\"}}", .model = "gemini-helium", .level = "high" },
        // A fixed minimal would fail on Hydrogen: it gets its lowest level.
        .{ .settings = "{\"google\":{\"model\":\"gemini-4-hydrogen\",\"effort\":\"minimal\"}}", .model = "gemini-4-hydrogen", .level = "low" },
        .{ .settings = "{\"google\":{\"model\":\"gemini-4-carbon\",\"effort\":\"medium\"}}", .model = "gemini-4-carbon", .level = "medium" },
        // auto names no level, so Google picks the model's own.
        .{ .settings = "{\"google\":{\"effort\":\"auto\"}}", .model = "gemini-helium", .level = null },
    };
    for (cases, 1..) |case, input| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        try harness.ask(input, case.settings, plan);
        var report = harness.report(input);
        defer report.deinit(alloc);
        try std.testing.expect(report.outcome == .reply);
        const request = harness.server.waitFor(input)[input - 1];
        try std.testing.expect(std.mem.startsWith(u8, request.head, "POST /v1beta/interactions:createPerUserQuota "));
        try std.testing.expectEqualStrings("Bearer plan-token-1", request.header("authorization").?);
        try std.testing.expectEqual(null, request.header("x-goog-api-key"));
        var model_field: [64]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, request.body, try std.mem.print(&model_field, "\"model\":\"{s}\"", .{case.model})) != null);
        try expectThinkingLevel(request.body, case.level);
    }
    try harness.expectNoGatewayRequest();
}

test "a Gemini model that takes no level gets none on an API key, and the plan sends nothing for a model it does not serve" {
    const alloc = std.testing.allocator;
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{.{ .events = talker_replies.status }});
    defer harness.stop();
    const settings = "{\"google\":{\"model\":\"gemini-3.8-flash\",\"effort\":\"low\"}}";

    try harness.ask(1, settings, apiKeySignIn("gemini-key-1"));
    var served = harness.report(1);
    defer served.deinit(alloc);
    try std.testing.expect(served.outcome == .reply);
    try expectThinkingLevel(harness.server.waitFor(1)[0].body, null);

    // The plan serves only its table's models: the adapter refuses before
    // it connects, and live steering gets one failure, so one notice and
    // one post of the message.
    try harness.ask(2, settings, planSignIn("plan-token-1"));
    var refused = harness.report(2);
    defer refused.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, refused.outcome);
    try std.testing.expect(refused.event(0).?.payload == .failed);
    try std.testing.expectEqual(@as(usize, 1), harness.server.received().len);
    try harness.expectNoGatewayRequest();
}

test "a Gemini Fast Talker reply: an ask_user_question call asks the person, and anything else is malformed" {
    const alloc = std.testing.allocator;
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{
        .{ .events = talker_replies.question },
        .{ .events = talker_replies.bad },
        .{ .events = talker_replies.other_tool },
    });
    defer harness.stop();
    const key = apiKeySignIn("gemini-key-1");

    try harness.ask(1, "{}", key);
    var question = harness.report(1);
    defer question.deinit(alloc);
    try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.clarify, question.outcome.reply.intent);
    try std.testing.expect(std.mem.find(u8, question.outcome.reply.text, "Switch to Postgres") != null);

    for ([_]u64{ 2, 3 }) |input| {
        try harness.ask(input, "{}", key);
        var malformed = harness.report(input);
        defer malformed.deinit(alloc);
        try std.testing.expectEqual(talker_module.Outcome{ .failed = .malformed }, malformed.outcome);
        // The provider billed it, so its usage still counts.
        try std.testing.expectEqual(@as(?u64, 18), malformed.usage.output_tokens);
    }
    try harness.expectNoGatewayRequest();
}

test "a Gemini Fast Talker failure falls back once: no resend, no sign-in change, and the next steer carries the host's sign-in" {
    const alloc = std.testing.allocator;
    google_plan_pause.clear();
    defer google_plan_pause.clear();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{
        .{ .refused = .{ .status = "503 Service Unavailable", .body = "{\"error\":{\"code\":503,\"message\":\"The model is overloaded.\",\"status\":\"UNAVAILABLE\"}}" } },
        .{ .refused = .{ .status = "401 Unauthorized", .body = "{\"error\":{\"code\":401,\"message\":\"Request had invalid authentication credentials.\",\"status\":\"UNAUTHENTICATED\"}}" } },
        .{ .held = talker_replies.status },
        .{ .events = talker_replies.status },
        .{ .refused = .{ .status = "429 Too Many Requests", .body = monthly_allowance_body } },
    });
    defer harness.stop();

    // A 503 on the plan, whose own main requests Google asks fx to resend
    // twice: the Talker sends it once and fails.
    try harness.ask(1, "{}", planSignIn("plan-token-1"));
    var overloaded = harness.report(1);
    defer overloaded.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, overloaded.outcome);
    try std.testing.expectEqual(@as(usize, 1), harness.server.waitFor(1).len);

    // A refused token fails the steer; the Talker signs nothing in again.
    const expired = planSignIn("plan-token-1");
    try harness.ask(2, "{}", expired);
    var refused = harness.report(2);
    defer refused.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, refused.outcome);
    try std.testing.expectEqualStrings("plan-token-1", expired.direct.secret_bytes);

    // The host's refreshed token reaches the next steer, while one in
    // flight keeps the token it started with.
    try harness.ask(3, "{}", planSignIn("plan-token-1"));
    _ = harness.server.waitFor(3);
    try harness.ask(4, "{}", planSignIn("plan-token-2"));
    var refreshed = harness.report(4);
    defer refreshed.deinit(alloc);
    harness.server.release(2);
    var in_flight = harness.report(3);
    defer in_flight.deinit(alloc);
    try std.testing.expect(in_flight.outcome == .reply and refreshed.outcome == .reply);
    const requests = harness.server.waitFor(4);
    for (requests[0..3]) |request| try std.testing.expectEqualStrings("Bearer plan-token-1", request.header("authorization").?);
    try std.testing.expectEqualStrings("Bearer plan-token-2", requests[3].header("authorization").?);

    // The plan's monthly allowance runs out on a Talker request: it pauses
    // for every request, and the next plan steer sends nothing.
    try harness.ask(5, "{}", planSignIn("plan-token-2"));
    var used_up = harness.report(5);
    defer used_up.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, used_up.outcome);
    try std.testing.expect(google_plan_pause.current().paused);
    try harness.ask(6, "{}", planSignIn("plan-token-2"));
    var paused = harness.report(6);
    defer paused.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, paused.outcome);
    try std.testing.expectEqual(@as(usize, 5), harness.server.received().len);
    try harness.expectNoGatewayRequest();
}

test "a Gemini Fast Talker timeout, a broken stream, and a cancel each end the attempt once" {
    const alloc = std.testing.allocator;
    const harness = try talker_route.Harness.start(alloc, std.testing.io, talker_google_route, &.{
        .silent,
        .{ .events = talker_replies.created ++ "event: step.start\ndata: {not json}\n\n" },
        .silent,
    });
    defer harness.stop();
    const key = apiKeySignIn("gemini-key-1");

    harness.attempts.timeout_ms = 300;
    try harness.ask(1, "{}", key);
    var timed_out = harness.report(1);
    defer timed_out.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .timeout }, timed_out.outcome);

    harness.attempts.timeout_ms = talker_module.attempt_timeout_ms;
    try harness.ask(2, "{}", key);
    var broken = harness.report(2);
    defer broken.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, broken.outcome);

    try harness.ask(3, "{}", key);
    _ = harness.server.waitFor(3);
    harness.attempts.cancel(3);
    var cancelled = harness.report(3);
    defer cancelled.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome.cancelled, cancelled.outcome);
    try std.testing.expectEqual(null, cancelled.event(0));
    // One request each: nothing was sent again.
    try std.testing.expectEqual(@as(usize, 3), harness.server.received().len);
    try harness.expectNoGatewayRequest();
}
