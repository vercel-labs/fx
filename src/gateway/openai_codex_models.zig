const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const chatgpt_oauth = @import("../core/auth/chatgpt_oauth.zig");
const codex_endpoint = @import("../core/auth/codex_endpoint.zig");
const credentials = @import("../core/auth/credentials.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const secret = @import("../core/auth/secret.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const versions = @import("../core/gateway/provider_versions.zig");
const catalog_fetch_failure = @import("catalog_fetch_failure.zig");
const raw_answer_testing = @import("raw_answer_testing.zig");

const max_catalog_models: usize = 128;
const max_model_id_bytes: usize = durable_model.max_bytes;
pub const max_catalog_bytes: usize = 4 * 1024 * 1024;
const fetch_timeout_ms: i64 = 30_000;
const default_models_endpoint = "https://chatgpt.com/backend-api/codex/models";
const e2e_models_endpoint_env = "FX_TEST_OPENAI_CODEX_MODELS_URL";

pub const reviewer_model = "gpt-5.6-luna";
/// Title generation tracks the smallest catalog-backed fast model
/// independently of the permission reviewer so either can move alone.
pub const title_model = "gpt-5.6-luna";

pub const model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchCatalogForProvider,
    .provider_id = .codex,
    .refresh_interval_ms = versions.refresh_interval_ms,
};

pub const cli_model_catalog_provider = gateway_provider.CliModelCatalogProvider{
    .fetch_fn = fetchCliModelCatalog,
};

fn fetchCliModelCatalog(
    _: ?*anyopaque,
    alloc: std.mem.Allocator,
    input: gateway_provider.CliModelCatalogInput,
) gateway_provider.CliModelCatalogResult {
    return switch (model_catalog.fetchWithPublicFallback(model_catalog_provider, alloc, .{
        .access = input.access,
        .endpoint = input.endpoint,
        .cancel_flag = input.cancel_flag,
        .view = .full,
    })) {
        .loaded => |loaded| blk: {
            var catalog = loaded.catalog;
            defer model_catalog.freeModelCatalog(alloc, &catalog);
            const ids = model_catalog.projectModelIds(alloc, catalog.items) catch return .{ .failure = .{
                .access = loaded.provenance.access,
                .anonymous_fallback_used = false,
                .failure = .{ .category = .resource_exhausted },
            } };
            break :blk .{ .loaded = .{
                .ids = ids,
                .provenance = loaded.provenance,
            } };
        },
        .failed => |failure| .{ .failure = failure },
    };
}

fn fetchCatalogForProvider(
    _: ?*anyopaque,
    alloc: std.mem.Allocator,
    input: model_catalog.FetchInput,
) std.mem.Allocator.Error!model_catalog.ProviderResult {
    const request_auth = catalogRequestAuth(input.access) orelse
        return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
    var owned_account_id: ?[]u8 = null;
    defer if (owned_account_id) |account| alloc.free(account);
    // A custom Codex endpoint's key names no ChatGPT account.
    const account_id = request_auth.account_id orelse if (codex_endpoint.active()) null else if (request_auth.credential) |credential| account: {
        owned_account_id = chatgpt_oauth.extractAccountId(alloc, credential) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
        };
        break :account owned_account_id.?;
    } else null;
    var fallback_cancel = std.atomic.Value(bool).init(false);
    const cancel_flag = input.cancel_flag orelse &fallback_cancel;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(fetch_timeout_ms),
    });
    const version: ?[]const u8 = if (request_auth.credential != null) versions.codex_client_version else null;
    const request_url = modelsUrl(alloc, version) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .runtime } };
    };
    defer alloc.free(request_url);

    var operation = FetchOperation{
        .alloc = alloc,
        .url = request_url,
        .credential = request_auth.credential,
        .account_id = account_id,
    };
    var response = gateway_client.runBoundedHttpOperation(
        FetchResponse,
        alloc,
        cancel_flag,
        deadline,
        &operation,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.CodexModelCatalogTooLarge) return .{ .failure = .{ .category = .malformed_response } };
        return .{ .failure = catalog_fetch_failure.classify(err) };
    };
    defer response.deinit(alloc);
    if (response.status != .ok) {
        return .{ .failure = model_catalog.failureForHttpStatus(response.status) };
    }
    return catalogFromBody(alloc, response.body);
}

/// Parses a successful Codex models response. A catalog without the permission
/// reviewer's model is malformed. The result owns its catalog.
pub fn catalogFromBody(alloc: std.mem.Allocator, body: []const u8) std.mem.Allocator.Error!model_catalog.ProviderResult {
    var catalog = parseCatalog(alloc, body) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .malformed_response, .http_status = .ok } };
    };
    var reviewer_available = false;
    for (catalog.items) |entry| {
        if (std.mem.eql(u8, entry.id, reviewer_model)) {
            reviewer_available = true;
            break;
        }
    }
    if (!reviewer_available) {
        model_catalog.freeModelCatalog(alloc, &catalog);
        return .{ .failure = .{ .category = .malformed_response, .http_status = .ok } };
    }
    return .{ .catalog = catalog };
}

const CatalogRequestAuth = struct {
    credential: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
};

fn catalogRequestAuth(access: credentials.CatalogAccess) ?CatalogRequestAuth {
    return switch (access) {
        .host_managed => .{},
        .public_only => null,
        .authenticated => |authenticated| if (authenticated.source == .chatgpt_subscription)
            .{
                .credential = authenticated.credential,
                .account_id = authenticated.account_id,
            }
        else
            null,
    };
}

const FetchResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *FetchResponse, alloc: std.mem.Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        self.* = undefined;
    }
};

const FetchOperation = struct {
    alloc: std.mem.Allocator,
    url: []const u8,
    credential: ?[]const u8,
    account_id: ?[]const u8,

    pub fn run(self: *@This()) !FetchResponse {
        var auth_header: ?[]u8 = null;
        defer if (auth_header) |value| secret.zeroAndFree(self.alloc, value);
        var headers: std.http.Client.Request.Headers = .{
            .user_agent = .{ .override = gateway_client.user_agent },
            .accept_encoding = .omit,
        };
        if (self.credential) |credential| {
            auth_header = try secret.allocPrint(self.alloc, "Bearer {s}", .{credential});
            headers.authorization = .{ .override = auth_header.? };
        }
        const body_buffer = try self.alloc.alloc(u8, max_catalog_bytes + 1);
        defer secret.zeroAndFree(self.alloc, body_buffer);
        var response_writer = std.Io.Writer.fixed(body_buffer);
        var extra_headers: [3]std.http.Header = undefined;
        var extra_len: usize = 0;
        if (self.account_id) |account_id| if (!codex_endpoint.active()) {
            extra_headers[extra_len] = .{ .name = "chatgpt-account-id", .value = account_id };
            extra_len += 1;
        };
        extra_headers[extra_len] = .{ .name = "originator", .value = "fx" };
        extra_len += 1;
        extra_headers[extra_len] = .{ .name = "accept", .value = "application/json" };
        extra_len += 1;
        const result = gateway_client.fetchWholeBodyOnOpenJob(.{
            .location = .{ .url = self.url },
            .method = .GET,
            .headers = headers,
            .extra_headers = extra_headers[0..extra_len],
            .response_writer = &response_writer,
            .redirect_behavior = .unhandled,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.CodexModelCatalogTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_catalog_bytes) return error.CodexModelCatalogTooLarge;
        return .{
            .status = result.status,
            .body = try self.alloc.dupe(u8, body),
        };
    }
};

/// The models endpoint, with the Codex client version when given. Caller owns it.
pub fn modelsUrl(alloc: std.mem.Allocator, version: ?[]const u8) ![]u8 {
    if (codex_endpoint.configured()) |custom| {
        const compatible = version orelse return fmt_rt.allocPrint(alloc, "{s}/models", .{custom.base_url});
        return fmt_rt.allocPrint(alloc, "{s}/models?client_version={s}", .{ custom.base_url, compatible });
    }
    const base = io_mod.getenv(e2e_models_endpoint_env) orelse default_models_endpoint;
    if (io_mod.getenv(e2e_models_endpoint_env) != null and !gateway_client.isLoopbackHttpUrl(base)) {
        return error.InvalidE2ECodexModelsEndpoint;
    }
    const compatible = version orelse return alloc.dupe(u8, base);
    const separator: u8 = if (std.mem.findScalar(u8, base, '?') == null) '?' else '&';
    return fmt_rt.allocPrint(
        alloc,
        "{s}{c}client_version={s}",
        .{ base, separator, compatible },
    );
}

fn parseCatalog(
    alloc: std.mem.Allocator,
    json_text: []const u8,
) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    // The answer can quote the token the request sent, and the parse copies
    // its strings, so its blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), json_text, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidCodexModelCatalog;
    const models_value = parsed.value.object.get("models") orelse
        return error.InvalidCodexModelCatalog;
    if (models_value != .array or models_value.array.items.len > max_catalog_models) {
        return error.InvalidCodexModelCatalog;
    }

    var catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &catalog);
    for (models_value.array.items) |value| {
        if (value != .object) return error.InvalidCodexModelCatalog;
        const object = value.object;
        const visibility = try requiredString(object, "visibility");
        const supported = try requiredBool(object, "supported_in_api");
        if (!supported or !std.mem.eql(u8, visibility, "list")) continue;

        const slug = try requiredString(object, "slug");
        try validateModelId(slug);
        const id = try alloc.dupe(u8, slug);
        errdefer alloc.free(id);
        const model_type = try alloc.dupe(u8, "language");
        errdefer alloc.free(model_type);
        var reasoning_efforts: std.ArrayList(types.ReasoningEffort) = .empty;
        errdefer reasoning_efforts.deinit(alloc);
        try appendReasoningEfforts(alloc, &reasoning_efforts, object);
        const context_window = try optionalPositiveU32(object, "context_window");
        const has_vision = try stringArrayContains(object, "input_modalities", "image");
        const supports_fast = try stringArrayContains(object, "additional_speed_tiers", "fast");

        try catalog.append(alloc, .{
            .id = id,
            .model_type = model_type,
            .has_tool_use = true,
            .has_reasoning = reasoning_efforts.items.len > 0,
            .reasoning_efforts = reasoning_efforts,
            .supports_fast_mode = supports_fast,
            .has_vision = has_vision,
            .has_file_input = has_vision,
            .has_implicit_caching = true,
            .context_window = context_window,
        });
    }
    return catalog;
}

fn appendReasoningEfforts(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(types.ReasoningEffort),
    object: std.json.ObjectMap,
) !void {
    const value = object.get("supported_reasoning_levels") orelse return;
    if (value != .array or value.array.items.len > types.ReasoningEffort.max_options) {
        return error.InvalidCodexModelCatalog;
    }
    for (value.array.items) |entry| {
        if (entry != .object) return error.InvalidCodexModelCatalog;
        const effort = try requiredString(entry.object, "effort");
        const parsed = types.ReasoningEffort.parse(effort) orelse
            return error.InvalidCodexModelCatalog;
        try out.append(alloc, parsed);
    }
}

fn stringArrayContains(
    object: std.json.ObjectMap,
    key: []const u8,
    expected: []const u8,
) !bool {
    const value = object.get(key) orelse return false;
    if (value != .array or value.array.items.len > 32) return error.InvalidCodexModelCatalog;
    for (value.array.items) |entry| {
        if (entry != .string) return error.InvalidCodexModelCatalog;
        if (std.mem.eql(u8, entry.string, expected)) return true;
    }
    return false;
}

fn optionalPositiveU32(object: std.json.ObjectMap, key: []const u8) !u32 {
    const value = object.get(key) orelse return 0;
    if (value == .null) return 0;
    if (value != .integer or value.integer < 0) return error.InvalidCodexModelCatalog;
    return std.math.cast(u32, value.integer) orelse error.InvalidCodexModelCatalog;
}

fn requiredString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidCodexModelCatalog;
    if (value != .string or value.string.len == 0) return error.InvalidCodexModelCatalog;
    return value.string;
}

fn requiredBool(object: std.json.ObjectMap, key: []const u8) !bool {
    const value = object.get(key) orelse return error.InvalidCodexModelCatalog;
    if (value != .bool) return error.InvalidCodexModelCatalog;
    return value.bool;
}

fn validateModelId(id: []const u8) !void {
    if (id.len == 0 or id.len > max_model_id_bytes) return error.InvalidCodexModelCatalog;
    for (id) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidCodexModelCatalog;
    }
}

test "Codex catalog parser keeps visible API models and live capabilities" {
    const alloc = std.testing.allocator;
    const json =
        \\{"models":[
        \\  {"slug":"gpt-5.4-mini","visibility":"list","supported_in_api":true,"priority":7,"supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}],"additional_speed_tiers":[],"input_modalities":["text","image"],"context_window":272000},
        \\  {"slug":"hidden","visibility":"hide","supported_in_api":true,"priority":8,"supported_reasoning_levels":[],"additional_speed_tiers":["fast"],"input_modalities":["text"],"context_window":1},
        \\  {"slug":"unsupported","visibility":"list","supported_in_api":false,"priority":9,"supported_reasoning_levels":[],"additional_speed_tiers":[],"input_modalities":["text"],"context_window":1}
        \\]}
    ;
    var catalog = try parseCatalog(alloc, json);
    defer model_catalog.freeModelCatalog(alloc, &catalog);

    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);
    const model = catalog.items[0];
    try std.testing.expectEqualStrings("gpt-5.4-mini", model.id);
    try std.testing.expect(model.has_tool_use);
    try std.testing.expect(model.has_reasoning);
    try std.testing.expectEqual(@as(usize, 2), model.reasoning_efforts.items.len);
    try std.testing.expect(!model.supports_fast_mode);
    try std.testing.expect(model.has_vision);
    try std.testing.expect(model.has_file_input);
    try std.testing.expectEqual(@as(u32, 272_000), model.context_window);
}

test "FXC-4107: the Codex catalog parse gives back wiped every block that held a quoted secret" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // Escaped, the secret is only in the copies the parse decodes.
    const json =
        \\{"note":"refused SECRET\u005fMARK","models":[
        \\  {"slug":"gpt-5.4-mini","visibility":"list","supported_in_api":true,"priority":7,"supported_reasoning_levels":[{"effort":"low"}],"additional_speed_tiers":[],"input_modalities":["text"],"context_window":272000}
        \\]}
    ;
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var catalog = try parseCatalog(scan.allocator(), json);
    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);
    model_catalog.freeModelCatalog(scan.allocator(), &catalog);
    try scan.expectWiped();
}

test "Codex catalog URL carries the pinned client version" {
    const url = try modelsUrl(std.testing.allocator, versions.codex_client_version);
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("https://chatgpt.com/backend-api/codex/models?client_version=" ++ versions.codex_client_version, url);
}

test "host-managed Codex catalog auth carries no local headers" {
    const auth = catalogRequestAuth(.host_managed) orelse return error.TestExpectedHostManagedCatalogAuth;
    try std.testing.expect(auth.credential == null);
    try std.testing.expect(auth.account_id == null);
}

test "a Codex catalog fetch stops at once when cancelled during a lookup that hangs" {
    const stuck_lookup_testing = @import("stuck_lookup_testing.zig");
    var stuck = stuck_lookup_testing.StuckLookups.install();
    defer {
        stuck.release();
        // A job that is still open fails the test's leak check.
        gateway_client.waitForOwnClientOpenJobs() catch {};
        stuck.deinit();
    }
    var cancel = std.atomic.Value(bool).init(false);
    const canceller = try stuck.cancelOnceStuck(&cancel);
    defer canceller.join();
    var operation = FetchOperation{
        .alloc = std.testing.allocator,
        .url = "https://codex.stuck-lookup.test/backend-api/codex/models",
        .credential = "codex-key",
        .account_id = "account-example",
    };
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expectError(error.Cancelled, gateway_client.runBoundedHttpOperation(
        FetchResponse,
        std.testing.allocator,
        &cancel,
        std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(fetch_timeout_ms) }),
        &operation,
    ));
    try std.testing.expect(stuck_lookup_testing.elapsedMsSince(started) < 1_000);
}

const codex_test_access: credentials.CatalogAccess = .{ .authenticated = .{
    .source = .chatgpt_subscription,
    .credential = "codex-token",
    .team_context = null,
    .account_id = "acct_codex",
} };

const codex_answer_head = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n";
const codex_reviewer_body = "{\"models\":[{\"slug\":\"" ++ reviewer_model ++ "\",\"visibility\":\"list\",\"supported_in_api\":true}]}";

/// Fetches the Codex catalog through the public provider, from a loopback
/// server that sends `answer` or from a closed port when `answer` is null. The
/// result must be a failure with `category` and `retryable`.
fn expectCodexCatalogFailure(answer: ?[]const u8, category: model_catalog.FailureCategory, retryable: bool) !void {
    const alloc = std.testing.allocator;
    var server: ?raw_answer_testing.AnswerServer = null;
    if (answer) |bytes| server = try raw_answer_testing.AnswerServer.start(alloc, bytes);
    const url = if (server) |running|
        try running.url(alloc, "/backend-api/codex/models")
    else
        try alloc.dupe(u8, "http://127.0.0.1:1/backend-api/codex/models");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{
        .{ "FX_TEST_OPENAI_CODEX_MODELS_URL", url },
    });
    defer env.deinit();
    const result = try model_catalog_provider.fetch(alloc, .{ .access = codex_test_access, .endpoint = "" });
    if (server) |running| try running.finish();
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(category, failure.category);
            try std.testing.expectEqual(retryable, failure.retryable);
        },
        .catalog => |catalog| {
            var unexpected = catalog;
            model_catalog.freeModelCatalog(alloc, &unexpected);
            return error.TestExpectedCatalogFailure;
        },
    }
}

test "Codex catalog cut inside its Content-Length is malformed and retryable, even when the reviewer model is kept" {
    const answer: []const u8 = codex_answer_head ++ codex_reviewer_body;
    try expectCodexCatalogFailure(answer, .malformed_response, true);
}

test "Codex catalog gzip that is not gzip is malformed and not retryable" {
    const answer: []const u8 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 13\r\nConnection: close\r\n\r\n{\"models\":[]}";
    try expectCodexCatalogFailure(answer, .malformed_response, false);
}

test "Codex catalog cut inside a chunk is malformed and retryable" {
    const answer: []const u8 = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n40\r\n{\"models\":[";
    try expectCodexCatalogFailure(answer, .malformed_response, true);
}

test "Codex catalog refused before it connects is a retryable transport failure" {
    try expectCodexCatalogFailure(null, .transport, true);
}

test "Codex catalog body over its size cap is malformed and not retryable" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, max_catalog_bytes + 1);
    defer alloc.free(body);
    @memset(body, ' ');
    const answer = try alloc.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
    defer alloc.free(answer);
    try expectCodexCatalogFailure(answer, .malformed_response, false);
}

test "a Codex catalog fetch gives back wiped every block that held its Bearer header" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", codex_reviewer_body);
    defer alloc.free(answer);
    var head: raw_answer_testing.AnswerServer.RequestHead = .{};
    const server = try raw_answer_testing.AnswerServer.startCapturing(alloc, answer, &head);
    const url = try server.url(alloc, "/backend-api/codex/models");
    defer alloc.free(url);
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var operation = FetchOperation{
        .alloc = scan.allocator(),
        .url = url,
        .credential = "SECRET_MARK",
        .account_id = "acct_codex",
    };
    const fetched = operation.run();
    try server.finish();
    var response = try fetched;
    response.deinit(scan.allocator());
    try std.testing.expect(std.mem.find(u8, head.bytes(), "Bearer SECRET_MARK\r\n") != null);
    try scan.expectWiped();
}

test "a custom Codex endpoint serves the model catalog, and needs both its URL and its key" {
    const alloc = std.testing.allocator;
    {
        const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{
            .{ codex_endpoint.base_url_env, "https://codex.example.com/v1/" },
            .{ codex_endpoint.api_key_env, "sk-test" },
        });
        defer env.deinit();
        const with_version = try modelsUrl(alloc, "1.2.3");
        defer alloc.free(with_version);
        try std.testing.expectEqualStrings("https://codex.example.com/v1/models?client_version=1.2.3", with_version);
        const bare = try modelsUrl(alloc, null);
        defer alloc.free(bare);
        try std.testing.expectEqualStrings("https://codex.example.com/v1/models", bare);
    }
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{
        .{ codex_endpoint.base_url_env, "https://codex.example.com/v1" },
    });
    defer env.deinit();
    const default_url = try modelsUrl(alloc, null);
    defer alloc.free(default_url);
    try std.testing.expectEqualStrings(default_models_endpoint, default_url);
}
