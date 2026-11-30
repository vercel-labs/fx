const std = @import("std");
const client = @import("../../gateway/client.zig");
const json_depth = @import("../../core/shared/json_depth.zig");

pub const Kind = enum { language, evaluation, other };
const models_path = "/v1/models";

fn catalogUrl(endpoint: []const u8, out: []u8) ?[]const u8 {
    const uri = std.Uri.parse(endpoint) catch return null;
    if (uri.query != null or uri.fragment != null or uri.user != null or uri.password != null) return null;
    for ([_][]const u8{ "/v4/ai/language-model", "/v4/ai/evaluation-model" }) |suffix| {
        if (!std.mem.endsWith(u8, endpoint, suffix)) continue;
        const origin = endpoint[0 .. endpoint.len - suffix.len];
        if (!client.isTrustedGenerationOrigin(origin)) return null;
        const parsed = std.Uri.parse(origin) catch return null;
        if (!parsed.path.isEmpty()) return null;
        return std.mem.print(out, "{s}{s}", .{ origin, models_path }) catch null;
    }
    return null;
}

pub fn lookup(alloc: std.mem.Allocator, endpoint: []const u8, model: []const u8, cancel: *std.atomic.Value(bool), deadline: std.Io.Clock.Timestamp) !?Kind {
    var buf: [4096]u8 = undefined;
    const url = catalogUrl(endpoint, &buf) orelse return error.UntrustedCatalogOrigin;
    const response = try client.fetchPublicReviewCatalog(alloc, url, cancel, deadline);
    switch (response) {
        .http_status => return error.CatalogUnavailable,
        .success => |body| {
            defer alloc.free(body);
            return parseKind(alloc, body, model);
        },
    }
}

fn parseKind(alloc: std.mem.Allocator, body: []const u8, model: []const u8) !?Kind {
    if (json_depth.exceeds(body)) return error.MalformedCatalog;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedCatalog;
    const rows = parsed.value.object.get("data") orelse return error.MalformedCatalog;
    if (rows != .array) return error.MalformedCatalog;
    var found: ?Kind = null;
    for (rows.array.items) |row| {
        if (row != .object) return error.MalformedCatalog;
        const id = row.object.get("id") orelse return error.MalformedCatalog;
        if (id != .string) return error.MalformedCatalog;
        if (!std.mem.eql(u8, id.string, model)) continue;
        if (found != null) return error.MalformedCatalog;
        const kind = row.object.get("type") orelse return error.MalformedCatalog;
        if (kind != .string) return error.MalformedCatalog;
        found = std.meta.stringToEnum(Kind, kind.string) orelse .other;
    }
    return found;
}

test "review catalog matches only a unique exact ID and declared model type" {
    const body = "{\"data\":[{\"id\":\"future/judge\",\"type\":\"evaluation\"},{\"id\":\"future/faux-decisions\",\"type\":\"language\"},{\"id\":\"future/image\",\"type\":\"image\"}]}";
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(Kind.evaluation, (try parseKind(alloc, body, "future/judge")).?);
    try std.testing.expectEqual(Kind.language, (try parseKind(alloc, body, "future/faux-decisions")).?);
    try std.testing.expectEqual(Kind.other, (try parseKind(alloc, body, "future/image")).?);
    try std.testing.expectEqual(null, try parseKind(alloc, body, "other/unknown-decisions"));
    for ([_][]const u8{ "{}", "{\"data\":[{\"id\":\"x\"}]}", "{\"data\":[{\"id\":\"x\",\"type\":false}]}", "{\"data\":[{\"id\":\"x\",\"type\":\"language\"},{\"id\":\"x\",\"type\":\"evaluation\"}]}" }) |bad| try std.testing.expectError(error.MalformedCatalog, parseKind(alloc, bad, "x"));
}

fn fuzzCatalog(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const body = buf[0..smith.slice(&buf)];
    const result = parseKind(std.testing.allocator, body, "future/judge") catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    const padded = try std.testing.allocator.print(" {s}\n", .{body});
    defer std.testing.allocator.free(padded);
    try std.testing.expectEqual(result, try parseKind(std.testing.allocator, padded, "future/judge"));
}

test "review catalog parses fuzzed model metadata without inferring a type" {
    try std.testing.fuzz({}, fuzzCatalog, .{
        .corpus = &(@import("fuzz_seed").slices(.{ "{}", "{\"data\":[{\"id\":\"future/judge\",\"type\":\"evaluation\"}]}" }) ++ @import("fuzz_corpus").review_model_catalog.*),
    });
}

test "review catalog stays on the selected Gateway origin" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/v1/models", catalogUrl("https://ai-gateway.vercel.sh/v4/ai/language-model", &buf).?);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000/v1/models", catalogUrl("http://127.0.0.1:9000/v4/ai/evaluation-model", &buf).?);
    for ([_][]const u8{ "https://example.org/v4/ai/evaluation-model", "https://ai-gateway.vercel.sh.example.org/v4/ai/language-model", "http://user@localhost:9000/v4/ai/language-model", "http://localhost:9000/custom/v4/ai/language-model", "http://localhost:9000/?path=/v4/ai/evaluation-model" }) |url| try std.testing.expectEqual(null, catalogUrl(url, &buf));
}
