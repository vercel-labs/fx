const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");

const configured_provider = @import("configured_provider.zig");
const durable_model = @import("../shared/durable_model.zig");

/// The most bytes `routeKey` makes for a model id fx keeps
/// (`durable_model.max_bytes`).
pub const max_route_key_bytes = configured_provider.max_id_bytes + 1 + durable_model.max_bytes;

/// One provider and model fx sends to, as a key: the provider's label, a
/// zero byte, and the model. Two providers that name the same model get two
/// keys. Allocated in `alloc`, which owns the result.
pub fn routeKey(alloc: std.mem.Allocator, provider: ProviderId, model: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.mem.concat(alloc, u8, &.{ provider.label(), "\x00", model });
}

/// Whether `route` is the key `routeKey` makes for the provider labeled
/// `provider_label` and `model`, as a saved model call names them.
pub fn routeKeyMatches(route: []const u8, provider_label: []const u8, model: []const u8) bool {
    return route.len == provider_label.len + 1 + model.len and
        std.mem.startsWith(u8, route, provider_label) and
        route[provider_label.len] == 0 and
        std.mem.endsWith(u8, route, model);
}

test "a route key matches only its own provider and model" {
    const alloc = std.testing.allocator;
    const route = try routeKey(alloc, .gateway, "openai/gpt-5.5");
    defer alloc.free(route);
    try std.testing.expect(routeKeyMatches(route, "gateway", "openai/gpt-5.5"));
    try std.testing.expect(!routeKeyMatches(route, "codex", "openai/gpt-5.5"));
    try std.testing.expect(!routeKeyMatches(route, "gateway", "openai/gpt-5"));
    try std.testing.expect(!routeKeyMatches(route, "gate", "way\x00openai/gpt-5.5"));
    try std.testing.expect(!routeKeyMatches("", "", ""));
}

test "a route key tells providers that name the same model apart" {
    const alloc = std.testing.allocator;
    const gateway = try routeKey(alloc, .gateway, "openai/gpt-5.5");
    defer alloc.free(gateway);
    const codex = try routeKey(alloc, .codex, "openai/gpt-5.5");
    defer alloc.free(codex);
    const again = try routeKey(alloc, .gateway, "openai/gpt-5.5");
    defer alloc.free(again);
    try std.testing.expect(!std.mem.eql(u8, gateway, codex));
    try std.testing.expectEqualStrings(gateway, again);
    var longest: ProviderId = .{ .configured = .{ .len = configured_provider.max_id_bytes } };
    @memset(&longest.configured.bytes, 'p');
    const model: [durable_model.max_bytes]u8 = @splat('m');
    const widest = try routeKey(alloc, longest, &model);
    defer alloc.free(widest);
    try std.testing.expectEqual(max_route_key_bytes, widest.len);
}

/// What `ProviderId.bind` refuses a provider with.
pub const BindError = error{ UnknownConfiguredProvider, ConfiguredProviderChanged, ConfiguredProviderRemoved };

pub const ProviderId = union(enum) {
    gateway,
    codex,
    grok,
    google,
    configured: struct {
        bytes: [configured_provider.max_id_bytes]u8 = @splat(0),
        len: u8,
        binding: ?[32]u8 = null,
    },

    /// Borrows the inline name; built-in names have static storage.
    pub fn label(self: *const ProviderId) []const u8 {
        return switch (self.*) {
            .gateway => "gateway",
            .codex => "codex",
            .grok => "grok",
            .google => "google",
            .configured => |*value| value.bytes[0..value.len],
        };
    }

    pub fn jsonParse(alloc: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ProviderId {
        const value = try std.json.innerParse(std.json.Value, alloc, source, options);
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, value: std.json.Value, _: std.json.ParseOptions) !ProviderId {
        return parse_saved(value) catch return error.UnexpectedToken;
    }

    pub fn jsonStringify(self: ProviderId, writer: anytype) !void {
        if (self == .configured) {
            const binding = self.configured.binding orelse return error.WriteFailed;
            const encoded = std.fmt.bytesToHex(binding, .lower);
            try writer.write(.{ .name = self.label(), .binding = encoded[0..] });
        } else try writer.write(self.label());
    }

    pub fn eql(self: ProviderId, other: ProviderId) bool {
        if (std.meta.activeTag(self) != std.meta.activeTag(other)) return false;
        if (self != .configured) return true;
        return std.mem.eql(
            u8,
            self.configured.bytes[0..self.configured.len],
            other.configured.bytes[0..other.configured.len],
        );
    }

    /// A name from a flag or settings that has no definition is unknown; a
    /// saved session's bound name whose definition is gone was removed.
    pub fn bind(self: ProviderId, registry: configured_provider.Registry) BindError!ProviderId {
        if (self != .configured) return self;
        const definition = registry.get(self.label()) orelse
            return if (self.configured.binding != null) error.ConfiguredProviderRemoved else error.UnknownConfiguredProvider;
        const binding = definition.binding_identity();
        if (self.configured.binding) |expected| {
            if (!std.mem.eql(u8, &binding, &expected)) return error.ConfiguredProviderChanged;
        }
        var bound = self;
        bound.configured.binding = binding;
        return bound;
    }

    pub fn same_authority(self: ProviderId, other: ProviderId) bool {
        if (!self.eql(other)) return false;
        if (self != .configured) return true;
        const first = self.configured.binding orelse return false;
        const second = other.configured.binding orelse return false;
        return std.mem.eql(u8, &first, &second);
    }
};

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

pub const ProviderSelection = struct {
    provider: ProviderId,
    model: []const u8,
};

/// Whether fx has a model of its own for `provider` when nothing names one:
/// AI Gateway's default and Google's. Codex, Grok, and custom connections
/// need a model from the settings, a flag, or `FX_MODEL`.
pub fn hasDefaultModel(provider: ProviderId) bool {
    return switch (provider) {
        .gateway, .google => true,
        .codex, .grok, .configured => false,
    };
}

/// The model of a selection whose provider has none: no setting names one
/// and fx has none of its own (`hasDefaultModel`). A session saves it as its
/// model (`session_codec.no_model`), and a run takes a real model for the
/// provider in its place (`config_runtime.settingsModelFor`). It is a valid
/// model id that no provider serves: spaces and parentheses keep it apart
/// from every real one.
pub const no_model: []const u8 = "(no model selected)";

fn configured_with_name(value: []const u8) ProviderId {
    var result: ProviderId = .{ .configured = .{ .len = @intCast(value.len) } };
    @memcpy(result.configured.bytes[0..value.len], value);
    return result;
}

pub fn parse(value: []const u8) ?ProviderId {
    if (std.ascii.eqlIgnoreCase(value, "gateway")) return .gateway;
    if (std.ascii.eqlIgnoreCase(value, "codex")) return .codex;
    if (std.ascii.eqlIgnoreCase(value, "grok")) return .grok;
    if (std.ascii.eqlIgnoreCase(value, "google")) return .google;
    configured_provider.validate_id(value) catch return null;
    return configured_with_name(value);
}

pub fn parse_saved(value: std.json.Value) error{InvalidProviderBinding}!ProviderId {
    if (value == .string) {
        const provider = parse(value.string) orelse return error.InvalidProviderBinding;
        if (provider == .configured) return error.InvalidProviderBinding;
        return provider;
    }
    if (value != .object or value.object.count() != 2) return error.InvalidProviderBinding;
    const name = value.object.get("name") orelse return error.InvalidProviderBinding;
    const encoded = value.object.get("binding") orelse return error.InvalidProviderBinding;
    if (name != .string or encoded != .string or encoded.string.len != 64) return error.InvalidProviderBinding;
    var provider = if (configured_provider.is_late_reserved_id(name.string)) blk: {
        configured_provider.validate_id(name.string) catch return error.InvalidProviderBinding;
        break :blk configured_with_name(name.string);
    } else blk: {
        const parsed = parse(name.string) orelse return error.InvalidProviderBinding;
        if (parsed != .configured) return error.InvalidProviderBinding;
        break :blk parsed;
    };
    var binding: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&binding, encoded.string) catch return error.InvalidProviderBinding;
    provider.configured.binding = binding;
    return provider;
}

/// True when requests on `provider`'s route carry no credential of fx's
/// because the host adds one at its fetch edge: every route but Gateway, in a
/// host that manages provider routes. ACP's agent and its subagents read it.
pub fn hostManagesRoute(provider: ProviderId, host_manages_provider_routes: bool) bool {
    return host_manages_provider_routes and provider != .gateway;
}

test "a host that manages provider routes manages every route but Gateway" {
    const configured = parse("local").?;
    for ([_]ProviderId{ .codex, .grok, .google, configured }) |provider| {
        try std.testing.expect(hostManagesRoute(provider, true));
        try std.testing.expect(!hostManagesRoute(provider, false));
    }
    try std.testing.expect(!hostManagesRoute(.gateway, true));
    try std.testing.expect(!hostManagesRoute(.gateway, false));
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
    const bound = try unbound.bind(registry);
    try std.testing.expect(!unbound.same_authority(bound));
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try text_utils.writeJsonCompact(bound, &output.writer);
    var decoded = try std.json.parseFromSlice(ProviderId, alloc, output.written(), .{});
    defer decoded.deinit();
    try std.testing.expectEqualStrings("local", decoded.value.label());
    try std.testing.expect(decoded.value.same_authority(bound));
    var changed = bound;
    changed.configured.binding.?[0] ^= 1;
    try std.testing.expectError(error.ConfiguredProviderChanged, changed.bind(registry));
    var empty = try configured_provider.Registry.parse_json(alloc, "{}");
    defer empty.deinit(alloc);
    try std.testing.expectError(error.ConfiguredProviderRemoved, bound.bind(empty));
    try std.testing.expectError(error.UnknownConfiguredProvider, unbound.bind(empty));
    try std.testing.expectError(error.InvalidProviderBinding, parse_saved(.{ .string = "local" }));
    try std.testing.expect(!authorizesCredential(.gateway, .configured));
    try std.testing.expect(!authorizesCredential(bound, .ai_gateway_api_key));

    const hex_binding = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const saved_google_json = "{\"name\":\"google\",\"binding\":\"" ++ hex_binding ++ "\"}";
    var saved_google = try std.json.parseFromSlice(ProviderId, alloc, saved_google_json, .{});
    defer saved_google.deinit();
    try std.testing.expect(saved_google.value == .configured);
    try std.testing.expectEqualStrings("google", saved_google.value.label());
    try std.testing.expectError(error.ConfiguredProviderRemoved, saved_google.value.bind(empty));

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

test "provider parsing recognizes builtins and validated configured names" {
    try std.testing.expectEqual(ProviderId.gateway, parse("gateway").?);
    try std.testing.expectEqual(ProviderId.codex, parse("CODEX").?);
    try std.testing.expectEqual(ProviderId.grok, parse("GROK").?);
    try std.testing.expectEqual(ProviderId.google, parse("google").?);
    try std.testing.expectEqual(ProviderId.google, parse("GOOGLE").?);
    try std.testing.expectEqualStrings("google", ProviderId.label(&.google));
    try std.testing.expect(parse("openai-codex").? == .configured);
    try std.testing.expect(parse("bad/name") == null);
    try std.testing.expect(parse("") == null);
}
