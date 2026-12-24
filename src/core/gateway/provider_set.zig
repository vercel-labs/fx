const std = @import("std");
const stream_provider = @import("../agent/stream_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const gateway_provider = @import("gateway_provider.zig");
const web_search_provider = @import("../tooling/web_search_provider.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const model_catalog = @import("model_catalog.zig");
const http_pool = @import("../shared/http_pool.zig");

const Allocator = std.mem.Allocator;

pub const Bundle = struct {
    pub const AuthStrategy = enum {
        vercel,
        chatgpt,
        grok,
    };
    pub const Capabilities = struct {
        gateway_prompt_caching: bool = false,
        fx_search: bool = false,
        vision_fallback: bool = false,
        /// The model the image fallback asks, borrowed from the provider's
        /// definition. Null: fx's own vision model, which the gateway serves.
        vision_model: ?[]const u8 = null,
        /// Whether a request carries fx's output limit. ChatGPT's Codex
        /// endpoint chooses its own and rejects the parameter.
        sends_output_limit: bool = true,
        /// Whether the provider's model catalog lists every model it accepts.
        /// Only then is a subagent model override checked against the catalog
        /// before the child starts; otherwise the override passes through.
        authoritative_model_catalog: bool = false,
        /// Whether ACP `initialize` defers unreadable or unavailable credential
        /// storage to `authMethods` instead of aborting with `-32600`.
        defers_initialize_storage_failure: bool = true,
    };

    capabilities: Capabilities = .{},
    presentation: ?*const provider_catalog.Entry = null,
    auth_strategy: ?AuthStrategy = null,
    /// Fixed low-cost model used for session title generation side calls.
    /// Null disables generated titles for the provider.
    title_model: ?[]const u8 = null,
    fallback_model_capabilities_fn: *const fn ([]const u8) model_capabilities.Capabilities = emptyModelCapabilities,
    agent_stream: ?stream_provider.Provider = null,
    cli_model_catalog: ?gateway_provider.CliModelCatalogProvider = null,
    model_catalog: ?model_catalog.Provider = null,
    permission_reviewer: ?auto_classifier.Provider = null,
    credits: ?gateway_provider.CreditsProvider = null,
    fx_search: ?web_search_provider.Provider = null,

    pub fn agent_stream_or_unavailable(self: Bundle) stream_provider.Provider {
        return self.agent_stream orelse stream_provider.unavailable_provider;
    }

    pub fn fallbackModelCapabilities(self: Bundle, model: []const u8) model_capabilities.Capabilities {
        return self.fallback_model_capabilities_fn(model);
    }
};

fn emptyModelCapabilities(_: []const u8) model_capabilities.Capabilities {
    return .{};
}

pub const Set = struct {
    gateway: Bundle,
    codex: Bundle,
    grok: Bundle,
    google: Bundle,
    definitions: []const @import("../config/configured_provider.zig").Definition = &.{},
    /// Builds a configured provider's bundle; `configured_context` is passed through.
    configured_fn: ?*const fn (?*anyopaque, *const @import("../config/configured_provider.zig").Definition) Bundle = null,
    configured_context: ?*anyopaque = null,

    pub fn select(self: Set, provider: model_provider.ProviderId) Bundle {
        return switch (provider) {
            // Built-in labels have static storage.
            .gateway => named(self.gateway, provider.label()),
            .codex => named(self.codex, provider.label()),
            .grok => named(self.grok, provider.label()),
            .google => named(self.google, provider.label()),
            .configured => blk: {
                const factory = self.configured_fn orelse break :blk .{};
                const registry = @import("../config/configured_provider.zig").Registry{ .definitions = self.definitions };
                const bound = provider.bind(registry) catch break :blk .{};
                const definition = registry.get(bound.label()).?;
                // The id is borrowed from `definitions`, which outlive the bundle.
                break :blk named(factory(self.configured_context, definition), definition.id);
            },
        };
    }

    /// Sends the gateway's chat stream and permission reviewer through `pools`,
    /// a process-long pair of keep-alive pools (`foreground` for agent streams,
    /// `side_call` for titles and safety reviews). Leaves any existing non-null
    /// reviewer context untouched so test fixtures keep their own context
    /// without `core/` importing `builtins/` (RULES.md R1.1). `pools` must
    /// outlive every request made with this set.
    pub fn useGatewayHttpPools(self: *Set, pools: *http_pool.PoolPair) void {
        if (self.gateway.agent_stream) |*stream| stream.context = pools;
        if (self.gateway.permission_reviewer) |*reviewer| {
            if (reviewer.context == null) reviewer.context = &pools.side_call;
        }
    }
};

fn named(bundle: Bundle, trace_name: []const u8) Bundle {
    var out = bundle;
    if (out.agent_stream) |*stream| stream.trace_name = trace_name;
    return out;
}

pub fn gateway_only(gateway: Bundle) Set {
    return .{
        .gateway = gateway,
        .codex = .{},
        .grok = .{},
        .google = .{},
    };
}

test "provider set selects each provider's complete route" {
    var gateway_tag: u8 = 0;
    var codex_tag: u8 = 0;
    var grok_tag: u8 = 0;
    var google_tag: u8 = 0;

    const Fake = struct {
        fn cli_catalog(
            _: ?*anyopaque,
            _: Allocator,
            _: gateway_provider.CliModelCatalogInput,
        ) gateway_provider.CliModelCatalogResult {
            return .{ .failure = .{
                .access = .init(.{ .public_only = .no_credential }),
                .anonymous_fallback_used = false,
                .failure = .{ .category = .runtime },
            } };
        }

        fn model_catalog_fetch(
            _: ?*anyopaque,
            _: Allocator,
            _: model_catalog.FetchInput,
        ) Allocator.Error!model_catalog.ProviderResult {
            return .{ .catalog = .empty };
        }

        fn review(
            _: ?*anyopaque,
            _: Allocator,
            _: auto_classifier.ProviderInput,
            _: auto_classifier.ReviewRequest,
        ) anyerror!auto_classifier.ParseOutcome {
            return .{ .invalid = .provider_failed };
        }
    };

    const gateway = Bundle{
        .capabilities = .{ .fx_search = true, .vision_fallback = true },
        .presentation = provider_catalog.find(.gateway),
        .auth_strategy = .vercel,
        .agent_stream = stream_provider.Provider{
            .context = &gateway_tag,
            .stream_fn = stream_provider.unavailable_provider.stream_fn,
        },
        .cli_model_catalog = .{ .context = &gateway_tag, .fetch_fn = Fake.cli_catalog },
        .model_catalog = .{ .context = &gateway_tag, .fetch_fn = Fake.model_catalog_fetch },
        .permission_reviewer = .{ .context = &gateway_tag, .review_fn = Fake.review },
    };
    const codex = Bundle{
        .agent_stream = stream_provider.Provider{
            .context = &codex_tag,
            .stream_fn = stream_provider.unavailable_provider.stream_fn,
        },
        .cli_model_catalog = .{ .context = &codex_tag, .fetch_fn = Fake.cli_catalog },
        .model_catalog = .{ .context = &codex_tag, .fetch_fn = Fake.model_catalog_fetch },
        .permission_reviewer = .{ .context = &codex_tag, .review_fn = Fake.review },
    };
    const grok = Bundle{
        .agent_stream = stream_provider.Provider{
            .context = &grok_tag,
            .stream_fn = stream_provider.unavailable_provider.stream_fn,
        },
        .cli_model_catalog = .{ .context = &grok_tag, .fetch_fn = Fake.cli_catalog },
        .model_catalog = .{ .context = &grok_tag, .fetch_fn = Fake.model_catalog_fetch },
        .permission_reviewer = .{ .context = &grok_tag, .review_fn = Fake.review },
    };
    const google = Bundle{
        .presentation = provider_catalog.find(.google),
        .agent_stream = stream_provider.Provider{
            .context = &google_tag,
            .stream_fn = stream_provider.unavailable_provider.stream_fn,
        },
        .cli_model_catalog = .{ .context = &google_tag, .fetch_fn = Fake.cli_catalog },
        .model_catalog = .{ .context = &google_tag, .fetch_fn = Fake.model_catalog_fetch },
        .permission_reviewer = .{ .context = &google_tag, .review_fn = Fake.review },
    };
    var providers = Set{ .gateway = gateway, .codex = codex, .grok = grok, .google = google };

    try std.testing.expect(providers.select(.gateway).agent_stream.?.context.? == @as(*anyopaque, @ptrCast(&gateway_tag)));
    try std.testing.expect(providers.select(.gateway).capabilities.fx_search);
    try std.testing.expect(providers.select(.gateway).capabilities.vision_fallback);
    try std.testing.expectEqualStrings("vercel", providers.select(.gateway).presentation.?.slug);
    try std.testing.expectEqual(Bundle.AuthStrategy.vercel, providers.select(.gateway).auth_strategy.?);
    try std.testing.expect(!providers.select(.codex).capabilities.fx_search);
    try std.testing.expect((Bundle.Capabilities{}).defers_initialize_storage_failure);
    try std.testing.expect(providers.select(.gateway).capabilities.defers_initialize_storage_failure);
    try std.testing.expect(providers.select(.gateway).cli_model_catalog.?.context.? == @as(*anyopaque, @ptrCast(&gateway_tag)));
    try std.testing.expect(providers.select(.codex).model_catalog.?.context.? == @as(*anyopaque, @ptrCast(&codex_tag)));
    try std.testing.expect(providers.select(.grok).permission_reviewer.?.context.? == @as(*anyopaque, @ptrCast(&grok_tag)));
    try std.testing.expectEqualStrings("google", providers.select(.google).presentation.?.slug);
    try std.testing.expect(providers.select(.google).agent_stream.?.context.? == @as(*anyopaque, @ptrCast(&google_tag)));
    try std.testing.expect(providers.select(.google).model_catalog.?.context.? == @as(*anyopaque, @ptrCast(&google_tag)));
    try std.testing.expect(providers.select(.codex).agent_stream_or_unavailable().context.? == @as(*anyopaque, @ptrCast(&codex_tag)));

    providers.codex.model_catalog = null;
    try std.testing.expect(providers.select(.codex).model_catalog == null);
    try std.testing.expect(providers.select(.gateway).model_catalog != null);

    try std.testing.expectEqualStrings("gateway", providers.select(.gateway).agent_stream.?.trace_name);
    try std.testing.expectEqualStrings("codex", providers.select(.codex).agent_stream.?.trace_name);
    try std.testing.expectEqualStrings("grok", providers.select(.grok).agent_stream.?.trace_name);
    try std.testing.expectEqualStrings("google", providers.select(.google).agent_stream.?.trace_name);

    const only = gateway_only(gateway);
    try std.testing.expect(only.select(.google).agent_stream == null);
    try std.testing.expect(only.select(.google).model_catalog == null);
    try std.testing.expect(only.select(.google).agent_stream_or_unavailable().stream_fn == stream_provider.unavailable_provider.stream_fn);
}

test "the gateway HTTP pools wire only gateway chat stream and default reviewer context" {
    const Fake = struct {
        fn review(
            _: ?*anyopaque,
            _: Allocator,
            _: auto_classifier.ProviderInput,
            _: auto_classifier.ReviewRequest,
        ) anyerror!auto_classifier.ParseOutcome {
            return .{ .invalid = .provider_failed };
        }
    };
    var pools: http_pool.PoolPair = undefined;
    pools.init(std.testing.allocator);
    defer _ = pools.deinit();
    var codex_tag: u8 = 0;
    var providers = gateway_only(.{
        .agent_stream = stream_provider.unavailable_provider,
        .permission_reviewer = .{ .review_fn = Fake.review },
    });
    providers.codex = .{
        .agent_stream = .{ .context = &codex_tag, .stream_fn = stream_provider.unavailable_provider.stream_fn },
        .permission_reviewer = .{ .review_fn = Fake.review },
    };

    providers.useGatewayHttpPools(&pools);
    try std.testing.expect(providers.select(.gateway).agent_stream.?.context.? == @as(*anyopaque, @ptrCast(&pools)));
    try std.testing.expect(providers.select(.gateway).permission_reviewer.?.context.? == @as(*anyopaque, @ptrCast(&pools.side_call)));
    try std.testing.expect(providers.select(.codex).agent_stream.?.context.? == @as(*anyopaque, @ptrCast(&codex_tag)));
    try std.testing.expect(providers.select(.codex).permission_reviewer.?.context == null);

    var fake_reviewer_tag: u8 = 0;
    var with_fake_reviewer = gateway_only(.{
        .agent_stream = stream_provider.unavailable_provider,
        .permission_reviewer = .{ .context = &fake_reviewer_tag, .review_fn = Fake.review },
    });
    with_fake_reviewer.useGatewayHttpPools(&pools);
    try std.testing.expect(with_fake_reviewer.select(.gateway).permission_reviewer.?.context.? == @as(*anyopaque, @ptrCast(&fake_reviewer_tag)));

    var streamless = gateway_only(.{});
    streamless.useGatewayHttpPools(&pools);
    try std.testing.expect(streamless.gateway.agent_stream == null);
    try std.testing.expect(streamless.gateway.permission_reviewer == null);
}

test "a custom connection's stream carries its id for the trace" {
    const configured_provider = @import("../config/configured_provider.zig");
    const Fake = struct {
        fn bundle(_: ?*anyopaque, _: *const configured_provider.Definition) Bundle {
            return .{ .agent_stream = stream_provider.unavailable_provider };
        }
    };
    const definitions = [_]configured_provider.Definition{.{
        .id = "local-llama",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:1",
        .auth = .none,
    }};
    var providers = gateway_only(.{});
    providers.definitions = &definitions;
    providers.configured_fn = Fake.bundle;

    const selected = providers.select(model_provider.parse("local-llama").?);
    try std.testing.expectEqualStrings("local-llama", selected.agent_stream.?.trace_name);
    // The name borrows the definition, not the caller's provider value.
    try std.testing.expect(selected.agent_stream.?.trace_name.ptr == definitions[0].id.ptr);
}
