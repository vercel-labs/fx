//! Codex (ChatGPT subscription) model requests sent through a host transport,
//! for runtimes such as libfx whose network access belongs to the host. The
//! request and its parsing are the CLI's own; only the HTTP client differs.
const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const versions = @import("../core/gateway/provider_versions.zig");
const responses_protocol = @import("responses_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const host_stream = @import("host_stream_provider.zig");
const host_model_catalog = @import("host_model_catalog.zig");
const openai_codex = @import("openai_codex.zig");
const openai_codex_models = @import("openai_codex_models.zig");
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

/// Loads the account's Codex models. Only host-managed access is supported:
/// the host adds the account's credentials to the request.
pub fn modelCatalogProvider(context: *Context) model_catalog.Provider {
    return .{
        .context = context,
        .fetch_fn = fetchCatalog,
        .provider_id = .codex,
        .refresh_interval_ms = versions.refresh_interval_ms,
    };
}

fn fetchCatalog(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    if (input.access != .host_managed) {
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const headers = [_]std.http.Header{.{ .name = "originator", .value = "fx" }};

    const url = openai_codex_models.modelsUrl(alloc, versions.codex_client_version) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(url);
    const body = switch (try host_model_catalog.get(alloc, context.transport, url, &headers, input.cancel_flag, openai_codex_models.max_catalog_bytes)) {
        .body => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };
    // The host sent the account's token, which the answer can quote.
    defer secret.zeroAndFree(alloc, body);
    return openai_codex_models.catalogFromBody(alloc, body);
}

fn buildRequest(_: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    return openai_codex.buildRequest(alloc, request);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (host_stream.deadlineExpired(request.deadline)) return error.Timeout;
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (!openai_codex.acceptsCredential(request.credential)) {
        return stream_provider.failResult(error.CodexSubscriptionCredentialRequired);
    }
    const context: *Context = @ptrCast(@alignCast(raw.?));
    const transport = context.transport;
    const payload = request.prepared_request_body orelse
        try openai_codex.buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const endpoint = openai_codex.responsesEndpoint() catch |err| return stream_provider.failResult(err);

    var auth = try openai_codex.requestAuthHeaders(alloc, request.credential);
    defer auth.deinit(alloc);
    var extra_buf: [openai_codex.max_extra_headers]std.http.Header = undefined;
    const extra = openai_codex.extraHeaders(&extra_buf, auth.account_id, request.session_id);
    var headers_buf: [openai_codex.max_extra_headers + 2]std.http.Header = undefined;
    var count: usize = 0;
    headers_buf[count] = .{ .name = "content-type", .value = "application/json" };
    count += 1;
    if (auth.authorization) |value| {
        headers_buf[count] = .{ .name = "authorization", .value = value };
        count += 1;
    }
    @memcpy(headers_buf[count..][0..extra.len], extra);
    count += extra.len;

    const opened = try host_stream.openPost(alloc, transport, request, endpoint, headers_buf[0..count], payload);
    defer transport.close(opened.handle);
    if (opened.status != .ok) {
        return host_stream.subscriptionRefusedFailure(alloc, opened, request, try host_stream.readErrorBody(alloc, transport, opened.handle, request));
    }

    var reader: host_stream.HostStreamReader = undefined;
    reader.init(transport, opened.handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
    defer reader.deinit();
    const result = openai_codex.completeFromStream(alloc, request, &reader.interface, null) catch |err| switch (err) {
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
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"libfx ok\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":23,\"output_tokens\":7}}}\n\n";

test "host Codex replies bind their reasoning as native Codex replies do" {
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const adapter = provider(&context);
    for ([_][]const u8{ "gpt-6.1-sol", "gpt-5.4-mini" }) |model| {
        try std.testing.expectEqual(openai_codex.agent_stream_provider.bindsReasoning(model), adapter.bindsReasoning(model));
    }
    try std.testing.expect(adapter.bindsReasoning("gpt-6.1-sol"));
}

test "host Codex stream sends the CLI's request without credentials and parses the reply" {
    var fake = FakeTransport{ .responses = &.{.{ .status = 200, .body = reply_sse }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("POST", fake.methods[0]);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/responses", fake.urls[0]);
    try std.testing.expectEqualStrings(
        "[{\"name\":\"content-type\",\"value\":\"application/json\"}," ++
            "{\"name\":\"originator\",\"value\":\"fx\"}," ++
            "{\"name\":\"OpenAI-Beta\",\"value\":\"responses=experimental\"}," ++
            "{\"name\":\"accept\",\"value\":\"text/event-stream\"}," ++
            "{\"name\":\"session-id\",\"value\":\"session-1\"}," ++
            "{\"name\":\"x-client-request-id\",\"value\":\"session-1\"}]",
        fake.headers[0],
    );
    try std.testing.expectEqualStrings(fake.prepared_body, fake.bodies[0]);
    try std.testing.expectEqualStrings("libfx ok", result.completed.completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Codex stream returns the error body of a rejected request" {
    var fake = FakeTransport{ .responses = &.{.{ .status = 401, .body = "{\"detail\":\"token expired\"}" }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(std.testing.allocator, fake.request(.host_managed));
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
    try std.testing.expectEqualStrings("{\"detail\":\"token expired\"}", result.failed.detail.?);
    try std.testing.expectEqual(@as(usize, 0), fake.consumed);
    try std.testing.expectEqual(@as(usize, 1), fake.closed);
}

test "host Codex stream masks the token a refusal quotes, plain and JSON-escaped" {
    const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
    const alloc = std.testing.allocator;
    const lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } };
    for ([_][]const u8{
        "{\"detail\":\"token SECRET_MARK was refused\"}",
        "{\"detail\":\"token \\u0053ECRET_MARK was refused\"}",
    }) |body| {
        var fake = FakeTransport{ .responses = &.{.{ .status = 401, .body = body }} };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport() };
        var result = try provider(&context).stream(alloc, fake.request(lease));
        defer result.deinit(alloc);
        try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
        const detail = result.failed.detail.?;
        // The host shows the detail as the recovery diagnostic, which decodes JSON escapes.
        const shown = try gateway_error_format.formatHttpRecoveryDiagnostic(alloc, .unauthorized, detail);
        defer alloc.free(shown);
        for ([_][]const u8{ detail, shown }) |text| {
            try std.testing.expect(std.mem.find(u8, text, "SECRET_MARK") == null);
            try std.testing.expect(std.mem.find(u8, text, "u0053ECRET_MARK") == null);
            try std.testing.expect(std.mem.find(u8, text, "was refused") != null);
        }
    }
}

test "host Codex stream shows no token a refusal quotes, the sent one or another of a known shape" {
    const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
    const alloc = std.testing.allocator;
    const sent = "eyJ.fxsentinel-d7-hostcodex-001.sig";
    const other = "vck_fxsentinel0d7hostcodex0002";
    const lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = sent, .source = .chatgpt_subscription, .account_id = "acct_codex_test" } };
    var fake = FakeTransport{ .responses = &.{.{ .status = 401, .body = "{\"error\":\"rejected Bearer " ++ sent ++ " and " ++ other ++ "\"}" }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var result = try provider(&context).stream(alloc, fake.request(lease));
    defer result.deinit(alloc);
    const detail = result.failed.detail.?;
    const shown = try gateway_error_format.formatHttpRecoveryDiagnostic(alloc, .unauthorized, detail);
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, detail, sent) == null);
    try std.testing.expect(std.mem.find(u8, detail, other) == null);
    try std.testing.expect(std.mem.find(u8, detail, "rejected Bearer " ++ @import("../core/shared/text_utils.zig").repeat("*", sent.len) ++ " and [redacted]") != null);
    try std.testing.expect(std.mem.find(u8, shown, sent) == null);
    try std.testing.expect(std.mem.find(u8, shown, other) == null);
}

test "host Codex stream with host-managed access shows no token of a known shape a refusal quotes" {
    const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"detail\":\"rejected vck_HostCodexLeak0123456789 and 1//0gHostCodexRefresh0123456789abcde\"}",
        "{\"detail\":\"rejected \\u0076ck_HostCodexLeak0123456789 and 1\\/\\/0gHostCodexRefresh0123456789abcde\"}",
    }) |body| {
        var fake = FakeTransport{ .responses = &.{.{ .status = 401, .body = body }} };
        defer fake.deinit();
        var context = Context{ .transport = fake.transport() };
        var result = try provider(&context).stream(alloc, fake.request(.host_managed));
        defer result.deinit(alloc);
        const detail = result.failed.detail.?;
        const shown = try gateway_error_format.formatHttpRecoveryDiagnostic(alloc, .unauthorized, detail);
        defer alloc.free(shown);
        for ([_][]const u8{ detail, shown }) |text| {
            try std.testing.expect(std.mem.find(u8, text, "HostCodexLeak") == null);
            try std.testing.expect(std.mem.find(u8, text, "HostCodexRefresh") == null);
            try std.testing.expect(std.mem.find(u8, text, "rejected [redacted] and [redacted]") != null);
        }
    }
}

test "host Codex stream wipes every block that held a refusal's body" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The marker is not the token: the token's own header sites are not
    // what this checks, and only wipes keep an unnamed secret out of freed blocks.
    const leases = [_]stream_provider.CredentialLease{
        .host_managed,
        .{ .direct = .{ .secret_bytes = "token-not-quoted", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
    };
    for (leases) |lease| {
        for (FakeTransport.quoting_refusals) |refusal| {
            var fake = FakeTransport{ .responses = &.{refusal} };
            defer fake.deinit();
            var context = Context{ .transport = fake.transport() };
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            var result = try provider(&context).stream(alloc, fake.request(lease));
            defer result.deinit(alloc);
            try std.testing.expectEqual(@as(?std.http.Status, host_stream.httpStatus(refusal.status)), result.failed.http_status);
            // The detail keeps the body's own text; every other block went back wiped.
            try scan.expectWiped();
        }
    }
}

test "host Codex stream classifies plan-limit 429s as healing daily limits" {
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
            .body = "{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"limit\",\"resets_in_seconds\":7200}}",
            .retry_after = 60,
            .kind = .quota_exhausted,
            .daily_limit = true,
            .heals = true,
            .reset = 7200,
        },
        .{
            .body = "{\"error\":{\"type\":\"usage_limit_reached\",\"code\":\"spend_limit_reached\",\"message\":\"limit\"}}",
            .retry_after = 60,
            .kind = .quota_exhausted,
            .daily_limit = true,
            .heals = true,
            .reset = 60,
        },
        .{
            .body = "{\"error\":{\"type\":\"usage_not_included\",\"message\":\"not included\"}}",
            .kind = .quota_exhausted,
            .daily_limit = true,
            .heals = true,
            .reset = null,
        },
        .{
            .body = "{\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow down\"}}",
            .retry_after = 30,
            .kind = .rate_limited,
            .daily_limit = false,
            .heals = false,
            .reset = 30,
        },
        .{
            .body = "{\"error\":{\"code\":\"insufficient_quota\",\"message\":\"out of credit\"}}",
            .kind = .quota_exhausted,
            .daily_limit = false,
            .heals = false,
            .reset = null,
        },
        .{
            .status = 403,
            .body = "{\"error\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":7200}}",
            .kind = .forbidden,
            .daily_limit = false,
            .heals = false,
            .reset = null,
        },
    };
    for (cases) |case| {
        var fake = FakeTransport{ .responses = &.{.{ .status = case.status, .body = case.body, .retry_after = case.retry_after }} };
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

    var fake = FakeTransport{ .responses = &.{.{
        .status = 429,
        .body = "{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"refused \\u0053ECRET_MARK\",\"resets_in_seconds\":60}}",
    }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    var result = try provider(&context).stream(alloc, fake.request(.host_managed));
    defer result.deinit(alloc);
    try std.testing.expect(result.failed.daily_limit and result.failed.heals);
    try scan.expectWiped();
}

test "host Codex stream refuses a Gateway credential without sending" {
    var fake = FakeTransport{ .responses = &.{.{ .status = 200, .body = reply_sse }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const lease: stream_provider.CredentialLease = .{ .direct = .{ .secret_bytes = "gateway-key", .source = .ai_gateway_api_key } };
    try std.testing.expectError(
        error.CodexSubscriptionCredentialRequired,
        provider(&context).stream(std.testing.allocator, fake.request(lease)),
    );
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "host Codex catalog sends the pinned client version through the host" {
    const models =
        \\{"models":[
        \\  {"slug":"gpt-6.1-sol","visibility":"list","supported_in_api":true,"priority":1,"supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}],"additional_speed_tiers":[],"input_modalities":["text","image"],"context_window":272000},
        \\  {"slug":"gpt-5.6-luna","visibility":"list","supported_in_api":true,"priority":2,"supported_reasoning_levels":[{"effort":"low"}],"additional_speed_tiers":[],"input_modalities":["text"],"context_window":272000}
        \\]}
    ;
    var fake = FakeTransport{ .responses = &.{
        .{ .status = 200, .body = models },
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

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("GET", fake.methods[0]);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/models?client_version=" ++ versions.codex_client_version, fake.urls[0]);
    try std.testing.expectEqualStrings("[{\"name\":\"originator\",\"value\":\"fx\"}]", fake.headers[0]);
    try std.testing.expectEqualStrings("gpt-6.1-sol", catalog.items[0].id);
}

test "host Codex catalog gives back wiped every block of an answer that quotes a secret" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // The answer outgrows the 16 KiB read, and quotes the secret in a field
    // the catalog does not keep.
    const padding: [40_000]u8 = @splat('x');
    const models = "{\"note\":\"refused SECRET_MARK\",\"pad\":\"" ++ &padding ++ "\",\"models\":[" ++
        "{\"slug\":\"gpt-6.1-sol\",\"visibility\":\"list\",\"supported_in_api\":true,\"priority\":1,\"supported_reasoning_levels\":[{\"effort\":\"low\"}],\"additional_speed_tiers\":[],\"input_modalities\":[\"text\"],\"context_window\":272000}," ++
        "{\"slug\":\"gpt-5.6-luna\",\"visibility\":\"list\",\"supported_in_api\":true,\"priority\":2,\"supported_reasoning_levels\":[{\"effort\":\"low\"}],\"additional_speed_tiers\":[],\"input_modalities\":[\"text\"],\"context_window\":272000}]}";
    var fake = FakeTransport{ .responses = &.{.{ .status = 200, .body = models }} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try modelCatalogProvider(&context).fetch_fn(&context, scan.allocator(), .{
        .access = .host_managed,
        .endpoint = "",
        .view = .picker,
    });
    if (result == .catalog) model_catalog.freeModelCatalog(scan.allocator(), &result.catalog) else return error.TestExpectedCatalog;
    try scan.expectWiped();
}

test "host Codex catalog refuses access the host does not manage" {
    var fake = FakeTransport{ .responses = &.{} };
    defer fake.deinit();
    var context = Context{ .transport = fake.transport() };
    const result = try modelCatalogProvider(&context).fetch_fn(&context, std.testing.allocator, .{ .endpoint = "" });
    try std.testing.expectEqual(model_catalog.FailureCategory.authentication, result.failure.category);
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}
