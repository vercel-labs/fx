//! Grok (xAI subscription) model requests sent through a host transport, for
//! runtimes such as libfx whose network access belongs to the host. The
//! request and its parsing are the CLI's own; only the HTTP client differs.
//! The host adds the account's token and id; everything else is sent here.
const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const versions = @import("../core/gateway/provider_versions.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const responses_protocol = @import("responses_protocol.zig");
const host_stream = @import("host_stream_provider.zig");
const host_model_catalog = @import("host_model_catalog.zig");
const xai_grok = @import("xai_grok.zig");
const xai_grok_models = @import("xai_grok_models.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const secret = @import("../core/auth/secret.zig");

const Allocator = std.mem.Allocator;

pub const Context = struct {
    transport: host_stream.Transport,
};

/// The context must outlive every stream started through the provider.
pub fn provider(context: *Context) stream_provider.Provider {
    return .{
        .context = context,
        .stream_fn = stream,
        .build_request_fn = buildRequest,
        .project_replay_fn = responses_protocol.selectReplayParts,
        .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
        .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    };
}

/// Loads the account's Grok models. Only host-managed access is supported:
/// the host adds the account's credentials to the request.
pub fn modelCatalogProvider(context: *Context) model_catalog.Provider {
    return .{
        .context = context,
        .fetch_fn = fetchCatalog,
        .provider_id = .grok,
        .refresh_interval_ms = versions.refresh_interval_ms,
    };
}

fn fetchCatalog(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    if (input.access != .host_managed) {
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const headers = [_]std.http.Header{
        .{ .name = "accept", .value = "application/json" },
        .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" },
        .{ .name = "x-grok-client-version", .value = versions.grok_client_version },
        .{ .name = "x-grok-client-identifier", .value = "fx" },
    };
    const models_url = xai_grok_models.modelsUrl(alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(models_url);
    const body = switch (try host_model_catalog.get(alloc, context.transport, models_url, &headers, input.cancel_flag, xai_grok_models.max_catalog_bytes)) {
        .body => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };
    // The host sent the account's token, which each answer can quote.
    defer secret.zeroAndFree(alloc, body);

    // Modalities only enrich the list; without them every model reads as text-only.
    const modalities_url = xai_grok_models.modalitiesUrl(alloc) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(modalities_url);
    const modality_headers = [_]std.http.Header{.{ .name = "accept", .value = "application/json" }};
    const modalities: ?[]u8 = switch (try host_model_catalog.get(alloc, context.transport, modalities_url, &modality_headers, input.cancel_flag, xai_grok_models.max_catalog_bytes)) {
        .body => |modalities| modalities,
        .failure => |failure| blk: {
            if (failure.category == .cancellation) return .{ .failure = failure };
            debug_trace.logf("catalog", "Grok modality enrichment unavailable category={t}", .{failure.category});
            break :blk null;
        },
    };
    defer if (modalities) |value| secret.zeroAndFree(alloc, value);
    return xai_grok_models.catalogFromBodies(alloc, body, modalities);
}

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return xai_grok.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    // The host adds the account's token and id, so a direct lease would go out with neither.
    if (request.credential.credentialSource() != .host_managed) {
        return stream_provider.failResult(error.GrokSubscriptionCredentialRequired);
    }
    // The model travels in a header too.
    try xai_grok.validateModel(request.model);
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try xai_grok.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const endpoint = xai_grok.responsesEndpoint() catch |err| return stream_provider.failResult(err);

    var extra_buf: [xai_grok.max_extra_headers]std.http.Header = undefined;
    const extra = xai_grok.extraHeaders(&extra_buf, .{
        .subscription = true,
        .client_version = versions.grok_client_version,
        .model = request.model,
        .session_id = request.session_id,
    });
    var headers_buf: [xai_grok.max_extra_headers + 1]std.http.Header = undefined;
    headers_buf[0] = .{ .name = "content-type", .value = "application/json" };
    @memcpy(headers_buf[1..][0..extra.len], extra);

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0 .. extra.len + 1], payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        return host_stream.subscriptionRefusedFailure(alloc, opened, request, try host_stream.readErrorBody(alloc, transport, opened.handle, request));
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    defer reader.deinit();
    const result = xai_grok.completeFromStream(alloc, request, &reader.interface, null) catch |err| switch (err) {
        error.ReadFailed => return host_stream.readFailure(&reader, request.cancel_flag),
        else => return err,
    };
    switch (result) {
        .completed => |completed| host_stream.signalConsumed(transport, opened.handle, request, completed.completion),
        else => {},
    }
    return result;
}

const FakeTransport = @import("host_transport_testing.zig").FakeTransport;

const reply_sse =
    "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\"}}\n\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"libfx on grok\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":23,\"output_tokens\":7}}}\n\n";

test "host Grok replies bind their reasoning as native Grok replies do" {
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const adapter = provider(&context);
    for ([_][]const u8{ "grok-4.20", "gemini-4-hydrogen", "claude-opus-4-6", "anthropic/claude-opus-4.6", "gpt-6.1-sol", "gpt-5.4-mini" }) |model| {
        try std.testing.expectEqual(xai_grok.agent_stream_provider.bindsReasoning(model), adapter.bindsReasoning(model));
    }
    try std.testing.expect(adapter.bindsReasoning("claude-opus-4-6"));
    try std.testing.expect(!adapter.bindsReasoning("grok-4.20"));
}

test "host Grok stream sends the CLI's request with subscription headers but no credentials" {
    var fake = FakeTransport{
        .model = "grok-4.5",
        .prepared_body = "{\"model\":\"grok-4.5\"}",
        .responses = &.{
            .{ .status = 200, .body = reply_sse },
        },
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("POST", fake.methods[0]);
    try std.testing.expectEqualStrings("https://cli-chat-proxy.grok.com/v1/responses", fake.urls[0]);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"content-type\",\"value\":\"application/json\"}," ++
            "{\"name\":\"accept\",\"value\":\"text/event-stream\"}," ++
            "{\"name\":\"X-XAI-Token-Auth\",\"value\":\"xai-grok-cli\"}," ++
            "{\"name\":\"x-authenticateresponse\",\"value\":\"authenticate-response\"}," ++
            "{\"name\":\"x-grok-client-version\",\"value\":\"" ++ versions.grok_client_version ++ "\"}," ++
            "{\"name\":\"x-grok-client-identifier\",\"value\":\"fx\"}," ++
            "{\"name\":\"x-grok-model-override\",\"value\":\"grok-4.5\"}," ++
            "{\"name\":\"x-grok-conv-id\",\"value\":\"session-1\"}]",
        fake.headers[0],
    );
    try std.testing.expectEqualStrings(fake.prepared_body, fake.bodies[0]);
    try std.testing.expectEqualStrings("libfx on grok", result.completed.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), fake.consumed);
}

test "host Grok stream returns the error body of a rejected request" {
    var fake = FakeTransport{
        .model = "grok-4.5",
        .responses = &.{
            .{ .status = 401, .body = "{\"error\":\"token expired\"}" },
        },
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
    try std.testing.expectEqualStrings("{\"error\":\"token expired\"}", result.failed.detail.?);
    try std.testing.expectEqual(@as(usize, 0), fake.consumed);
    try std.testing.expectEqual(fake.calls, fake.closed);
}

test "host Grok stream refuses a direct Grok lease before it opens a request" {
    // The host adds the account's token and id, so a direct lease would go out
    // with neither. Its token never reaches a request, so no refusal can quote it.
    var fake = FakeTransport{ .model = "grok-4.5", .responses = &.{.{ .status = 401, .body = "{\"error\":\"token SECRET_MARK was refused\"}" }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .grok_subscription } };
    try std.testing.expectError(
        error.GrokSubscriptionCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(lease)),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "host Grok stream wipes every block that held a refusal's body" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The marker is not the token, so only wipes keep it out of freed blocks.
    for (FakeTransport.quoting_refusals) |refusal| {
        var fake = FakeTransport{ .model = "grok-4.5", .responses = &.{refusal} };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport() };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var result = try provider(&context).stream(alloc, fake.request(.host_managed));
        defer result.deinit(alloc);
        try std.testing.expectEqual(@as(?std.http.Status, host_stream.httpStatus(refusal.status)), result.failed.http_status);
        // The detail keeps the body's own text; every other block went back wiped.
        try scan.expectWiped();
    }
}

test "host Grok stream classifies plan-limit 429s as healing daily limits" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const Case = struct {
        status: u16 = 429,
        body: []const u8,
        retry_after: i32 = -1,
        kind: stream_provider.FailureKind,
        daily_limit: bool,
        heals: bool,
        reset: ?u64,
    };
    const cases = [_]Case{
        .{
            .body = "{\"code\":\"subscription:free-usage-exhausted\",\"error\":\"You've used all the included free usage for a rolling 24-hour window.\"}",
            .kind = .quota_exhausted,
            .daily_limit = true,
            .heals = true,
            .reset = null,
        },
        .{
            .body = "{\"code\":\"subscription:free-usage-exhausted\",\"error\":\"free usage exhausted\"}",
            .retry_after = 90,
            .kind = .quota_exhausted,
            .daily_limit = true,
            .heals = true,
            .reset = 90,
        },
        .{
            .body = "{\"code\":\"rate_limit\",\"error\":\"slow down\"}",
            .retry_after = 15,
            .kind = .rate_limited,
            .daily_limit = false,
            .heals = false,
            .reset = 15,
        },
        .{
            .status = 403,
            .body = "{\"code\":\"subscription:free-usage-exhausted\",\"error\":\"forbidden\"}",
            .kind = .forbidden,
            .daily_limit = false,
            .heals = false,
            .reset = null,
        },
    };
    for (cases) |case| {
        var fake = FakeTransport{
            .model = "grok-4.5",
            .responses = &.{.{ .status = case.status, .body = case.body, .retry_after = case.retry_after }},
        };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport() };
        var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.kind, result.failed.kind);
        try std.testing.expectEqual(case.daily_limit, result.failed.daily_limit);
        try std.testing.expectEqual(case.heals, result.failed.heals);
        try std.testing.expectEqual(case.reset, result.failed.retry_after_seconds);
        try std.testing.expectEqual(@as(?std.http.Status, host_stream.httpStatus(case.status)), result.failed.http_status);
    }

    var fake = FakeTransport{
        .model = "grok-4.5",
        .responses = &.{.{
            .status = 429,
            .body = "{\"code\":\"subscription:free-usage-exhausted\",\"error\":\"refused \\u0053ECRET_MARK\"}",
        }},
    };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    var result = try provider(&context).stream(alloc, fake.request(.host_managed));
    defer result.deinit(alloc);
    try std.testing.expect(result.failed.daily_limit and result.failed.heals);
    try scan.expectWiped();
}

test "host Grok stream refuses a Gateway credential and a header-unsafe model without sending" {
    var fake = FakeTransport{ .model = "grok-4.5", .responses = &.{.{ .status = 200, .body = reply_sse }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "gateway-key", .source = .ai_gateway_api_key } };
    try std.testing.expectError(
        error.GrokSubscriptionCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(lease)),
    );
    fake.model = "grok-4.5\r\nx-injected: 1";
    try std.testing.expectError(
        error.InvalidXaiGrokModel,
        provider(&context).stream(std.testing.allocator, fake.request(.host_managed)),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "host Grok catalog joins the subscription list and modalities through the host" {
    const models =
        \\{"data":[
        \\  {"id":"grok-4.5","model":"grok-4.5","api_backend":"responses","context_window":500000,"supports_reasoning_effort":true,"reasoning_efforts":[{"value":"low"},{"value":"high"}]},
        \\  {"id":"grok-4.7","model":"grok-4.7","api_backend":"responses","context_window":500000,"supports_reasoning_effort":false,"reasoning_efforts":[]}
        \\]}
    ;
    const modalities =
        \\{"models":[{"id":"grok-4.5","input_modalities":["text","image"],"output_modalities":["text"]}]}
    ;
    var fake = FakeTransport{ .responses = &.{
        .{ .status = 200, .body = models },
        .{ .status = 200, .body = modalities },
    } };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const result = try modelCatalogProvider(&context).fetch_fn(&context, std.testing.allocator, .{
        .access = .host_managed,
        .endpoint = "",
        .view = .picker,
    });
    var catalog = result.catalog;
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expectEqualStrings("https://cli-chat-proxy.grok.com/v1/models", fake.urls[0]);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"accept\",\"value\":\"application/json\"}," ++
            "{\"name\":\"X-XAI-Token-Auth\",\"value\":\"xai-grok-cli\"}," ++
            "{\"name\":\"x-grok-client-version\",\"value\":\"" ++ versions.grok_client_version ++ "\"}," ++
            "{\"name\":\"x-grok-client-identifier\",\"value\":\"fx\"}]",
        fake.headers[0],
    );
    try std.testing.expectEqualStrings("https://api.x.ai/v1/language-models", fake.urls[1]);
    try std.testing.expectEqual(@as(usize, 2), catalog.items.len);
    try std.testing.expectEqualStrings("grok-4.5", catalog.items[0].id);
}

test "host Grok catalog gives back wiped every block of both answers, which quote a secret" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // Each answer outgrows the 16 KiB read, and quotes the secret in a field
    // the catalog does not keep.
    const padding: [40_000]u8 = @splat('x');
    const models = "{\"note\":\"refused SECRET_MARK\",\"pad\":\"" ++ &padding ++ "\",\"data\":[" ++
        "{\"id\":\"grok-4.5\",\"model\":\"grok-4.5\",\"api_backend\":\"responses\",\"context_window\":500000,\"supports_reasoning_effort\":false,\"reasoning_efforts\":[]}]}";
    const modalities = "{\"note\":\"refused SECRET_MARK\",\"pad\":\"" ++ &padding ++ "\",\"models\":[" ++
        "{\"id\":\"grok-4.5\",\"input_modalities\":[\"text\",\"image\"],\"output_modalities\":[\"text\"]}]}";
    var fake = FakeTransport{ .responses = &.{
        .{ .status = 200, .body = models },
        .{ .status = 200, .body = modalities },
    } };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try modelCatalogProvider(&context).fetch_fn(&context, scan.allocator(), .{
        .access = .host_managed,
        .endpoint = "",
        .view = .picker,
    });
    if (result == .catalog) model_catalog.freeModelCatalog(scan.allocator(), &result.catalog) else return error.TestExpectedCatalog;
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try scan.expectWiped();
}

test "host Grok catalog loads without modalities and refuses unmanaged access" {
    const models =
        \\{"data":[{"id":"grok-4.5","model":"grok-4.5","api_backend":"responses","context_window":500000,"supports_reasoning_effort":false,"reasoning_efforts":[]}]}
    ;
    var fake = FakeTransport{ .responses = &.{
        .{ .status = 200, .body = models },
        .{ .status = 401, .body = "" },
    } };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const result = try modelCatalogProvider(&context).fetch_fn(&context, std.testing.allocator, .{ .access = .host_managed, .endpoint = "" });
    var catalog = result.catalog;
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);

    const refused = try modelCatalogProvider(&context).fetch_fn(&context, std.testing.allocator, .{ .endpoint = "" });
    try std.testing.expectEqual(model_catalog.FailureCategory.authentication, refused.failure.category);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}
