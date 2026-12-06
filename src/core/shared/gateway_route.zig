//! Where one gateway request goes. A credential's route is resolved once,
//! when the credential loads, and every snapshot of it carries the route by
//! value, so queued work keeps the destination it was captured with. The
//! adapters that send ask `url` for the URL they connect to.

const std = @import("std");

pub const max_url_bytes = 128;

/// The chat path under a gateway base, as the public chat URL uses it.
pub const chat_path = "/v4/ai/language-model";

/// A URL held by value, so a route never borrows memory from whoever built it.
pub const Url = struct {
    len: u8 = 0,
    bytes: [max_url_bytes]u8 = @splat(0),

    pub fn init(text: []const u8) error{GatewayUrlTooLong}!Url {
        if (text.len > max_url_bytes) return error.GatewayUrlTooLong;
        var result: Url = .{ .len = @intCast(text.len) };
        @memcpy(result.bytes[0..text.len], text);
        return result;
    }

    /// Copies the URL into `buf` and returns that slice, which the caller
    /// owns for as long as `buf` lives.
    pub fn copyTo(self: *const Url, buf: *[max_url_bytes]u8) []const u8 {
        @memcpy(buf[0..self.len], self.bytes[0..self.len]);
        return buf[0..self.len];
    }
};

pub const Endpoint = struct { base: Url, chat: Url };

pub const GatewayRoute = union(enum) {
    /// Today's destination rules: the public gateway, or a loopback override
    /// from the environment. Every credential source but the gateway endpoint.
    public,
    /// A gateway on this machine, already resolved against the overrides.
    endpoint: Endpoint,
    /// The gateway endpoint is selected and has no usable address. Send nothing.
    unavailable,
};

pub const Overrides = struct {
    /// `FX_GATEWAY_BASE_URL`, when it is loopback http.
    base_url: ?[]const u8 = null,
    /// `FX_GATEWAY_CHAT_URL`, when it is loopback http.
    chat_url: ?[]const u8 = null,
};

/// Pure. A base override replaces the saved origin for every request, chat
/// included; a chat override replaces chat alone. Trailing slashes on a base
/// are dropped.
pub fn resolve(saved_origin: []const u8, overrides: Overrides) error{GatewayUrlTooLong}!Endpoint {
    const base_text = std.mem.trimEnd(u8, overrides.base_url orelse saved_origin, "/");
    const base = try Url.init(base_text);
    const chat = if (overrides.chat_url) |chat_url| try Url.init(chat_url) else chat: {
        if (base_text.len + chat_path.len > max_url_bytes) return error.GatewayUrlTooLong;
        var joined: Url = .{ .len = @intCast(base_text.len + chat_path.len) };
        @memcpy(joined.bytes[0..base_text.len], base_text);
        @memcpy(joined.bytes[base_text.len..][0..chat_path.len], chat_path);
        break :chat joined;
    };
    return .{ .base = base, .chat = chat };
}

/// Two routes name the same destination: the same tag, and for an endpoint
/// the same base and chat URLs.
pub fn eql(a: GatewayRoute, b: GatewayRoute) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    const a_endpoint = switch (a) {
        .endpoint => |endpoint| endpoint,
        .public, .unavailable => return true,
    };
    const b_endpoint = b.endpoint;
    return std.mem.eql(u8, a_endpoint.base.bytes[0..a_endpoint.base.len], b_endpoint.base.bytes[0..b_endpoint.base.len]) and
        std.mem.eql(u8, a_endpoint.chat.bytes[0..a_endpoint.chat.len], b_endpoint.chat.bytes[0..b_endpoint.chat.len]);
}

/// The last check before a request is sent: the source is the gateway
/// endpoint exactly when the route is not `.public`. A request whose source
/// and route disagree goes nowhere.
pub fn agreed(route: GatewayRoute, endpoint_source: bool) GatewayRoute {
    return if (endpoint_source == (route != .public)) route else .unavailable;
}

pub const Which = enum { base, chat };

/// The URL one request uses. `.public` returns `today`, which the caller
/// owns. `.endpoint` copies into `buf` and returns that slice. `.unavailable`
/// is an error. Never a slice of `route`.
pub fn url(
    route: *const GatewayRoute,
    which: Which,
    today: []const u8,
    buf: *[max_url_bytes]u8,
) error{GatewayRouteUnavailable}![]const u8 {
    return switch (route.*) {
        .public => today,
        .endpoint => |*endpoint| switch (which) {
            .base => endpoint.base.copyTo(buf),
            .chat => endpoint.chat.copyTo(buf),
        },
        .unavailable => error.GatewayRouteUnavailable,
    };
}

fn expectEndpoint(endpoint: Endpoint, base: []const u8, chat: []const u8) !void {
    var buf: [max_url_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(base, endpoint.base.copyTo(&buf));
    try std.testing.expectEqualStrings(chat, endpoint.chat.copyTo(&buf));
}

test "resolve applies the base and chat overrides once" {
    const saved = "http://127.0.0.1:8787";
    const base_override = "http://localhost:9001/";
    const chat_override = "http://127.0.0.1:9002/chat";
    try expectEndpoint(try resolve(saved, .{}), saved, saved ++ chat_path);
    try expectEndpoint(
        try resolve(saved, .{ .base_url = base_override }),
        "http://localhost:9001",
        "http://localhost:9001" ++ chat_path,
    );
    try expectEndpoint(try resolve(saved, .{ .chat_url = chat_override }), saved, chat_override);
    try expectEndpoint(
        try resolve(saved, .{ .base_url = base_override, .chat_url = chat_override }),
        "http://localhost:9001",
        chat_override,
    );
    try expectEndpoint(try resolve(saved ++ "/", .{}), saved, saved ++ chat_path);
}

test "resolve refuses a URL longer than the route can hold" {
    const prefix = "http://127.0.0.1:1/";
    var long: [max_url_bytes + 1]u8 = @splat('a');
    @memcpy(long[0..prefix.len], prefix);
    const too_long: []const u8 = &long;
    try std.testing.expectError(error.GatewayUrlTooLong, resolve("http://127.0.0.1:1", .{ .base_url = too_long }));
    try std.testing.expectError(error.GatewayUrlTooLong, resolve("http://127.0.0.1:1", .{ .chat_url = too_long }));
    // A base that fits alone but not with the chat path also fails.
    const base_at_limit = too_long[0..max_url_bytes];
    try std.testing.expectError(error.GatewayUrlTooLong, resolve(base_at_limit, .{}));
    _ = try resolve(base_at_limit, .{ .chat_url = "http://127.0.0.1:2" });
}

test "url answers every route for both destinations" {
    const today = "https://example.invalid/today";
    var buf: [max_url_bytes]u8 = undefined;

    const public: GatewayRoute = .public;
    try std.testing.expectEqual(@intFromPtr(today.ptr), @intFromPtr((try url(&public, .base, today, &buf)).ptr));
    try std.testing.expectEqual(@intFromPtr(today.ptr), @intFromPtr((try url(&public, .chat, today, &buf)).ptr));

    const unavailable: GatewayRoute = .unavailable;
    try std.testing.expectError(error.GatewayRouteUnavailable, url(&unavailable, .base, today, &buf));
    try std.testing.expectError(error.GatewayRouteUnavailable, url(&unavailable, .chat, today, &buf));

    const endpoint: GatewayRoute = .{ .endpoint = try resolve("http://127.0.0.1:8787", .{}) };
    const base = try url(&endpoint, .base, today, &buf);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", base);
    try std.testing.expect(@intFromPtr(base.ptr) >= @intFromPtr(&buf) and
        @intFromPtr(base.ptr) + base.len <= @intFromPtr(&buf) + buf.len);
    const chat = try url(&endpoint, .chat, today, &buf);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787" ++ chat_path, chat);
    try std.testing.expect(@intFromPtr(chat.ptr) >= @intFromPtr(&buf) and
        @intFromPtr(chat.ptr) + chat.len <= @intFromPtr(&buf) + buf.len);
}

test "a source and a route that disagree send nothing" {
    const endpoint: GatewayRoute = .{ .endpoint = try resolve("http://127.0.0.1:8787", .{}) };
    try std.testing.expect(agreed(.public, false) == .public);
    try std.testing.expect(agreed(endpoint, true) == .endpoint);
    try std.testing.expect(agreed(.unavailable, true) == .unavailable);
    try std.testing.expect(agreed(endpoint, false) == .unavailable);
    try std.testing.expect(agreed(.public, true) == .unavailable);
    try std.testing.expect(agreed(.unavailable, false) == .unavailable);
}

test "routes are equal only at the same destination" {
    const a: GatewayRoute = .{ .endpoint = try resolve("http://127.0.0.1:8787", .{}) };
    const b: GatewayRoute = .{ .endpoint = try resolve("http://127.0.0.1:8787/", .{}) };
    const c: GatewayRoute = .{ .endpoint = try resolve("http://127.0.0.1:8788", .{}) };
    try std.testing.expect(eql(a, b));
    try std.testing.expect(!eql(a, c));
    try std.testing.expect(!eql(a, .public));
    try std.testing.expect(eql(.public, .public));
    try std.testing.expect(!eql(.public, .unavailable));
}
