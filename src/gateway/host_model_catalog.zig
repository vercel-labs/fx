const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const host_stream = @import("host_stream_provider.zig");
const builtin_gateway = @import("../builtins/gateway.zig");
const secret = @import("../core/auth/secret.zig");
const Allocator = std.mem.Allocator;

const max_catalog_bytes = 4 * 1024 * 1024;

/// Borrows the host transport for the lifetime of the provider.
pub fn provider(transport: *host_stream.Transport) model_catalog.Provider {
    return .{ .context = transport, .fetch_fn = fetch };
}

fn fetch(raw: ?*anyopaque, alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!model_catalog.ProviderResult {
    const transport: *host_stream.Transport = @ptrCast(@alignCast(raw.?));
    const team_path = try builtin_gateway.modelCatalogTeamPath(alloc, input.endpoint, input.access);
    defer if (team_path) |owned| alloc.free(owned);
    const url = try fmt_rt.allocPrint(alloc, "{s}{s}", .{ builtin_gateway.default_model_catalog_base_url, team_path orelse input.endpoint });
    defer alloc.free(url);
    const auth = if (input.access.authorizationCredential()) |credential| try secret.allocPrint(alloc, "Bearer {s}", .{credential}) else null;
    defer if (auth) |value| secret.zeroAndFree(alloc, value);
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(alloc);
    if (auth) |value| try headers.append(alloc, .{ .name = "authorization", .value = value });
    if (builtin_gateway.modelCatalogHeaderTeam(input.access)) |team| try headers.append(alloc, .{ .name = "x-vercel-ai-gateway-team", .value = team });
    const body = switch (try get(alloc, transport.*, url, headers.items, input.cancel_flag, max_catalog_bytes)) {
        .body => |body| body,
        .failure => |failure| return .{ .failure = failure },
    };
    defer secret.zeroAndFree(alloc, body);
    const catalog = builtin_gateway.parseModelCatalogForView(alloc, body, input.view) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .malformed_response } };
    };
    return .{ .catalog = catalog };
}

test "a catalog fetch through the host gives back wiped every block that held its Bearer header" {
    const credentials = @import("../core/auth/credentials.zig");
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const RecordingTransport = struct {
        headers: [512]u8 = undefined,
        headers_len: usize = 0,

        fn open(raw: ?*anyopaque, _: []const u8, _: []const u8, headers_json: []const u8, _: []const u8) anyerror!i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (headers_json.len > self.headers.len) return error.TestRequestTooLarge;
            @memcpy(self.headers[0..headers_json.len], headers_json);
            self.headers_len = headers_json.len;
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 401;
            return 1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return 0;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };
    var recorder: RecordingTransport = .{};
    var transport: host_stream.Transport = .{
        .context = &recorder,
        .open_fn = RecordingTransport.open,
        .status_fn = RecordingTransport.status,
        .next_fn = RecordingTransport.next,
        .close_fn = RecordingTransport.close,
    };
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const result = try provider(&transport).fetch(scan.allocator(), .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "SECRET_MARK", null, null),
        .endpoint = builtin_gateway.models_path,
    });
    try std.testing.expect(result == .failure);
    try std.testing.expect(std.mem.find(u8, recorder.headers[0..recorder.headers_len], "Bearer SECRET_MARK") != null);
    try scan.expectWiped();
}

test "a host catalog body that quotes a secret goes back wiped, also each block it outgrew" {
    const credentials = @import("../core/auth/credentials.zig");
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const FakeTransport = @import("host_transport_testing.zig").FakeTransport;
    // The secret is in a field the catalog does not keep, so only the body
    // holds it, and the body outgrows the 16 KiB read, so it moves as it grows.
    const padding: [40_000]u8 = @splat('x');
    const body = "{\"note\":\"refused SECRET_MARK\",\"pad\":\"" ++ &padding ++ "\",\"data\":[{\"id\":\"fx/test-model\",\"type\":\"language\"}]}";
    var fake = FakeTransport{ .responses = &.{.{ .status = 200, .body = body }} };
    defer fake.deinit();
    var transport = fake.transport();
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try provider(&transport).fetch(scan.allocator(), .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", null, null),
        .endpoint = builtin_gateway.models_path,
    });
    if (result == .catalog) model_catalog.freeModelCatalog(scan.allocator(), &result.catalog) else return error.TestExpectedCatalog;
    try scan.expectWiped();
}

const GetResult = union(enum) {
    /// Owned by the caller, who frees it with `secret.zeroAndFree`: it can
    /// quote a credential the request carried.
    body: []u8,
    failure: model_catalog.Failure,
};

/// Sends one GET through the host and reads a 200 response body of at most
/// `max_bytes`. Other statuses map to catalog failures.
pub fn get(
    alloc: Allocator,
    transport: host_stream.Transport,
    url: []const u8,
    headers: []const std.http.Header,
    cancel_flag: ?*std.atomic.Value(bool),
    max_bytes: usize,
) Allocator.Error!GetResult {
    // The headers can hold the Bearer header, so every block the writer gives back is wiped.
    var wiping: secret.Wiping = .init(alloc);
    var encoded: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer encoded.deinit();
    text_utils.writeJsonCompact(headers, &encoded.writer) catch return error.OutOfMemory;
    if (cancelled(cancel_flag)) return .{ .failure = .{ .category = .cancellation } };
    const handle = transport.open_fn(transport.context, "GET", url, encoded.written(), "") catch return .{ .failure = .{ .category = .transport } };
    if (handle < 0) return .{ .failure = .{ .category = .transport } };
    defer transport.close_fn(transport.context, handle);
    var status: u16 = 0;
    while (true) {
        if (cancelled(cancel_flag)) return .{ .failure = .{ .category = .cancellation } };
        const state = transport.status_fn(transport.context, handle, &status);
        if (state == 1) break;
        if (state < 0) return .{ .failure = .{ .category = if (state == -2) .cancellation else .transport } };
    }
    const http_status = host_stream.httpStatus(status) orelse return .{ .failure = .{ .category = .transport } };
    if (http_status != .ok) return .{ .failure = model_catalog.failureForHttpStatus(http_status) };
    // The body can quote the credential too, so it grows through the same
    // wiping allocator, and its read buffer is zeroed.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(wiping.allocator());
    var chunk: [16 * 1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &chunk);
    while (true) {
        if (cancelled(cancel_flag)) return .{ .failure = .{ .category = .cancellation } };
        const count = transport.next_fn(transport.context, handle, &chunk);
        if (count == -3) continue;
        if (count < 0) return .{ .failure = .{ .category = if (count == -2) .cancellation else .transport } };
        if (count == 0) break;
        const size: usize = @intCast(count);
        if (size > chunk.len or size > max_bytes -| body.items.len) return .{ .failure = .{ .category = .resource_exhausted } };
        try body.appendSlice(wiping.allocator(), chunk[0..size]);
    }
    return .{ .body = try body.toOwnedSlice(wiping.allocator()) };
}

fn cancelled(cancel_flag: ?*std.atomic.Value(bool)) bool {
    return if (cancel_flag) |flag| flag.load(.seq_cst) else false;
}

test "catalog GET fails cleanly on a status outside the HTTP range" {
    const FakeTransport = struct {
        status_code: u16,
        close_calls: usize = 0,

        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
            return 3;
        }
        fn status(raw: ?*anyopaque, _: i32, status_out: *u16) i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            status_out.* = self.status_code;
            return 1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return 0;
        }
        fn close(raw: ?*anyopaque, _: i32) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.close_calls += 1;
        }
    };

    for ([_]u16{ 0, 99, 404, 600, 1024, 65535 }) |code| {
        var fake: FakeTransport = .{ .status_code = code };
        const transport: host_stream.Transport = .{
            .context = &fake,
            .open_fn = FakeTransport.open,
            .status_fn = FakeTransport.status,
            .next_fn = FakeTransport.next,
            .close_fn = FakeTransport.close,
        };
        const result = try get(std.testing.allocator, transport, "https://example.invalid/v1/models", &.{}, null, 1024);
        try std.testing.expect(result == .failure);
        if (code == 404) {
            try std.testing.expectEqual(@as(?std.http.Status, .not_found), result.failure.http_status);
        } else {
            try std.testing.expectEqual(model_catalog.FailureCategory.transport, result.failure.category);
            try std.testing.expectEqual(@as(?std.http.Status, null), result.failure.http_status);
        }
        try std.testing.expectEqual(@as(usize, 1), fake.close_calls);
    }
}

test "a catalog GET cancelled before it opens never reaches the host" {
    // No caller has a pulse to give this door: each fetch runs
    // outside a turn, so the flag it checks here is the whole check.
    const FakeTransport = struct {
        opens: usize = 0,

        fn open(raw: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.opens += 1;
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, _: *u16) i32 {
            return -1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return -1;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };
    var fake: FakeTransport = .{};
    const transport: host_stream.Transport = .{
        .context = &fake,
        .open_fn = FakeTransport.open,
        .status_fn = FakeTransport.status,
        .next_fn = FakeTransport.next,
        .close_fn = FakeTransport.close,
    };
    var cancel_flag = std.atomic.Value(bool).init(true);
    const result = try get(std.testing.allocator, transport, "https://example.invalid/v1/models", &.{}, &cancel_flag, 1024);
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(model_catalog.FailureCategory.cancellation, result.failure.category);
    try std.testing.expectEqual(@as(usize, 0), fake.opens);
}

test "catalog sends an fx login team as teamId and other teams in the team header" {
    const credentials = @import("../core/auth/credentials.zig");
    const RecordingTransport = struct {
        url: [256]u8 = undefined,
        url_len: usize = 0,
        headers: [512]u8 = undefined,
        headers_len: usize = 0,

        fn open(raw: ?*anyopaque, _: []const u8, url: []const u8, headers_json: []const u8, _: []const u8) anyerror!i32 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (url.len > self.url.len or headers_json.len > self.headers.len) return error.TestRequestTooLarge;
            @memcpy(self.url[0..url.len], url);
            self.url_len = url.len;
            @memcpy(self.headers[0..headers_json.len], headers_json);
            self.headers_len = headers_json.len;
            return 3;
        }
        fn status(_: ?*anyopaque, _: i32, status_out: *u16) i32 {
            status_out.* = 401;
            return 1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return 0;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };
    const catalog_url = builtin_gateway.default_model_catalog_base_url ++ builtin_gateway.models_path;
    const cases = [_]struct {
        access: credentials.CatalogAccess,
        url: []const u8,
        team_header: ?[]const u8,
    }{
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.fx_login, "login-token", "team_123", null), .url = catalog_url ++ "?teamId=team_123", .team_header = null },
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "api-key", "team_123", null), .url = catalog_url, .team_header = "team_123" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.url});
        var recorder: RecordingTransport = .{};
        var transport: host_stream.Transport = .{
            .context = &recorder,
            .open_fn = RecordingTransport.open,
            .status_fn = RecordingTransport.status,
            .next_fn = RecordingTransport.next,
            .close_fn = RecordingTransport.close,
        };
        const result = try provider(&transport).fetch(std.testing.allocator, .{
            .access = case.access,
            .endpoint = builtin_gateway.models_path,
        });
        try std.testing.expect(result == .failure);
        try std.testing.expectEqualStrings(case.url, recorder.url[0..recorder.url_len]);

        const Header = struct { name: []const u8, value: []const u8 };
        const parsed = try std.json.parseFromSlice([]const Header, std.testing.allocator, recorder.headers[0..recorder.headers_len], .{});
        defer parsed.deinit();
        var authorized = false;
        var team_header: ?[]const u8 = null;
        for (parsed.value) |header| {
            if (std.mem.eql(u8, header.name, "authorization")) authorized = true;
            if (std.mem.eql(u8, header.name, "x-vercel-ai-gateway-team")) team_header = header.value;
        }
        try std.testing.expect(authorized);
        if (case.team_header) |want| {
            try std.testing.expectEqualStrings(want, team_header orelse return error.TestExpectedTeamHeader);
        } else {
            try std.testing.expect(team_header == null);
        }
    }
}
