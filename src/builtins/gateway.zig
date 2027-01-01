const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");

pub const permission_reviewer = @import("gateway/permission_reviewer.zig");

const api_key_validator_contract = @import("../core/auth/api_key_validator.zig");
const agent_stream_provider_contract = @import("../core/agent/stream_provider.zig");
const credentials = @import("../core/auth/credentials.zig");
const oauth_transport = @import("../core/auth/oauth_transport.zig");
const secret = @import("../core/auth/secret.zig");
const sign_in_trace = @import("../core/auth/sign_in_trace.zig");
const collections = @import("../core/shared/collections.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
const http_pool = @import("../core/shared/http_pool.zig");
const os_errors = @import("../core/shared/os_errors.zig");
const gateway_client = @import("../gateway/client.zig");
const gateway_base_url = @import("../core/shared/gateway_base_url.zig");
const gateway_endpoint = @import("../core/gateway_endpoint/gateway_endpoint.zig");
const catalog_fetch_failure = @import("../gateway/catalog_fetch_failure.zig");
const raw_answer_testing = @import("../gateway/raw_answer_testing.zig");
const chat_completions_protocol = @import("../gateway/chat_completions_protocol.zig");
const vercel_failure_diagnostics = @import("../gateway/vercel_failure_diagnostics.zig");
const vercel_protocol = @import("../gateway/vercel_protocol.zig");
const io_mod = @import("../core/shared/io.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const provider_catalog = @import("../core/auth/provider_catalog.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_provider = @import("../core/config/model_provider.zig");
const vercel_model_policy = @import("../gateway/vercel_model_policy.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const token_pass = @import("../core/gateway/token_pass.zig");
const token_pass_check = @import("../core/gateway/token_pass_check.zig");
const output_contracts = @import("../core/output/output_contracts.zig");
const usage = @import("../usage/usage.zig");
const shared_types = @import("../core/shared/types.zig");
const web_search_contract = @import("../core/tooling/web_search_contract.zig");
const web_search_policy = @import("../core/tooling/web_search_policy.zig");
const web_search_provider = @import("../core/tooling/web_search_provider.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");

const Allocator = std.mem.Allocator;
const FetchGatewayGetResultFn = *const fn (Allocator, ?[]const u8, []const u8, *std.atomic.Value(bool)) anyerror!gateway_client.GetResult;

const Request = web_search_contract.ProviderRequest;
const Response = web_search_contract.ProviderResponse;
const ProgressFn = web_search_contract.ProgressFn;

pub const default_model = "google/gemini-4-neon";
const title_model = "openai/gpt-5.6-luna";
pub const default_chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model";
pub const models_path = "/coding-agent/v1/models";
const credits_path = usage.token_pass.credits_path;
pub const retry_count: usize = 3;
const chat_url_env = "FX_GATEWAY_CHAT_URL";
const web_search_backend_env = "FX_WEB_SEARCH_BACKEND";
pub const default_model_catalog_base_url = gateway_endpoint.public_origin;
const e2e_gateway_models_url_env = "FX_TEST_GATEWAY_MODELS_URL";
const oauth_request_timeout_ms = oauth_transport.default_request_timeout_ms;
const oauth_response_max_bytes: usize = 64 * 1024;

const web_search_system_prompt = "Research the user's query with the web_search tool and preserve sources for citation.";
const exa_search_backend_id = web_search_contract.SearchBackendId{ .value = "ai_gateway_exa_search" };
const perplexity_search_backend_id = web_search_contract.SearchBackendId{ .value = "ai_gateway_perplexity_search" };
const parallel_search_backend_id = web_search_contract.SearchBackendId{ .value = "ai_gateway_parallel_search" };
const default_web_search_backend_order = [_]web_search_contract.SearchBackendId{
    exa_search_backend_id,
    parallel_search_backend_id,
};
const disabled_web_search_backends = [_]web_search_contract.SearchBackendId{};
const exa_search_backend = [_]web_search_contract.SearchBackendId{exa_search_backend_id};
const perplexity_search_backend = [_]web_search_contract.SearchBackendId{perplexity_search_backend_id};
const parallel_search_backend = [_]web_search_contract.SearchBackendId{parallel_search_backend_id};
const default_web_search_backend_policies = [_]web_search_policy.BackendPolicy{
    .{
        .id = exa_search_backend_id,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .post_filter,
        },
    },
    .{
        .id = perplexity_search_backend_id,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .post_filter,
        },
    },
    .{
        .id = parallel_search_backend_id,
        .features = .{
            .max_uses = .best_effort,
            .allowed_domains = .pass_through,
            .blocked_domains = .pass_through,
            .ordered_sources = true,
            .usage = true,
            .terminal_incomplete = true,
            .timeout = true,
            .cancellation = true,
            .result_bounds = .pass_through,
        },
    },
};

pub const default_web_search_policy = web_search_policy.WebSearchPolicy{
    .preferred_backends = &default_web_search_backend_order,
    .backend_policies = &default_web_search_backend_policies,
};

pub const default_web_search_provider = web_search_provider.Provider{
    .policy = default_web_search_policy,
    .input_overhead_bytes = web_search_system_prompt.len,
    .preferred_backends_fn = resolvePreferredWebSearchBackends,
    .execute_fn = executeWebSearchProvider,
};

pub const chat_url_provider = gateway_provider.ChatUrlProvider{
    .resolve_fn = resolveChatUrlForProvider,
};

pub const cli_model_catalog_provider = gateway_provider.CliModelCatalogProvider{
    .fetch_fn = fetchCliModelCatalog,
};

const credits_provider = gateway_provider.CreditsProvider{
    .fetch_fn = fetchCredits,
};

pub const api_key_validator = api_key_validator_contract.Provider{
    .validate_fn = validateApiKey,
};

pub const oauth_transport_provider = oauth_transport.Provider{
    .execute_fn = executeOAuthRequest,
};

pub const agent_stream_provider = agent_stream_provider_contract.Provider{
    .stream_fn = streamAgentCompletion,
    .build_request_fn = buildAgentRequestForProvider,
    .project_replay_fn = vercel_protocol.selectReplayParts,
    .split_terminal_replay_fn = vercel_protocol.splitTerminalReplay,
    .provider_compaction_fn = vercel_model_policy.providerCompaction,
    .keeps_turns_after_block_fn = vercel_model_policy.keepsTurnsAfterBlock,
    .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
    .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    .image_limits_fn = vercel_model_policy.gatewayImageLimits,
    .holds_compaction_block_fn = vercel_protocol.holdsCompactionBlock,
    .effort_updates_fn = vercel_model_policy.effortUpdates,
};

pub const provider_bundle = provider_set.Bundle{
    .capabilities = .{ .gateway_prompt_caching = true, .fx_search = true, .vision_fallback = true, .authoritative_model_catalog = true },
    .presentation = provider_catalog.find(.gateway),
    .title_model = title_model,
    .fallback_model_capabilities_fn = vercel_model_policy.capabilitiesForModel,
    .agent_stream = agent_stream_provider,
    .cli_model_catalog = cli_model_catalog_provider,
    .model_catalog = model_catalog_provider,
    .permission_reviewer = permission_reviewer.provider,
    .credits = credits_provider,
    .fx_search = default_web_search_provider,
};

pub const provider = gateway_provider.Provider{
    .oauth_transport = oauth_transport_provider,
    .chat_url = chat_url_provider,
};

pub fn buildAgentRequest(
    alloc: Allocator,
    request: agent_stream_provider_contract.RequestData,
) anyerror![]u8 {
    try request.validatePrompt();
    const projected = try shared_types.projectProviderReplay(alloc, request.messages, .{ .provider = .gateway, .model = request.model });
    defer if (projected) |messages| alloc.free(messages);
    if (projected != null) debug_trace.logf("gateway", "provider_replay_omitted provider=gateway reason=source_mismatch", .{});
    const budget: ?vercel_protocol.BuildBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        null;
    if (budget) |active| try active.check();

    const tools_json = try buildAgentToolsJson(alloc, request);
    defer alloc.free(tools_json);
    const prompt_len = try std.math.add(
        usize,
        request.instructions.len,
        request.messages.len,
    );
    const prompt = try alloc.alloc(shared_types.ChatMessage, prompt_len);
    defer alloc.free(prompt);
    @memcpy(prompt[0..request.instructions.len], request.instructions);
    @memcpy(prompt[request.instructions.len..], projected orelse request.messages);
    var provider_options = request.provider_options;
    provider_options.cache_markers = vercel_model_policy.cacheMarkers(request.model);
    provider_options.single_system_message = vercel_model_policy.singleSystemMessage(request.model);
    provider_options.progress_updates = vercel_model_policy.writesProgressUpdates(request.model);
    provider_options.omit_reasoning_summary = provider_options.omit_reasoning_summary and vercel_model_policy.isOpenAIServedGatewayModel(request.model);
    provider_options.omit_gemini_thoughts = request.provider_options.omit_reasoning_summary and vercel_model_policy.isGeminiGatewayModel(request.model);
    // An effort update is an OpenAI message: no other model gets one, even
    // when the caller left the anchor's options on (D106).
    if (!vercel_model_policy.effortUpdates(request.model)) provider_options.effort_updates = null;

    if (request.verified_images) |images| {
        const response_format = request.response_format orelse
            return error.MissingStructuredResponseFormat;
        const body = try vercel_protocol.buildGatewayRequestBodyWithVerifiedImagesAndBudget(
            alloc,
            tools_json,
            prompt,
            images,
            provider_options,
            request.tool_choice,
            .{
                .name = response_format.name,
                .description = response_format.description,
                .schema = response_format.schema,
            },
            budget orelse .{},
        );
        return finalizeAgentRequestBody(alloc, request.model, body);
    }
    if (request.response_format != null) return error.StructuredResponseRequiresVerifiedImages;

    if (request.vision_mode != .required) {
        const body = if (budget) |active|
            vercel_protocol.buildGatewayRequestBodyWithOptionsAndBudget(
                alloc,
                tools_json,
                prompt,
                provider_options,
                request.tool_choice,
                request.max_output_tokens,
                active,
            )
        else
            vercel_protocol.buildGatewayRequestBodyWithOptionsAndOutputLimit(
                alloc,
                tools_json,
                prompt,
                provider_options,
                request.tool_choice,
                request.max_output_tokens,
            );
        return finalizeAgentRequestBody(alloc, request.model, try body);
    }

    const body = if (budget) |active|
        vercel_protocol.buildGatewayRequiredToolRequestBodyWithOptionsAndBudget(
            alloc,
            tools_json,
            prompt,
            provider_options,
            request.max_output_tokens,
            active,
        )
    else
        vercel_protocol.buildGatewayRequiredToolRequestBodyWithOptionsAndOutputLimit(
            alloc,
            tools_json,
            prompt,
            provider_options,
            request.max_output_tokens,
        );
    return finalizeAgentRequestBody(alloc, request.model, try body);
}

fn buildAgentRequestForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    request: agent_stream_provider_contract.RequestData,
) anyerror![]u8 {
    return buildAgentRequest(alloc, request);
}

fn buildAgentToolsJson(
    alloc: Allocator,
    request: agent_stream_provider_contract.RequestData,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeByte('[');
    var first = true;

    if (request.vision_mode == .required) {
        const vision = request.tools.registry.lookup("vision") orelse
            return error.VisionToolNotRegistered;
        try model_tool_schema.writeBuiltinFunctionSchema(alloc, &out.writer, vision.model_schema);
        try out.writer.writeByte(']');
        return out.toOwnedSlice();
    }

    for (request.tools.advertised_names) |name| {
        if (!first) try out.writer.writeByte(',');
        first = false;
        if (request.tools.advertisedFunction(name)) |function| {
            try model_tool_schema.writeBuiltinFunctionSchema(alloc, &out.writer, function);
        } else {
            const tool = request.tools.registry.lookup(name) orelse return error.AdvertisedToolNotRegistered;
            const write_advertisement = tool.write_provider_advertisement_fn orelse
                return error.AdvertisedToolSchemaMissing;
            try write_advertisement(alloc, &out.writer);
        }
    }
    for (request.tools.additional_functions) |tool| {
        if (toolNameSelected(request.tools.advertised_names, tool.name)) continue;
        if (!first) try out.writer.writeByte(',');
        first = false;
        try model_tool_schema.writeBuiltinFunctionSchema(alloc, &out.writer, tool);
    }
    for (request.tools.selected_dynamic) |tool| {
        if (toolNameSelected(request.tools.advertised_names, tool.name)) continue;
        if (!first) try out.writer.writeByte(',');
        first = false;
        try writeDynamicFunctionTool(&out.writer, tool);
    }
    if (request.vision_mode == .optional and
        !toolNameSelected(request.tools.advertised_names, "vision"))
    {
        const vision = request.tools.registry.lookup("vision") orelse
            return error.VisionToolNotRegistered;
        if (!first) try out.writer.writeByte(',');
        try model_tool_schema.writeBuiltinFunctionSchema(alloc, &out.writer, vision.model_schema);
    }
    try out.writer.writeByte(']');
    return out.toOwnedSlice();
}

fn toolNameSelected(names: []const []const u8, expected: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, expected)) return true;
    return false;
}

fn writeDynamicFunctionTool(
    writer: *std.Io.Writer,
    tool: agent_stream_provider_contract.DynamicFunctionTool,
) !void {
    try writer.writeAll("{\"type\":\"function\",\"name\":");
    try text_utils.writeJsonCompact(tool.name, writer);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(tool.description, writer);
    try writer.writeAll(",\"inputSchema\":");
    try text_utils.writeJsonCompact(tool.input_schema, writer);
    try writer.writeByte('}');
}

fn finalizeAgentRequestBody(
    alloc: Allocator,
    model: []const u8,
    body: []u8,
) ![]u8 {
    if (!std.mem.eql(u8, model, "zai/glm-5.2")) return body;

    errdefer alloc.free(body);
    const identified = try vercel_protocol.withRequestUserAgent(
        alloc,
        body,
        gateway_client.user_agent,
    );
    alloc.free(body);
    return identified;
}

test "the Gateway stream says which replies bind their reasoning in every form, as it says which compact for its own ids" {
    // `vercel_model_policy` "every Gateway id binds its reasoning exactly when
    // its provider compacts it" keeps the two answers equal for Gateway ids.
    try std.testing.expect(agent_stream_provider.binds_reasoning_fn == &vercel_model_policy.bindsReasoningAnyForm);
    for ([_][]const u8{ "anthropic/claude-opus-5.5", "openai/gpt-6.1-sol", "google/gemini-3-flash", "anthropic/claude-sonnet-4.5", "xai/grok-4" }) |model| {
        try std.testing.expectEqual(agent_stream_provider.providerCompaction(model) != null, agent_stream_provider.bindsReasoning(model));
    }
    try std.testing.expect(agent_stream_provider.bindsReasoning("anthropic/claude-opus-5.5"));
    try std.testing.expect(!agent_stream_provider.bindsReasoning("google/gemini-3-flash"));
    // A reply a custom connection or Codex wrote names its model its own way.
    for ([_][]const u8{ "claude-opus-4-6", "claude-opus-4-6@20260115", "gpt-6.1-sol" }) |model| {
        try std.testing.expect(agent_stream_provider.bindsReasoning(model));
        try std.testing.expect(agent_stream_provider.providerCompaction(model) == null);
    }
    for ([_][]const u8{ "claude-sonnet-4-5-20250929", "gemini-4-hydrogen", "grok-4.20", "local-model" }) |model| {
        try std.testing.expect(!agent_stream_provider.bindsReasoning(model));
    }
}

test "the Gateway stream names every OpenAI and Anthropic model as theirs, whatever its version" {
    try std.testing.expect(agent_stream_provider.from_openai_or_anthropic_fn == &vercel_model_policy.fromOpenAIOrAnthropic);
    try std.testing.expect(agent_stream_provider.fromOpenAIOrAnthropic("anthropic/claude-sonnet-4.5"));
    try std.testing.expect(agent_stream_provider.fromOpenAIOrAnthropic("openai/gpt-5.4-mini"));
    try std.testing.expect(!agent_stream_provider.fromOpenAIOrAnthropic("google/gemini-3-flash"));
}

test "configured credentials cannot authorize the Gateway transport" {
    var cancelled: std.atomic.Value(bool) = .init(false);
    var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
    };
    try std.testing.expectError(error.ConfiguredCredentialCannotAuthorizeGateway, streamAgentCompletion(null, std.testing.allocator, .{
        .credential = .{ .direct = .{ .secret_bytes = "configured-token", .source = .configured } },
        .model = "local-model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
        .cancel_flag = &cancelled,
    }));
}

test "agent request builder keeps default reasoning silent and emits output limit" {
    const instructions = [_]shared_types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    const body = try buildAgentRequest(std.testing.allocator, .{
        .model = "anthropic/claude-opus-4.8",
        .instructions = &instructions,
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(
            vercel_model_policy.capabilitiesForModel("anthropic/claude-opus-4.8"),
            .auto,
            false,
        ),
        .max_output_tokens = 32_000,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":32000") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"system\",\"content\":\"Be concise.\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\"") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("providerOptions") == null);
}

test "agent requests ask a Claude model that writes progress updates to send them as text" {
    const alloc = std.testing.allocator;
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    for ([_]struct { model: []const u8, asks: bool }{
        .{ .model = "anthropic/claude-opus-5.5", .asks = true },
        .{ .model = "anthropic/claude-sonnet-5.5", .asks = true },
        .{ .model = "anthropic/claude-fable-5", .asks = true },
        .{ .model = "anthropic/claude-mythos-5.1", .asks = true },
        .{ .model = "anthropic/claude-opus-4.8", .asks = false },
        .{ .model = "anthropic/claude-haiku-5.5", .asks = false },
        .{ .model = "openai/gpt-6.1-sol", .asks = false },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.model});
        const body = try buildAgentRequest(alloc, .{
            .model = case.model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(case.model), .auto, false),
        });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const options = parsed.value.object.get("providerOptions") orelse {
            try std.testing.expect(!case.asks);
            continue;
        };
        const anthropic = options.object.get("anthropic") orelse {
            try std.testing.expect(!case.asks);
            continue;
        };
        try std.testing.expect(case.asks);
        const thinking = anthropic.object.get("thinking").?.object;
        try std.testing.expectEqualStrings("adaptive", thinking.get("type").?.string);
        try std.testing.expectEqualStrings("updates", thinking.get("display").?.string);
    }
}

test "buildAgentRequest gates reasoning summary omission to OpenAI-served gateway models" {
    const alloc = std.testing.allocator;
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    const allowed = [_][]const u8{
        "openai/gpt-5.5",
        "openai/gpt-5.6-luna",
        "openai/gpt-6.1-sol",
        "openai/o3",
        "openai/o4-mini",
        "openai/codex-mini-latest",
        "openai/chatgpt-4o-latest",
    };
    const excluded = [_][]const u8{
        "openai/gpt-oss-120b",
        "anthropic/claude-opus-5.6",
        "google/gemini-4-neon",
        "provider/new-reasoning-model",
        "azure/gpt-5",
    };

    for (allowed) |model| {
        errdefer std.debug.print("failed allowed model: {s}\n", .{model});
        const body = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .omit_reasoning_summary = true },
        });
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const summary = parsed.value.object.get("providerOptions").?.object.get("openai").?.object.get("reasoningSummary").?;
        try std.testing.expect(summary == .null);
    }

    for (excluded) |model| {
        errdefer std.debug.print("failed excluded model: {s}\n", .{model});
        const body = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .omit_reasoning_summary = true },
        });
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "reasoningSummary") == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        if (parsed.value.object.get("providerOptions")) |po| {
            try std.testing.expect(po.object.get("openai") == null);
        }
    }

    const disabled_body = try buildAgentRequest(alloc, .{
        .model = "openai/gpt-5.5",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .omit_reasoning_summary = false },
    });
    defer alloc.free(disabled_body);
    try std.testing.expect(std.mem.find(u8, disabled_body, "reasoningSummary") == null);
    const parsed_disabled = try std.json.parseFromSlice(std.json.Value, alloc, disabled_body, .{});
    defer parsed_disabled.deinit();
    if (parsed_disabled.value.object.get("providerOptions")) |po| {
        try std.testing.expect(po.object.get("openai") == null);
    }
}

test "buildAgentRequest gates Gemini thought summary omission to google/gemini gateway models" {
    const alloc = std.testing.allocator;
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    const high = shared_types.ReasoningEffort.literal("high");
    const allowed = [_][]const u8{
        "google/gemini-4-neon",
        "google/gemini-2.5-pro",
        "google/gemini-3-flash",
        "google/gemini-helium",
    };
    const excluded = [_][]const u8{
        "google/gemma-4-31b-it",
        "google/veo-2",
        "google/gemini-",
        "google/gemini",
        "gemini-4-neon",
        "Google/gemini-4-neon",
        "google/GEMINI-4-neon",
        "vertex/gemini-4-neon",
        "openai/gpt-5.6",
        "anthropic/claude-opus-5.6",
        "",
    };

    for (allowed) |model| {
        errdefer std.debug.print("failed allowed Gemini model: {s}\n", .{model});
        const body = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .omit_reasoning_summary = true, .reasoning = high },
        });
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "\"google\":{\"thinkingConfig\":{\"includeThoughts\":false}}") != null);
        try std.testing.expect(std.mem.find(u8, body, "reasoningSummary") == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("high", parsed.value.object.get("reasoning").?.string);
        const po = parsed.value.object.get("providerOptions").?.object;
        try std.testing.expect(po.get("openai") == null);
        const include_thoughts = po.get("google").?.object.get("thinkingConfig").?.object.get("includeThoughts").?;
        try std.testing.expect(include_thoughts == .bool and !include_thoughts.bool);

        const body_no_effort = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .omit_reasoning_summary = true },
        });
        defer alloc.free(body_no_effort);
        const parsed_no_effort = try std.json.parseFromSlice(std.json.Value, alloc, body_no_effort, .{});
        defer parsed_no_effort.deinit();
        try std.testing.expect(parsed_no_effort.value.object.get("reasoning") == null);
        const po_no_effort = parsed_no_effort.value.object.get("providerOptions").?.object;
        try std.testing.expect(po_no_effort.get("openai") == null);
        const flag = po_no_effort.get("google").?.object.get("thinkingConfig").?.object.get("includeThoughts").?;
        try std.testing.expect(flag == .bool and !flag.bool);
    }

    for (excluded) |model| {
        errdefer std.debug.print("failed excluded Gemini model: {s}\n", .{model});
        const body = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{ .omit_reasoning_summary = true, .reasoning = high },
        });
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "includeThoughts") == null);
        try std.testing.expect(std.mem.find(u8, body, "thinkingConfig") == null);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        if (parsed.value.object.get("providerOptions")) |po| {
            try std.testing.expect(po.object.get("google") == null);
        }
        if (std.mem.eql(u8, model, "openai/gpt-5.6")) {
            const summary = parsed.value.object.get("providerOptions").?.object.get("openai").?.object.get("reasoningSummary").?;
            try std.testing.expect(summary == .null);
        }
    }

    const disabled_body = try buildAgentRequest(alloc, .{
        .model = "google/gemini-4-neon",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .omit_reasoning_summary = false, .reasoning = high },
    });
    defer alloc.free(disabled_body);
    try std.testing.expect(std.mem.find(u8, disabled_body, "includeThoughts") == null);
    try std.testing.expect(std.mem.find(u8, disabled_body, "thinkingConfig") == null);
    const parsed_disabled = try std.json.parseFromSlice(std.json.Value, alloc, disabled_body, .{});
    defer parsed_disabled.deinit();
    try std.testing.expectEqualStrings("high", parsed_disabled.value.object.get("reasoning").?.string);
    if (parsed_disabled.value.object.get("providerOptions")) |po| {
        try std.testing.expect(po.object.get("google") == null);
    }

    // Exercise every combination of sibling provider blocks for valid JSON and commas.
    for (0..16) |mask| {
        errdefer std.debug.print("failed Gemini sibling provider mask: {d}\n", .{mask});
        const want_gateway = (mask & 1) != 0;
        const want_openai = (mask & 2) != 0;
        const want_anthropic = (mask & 4) != 0;
        const want_xai = (mask & 8) != 0;
        const body = try buildAgentRequest(alloc, .{
            .model = "google/gemini-4-neon",
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{
                .omit_reasoning_summary = true,
                .prompt_caching = want_gateway,
                .ultrafast = want_openai,
                .compaction = if (want_anthropic) .anthropic else null,
                .parallel_tool_calls = if (want_xai) true else null,
                .reasoning = high,
            },
        });
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const po = parsed.value.object.get("providerOptions").?.object;
        const flag = po.get("google").?.object.get("thinkingConfig").?.object.get("includeThoughts").?;
        try std.testing.expect(flag == .bool and !flag.bool);
        try std.testing.expectEqual(want_gateway or want_openai, po.get("gateway") != null);
        try std.testing.expectEqual(want_openai, po.get("openai") != null);
        if (po.get("openai")) |openai_obj| {
            try std.testing.expect(openai_obj.object.get("reasoningSummary") == null);
        }
        try std.testing.expectEqual(want_anthropic, po.get("anthropic") != null);
        try std.testing.expectEqual(want_xai, po.get("xai") != null);
    }

    const calls = [_]shared_types.ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" }};
    const replay_messages = [_]shared_types.ChatMessage{
        .{ .role = .assistant, .content = "", .tool_calls = &calls, .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "google/gemini-4-neon" },
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"googleVertex\":{\"thoughtSignature\":\"sig-reason\"}}},{\"type\":\"tool-call\",\"toolCallId\":\"call-1\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"sig-call\"}}}]",
        } },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "ok" },
    };
    const replay_body = try buildAgentRequest(alloc, .{
        .model = "google/gemini-4-neon",
        .instructions = &.{},
        .messages = &replay_messages,
        .tool_choice = .auto,
        .provider_options = .{ .omit_reasoning_summary = true, .reasoning = high },
    });
    defer alloc.free(replay_body);
    const parsed_replay = try std.json.parseFromSlice(std.json.Value, alloc, replay_body, .{});
    defer parsed_replay.deinit();
    const replay_flag = parsed_replay.value.object.get("providerOptions").?.object.get("google").?.object.get("thinkingConfig").?.object.get("includeThoughts").?;
    try std.testing.expect(replay_flag == .bool and !replay_flag.bool);
    const parts = parsed_replay.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("sig-reason", parts[0].object.get("providerOptions").?.object.get("googleVertex").?.object.get("thoughtSignature").?.string);
    try std.testing.expectEqualStrings("sig-call", parts[1].object.get("providerOptions").?.object.get("vertex").?.object.get("thoughtSignature").?.string);
}

test "fuzz buildAgentRequest Gemini thought summary omission across provider option combinations" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x2026_1240;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    const reasoning_choices = [_]?shared_types.ReasoningEffort{
        null,
        shared_types.ReasoningEffort.auto,
        shared_types.ReasoningEffort.literal("low"),
        shared_types.ReasoningEffort.literal("medium"),
        shared_types.ReasoningEffort.literal("high"),
    };
    const order_google = [_][]const u8{"google"};
    const order_vertex = [_][]const u8{"vertex"};
    const order_openai = [_][]const u8{"openai"};
    const order_vertex_google = [_][]const u8{ "vertex", "google" };
    const order_openai_azure = [_][]const u8{ "openai", "azure" };
    const order_choices = [_][]const []const u8{
        &.{},
        &order_google,
        &order_vertex,
        &order_openai,
        &order_vertex_google,
        &order_openai_azure,
    };
    const parallel_choices = [_]?bool{ null, false, true };
    const compaction_choices = [_]?model_capabilities.ProviderCompaction{ null, .openai, .anthropic };
    const exact_models = [_][]const u8{
        "",
        "google/",
        "google/gemini",
        "google/gemini-",
        "Google/gemini-4-neon",
        "google/GEMINI-4-neon",
        "vertex/gemini-4-neon",
        "gemini-4-neon",
        "google/gemma-4-31b-it",
        "google/veo-2",
        "openai/gpt-5.6",
        "openai/gpt-oss-120b",
        "openai/o3",
        "anthropic/claude-opus-5.6",
        "xai/grok-4",
    };
    const prefixes = [_][]const u8{
        "google/gemini-",
        "google/gemini-",
        "google/gemma-",
        "google/veo-",
        "Google/gemini-",
        "vertex/gemini-",
        "gemini-",
        "openai/gpt-",
        "openai/gpt-oss-",
        "anthropic/claude-",
        "xai/grok-",
    };
    const first_alphabet = "0123456789abcdefghijklmnopqrstuvwxyz";
    const tail_alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-._";
    const Helper = struct {
        fn hasOpenAI(order: []const []const u8) bool {
            for (order) |slug| {
                if (std.mem.eql(u8, slug, "openai")) return true;
            }
            return false;
        }
        fn refGemini(model: []const u8) bool {
            const prefix = "google/gemini-";
            return std.mem.startsWith(u8, model, prefix) and model.len > prefix.len;
        }
    };

    var model_buf: [64]u8 = undefined;
    var gemini_omit_count: usize = 0;
    var openai_omit_count: usize = 0;
    var non_gemini_google_omit_count: usize = 0;
    var omit_false_count: usize = 0;
    var restricted_count: usize = 0;

    for (0..300) |iter| {
        const model: []const u8 = if (rng.uintLessThan(u8, 3) == 0)
            exact_models[rng.uintLessThan(usize, exact_models.len)]
        else blk: {
            const prefix = prefixes[rng.uintLessThan(usize, prefixes.len)];
            const extra_len = rng.uintLessThan(usize, 14);
            @memcpy(model_buf[0..prefix.len], prefix);
            model_buf[prefix.len] = first_alphabet[rng.uintLessThan(usize, first_alphabet.len)];
            for (0..extra_len) |k| {
                model_buf[prefix.len + 1 + k] = tail_alphabet[rng.uintLessThan(usize, tail_alphabet.len)];
            }
            break :blk model_buf[0 .. prefix.len + 1 + extra_len];
        };

        const opts: model_capabilities.ResolvedProviderOptions = .{
            .omit_reasoning_summary = rng.boolean(),
            .reasoning = reasoning_choices[rng.uintLessThan(usize, reasoning_choices.len)],
            .provider_order = order_choices[rng.uintLessThan(usize, order_choices.len)],
            .provider_strict = rng.boolean(),
            .prompt_caching = rng.boolean(),
            .explicit_prefix_caching = rng.boolean(),
            .parallel_tool_calls = parallel_choices[rng.uintLessThan(usize, parallel_choices.len)],
            .fast = rng.boolean(),
            .ultrafast = rng.boolean(),
            .compaction = compaction_choices[rng.uintLessThan(usize, compaction_choices.len)],
        };
        errdefer std.debug.print("fuzz Gemini thought summary failed: seed=0x{x} iter={d} model={s} opts={any}\n", .{ seed, iter, model, opts });

        const expect_restricted = opts.ultrafast and opts.provider_strict and opts.provider_order.len > 0 and !Helper.hasOpenAI(opts.provider_order);
        if (expect_restricted) {
            restricted_count += 1;
            try std.testing.expectError(error.UltrafastProviderRestricted, buildAgentRequest(alloc, .{
                .model = model,
                .instructions = &.{},
                .messages = &messages,
                .tool_choice = .auto,
                .provider_options = opts,
            }));
            continue;
        }

        const is_gemini = Helper.refGemini(model);
        const is_openai = vercel_model_policy.isOpenAIServedGatewayModel(model);
        if (opts.omit_reasoning_summary) {
            if (is_gemini) gemini_omit_count += 1;
            if (is_openai) openai_omit_count += 1;
            if (std.mem.startsWith(u8, model, "google/") and !is_gemini) non_gemini_google_omit_count += 1;
        } else {
            omit_false_count += 1;
        }

        const body = try buildAgentRequest(alloc, .{
            .model = model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = opts,
        });
        defer alloc.free(body);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const root = parsed.value.object;

        const expected_reasoning = if (opts.reasoning) |*r| r.gatewayValue() else null;
        if (expected_reasoning) |expected| {
            try std.testing.expectEqualStrings(expected, root.get("reasoning").?.string);
        } else {
            try std.testing.expect(root.get("reasoning") == null);
        }

        const po = if (root.get("providerOptions")) |v| v.object else null;
        const google = if (po) |obj| obj.get("google") else null;
        const expect_google = opts.omit_reasoning_summary and is_gemini;
        try std.testing.expectEqual(expect_google, google != null);
        if (google) |g| {
            const flag = g.object.get("thinkingConfig").?.object.get("includeThoughts").?;
            try std.testing.expect(flag == .bool and !flag.bool);
        } else {
            try std.testing.expect(std.mem.find(u8, body, "includeThoughts") == null);
        }

        const other_openai = opts.ultrafast or
            (opts.explicit_prefix_caching and vercel_model_policy.cacheMarkers(model) == .openai) or
            opts.compaction == .openai;
        const expect_openai_summary = opts.omit_reasoning_summary and is_openai;
        const openai = if (po) |obj| obj.get("openai") else null;
        try std.testing.expectEqual(other_openai or expect_openai_summary, openai != null);
        if (openai) |o| {
            const summary = o.object.get("reasoningSummary");
            try std.testing.expectEqual(expect_openai_summary, summary != null);
            if (summary) |val| try std.testing.expect(val == .null);
        }

        const expect_gateway = opts.fast or opts.ultrafast or opts.prompt_caching or opts.provider_order.len > 0;
        const expect_anthropic = opts.compaction == .anthropic or vercel_model_policy.writesProgressUpdates(model);
        const expect_xai = opts.parallel_tool_calls != null;
        try std.testing.expectEqual(expect_gateway, if (po) |obj| obj.get("gateway") != null else false);
        try std.testing.expectEqual(expect_anthropic, if (po) |obj| obj.get("anthropic") != null else false);
        try std.testing.expectEqual(expect_xai, if (po) |obj| obj.get("xai") != null else false);
    }

    try std.testing.expect(gemini_omit_count > 0);
    try std.testing.expect(openai_omit_count > 0);
    try std.testing.expect(non_gemini_google_omit_count > 0);
    try std.testing.expect(omit_false_count > 0);
    try std.testing.expect(restricted_count > 0);
}

test "agent request builder sends effort updates only to a model that takes them (D106)" {
    const alloc = std.testing.allocator;
    const effort = shared_types.ReasoningEffort.literal;
    const listed = [_]shared_types.ReasoningEffort{ effort("low"), effort("high") };
    const messages = [_]shared_types.ChatMessage{
        .{ .role = .user, .content = "earlier" },
        .{ .role = .assistant, .content = "answer" },
        .{ .role = .user, .content = "question", .effort_update = effort("low") },
    };
    for ([_]struct { model: []const u8, updates: usize }{
        .{ .model = "openai/gpt-6.1-sol", .updates = 1 },
        .{ .model = "anthropic/claude-fable-5.2", .updates = 0 },
        .{ .model = "openai/gpt-5.6-luna", .updates = 0 },
    }) |case| {
        var options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(case.model), .auto, false);
        options.effort_updates = .{ .listed = .fromSlice(&listed) };
        const body = try buildAgentRequest(alloc, .{
            .model = case.model,
            .instructions = &.{},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = options,
        });
        defer alloc.free(body);
        try std.testing.expectEqual(case.updates, std.mem.count(u8, body, "reasoningEffortUpdate"));
    }
}

test "agent request builder sends stable cache markers in each family's syntax" {
    const alloc = std.testing.allocator;
    const instructions = [_]shared_types.ChatMessage{
        .{ .role = .system, .content = "stable base", .cache_breakpoint = true },
        .{ .role = .system, .content = "turn context" },
    };
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    for ([_]struct { model: []const u8, anthropic: usize, openai: usize, bedrock: usize = 0 }{
        .{ .model = "anthropic/claude-sonnet-5.5", .anthropic = 1, .openai = 0 },
        .{ .model = "openai/gpt-6.1-sol", .anthropic = 0, .openai = 1 },
        .{ .model = "openai/gpt-5.6-luna", .anthropic = 0, .openai = 1 },
        .{ .model = "amazon/nova-pro", .anthropic = 0, .openai = 0, .bedrock = 1 },
        .{ .model = "amazon/nova-2-lite", .anthropic = 0, .openai = 0, .bedrock = 1 },
        .{ .model = "openai/gpt-5", .anthropic = 0, .openai = 0 },
        .{ .model = "google/gemini-3-flash", .anthropic = 0, .openai = 0 },
    }) |case| {
        var options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(case.model), .auto, false);
        options.prompt_caching = true;
        const body = try buildAgentRequest(alloc, .{
            .model = case.model,
            .instructions = &instructions,
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = options,
        });
        defer alloc.free(body);
        try std.testing.expectEqual(case.anthropic, std.mem.count(u8, body, "\"cacheControl\""));
        try std.testing.expectEqual(case.openai, std.mem.count(u8, body, "\"promptCacheBreakpoint\""));
        try std.testing.expectEqual(case.bedrock, std.mem.count(u8, body, "\"cachePoint\""));
        // The caller's instructions are not modified.
        try std.testing.expect(instructions[0].cache_breakpoint);
    }
}

test "agent requests carry delivered rules in the tool result for every family, without cache markers (D93)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const instructions = [_]shared_types.ChatMessage{.{ .role = .system, .content = "stable base", .cache_breakpoint = true }};
    const calls = [_]shared_types.ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"sub/notes.md\"}" }};
    const messages = [_]shared_types.ChatMessage{
        .{ .role = .user, .content = "question" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "notes", .tool_call_id = "call_1", .tool_name = "read_file" },
        .{ .role = .system, .content = "<scoped-rules from=\"sub/AGENTS.md\" scope=\"sub\">tabs</scoped-rules>", .context_note = true },
    };
    const sent = try agent_stream_provider_contract.carryContextNotes(arena, &messages);
    const carried = "\"value\":\"notes\\n\\n<scoped-rules from=\\\"sub/AGENTS.md\\\" scope=\\\"sub\\\">tabs</scoped-rules>\"";
    for ([_][]const u8{
        "anthropic/claude-sonnet-5.5",
        "openai/gpt-6.1-sol",
        "openai/gpt-5",
        "spacexai/grok-4.7",
        "moonshotai/kimi-k3",
        "alibaba/qwen3.8-max",
        "meta/llama-4-maverick",
        "amazon/nova-pro",
    }) |model| {
        var options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(model), .auto, false);
        options.prompt_caching = true;
        const body = try buildAgentRequest(arena, .{
            .model = model,
            .instructions = &instructions,
            .messages = sent,
            .tool_choice = .auto,
            .provider_options = options,
        });
        // The rules end the tool result's text, and the instructions are the
        // request's only system message.
        try std.testing.expect(std.mem.find(u8, body, carried) != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"system\""));
        // Only the stable instructions carry a marker, for the families fx marks.
        const markers: usize = @intFromBool(vercel_model_policy.cacheMarkers(model) != .none);
        try std.testing.expectEqual(markers, std.mem.count(u8, body, "\"cacheControl\"") + std.mem.count(u8, body, "\"promptCacheBreakpoint\"") + std.mem.count(u8, body, "\"cachePoint\""));
    }
}

test "agent requests to Qwen and Google models send the instructions as one system message" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const instructions = [_]shared_types.ChatMessage{
        .{ .role = .system, .content = "stable base" },
        .{ .role = .system, .content = "turn context" },
    };
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    for ([_]struct { model: []const u8, systems: usize }{
        .{ .model = "alibaba/qwen3.8-max", .systems = 1 },
        .{ .model = "google/gemini-4-neon", .systems = 1 },
        .{ .model = "zai/glm-5.3", .systems = 2 },
    }) |case| {
        const body = try buildAgentRequest(arena, .{
            .model = case.model,
            .instructions = &instructions,
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(case.model), .auto, false),
        });
        try std.testing.expectEqual(case.systems, std.mem.count(u8, body, "{\"role\":\"system\""));
        try std.testing.expectEqual(case.systems == 1, std.mem.find(u8, body, "stable base\\n\\nturn context") != null);
    }
}

test "agent request builder scopes the product user agent to GLM 5.2" {
    const alloc = std.testing.allocator;
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    const cases = [_]struct {
        model: []const u8,
        include_user_agent: bool,
    }{
        .{ .model = "zai/glm-5.2", .include_user_agent = true },
        .{ .model = "poolside/laguna-s-2.1-free", .include_user_agent = false },
    };

    for (cases) |case| {
        const body = try buildAgentRequest(alloc, .{
            .model = case.model,
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(vercel_model_policy.capabilitiesForModel(case.model), .auto, false),
        });
        defer alloc.free(body);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();

        const headers = parsed.value.object.get("headers");
        if (!case.include_user_agent) {
            try std.testing.expect(headers == null);
            continue;
        }
        const user_agent = headers.?.object.get("user-agent") orelse
            return error.TestExpectedGatewayUserAgent;
        try std.testing.expect(user_agent == .string);
        try std.testing.expectEqualStrings(gateway_client.user_agent, user_agent.string);
    }
}

test "agent request builder overlays selected dynamic schemas" {
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "question" }};
    var selected_schema = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"type\":\"object\",\"properties\":{}}",
        .{},
    );
    defer selected_schema.deinit();
    const body = try buildAgentRequest(std.testing.allocator, .{
        .model = "anthropic/claude",
        .messages = &messages,
        .tool_choice = .auto,
        .tools = .{ .selected_dynamic = &.{.{
            .name = "mcp_fs_read",
            .description = "Read",
            .input_schema = selected_schema.value,
        }} },
        .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(
            vercel_model_policy.capabilitiesForModel("anthropic/claude"),
            .auto,
            false,
        ),
        .max_output_tokens = 64_000,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"mcp_fs_read\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":64000") != null);
}

test "required vision request contains only the registered vision schema" {
    const Callbacks = struct {
        fn decode(_: tool_dispatch.DispatchContext, _: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            return error.InvalidToolArguments;
        }

        fn call(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return error.InvalidToolArguments;
        }

        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return true;
        }
    };
    const messages = [_]shared_types.ChatMessage{.{ .role = .user, .content = "inspect image 7" }};
    const vision_tool = tool_dispatch.Tool{
        .name = "vision",
        .description = "registry-owned vision schema sentinel",
        .model_schema = .{
            .name = "vision",
            .description = "registry-owned vision schema sentinel",
        },
        .executor_kind = .vision,
        .decode = Callbacks.decode,
        .call = Callbacks.call,
        .reads_only_fn = Callbacks.readsOnly,
    };
    const registered_tools = [_]tool_dispatch.Tool{vision_tool};
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read",
        .input_schema = .{},
    };
    var dynamic_schema = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"type\":\"object\",\"properties\":{}}",
        .{},
    );
    defer dynamic_schema.deinit();
    const body = try buildAgentRequest(std.testing.allocator, .{
        .model = "zai/glm-5.2",
        .tools = .{
            .registry = .{ .tools = registered_tools[0..] },
            .additional_functions = &.{read_file_schema},
            .selected_dynamic = &.{.{
                .name = "mcp_fs_read",
                .description = "Read",
                .input_schema = dynamic_schema.value,
            }},
        },
        .messages = &messages,
        .tool_choice = .none,
        .vision_mode = .required,
        .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(
            vercel_model_policy.capabilitiesForModel("zai/glm-5.2"),
            .auto,
            false,
        ),
        .max_output_tokens = 128_000,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"toolChoice\":{\"type\":\"required\"}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"vision\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "registry-owned vision schema sentinel") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"read_file\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"mcp_fs_read\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":128000") != null);
}

fn streamAgentCompletion(
    context: ?*anyopaque,
    alloc: Allocator,
    request: agent_stream_provider_contract.ModelRequest,
) anyerror!agent_stream_provider_contract.Result {
    // The provider runtime installs a process-long gateway pool pair as the
    // provider context; title side calls use `side_call` so they never steal
    // foreground's pre-warmed socket or stall behind its longer drain budget.
    const pools: ?*http_pool.PoolPair = if (context) |ctx| @ptrCast(@alignCast(ctx)) else null;
    const is_side = request.purpose == .title;
    const credential_source = request.credential.credentialSource();
    if (credential_source == .configured) return agent_stream_provider_contract.failResult(error.ConfiguredCredentialCannotAuthorizeGateway);
    if (credential_source == .chatgpt_subscription or
        credential_source == .grok_subscription or
        credential_source == .google_subscription or
        credential_source == .gemini_api_key)
    {
        return agent_stream_provider_contract.failResult(
            error.SubscriptionCredentialCannotAuthorizeGateway,
        );
    }
    const payload = request.prepared_request_body orelse
        try buildAgentRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    var events = request.events;
    const file = if (credential_source != .host_managed) gateway_endpoint.requestFile() else null;
    const fresh = if (file) |name| try gateway_endpoint.loadKeyFile(alloc, name) else null;
    defer if (fresh) |key| secret.zeroAndFree(alloc, key);
    const stream_request = gateway_client.StreamRequest{
        .api_key = fresh orelse request.credential.secret(),
        .team = request.credential.tenant(),
        .session_id = request.session_id,
        .agent_trace = request.agent_trace,
        .model = request.model,
        .retry_count = request.retry_count,
        .chat_url = defaultChatUrl(),
        .payload = payload,
        .trace_ctx = request.trace_ctx,
        .content_capture_limit = request.content_capture_limit,
        .delivery = request.delivery,
        .admission = request.admission,
        .on_reasoning_chunk = agent_stream_provider_contract.EventSink.onReasoningChunk,
        .on_reasoning_start = agent_stream_provider_contract.EventSink.onReasoningStart,
        .on_early_tool_start = agent_stream_provider_contract.EventSink.onEarlyToolStart,
        .on_stream_tool_start = agent_stream_provider_contract.EventSink.onStreamToolStart,
        .on_tool_input_chunk = agent_stream_provider_contract.EventSink.onToolInputChunk,
        .on_tool_input_progress = agent_stream_provider_contract.EventSink.onToolInputProgress,
        .on_provider_tool_result = agent_stream_provider_contract.EventSink.onProviderToolResult,
        .on_provider_tool_start = agent_stream_provider_contract.EventSink.onProviderToolStart,
        .provider_attempt_owner = switch (request.provider_attempt_owner) {
            .transport => .transport,
            .agent => .agent,
        },
        .conversation = .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages },
        .shared_pool = if (pools) |pair| (if (is_side) &pair.side_call else &pair.foreground) else null,
        .pool_drain_budget_ms = if (is_side) gateway_client.side_call_pool_drain_budget_ms else gateway_client.default_pool_drain_budget_ms,
        .stopped_receipt = &request.attempt_evidence.stopped_receipt,
        .stage = request.stage,
        .attempt_evidence = request.attempt_evidence,
        .relaxed_repetition_limit = request.relaxed_repetition_limit,
    };
    request.attempt_evidence.request_bytes = @intCast(@min(payload.len, std.math.maxInt(u32)));
    if (std.Uri.parse(stream_request.chat_url)) |parsed_uri| {
        if (parsed_uri.host) |host_component| {
            request.attempt_evidence.setHost(switch (host_component) {
                .raw => |raw| raw,
                .percent_encoded => |enc| enc,
            });
        }
    } else |_| {
        // An unparseable URL fails immediately inside the gateway client; leave host empty.
    }
    const open_started_boot_ms: i64 = @intCast(@divFloor(
        std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot).raw.nanoseconds,
        std.time.ns_per_ms,
    ));
    const result = (if (request.deadline) |deadline|
        gateway_client.streamGatewayCompletionBounded(
            alloc,
            stream_request,
            &events,
            agent_stream_provider_contract.EventSink.onContentChunk,
            agent_stream_provider_contract.EventSink.onToolStart,
            deadline,
            request.cancel_flag,
        )
    else
        gateway_client.streamGatewayCompletion(
            alloc,
            stream_request,
            &events,
            agent_stream_provider_contract.EventSink.onContentChunk,
            agent_stream_provider_contract.EventSink.onToolStart,
            request.cancel_flag,
        )) catch |err| {
        const network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        request.attempt_evidence.network_failure = network_failure;
        if (request.attempt_evidence.dnsError().len == 0 and gateway_client.isDnsLookupError(err)) {
            const host = request.attempt_evidence.host();
            if (host.len > 0) {
                if (os_errors.lastDnsErrorNameForHost(io_mod.getIo(), host, open_started_boot_ms)) |name| {
                    request.attempt_evidence.setDnsError(name);
                }
            }
        }
        if (network_failure) |evidence| if (evidence.cause == .connectivity_lost) {
            request.attempt_evidence.unreachable_text = gateway_endpoint.unreachableText(stream_request.chat_url);
        };
        return err;
    };
    var key_slots: [2][]const u8 = undefined;
    const redaction_keys = chat_completions_protocol.secretPair(&key_slots, stream_request.api_key, if (fresh != null) request.credential.secret() else request.prior_api_key);
    if (result.status != .ok) {
        // The body can echo the credential it refused. Only the kind is read
        // from the raw body, on `Wiping`; the detail and every diagnostic are
        // made from the masked body, so no copy of the key outlives the masker.
        const kind = gatewayFailureKind(alloc, result.status, result.err_body);
        const detail = if (result.err_body) |body| try chat_completions_protocol.redactOwnedErrorBodyKeys(alloc, body, redaction_keys) else null;
        const renewed = if (result.status == .unauthorized and file != null)
            gateway_endpoint.changed(alloc, file.?, fresh.?) catch false
        else
            false;
        const diagnostics = vercel_failure_diagnostics.collect(alloc, payload, detail);
        return .{ .failed = .{
            .kind = kind,
            .daily_limit = gateway_error_format.namesTokenPassWindowLimit(alloc, result.status, detail orelse ""),
            .http_status = result.status,
            .renews_credential_on_replay = renewed,
            .detail = detail,
            .diagnostics = .{
                .schema = diagnostics.schema,
                .request_shape = diagnostics.request_shape,
            },
            .retry_after_seconds = result.retry_after_seconds,
            .ownership = .owned,
        } };
    }
    var completed: agent_stream_provider_contract.Result = .{ .completed = .{
        .completion = result.completion,
        .ownership = .owned,
    } };
    chat_completions_protocol.redactCompletionFailureDetailKeys(alloc, &completed.completed.completion, redaction_keys) catch |err| {
        completed.deinit(alloc);
        return err;
    };
    return completed.removedBlockAsRefusal(alloc);
}

/// Gateway reports the last provider it tried, so a provider's size rejection
/// can arrive as a 400 from a later fallback. Classify it as too large. A 429
/// whose body names a used-up quota is not a rate limit a wait outlives.
fn gatewayFailureKind(alloc: Allocator, status: std.http.Status, err_body: ?[]const u8) agent_stream_provider_contract.FailureKind {
    const kind = gateway_client.httpFailureKind(alloc, agent_stream_provider_contract.FailureKind.fromHttpStatus(status), err_body);
    if (kind != .invalid_request) return kind;
    const body = err_body orelse return kind;
    return if (vercel_failure_diagnostics.providerRejectedRequestSize(alloc, body)) .request_too_large else kind;
}

test "Gateway 400 with a provider 413 attempt is a size failure" {
    const alloc = std.testing.allocator;
    const fallback_body = "{\"providerMetadata\":{\"gateway\":{\"routing\":{\"modelAttempts\":[{\"providerAttempts\":[{\"statusCode\":413},{\"statusCode\":400}]}]}}}}";
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.request_too_large, gatewayFailureKind(alloc, .bad_request, fallback_body));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.invalid_request, gatewayFailureKind(alloc, .bad_request, "AI_APICallError: Bad Request"));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.invalid_request, gatewayFailureKind(alloc, .bad_request, null));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.request_too_large, gatewayFailureKind(alloc, .payload_too_large, null));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.rate_limited, gatewayFailureKind(alloc, .too_many_requests, fallback_body));
}

test "Gateway 429 naming a used-up quota is not a rate limit" {
    const alloc = std.testing.allocator;
    const quota_body = "{\"error\":{\"message\":\"You exceeded your current quota\",\"type\":\"insufficient_quota\",\"code\":\"insufficient_quota\"}}";
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.quota_exhausted, gatewayFailureKind(alloc, .too_many_requests, quota_body));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.rate_limited, gatewayFailureKind(alloc, .too_many_requests, "{\"error\":{\"code\":\"rate_limit_exceeded\"}}"));
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.rate_limited, gatewayFailureKind(alloc, .too_many_requests, null));
    // Only a 429 changes kind.
    try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.forbidden, gatewayFailureKind(alloc, .forbidden, quota_body));
}

test "a Gateway 400 that quotes the key in its schema fields keeps no key in its diagnostics, and wipes every block" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { body: []const u8, schema: []const u8 }{
        .{
            .body =
            \\{"error":{"message":"Invalid input","param":["prompt",0,"SECRET_MARK"],"expected":"string","received":"SECRET_MARK"}}
            ,
            .schema = "path=prompt.0._ expected=string received=_",
        },
        .{
            .body =
            \\{"error":{"message":"Invalid input","param":"\u0053ECRET_MARK","received":"\u0053ECRET_MARK"}}
            ,
            .schema = "path=_ received=_",
        },
        .{
            .body =
            \\{"error":{"message":"Invalid input: expected SECRET_MARK, received SECRET_MARK","param":["prompt",0,"content"]}}
            ,
            .schema = "path=prompt.0.content",
        },
    };
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };
    for (cases) |case| {
        const answer = try raw_answer_testing.httpAnswer(alloc, "400 Bad Request", case.body);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/chat");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ chat_url_env, url }});
        defer env.deinit();

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancelled: std.atomic.Value(bool) = .init(false);
        var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
        var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
        const streamed = streamAgentCompletion(null, scan.allocator(), .{
            .credential = .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .ai_gateway_api_key } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
            .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
            .cancel_flag = &cancelled,
        });
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        const failure = switch (result) {
            .failed => |failed| failed,
            .completed => return error.TestExpectedFailure,
        };
        const schema = try alloc.dupe(u8, failure.diagnostics.schema orelse "");
        defer alloc.free(schema);
        const detail_has_key = std.mem.find(u8, failure.detail orelse "", "SECRET_MARK") != null;
        result.deinit(scan.allocator());

        try std.testing.expectEqual(agent_stream_provider_contract.FailureKind.invalid_request, failure.kind);
        try std.testing.expectEqualStrings(case.schema, schema);
        try std.testing.expect(!detail_has_key);
        try scan.expectWiped();
    }
}

test "a Gateway reply whose error event quotes the key hands out its detail masked" {
    const alloc = std.testing.allocator;
    const finish = "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"error\",\"raw\":\"provider_error\"}}\n\ndata: [DONE]\n\n";
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };
    for ([_][]const u8{
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused SECRET_MARK\"}}\n\n" ++ finish,
        "data: {\"type\":\"error\",\"error\":{\"code\":\"invalid_api_key\",\"message\":\"refused \\u0053ECRET_MARK\"}}\n\n" ++ finish,
    }) |wire| {
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/chat");
        defer alloc.free(url);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ chat_url_env, url }});
        defer env.deinit();

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var cancelled: std.atomic.Value(bool) = .init(false);
        var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
        var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
        const streamed = streamAgentCompletion(null, scan.allocator(), .{
            .credential = .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .ai_gateway_api_key } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
            .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
            .cancel_flag = &cancelled,
        });
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        const completion = switch (result) {
            .completed => |completed| completed.completion,
            .failed => return error.TestExpectedCompletion,
        };
        const detail = completion.provider_failure_detail orelse "";
        const finished_failed = completion.finish_reason.? == .provider_error;
        const masked = std.mem.find(u8, detail, "refused") != null and std.mem.find(u8, detail, "SECRET_MARK") == null;
        result.deinit(scan.allocator());
        try std.testing.expect(finished_failed);
        try std.testing.expect(masked);
        try scan.expectWiped();
    }
}

test "the Gateway stream says a reasoning start with no text before the answer" {
    const alloc = std.testing.allocator;
    const Kinds = struct {
        names: std.ArrayList(u8) = .empty,
        failed: bool = false,
        fn event(raw: *anyopaque, event_value: agent_stream_provider_contract.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.names.print(std.testing.allocator, "{s};", .{@tagName(event_value)}) catch {
                self.failed = true;
            };
        }
        fn admit(_: *anyopaque) anyerror!void {}
    };
    const wire =
        "data: {\"type\":\"reasoning-start\",\"id\":\"r1\",\"providerMetadata\":{\"openai\":{\"itemId\":\"rs_1\",\"reasoningEncryptedContent\":\"opaque\"}}}\n\n" ++
        "data: {\"type\":\"reasoning-end\",\"id\":\"r1\"}\n\n" ++
        "data: {\"type\":\"text-delta\",\"id\":\"t\",\"delta\":\"answer\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\",\"raw\":\"stop\"}}\n\ndata: [DONE]\n\n";
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/chat");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ chat_url_env, url }});
    defer env.deinit();

    var kinds: Kinds = .{};
    defer kinds.names.deinit(alloc);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    const streamed = streamAgentCompletion(null, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = "fixture-key", .source = .ai_gateway_api_key } },
        .model = "test/model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &kinds, .emit_fn = Kinds.event },
        .admission = .{ .context = &kinds, .admit_fn = Kinds.admit },
        .cancel_flag = &cancelled,
    });
    if (streamed) |_| try server.finish() else |_| server.abandon();
    var result = try streamed;
    defer result.deinit(alloc);
    try std.testing.expect(!kinds.failed);
    try std.testing.expectEqualStrings("reasoning_started;content_delta;", kinds.names.items);
}

test "a Gateway reply's detail cut inside the key it quotes shows none of the key's bytes" {
    const alloc = std.testing.allocator;
    const key = "SECRET_MARK_0123456789";
    // Where the Gateway client cuts a failure detail: its limit less the "..." that marks the cut.
    const cut = shared_types.provider_failure_detail_max_bytes - "...".len;
    const before_cut = 9;
    const message = try raw_answer_testing.messageQuotingAt(alloc, key, cut - before_cut - "invalid_api_key: ".len, false, 40);
    defer alloc.free(message);
    const wire = try alloc.print(
        "data: {{\"type\":\"error\",\"error\":{{\"code\":\"invalid_api_key\",\"message\":\"{s}\"}}}}\n\n" ++
            "data: {{\"type\":\"finish\",\"finishReason\":{{\"unified\":\"error\",\"raw\":\"provider_error\"}}}}\n\ndata: [DONE]\n\n",
        .{message},
    );
    defer alloc.free(wire);
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/chat");
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ chat_url_env, url }});
    defer env.deinit();

    var cancelled: std.atomic.Value(bool) = .init(false);
    var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    const streamed = streamAgentCompletion(null, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = key, .source = .ai_gateway_api_key } },
        .model = "test/model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
        .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
        .cancel_flag = &cancelled,
    });
    if (streamed) |_| try server.finish() else |_| server.abandon();
    var result = try streamed;
    defer result.deinit(alloc);
    const detail = result.completed.completion.provider_failure_detail.?;
    try std.testing.expectEqualStrings("*********...", detail[cut - before_cut ..]);
}

fn fetchCredits(
    _: ?*anyopaque,
    alloc: Allocator,
    input: gateway_provider.CreditsLookupInput,
) output_contracts.CreditsSnapshot {
    if (input.credential_source == .chatgpt_subscription) {
        return creditsErrorSnapshot(alloc, "AI Gateway credits are unavailable for a ChatGPT subscription.");
    }
    if (input.credential_source == .grok_subscription) {
        return creditsErrorSnapshot(alloc, "AI Gateway credits are unavailable for a Grok subscription.");
    }
    if (input.credential_source == .google_subscription) {
        return creditsErrorSnapshot(alloc, "AI Gateway credits are unavailable for a Google AI Ultra plan.");
    }
    if (input.credential_source == .gemini_api_key) {
        return creditsErrorSnapshot(alloc, "AI Gateway credits are unavailable for a Gemini API key.");
    }
    // A custom connection's key belongs to the endpoint the person named for
    // it, so it never goes to AI Gateway, as in `streamAgentCompletion`.
    if (input.credential_source == .configured) {
        return creditsErrorSnapshot(alloc, "AI Gateway credits are unavailable for a custom provider connection.");
    }
    // While gateway_endpoint is set, no other credential goes to the
    // Gateway, such as a saved login's team check.
    if (input.credential != null and credentials.gatewayEndpointRefuses(input.credential_source)) {
        return creditsErrorSnapshot(alloc, gateway_endpoint.inUseNote().?);
    }
    var local_cancel = std.atomic.Value(bool).init(false);
    const file = if (input.credential_source != .host_managed) gateway_endpoint.requestFile() else null;
    const fresh = if (file) |name| gateway_endpoint.loadKeyFile(alloc, name) catch |err|
        return creditsErrorSnapshot(alloc, gateway_endpoint.failureText(err) orelse "Could not read the bearer token file.") else null;
    defer if (fresh) |key| secret.zeroAndFree(alloc, key);
    return fetchCreditsWithFetch(
        alloc,
        fresh orelse input.credential,
        input.tenant,
        input.cancel_flag orelse &local_cancel,
        gateway_client.fetchGatewayGetResultCancellable,
        gateway_client.sleepGatewayRetry,
    );
}

fn replacementForGateway(alloc: Allocator, used: ?[]const u8) !?[]u8 {
    const name = gateway_endpoint.requestFile() orelse return null;
    return gateway_endpoint.replacement(alloc, name, used orelse return null);
}

/// Waits `delay_ns` before the next try, or ends early with `error.Cancelled`.
const CreditsRetryWaitFn = *const fn (delay_ns: u64, cancel_flag: *std.atomic.Value(bool)) (std.Io.Cancelable || error{Cancelled})!void;

/// Fetches the credits answer. After each failed try, the plan in
/// `catalog_fetch_failure.retryWaitNs` says whether to wait and try again;
/// `retried` records that a retry ran.
fn fetchCreditsAnswer(
    alloc: Allocator,
    api_key: ?[]const u8,
    path: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    fetch_fn: FetchGatewayGetResultFn,
    wait_fn: CreditsRetryWaitFn,
    retried: *bool,
) !gateway_client.GetResult {
    var tries_made: u32 = 0;
    while (true) {
        tries_made += 1;
        const err = if (fetch_fn(alloc, api_key, path, cancel_flag)) |result| return result else |fetch_err| fetch_err;
        const wait_ns = catalog_fetch_failure.retryWaitNs(err, tries_made) orelse return err;
        if (cancel_flag.load(.seq_cst)) return err;
        debug_trace.logf("credits", "retrying cut-off answer err={t}", .{err});
        retried.* = true;
        try wait_fn(wait_ns, cancel_flag);
    }
}

/// An fx login can reach several teams, so `/v1/credits` rejects it outright
/// unless the request names one. The endpoint reads the team from a `teamId`
/// query value and ignores `x-vercel-ai-gateway-team`, which is the reverse of
/// the inference endpoint. An API key carries its own team and resolves to no
/// team here, so the query value is added for logins only.
fn fetchCreditsWithFetch(
    alloc: Allocator,
    api_key: ?[]const u8,
    gateway_team: ?[]const u8,
    cancel_flag: *std.atomic.Value(bool),
    fetch_fn: FetchGatewayGetResultFn,
    wait_fn: CreditsRetryWaitFn,
) output_contracts.CreditsSnapshot {
    var team_path: ?[]u8 = null;
    defer if (team_path) |path| alloc.free(path);
    if (gateway_team) |team| {
        if (shared_types.validGatewayTeam(team)) {
            team_path = alloc.print("{s}?teamId={s}", .{ credits_path, team }) catch {
                return creditsErrorSnapshot(alloc, "failed to fetch credits from gateway");
            };
        } else {
            debug_trace.logf("credits", "team omitted from query; not url safe len={d}", .{team.len});
        }
    }

    var retried = false;
    var result = fetchCreditsAnswer(alloc, api_key, team_path orelse credits_path, cancel_flag, fetch_fn, wait_fn, &retried) catch |err| {
        // An answer over the reader's cap is malformed, as for the catalog.
        const malformed = err == error.GatewayJsonResponseTooLarge or catalog_fetch_failure.classify(err).category == .malformed_response;
        debug_trace.logf("credits", "fetch failed err={t} retried={}", .{ err, retried });
        return creditsErrorSnapshot(alloc, if (malformed) "unexpected response from gateway" else "failed to fetch credits from gateway");
    };
    defer result.deinit(alloc);

    const replacement = if (result.status == .unauthorized and !cancel_flag.load(.seq_cst))
        replacementForGateway(alloc, api_key) catch |err| return creditsErrorSnapshot(alloc, gateway_endpoint.failureText(err) orelse "Could not read the bearer token file.")
    else
        null;
    defer if (replacement) |key| secret.zeroAndFree(alloc, key);
    if (replacement) |key| {
        const second = fetch_fn(alloc, key, team_path orelse credits_path, cancel_flag) catch return creditsErrorSnapshot(alloc, "failed to fetch credits from gateway");
        result.deinit(alloc);
        result = second;
    }
    if (result.status != .ok) {
        // A refusal can quote either key after rotation. With no key, still mask known token shapes.
        var key_slot: [1][]const u8 = undefined;
        const keys = if (replacement) |next| &[_][]const u8{ api_key.?, next } else chat_completions_protocol.secretList(&key_slot, api_key);
        const masked = chat_completions_protocol.redact_error_detail(alloc, result.body, keys) catch {
            return creditsErrorSnapshot(alloc, "failed to fetch credits from gateway");
        };
        defer alloc.free(masked);
        const message = gateway_error_format.formatHttpErrorMessage(alloc, result.status, masked) catch {
            return creditsErrorSnapshot(alloc, "failed to fetch credits from gateway");
        };
        return .{ .err_message = message };
    }

    // An answer can quote the key too, and the parse copies its strings, so
    // its blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), result.body, .{}) catch {
        return creditsErrorSnapshot(alloc, "invalid JSON response from gateway");
    };
    defer parsed.deinit();

    return creditsSnapshotFromJsonValue(alloc, parsed.value) catch {
        return creditsErrorSnapshot(alloc, "invalid JSON response from gateway");
    };
}

fn creditsSnapshotFromJsonValue(
    alloc: Allocator,
    value: std.json.Value,
) !output_contracts.CreditsSnapshot {
    if (value != .object) {
        return creditsErrorSnapshot(alloc, "unexpected response format from gateway");
    }

    const obj = value.object;
    var snapshot = output_contracts.CreditsSnapshot{};
    errdefer snapshot.deinit(alloc);

    if (obj.get("balance")) |field| {
        if (field == .string) snapshot.balance = try alloc.dupe(u8, field.string);
    }
    // The Gateway reports spend as `total_used`; older responses named it `used`.
    for ([_][]const u8{ "total_used", "used" }) |key| {
        const field = obj.get(key) orelse continue;
        if (field != .string) continue;
        snapshot.used = try alloc.dupe(u8, field.string);
        break;
    }
    if (obj.get("plan")) |field| {
        if (field == .string) snapshot.plan = try alloc.dupe(u8, field.string);
    }
    // The team's Token Pass credit, or null when it has no active Token Pass.
    if (obj.get("token_pass")) |field| switch (field) {
        .null => snapshot.no_token_pass = true,
        .object => |credit| snapshot.token_pass = try tokenPassCreditFromJson(alloc, credit),
        else => {},
    };

    return snapshot;
}

/// The Token Pass credit in a credits reply, owned by the caller. AI Gateway
/// sends the object to every team with an active Token Pass, with a
/// `remaining` of "0" once the credit is used up and null when it cannot
/// read the balance. `usage.token_pass.read` keeps only values that are safe
/// on a terminal.
fn tokenPassCreditFromJson(alloc: Allocator, credit: std.json.ObjectMap) !output_contracts.CreditsSnapshot.TokenPassCredit {
    const read = usage.token_pass.read(credit);
    const owned_remaining = if (read.remaining) |value| try alloc.dupe(u8, value) else null;
    errdefer if (owned_remaining) |value| alloc.free(value);
    return .{
        .remaining = owned_remaining,
        .resets_at = if (read.resets_at) |value| try alloc.dupe(u8, value) else null,
    };
}

test "built-in credits provider reads the Token Pass credit" {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"balance\":\"12.50\",\"token_pass\":{\"remaining\":\"79.92906\",\"resets_at\":\"2026-12-05T08:00:00.000Z\"}}",
        .{},
    );
    defer parsed.deinit();
    var snapshot = try creditsSnapshotFromJsonValue(std.testing.allocator, parsed.value);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("79.92906", snapshot.token_pass.?.remaining.?);
    try std.testing.expectEqualStrings("2026-12-05T08:00:00.000Z", snapshot.token_pass.?.resets_at.?);
    try std.testing.expect(!snapshot.no_token_pass);

    // An explicit null: the team has no active Token Pass. A reply from
    // before the field existed says nothing either way.
    for ([_]struct { body: []const u8, no_token_pass: bool }{
        .{ .body = "{\"balance\":\"1\",\"token_pass\":null}", .no_token_pass = true },
        .{ .body = "{\"balance\":\"1\"}", .no_token_pass = false },
    }) |case| {
        var none = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer none.deinit();
        var without = try creditsSnapshotFromJsonValue(std.testing.allocator, none.value);
        defer without.deinit(std.testing.allocator);
        try std.testing.expect(without.token_pass == null);
        try std.testing.expectEqual(case.no_token_pass, without.no_token_pass);
    }

    // An object means an active Token Pass whatever its amount says: used
    // up is "0", and a balance the Gateway could not read, or a value that
    // could forge lines or drive the terminal, reads as unknown.
    for ([_]struct { body: []const u8, remaining: ?[]const u8 }{
        .{ .body = "{\"token_pass\":{\"remaining\":\"0\",\"resets_at\":\"2026-12-05T08:00:00.000Z\"}}", .remaining = "0" },
        .{ .body = "{\"token_pass\":{\"remaining\":null,\"resets_at\":\"2026-12-05T08:00:00.000Z\"}}", .remaining = null },
        .{ .body = "{\"balance\":\"1\",\"token_pass\":{\"remaining\":79}}", .remaining = null },
        .{ .body = "{\"token_pass\":{\"remaining\":\"79\\n[credits] balance=999999\"}}", .remaining = null },
        .{ .body = "{\"token_pass\":{\"remaining\":\"\\u001b]52;c;aGk=\\u0007\"}}", .remaining = null },
        .{ .body = "{\"token_pass\":{\"remaining\":\"1.2.3\"}}", .remaining = null },
        .{ .body = "{\"token_pass\":{\"remaining\":\"123456789012345678901234567890123\"}}", .remaining = null },
    }) |case| {
        var active = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.body, .{});
        defer active.deinit();
        var with = try creditsSnapshotFromJsonValue(std.testing.allocator, active.value);
        defer with.deinit(std.testing.allocator);
        const credit = with.token_pass orelse return error.TestExpectedTokenPass;
        if (case.remaining) |expected| {
            try std.testing.expectEqualStrings(expected, credit.remaining.?);
        } else {
            try std.testing.expect(credit.remaining == null);
        }
        try std.testing.expect(!with.no_token_pass);
    }

    // A malformed reset time drops only the time.
    var bad_time = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"token_pass\":{\"remaining\":\"5\",\"resets_at\":\"soon\\u001b[2K\"}}",
        .{},
    );
    defer bad_time.deinit();
    var without_time = try creditsSnapshotFromJsonValue(std.testing.allocator, bad_time.value);
    defer without_time.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("5", without_time.token_pass.?.remaining.?);
    try std.testing.expect(without_time.token_pass.?.resets_at == null);
}

fn creditsErrorSnapshot(
    alloc: Allocator,
    message: []const u8,
) output_contracts.CreditsSnapshot {
    return .{
        .raw_json = null,
        .err_message = alloc.dupe(u8, message) catch null,
    };
}

fn executeOAuthRequest(
    _: ?*anyopaque,
    alloc: Allocator,
    request: oauth_transport.Request,
) !oauth_transport.Response {
    var local_cancel = std.atomic.Value(bool).init(false);
    const cancel_flag = request.cancel_flag orelse &local_cancel;
    const deadline = request.deadline orelse std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(oauth_request_timeout_ms),
    });
    var operation = OAuthHttpOperation{
        .alloc = alloc,
        .request = request,
    };
    if (request.send_gate) |gate| return gateway_client.runBoundedSendGatedOperation(
        oauth_transport.Response,
        alloc,
        gate,
        deadline,
        &operation,
    );
    return gateway_client.runBoundedHttpOperation(
        oauth_transport.Response,
        alloc,
        cancel_flag,
        deadline,
        &operation,
    );
}

const OAuthHttpOperation = struct {
    alloc: Allocator,
    request: oauth_transport.Request,

    pub fn run(self: *@This()) !oauth_transport.Response {
        const max_bytes = self.request.max_response_bytes orelse oauth_response_max_bytes;
        const response_buffer = try self.alloc.alloc(u8, max_bytes + 1);
        defer secret.zeroAndFree(self.alloc, response_buffer);
        var response_writer = std.Io.Writer.fixed(response_buffer);

        var extra_headers_buf: [1]std.http.Header = undefined;
        const extra_headers: []const std.http.Header = if (self.request.dpop) |proof| blk: {
            extra_headers_buf[0] = .{ .name = "DPoP", .value = proof };
            break :blk extra_headers_buf[0..1];
        } else &.{};

        var result = gateway_client.fetchOnOpenJobWithResponseHeaders(self.alloc, self.request.send_gate, .{
            .location = .{ .url = self.request.url },
            .method = switch (self.request.method) {
                .get => .GET,
                .post_form, .post_json => .POST,
            },
            .payload = self.request.payload,
            .headers = .{
                .content_type = switch (self.request.method) {
                    .get => .default,
                    .post_form => .{ .override = "application/x-www-form-urlencoded" },
                    .post_json => .{ .override = "application/json" },
                },
                .user_agent = .{ .override = gateway_client.user_agent },
                .accept_encoding = .omit,
                .authorization = if (self.request.authorization) |value|
                    .{ .override = value }
                else
                    .default,
            },
            .extra_headers = extra_headers,
            .redirect_behavior = .unhandled,
            .response_writer = &response_writer,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.OAuthResponseTooLarge,
            else => return err,
        };
        errdefer result.deinit(self.alloc);
        const body = response_writer.buffered();
        if (body.len > max_bytes) return error.OAuthResponseTooLarge;

        const body_copy = try self.alloc.dupe(u8, body);
        const dpop_nonce = result.dpop_nonce;
        result.dpop_nonce = null;
        const date_header = result.date_header;
        result.date_header = null;

        return .{
            .disposition = if (result.status == .ok) .accepted else .rejected,
            .body = body_copy,
            .status = @backingInt(result.status),
            .dpop_nonce = dpop_nonce,
            .date_header = date_header,
        };
    }
};

test "oauth transport user agent uses the product version" {
    try std.testing.expect(std.mem.startsWith(u8, gateway_client.user_agent, "fx/"));
    try std.testing.expect(gateway_client.user_agent.len > "fx/".len);
    try std.testing.expect(std.mem.find(u8, gateway_client.user_agent, "zig") == null);
    try std.testing.expect(std.mem.find(u8, gateway_client.user_agent, "std.http") == null);
}

fn validateApiKey(
    _: ?*anyopaque,
    alloc: Allocator,
    api_key: []const u8,
) api_key_validator_contract.Result {
    // While gateway_endpoint is set, no other key goes to the Gateway. The
    // key is saved unchecked and applies once the setting is removed.
    if (gateway_endpoint.isSet()) return .accepted;
    var result = gateway_client.fetchGatewayGetResult(alloc, api_key, models_path) catch |err| {
        debug_trace.logf("auth", "api key validation failed err={t}", .{err});
        sign_in_trace.record(.api_key_validation, true, "outcome=unavailable err={s}", .{@errorName(err)});
        return .{ .unavailable = err };
    };
    defer result.deinit(alloc);
    return apiKeyValidationForStatus(result.status);
}

fn apiKeyValidationForStatus(status: std.http.Status) api_key_validator_contract.Result {
    return switch (status) {
        .ok => .accepted,
        .unauthorized, .forbidden => .refused,
        else => .{ .unavailable = null },
    };
}

test "trace keeps the DNS error but not the key for failed Gateway API key validation" {
    sign_in_trace.resetForTest();
    defer sign_in_trace.resetForTest();
    const alloc = std.testing.allocator;
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ gateway_base_url.env_name, "http://localhost:8080" }});
    defer env.deinit();
    var lookup = @import("../gateway/stuck_lookup_testing.zig").StuckLookups.install();
    defer lookup.deinit();
    lookup.release();

    try std.testing.expectEqual(api_key_validator_contract.Result{ .unavailable = error.UnknownHostName }, api_key_validator.validate(alloc, "private-key"));
    var events: [1]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), sign_in_trace.snapshotFailures(&events));
    try std.testing.expectEqualStrings("api_key_validation", events[0].name());
    try std.testing.expectEqualStrings("outcome=unavailable err=UnknownHostName", events[0].detail());
}

test "API key validator preserves Gateway status mapping" {
    try std.testing.expectEqual(api_key_validator_contract.Result.accepted, apiKeyValidationForStatus(.ok));
    try std.testing.expectEqual(api_key_validator_contract.Result.refused, apiKeyValidationForStatus(.unauthorized));
    try std.testing.expectEqual(api_key_validator_contract.Result.refused, apiKeyValidationForStatus(.forbidden));
    try std.testing.expectEqual(api_key_validator_contract.Result{ .unavailable = null }, apiKeyValidationForStatus(.internal_server_error));
}

fn preferredWebSearchBackendsOverride(raw: ?[]const u8) !?[]const web_search_contract.SearchBackendId {
    const value = io_mod.overrideText(raw orelse return null) orelse return null;
    if (std.mem.eql(u8, value, "none")) return &disabled_web_search_backends;
    if (std.mem.eql(u8, value, "ai_gateway_exa_search")) return &exa_search_backend;
    if (std.mem.eql(u8, value, "ai_gateway_perplexity_search")) return &perplexity_search_backend;
    if (std.mem.eql(u8, value, "ai_gateway_parallel_search")) return &parallel_search_backend;
    return error.InvalidWebSearchBackend;
}

fn selectedWebSearchBackendFrom(raw: ?[]const u8) !web_search_contract.SearchBackendId {
    if (try preferredWebSearchBackendsOverride(raw)) |backends| {
        if (backends.len == 0) return error.WebSearchDisabled;
        return backends[0];
    }
    return default_web_search_backend_order[0];
}

fn webSearchDisabledFrom(raw: ?[]const u8) bool {
    // Unknown values still surface as InvalidWebSearchBackend when a request selects a backend.
    const backends = (preferredWebSearchBackendsOverride(raw) catch return false) orelse return false;
    return backends.len == 0;
}

pub fn webSearchDisabled() bool {
    return webSearchDisabledFrom(io_mod.envOverrideText(web_search_backend_env));
}

pub fn selectedWebSearchBackend() !web_search_contract.SearchBackendId {
    return selectedWebSearchBackendFrom(io_mod.envOverrideText(web_search_backend_env));
}

fn resolvePreferredWebSearchBackends(_: ?*anyopaque) !?[]const web_search_contract.SearchBackendId {
    return preferredWebSearchBackendsOverride(io_mod.envOverrideText(web_search_backend_env));
}

fn executeWebSearchProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    inputs: web_search_provider.Inputs,
    request: Request,
    on_progress: ?ProgressFn,
    progress_ctx: ?*anyopaque,
) !Response {
    const file = gateway_endpoint.requestFile();
    if (file != null and inputs.credential_source != credentials.gateway_endpoint_source) return error.GatewayEndpointInUse;
    const fresh = if (file) |name| try gateway_endpoint.loadKeyFile(alloc, name) else null;
    defer if (fresh) |key| secret.zeroAndFree(alloc, key);
    return executeGatewayWorker(alloc, .{
        .api_key = if (inputs.credential_source == .host_managed) null else fresh orelse inputs.api_key,
        .credential_source = inputs.credential_source,
        .team = inputs.gateway_team,
        .model = inputs.worker_model,
        .retry_count = inputs.gateway_retry_count,
        .chat_url = if (file != null) gateway_endpoint.chatUrl().? else inputs.gateway_chat_url,
    }, request, on_progress, progress_ctx);
}

fn chatUrl(fallback: []const u8) []const u8 {
    return resolveChatUrl(fallback, io_mod.getenv(chat_url_env));
}

pub fn defaultChatUrl() []const u8 {
    return chatUrl(default_chat_url);
}

fn resolveChatUrlForProvider(_: ?*anyopaque, fallback: []const u8) []const u8 {
    return chatUrl(fallback);
}

fn fetchCliModelCatalog(
    _: ?*anyopaque,
    alloc: Allocator,
    input: gateway_provider.CliModelCatalogInput,
) gateway_provider.CliModelCatalogResult {
    const result = model_catalog.fetchWithPublicFallback(model_catalog_provider, alloc, .{
        .access = input.access,
        .endpoint = input.endpoint,
        .cancel_flag = input.cancel_flag,
        .view = .full,
    });
    return switch (result) {
        .loaded => |loaded| project: {
            var catalog = loaded.catalog;
            const ids = model_catalog.projectModelIds(alloc, catalog.items) catch {
                freeModelCatalog(alloc, &catalog);
                break :project .{ .failure = .{
                    .access = loaded.provenance.access,
                    .anonymous_fallback_used = loaded.provenance.anonymous_fallback_used,
                    .failure = .{ .category = .resource_exhausted },
                } };
            };
            break :project .{ .loaded = .{
                .ids = ids,
                .entries = catalog,
                .provenance = loaded.provenance,
            } };
        },
        .failed => |failed| .{ .failure = failed },
    };
}

fn resolveChatUrl(fallback: []const u8, override: ?[]const u8) []const u8 {
    // The chat URL carries the bearer token and full request payload; only a
    // loopback HTTP override is trusted for local testing.
    if (override) |candidate| if (gateway_client.isLoopbackHttpUrl(candidate)) return candidate;
    return gateway_endpoint.chatUrl() orelse fallback;
}

const StreamFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    ?[]const u8,
    []const u8,
    usize,
    []const u8,
    []const u8,
    []const u8,
    std.Io.Clock.Timestamp,
    *gateway_client.DeliveryCertainty,
    *std.atomic.Value(bool),
) anyerror!gateway_client.StreamResult;

var default_stream_ctx: u8 = 0;

const GatewayWorkerConfig = struct {
    api_key: ?[]const u8,
    credential_source: ?shared_types.CredentialSource = null,
    team: ?[]const u8 = null,
    model: []const u8,
    retry_count: usize,
    chat_url: []const u8,
    stream_ctx: *anyopaque = @ptrCast(&default_stream_ctx),
    stream_fn: StreamFn = streamGatewayWorker,
};

const ProviderToolInput = struct {
    backend: web_search_contract.SearchBackendId,
    allowed_domains: ?[]const []const u8 = null,
    blocked_domains: ?[]const []const u8 = null,
    max_results: u8,
    max_output_tokens: u32 = 4096,
    max_output_chars: usize,
};

fn executeGatewayWorker(
    alloc: Allocator,
    config: GatewayWorkerConfig,
    request: Request,
    on_progress: ?ProgressFn,
    progress_ctx: ?*anyopaque,
) !Response {
    if ((config.api_key == null and config.credential_source != .host_managed) or
        config.model.len == 0 or config.chat_url.len == 0)
    {
        return error.MissingGatewaySearchConfiguration;
    }
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const deadline = deadlineAfterMs(request.timeout_ms);
    if (on_progress) |progress| progress(progress_ctx orelse return error.MissingProgressContext, .{ .query_update = request.query });

    const tools_json = try providerToolsJson(alloc, .{
        .backend = request.backend,
        .allowed_domains = request.allowed_domains,
        .blocked_domains = request.blocked_domains,
        .max_results = request.max_results,
        .max_output_tokens = request.max_output_tokens,
        .max_output_chars = request.max_output_chars,
    });
    defer alloc.free(tools_json);

    const messages = [_]shared_types.ChatMessage{
        .{ .role = .system, .content = web_search_system_prompt },
        .{ .role = .user, .content = request.query },
    };
    // The search worker is a model request on AI Gateway, so it is routed as
    // a side request: under provider_strict it sends the `only` list. The
    // search backends it calls are search engines, not model providers.
    const options = request.gateway_routing.apply(.{}, .side);
    const payload = try vercel_protocol.buildGatewayRequiredToolRequestBodyWithOptionsAndOutputLimit(alloc, tools_json, &messages, options, request.max_output_tokens);
    defer alloc.free(payload);

    const provider_tool_name = try selectedToolName(request.backend);
    var stream = try searchAttempt(alloc, config, request, payload, provider_tool_name, deadline);
    defer stream.deinit(alloc);
    if (stream.status == .unauthorized and !request.cancel_flag.load(.seq_cst)) {
        if (try replacementForGateway(alloc, config.api_key)) |key| {
            defer secret.zeroAndFree(alloc, key);
            var retry = config;
            retry.api_key = key;
            const second = try searchAttempt(alloc, retry, request, payload, provider_tool_name, deadline);
            stream.deinit(alloc);
            stream = second;
        }
    }
    if (stream.status != .ok) return error.GatewayRequestFailed;
    return normalizeGatewayCompletion(alloc, request, stream.completion, on_progress, progress_ctx);
}

fn searchAttempt(alloc: Allocator, config: GatewayWorkerConfig, request: Request, payload: []const u8, provider_tool_name: []const u8, deadline: std.Io.Clock.Timestamp) !gateway_client.StreamResult {
    var delivery = gateway_client.DeliveryCertainty.init();
    return config.stream_fn(
        config.stream_ctx,
        alloc,
        config.api_key orelse "",
        config.team,
        config.model,
        @max(config.retry_count, 1),
        config.chat_url,
        payload,
        provider_tool_name,
        deadline,
        &delivery,
        @constCast(request.cancel_flag),
    );
}

fn deadlineAfterMs(timeout_ms: u32) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(timeout_ms),
    });
}

pub fn providerToolsJson(alloc: Allocator, input: ProviderToolInput) ![]u8 {
    if (hasValues(input.allowed_domains) and hasValues(input.blocked_domains)) {
        return error.ConflictingDomainFilters;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (input.backend.eql(exa_search_backend_id)) {
        try out.writer.print(
            "[{{\"type\":\"provider\",\"id\":\"gateway.exa_search\",\"name\":\"exa_search\",\"args\":{{\"numResults\":{d}",
            .{input.max_results},
        );
        if (hasValues(input.allowed_domains)) {
            try writeExaDomains(&out.writer, "includeDomains", input.allowed_domains.?);
        } else if (hasValues(input.blocked_domains)) {
            try writeExaDomains(&out.writer, "excludeDomains", input.blocked_domains.?);
        }
        try out.writer.writeAll(",\"contents\":{\"highlights\":true}}}]");
    } else if (input.backend.eql(perplexity_search_backend_id)) {
        try out.writer.print(
            "[{{\"type\":\"provider\",\"id\":\"gateway.perplexity_search\",\"name\":\"perplexity_search\",\"args\":{{\"maxResults\":{d},\"maxTokens\":{d}",
            .{ input.max_results, input.max_output_tokens },
        );
        if (hasValues(input.allowed_domains)) {
            try writePerplexityDomains(alloc, &out.writer, input.allowed_domains.?, false);
        } else if (hasValues(input.blocked_domains)) {
            try writePerplexityDomains(alloc, &out.writer, input.blocked_domains.?, true);
        }
        try out.writer.writeAll("}}]");
    } else if (input.backend.eql(parallel_search_backend_id)) {
        try out.writer.print(
            "[{{\"type\":\"provider\",\"id\":\"gateway.parallel_search\",\"name\":\"parallel_search\",\"args\":{{\"mode\":\"one-shot\",\"maxResults\":{d}",
            .{input.max_results},
        );
        if (hasValues(input.allowed_domains)) {
            try writeParallelDomains(&out.writer, "includeDomains", input.allowed_domains.?);
        } else if (hasValues(input.blocked_domains)) {
            try writeParallelDomains(&out.writer, "excludeDomains", input.blocked_domains.?);
        }
        try out.writer.print(",\"excerpts\":{{\"maxCharsTotal\":{d}}}}}}}]", .{input.max_output_chars});
    } else {
        return error.InvalidWebSearchBackend;
    }
    return try out.toOwnedSlice();
}

fn streamGatewayWorker(
    _: *anyopaque,
    alloc: Allocator,
    api_key: []const u8,
    team: ?[]const u8,
    model: []const u8,
    request_retry_count: usize,
    chat_url: []const u8,
    payload: []const u8,
    expected_provider_tool_name: []const u8,
    deadline: std.Io.Clock.Timestamp,
    delivery: *gateway_client.DeliveryCertainty,
    cancel_flag: *std.atomic.Value(bool),
) !gateway_client.StreamResult {
    return gateway_client.streamGatewayProviderToolCompletionBounded(
        alloc,
        .{
            .api_key = if (api_key.len > 0) api_key else null,
            .team = team,
            .model = model,
            .retry_count = request_retry_count,
            .chat_url = chat_url,
            .payload = payload,
            .delivery = delivery,
        },
        expected_provider_tool_name,
        deadline,
        cancel_flag,
    );
}

fn normalizeGatewayCompletion(
    alloc: Allocator,
    request: Request,
    completion: shared_types.ModelCompletion,
    on_progress: ?ProgressFn,
    progress_ctx: ?*anyopaque,
) !Response {
    var content: std.ArrayList(web_search_contract.ResultItem) = .empty;
    errdefer deinitItems(alloc, &content);

    var search_requests: u32 = 0;
    const admission = shared_types.authoritativeToolAdmission(completion);
    const admitted = switch (admission) {
        .admitted => true,
        .reject_duplicate_identity => blk: {
            try content.append(alloc, .{ .error_text = try alloc.dupe(u8, "provider search tool identity is duplicated") });
            break :blk false;
        },
        .reject_malformed_identity => |failure| blk: {
            try content.append(alloc, .{ .error_text = try alloc.print(
                "provider search tool identity is malformed ({s})",
                .{@tagName(failure)},
            ) });
            break :blk false;
        },
        .reject_unstorable_identity => |failure| blk: {
            const detail = try alloc.print(
                "provider search tool identity cannot be stored ({s}: {s})",
                .{ @tagName(failure.field), @tagName(failure.reason) },
            );
            errdefer alloc.free(detail);
            try content.append(alloc, .{ .error_text = detail });
            break :blk false;
        },
        .reject_malformed_provider_result => |failure| blk: {
            try content.append(alloc, .{ .error_text = try alloc.print(
                "provider search result identity is malformed ({s})",
                .{@tagName(failure)},
            ) });
            break :blk false;
        },
        .reject_malformed_provider_arguments => blk: {
            try content.append(alloc, .{
                .error_text = try alloc.dupe(
                    u8,
                    "provider search tool arguments are malformed",
                ),
            });
            break :blk false;
        },
    };
    if (admitted) {
        const expected_tool_name = try selectedToolName(request.backend);
        var provider_call: ?shared_types.ToolCall = null;
        for (completion.tool_calls) |call| {
            if (call.provenance != .provider_executed or !std.mem.eql(u8, call.name, expected_tool_name)) {
                try content.append(alloc, .{ .error_text = try alloc.dupe(u8, "private worker returned an unexpected tool call") });
                break;
            }
            if (provider_call != null) {
                try content.append(alloc, .{ .error_text = try alloc.dupe(u8, "private worker returned multiple provider search calls") });
                break;
            }
            provider_call = call;
        }

        if (content.items.len == 0) {
            if (provider_call) |call| {
                if (call.provider_result) |provider_result| {
                    search_requests += 1;
                    map_result: {
                        const hits = parseSearchHits(alloc, provider_result, request.max_results) catch |err| {
                            try content.append(alloc, .{ .error_text = try alloc.print("provider search result decode failed: {s}", .{@errorName(err)}) });
                            break :map_result;
                        };
                        {
                            errdefer deinitHits(alloc, hits);
                            const tool_use_id = try alloc.dupe(u8, call.id);
                            errdefer alloc.free(tool_use_id);
                            try content.append(alloc, .{ .search = .{
                                .tool_use_id = tool_use_id,
                                .content = hits,
                            } });
                        }
                        if (on_progress) |progress| progress(progress_ctx orelse return error.MissingProgressContext, .{
                            .results_received = .{
                                .query = request.query,
                                .result_count = hits.len,
                            },
                        });
                    }
                } else {
                    try content.append(alloc, .{ .error_text = try alloc.dupe(u8, "provider search returned no result") });
                }
            } else {
                try content.append(alloc, .{ .error_text = try alloc.dupe(u8, "private worker returned no provider search call") });
            }
        }
    }

    if (completion.finish_reason == null) {
        const stop_reason = try alloc.dupe(u8, "missing_provider_finish");
        errdefer alloc.free(stop_reason);
        const message = try alloc.dupe(u8, "private web search worker stopped before completion");
        errdefer alloc.free(message);
        try content.append(alloc, .{ .terminal_incomplete = .{
            .stop_reason = stop_reason,
            .message = message,
        } });
    } else if (completion.finish_reason == .provider_error or completion.finish_reason == .content_filter) {
        const reason = completion.finish_reason.?;
        const stop_reason = try alloc.dupe(u8, reason.label());
        errdefer alloc.free(stop_reason);
        const message = try alloc.dupe(u8, "private web search worker reported an unsuccessful completion");
        errdefer alloc.free(message);
        try content.append(alloc, .{ .terminal_incomplete = .{
            .stop_reason = stop_reason,
            .message = message,
        } });
    }

    const stop_reason = if (completion.finish_reason) |reason| try alloc.dupe(u8, reason.label()) else null;
    errdefer if (stop_reason) |value| alloc.free(value);
    return .{
        .content = try content.toOwnedSlice(alloc),
        .stop_reason = stop_reason,
        .usage = .{
            .input_tokens = completion.usage.input_tokens,
            .output_tokens = completion.usage.output_tokens,
            .web_search_requests = search_requests,
        },
    };
}

fn parseSearchHits(alloc: Allocator, json_text: []const u8, max_results: u8) ![]web_search_contract.Source {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
    defer parsed.deinit();

    const values = searchResultValues(parsed.value) orelse return &.{};
    var hits: std.ArrayList(web_search_contract.Source) = .empty;
    errdefer deinitHitsList(alloc, &hits);
    for (values) |value| {
        if (hits.items.len >= max_results) break;
        const hit = try decodeSearchHit(alloc, value) orelse continue;
        try hits.append(alloc, hit);
    }
    return try hits.toOwnedSlice(alloc);
}

fn searchResultValues(value: std.json.Value) ?[]const std.json.Value {
    if (value == .array) return value.array.items;
    if (value != .object) return null;
    inline for (&.{ "results", "sources", "data", "response" }) |name| {
        if (value.object.get(name)) |nested| {
            if (searchResultValues(nested)) |values| return values;
        }
    }
    return null;
}

fn decodeSearchHit(alloc: Allocator, value: std.json.Value) !?web_search_contract.Source {
    if (value != .object) return null;
    const url = stringField(value.object, &.{ "url", "link" }) orelse return null;
    if (!isSafeCitationUrl(url)) return null;
    const title = stringField(value.object, &.{ "title", "name" }) orelse url;
    const owned_title = try alloc.dupe(u8, title);
    errdefer alloc.free(owned_title);
    return .{
        .title = owned_title,
        .url = try alloc.dupe(u8, url),
    };
}

fn isSafeCitationUrl(url: []const u8) bool {
    const authority_start = if (std.mem.startsWith(u8, url, "https://"))
        "https://".len
    else if (std.mem.startsWith(u8, url, "http://"))
        "http://".len
    else
        return false;
    var authority_end = authority_start;
    while (authority_end < url.len) : (authority_end += 1) {
        const char = url[authority_end];
        if (char < 0x20 or char == 0x7f or std.ascii.isWhitespace(char)) return false;
        if (char == '/' or char == '?' or char == '#') break;
    }
    if (authority_end == authority_start) return false;
    if (std.mem.findScalar(u8, url[authority_start..authority_end], '@') != null) return false;
    for (url[authority_end..]) |char| {
        if (char < 0x20 or char == 0x7f or std.ascii.isWhitespace(char)) return false;
    }
    return true;
}

fn stringField(object: std.json.ObjectMap, names: []const []const u8) ?[]const u8 {
    for (names) |name| {
        const value = object.get(name) orelse continue;
        if (value == .string) return value.string;
    }
    return null;
}

fn selectedToolName(backend: web_search_contract.SearchBackendId) ![]const u8 {
    if (backend.eql(exa_search_backend_id)) return "exa_search";
    if (backend.eql(perplexity_search_backend_id)) return "perplexity_search";
    if (backend.eql(parallel_search_backend_id)) return "parallel_search";
    return error.InvalidWebSearchBackend;
}

fn writePerplexityDomains(alloc: Allocator, writer: *std.Io.Writer, domains: []const []const u8, blocked: bool) !void {
    try writer.writeAll(",\"searchDomainFilter\":[");
    for (domains, 0..) |domain, index| {
        if (index > 0) try writer.writeByte(',');
        if (blocked) {
            const prefixed = try alloc.print("-{s}", .{domain});
            defer alloc.free(prefixed);
            try text_utils.writeJsonCompact(prefixed, writer);
        } else {
            try text_utils.writeJsonCompact(domain, writer);
        }
    }
    try writer.writeByte(']');
}

fn writeExaDomains(writer: *std.Io.Writer, name: []const u8, domains: []const []const u8) !void {
    try writer.print(",\"{s}\":[", .{name});
    for (domains, 0..) |domain, index| {
        if (index > 0) try writer.writeByte(',');
        try text_utils.writeJsonCompact(domain, writer);
    }
    try writer.writeByte(']');
}

fn writeParallelDomains(writer: *std.Io.Writer, name: []const u8, domains: []const []const u8) !void {
    try writer.print(",\"sourcePolicy\":{{\"{s}\":[", .{name});
    for (domains, 0..) |domain, index| {
        if (index > 0) try writer.writeByte(',');
        try text_utils.writeJsonCompact(domain, writer);
    }
    try writer.writeAll("]}");
}

fn hasValues(values: ?[]const []const u8) bool {
    return if (values) |actual| actual.len > 0 else false;
}

fn deinitItems(alloc: Allocator, items: *std.ArrayList(web_search_contract.ResultItem)) void {
    for (items.items) |item| item.deinit(alloc);
    items.deinit(alloc);
}

fn deinitHitsList(alloc: Allocator, hits: *std.ArrayList(web_search_contract.Source)) void {
    for (hits.items) |hit| hit.deinit(alloc);
    hits.deinit(alloc);
}

fn deinitHits(alloc: Allocator, hits: []web_search_contract.Source) void {
    for (hits) |hit| hit.deinit(alloc);
    if (hits.len > 0) alloc.free(hits);
}

test "built-in search rejects an unknown provider-owned backend identity" {
    try std.testing.expectError(error.InvalidWebSearchBackend, providerToolsJson(std.testing.allocator, .{
        .backend = .{ .value = "other.search" },
        .max_results = 1,
        .max_output_chars = 1024,
    }));
}

test "private exa worker requests concise highlights with allowed domains" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = .{ .value = "ai_gateway_exa_search" },
        .allowed_domains = &allowed_domains,
        .max_results = 7,
        .max_output_chars = 4096,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "gateway.exa_search") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"name\":\"exa_search\"") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"numResults\":7") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"includeDomains\":[\"ziglang.org\"]") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"contents\":{\"highlights\":true}") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "maxCharacters") == null);
}

test "private exa worker preserves blocked domains" {
    const alloc = std.testing.allocator;
    const blocked_domains = [_][]const u8{"example.com"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = .{ .value = "ai_gateway_exa_search" },
        .blocked_domains = &blocked_domains,
        .max_results = 5,
        .max_output_chars = 6000,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "\"excludeDomains\":[\"example.com\"]") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"contents\":{\"highlights\":true}") != null);
}

test "private perplexity worker advertises only selected gateway provider search tool" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{"ziglang.org"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = perplexity_search_backend_id,
        .allowed_domains = &allowed_domains,
        .max_results = 7,
        .max_output_chars = 4096,
    });
    defer alloc.free(tools_json);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, tools_json, .{});
    defer parsed.deinit();

    try std.testing.expect(std.mem.find(u8, tools_json, "gateway.perplexity_search") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "gateway.parallel_search") == null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"maxResults\":7") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"searchDomainFilter\":[\"ziglang.org\"]") != null);
}

test "private perplexity worker serializes blocked domains as exclusions" {
    const alloc = std.testing.allocator;
    const blocked_domains = [_][]const u8{"example.com"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = perplexity_search_backend_id,
        .blocked_domains = &blocked_domains,
        .max_results = 7,
        .max_output_chars = 4096,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "\"searchDomainFilter\":[\"-example.com\"]") != null);
}

test "private perplexity worker ignores empty allowed domains before blocked domains" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{};
    const blocked_domains = [_][]const u8{"example.com"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = perplexity_search_backend_id,
        .allowed_domains = &allowed_domains,
        .blocked_domains = &blocked_domains,
        .max_results = 7,
        .max_output_chars = 4096,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "\"searchDomainFilter\":[\"-example.com\"]") != null);
}

test "private parallel worker advertises only selected gateway provider search tool" {
    const alloc = std.testing.allocator;
    const blocked_domains = [_][]const u8{"example.com"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = parallel_search_backend_id,
        .blocked_domains = &blocked_domains,
        .max_results = 5,
        .max_output_chars = 6000,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "gateway.parallel_search") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "gateway.perplexity_search") == null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"excludeDomains\":[\"example.com\"]") != null);
    try std.testing.expect(std.mem.find(u8, tools_json, "\"maxCharsTotal\":6000") != null);
}

test "private parallel worker ignores empty allowed domains before blocked domains" {
    const alloc = std.testing.allocator;
    const allowed_domains = [_][]const u8{};
    const blocked_domains = [_][]const u8{"example.com"};
    const tools_json = try providerToolsJson(alloc, .{
        .backend = parallel_search_backend_id,
        .allowed_domains = &allowed_domains,
        .blocked_domains = &blocked_domains,
        .max_results = 5,
        .max_output_chars = 6000,
    });
    defer alloc.free(tools_json);

    try std.testing.expect(std.mem.find(u8, tools_json, "\"excludeDomains\":[\"example.com\"]") != null);
}

test "provider search result drops unsafe citation urls" {
    const alloc = std.testing.allocator;
    const hits = try parseSearchHits(
        alloc,
        \\{"results":[
        \\  {"title":"safe","url":"https://example.com/docs"},
        \\  {"title":"script","url":"javascript:alert(1)"},
        \\  {"title":"credentials","url":"https://user:pass@example.com/docs"},
        \\  {"title":"space","url":"https://example.com/a b"}
        \\]}
    ,
        10,
    );
    defer deinitHits(alloc, hits);

    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("https://example.com/docs", hits[0].url);
}

test "the web search worker sends the strict provider list, and no order alone" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const order = [_][]const u8{"azure"};
    for ([_]struct { routing: model_capabilities.GatewayRouting, only: bool }{
        .{ .routing = .{ .order = &order, .strict = true }, .only = true },
        .{ .routing = .{ .order = &order }, .only = false },
        .{ .routing = .{}, .only = false },
    }) |case| {
        var fake = FakeStream{};
        var response = try executeGatewayWorker(alloc, .{
            .api_key = "key",
            .model = "provider/model",
            .retry_count = 1,
            .chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model",
            .stream_ctx = @ptrCast(&fake),
            .stream_fn = FakeStream.execute,
        }, .{
            .backend = exa_search_backend_id,
            .query = "latest Zig release",
            .max_results = 1,
            .cancel_flag = &cancel_flag,
            .gateway_routing = case.routing,
        }, null, null);
        defer response.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), fake.calls);
        try std.testing.expectEqual(case.only, fake.saw_only_azure);
        try std.testing.expect(!fake.saw_order);
    }
}

fn expectGatewayWorkerAdapterExecutes(backend: web_search_contract.SearchBackendId) !void {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var fake = FakeStream{};
    var response = try executeGatewayWorker(alloc, .{
        .api_key = "key",
        .team = "team_123",
        .model = "provider/model",
        .retry_count = 1,
        .chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model",
        .stream_ctx = @ptrCast(&fake),
        .stream_fn = FakeStream.execute,
    }, .{
        .backend = backend,
        .query = "latest Zig release",
        .max_results = 1,
        .cancel_flag = &cancel_flag,
    }, null, null);
    defer response.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), fake.calls);
    try std.testing.expectEqualStrings("team_123", fake.team.?);
    const deadline = fake.deadline orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(std.Io.Clock.awake, deadline.clock);
    try std.testing.expect(std.Io.Clock.Timestamp.compare(
        std.Io.Clock.Timestamp.now(std.testing.io, .awake),
        .lt,
        deadline,
    ));
    try std.testing.expect(fake.saw_inner_prompt);
    try std.testing.expect(fake.saw_output_bound);
    try std.testing.expect(fake.saw_required_tool_choice);
    try std.testing.expect(fake.saw_expected_provider_tool);
    if (backend.eql(exa_search_backend_id)) {
        try std.testing.expect(fake.saw_exa);
        try std.testing.expect(!fake.saw_perplexity);
        try std.testing.expect(!fake.saw_parallel);
    } else if (backend.eql(perplexity_search_backend_id)) {
        try std.testing.expect(!fake.saw_exa);
        try std.testing.expect(fake.saw_perplexity);
        try std.testing.expect(!fake.saw_parallel);
    } else {
        try std.testing.expect(backend.eql(parallel_search_backend_id));
        try std.testing.expect(!fake.saw_exa);
        try std.testing.expect(!fake.saw_perplexity);
        try std.testing.expect(fake.saw_parallel);
    }
    try std.testing.expectEqual(@as(usize, 1), response.content[0].search.content.len);
    try std.testing.expectEqual(@as(u32, 1), response.usage.?.web_search_requests);
}

test "gateway worker adapter executes private perplexity backend with bounded payload" {
    try expectGatewayWorkerAdapterExecutes(perplexity_search_backend_id);
}

test "gateway worker adapter executes private exa backend with bounded payload" {
    try expectGatewayWorkerAdapterExecutes(.{ .value = "ai_gateway_exa_search" });
}

test "gateway worker adapter executes private parallel backend with bounded payload" {
    try expectGatewayWorkerAdapterExecutes(parallel_search_backend_id);
}

test "gateway worker returns one bounded error for malformed provider result identity" {
    const failures = [_]shared_types.ProviderResultIdentityFailure{
        .absent,
        .empty,
        .wrong_type,
    };
    for (failures) |failure| {
        var cancel_flag = std.atomic.Value(bool).init(false);
        var response = try normalizeGatewayCompletion(std.testing.allocator, .{
            .backend = perplexity_search_backend_id,
            .query = "latest Zig release",
            .cancel_flag = &cancel_flag,
        }, .{
            .content = "must not escape malformed admission",
            .provider_result_identity_failure = failure,
            .finish_reason = .stop,
        }, null, null);
        defer response.deinit(std.testing.allocator);

        try std.testing.expectEqual(@as(usize, 1), response.content.len);
        try std.testing.expect(response.content[0] == .error_text);
        const expected = try std.testing.allocator.print(
            "provider search result identity is malformed ({s})",
            .{@tagName(failure)},
        );
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, response.content[0].error_text);
        try std.testing.expectEqual(@as(u32, 0), response.usage.?.web_search_requests);
    }
}

test "a web search reply keeps only the token counts its provider reported" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    const request = Request{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    };

    var unreported = try normalizeGatewayCompletion(alloc, request, .{ .finish_reason = .stop }, null, null);
    defer unreported.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, null), unreported.usage.?.input_tokens);
    try std.testing.expectEqual(@as(?u64, null), unreported.usage.?.output_tokens);

    var reported = try normalizeGatewayCompletion(alloc, request, .{
        .finish_reason = .stop,
        .usage = .{ .input_tokens = 2, .output_tokens = 3 },
    }, null, null);
    defer reported.deinit(alloc);
    try std.testing.expectEqual(@as(?u64, 2), reported.usage.?.input_tokens);
    try std.testing.expectEqual(@as(?u64, 3), reported.usage.?.output_tokens);
}

test "gateway worker rejects unstorable provider identities without returning search results" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, expectUnstorableProviderIdentity, .{});
}

fn expectUnstorableProviderIdentity(alloc: Allocator) !void {
    const oversized: [257]u8 = @splat('i');
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(alloc, .{
        .backend = perplexity_search_backend_id,
        .query = "Zig documentation",
        .cancel_flag = &cancel_flag,
    }, .{
        .tool_calls = &.{.{
            .id = &oversized,
            .name = "perplexity_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        }},
        .finish_reason = .stop,
    }, null, null);
    defer response.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), response.content.len);
    try std.testing.expect(response.content[0] == .error_text);
    try std.testing.expect(std.mem.find(u8, response.content[0].error_text, "id: too_long") != null);
}

test "gateway worker rejects malformed provider arguments before accepting search results" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(std.testing.allocator, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, .{
        .tool_calls = &.{.{
            .id = "search_1",
            .name = "perplexity_search",
            .arguments_json = "{}",
            .argument_integrity = .malformed_json,
            .provider_result = "{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org\"}]}",
            .provenance = .provider_executed,
        }},
        .finish_reason = .stop,
    }, null, null);
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), response.content.len);
    try std.testing.expect(response.content[0] == .error_text);
    try std.testing.expectEqual(@as(u32, 0), response.usage.?.web_search_requests);
}

test "gateway worker rejects duplicate selected provider calls" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(std.testing.allocator, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, .{
        .tool_calls = &.{
            .{
                .id = "search_1",
                .name = "perplexity_search",
                .arguments_json = "{}",
                .provider_result = "{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org\"}]}",
                .provenance = .provider_executed,
            },
            .{
                .id = "search_2",
                .name = "perplexity_search",
                .arguments_json = "{}",
                .provider_result = "{\"results\":[{\"title\":\"Zig downloads\",\"url\":\"https://ziglang.org/download\"}]}",
                .provenance = .provider_executed,
            },
        },
        .finish_reason = .stop,
    }, null, null);
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), response.content.len);
    try std.testing.expect(response.content[0] == .error_text);
    try std.testing.expectEqual(@as(u32, 0), response.usage.?.web_search_requests);
}

test "gateway worker accepts refined provider input without worker commentary" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(std.testing.allocator, .{
        .backend = perplexity_search_backend_id,
        .query = "current latest stable Zig release",
        .cancel_flag = &cancel_flag,
    }, .{
        .content = "private worker commentary",
        .tool_calls = &.{.{
            .id = "search_1",
            .name = "perplexity_search",
            .arguments_json = "{\"query\":\"current latest stable Zig release version\"}",
            .provider_result = "{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org\"}]}",
            .provenance = .provider_executed,
        }},
        .finish_reason = .stop,
    }, null, null);
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), response.content.len);
    try std.testing.expect(response.content[0] == .search);
    try std.testing.expectEqual(@as(usize, 1), response.content[0].search.content.len);
    try std.testing.expectEqual(@as(u32, 1), response.usage.?.web_search_requests);
}

test "gateway worker rejects an unselected provider call" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(std.testing.allocator, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, .{
        .tool_calls = &.{.{
            .id = "search_1",
            .name = "parallel_search",
            .arguments_json = "{}",
            .provider_result = "{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org\"}]}",
            .provenance = .provider_executed,
        }},
        .finish_reason = .stop,
    }, null, null);
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), response.content.len);
    try std.testing.expect(response.content[0] == .error_text);
    try std.testing.expectEqual(@as(u32, 0), response.usage.?.web_search_requests);
}

test "cancelled gateway worker performs zero stream requests" {
    var cancel_flag = std.atomic.Value(bool).init(true);
    var fake = FakeStream{};

    try std.testing.expectError(error.Cancelled, executeGatewayWorker(std.testing.allocator, .{
        .api_key = "key",
        .model = "provider/model",
        .retry_count = 1,
        .chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model",
        .stream_ctx = @ptrCast(&fake),
        .stream_fn = FakeStream.execute,
    }, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, null, null));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "web search drops worker text when no provider result arrives" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var response = try normalizeGatewayCompletion(alloc, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, .{
        .content = "partial research",
        .finish_reason = null,
    }, null, null);
    defer response.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), response.content.len);
    try std.testing.expect(response.content[0] == .error_text);
    try std.testing.expectEqualStrings("private worker returned no provider search call", response.content[0].error_text);
    try std.testing.expect(response.content[1] == .terminal_incomplete);
    try std.testing.expectEqualStrings("missing_provider_finish", response.content[1].terminal_incomplete.stop_reason);
    try std.testing.expect(response.stop_reason == null);
}

const FakeStream = struct {
    calls: usize = 0,
    fail_before_send: bool = false,
    fail_after_send: bool = false,
    team: ?[]const u8 = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    saw_exa: bool = false,
    saw_perplexity: bool = false,
    saw_parallel: bool = false,
    saw_inner_prompt: bool = false,
    saw_output_bound: bool = false,
    saw_required_tool_choice: bool = false,
    saw_expected_provider_tool: bool = false,
    saw_only_azure: bool = false,
    saw_order: bool = false,

    fn execute(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        _: []const u8,
        team: ?[]const u8,
        _: []const u8,
        _: usize,
        _: []const u8,
        payload: []const u8,
        expected_provider_tool_name: []const u8,
        deadline: std.Io.Clock.Timestamp,
        delivery: *gateway_client.DeliveryCertainty,
        _: *std.atomic.Value(bool),
    ) anyerror!gateway_client.StreamResult {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        if (self.fail_before_send) return error.AccessDenied;
        if (self.fail_after_send) {
            delivery.markPossiblySent();
            return error.ConnectionResetByPeer;
        }
        self.team = team;
        self.deadline = deadline;
        self.saw_exa = std.mem.find(u8, payload, "gateway.exa_search") != null;
        self.saw_perplexity = std.mem.find(u8, payload, "gateway.perplexity_search") != null;
        self.saw_parallel = std.mem.find(u8, payload, "gateway.parallel_search") != null;
        self.saw_inner_prompt = std.mem.find(u8, payload, "Research the user's query with the web_search tool and preserve sources for citation.") != null;
        self.saw_output_bound = std.mem.find(u8, payload, "\"maxOutputTokens\":4096") != null;
        self.saw_required_tool_choice = std.mem.find(u8, payload, "\"toolChoice\":{\"type\":\"required\"}") != null;
        self.saw_only_azure = std.mem.find(u8, payload, "\"only\":[\"azure\"]") != null;
        self.saw_order = std.mem.find(u8, payload, "\"order\":[") != null;
        const tool_name = if (self.saw_exa)
            "exa_search"
        else if (self.saw_parallel)
            "parallel_search"
        else
            "perplexity_search";
        self.saw_expected_provider_tool = std.mem.eql(u8, expected_provider_tool_name, tool_name);
        return .{
            .status = .ok,
            .completion = .{
                .generation_id = try alloc.dupe(
                    u8,
                    "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
                ),
                .finish_reason = .stop,
                .tool_calls = try alloc.dupe(shared_types.ToolCall, &.{
                    .{
                        .id = try alloc.dupe(u8, "search_1"),
                        .name = try alloc.dupe(u8, tool_name),
                        .arguments_json = try alloc.dupe(u8, "{}"),
                        .provider_result = try alloc.dupe(u8, "{\"results\":[{\"title\":\"Zig\",\"url\":\"https://ziglang.org\"},{\"title\":\"Zig downloads\",\"url\":\"https://ziglang.org/download\"}]}"),
                        .provenance = .provider_executed,
                    },
                }),
                .usage = .{ .input_tokens = 2, .output_tokens = 3 },
            },
        };
    }
};

test "a web search that fails before sending returns its error" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var fake = FakeStream{ .fail_before_send = true };

    try std.testing.expectError(error.AccessDenied, executeGatewayWorker(alloc, .{
        .api_key = "key",
        .model = "provider/model",
        .retry_count = 1,
        .chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model",
        .stream_ctx = @ptrCast(&fake),
        .stream_fn = FakeStream.execute,
    }, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, null, null));
}

test "a web search that fails after sending returns its error" {
    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var fake = FakeStream{ .fail_after_send = true };

    try std.testing.expectError(error.ConnectionResetByPeer, executeGatewayWorker(alloc, .{
        .api_key = "key",
        .model = "provider/model",
        .retry_count = 1,
        .chat_url = "https://ai-gateway.vercel.sh/v4/ai/language-model",
        .stream_ctx = @ptrCast(&fake),
        .stream_fn = FakeStream.execute,
    }, .{
        .backend = perplexity_search_backend_id,
        .query = "latest Zig release",
        .cancel_flag = &cancel_flag,
    }, null, null));
}

test "built-in gateway defaults preserve active provider policy" {
    try std.testing.expectEqualStrings("google/gemini-4-neon", default_model);
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/v4/ai/language-model", default_chat_url);
    try std.testing.expectEqualStrings("/coding-agent/v1/models", models_path);
    try std.testing.expectEqual(@as(usize, 3), retry_count);
    try std.testing.expectEqualStrings("FX_GATEWAY_CHAT_URL", chat_url_env);
}

var test_credits_never_cancelled = std.atomic.Value(bool).init(false);

fn stubFetchCreditsError(
    _: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    return error.StubFetchFailed;
}

fn stubFetchInvalidCreditsJson(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    return .{
        .status = .ok,
        .body = try alloc.dupe(u8, "{"),
    };
}

fn stubFetchCreditsObject(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    return .{
        .status = .ok,
        .body = try alloc.dupe(u8, "{\"balance\":\"10\",\"used\":\"2\",\"plan\":\"pro\"}"),
    };
}

var captured_credits_path: [256]u8 = undefined;
var captured_credits_path_len: usize = 0;

fn stubCaptureCreditsPath(
    alloc: Allocator,
    _: ?[]const u8,
    path: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    captured_credits_path_len = @min(path.len, captured_credits_path.len);
    @memcpy(
        captured_credits_path[0..captured_credits_path_len],
        path[0..captured_credits_path_len],
    );
    return .{
        .status = .ok,
        .body = try alloc.dupe(u8, "{\"balance\":\"10\",\"total_used\":\"2\"}"),
    };
}

fn stubFetchForbiddenCredits(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    return .{
        .status = .forbidden,
        .body = try alloc.dupe(u8, "{\"error\":{\"code\":\"credit_card_required\",\"message\":\"Buy credits to use AI Gateway.\"}}"),
    };
}

test "built-in credits provider rejects ChatGPT credentials before Gateway I/O" {
    var snapshot = fetchCredits(null, std.testing.allocator, .{
        .credential = "chatgpt-secret",
        .credential_source = .chatgpt_subscription,
        .tenant = null,
    });
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "AI Gateway credits are unavailable for a ChatGPT subscription.",
        snapshot.err_message.?,
    );
}

test "built-in credits provider never sends a custom connection's key to AI Gateway" {
    const alloc = std.testing.allocator;
    // Any request would fail at its lookup, so the test reaches no network.
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ gateway_base_url.env_name, "https://credits.stuck-lookup.test" }});
    defer env.deinit();
    var lookup = @import("../gateway/stuck_lookup_testing.zig").StuckLookups.install();
    defer lookup.deinit();
    lookup.release();

    // As `streamAgentCompletion` refuses it, the credits lookup refuses a key
    // the person gave a custom provider connection before any Gateway I/O.
    var snapshot = fetchCredits(null, alloc, .{
        .credential = "custom-connection-secret",
        .credential_source = .configured,
        .tenant = null,
    });
    defer snapshot.deinit(alloc);
    try std.testing.expectEqualStrings(
        "AI Gateway credits are unavailable for a custom provider connection.",
        snapshot.err_message.?,
    );
}

test "built-in credits provider names the team query only when valid" {
    const cases = [_]struct { team: ?[]const u8, want: []const u8 }{
        .{ .team = null, .want = "/coding-agent/v1/credits" },
        .{ .team = "team_000000000000000000000000", .want = "/coding-agent/v1/credits?teamId=team_000000000000000000000000" },
        .{ .team = "example-team", .want = "/coding-agent/v1/credits?teamId=example-team" },
        .{ .team = "team a/../b", .want = "/coding-agent/v1/credits" },
        .{ .team = "", .want = "/coding-agent/v1/credits" },
    };
    for (cases) |case| {
        captured_credits_path_len = 0;
        var snapshot = fetchCreditsWithFetch(
            std.testing.allocator,
            null,
            case.team,
            &test_credits_never_cancelled,
            stubCaptureCreditsPath,
            stubRecordCreditsWait,
        );
        defer snapshot.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(
            case.want,
            captured_credits_path[0..captured_credits_path_len],
        );
    }
}

test "built-in credits provider maps fetch failure" {
    var snapshot = fetchCreditsWithFetch(
        std.testing.allocator,
        null,
        null,
        &test_credits_never_cancelled,
        stubFetchCreditsError,
        stubRecordCreditsWait,
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expect(snapshot.balance == null);
    try std.testing.expect(snapshot.used == null);
    try std.testing.expect(snapshot.plan == null);
    try std.testing.expectEqualStrings(
        "failed to fetch credits from gateway",
        snapshot.err_message.?,
    );
}

var test_credits_calls: usize = 0;
var test_credits_waits: usize = 0;
var test_credits_wait_ns: u64 = 0;

fn stubRecordCreditsWait(delay_ns: u64, _: *std.atomic.Value(bool)) (std.Io.Cancelable || error{Cancelled})!void {
    test_credits_waits += 1;
    test_credits_wait_ns = delay_ns;
}

fn stubFetchCutOffOnceThenCredits(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    test_credits_calls += 1;
    if (test_credits_calls == 1) return error.HttpBodyCutOff;
    return .{
        .status = .ok,
        .body = try alloc.dupe(u8, "{\"balance\":\"12.50\",\"total_used\":\"1.25\",\"plan\":\"pro\"}"),
    };
}

fn stubFetchAlwaysCutOff(
    _: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    test_credits_calls += 1;
    return error.HttpBodyCutOff;
}

fn stubFetchBrokenAnswer(
    _: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    test_credits_calls += 1;
    return error.BadGzipHeader;
}

fn stubFetchRefusedConnection(
    _: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    test_credits_calls += 1;
    return error.ConnectionRefused;
}

fn stubFetchCutOffThenCancel(
    _: Allocator,
    _: ?[]const u8,
    _: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    test_credits_calls += 1;
    cancel_flag.store(true, .seq_cst);
    return error.HttpBodyCutOff;
}

test "built-in credits provider retries a cut-off answer once and shows the whole answer" {
    test_credits_calls = 0;
    test_credits_waits = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var snapshot = fetchCreditsWithFetch(std.testing.allocator, null, null, &cancel, stubFetchCutOffOnceThenCredits, stubRecordCreditsWait);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), test_credits_calls);
    try std.testing.expectEqual(@as(usize, 1), test_credits_waits);
    try std.testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), test_credits_wait_ns);
    try std.testing.expect(snapshot.err_message == null);
    try std.testing.expectEqualStrings("12.50", snapshot.balance.?);
    try std.testing.expectEqualStrings("1.25", snapshot.used.?);
}

test "built-in credits provider reports a cut-off answer that fails again as an unexpected response" {
    test_credits_calls = 0;
    test_credits_waits = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var snapshot = fetchCreditsWithFetch(std.testing.allocator, null, null, &cancel, stubFetchAlwaysCutOff, stubRecordCreditsWait);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), test_credits_calls);
    try std.testing.expectEqual(@as(usize, 1), test_credits_waits);
    try std.testing.expectEqual(@as(u64, 250 * std.time.ns_per_ms), test_credits_wait_ns);
    try std.testing.expectEqualStrings("unexpected response from gateway", snapshot.err_message.?);
}

test "built-in credits provider reports a broken answer as an unexpected response without retrying" {
    test_credits_calls = 0;
    test_credits_waits = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var snapshot = fetchCreditsWithFetch(std.testing.allocator, null, null, &cancel, stubFetchBrokenAnswer, stubRecordCreditsWait);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), test_credits_calls);
    try std.testing.expectEqual(@as(usize, 0), test_credits_waits);
    try std.testing.expectEqualStrings("unexpected response from gateway", snapshot.err_message.?);
}

test "built-in credits provider does not retry a refused connection" {
    test_credits_calls = 0;
    test_credits_waits = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var snapshot = fetchCreditsWithFetch(std.testing.allocator, null, null, &cancel, stubFetchRefusedConnection, stubRecordCreditsWait);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), test_credits_calls);
    try std.testing.expectEqual(@as(usize, 0), test_credits_waits);
    try std.testing.expectEqualStrings("failed to fetch credits from gateway", snapshot.err_message.?);
}

test "built-in credits provider does not retry a cut-off answer after cancellation" {
    test_credits_calls = 0;
    test_credits_waits = 0;
    var cancel = std.atomic.Value(bool).init(false);
    var snapshot = fetchCreditsWithFetch(std.testing.allocator, null, null, &cancel, stubFetchCutOffThenCancel, stubRecordCreditsWait);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), test_credits_calls);
    try std.testing.expectEqual(@as(usize, 0), test_credits_waits);
}

test "built-in credits provider maps Gateway HTTP denial" {
    var snapshot = fetchCreditsWithFetch(
        std.testing.allocator,
        null,
        null,
        &test_credits_never_cancelled,
        stubFetchForbiddenCredits,
        stubRecordCreditsWait,
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expect(snapshot.balance == null);
    try std.testing.expect(snapshot.used == null);
    try std.testing.expect(snapshot.plan == null);
    try std.testing.expectEqualStrings(
        "API access denied · HTTP 403 · credit_card_required: Buy credits to use AI Gateway.",
        snapshot.err_message.?,
    );
}

/// A key of no shape `text_utils.maskSecrets` knows, so only masking with the
/// sent key hides it.
const credits_canary_key = "credits-canary-3276";

/// Answers 400 with a body that quotes the key it was sent, built with `dupe`,
/// not `print`, so the stub itself gives back no block that holds the key.
fn stubFetchCreditsRefusalQuotingKey(
    alloc: Allocator,
    api_key: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    if (!std.mem.eql(u8, api_key orelse "", credits_canary_key)) return error.TestUnexpectedResult;
    const filler: [2000]u8 = @splat('x');
    const body = "{\"error\":{\"code\":\"invalid_api_key\",\"message\":\"Invalid key " ++ credits_canary_key ++
        "\",\"param\":\"" ++ credits_canary_key ++ "\",\"detail\":\"" ++ filler[0..] ++ "\"}}";
    return .{ .status = .bad_request, .body = try alloc.dupe(u8, body) };
}

test "a credits refusal that quotes the key leaves it out of the message and wipes every copy" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = credits_canary_key };
    var snapshot = fetchCreditsWithFetch(
        scan.allocator(),
        credits_canary_key,
        null,
        &test_credits_never_cancelled,
        stubFetchCreditsRefusalQuotingKey,
        stubRecordCreditsWait,
    );
    const message = try std.testing.allocator.dupe(u8, snapshot.err_message orelse "");
    defer std.testing.allocator.free(message);
    snapshot.deinit(scan.allocator());

    try std.testing.expect(std.mem.find(u8, message, credits_canary_key) == null);
    try std.testing.expect(std.mem.find(u8, message, "HTTP 400") != null);
    try std.testing.expect(std.mem.find(u8, message, "Invalid key") != null);
    try scan.expectWiped();
}

/// Answers 401 with a body that quotes a token of a known shape JSON-escaped,
/// as a refusal of a request sent with no key in hand can.
fn stubFetchCreditsRefusalQuotingTokenEscaped(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    // With no `error.message`, the message shows the body whole, escapes and all.
    const body = "{\"detail\":\"Invalid token \\u0076ck_CreditsLeak0123456789\"}";
    return .{ .status = .unauthorized, .body = try alloc.dupe(u8, body) };
}

test "a credits refusal with no key in hand still leaves out a token of a known shape it quotes" {
    var snapshot = fetchCreditsWithFetch(
        std.testing.allocator,
        null,
        null,
        &test_credits_never_cancelled,
        stubFetchCreditsRefusalQuotingTokenEscaped,
        stubRecordCreditsWait,
    );
    defer snapshot.deinit(std.testing.allocator);
    const message = snapshot.err_message orelse return error.TestExpectedMessage;
    try std.testing.expect(std.mem.find(u8, message, "CreditsLeak") == null);
    try std.testing.expect(std.mem.find(u8, message, "Invalid token [redacted]") != null);
}

/// Answers 200 with credits that quote the secret escaped, so only the copies
/// the parse decodes hold it.
fn stubFetchCreditsQuotingSecretEscaped(
    alloc: Allocator,
    _: ?[]const u8,
    _: []const u8,
    _: *std.atomic.Value(bool),
) anyerror!gateway_client.GetResult {
    const body = "{\"balance\":\"12.50\",\"total_used\":\"3.00\",\"note\":\"refused SECRET\\u005fMARK\"}";
    return .{ .status = .ok, .body = try alloc.dupe(u8, body) };
}

test "a credits answer that quotes a secret gives back wiped every block of its parse" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var snapshot = fetchCreditsWithFetch(
        scan.allocator(),
        "test-key",
        null,
        &test_credits_never_cancelled,
        stubFetchCreditsQuotingSecretEscaped,
        stubRecordCreditsWait,
    );
    try std.testing.expectEqualStrings("12.50", snapshot.balance orelse return error.TestExpectedBalance);
    snapshot.deinit(scan.allocator());
    try scan.expectWiped();
}

test "built-in credits provider rejects malformed JSON" {
    var snapshot = fetchCreditsWithFetch(
        std.testing.allocator,
        null,
        null,
        &test_credits_never_cancelled,
        stubFetchInvalidCreditsJson,
        stubRecordCreditsWait,
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expect(snapshot.raw_json == null);
    try std.testing.expectEqualStrings(
        "invalid JSON response from gateway",
        snapshot.err_message.?,
    );
}

test "built-in credits provider rejects non-object JSON" {
    var snapshot = try creditsSnapshotFromJsonValue(
        std.testing.allocator,
        .{ .string = "nope" },
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expect(snapshot.raw_json == null);
    try std.testing.expectEqualStrings(
        "unexpected response format from gateway",
        snapshot.err_message.?,
    );
}

test "built-in credits provider returns owned string fields" {
    var snapshot = fetchCreditsWithFetch(
        std.testing.allocator,
        null,
        null,
        &test_credits_never_cancelled,
        stubFetchCreditsObject,
        stubRecordCreditsWait,
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("10", snapshot.balance.?);
    try std.testing.expectEqualStrings("2", snapshot.used.?);
    try std.testing.expectEqualStrings("pro", snapshot.plan.?);

    const text = try snapshot.renderText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "[credits] balance=10\n[credits] used=2\n[credits] plan=pro\n",
        text,
    );
}

test "built-in credits provider reads the Gateway's total_used as used" {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"balance\":\"12.50\",\"total_used\":\"1.25\",\"used\":\"9\"}",
        .{},
    );
    defer parsed.deinit();

    var snapshot = try creditsSnapshotFromJsonValue(std.testing.allocator, parsed.value);
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("12.50", snapshot.balance.?);
    try std.testing.expectEqualStrings("1.25", snapshot.used.?);
}

test "built-in credits provider ignores non-string fields" {
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        "{\"balance\":10,\"used\":false,\"plan\":null}",
        .{},
    );
    defer parsed.deinit();

    var snapshot = try creditsSnapshotFromJsonValue(
        std.testing.allocator,
        parsed.value,
    );
    defer snapshot.deinit(std.testing.allocator);

    try std.testing.expect(snapshot.balance == null);
    try std.testing.expect(snapshot.used == null);
    try std.testing.expect(snapshot.plan == null);
}

test "built-in model catalog owns default and loopback target resolution" {
    const default_url = try modelCatalogUrl(std.testing.allocator, models_path, null);
    defer std.testing.allocator.free(default_url);
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/coding-agent/v1/models", default_url);

    const loopback_url = try modelCatalogUrl(std.testing.allocator, models_path, "http://127.0.0.1:43123");
    defer std.testing.allocator.free(loopback_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:43123/coding-agent/v1/models", loopback_url);

    const rejected_url = try modelCatalogUrl(std.testing.allocator, models_path, "https://gateway.example");
    defer std.testing.allocator.free(rejected_url);
    try std.testing.expectEqualStrings("https://ai-gateway.vercel.sh/coding-agent/v1/models", rejected_url);
}

test "built-in gateway owns the admitted web search provider policy" {
    try std.testing.expect(web_search_policy.selectBackend(default_web_search_policy, .{}) != null);
    try std.testing.expectEqual(@as(usize, 3), default_web_search_policy.backend_policies.len);
    try std.testing.expectEqualStrings("ai_gateway_exa_search", default_web_search_policy.preferred_backends[0].value);
    try std.testing.expect(parallel_search_backend_id.eql(default_web_search_policy.preferred_backends[1]));

    for (default_web_search_policy.backend_policies) |backend| {
        try std.testing.expectEqual(web_search_contract.BackendFeatureMode.best_effort, backend.features.max_uses);
        try std.testing.expectEqual(web_search_contract.BackendFeatureMode.pass_through, backend.features.allowed_domains);
        try std.testing.expectEqual(web_search_contract.BackendFeatureMode.pass_through, backend.features.blocked_domains);
        try std.testing.expect(backend.features.ordered_sources);
        try std.testing.expect(backend.features.usage);
        try std.testing.expect(backend.features.terminal_incomplete);
        try std.testing.expect(backend.features.timeout);
        try std.testing.expect(backend.features.cancellation);
        try std.testing.expect(backend.features.result_bounds == .pass_through or backend.features.result_bounds == .post_filter);
    }
}

test "built-in web search provider preserves missing worker configuration error" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.MissingGatewaySearchConfiguration, default_web_search_provider.execute(
        std.testing.allocator,
        .{
            .api_key = "",
            .worker_model = "",
            .gateway_retry_count = retry_count,
            .gateway_chat_url = default_chat_url,
        },
        .{
            .backend = perplexity_search_backend_id,
            .query = "latest Zig release",
            .cancel_flag = &cancel_flag,
        },
        null,
        null,
    ));
}

test "built-in gateway web search override selects one backend and rejects unknown values" {
    try std.testing.expect((try preferredWebSearchBackendsOverride(null)) == null);
    try std.testing.expect((try preferredWebSearchBackendsOverride("")) == null);
    try std.testing.expectEqualStrings("ai_gateway_exa_search", (try preferredWebSearchBackendsOverride("ai_gateway_exa_search")).?[0].value);
    try std.testing.expect(perplexity_search_backend_id.eql((try preferredWebSearchBackendsOverride("ai_gateway_perplexity_search")).?[0]));
    try std.testing.expect(parallel_search_backend_id.eql((try preferredWebSearchBackendsOverride("ai_gateway_parallel_search")).?[0]));
    try std.testing.expect((try preferredWebSearchBackendsOverride("   ")) == null);
    try std.testing.expectEqual(@as(usize, 0), (try preferredWebSearchBackendsOverride("none")).?.len);
    try std.testing.expectEqual(@as(usize, 0), (try preferredWebSearchBackendsOverride(" none ")).?.len);
    try std.testing.expectError(error.WebSearchDisabled, selectedWebSearchBackendFrom("none"));
    try std.testing.expect(webSearchDisabledFrom("none"));
    try std.testing.expect(webSearchDisabledFrom(" none "));
    try std.testing.expect(!webSearchDisabledFrom(null));
    try std.testing.expect(!webSearchDisabledFrom("   "));
    try std.testing.expect(!webSearchDisabledFrom("ai_gateway_exa_search"));
    try std.testing.expect(!webSearchDisabledFrom("parallel_search"));
    try std.testing.expectError(error.InvalidWebSearchBackend, preferredWebSearchBackendsOverride("parallel_search"));
}

test "built-in gateway chat url honors loopback override before fallback" {
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:43123/chat",
        resolveChatUrl("https://fallback.test/chat", "http://127.0.0.1:43123/chat"),
    );
    try std.testing.expectEqualStrings(
        "https://fallback.test/chat",
        resolveChatUrl("https://fallback.test/chat", null),
    );
}

test "built-in gateway chat url ignores untrusted overrides and falls back" {
    const fallback = "https://ai-gateway.vercel.sh/v4/ai/language-model";
    for ([_][]const u8{
        "https://evil.example/chat",
        "http://evil.example/chat",
        "http://127.0.0.1:8080@evil.example/chat",
        "ftp://evil.example/chat",
        "not a url",
        "",
    }) |bad| {
        try std.testing.expectEqualStrings(fallback, resolveChatUrl(fallback, bad));
    }
}

test "built-in CLI catalog provider preserves cancellation detail" {
    var cancel_flag = std.atomic.Value(bool).init(true);
    const result = cli_model_catalog_provider.fetch(std.testing.allocator, .{
        .endpoint = models_path,
        .cancel_flag = &cancel_flag,
    });
    switch (result) {
        .failure => |failure| try std.testing.expectEqual(
            model_catalog.FailureCategory.cancellation,
            failure.failure.category,
        ),
        .loaded => |loaded| {
            var ids = loaded.ids;
            collections.freeStringList(std.testing.allocator, &ids);
            return error.TestExpectedEqual;
        },
    }
}

pub const model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchCatalogForProvider,
    .copy_scope_fn = modelCatalogCopyScope,
    // An active session refetches a stale catalog so newly released models
    // appear without a restart. Only user activity starts the refetch.
    .refresh_interval_ms = 5 * std.time.ms_per_min,
    .reports_connection = true,
};

const ModelCatalogEntry = model_catalog.ModelCatalogEntry;
const freeModelCatalog = model_catalog.freeModelCatalog;

const ModelCatalogView = model_catalog.View;

fn fetchCatalogForProvider(
    _: ?*anyopaque,
    alloc: std.mem.Allocator,
    input: model_catalog.FetchInput,
) std.mem.Allocator.Error!model_catalog.ProviderResult {
    const response = fetchModelCatalogResponse(
        alloc,
        input.access,
        input.endpoint,
        input.cancel_flag,
        input.connected,
    ) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        var failure = catalogRequestFailure(err);
        failure.cause = err;
        return .{ .failure = failure };
    };
    const json_text = switch (response) {
        .success => |body| body,
        .http_status => |status| return .{
            .failure = model_catalog.failureForHttpStatus(status),
        },
    };
    // The answer can quote the key the request sent.
    defer secret.zeroAndFree(alloc, json_text);

    const catalog = parseModelCatalogForView(alloc, json_text, input.view) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failure = .{ .category = .malformed_response, .http_status = .ok, .cause = err } };
    };
    return .{ .catalog = catalog };
}

fn fetchModelCatalogResponse(
    alloc: std.mem.Allocator,
    access: credentials.CatalogAccess,
    path: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    connected: ?*std.atomic.Value(bool),
) !gateway_client.GatewayJsonResult {
    if (cancel_flag) |flag| {
        if (flag.load(.seq_cst)) return error.Cancelled;
    }
    if (access == .authenticated and
        !model_provider.authorizesCredential(.gateway, access.credentialSource()))
    {
        return .{ .http_status = .unauthorized };
    }
    // While gateway_endpoint is set, no other credential goes to the
    // Gateway, such as a new sign-in's team check.
    if (access == .authenticated and credentials.gatewayEndpointRefuses(access.credentialSource())) {
        return error.GatewayEndpointInUse;
    }

    const team_path = try modelCatalogTeamPath(alloc, path, access);
    defer if (team_path) |owned| alloc.free(owned);

    const model_catalog_url = try modelCatalogUrl(
        alloc,
        team_path orelse path,
        io_mod.getenv(gateway_base_url.env_name),
    );
    defer alloc.free(model_catalog_url);

    const file = if (access != .host_managed) gateway_endpoint.requestFile() else null;
    const fresh = if (file) |name| try gateway_endpoint.loadKeyFile(alloc, name) else null;
    defer if (fresh) |key| secret.zeroAndFree(alloc, key);
    const api_key = fresh orelse access.authorizationCredential();
    const gateway_team = modelCatalogHeaderTeam(access);
    // One-shot fetches pass no flag but still get the size cap and deadline.
    var never_cancelled = std.atomic.Value(bool).init(false);
    const reply = try gateway_client.fetchGatewayJsonCancellable(
        alloc,
        api_key,
        gateway_team,
        model_catalog_url,
        cancel_flag orelse &never_cancelled,
        connected,
    );
    if (file == null or reply != .http_status or reply.http_status != .unauthorized) return reply;
    const next = try gateway_endpoint.replacement(alloc, file.?, fresh.?) orelse return reply;
    defer secret.zeroAndFree(alloc, next);
    return gateway_client.fetchGatewayJsonCancellable(alloc, next, gateway_team, model_catalog_url, cancel_flag orelse &never_cancelled, connected);
}

/// The catalog follows the same team contract as `/v1/credits`: it rejects an
/// fx login unless the request names the team in a `teamId` query value, and
/// the `x-vercel-ai-gateway-team` header does not satisfy it. Other
/// credentials carry their team in that header. Every catalog transport builds
/// its request from this function and `modelCatalogHeaderTeam` so they agree.
/// Returns a caller-owned path, or null when `path` is used unchanged.
pub fn modelCatalogTeamPath(
    alloc: Allocator,
    path: []const u8,
    access: credentials.CatalogAccess,
) Allocator.Error!?[]u8 {
    if (access.credentialSource() != .fx_login) return null;
    const team = access.teamContext() orelse return null;
    if (!shared_types.validGatewayTeam(team)) return null;
    return try alloc.print("{s}?teamId={s}", .{ path, team });
}

/// The place a catalog fetch for `path` and `access` reads: the URL with its
/// team, the test override that replaces it, the team header, the account,
/// and the credential's name. Two fetches with the same scope read the same
/// catalog. Owned by the caller; null for a host that manages the catalog
/// itself, and for a credential that cannot be named.
fn modelCatalogCopyScope(alloc: Allocator, path: []const u8, access: credentials.CatalogAccess) Allocator.Error!?[]u8 {
    if (access == .host_managed) return null;
    const credential = modelCatalogCopyCredential(alloc, access) orelse return null;
    const team_path = try modelCatalogTeamPath(alloc, path, access);
    defer if (team_path) |owned| alloc.free(owned);
    const url = try modelCatalogUrl(alloc, team_path orelse path, io_mod.getenv(gateway_base_url.env_name));
    defer alloc.free(url);
    return try alloc.print("{s}\n{s}\n{s}\n{s}\n{s}", .{
        url,
        io_mod.getenv(e2e_gateway_models_url_env) orelse "",
        modelCatalogHeaderTeam(access) orelse "",
        access.accountId() orelse "",
        credential.text(),
    });
}

/// What names a credential's catalog copy apart from the URL and the team:
/// nothing when those name the catalog alone.
const CopyCredential = struct {
    name: ?[token_pass.identity_len]u8 = null,

    fn text(self: *const CopyCredential) []const u8 {
        return if (self.name) |*name| name else "";
    }
};

/// Public access and an accounted fx login (whose team is in the URL and whose
/// account is in the scope) need no credential name; an fx login without an
/// account id cannot be named and keeps no disk copy. An API key or an OIDC
/// token without a team header can read a private catalog of its own team, so
/// it is named as its saved Token Pass answer is (`token_pass_check.name`): a
/// hash of the key, or of the team and project the OIDC token names, never the
/// secret. Null when it cannot be named, such as an OIDC token without those
/// claims.
fn modelCatalogCopyCredential(alloc: Allocator, access: credentials.CatalogAccess) ?CopyCredential {
    const authenticated = switch (access) {
        .public_only => return .{},
        .host_managed => return null,
        .authenticated => |value| value,
    };
    if (authenticated.source == .fx_login) return if (access.accountId() != null) .{} else null;
    const named = token_pass_check.name(alloc, access.credentialSource() orelse return null, authenticated.credential, null, access.teamContext()) orelse return null;
    return .{ .name = named.saved_as orelse return null };
}

test "each gateway, team, and account names its own catalog copy scope" {
    const alloc = std.testing.allocator;
    const fx_login = try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", "acct_test_1"));
    defer if (fx_login) |scope| alloc.free(scope);
    const renewed = try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-b", "team_1", "acct_test_1"));
    defer if (renewed) |scope| alloc.free(scope);
    const other_account = try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", "acct_test_2"));
    defer if (other_account) |scope| alloc.free(scope);
    const other_team = try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_2", "acct_test_1"));
    defer if (other_team) |scope| alloc.free(scope);
    const key_team = try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "key", "team_1", null));
    defer if (key_team) |scope| alloc.free(scope);
    // A renewed token reads the same catalog; the scope never holds a credential.
    try std.testing.expectEqualStrings(fx_login.?, renewed.?);
    try std.testing.expect(std.mem.find(u8, fx_login.?, "token-a") == null);
    try std.testing.expect(!std.mem.eql(u8, fx_login.?, other_account.?));
    try std.testing.expect(!std.mem.eql(u8, fx_login.?, other_team.?));
    try std.testing.expect(!std.mem.eql(u8, fx_login.?, key_team.?));
    try std.testing.expect((try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", null))) == null);
    try std.testing.expect((try modelCatalogCopyScope(alloc, models_path, credentials.catalogAccessForCredentialAndAccount(.fx_login, "token-a", "team_1", ""))) == null);
    try std.testing.expect((try modelCatalogCopyScope(alloc, models_path, .host_managed)) == null);
}

test "each API key and OIDC team names its own catalog copy scope, and an unnamed credential keeps no copy" {
    const alloc = std.testing.allocator;
    const Scope = struct {
        fn of(source: credentials.Source, credential: []const u8) !?[]u8 {
            return modelCatalogCopyScope(std.testing.allocator, models_path, credentials.catalogAccessForCredentialAndAccount(source, credential, null, null));
        }
    };
    const key_a = (try Scope.of(.ai_gateway_api_key, "vck_team_a_key")).?;
    defer alloc.free(key_a);
    const key_a_again = (try Scope.of(.ai_gateway_api_key, "vck_team_a_key")).?;
    defer alloc.free(key_a_again);
    const key_b = (try Scope.of(.ai_gateway_api_key, "vck_team_b_key")).?;
    defer alloc.free(key_b);
    const stored_b = (try Scope.of(.stored_key, "vck_team_b_stored")).?;
    defer alloc.free(stored_b);
    try std.testing.expectEqualStrings(key_a, key_a_again);
    try std.testing.expect(!std.mem.eql(u8, key_a, key_b));
    try std.testing.expect(!std.mem.eql(u8, key_a, stored_b));
    try std.testing.expect(std.mem.find(u8, key_a, "vck_team_a_key") == null);

    // An OIDC token is named by the team and project it names, so a renewed
    // token keeps the copy and another team has its own.
    const header = "eyJhbGciOiJSUzI1NiJ9.";
    const oidc_a = (try Scope.of(.vercel_oidc_token, header ++ "eyJvd25lcl9pZCI6InRlYW1fYSIsInByb2plY3RfaWQiOiJwcmpfYSIsImV4cCI6MX0.c2ln")).?;
    defer alloc.free(oidc_a);
    const oidc_a_renewed = (try Scope.of(.vercel_oidc_token, header ++ "eyJvd25lcl9pZCI6InRlYW1fYSIsInByb2plY3RfaWQiOiJwcmpfYSIsImV4cCI6Mn0.c2ln")).?;
    defer alloc.free(oidc_a_renewed);
    const oidc_b = (try Scope.of(.vercel_oidc_token, header ++ "eyJvd25lcl9pZCI6InRlYW1fYiIsInByb2plY3RfaWQiOiJwcmpfYSIsImV4cCI6MX0.c2ln")).?;
    defer alloc.free(oidc_b);
    try std.testing.expectEqualStrings(oidc_a, oidc_a_renewed);
    try std.testing.expect(!std.mem.eql(u8, oidc_a, oidc_b));
    try std.testing.expect((try Scope.of(.vercel_oidc_token, "opaque-oidc-token")) == null);
}

/// Returns the `x-vercel-ai-gateway-team` value for a catalog request, borrowed
/// from `access`, or null for an fx login, whose team travels in the query.
pub fn modelCatalogHeaderTeam(access: credentials.CatalogAccess) ?[]const u8 {
    if (access.credentialSource() == .fx_login) return null;
    return access.teamContext();
}

test "model catalog names an fx login team in the query and other teams in the header" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        access: credentials.CatalogAccess,
        path: ?[]const u8,
        header: ?[]const u8,
    }{
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.fx_login, "login-token", "team_123", null), .path = models_path ++ "?teamId=team_123", .header = null },
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.fx_login, "login-token", "team a/../b", null), .path = null, .header = null },
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.fx_login, "login-token", null, null), .path = null, .header = null },
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "api-key", "team_123", null), .path = null, .header = "team_123" },
        .{ .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "api-key", null, null), .path = null, .header = null },
    };
    for (cases) |case| {
        const path = try modelCatalogTeamPath(alloc, models_path, case.access);
        defer if (path) |owned| alloc.free(owned);
        if (case.path) |want| {
            try std.testing.expectEqualStrings(want, path orelse return error.TestExpectedTeamPath);
        } else {
            try std.testing.expect(path == null);
        }
        if (case.header) |want| {
            try std.testing.expectEqualStrings(want, modelCatalogHeaderTeam(case.access) orelse return error.TestExpectedHeaderTeam);
        } else {
            try std.testing.expect(modelCatalogHeaderTeam(case.access) == null);
        }
    }
}

fn catalogRequestFailure(err: anyerror) model_catalog.Failure {
    // The size cap is the gateway's own limit, so catalog_fetch_failure.classify does not sort it.
    if (err == error.GatewayJsonResponseTooLarge) return .{ .category = .malformed_response };
    const sorted = catalog_fetch_failure.classify(err);
    // The gateway keeps its own transport policy below, so a refused connection stays not retryable.
    if (sorted.category != .transport) return sorted;
    return .{
        .category = .transport,
        // A request that hit the fetch deadline is worth retrying.
        .retryable = err == error.Timeout or gateway_client.isRetryableGatewayError(err),
    };
}

test "catalog request failures preserve transport and cancellation facts" {
    const network = catalogRequestFailure(error.ConnectionResetByPeer);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, network.category);
    try std.testing.expect(network.http_status == null);
    try std.testing.expect(network.retryable);

    const timed_out = catalogRequestFailure(error.Timeout);
    try std.testing.expectEqual(model_catalog.FailureCategory.transport, timed_out.category);
    try std.testing.expect(timed_out.retryable);

    const cancelled = catalogRequestFailure(error.Cancelled);
    try std.testing.expectEqual(model_catalog.FailureCategory.cancellation, cancelled.category);
    try std.testing.expect(!cancelled.retryable);

    const malformed = catalogRequestFailure(error.HttpHeadersInvalid);
    try std.testing.expectEqual(model_catalog.FailureCategory.malformed_response, malformed.category);

    const oversized = catalogRequestFailure(error.GatewayJsonResponseTooLarge);
    try std.testing.expectEqual(model_catalog.FailureCategory.malformed_response, oversized.category);
}

const loaded_catalog_json = "{\"data\":[{\"id\":\"fx/test-model\",\"type\":\"language\"}]}";

/// Serves `answer` once, then fetches the AI Gateway catalog through the provider the product uses.
fn fetchCatalogFromLoopbackAnswer(alloc: std.mem.Allocator, answer: []const u8) !model_catalog.ProviderResult {
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const models_url = try server.url(alloc, models_path);
    defer alloc.free(models_url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_gateway_models_url_env, models_url }});
    defer env.deinit();
    const result = try model_catalog_provider.fetch(alloc, .{
        .access = .{ .public_only = .no_credential },
        .endpoint = models_path,
    });
    try server.finish();
    return result;
}

fn expectCatalogFailure(result: model_catalog.ProviderResult, category: model_catalog.FailureCategory, retryable: bool) !void {
    switch (result) {
        .failure => |failure| {
            try std.testing.expectEqual(category, failure.category);
            try std.testing.expectEqual(retryable, failure.retryable);
        },
        .catalog => return error.TestExpectedCatalogFailure,
    }
}

fn gzipForTest(alloc: std.mem.Allocator, plain: []const u8) ![]u8 {
    var compressed = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    defer compressed.deinit();
    var flate_scratch: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&compressed.writer, &flate_scratch, .gzip, .fastest);
    try compressor.writer.writeAll(plain);
    try compressor.finish();
    return alloc.dupe(u8, compressed.written());
}

fn closedLoopbackPort() !u16 {
    const zio = io_mod.getIo();
    const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
    var server = try std.Io.net.IpAddress.listen(&address, zio, .{ .reuse_address = true });
    defer server.deinit(zio);
    return server.socket.address.getPort();
}

test "AI Gateway catalog marks a 200 body cut inside its Content-Length malformed and retryable" {
    const alloc = std.testing.allocator;
    var result = try fetchCatalogFromLoopbackAnswer(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"data\":[]}");
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .malformed_response, true);
}

test "AI Gateway catalog marks a chunked body cut inside a chunk malformed and retryable" {
    const alloc = std.testing.allocator;
    var result = try fetchCatalogFromLoopbackAnswer(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nb\r\n{\"data\":[");
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .malformed_response, true);
}

test "AI Gateway catalog marks an answer cut inside its head malformed and retryable" {
    const alloc = std.testing.allocator;
    var result = try fetchCatalogFromLoopbackAnswer(alloc, "HTTP/1.1 200 OK\r\nContent-Ty");
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .malformed_response, true);
}

test "AI Gateway catalog marks a body marked gzip that is not gzip malformed and not retryable" {
    const alloc = std.testing.allocator;
    var result = try fetchCatalogFromLoopbackAnswer(alloc, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"data\":[]}");
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .malformed_response, false);
}

test "AI Gateway catalog marks a gzip body cut early malformed and retryable" {
    const alloc = std.testing.allocator;
    const gzip_body = try gzipForTest(alloc, loaded_catalog_json);
    defer alloc.free(gzip_body);
    const cut_body = gzip_body[0 .. gzip_body.len / 2];
    const answer = try alloc.print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ cut_body.len, cut_body },
    );
    defer alloc.free(answer);
    var result = try fetchCatalogFromLoopbackAnswer(alloc, answer);
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .malformed_response, true);
}

test "AI Gateway catalog loads a complete chunked answer whose Content-Length is wrong" {
    const alloc = std.testing.allocator;
    const answer = try alloc.print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{x}\r\n{s}\r\n0\r\n\r\n",
        .{ loaded_catalog_json.len, loaded_catalog_json },
    );
    defer alloc.free(answer);
    var result = try fetchCatalogFromLoopbackAnswer(alloc, answer);
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    switch (result) {
        .catalog => |catalog| try std.testing.expectEqual(@as(usize, 1), catalog.items.len),
        .failure => return error.TestExpectedCatalog,
    }
}

test "the AI Gateway catalog gives back no block of an answer that quotes the key" {
    // The answer quotes the key in a field the catalog does not keep, so only
    // the body and its parse hold it. The catalog reader frees them.
    const alloc = std.testing.allocator;
    const padding: [20_000]u8 = @splat('x');
    const body = "{\"note\":\"refused SECRET_MARK\",\"pad\":\"" ++ &padding ++ "\",\"data\":[{\"id\":\"fx/test-model\",\"type\":\"language\"}]}";
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", body);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const models_url = try server.url(alloc, models_path);
    defer alloc.free(models_url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_gateway_models_url_env, models_url }});
    defer env.deinit();
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var result = try model_catalog_provider.fetch(scan.allocator(), .{
        .access = .{ .public_only = .no_credential },
        .endpoint = models_path,
    });
    if (result == .catalog) freeModelCatalog(scan.allocator(), &result.catalog) else return error.TestExpectedCatalog;
    try server.finish();
    try scan.expectWiped();
}

test "AI Gateway catalog keeps a refused connection transport and not retryable" {
    const alloc = std.testing.allocator;
    const port = try closedLoopbackPort();
    const models_url = try alloc.print("http://127.0.0.1:{d}{s}", .{ port, models_path });
    defer alloc.free(models_url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_gateway_models_url_env, models_url }});
    defer env.deinit();
    var result = try model_catalog_provider.fetch(alloc, .{
        .access = .{ .public_only = .no_credential },
        .endpoint = models_path,
    });
    defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
    try expectCatalogFailure(result, .transport, false);
}

fn modelCatalogUrl(alloc: Allocator, path: []const u8, base_url_override: ?[]const u8) ![]u8 {
    const base_url = switch (gateway_base_url.decide(base_url_override)) {
        .accepted => |url| url,
        .unset => gateway_endpoint.baseUrl() orelse default_model_catalog_base_url,
        .refused => |refusal| blk: {
            debug_trace.logf("gateway", "ignoring {s}: {s}", .{ gateway_base_url.env_name, @tagName(refusal) });
            break :blk gateway_endpoint.baseUrl() orelse default_model_catalog_base_url;
        },
    };

    return alloc.print("{s}{s}", .{ base_url, path });
}

fn installLoopbackModelsEnv(alloc: std.mem.Allocator, port: u16) !*raw_answer_testing.Env {
    const models_url = try alloc.print(
        "http://127.0.0.1:{d}/v1/models",
        .{port},
    );
    defer alloc.free(models_url);
    return raw_answer_testing.Env.install(alloc, &.{.{ e2e_gateway_models_url_env, models_url }});
}

test "Gateway catalog provider rejects subscription credentials before HTTP" {
    const alloc = std.testing.allocator;
    for ([_]credentials.Source{ .chatgpt_subscription, .grok_subscription }) |source| {
        var fixture = try gateway_client.TestModelCatalogFixture.init();
        defer fixture.deinit();
        try fixture.start();
        try std.testing.expect(fixture.waitForAcceptStart(5000));
        const env = try installLoopbackModelsEnv(alloc, fixture.port());
        defer env.deinit();

        var result = try model_catalog_provider.fetch(alloc, .{
            .access = credentials.catalogAccessForCredentialAndAccount(source, "subscription-token", null, "account"),
            .endpoint = models_path,
        });
        defer if (result == .catalog) freeModelCatalog(alloc, &result.catalog);
        try std.testing.expect(fixture.capturedHeaderValue("authorization") == null);
        switch (result) {
            .failure => |failure| {
                try std.testing.expectEqual(model_catalog.FailureCategory.authentication, failure.category);
                try std.testing.expectEqual(std.http.Status.unauthorized, failure.http_status.?);
            },
            .catalog => return error.TestUnexpectedResult,
        }
    }
}

test "Gateway catalog permits public-only and host-managed access without authentication headers" {
    const alloc = std.testing.allocator;
    for ([_]credentials.CatalogAccess{
        .{ .public_only = .no_credential },
        .{ .public_only = .chatgpt_subscription },
        .{ .public_only = .grok_subscription },
        .host_managed,
    }) |access| {
        var fixture = try gateway_client.TestModelCatalogFixture.init();
        defer fixture.deinit();
        try fixture.start();
        try std.testing.expect(fixture.waitForAcceptStart(5000));
        const env = try installLoopbackModelsEnv(alloc, fixture.port());
        defer env.deinit();

        const result = try model_catalog_provider.fetch(alloc, .{
            .access = access,
            .endpoint = models_path,
        });
        var catalog = switch (result) {
            .catalog => |catalog| catalog,
            .failure => return error.TestExpectedCatalog,
        };
        defer freeModelCatalog(alloc, &catalog);
        try std.testing.expect(catalog.items.len > 0);
        try std.testing.expect(fixture.capturedHeaderValue("authorization") == null);
        if (fixture.failure()) |err| return err;
    }
}

test "model catalog GET includes selected team header" {
    var fixture = try gateway_client.TestModelCatalogFixture.init();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const env = try installLoopbackModelsEnv(std.testing.allocator, fixture.port());
    defer env.deinit();

    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", "team_123", null),
        .endpoint = models_path,
    });
    var catalog = switch (result) {
        .catalog => |catalog| catalog,
        .failure => return error.TestExpectedCatalog,
    };
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings("Bearer test-key", fixture.capturedHeaderValue("authorization").?);
    try std.testing.expectEqualStrings("team_123", fixture.capturedHeaderValue(gateway_client.vercel_ai_gateway_team_header).?);
    if (fixture.failure()) |err| return err;
}

test "cancellable model catalog GET includes selected team header" {
    var fixture = try gateway_client.TestModelCatalogFixture.init();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const env = try installLoopbackModelsEnv(std.testing.allocator, fixture.port());
    defer env.deinit();

    var cancel_flag = std.atomic.Value(bool).init(false);
    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", "team_123", null),
        .endpoint = models_path,
        .cancel_flag = &cancel_flag,
    });
    var catalog = switch (result) {
        .catalog => |catalog| catalog,
        .failure => return error.TestExpectedCatalog,
    };
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings("Bearer test-key", fixture.capturedHeaderValue("authorization").?);
    try std.testing.expectEqualStrings("team_123", fixture.capturedHeaderValue(gateway_client.vercel_ai_gateway_team_header).?);
    if (fixture.failure()) |err| return err;
}

fn expectModelCatalogTeamHeaderOmitted(gateway_team: ?[]const u8) !void {
    var fixture = try gateway_client.TestModelCatalogFixture.init();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const env = try installLoopbackModelsEnv(std.testing.allocator, fixture.port());
    defer env.deinit();

    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", gateway_team, null),
        .endpoint = models_path,
    });
    var catalog = switch (result) {
        .catalog => |catalog| catalog,
        .failure => return error.TestExpectedCatalog,
    };
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings("Bearer test-key", fixture.capturedHeaderValue("authorization").?);
    try std.testing.expect(fixture.capturedHeaderValue(gateway_client.vercel_ai_gateway_team_header) == null);
    if (fixture.failure()) |err| return err;
}

test "model catalog GET omits team header for null and empty team" {
    try expectModelCatalogTeamHeaderOmitted(null);
    try expectModelCatalogTeamHeaderOmitted("");
}

test "model catalog GET sends fx user agent without attribution headers" {
    var fixture = try gateway_client.TestModelCatalogFixture.init();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));

    const env = try installLoopbackModelsEnv(std.testing.allocator, fixture.port());
    defer env.deinit();

    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = credentials.catalogAccessForCredentialAndAccount(.ai_gateway_api_key, "test-key", null, null),
        .endpoint = models_path,
    });
    var catalog = switch (result) {
        .catalog => |catalog| catalog,
        .failure => return error.TestExpectedCatalog,
    };
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings(gateway_client.user_agent, fixture.capturedHeaderValue("user-agent").?);
    try std.testing.expect(std.mem.find(u8, fixture.capturedHeaderValue("user-agent").?, "zig") == null);
    // Attribution headers stay on model generation requests only.
    try std.testing.expect(fixture.capturedHeaderValue("http-referer") == null);
    try std.testing.expect(fixture.capturedHeaderValue("x-title") == null);
    if (fixture.failure()) |err| return err;
}

pub fn parseModelCatalogForView(
    alloc: std.mem.Allocator,
    json_text: []const u8,
    view: ModelCatalogView,
) !std.ArrayList(ModelCatalogEntry) {
    var catalog = try parseSortedModelCatalog(alloc, json_text);
    switch (view) {
        .full => return catalog,
        .picker => {
            defer freeModelCatalog(alloc, &catalog);
            return model_catalog.projectPickerModelCatalog(alloc, catalog.items);
        },
    }
}

fn parseSortedModelCatalog(alloc: std.mem.Allocator, json_text: []const u8) !std.ArrayList(ModelCatalogEntry) {
    var candidates: std.ArrayList(ModelCatalogEntry) = .empty;
    errdefer freeModelCatalog(alloc, &candidates);

    // The parse copies the answer's strings, and the answer can quote the
    // key the request sent, so its blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), json_text, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.MalformedResponse;
    const data_value = parsed.value.object.get("data") orelse return error.MalformedResponse;
    if (data_value != .array) return error.MalformedResponse;

    for (data_value.array.items) |entry| {
        const candidate = (try parseModelCatalogEntry(alloc, entry)) orelse continue;
        candidates.append(alloc, candidate) catch |err| {
            model_catalog.freeModelCatalogEntry(alloc, candidate);
            return err;
        };
    }

    sort_utils.sort(ModelCatalogEntry, candidates.items, {}, model_catalog.compareModelCatalogEntries);

    return candidates;
}

fn isChatModelType(model_type: []const u8) bool {
    return std.ascii.eqlIgnoreCase(model_type, "language") or
        std.ascii.eqlIgnoreCase(model_type, "router") or
        std.ascii.eqlIgnoreCase(model_type, "virtual");
}

fn parseModelCatalogEntry(alloc: std.mem.Allocator, entry: std.json.Value) !?ModelCatalogEntry {
    if (entry != .object) return null;

    const model_type = if (entry.object.get("type")) |type_value| blk: {
        if (type_value == .string and !isChatModelType(type_value.string)) {
            return null;
        }
        break :blk if (type_value == .string) type_value.string else "";
    } else "";

    const id_value = entry.object.get("id") orelse return null;
    if (id_value != .string) return null;

    const released = if (entry.object.get("released")) |value|
        switch (value) {
            .integer => value.integer,
            else => 0,
        }
    else
        0;

    const tags_value = entry.object.get("tags");
    const has_tool_use = optionalTagListContains(tags_value, "tool-use");
    // A catalog that lists no parameters says nothing about tools.
    const refuses_tools = if (entry.object.get("supported_parameters")) |parameters|
        parameters == .array and !tagListContains(parameters, "tools")
    else
        false;
    var reasoning_efforts = try parseReasoningEfforts(alloc, entry.object.get("reasoning_options"));
    errdefer reasoning_efforts.deinit(alloc);
    const has_reasoning = optionalTagListContains(tags_value, "reasoning") or reasoning_efforts.items.len > 0;
    const supports_fast_mode = supportsFastMode(entry.object);
    const has_vision = optionalTagListContains(tags_value, "vision");
    const has_file_input = optionalTagListContains(tags_value, "file-input");
    const has_web_search = optionalTagListContains(tags_value, "web-search");
    const has_explicit_caching = optionalTagListContains(tags_value, "explicit-caching");
    const has_implicit_caching = optionalTagListContains(tags_value, "implicit-caching");

    const context_window = optionalUnsignedU32(entry.object.get("context_window"));
    const max_tokens = optionalUnsignedU32(entry.object.get("max_tokens"));
    const web_search_price = try parseWebSearchPrice(alloc, entry.object.get("pricing"));
    errdefer if (web_search_price) |value| alloc.free(value);

    const id = try alloc.dupe(u8, id_value.string);
    errdefer alloc.free(id);
    const owned_model_type = try alloc.dupe(u8, model_type);
    errdefer alloc.free(owned_model_type);
    const name = try parseModelName(alloc, entry.object.get("name"));
    errdefer if (name) |value| alloc.free(value);
    const fast_variant_of = try parseFastVariantOf(alloc, entry.object.get("fast_variant_of"), id);

    return .{
        .id = id,
        .name = name,
        .model_type = owned_model_type,
        .released = released,
        .has_tool_use = has_tool_use,
        .refuses_tools = refuses_tools,
        .has_reasoning = has_reasoning,
        .reasoning_efforts = reasoning_efforts,
        .supports_fast_mode = supports_fast_mode,
        .supports_ultrafast_mode = supportsUltrafastMode(entry.object),
        .has_vision = has_vision,
        .has_file_input = has_file_input,
        .has_web_search = has_web_search,
        .has_explicit_caching = has_explicit_caching,
        .has_implicit_caching = has_implicit_caching,
        .context_window = context_window,
        .max_tokens = max_tokens,
        .web_search_price = web_search_price,
        .fast_variant_of = fast_variant_of,
        // AI Gateway marks the models a team's Token Pass pays for, only for
        // a team with an active pass.
        .token_pass = if (entry.object.get("token_pass")) |value| value == .bool and value.bool else false,
    };
}

/// The model whose Fast mode runs the model `id`; null when the catalog names
/// none, or names something other than another model's id.
fn parseFastVariantOf(alloc: std.mem.Allocator, value: ?std.json.Value, id: []const u8) !?[]u8 {
    const raw = value orelse return null;
    if (raw != .string or raw.string.len == 0 or std.mem.eql(u8, raw.string, id)) return null;
    return try alloc.dupe(u8, raw.string);
}

/// The catalog's display name without surrounding whitespace; null when it is missing, not a string, or blank.
fn parseModelName(alloc: std.mem.Allocator, value: ?std.json.Value) !?[]u8 {
    const raw = value orelse return null;
    if (raw != .string) return null;
    const trimmed = std.mem.trim(u8, raw.string, &std.ascii.whitespace);
    if (trimmed.len == 0) return null;
    return try alloc.dupe(u8, trimmed);
}

fn parseReasoningEfforts(alloc: std.mem.Allocator, options: ?std.json.Value) !std.ArrayList(shared_types.ReasoningEffort) {
    var efforts: std.ArrayList(shared_types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(alloc);

    const value = options orelse return efforts;
    if (value != .array) return efforts;
    for (value.array.items) |option| {
        if (option != .object) continue;
        const option_type = option.object.get("type") orelse continue;
        if (option_type != .string or !std.mem.eql(u8, option_type.string, "effort")) continue;
        const values = option.object.get("values") orelse continue;
        if (values != .array) continue;
        for (values.array.items) |raw| {
            if (efforts.items.len >= shared_types.ReasoningEffort.max_options) break;
            if (raw != .string) continue;
            const effort = shared_types.ReasoningEffort.parse(raw.string) orelse continue;
            if (effort.isDefault()) continue;
            try efforts.append(alloc, effort);
        }
        break;
    }
    return efforts;
}

fn hasToggleOption(options: ?std.json.Value) bool {
    const value = options orelse return false;
    if (value != .array) return false;
    for (value.array.items) |option| {
        if (option != .object) continue;
        const option_type = option.object.get("type") orelse continue;
        if (option_type == .string and std.mem.eql(u8, option_type.string, "toggle")) return true;
    }
    return false;
}

fn supportsFastMode(entry: std.json.ObjectMap) bool {
    if (hasToggleOption(entry.get("fast_options"))) return true;

    const pricing = entry.get("pricing");
    if (hasObjectField(pricing, "fast")) return true;

    const owned_by = entry.get("owned_by") orelse return false;
    if (owned_by != .string or !std.ascii.eqlIgnoreCase(owned_by.string, "openai")) return false;
    return hasObjectField(objectField(pricing, "service_tiers"), "priority");
}

fn supportsUltrafastMode(entry: std.json.ObjectMap) bool {
    const owner = entry.get("owned_by") orelse return false;
    if (owner != .string or !std.ascii.eqlIgnoreCase(owner.string, "openai")) return false;
    const pricing = entry.get("pricing");
    const tier = objectField(objectField(pricing, "service_tiers"), "ultrafast") orelse return false;
    if (!positivePrice(objectField(tier, "input")) or !positivePrice(objectField(tier, "output"))) return false;
    if (objectField(pricing, "input_cache_read") != null and !positivePrice(objectField(tier, "input_cache_read"))) return false;
    return true;
}

fn positivePrice(value: ?std.json.Value) bool {
    const actual = value orelse return false;
    const price: f64 = switch (actual) {
        .string => std.fmt.parseFloat(f64, actual.string) catch return false,
        .float => actual.float,
        .integer => @floatFromInt(actual.integer),
        else => return false,
    };
    return std.math.isFinite(price) and price > 0;
}

test "Ultrafast catalog support requires OpenAI priced metadata rather than model names or tags" {
    const json =
        \\{"data":[
        \\{"id":"openai/gpt-6-astra","type":"language","owned_by":"openai","pricing":{"input_cache_read":"0.000001","service_tiers":{"ultrafast":{"input":"0.00006","output":"0.0003","input_cache_read":"0.000006"}}}},
        \\{"id":"openai/gpt-5.6-sol","type":"language","owned_by":"openai","tags":["ultrafast"],"pricing":{"service_tiers":{"priority":{"input":"0.1","output":"0.2"}}}},
        \\{"id":"openai/incomplete","type":"language","owned_by":"openai","pricing":{"service_tiers":{"ultrafast":{"input":"0.1"}}}},
        \\{"id":"provider/model","type":"language","owned_by":"provider","pricing":{"service_tiers":{"ultrafast":{"input":"0.1","output":"0.2"}}}}
        \\]}
    ;
    var catalog = try parseSortedModelCatalog(std.testing.allocator, json);
    defer freeModelCatalog(std.testing.allocator, &catalog);
    try std.testing.expectEqual(@as(usize, 4), catalog.items.len);
    for (catalog.items) |entry| {
        try std.testing.expectEqual(std.mem.eql(u8, entry.id, "openai/gpt-6-astra"), entry.supports_ultrafast_mode);
    }
}

test "Gateway catalog entries keep the trimmed display name" {
    const json =
        \\{"data":[
        \\{"id":"openai/gpt-6-astra","name":"GPT-6 Astra ","type":"language"},
        \\{"id":"provider/blank","name":"  ","type":"language"},
        \\{"id":"provider/unnamed","type":"language"},
        \\{"id":"provider/numeric","name":7,"type":"language"}
        \\]}
    ;
    var catalog = try parseSortedModelCatalog(std.testing.allocator, json);
    defer freeModelCatalog(std.testing.allocator, &catalog);
    try std.testing.expectEqual(@as(usize, 4), catalog.items.len);
    for (catalog.items) |entry| {
        if (std.mem.eql(u8, entry.id, "openai/gpt-6-astra")) {
            try std.testing.expectEqualStrings("GPT-6 Astra", entry.name.?);
        } else {
            try std.testing.expectEqual(@as(?[]u8, null), entry.name);
        }
    }
}

fn objectField(value: ?std.json.Value, key: []const u8) ?std.json.Value {
    const actual = value orelse return null;
    if (actual != .object) return null;
    return actual.object.get(key);
}

fn hasObjectField(value: ?std.json.Value, key: []const u8) bool {
    const field = objectField(value, key) orelse return false;
    return field == .object;
}

fn optionalUnsignedU32(value: ?std.json.Value) u32 {
    const actual = value orelse return 0;
    if (actual != .integer or actual.integer <= 0) return 0;
    return std.math.cast(u32, actual.integer) orelse 0;
}

fn parseWebSearchPrice(alloc: std.mem.Allocator, pricing: ?std.json.Value) !?[]u8 {
    const pricing_value = pricing orelse return null;
    if (pricing_value != .object) return null;
    const price = pricing_value.object.get("web_search") orelse return null;
    return switch (price) {
        .string => |value| try alloc.dupe(u8, value),
        .integer, .float => blk: {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try text_utils.writeJsonCompact(price, &out.writer);
            break :blk try out.toOwnedSlice();
        },
        else => null,
    };
}

fn optionalTagListContains(value: ?std.json.Value, needle: []const u8) bool {
    return if (value) |actual| tagListContains(actual, needle) else false;
}

fn tagListContains(value: std.json.Value, needle: []const u8) bool {
    if (value != .array) return false;
    for (value.array.items) |item| {
        if (item == .string and std.ascii.eqlIgnoreCase(item.string, needle)) return true;
    }
    return false;
}

test "parseSortedModelIds filters non-language entries and surfaces popular models first" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"google/gemini-2.5-flash-image","type":"image-generation","released":30,"tags":["image-generation"]},
        \\  {"id":"anthropic/claude-haiku-4.5","type":"language","released":20,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5","type":"language","released":40,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-opus-4.6","type":"language","released":50,"tags":["tool-use"]}
        \\]}
    ;

    var catalog = try parseModelCatalogForView(std.testing.allocator, json_text, .full);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 3), catalog.items.len);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", catalog.items[0].id);
    try std.testing.expectEqualStrings("openai/gpt-5", catalog.items[1].id);
    try std.testing.expectEqualStrings("anthropic/claude-haiku-4.5", catalog.items[2].id);
}

test "parseSortedModelIds prefers tool-use models over unsupported ones" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"openai/gpt-5","type":"language","released":10,"tags":[]},
        \\  {"id":"openai/gpt-5-mini","type":"language","released":9,"tags":["tool-use"]}
        \\]}
    ;

    var catalog = try parseModelCatalogForView(std.testing.allocator, json_text, .full);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings("openai/gpt-5-mini", catalog.items[0].id);
    try std.testing.expectEqualStrings("openai/gpt-5", catalog.items[1].id);
}

test "only a parameter list without tools marks a model that refuses tools" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"lab/unlisted","type":"language","tags":["reasoning"]},
        \\  {"id":"lab/html-only","type":"language","tags":["reasoning","vision"],"supported_parameters":["max_tokens","temperature","reasoning"]},
        \\  {"id":"lab/agent","type":"language","tags":["tool-use"],"supported_parameters":["max_tokens","tools","tool_choice"]},
        \\  {"id":"lab/odd","type":"language","supported_parameters":"tools"}
        \\]}
    ;
    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 4), catalog.items.len);
    for (catalog.items) |entry| {
        try std.testing.expectEqual(std.mem.eql(u8, entry.id, "lab/html-only"), entry.refuses_tools);
    }
}

fn catalogContains(entries: []const ModelCatalogEntry, needle: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, needle)) return true;
    }
    return false;
}

test "parsePickerModelIds keeps highlights on top and exposes the full catalog" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"anthropic/claude-opus-4.8","type":"language","released":50,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-opus-4.7","type":"language","released":40,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-opus-4.6","type":"language","released":30,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-opus-4.5","type":"language","released":20,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-sonnet-4.6","type":"language","released":60,"tags":["tool-use"]},
        \\  {"id":"alibaba/qwen3.7-max","type":"language","released":130,"tags":["tool-use"]},
        \\  {"id":"alibaba/qwen3.7-plus","type":"language","released":120,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.5","type":"language","released":90,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.5-pro","type":"language","released":90,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.4","type":"language","released":85,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.4-mini","type":"language","released":85,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.3-codex","type":"language","released":80,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.2-codex","type":"language","released":70,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-5.2","type":"language","released":70,"tags":["tool-use"]},
        \\  {"id":"openai/o3","type":"language","released":110,"tags":["tool-use"]},
        \\  {"id":"openai/gpt-oss-120b","type":"language","released":100,"tags":["tool-use"]},
        \\  {"id":"xai/grok-build-0.1","type":"language","released":95,"tags":["tool-use"]},
        \\  {"id":"google/gemini-3.1-pro-preview","type":"language","released":120,"tags":["tool-use"]},
        \\  {"id":"zai/glm-5.2","type":"language","released":100,"tags":["tool-use"]},
        \\  {"id":"zai/glm-5.2-fast","type":"language","released":100,"tags":["tool-use"]},
        \\  {"id":"zai/glm-5.1","type":"language","released":90,"tags":["tool-use"]},
        \\  {"id":"zai/glm-5","type":"language","released":80,"tags":["tool-use"]},
        \\  {"id":"deepseek/deepseek-v4-test","type":"language","released":110,"tags":["tool-use"]},
        \\  {"id":"deepseek/deepseek-v4-flash","type":"language","released":110,"tags":["tool-use"]},
        \\  {"id":"deepseek/deepseek-v4-pro","type":"language","released":110,"tags":["tool-use"]},
        \\  {"id":"minimax/minimax-m3","type":"language","released":140,"tags":["tool-use"]},
        \\  {"id":"minimax/minimax-m2.7","type":"language","released":130,"tags":["tool-use"]}
        \\]}
    ;

    var catalog = try parseModelCatalogForView(std.testing.allocator, json_text, .picker);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    const expected_featured = [_][]const u8{
        "openai/gpt-5.5",
        "xai/grok-build-0.1",
        "anthropic/claude-opus-4.8",
        "zai/glm-5.2",
        "deepseek/deepseek-v4-pro",
        "minimax/minimax-m3",
    };
    for (expected_featured, 0..) |model, index| {
        try std.testing.expectEqualStrings(model, catalog.items[index].id);
    }
    try std.testing.expectEqualStrings("alibaba/qwen3.7-max", catalog.items[expected_featured.len].id);
    try std.testing.expectEqualStrings("alibaba/qwen3.7-plus", catalog.items[expected_featured.len + 1].id);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.7", catalog.items[expected_featured.len + 2].id);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", catalog.items[expected_featured.len + 3].id);

    const all_models = [_][]const u8{
        "anthropic/claude-opus-4.8",
        "anthropic/claude-opus-4.7",
        "anthropic/claude-opus-4.6",
        "anthropic/claude-opus-4.5",
        "anthropic/claude-sonnet-4.6",
        "alibaba/qwen3.7-max",
        "alibaba/qwen3.7-plus",
        "openai/gpt-5.5",
        "openai/gpt-5.5-pro",
        "openai/gpt-5.4",
        "openai/gpt-5.4-mini",
        "openai/gpt-5.3-codex",
        "openai/gpt-5.2-codex",
        "openai/gpt-5.2",
        "openai/o3",
        "openai/gpt-oss-120b",
        "xai/grok-build-0.1",
        "google/gemini-3.1-pro-preview",
        "zai/glm-5.2",
        "zai/glm-5.2-fast",
        "zai/glm-5.1",
        "zai/glm-5",
        "deepseek/deepseek-v4-test",
        "deepseek/deepseek-v4-flash",
        "deepseek/deepseek-v4-pro",
        "minimax/minimax-m3",
        "minimax/minimax-m2.7",
    };
    for (all_models) |model| {
        try std.testing.expect(catalogContains(catalog.items, model));
    }
    try std.testing.expectEqual(all_models.len, catalog.items.len);
}

test "parsePickerModelIds features Fable as the top highlight" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"anthropic/claude-opus-4.8","type":"language","released":50,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-fable-5","type":"language","released":55,"tags":["tool-use"]},
        \\  {"id":"anthropic/claude-sonnet-4.6","type":"language","released":60,"tags":["tool-use"]}
        \\]}
    ;

    var catalog = try parseModelCatalogForView(std.testing.allocator, json_text, .picker);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqualStrings("anthropic/claude-fable-5", catalog.items[0].id);
    try std.testing.expect(catalogContains(catalog.items, "anthropic/claude-opus-4.8"));
    try std.testing.expect(catalogContains(catalog.items, "anthropic/claude-sonnet-4.6"));
    try std.testing.expectEqual(@as(usize, 3), catalog.items.len);
}

test "gateway catalog rejects malformed envelope shapes" {
    const malformed_envelopes = [_][]const u8{
        "[]",
        "{}",
        "{\"data\":{}}",
    };

    for (malformed_envelopes) |json_text| {
        try std.testing.expectError(
            error.MalformedResponse,
            parseSortedModelCatalog(std.testing.allocator, json_text),
        );
    }
}

test "gateway catalog accepts an explicit empty data array" {
    var catalog = try parseSortedModelCatalog(std.testing.allocator, "{\"data\":[]}");
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 0), catalog.items.len);
}

test "gateway catalog keeps router and virtual entries and skips other non-chat types" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/chat-model","type":"language","released":20,"tags":["tool-use"]},
        \\  {"id":"vercel/auto","type":"router","tags":["reasoning","tool-use","vision"],"context_window":1000000,"max_tokens":128000},
        \\  {"id":"router/example-router","type":"Router","tags":["tool-use"]},
        \\  {"id":"vmc/example-alias","type":"virtual","model_slug":"provider/chat-model","tags":["tool-use"],"context_window":200000,"max_tokens":64000},
        \\  {"id":"vmc/example-mixed-case","type":"Virtual","model_slug":"provider/chat-model"},
        \\  {"id":"provider/embedding-model","type":"embedding"},
        \\  {"id":"provider/image-model","type":"image"}
        \\]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 5), catalog.items.len);
    var saw_chat = false;
    var saw_auto = false;
    var saw_router = false;
    var saw_alias = false;
    var saw_mixed_case = false;
    for (catalog.items) |entry| {
        if (std.mem.eql(u8, entry.id, "provider/chat-model")) {
            saw_chat = true;
        } else if (std.mem.eql(u8, entry.id, "vercel/auto")) {
            saw_auto = true;
            try std.testing.expectEqualStrings("router", entry.model_type);
            try std.testing.expect(entry.has_tool_use);
            try std.testing.expect(entry.has_reasoning);
            try std.testing.expect(entry.has_vision);
            try std.testing.expectEqual(@as(u32, 1_000_000), entry.context_window);
            try std.testing.expectEqual(@as(u32, 128_000), entry.max_tokens);
        } else if (std.mem.eql(u8, entry.id, "router/example-router")) {
            saw_router = true;
        } else if (std.mem.eql(u8, entry.id, "vmc/example-alias")) {
            saw_alias = true;
            try std.testing.expectEqualStrings("virtual", entry.model_type);
            try std.testing.expect(entry.has_tool_use);
            try std.testing.expectEqual(@as(u32, 200_000), entry.context_window);
            try std.testing.expectEqual(@as(u32, 64_000), entry.max_tokens);
        } else if (std.mem.eql(u8, entry.id, "vmc/example-mixed-case")) {
            saw_mixed_case = true;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(saw_chat and saw_auto and saw_router and saw_alias and saw_mixed_case);
}

test "gateway catalog retains broad capability metadata" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/search-priced-worker","type":"language","released":20,"tags":["reasoning","tool-use","vision","file-input","web-search","explicit-caching","implicit-caching"],"context_window":200000,"max_tokens":64000,"pricing":{"web_search":"0.01"}}
        \\]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);
    try std.testing.expectEqualStrings("provider/search-priced-worker", catalog.items[0].id);
    try std.testing.expectEqualStrings("language", catalog.items[0].model_type);
    try std.testing.expect(catalog.items[0].has_tool_use);
    try std.testing.expect(catalog.items[0].has_reasoning);
    try std.testing.expectEqual(@as(usize, 0), catalog.items[0].reasoning_efforts.items.len);
    try std.testing.expect(catalog.items[0].has_vision);
    try std.testing.expect(catalog.items[0].has_file_input);
    try std.testing.expect(catalog.items[0].has_web_search);
    try std.testing.expect(catalog.items[0].has_explicit_caching);
    try std.testing.expect(catalog.items[0].has_implicit_caching);
    try std.testing.expectEqual(@as(u32, 200_000), catalog.items[0].context_window);
    try std.testing.expectEqual(@as(u32, 64_000), catalog.items[0].max_tokens);
    try std.testing.expectEqualStrings("0.01", catalog.items[0].web_search_price.?);
}

test "gateway catalog preserves full-window max_tokens and requestOutputTokens bounds them to 65536" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"google/gemini-4-neon","type":"language","context_window":1000000,"max_tokens":1000000},
        \\  {"id":"google/gemini-4-hydrogen","type":"language","context_window":1000000,"max_tokens":1000000},
        \\  {"id":"provider/listed-limit","type":"language","context_window":1000000,"max_tokens":64000}
        \\]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    const Case = struct { id: []const u8, max_tokens: u32, request: ?u32 };
    const cases = [_]Case{
        .{ .id = "google/gemini-4-neon", .max_tokens = 1_000_000, .request = 65_536 },
        .{ .id = "google/gemini-4-hydrogen", .max_tokens = 1_000_000, .request = 65_536 },
        .{ .id = "provider/listed-limit", .max_tokens = 64_000, .request = 64_000 },
    };
    for (cases) |case| {
        const entry = for (catalog.items) |item| {
            if (std.mem.eql(u8, item.id, case.id)) break item;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.max_tokens, entry.max_tokens);
        try std.testing.expectEqual(case.request, model_capabilities.requestOutputTokens(.{
            .context_window = entry.context_window,
            .max_output_tokens = entry.max_tokens,
        }));
    }
}

test "gateway catalog bounds full-window max_tokens inside smaller windows" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"google/gemini-4-neon","type":"language","context_window":100000,"max_tokens":100000},
        \\  {"id":"google/gemini-4-hydrogen","type":"language","context_window":1000000,"max_tokens":60000}
        \\]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    const Case = struct { id: []const u8, max_tokens: u32, request: ?u32 };
    const cases = [_]Case{
        .{ .id = "google/gemini-4-neon", .max_tokens = 100_000, .request = 12_500 },
        .{ .id = "google/gemini-4-hydrogen", .max_tokens = 60_000, .request = 60_000 },
    };
    for (cases) |case| {
        const entry = for (catalog.items) |item| {
            if (std.mem.eql(u8, item.id, case.id)) break item;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(case.max_tokens, entry.max_tokens);
        try std.testing.expectEqual(case.request, model_capabilities.requestOutputTokens(.{
            .context_window = entry.context_window,
            .max_output_tokens = entry.max_tokens,
        }));
    }
}

test "gateway catalog recognizes structured reasoning without a reasoning tag" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/future","type":"language","tags":["tool-use","fast"],"reasoning_options":[{"type":"effort","values":["future-tier","high"]},{"type":"budget_tokens","min":1,"max":2048}],"fast_options":[{"type":"toggle"}]}
        \\]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);
    try std.testing.expect(catalog.items[0].has_reasoning);
    try std.testing.expectEqual(@as(usize, 2), catalog.items[0].reasoning_efforts.items.len);
    try std.testing.expectEqualStrings("future-tier", catalog.items[0].reasoning_efforts.items[0].label());
    try std.testing.expectEqualStrings("high", catalog.items[0].reasoning_efforts.items[1].label());
    try std.testing.expect(catalog.items[0].supports_fast_mode);
}

test "gateway catalog derives Fast support from explicit provider metadata" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/tagged-fast","type":"language","owned_by":"provider","tags":["fast"]},
        \\  {"id":"provider/priced-fast","type":"language","owned_by":"provider","pricing":{"fast":{"input":"0.1","output":"0.2"}}},
        \\  {"id":"openai/priority","type":"language","owned_by":"openai","pricing":{"service_tiers":{"priority":{"input":"0.1","output":"0.2"}}}},
        \\  {"id":"google/priority","type":"language","owned_by":"google","pricing":{"service_tiers":{"priority":{"input":"0.1","output":"0.2"}}}},
        \\  {"id":"provider/malformed-fast","type":"language","owned_by":"provider","pricing":{"fast":"0.1","service_tiers":{"priority":"0.2"}}}
        \\ ]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    const expected = [_]struct { id: []const u8, supports_fast_mode: bool }{
        .{ .id = "google/priority", .supports_fast_mode = false },
        .{ .id = "openai/priority", .supports_fast_mode = true },
        .{ .id = "provider/malformed-fast", .supports_fast_mode = false },
        .{ .id = "provider/priced-fast", .supports_fast_mode = true },
        .{ .id = "provider/tagged-fast", .supports_fast_mode = false },
    };
    try std.testing.expectEqual(expected.len, catalog.items.len);
    for (expected) |wanted| {
        const supports_fast_mode = for (catalog.items) |actual| {
            if (std.mem.eql(u8, wanted.id, actual.id)) break actual.supports_fast_mode;
        } else return error.TestExpectedEqual;
        try std.testing.expectEqual(wanted.supports_fast_mode, supports_fast_mode);
    }
}

test "gateway catalog keeps the base model a fast variant names through the picker view" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/base","type":"language"},
        \\  {"id":"provider/base-fast","type":"language","fast_variant_of":"provider/base"},
        \\  {"id":"provider/self-fast","type":"language","fast_variant_of":"provider/self-fast"},
        \\  {"id":"provider/blank-fast","type":"language","fast_variant_of":""},
        \\  {"id":"provider/typed-fast","type":"language","fast_variant_of":["provider/base"]}
        \\ ]}
    ;

    var catalog = try parseModelCatalogForView(std.testing.allocator, json_text, .picker);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 5), catalog.items.len);
    for (catalog.items) |entry| {
        if (std.mem.eql(u8, entry.id, "provider/base-fast")) {
            try std.testing.expectEqualStrings("provider/base", entry.fast_variant_of.?);
        } else {
            try std.testing.expect(entry.fast_variant_of == null);
        }
    }
}

test "gateway catalog controls are explicit ordered and bounded" {
    const json_text =
        \\{"object":"list","data":[
        \\  {"id":"provider/adversarial","type":"language","tags":["reasoning","fast"],"pricing":{"fast":"1"},"reasoning_options":[42,{"type":"toggle","values":["invented"]},{"type":"effort","values":["default","first",7,"bad value","second","third","fourth","fifth","sixth","seventh","eighth","ninth","tenth","eleventh","twelfth","thirteenth","fourteenth","fifteenth","sixteenth","seventeenth"]}],"fast_options":[null,{"type":"budget_tokens"}]},
        \\  {"id":"provider/explicit-fast","type":"language","fast_options":[{"type":"toggle"}]},
        \\  {"id":"provider/malformed","type":"language","reasoning_options":{"type":"effort","values":["high"]},"fast_options":{"type":"toggle"}}
        \\ ]}
    ;

    var catalog = try parseSortedModelCatalog(std.testing.allocator, json_text);
    defer freeModelCatalog(std.testing.allocator, &catalog);

    try std.testing.expectEqual(@as(usize, 3), catalog.items.len);
    const adversarial = catalog.items[0];
    try std.testing.expectEqualStrings("provider/adversarial", adversarial.id);
    try std.testing.expectEqual(shared_types.ReasoningEffort.max_options, adversarial.reasoning_efforts.items.len);
    try std.testing.expectEqualStrings("first", adversarial.reasoning_efforts.items[0].label());
    try std.testing.expectEqualStrings("sixteenth", adversarial.reasoning_efforts.items[15].label());
    try std.testing.expect(!adversarial.supports_fast_mode);

    try std.testing.expectEqualStrings("provider/explicit-fast", catalog.items[1].id);
    try std.testing.expect(catalog.items[1].supports_fast_mode);
    try std.testing.expectEqualStrings("provider/malformed", catalog.items[2].id);
    try std.testing.expectEqual(@as(usize, 0), catalog.items[2].reasoning_efforts.items.len);
    try std.testing.expect(!catalog.items[2].supports_fast_mode);
}

test "an OAuth request stops at once when cancelled during a lookup that hangs" {
    const stuck_lookup_testing = @import("../gateway/stuck_lookup_testing.zig");
    var stuck = stuck_lookup_testing.StuckLookups.install();
    defer {
        stuck.release();
        // A job that is still open fails the test's leak check.
        gateway_client.waitForOwnClientOpenJobs() catch {};
        stuck.deinit();
    }
    var cancel = std.atomic.Value(bool).init(false);
    const canceller = try stuck.cancelOnceStuck(&cancel);
    defer canceller.join();
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    try std.testing.expectError(error.Cancelled, executeOAuthRequest(null, std.testing.allocator, .{
        .method = .post_form,
        .url = "https://oauth.stuck-lookup.test/token",
        .payload = "grant_type=refresh_token&refresh_token=example",
        .cancel_flag = &cancel,
    }));
    try std.testing.expect(stuck_lookup_testing.elapsedMsSince(started) < 1_000);
}

test "OAuthHttpOperation sends DPoP header and reads DPoP-Nonce and Date headers only when present" {
    const alloc = std.testing.allocator;
    const testing_listener = @import("../core/shared/testing_listener.zig");

    const Probe = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        send_response_headers: bool,
        captured_headers: ?[]u8 = null,
        failure: ?anyerror = null,
        stopping: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,

        fn init(send_response_headers: bool) !@This() {
            var self: @This() = .{
                .server = undefined,
                .send_response_headers = send_response_headers,
            };
            var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
            self.server = try address.listen(self.io(), .{ .reuse_address = true });
            return self;
        }

        fn io(self: *@This()) std.Io {
            return self.io_backend.io();
        }

        fn start(self: *@This()) !void {
            self.thread = try std.Thread.spawn(.{}, run, .{self});
        }

        fn deinit(self: *@This(), a: Allocator) void {
            self.stopping.store(true, .seq_cst);
            if (self.thread) |thread| {
                thread.join();
                self.thread = null;
            }
            self.server.deinit(self.io());
            if (self.captured_headers) |h| a.free(h);
        }

        fn run(self: *@This()) void {
            self.runFallible() catch |err| {
                self.failure = err;
            };
        }

        fn runFallible(self: *@This()) !void {
            const zio = self.io();
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);

            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var head_buf: [8192]u8 = undefined;
            var head_len: usize = 0;
            while (head_len < head_buf.len) {
                head_buf[head_len] = try reader.interface.takeByte();
                head_len += 1;
                if (std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
            }
            const raw_head = head_buf[0..head_len];
            var content_length: usize = 0;
            var lines = std.mem.splitSequence(u8, raw_head, "\r\n");
            while (lines.next()) |line| {
                const prefix = "content-length:";
                if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                    content_length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10);
                }
            }
            if (content_length > 0) {
                const discard = try std.heap.c_allocator.alloc(u8, content_length);
                defer std.heap.c_allocator.free(discard);
                try reader.interface.readSliceAll(discard);
            }
            self.captured_headers = try std.heap.c_allocator.dupe(u8, raw_head);

            var write_buf: [4096]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            if (self.send_response_headers) {
                const body = "{\"error\":\"use_dpop_nonce\"}";
                try writer.interface.print(
                    "HTTP/1.1 400 Bad Request\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "DPoP-Nonce: server-nonce-1\r\n" ++
                        "Date: Tue, 29 Feb 2000 12:34:56 GMT\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
            } else {
                const body = "{\"access_token\":\"ok\"}";
                try writer.interface.print(
                    "HTTP/1.1 200 OK\r\n" ++
                        "Content-Type: application/json\r\n" ++
                        "Content-Length: {d}\r\n" ++
                        "Connection: close\r\n\r\n{s}",
                    .{ body.len, body },
                );
            }
            try writer.interface.flush();
        }
    };

    {
        var probe = try Probe.init(true);
        defer probe.deinit(std.heap.c_allocator);
        try probe.start();

        const url = try alloc.print("http://127.0.0.1:{d}/token", .{probe.server.socket.address.getPort()});
        defer alloc.free(url);

        var response = try executeOAuthRequest(null, alloc, .{
            .method = .post_form,
            .url = url,
            .payload = "grant_type=refresh_token",
            .dpop = "dpop-proof-jwt",
        });
        defer response.deinit(alloc);
        if (probe.failure) |err| return err;

        try std.testing.expectEqual(oauth_transport.Disposition.rejected, response.disposition);
        try std.testing.expectEqual(@as(u16, 400), response.status);
        try std.testing.expectEqualStrings("server-nonce-1", response.dpop_nonce.?);
        try std.testing.expectEqualStrings("Tue, 29 Feb 2000 12:34:56 GMT", response.date_header.?);
        try std.testing.expect(std.mem.find(u8, probe.captured_headers.?, "DPoP: dpop-proof-jwt\r\n") != null);
    }

    {
        var probe = try Probe.init(false);
        defer probe.deinit(std.heap.c_allocator);
        try probe.start();

        const url = try alloc.print("http://127.0.0.1:{d}/token", .{probe.server.socket.address.getPort()});
        defer alloc.free(url);

        var response = try executeOAuthRequest(null, alloc, .{
            .method = .post_form,
            .url = url,
            .payload = "grant_type=refresh_token",
        });
        defer response.deinit(alloc);
        if (probe.failure) |err| return err;

        try std.testing.expectEqual(oauth_transport.Disposition.accepted, response.disposition);
        try std.testing.expectEqual(@as(u16, 200), response.status);
        try std.testing.expect(response.dpop_nonce == null);
        try std.testing.expect(response.date_header == null);
        try std.testing.expect(std.mem.find(u8, probe.captured_headers.?, "DPoP:") == null);
    }
}

test "an OAuth request gives back no block that holds its body, its authorization, or its reply" {
    const testing_listener = @import("../core/shared/testing_listener.zig");
    const body_mark = "SECRET_MARK_body";
    const payload = "token=" ++ body_mark ++ "&token_type_hint=refresh_token&client_id=cid";
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        saw_body: bool = false,
        saw_authorization: bool = false,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var head: [8192]u8 = undefined;
            var len: usize = 0;
            while (len < head.len) {
                head[len] = try reader.interface.takeByte();
                len += 1;
                if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) break;
            }
            self.saw_authorization = std.mem.find(u8, head[0..len], "Basic SECRET_MARK_auth") != null;
            var body: [payload.len]u8 = undefined;
            try reader.interface.readSliceAll(&body);
            self.saw_body = std.mem.eql(u8, &body, payload);
            var write_buf: [512]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);
            const reply = "{\"access_token\":\"SECRET_MARK_reply\"}";
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ reply.len, reply });
            try writer.interface.flush();
        }
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var joined = false;
    defer if (!joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/token", .{server.server.socket.address.getPort()});
    defer std.testing.allocator.free(url);

    // Both the OAuth request's own client and its caller give back only wiped
    // blocks: the client's connection block held all three marks.
    try gateway_client.waitForOwnClientOpenJobs();
    var own: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var caller: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    {
        const previous = gateway_client.swapOwnClientChildForTest(own.allocator());
        defer _ = gateway_client.swapOwnClientChildForTest(previous);
        var response = try executeOAuthRequest(null, caller.allocator(), .{
            .method = .post_form,
            .url = url,
            .payload = payload,
            .authorization = "Basic SECRET_MARK_auth",
        });
        defer response.deinit(caller.allocator());
        try std.testing.expectEqual(oauth_transport.Disposition.accepted, response.disposition);
        try std.testing.expectEqualStrings("{\"access_token\":\"SECRET_MARK_reply\"}", response.body);
        try gateway_client.waitForOwnClientOpenJobs();
    }
    server.stopping.store(true, .seq_cst);
    thread.join();
    joined = true;
    if (server.failure) |err| return err;
    try std.testing.expect(server.saw_body and server.saw_authorization);
    try own.expectWiped();
    try caller.expectWiped();
}

test "gateway catalog reads the Token Pass marks and nothing else as one" {
    const json =
        \\{"object":"list","data":[
        \\  {"id":"zai/glm-5.3","type":"language","tags":["tool-use"],"token_pass":true},
        \\  {"id":"acme/new-pass-model","type":"language","tags":["tool-use"],"token_pass":true},
        \\  {"id":"acme/typed","type":"language","tags":["tool-use"],"token_pass":"true"},
        \\  {"id":"acme/off","type":"language","tags":["tool-use"],"token_pass":false},
        \\  {"id":"acme/plain","type":"language","tags":["tool-use"]}
        \\ ]}
    ;
    var catalog = try parseModelCatalogForView(std.testing.allocator, json, .picker);
    defer freeModelCatalog(std.testing.allocator, &catalog);
    try std.testing.expectEqual(@as(usize, 5), catalog.items.len);
    for (catalog.items) |entry| {
        const marked = std.mem.eql(u8, entry.id, "zai/glm-5.3") or std.mem.eql(u8, entry.id, "acme/new-pass-model");
        try std.testing.expectEqual(marked, entry.token_pass);
    }
}

test "Gateway stream and credits refuse Google subscription and Gemini API key credentials" {
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
    };

    for ([_]credentials.Source{ .google_subscription, .gemini_api_key }) |source| {
        try std.testing.expectError(error.SubscriptionCredentialCannotAuthorizeGateway, streamAgentCompletion(null, std.testing.allocator, .{
            .credential = .{ .direct = .{ .secret_bytes = "google-secret", .source = source } },
            .model = "google/gemini-2.5-pro",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
            .cancel_flag = &cancelled,
        }));

        var snapshot = fetchCredits(null, std.testing.allocator, .{
            .credential = "google-secret",
            .credential_source = source,
            .tenant = null,
        });
        defer snapshot.deinit(std.testing.allocator);
        try std.testing.expect(snapshot.err_message != null);
        try std.testing.expect(std.mem.startsWith(u8, snapshot.err_message.?, "AI Gateway credits are unavailable for a "));
    }
}

test "with the gateway endpoint setting on, every Gateway address is the endpoint's and no other credential is sent" {
    const alloc = std.testing.allocator;
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    try std.testing.expect(std.mem.endsWith(u8, default_chat_url, gateway_endpoint.chat_path));

    // Chat, the catalog and the base the credits, usage and generation
    // requests use.
    try std.testing.expectEqualStrings("http://127.0.0.1:8787/v4/ai/language-model", resolveChatUrl(default_chat_url, null));
    try std.testing.expectEqualStrings("http://127.0.0.1:9002/chat", resolveChatUrl(default_chat_url, "http://127.0.0.1:9002/chat"));
    const catalog_url = try modelCatalogUrl(alloc, models_path, null);
    defer alloc.free(catalog_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787" ++ models_path, catalog_url);
    const moved_url = try modelCatalogUrl(alloc, models_path, "http://127.0.0.1:9001");
    defer alloc.free(moved_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:9001" ++ models_path, moved_url);
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", gateway_client.gatewayBaseUrl());

    // A new sign-in's checks send nothing: its key is saved for later, and
    // its catalog request is never made.
    try std.testing.expectEqual(api_key_validator_contract.Result.accepted, validateApiKey(null, alloc, "vck_unchecked"));
    const login = credentials.catalogAccessForCredentialAndAccount(.fx_login, "login-token", "team_1", null);
    try std.testing.expectError(error.GatewayEndpointInUse, fetchModelCatalogResponse(alloc, login, models_path, null, null));
    // Nor is a credits request, such as a saved login's team check.
    for ([_]?credentials.Source{ .fx_login, .stored_key, .vercel_oidc_token, null }) |source| {
        var refused = fetchCredits(null, alloc, .{ .credential = "login-token", .credential_source = source, .tenant = "team_1" });
        defer refused.deinit(alloc);
        try std.testing.expectEqualStrings(gateway_endpoint.inUseNote().?, refused.err_message.?);
    }

    gateway_endpoint.resetForTest();
    try std.testing.expectEqualStrings(default_chat_url, resolveChatUrl(default_chat_url, null));
}

const BearerFileTestEnv = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    env: *raw_answer_testing.Env,

    fn init(alloc: Allocator, write_key: bool) !BearerFileTestEnv {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const io = io_mod.getIo();
        try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
        try tmp.dir.createDirPath(io, ".fx");
        if (write_key) {
            const key_file = try tmp.dir.createFile(io, ".fx/a.key", .{ .permissions = .fromMode(0o600) });
            defer key_file.close(io);
            try key_file.writeStreamingAll(io, "vck_file_token\n");
            try key_file.setPermissions(io, .fromMode(0o600));
        }
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        const env = try raw_answer_testing.Env.install(alloc, &.{.{ "HOME", home }});
        return .{ .tmp = tmp, .home = home, .env = env };
    }

    fn deinit(self: *BearerFileTestEnv, alloc: Allocator) void {
        gateway_endpoint.resetForTest();
        self.env.deinit();
        alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn setEndpoint(server: raw_answer_testing.AnswerServer, alloc: Allocator, key_name: []const u8) !void {
        const origin = try server.url(alloc, "");
        defer alloc.free(origin);
        gateway_endpoint.setForTest(origin, key_name);
        gateway_endpoint.test_setting.on.config.source = .bearer_file;
    }

    fn authorizationHeader(head: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const prefix = "authorization:";
            if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                return std.mem.trim(u8, line[prefix.len..], " \t");
            }
        }
        return null;
    }
    fn expectAuth(head: []const u8, expected: ?[]const u8) !void {
        const actual = authorizationHeader(head);
        if (expected) |want| {
            try std.testing.expectEqualStrings(want, actual orelse return error.TestExpectedEqual);
        } else {
            try std.testing.expectEqual(@as(?[]const u8, null), actual);
        }
    }
};

test "host-managed stream skips configured bearer_file while endpoint stream loads it" {
    if (comptime @import("builtin").single_threaded or @import("build_options").libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };
    const sse =
        "data: {\"type\":\"text-delta\",\"id\":\"a\",\"delta\":\"ok\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\",\"raw\":\"stop\"}}\n\ndata: [DONE]\n\n";
    const ok_answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", sse);
    defer alloc.free(ok_answer);
    const unauth_answer = try raw_answer_testing.httpAnswer(alloc, "401 Unauthorized", "{\"error\":\"nope\"}");
    defer alloc.free(unauth_answer);

    const Case = struct {
        write_key: bool,
        credential: agent_stream_provider_contract.CredentialLease,
        answer: []const u8,
        expected_auth: ?[]const u8,
        expect_completed: bool,
    };
    const cases = [_]Case{
        .{ .write_key = true, .credential = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_completed = true },
        .{ .write_key = false, .credential = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_completed = true },
        .{ .write_key = false, .credential = .host_managed, .answer = unauth_answer, .expected_auth = null, .expect_completed = false },
        .{ .write_key = true, .credential = .{ .direct = .{ .secret_bytes = "caller-key", .source = credentials.gateway_endpoint_source } }, .answer = ok_answer, .expected_auth = "Bearer vck_file_token", .expect_completed = true },
    };
    for (cases) |case| {
        var fixture = try BearerFileTestEnv.init(alloc, case.write_key);
        defer fixture.deinit(alloc);
        var head: raw_answer_testing.AnswerServer.RequestHead = .{};
        const server = try raw_answer_testing.AnswerServer.startCapturing(alloc, case.answer, &head);
        try BearerFileTestEnv.setEndpoint(server, alloc, "a.key");
        var cancelled: std.atomic.Value(bool) = .init(false);
        var delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
        var evidence: agent_stream_provider_contract.AttemptEvidence = .{};
        const streamed = streamAgentCompletion(null, alloc, .{
            .credential = case.credential,
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .prepared_request_body = "{}",
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
            .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
            .cancel_flag = &cancelled,
        });
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        defer result.deinit(alloc);
        if (case.expect_completed) {
            try std.testing.expect(result == .completed);
        } else {
            try std.testing.expect(result == .failed);
            try std.testing.expect(!result.failed.renews_credential_on_replay);
        }
        try BearerFileTestEnv.expectAuth(head.bytes(), case.expected_auth);
    }
}

test "host-managed credits skip configured bearer_file while endpoint credits load it" {
    if (comptime @import("builtin").single_threaded or @import("build_options").libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const ok_answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", "{\"balance\":\"7\",\"token_pass\":null}");
    defer alloc.free(ok_answer);
    const unauth_answer = try raw_answer_testing.httpAnswer(alloc, "401 Unauthorized", "{\"error\":\"nope\"}");
    defer alloc.free(unauth_answer);

    const Case = struct {
        write_key: bool,
        credential: ?[]const u8,
        source: ?credentials.Source,
        answer: []const u8,
        expected_auth: ?[]const u8,
        expect_ok: bool,
    };
    const cases = [_]Case{
        .{ .write_key = true, .credential = null, .source = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_ok = true },
        .{ .write_key = false, .credential = null, .source = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_ok = true },
        .{ .write_key = false, .credential = null, .source = .host_managed, .answer = unauth_answer, .expected_auth = null, .expect_ok = false },
        .{ .write_key = true, .credential = "caller-key", .source = credentials.gateway_endpoint_source, .answer = ok_answer, .expected_auth = "Bearer vck_file_token", .expect_ok = true },
    };
    const missing_text = gateway_endpoint.failureText(error.BearerFileMissing).?;
    for (cases) |case| {
        var fixture = try BearerFileTestEnv.init(alloc, case.write_key);
        defer fixture.deinit(alloc);
        var head: raw_answer_testing.AnswerServer.RequestHead = .{};
        const server = try raw_answer_testing.AnswerServer.startCapturing(alloc, case.answer, &head);
        try BearerFileTestEnv.setEndpoint(server, alloc, "a.key");
        var snapshot = fetchCredits(null, alloc, .{
            .credential = case.credential,
            .credential_source = case.source,
            .tenant = null,
        });
        defer snapshot.deinit(alloc);
        const failed_missing = if (snapshot.err_message) |msg| std.mem.eql(u8, msg, missing_text) else false;
        if (failed_missing) server.abandon() else try server.finish();
        if (case.expect_ok) {
            try std.testing.expectEqual(@as(?[]const u8, null), snapshot.err_message);
            try std.testing.expectEqualStrings("7", snapshot.balance.?);
        } else {
            try std.testing.expect(snapshot.err_message != null);
            try std.testing.expect(!failed_missing);
        }
        try BearerFileTestEnv.expectAuth(head.bytes(), case.expected_auth);
    }
}

test "host-managed catalog skips configured bearer_file while endpoint catalog loads it" {
    if (comptime @import("builtin").single_threaded or @import("build_options").libfx) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const ok_answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", loaded_catalog_json);
    defer alloc.free(ok_answer);
    const unauth_answer = try raw_answer_testing.httpAnswer(alloc, "401 Unauthorized", "{\"error\":\"nope\"}");
    defer alloc.free(unauth_answer);

    const Case = struct {
        write_key: bool,
        access: credentials.CatalogAccess,
        answer: []const u8,
        expected_auth: ?[]const u8,
        expect_ok: bool,
    };
    const cases = [_]Case{
        .{ .write_key = true, .access = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_ok = true },
        .{ .write_key = false, .access = .host_managed, .answer = ok_answer, .expected_auth = null, .expect_ok = true },
        .{ .write_key = false, .access = .host_managed, .answer = unauth_answer, .expected_auth = null, .expect_ok = false },
        .{ .write_key = true, .access = credentials.catalogAccessForCredentialAndAccount(credentials.gateway_endpoint_source, "caller-key", null, null), .answer = ok_answer, .expected_auth = "Bearer vck_file_token", .expect_ok = true },
    };
    for (cases) |case| {
        var fixture = try BearerFileTestEnv.init(alloc, case.write_key);
        defer fixture.deinit(alloc);
        var head: raw_answer_testing.AnswerServer.RequestHead = .{};
        const server = try raw_answer_testing.AnswerServer.startCapturing(alloc, case.answer, &head);
        try BearerFileTestEnv.setEndpoint(server, alloc, "a.key");
        const fetched = fetchModelCatalogResponse(alloc, case.access, models_path, null, null);
        if (fetched) |_| try server.finish() else |_| server.abandon();
        const reply = try fetched;
        switch (reply) {
            .success => |body| {
                defer alloc.free(body);
                try std.testing.expect(case.expect_ok);
            },
            .http_status => |status| {
                try std.testing.expect(!case.expect_ok);
                try std.testing.expectEqual(std.http.Status.unauthorized, status);
            },
        }
        try BearerFileTestEnv.expectAuth(head.bytes(), case.expected_auth);
    }
}

test "streamAgentCompletion routes title requests to side_call and agent requests to foreground" {
    if (comptime @import("builtin").single_threaded) return error.SkipZigTest;
    const testing_listener = @import("../core/shared/testing_listener.zig");
    const alloc = std.testing.allocator;
    const sse =
        "data: {\"type\":\"text-delta\",\"id\":\"a\",\"delta\":\"ok\"}\n\n" ++
        "data: {\"type\":\"finish\",\"finishReason\":{\"unified\":\"stop\"}}\n\n";
    const answer = std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\n\r\n",
        .{sse.len},
    ) ++ sse;
    const Server = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        server: std.Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        accepted: std.atomic.Value(usize) = .init(0),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn readOne(reader: *std.Io.Reader) !void {
            var content_length: usize = 0;
            const prefix = "content-length:";
            while (true) {
                const line = try reader.takeDelimiterInclusive('\n');
                if (line.len <= 2) break;
                if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                    const raw = std.mem.trim(u8, line[prefix.len..], " \t\r\n");
                    content_length = try std.fmt.parseInt(usize, raw, 10);
                }
            }
            if (content_length > 0) try reader.discardAll(content_length);
        }

        fn serve(self: *@This()) !void {
            const zio = self.io_backend.io();
            var first = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer first.close(zio);
            _ = self.accepted.fetchAdd(1, .seq_cst);
            var r1_buf: [8192]u8 = undefined;
            var r1 = first.reader(zio, &r1_buf);
            try readOne(&r1.interface);
            var w1_buf: [512]u8 = undefined;
            var w1 = first.writer(zio, &w1_buf);
            try w1.interface.writeAll(answer);
            try w1.interface.flush();

            // Keep `first` open in `side_call` while accepting `second` for `foreground`.
            var second = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer second.close(zio);
            _ = self.accepted.fetchAdd(1, .seq_cst);
            var r2_buf: [8192]u8 = undefined;
            var r2 = second.reader(zio, &r2_buf);
            try readOne(&r2.interface);
            var w2_buf: [512]u8 = undefined;
            var w2 = second.writer(zio, &w2_buf);
            try w2.interface.writeAll(answer);
            try w2.interface.flush();

            _ = r1.interface.discardRemaining() catch {}; // Ends when `pools.deinit()` closes `side_call`.
            _ = r2.interface.discardRemaining() catch {}; // Ends when `pools.deinit()` closes `foreground`.
        }
    };
    const Ignore = struct {
        fn event(_: *anyopaque, _: agent_stream_provider_contract.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };

    var server: Server = .{ .server = undefined };
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    server.server = try address.listen(server.io_backend.io(), .{ .reuse_address = true });
    defer server.server.deinit(server.io_backend.io());
    const thread = try std.Thread.spawn(.{}, Server.run, .{&server});
    var thread_joined = false;
    defer if (!thread_joined) {
        server.stopping.store(true, .seq_cst);
        thread.join();
    };
    const url = try alloc.print("http://127.0.0.1:{d}/chat", .{server.server.socket.address.getPort()});
    defer alloc.free(url);
    const env = try raw_answer_testing.Env.install(alloc, &.{.{ chat_url_env, url }});
    defer env.deinit();

    var pools: http_pool.PoolPair = undefined;
    pools.init(alloc);
    defer _ = pools.deinit();

    var cancelled: std.atomic.Value(bool) = .init(false);
    var title_delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var title_evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    var title_result = try streamAgentCompletion(@ptrCast(&pools), alloc, .{
        .purpose = .title,
        .credential = .{ .direct = .{ .secret_bytes = "tok_test", .source = .ai_gateway_api_key } },
        .model = "test/model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &title_delivery,
        .attempt_evidence = &title_evidence,
        .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
        .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
        .cancel_flag = &cancelled,
    });
    defer title_result.deinit(alloc);
    try std.testing.expect(title_result == .completed);
    try std.testing.expectEqual(@as(usize, 1), pools.side_call.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 0), pools.foreground.freeConnectionCount());

    var agent_delivery: agent_stream_provider_contract.DeliveryCertainty = .{};
    var agent_evidence: agent_stream_provider_contract.AttemptEvidence = .{};
    var agent_result = try streamAgentCompletion(@ptrCast(&pools), alloc, .{
        .purpose = .agent,
        .credential = .{ .direct = .{ .secret_bytes = "tok_test", .source = .ai_gateway_api_key } },
        .model = "test/model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .prepared_request_body = "{}",
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &agent_delivery,
        .attempt_evidence = &agent_evidence,
        .events = .{ .context = &cancelled, .emit_fn = Ignore.event },
        .admission = .{ .context = &cancelled, .admit_fn = Ignore.admit },
        .cancel_flag = &cancelled,
    });
    defer agent_result.deinit(alloc);
    try std.testing.expect(agent_result == .completed);
    try std.testing.expectEqual(@as(usize, 1), pools.side_call.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 1), pools.foreground.freeConnectionCount());
    try std.testing.expectEqual(@as(usize, 2), server.accepted.load(.seq_cst));

    _ = pools.deinit();
    server.stopping.store(true, .seq_cst);
    thread.join();
    thread_joined = true;
    if (server.failure) |err| return err;
}
