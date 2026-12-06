const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const host_stream = @import("host_stream_provider.zig");
const builtin_gateway = @import("../builtins/gateway.zig");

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
    if (input.cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    }
    // This build has no gateway endpoint, and a saved selection of one never
    // turns into an anonymous request to the public catalog.
    if (input.access.credentialSource() == .gateway_endpoint) {
        return .{ .failure = .{ .category = .authentication } };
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
        try fmt_rt.allocPrint(alloc, "Bearer {s}", .{credential})
    else
        null;
    defer if (authorization) |value| alloc.free(value);
    if (authorization) |value| {
        try headers.append(alloc, .{ .name = "authorization", .value = value });
    }
    if (builtin_gateway.modelCatalogHeaderTeam(input.access)) |team| {
        try headers.append(alloc, .{ .name = "x-vercel-ai-gateway-team", .value = team });
    }

    var headers_json: std.Io.Writer.Allocating = .init(alloc);
    defer headers_json.deinit();
    text_utils.writeJsonCompact(headers.items, &headers_json.writer) catch return error.OutOfMemory;

    const response_cap = 4 * 1024 * 1024;
    const response = try alloc.alloc(u8, response_cap);
    defer alloc.free(response);
    var status: u16 = 0;
    const method = "GET";
    const response_len = fx_http_request(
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
