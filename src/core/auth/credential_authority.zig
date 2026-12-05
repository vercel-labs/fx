const std = @import("std");
const types = @import("../shared/types.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Identity = struct {
    bytes: [Sha256.digest_length]u8,

    pub fn eql(self: Identity, other: Identity) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

/// Derives a persistable, non-secret identity. Gateway sources use the selected
/// credential slot; provider subscriptions require a stable account ID. Only
/// the gateway endpoint is bound to an address: its identity is the chat URL
/// its requests connect to, and it has none without an endpoint route.
pub fn derive(
    source: types.CredentialSource,
    account_id: ?[]const u8,
    route: types.GatewayRoute,
) ?Identity {
    var hash = Sha256.init(.{});
    hash.update("fx-credential-authority-v1\x00");
    hash.update(@tagName(source));
    switch (source) {
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .fx_login,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => hash.update("\x00slot\x00"),
        .gateway_endpoint => {
            const endpoint = switch (route) {
                .endpoint => |endpoint| endpoint,
                .public, .unavailable => return null,
            };
            var chat_buf: [types.gateway_route.max_url_bytes]u8 = undefined;
            hash.update("\x00endpoint\x00");
            hash.update(endpoint.chat.copyTo(&chat_buf));
        },
        .chatgpt_subscription,
        .grok_subscription,
        .google_subscription,
        => {
            const account = account_id orelse return null;
            if (account.len == 0) return null;
            hash.update("\x00account\x00");
            hash.update(account);
        },
    }
    var bytes: [Sha256.digest_length]u8 = undefined;
    hash.final(&bytes);
    return .{ .bytes = bytes };
}

test "credential authority uses account identity for provider subscriptions" {
    const first = derive(.chatgpt_subscription, "acct_1", .public).?;
    const refreshed = derive(.chatgpt_subscription, "acct_1", .public).?;
    const other = derive(.chatgpt_subscription, "acct_2", .public).?;
    try std.testing.expect(first.eql(refreshed));
    try std.testing.expect(!first.eql(other));
    try std.testing.expect(derive(.chatgpt_subscription, null, .public) == null);
    try std.testing.expect(derive(.grok_subscription, "", .public) == null);
    const google_sub_1 = derive(.google_subscription, "1076915035", .public).?;
    const google_sub_2 = derive(.google_subscription, "1076915036", .public).?;
    try std.testing.expect(!google_sub_1.eql(google_sub_2));
    try std.testing.expect(derive(.google_subscription, null, .public) == null);
    try std.testing.expect(derive(.google_subscription, "", .public) == null);
    try std.testing.expect(@sizeOf(Identity) == 32);
    _ = types.CredentialSource;
}

test "credential authority uses non-secret Gateway credential slots" {
    const api_key = derive(.ai_gateway_api_key, null, .public).?;
    const same_slot = derive(.ai_gateway_api_key, "ignored-account", .public).?;
    const stored_key = derive(.stored_key, null, .public).?;
    const gemini_key = derive(.gemini_api_key, null, .public).?;
    const gemini_same_slot = derive(.gemini_api_key, "ignored-account", .public).?;
    try std.testing.expect(api_key.eql(same_slot));
    try std.testing.expect(!api_key.eql(stored_key));
    try std.testing.expect(gemini_key.eql(gemini_same_slot));
    try std.testing.expect(!gemini_key.eql(api_key));
    try std.testing.expect(!gemini_key.eql(stored_key));
    try std.testing.expect(derive(.vercel_oidc_token, null, .public) != null);
    try std.testing.expect(derive(.fx_login, null, .public) != null);
    try std.testing.expect(derive(.host_managed, null, .public) != null);
}

test "a gateway endpoint identity is its chat URL" {
    const at = struct {
        fn route(origin: []const u8, overrides: types.gateway_route.Overrides) !types.GatewayRoute {
            return .{ .endpoint = try types.gateway_route.resolve(origin, overrides) };
        }
    };
    const a = derive(.gateway_endpoint, null, try at.route("http://127.0.0.1:8787", .{})).?;
    try std.testing.expect(a.eql(derive(.gateway_endpoint, "ignored", try at.route("http://127.0.0.1:8787/", .{})).?));
    try std.testing.expect(!a.eql(derive(.gateway_endpoint, null, try at.route("http://127.0.0.1:8788", .{})).?));
    // The same chat override: the same identity, whatever the saved address.
    const chat = "http://127.0.0.1:9000/chat";
    try std.testing.expect(derive(.gateway_endpoint, null, try at.route("http://127.0.0.1:1", .{ .chat_url = chat })).?.eql(
        derive(.gateway_endpoint, null, try at.route("http://127.0.0.1:2", .{ .chat_url = chat, .base_url = "http://127.0.0.1:3" })).?,
    ));
    try std.testing.expect(derive(.gateway_endpoint, null, .unavailable) == null);
    try std.testing.expect(derive(.gateway_endpoint, null, .public) == null);
    try std.testing.expect(!a.eql(derive(.ai_gateway_api_key, null, try at.route("http://127.0.0.1:8787", .{})).?));
}
