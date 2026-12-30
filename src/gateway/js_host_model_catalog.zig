const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const host_stream = @import("host_stream_provider.zig");
const builtin_gateway = @import("../builtins/gateway.zig");
const secret = @import("../core/auth/secret.zig");

const Allocator = std.mem.Allocator;

extern "fx" fn fx_http_request(
    method_ptr: [*]const u8,
    method_len: usize,
    url_ptr: [*]const u8,
    url_len: usize,
    headers_ptr: [*]const u8,
    headers_len: usize,
    body_ptr: [*]const u8,
    body_len: usize,
    status_out: *u16,
    response_ptr: [*]u8,
    response_cap: usize,
) i32;

pub const provider = model_catalog.Provider{ .fetch_fn = fetch };

fn fetch(
    _: ?*anyopaque,
    alloc: Allocator,
    input: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    return fetchWith(fx_http_request, alloc, input);
}

/// `request` has the signature of `fx_http_request`, which tests replace.
fn fetchWith(
    request: anytype,
    alloc: Allocator,
    input: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    if (input.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    }

    const team_path = try builtin_gateway.modelCatalogTeamPath(alloc, input.endpoint, input.access);
    defer if (team_path) |owned| alloc.free(owned);
    const url = try fmt_rt.allocPrint(alloc, "{s}{s}", .{
        builtin_gateway.default_model_catalog_base_url,
        team_path orelse input.endpoint,
    });
    defer alloc.free(url);

    const Header = struct { name: []const u8, value: []const u8 };
    var headers: std.ArrayList(Header) = .empty;
    defer headers.deinit(alloc);
    const authorization = if (input.access.authorizationCredential()) |credential|
        try secret.allocPrint(alloc, "Bearer {s}", .{credential})
    else
        null;
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    if (authorization) |value| {
        try headers.append(alloc, .{ .name = "authorization", .value = value });
    }
    if (builtin_gateway.modelCatalogHeaderTeam(input.access)) |team| {
        try headers.append(alloc, .{ .name = "x-vercel-ai-gateway-team", .value = team });
    }

    // The headers hold the Bearer header, so every block the writer gives back is wiped.
    var wiping: secret.Wiping = .init(alloc);
    var headers_json: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer headers_json.deinit();
    text_utils.writeJsonCompact(headers.items, &headers_json.writer) catch return error.OutOfMemory;

    const response_cap = 4 * 1024 * 1024;
    const response = try alloc.alloc(u8, response_cap);
    // The answer, a refusal too, can quote the Bearer header the request sent.
    defer secret.zeroAndFree(alloc, response);
    var status: u16 = 0;
    const method = "GET";
    const response_len = request(
        method.ptr,
        method.len,
        url.ptr,
        url.len,
        headers_json.writer.buffered().ptr,
        headers_json.writer.buffered().len,
        "".ptr,
        0,
        &status,
        response.ptr,
        response.len,
    );
    if (response_len < 0) return .{ .failure = .{ .category = .transport, .retryable = true } };
    if (response_len > response.len) return .{ .failure = .{ .category = .resource_exhausted } };
    const http_status = host_stream.httpStatus(status) orelse return .{ .failure = .{ .category = .transport } };
    if (http_status != .ok) {
        return .{ .failure = model_catalog.failureForHttpStatus(http_status) };
    }

    const catalog = builtin_gateway.parseModelCatalogForView(
        alloc,
        response[0..@intCast(response_len)],
        input.view,
    ) catch |err| return .{ .failure = .{
        .category = if (err == error.OutOfMemory) .resource_exhausted else .malformed_response,
        .http_status = .ok,
    } };
    return .{ .catalog = catalog };
}

test "a browser catalog answer that quotes a secret goes back wiped, a refusal too" {
    const credentials = @import("../core/auth/credentials.zig");
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const QuotingHost = struct {
        var status: u16 = 0;
        const catalog_body = "{\"note\":\"refused SECRET_MARK\",\"data\":[{\"id\":\"fx/test-model\",\"type\":\"language\"}]}";
        const refusal_body = "{\"error\":{\"message\":\"key SECRET_MARK was refused\"}}";

        fn call(_: [*]const u8, _: usize, _: [*]const u8, _: usize, _: [*]const u8, _: usize, _: [*]const u8, _: usize, status_out: *u16, response_ptr: [*]u8, response_cap: usize) i32 {
            const body: []const u8 = if (status == 200) catalog_body else refusal_body;
            if (body.len > response_cap) return -1;
            @memcpy(response_ptr[0..body.len], body);
            status_out.* = status;
            return @intCast(body.len);
        }
    };
    for ([_]u16{ 200, 401 }) |status| {
        errdefer std.debug.print("failed case: HTTP {d}\n", .{status});
        QuotingHost.status = status;
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var result = try fetchWith(QuotingHost.call, scan.allocator(), .{
            .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", null, null),
            .endpoint = builtin_gateway.models_path,
        });
        switch (result) {
            .catalog => |*catalog| model_catalog.freeModelCatalog(scan.allocator(), catalog),
            .failure => try std.testing.expectEqual(@as(?std.http.Status, .unauthorized), result.failure.http_status),
        }
        try std.testing.expectEqual(status == 200, result == .catalog);
        try scan.expectWiped();
    }
}
