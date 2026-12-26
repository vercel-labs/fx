const provider_set = @import("../core/gateway/provider_set.zig");
const gateway = @import("gateway.zig");
const openai_codex = @import("../gateway/openai_codex.zig");
const openai_codex_models = @import("../gateway/openai_codex_models.zig");
const openai_codex_permission_reviewer = @import("../gateway/openai_codex_permission_reviewer.zig");
const xai_grok = @import("../gateway/xai_grok.zig");
const xai_grok_models = @import("../gateway/xai_grok_models.zig");
const xai_grok_permission_reviewer = @import("../gateway/xai_grok_permission_reviewer.zig");
const google_gemini = @import("../gateway/google_gemini.zig");
const google_gemini_models = @import("../gateway/google_gemini_models.zig");
const google_gemini_permission_reviewer = @import("../gateway/google_gemini_permission_reviewer.zig");
const provider_catalog = @import("../core/auth/provider_catalog.zig");
const chat_completions = @import("../gateway/chat_completions.zig");
const configured_provider = @import("../core/config/configured_provider.zig");

fn configuredBundle(_: ?*anyopaque, definition: *const configured_provider.Definition) provider_set.Bundle {
    return chat_completions.bundle(definition);
}

pub const native = provider_set.Set{
    .configured_fn = configuredBundle,
    .gateway = gateway.provider_bundle,
    .codex = .{
        .capabilities = openai_codex.bundle_capabilities,
        .presentation = provider_catalog.find(.codex),
        .auth_strategy = .chatgpt,
        .title_model = openai_codex_models.title_model,
        .agent_stream = openai_codex.agent_stream_provider,
        .cli_model_catalog = openai_codex_models.cli_model_catalog_provider,
        .model_catalog = openai_codex_models.model_catalog_provider,
        .permission_reviewer = openai_codex_permission_reviewer.provider,
    },
    .grok = .{
        .presentation = provider_catalog.find(.grok),
        .auth_strategy = .grok,
        .title_model = xai_grok_models.title_model,
        .agent_stream = xai_grok.agent_stream_provider,
        .cli_model_catalog = xai_grok_models.cli_model_catalog_provider,
        .model_catalog = xai_grok_models.model_catalog_provider,
        .permission_reviewer = xai_grok_permission_reviewer.provider,
    },
    .google = .{
        .capabilities = google_gemini.bundle_capabilities,
        .fallback_model_capabilities_fn = google_gemini_models.unlistedCapabilities,
        .presentation = provider_catalog.find(.google),
        .title_model = google_gemini_models.title_model,
        .agent_stream = google_gemini.agent_stream_provider,
        .cli_model_catalog = google_gemini_models.cli_model_catalog_provider,
        .model_catalog = google_gemini_models.model_catalog_provider,
        .permission_reviewer = google_gemini_permission_reviewer.provider,
    },
};

comptime {
    for ([_][]const u8{ "gateway", "codex", "grok", "google" }) |field| {
        const stream = @field(native, field).agent_stream orelse @compileError("missing agent_stream on " ++ field);
        if (stream.image_limits_fn == null) @compileError("missing image_limits_fn on " ++ field);
    }
}

test "only the gateway and Codex catalogs are authoritative for subagent overrides" {
    const std = @import("std");
    try std.testing.expect(native.gateway.capabilities.authoritative_model_catalog);
    try std.testing.expect(native.codex.capabilities.authoritative_model_catalog);
    try std.testing.expect(!native.grok.capabilities.authoritative_model_catalog);
}

test "all ten native and host provider adapters set image_limits_fn" {
    const std = @import("std");
    const host_stream = @import("../gateway/host_stream_provider.zig");
    const host_google = @import("../gateway/host_google_gemini.zig");
    const host_codex = @import("../gateway/host_openai_codex.zig");
    const host_grok = @import("../gateway/host_xai_grok.zig");
    const host_chat = @import("../gateway/host_chat_completions.zig");
    const vmp = @import("../gateway/vercel_model_policy.zig");

    // 4 built-in native adapters
    try std.testing.expect(gateway.agent_stream_provider.image_limits_fn == &vmp.gatewayImageLimits);
    try std.testing.expect(google_gemini.agent_stream_provider.image_limits_fn == &vmp.geminiStudioImageLimits);
    try std.testing.expect(openai_codex.agent_stream_provider.image_limits_fn == &vmp.openaiImageLimits);
    try std.testing.expect(xai_grok.agent_stream_provider.image_limits_fn == &vmp.conservativeImageLimits);

    // 5th native adapter: chat_completions across all 3 protocols
    var def = configured_provider.Definition{ .id = "local", .base_url = "http://127.0.0.1", .protocol = .@"openai-chat-completions", .auth = .none };
    try std.testing.expect(chat_completions.bundle(&def).agent_stream.?.image_limits_fn == &vmp.configuredOpenAIImageLimits);
    def.protocol = .@"openai-responses";
    try std.testing.expect(chat_completions.bundle(&def).agent_stream.?.image_limits_fn == &vmp.configuredOpenAIImageLimits);
    def.protocol = .@"anthropic-messages";
    try std.testing.expect(chat_completions.bundle(&def).agent_stream.?.image_limits_fn == &vmp.configuredAnthropicImageLimits);

    // 5 host adapters
    var dummy_stream: host_stream.ProviderContext = undefined;
    var dummy_google: host_google.Context = undefined;
    var dummy_codex: host_codex.Context = undefined;
    var dummy_grok: host_grok.Context = undefined;
    try std.testing.expect(host_stream.provider(&dummy_stream).image_limits_fn == &vmp.gatewayImageLimits);
    try std.testing.expect(host_google.provider(&dummy_google).image_limits_fn == &vmp.geminiStudioImageLimits);
    try std.testing.expect(host_codex.provider(&dummy_codex).image_limits_fn == &vmp.openaiImageLimits);
    try std.testing.expect(host_grok.provider(&dummy_grok).image_limits_fn == &vmp.conservativeImageLimits);
    const dummy_transport: host_stream.Transport = undefined;
    var host_cfg = try host_chat.Context.init(std.testing.allocator, dummy_transport, "{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://models.example/v1/\",\"auth\":{\"type\":\"none\"}}}");
    defer host_cfg.deinit(std.testing.allocator);
    try std.testing.expect(host_chat.bundle(&host_cfg, host_cfg.definition()).agent_stream.?.image_limits_fn == &vmp.configuredOpenAIImageLimits);
}

test "every production stream provider with provider compaction wires keeps_turns_after_block_fn" {
    const std = @import("std");
    const stream_provider = @import("../core/agent/stream_provider.zig");
    const host_stream_provider = @import("../gateway/host_stream_provider.zig");
    const host_openai_codex = @import("../gateway/host_openai_codex.zig");
    const host_xai_grok = @import("../gateway/host_xai_grok.zig");
    const host_google_gemini = @import("../gateway/host_google_gemini.zig");
    const host_chat_completions = @import("../gateway/host_chat_completions.zig");

    const Noop = struct {
        fn open(_: ?*anyopaque, _: []const u8, _: []const u8, _: []const u8, _: []const u8) anyerror!i32 {
            return error.UnexpectedRequest;
        }
        fn status(_: ?*anyopaque, _: i32, _: *u16) i32 {
            return -1;
        }
        fn next(_: ?*anyopaque, _: i32, _: []u8) i32 {
            return -1;
        }
        fn close(_: ?*anyopaque, _: i32) void {}
    };
    const transport: host_stream_provider.Transport = .{
        .context = null,
        .open_fn = Noop.open,
        .status_fn = Noop.status,
        .next_fn = Noop.next,
        .close_fn = Noop.close,
    };

    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"chat":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\ "responses":{"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\ "messages":{"protocol":"anthropic-messages","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);

    var host_gateway_ctx: host_stream_provider.ProviderContext = undefined;
    var host_codex_ctx: host_openai_codex.Context = .{ .transport = transport };
    var host_grok_ctx: host_xai_grok.Context = .{ .transport = transport };
    var host_google_ctx: host_google_gemini.Context = .{ .transport = transport };
    var host_chat_ctx = try host_chat_completions.Context.init(alloc, transport,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer host_chat_ctx.deinit(alloc);

    const NamedProvider = struct { name: []const u8, provider: stream_provider.Provider };
    // js_host_stream_provider forwards to host_stream_provider.provider and declares extern "fx" imports.
    const providers = [_]NamedProvider{
        .{ .name = "gateway", .provider = native.gateway.agent_stream.? },
        .{ .name = "codex", .provider = native.codex.agent_stream.? },
        .{ .name = "grok", .provider = native.grok.agent_stream.? },
        .{ .name = "google", .provider = native.google.agent_stream.? },
        .{ .name = "configured-chat", .provider = chat_completions.bundle(registry.get("chat").?).agent_stream.? },
        .{ .name = "configured-responses", .provider = chat_completions.bundle(registry.get("responses").?).agent_stream.? },
        .{ .name = "configured-messages", .provider = chat_completions.bundle(registry.get("messages").?).agent_stream.? },
        .{ .name = "host-gateway", .provider = host_stream_provider.provider(&host_gateway_ctx) },
        .{ .name = "host-codex", .provider = host_openai_codex.provider(&host_codex_ctx) },
        .{ .name = "host-grok", .provider = host_xai_grok.provider(&host_grok_ctx) },
        .{ .name = "host-google", .provider = host_google_gemini.provider(&host_google_ctx) },
        .{ .name = "host-chat", .provider = host_chat_completions.bundle(&host_chat_ctx, host_chat_ctx.definition()).agent_stream.? },
    };

    var compacting_count: usize = 0;
    for (providers) |entry| {
        errdefer std.debug.print("failed provider: {s}\n", .{entry.name});
        if (entry.provider.provider_compaction_fn != null) {
            compacting_count += 1;
            try std.testing.expect(entry.provider.keeps_turns_after_block_fn != null);
        }
    }
    try std.testing.expect(compacting_count >= 1);
}
