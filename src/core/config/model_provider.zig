const std = @import("std");
const types = @import("../shared/types.zig");

const configured_provider = @import("configured_provider.zig");
const provider_id = @import("../shared/provider_id.zig");

pub const ProviderId = provider_id.ProviderId;
pub const ProviderSelection = provider_id.ProviderSelection;
pub const parse = provider_id.parse;
pub const parse_saved = provider_id.parse_saved;

/// Name-only key for provider-keyed stores whose lookups never inspect
/// binding identity. Narrower than ProviderId so bounded maps copy less.
pub const NameKey = struct {
    bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn fromProvider(provider: ProviderId) NameKey {
        var key: NameKey = .{};
        const name = provider.label();
        key.len = @intCast(name.len);
        @memcpy(key.bytes[0..name.len], name);
        return key;
    }

    pub fn label(self: *const NameKey) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eqlName(self: *const NameKey, name: []const u8) bool {
        return self.len == name.len and std.mem.eql(u8, self.bytes[0..self.len], name);
    }

    pub fn eqlProvider(self: *const NameKey, provider: ProviderId) bool {
        return self.eqlName(provider.label());
    }
};

/// A name from a flag or settings that has no definition is unknown; a
/// saved session's bound name whose definition is gone was removed.
pub fn bind(provider: ProviderId, registry: configured_provider.Registry) error{ UnknownConfiguredProvider, ConfiguredProviderChanged, ConfiguredProviderRemoved }!ProviderId {
    if (provider != .configured) return provider;
    const definition = registry.get(provider.label()) orelse
        return if (provider.configured.binding != null) error.ConfiguredProviderRemoved else error.UnknownConfiguredProvider;
    const binding = definition.binding_identity();
    if (provider.configured.binding) |expected| {
        if (!std.mem.eql(u8, &binding, &expected)) return error.ConfiguredProviderChanged;
    }
    var bound = provider;
    bound.configured.binding = binding;
    return bound;
}

pub fn authorizesCredential(provider: ProviderId, source: ?types.CredentialSource) bool {
    const selected = source orelse return false;
    if (selected == .host_managed) return true;
    return switch (provider) {
        .gateway => selected != .chatgpt_subscription and selected != .grok_subscription and selected != .gemini_api_key and selected != .google_subscription and selected != .configured,
        .configured => selected == .configured,
        .codex => selected == .chatgpt_subscription,
        .grok => selected == .grok_subscription,
        .google => selected == .gemini_api_key or selected == .google_subscription,
    };
}

test "explicit providers authorize only their own credential origins" {
    try std.testing.expect(authorizesCredential(.gateway, .ai_gateway_api_key));
    try std.testing.expect(authorizesCredential(.gateway, .fx_login));
    try std.testing.expect(!authorizesCredential(.gateway, .chatgpt_subscription));
    try std.testing.expect(authorizesCredential(.codex, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.codex, .ai_gateway_api_key));
    try std.testing.expect(!authorizesCredential(.codex, null));
    try std.testing.expect(authorizesCredential(.grok, .grok_subscription));
    try std.testing.expect(!authorizesCredential(.grok, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.gateway, .grok_subscription));
    try std.testing.expect(authorizesCredential(.google, .gemini_api_key));
    try std.testing.expect(authorizesCredential(.google, .google_subscription));
    try std.testing.expect(!authorizesCredential(.google, .ai_gateway_api_key));
    try std.testing.expect(!authorizesCredential(.google, .fx_login));
    try std.testing.expect(!authorizesCredential(.google, .chatgpt_subscription));
    try std.testing.expect(!authorizesCredential(.google, .grok_subscription));
    try std.testing.expect(!authorizesCredential(.google, null));
    try std.testing.expect(!authorizesCredential(.gateway, .gemini_api_key));
    try std.testing.expect(!authorizesCredential(.gateway, .google_subscription));
}

test "configured provider identity serializes its binding and rejects rebinding" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc, "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}}");
    defer registry.deinit(alloc);
    const unbound = parse("local").?;
    const bound = try bind(unbound, registry);
    try std.testing.expect(!unbound.same_authority(bound));
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try std.json.Stringify.value(bound, .{}, &output.writer);
    var decoded = try std.json.parseFromSlice(ProviderId, alloc, output.written(), .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings("local", decoded.value.label());
    try std.testing.expect(decoded.value.same_authority(bound));
    var changed = bound;
    changed.configured.binding.?[0] ^= 1;
    try std.testing.expectError(error.ConfiguredProviderChanged, bind(changed, registry));
    var empty = try configured_provider.Registry.parse_json(alloc, "{}");
    defer empty.deinit(alloc);
    try std.testing.expectError(error.ConfiguredProviderRemoved, bind(bound, empty));
    try std.testing.expectError(error.UnknownConfiguredProvider, bind(unbound, empty));
    try std.testing.expectError(error.InvalidProviderBinding, parse_saved(.{ .string = "local" }));
    try std.testing.expect(!authorizesCredential(.gateway, .configured));
    try std.testing.expect(!authorizesCredential(bound, .ai_gateway_api_key));

    const hex_binding = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const saved_google_json = "{\"name\":\"google\",\"binding\":\"" ++ hex_binding ++ "\"}";
    var saved_google = try std.json.parseFromSlice(ProviderId, alloc, saved_google_json, .{});
    defer saved_google.deinit();
    try std.testing.expect(saved_google.value == .configured);
    try std.testing.expectEqualStrings("google", saved_google.value.label());
    try std.testing.expectError(error.ConfiguredProviderRemoved, bind(saved_google.value, empty));

    const saved_google_str = try parse_saved(.{ .string = "google" });
    try std.testing.expectEqual(ProviderId.google, saved_google_str);

    const saved_grok_json = "{\"name\":\"grok\",\"binding\":\"" ++ hex_binding ++ "\"}";
    var grok_value = try std.json.parseFromSlice(std.json.Value, alloc, saved_grok_json, .{});
    defer grok_value.deinit();
    try std.testing.expectError(error.InvalidProviderBinding, parse_saved(grok_value.value));
}

test "provider equality compares tags before names and name keys stay name-only" {
    const gateway = parse("gateway").?;
    const codex = parse("codex").?;
    try std.testing.expect(gateway.eql(parse("gateway").?));
    try std.testing.expect(!gateway.eql(codex));
    try std.testing.expect(!gateway.eql(parse("local").?));
    const local = parse("local").?;
    try std.testing.expect(local.eql(parse("local").?));
    try std.testing.expect(!local.eql(parse("remote").?));
    const key = NameKey.fromProvider(local);
    try std.testing.expectEqualStrings("local", key.label());
    try std.testing.expect(key.eqlName("local"));
    try std.testing.expect(!key.eqlName("remote"));
    try std.testing.expect(key.eqlProvider(local));
    try std.testing.expect(!key.eqlProvider(parse("remote").?));
    const builtin_key = NameKey.fromProvider(gateway);
    try std.testing.expect(builtin_key.eqlName("gateway"));
    try std.testing.expect(builtin_key.eqlProvider(gateway));
}
