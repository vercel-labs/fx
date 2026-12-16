//! Google Gemini model requests sent through a host transport, for runtimes
//! such as libfx whose network access belongs to the host. The request and its
//! parsing are the CLI's own; only the HTTP client differs. The host explicitly
//! selects the API key or Google plan route and adds the matching credential
//! header at its fetch edge; credentials never enter Zig.
const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini = @import("google_gemini.zig");
const gateway_client = @import("client.zig");
const google_gemini_models = @import("google_gemini_models.zig");
const host_stream = @import("host_stream_provider.zig");
const secret = @import("../core/auth/secret.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    transport: host_stream.Transport,
    route: google_gemini.Route = .api_key,
};

/// The context must outlive every stream started through the provider.
pub fn provider(context: *Context) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = gemini_interactions_protocol.project_replay,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
        .fixed_efforts_fn = fixedEfforts,
    };
}

/// The thinking levels Google's table fixes for `model`, as the native
/// provider reads them (`google_gemini_models.fixedEfforts`).
fn fixedEfforts(_: ?*anyopaque, model: []const u8) model_capabilities.ReasoningEffortOptions {
    return .fromSlice(google_gemini_models.fixedEfforts(model));
}

/// Fixed Google catalog; needs no host fetch.
pub const model_catalog_provider = google_gemini_models.fixed_model_catalog_provider;

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return google_gemini.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const route = context.route;
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (request.credential.credentialSource() != .host_managed) {
        return stream_provider.failResult(error.GeminiCredentialRequired);
    }
    if (google_gemini.unavailableModel(route, request.model)) |message| {
        try request.admission.admit();
        return .{ .failed = .{ .kind = .invalid_request, .detail = @constCast(message) } };
    }
    _ = google_gemini.resolveThinkingLevel(request.model, request.provider_options.reasoning) catch |err| {
        return stream_provider.failResult(err);
    };

    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try google_gemini.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);

    const endpoint = google_gemini.endpointForRoute(alloc, route) catch |err| return stream_provider.failResult(err);
    defer alloc.free(endpoint);

    var extra_buf: [google_gemini.max_extra_headers]std.http.Header = undefined;
    const extra = google_gemini.extraHeaders(&extra_buf, null);
    var headers_buf: [google_gemini.max_extra_headers + 2]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(headers_buf[1..][0..extra.len], extra);

    var count = extra.len + 1;
    if (route == .plan) {
        headers_buf[count] = .{ .name = "user-agent", .value = gateway_client.user_agent };
        count += 1;
    }
    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0..count], payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        return mapHttpError(alloc, transport, opened, request, route);
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    defer reader.deinit();
    const result = gemini_interactions_protocol.consume_stream(
        alloc,
        &reader.interface,
        request.data(),
        .{},
        request.events,
        request.cancel_flag,
        null,
    ) catch |err| switch (err) {
        error.ReadFailed => return host_stream.readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    switch (result) {
        .completed => |completed| host_stream.signalConsumed(transport, opened.handle, request, completed.completion),
        else => {},
    }
    return result;
}

fn mapHttpError(
    alloc: Allocator,
    transport: host_stream.Transport,
    opened: host_stream.OpenedPost,
    request: stream_provider.ModelRequest,
    route: google_gemini.Route,
) !stream_provider.Result {
    // The host holds the key, so fx cannot mask a body that quotes it: every
    // copy of the body goes back wiped.
    const body = try host_stream.readErrorBody(alloc, transport, opened.handle, request);
    defer secret.zeroAndFree(alloc, body);
    var retry_after_buf: [32]u8 = undefined;
    const retry_after_str: ?[]const u8 = if (opened.retry_after_seconds) |secs|
        fmt_rt.bufPrint(&retry_after_buf, "{d}", .{secs}) catch null
    else
        null;
    const plan = try google_gemini.classifyHttpFailure(
        alloc,
        route,
        opened.status,
        if (body.len > google_gemini.max_error_body_bytes) "" else body,
        retry_after_str,
        request.credential.secret(),
    );
    defer if (plan.interactive_message) |msg| secret.zeroAndFree(alloc, msg);
    const detail = try chat_completions_protocol.redactOwnedErrorBody(
        alloc,
        plan.message,
        request.credential.secret(),
    );
    return .{ .failed = .{
        .kind = plan.kind,
        .daily_limit = plan.daily_limit,
        .needs_account_change = plan.needs_account_change,
        .http_status = opened.status,
        .detail = detail,
        .retry_after_seconds = plan.retry_after_seconds,
        .resend_waits_ms = plan.resend_waits_ms,
        .ownership = .owned,
    } };
}

const FakeTransport = @import("host_transport_testing.zig").FakeTransport;

const reply_sse =
    "event: interaction.created\n" ++
    "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_1\",\"status\":\"in_progress\",\"object\":\"interaction\",\"model\":\"gemini-4-hydrogen\"}}\n\n" ++
    "event: step.start\n" ++
    "data: {\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"model_output\"}}\n\n" ++
    "event: step.delta\n" ++
    "data: {\"event_type\":\"step.delta\",\"index\":0,\"delta\":{\"type\":\"text\",\"text\":\"libfx on google\"}}\n\n" ++
    "event: step.stop\n" ++
    "data: {\"event_type\":\"step.stop\",\"index\":0}\n\n" ++
    "event: interaction.completed\n" ++
    "data: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_1\",\"status\":\"completed\",\"usage\":{\"total_input_tokens\":23,\"total_output_tokens\":7}}}\n\n" ++
    "event: done\n" ++
    "data: [DONE]\n\n";

test "host Google replies bind their reasoning as native Google replies do" {
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const adapter = provider(&context);
    for ([_][]const u8{ "gemini-4-hydrogen", "grok-4.20", "claude-opus-4-6", "anthropic/claude-opus-4.6", "gpt-6.1-sol", "gpt-5.4-mini" }) |model| {
        try std.testing.expectEqual(google_gemini.agent_stream_provider.bindsReasoning(model), adapter.bindsReasoning(model));
    }
    try std.testing.expect(adapter.bindsReasoning("claude-opus-4-6"));
    try std.testing.expect(!adapter.bindsReasoning("gemini-4-hydrogen"));
}

test "host Google fixes the same thinking levels as native Google, with no catalog" {
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const adapter = provider(&context);
    for ([_][]const u8{ "gemini-4-hydrogen", "gemini-4-carbon", "gemini-3.5-flash-lite", "gemini-flash-lite-latest", "gemini-3.8-flash", "google/gemini-4-hydrogen", "grok-4.20" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        const native = google_gemini.agent_stream_provider.fixedEfforts(model).?;
        const host = adapter.fixedEfforts(model) orelse return error.TestHostGoogleLevelsUnfixed;
        try std.testing.expectEqual(native.slice().len, host.slice().len);
        for (native.slice(), host.slice()) |want, got| try std.testing.expectEqualStrings(want.label(), got.label());
    }
}

test "a Fast Talker steer on a libfx Google connection takes the model's own levels before and after the catalog answers" {
    const fast_talker = @import("../core/config/fast_talker.zig");
    const talker = @import("../core/talker/talker.zig");
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const connection: talker.Connection = .{
        .provider = provider(&context),
        .provider_id = .google,
        .credential = .host_managed,
    };
    const fetched = try model_catalog_provider.fetch(std.testing.allocator, .{ .access = .host_managed, .endpoint = "", .view = .picker });
    var catalog = fetched.catalog;
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);

    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8, warning: fast_talker.Warning = .none };
    const cases = [_]Case{
        .{ .settings = "{}", .model = "gemini-4-hydrogen", .effort = "low" },
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.5-flash-lite\"}}", .model = "gemini-3.5-flash-lite", .effort = "minimal" },
        .{ .settings = "{\"google\":{\"effort\":\"minimal\"}}", .model = "gemini-4-hydrogen", .effort = "low", .warning = .unsupported_effort },
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.8-flash\",\"effort\":\"low\"}}", .model = "gemini-3.8-flash", .effort = null, .warning = .unsupported_effort },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.settings, .{});
        defer parsed.deinit();
        var settings = try fast_talker.parse(std.testing.allocator, parsed.value);
        defer settings.deinit(std.testing.allocator);
        for ([_]talker.Catalog{ .{}, .{ .entries = catalog.items } }) |known| {
            const route = talker.routeFor(&settings, connection, "gemini-4-hydrogen", known);
            try std.testing.expect(route == .ready);
            try std.testing.expectEqualStrings(case.model, route.ready.model);
            if (case.effort) |name| {
                const effort = route.ready.effort orelse return error.TestSteerSentNoLevel;
                try std.testing.expectEqualStrings(name, effort.label());
            } else try std.testing.expectEqual(null, route.ready.effort);
            try std.testing.expectEqual(case.warning, route.ready.warning);
        }
    }
}

test "host Google stream sends the CLI's request to /v1beta/interactions without credentials and parses the reply" {
    var fake = FakeTransport{
        .model = "gemini-4-hydrogen",
        .prepared_body = "{\"model\":\"gemini-4-hydrogen\",\"store\":false,\"stream\":true}",
        .responses = &.{.{ .status = 200, .body = reply_sse }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("POST", fake.methods[0]);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/interactions", fake.urls[0]);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"content-type\",\"value\":\"application/json\"}," ++
            "{\"name\":\"accept\",\"value\":\"text/event-stream\"}]",
        fake.headers[0],
    );
    try std.testing.expectEqualStrings(fake.prepared_body, fake.bodies[0]);
    try std.testing.expectEqualStrings("libfx on google", result.completed.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Google stream maps a 429 daily-limit body to the same failure as the CLI path" {
    const daily_body =
        \\{"error":{"code":"too_many_requests","message":"You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps. Your daily limit refreshes in 5 hours, 18 minutes. Until then, you can switch to other models."}}
    ;
    var fake = FakeTransport{
        .model = "gemini-4-hydrogen",
        .responses = &.{.{ .status = 429, .body = daily_body, .retry_after = 19104 }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, result.failed.kind);
    try std.testing.expectEqual(std.http.Status.too_many_requests, result.failed.http_status.?);
    try std.testing.expectEqual(@as(?u64, 19104), result.failed.retry_after_seconds);
    try std.testing.expectEqualStrings(
        "Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min. Switch models or try again after reset.",
        result.failed.detail.?,
    );
    try std.testing.expectEqual(@as(usize, 0), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Google stream maps a 429 rate-limit body like the CLI path" {
    const rate_body = "{\"error\":{\"code\":\"too_many_requests\",\"message\":\"Requests per minute limit exceeded.\"}}";
    var fake = FakeTransport{
        .model = "gemini-4-hydrogen",
        .responses = &.{.{ .status = 429, .body = rate_body, .retry_after = 7 }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, result.failed.kind);
    try std.testing.expectEqual(std.http.Status.too_many_requests, result.failed.http_status.?);
    try std.testing.expectEqual(@as(?u64, 7), result.failed.retry_after_seconds);
    try std.testing.expectEqualStrings("Rate limited by Gemini; retry in 7 s.", result.failed.detail.?);
    try std.testing.expectEqual(@as(usize, 0), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Google stream wipes every block that held a refusal's body" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The host holds the key, so fx cannot mask it: only wipes keep a body
    // that quotes it out of the blocks given back.
    for (FakeTransport.quoting_refusals) |refusal| {
        var fake = FakeTransport{ .model = "gemini-4-hydrogen", .responses = &.{refusal} };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport() };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var result = try provider(&context).stream(alloc, fake.request(.host_managed));
        defer result.deinit(alloc);
        try std.testing.expectEqual(host_stream.httpStatus(refusal.status), result.failed.http_status);
        // The detail keeps the body's own text; every other block went back wiped.
        try scan.expectWiped();
    }
}

test "host Google stream refuses non-host credentials and unsupported effort without sending" {
    const types = @import("../core/shared/types.zig");
    var fake = FakeTransport{
        .model = "gemini-4-carbon",
        .responses = &.{.{ .status = 200, .body = reply_sse }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };

    const gateway_lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "gateway-key", .source = .ai_gateway_api_key } };
    try std.testing.expectError(
        error.GeminiCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(gateway_lease)),
    );
    const direct_gemini: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "gemini-key", .source = .gemini_api_key } };
    try std.testing.expectError(
        error.GeminiCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(direct_gemini)),
    );

    var bad_effort = fake.request(.host_managed);
    bad_effort.provider_options = .{ .reasoning = types.ReasoningEffort.literal("xhigh") };
    try std.testing.expectError(
        error.UnsupportedGoogleThinkingLevel,
        provider(&context).stream(std.testing.allocator, bad_effort),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "host Google plan stream sends to /v1beta/interactions:createPerUserQuota without credentials and parses the reply" {
    var fake = FakeTransport{
        .model = "gemini-4-hydrogen",
        .prepared_body = "{\"model\":\"gemini-4-hydrogen\",\"store\":false,\"stream\":true}",
        .responses = &.{.{ .status = 200, .body = reply_sse }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport(), .route = .plan };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("POST", fake.methods[0]);
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota", fake.urls[0]);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"content-type\",\"value\":\"application/json\"}," ++
            "{\"name\":\"accept\",\"value\":\"text/event-stream\"}," ++
            "{\"name\":\"user-agent\",\"value\":\"" ++ gateway_client.user_agent ++ "\"}]",
        fake.headers[0],
    );
    try std.testing.expectEqualStrings(fake.prepared_body, fake.bodies[0]);
    try std.testing.expectEqualStrings("libfx on google", result.completed.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Google plan stream classifies plan 429 allowance, 403 not entitled, 401 auth, and 503 resend waits" {
    {
        const allowance_body =
            \\{"error":{"code":"too_many_requests","message":"You've reached your monthly AI Ultra allowance for gemini-4-hydrogen. Your monthly allowance refreshes in 5 hours, 18 minutes."}}
        ;
        var fake = FakeTransport{
            .model = "gemini-4-hydrogen",
            .responses = &.{.{ .status = 429, .body = allowance_body, .retry_after = 19104 }},
        };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport(), .route = .plan };
        var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
        defer result.deinit(std.testing.allocator);

        try std.testing.expectEqual(stream_provider.FailureKind.quota_exhausted, result.failed.kind);
        try std.testing.expect(result.failed.daily_limit);
        try std.testing.expectEqual(@as(?u64, 19104), result.failed.retry_after_seconds);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "Monthly Google AI Ultra plan allowance used up; resets in 5 h 18 min. All Gemini models share it.") != null);
    }
    {
        const not_entitled_body =
            \\{"error":{"code":403,"message":"Your Google account needs an active Google AI Ultra subscription. Please upgrade your tier.","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"PerMonth","quotaValue":"0"}]}]}}
        ;
        var fake = FakeTransport{
            .model = "gemini-4-hydrogen",
            .responses = &.{.{ .status = 403, .body = not_entitled_body }},
        };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport(), .route = .plan };
        var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
        defer result.deinit(std.testing.allocator);

        try std.testing.expectEqual(stream_provider.FailureKind.forbidden, result.failed.kind);
        try std.testing.expect(result.failed.needs_account_change);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "active Google AI Ultra subscription") != null);
    }
    {
        const auth_body = "{\"error\":{\"code\":401,\"message\":\"Request had invalid authentication credentials.\"}}";
        var fake = FakeTransport{
            .model = "gemini-4-hydrogen",
            .responses = &.{.{ .status = 401, .body = auth_body }},
        };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport(), .route = .plan };
        var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
        defer result.deinit(std.testing.allocator);

        try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
        try std.testing.expectEqualStrings("Google authentication failed. Sign in with Google again.", result.failed.detail.?);
    }
    {
        const unavailable_body = "{\"error\":{\"code\":503,\"message\":\"The service is currently unavailable.\"}}";
        var fake = FakeTransport{
            .model = "gemini-4-hydrogen",
            .responses = &.{.{ .status = 503, .body = unavailable_body }},
        };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport(), .route = .plan };
        var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
        defer result.deinit(std.testing.allocator);

        try std.testing.expectEqual(stream_provider.FailureKind.unavailable, result.failed.kind);
        try std.testing.expectEqualSlices(u32, &.{ 2_000, 4_000 }, result.failed.resend_waits_ms orelse &.{});
    }
}

test "host Google plan stream refuses saved fx Google subscription credentials without sending" {
    var fake = FakeTransport{
        .model = "gemini-4-hydrogen",
        .responses = &.{.{ .status = 200, .body = reply_sse }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport(), .route = .plan };
    const saved_plan: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "ya29.saved-fx", .source = .google_subscription } };
    try std.testing.expectError(
        error.GeminiCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(saved_plan)),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "host Google catalog returns the fixed Google table without a host fetch" {
    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = .host_managed,
        .endpoint = "",
        .view = .picker,
    });
    var catalog = result.catalog;
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 4), catalog.items.len);
    try std.testing.expectEqualStrings("gemini-4-hydrogen", catalog.items[0].id);
}

test "host Google plan rejects key-only models before a host fetch" {
    var fake = FakeTransport{ .model = "gemini-3.8-flash", .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport(), .route = .plan };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqual(stream_provider.FailureKind.invalid_request, result.failed.kind);
}
