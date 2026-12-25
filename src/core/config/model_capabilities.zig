const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const model_provider = @import("model_provider.zig");
const image_route = @import("../images/image_route.zig");

/// The provider syntax for the cache markers on messages flagged with
/// `ChatMessage.cache_breakpoint`.
pub const CacheMarkers = enum { none, anthropic, openai, bedrock };

/// The provider whose own on-demand compaction writes a model's compaction
/// block (`vercel_model_policy.providerCompaction`).
pub const ProviderCompaction = enum { anthropic, openai };

pub const ResolvedProviderOptions = struct {
    reasoning: ?types.ReasoningEffort = null,
    fast: bool = false,
    ultrafast: bool = false,
    parallel_tool_calls: ?bool = null,
    prompt_caching: bool = false,
    /// Marker syntax for flagged messages; written only with `prompt_caching`
    /// or `explicit_prefix_caching`. `none` writes no markers.
    cache_markers: CacheMarkers = .none,
    /// Caches only flagged system prefixes without Gateway automatic tail
    /// caching, and on OpenAI GPT-5.6 and later requests explicit cache mode
    /// so dynamic per-action tails do not trigger implicit cache writes.
    explicit_prefix_caching: bool = false,
    /// The model takes one system message, at the start of the conversation,
    /// so the Gateway request joins the leading system messages into one.
    single_system_message: bool = false,
    /// Asks the provider's own on-demand compaction for this request: its
    /// reply is the provider's compaction block over the conversation sent,
    /// not an answer. Only a compaction request sets it.
    compaction: ?ProviderCompaction = null,
    /// Borrowed gateway provider slugs in preference order. Empty leaves
    /// provider selection to the gateway. The backing memory must outlive
    /// request-body serialization.
    provider_order: []const []const u8 = &.{},
    /// Sends `provider_order` as the gateway's hard `only` restriction
    /// instead of its `order` preference.
    provider_strict: bool = false,
    /// Set only for a model that takes effort changes as messages: then
    /// `reasoning` holds the session's first effort, and the request writer
    /// prints each turn's saved update before its message (D106).
    effort_updates: ?EffortUpdates = null,
    /// Asks Anthropic to send the notes the model writes between tool calls
    /// as text (`thinking.display: "updates"`), which its default leaves
    /// empty. Set for a model that writes them
    /// (`vercel_model_policy.writesProgressUpdates`).
    progress_updates: bool = false,
    /// The model refuses tools (`Capabilities.refuses_tools`), and so also
    /// tool calls and tool results in its history: the Gateway request
    /// writes them as text.
    tool_history_as_text: bool = false,
};

/// A session's AI Gateway provider routing: the `provider_order` and
/// `provider_strict` settings. `apply` is the one rule for what each request
/// sends.
pub const GatewayRouting = struct {
    order: []const []const u8 = &.{},
    strict: bool = false,

    /// Who a request is for.
    pub const Purpose = enum {
        /// The agent's own requests: its turns, a compaction's summary, and
        /// a subagent's turns.
        agent,
        /// Every other AI Gateway request that carries the session's data,
        /// such as a session title, a safety review, or an image's
        /// description.
        side,
    };

    /// The session's routing for requests to `provider`: none off AI Gateway.
    pub fn on(provider: model_provider.ProviderId, order: []const []const u8, strict: bool) GatewayRouting {
        if (provider != .gateway) return .{};
        return .{ .order = order, .strict = strict };
    }

    /// `options` with the routing a request for `purpose` sends. The agent's
    /// own requests send the order, as the hard `only` list when strict.
    /// `provider_strict` keeps every AI Gateway request with the listed
    /// providers, so any other request sends the list only when strict; the
    /// order alone is a preference for the agent's model.
    pub fn apply(self: GatewayRouting, options: ResolvedProviderOptions, purpose: Purpose) ResolvedProviderOptions {
        var routed = options;
        const sends = purpose == .agent or self.strict;
        routed.provider_order = if (sends) self.order else &.{};
        routed.provider_strict = sends and self.strict;
        return routed;
    }

    /// Whether the routing keeps AI Gateway requests with the listed
    /// providers: `provider_strict` with a list, which `apply` sends as the
    /// `only` list. A request that cannot carry the list, such as a
    /// `typesafeai/jev` review on AI Gateway's evaluation endpoint, must not
    /// go. Strict with no list restricts nothing, as `apply` then sends none.
    pub fn restricts(self: GatewayRouting) bool {
        return self.strict and self.order.len > 0;
    }
};

test "only a strict routing with a list restricts a request" {
    const order = [_][]const u8{"azure"};
    try std.testing.expect((GatewayRouting{ .order = &order, .strict = true }).restricts());
    try std.testing.expect(!(GatewayRouting{ .order = &order }).restricts());
    try std.testing.expect(!(GatewayRouting{ .strict = true }).restricts());
    try std.testing.expect(!GatewayRouting.on(.codex, &order, true).restricts());
}

test "the agent's requests send the order, and other requests send only a strict list" {
    const order = [_][]const u8{ "azure", "anthropic" };
    const preferred: GatewayRouting = .{ .order = &order };
    const strict: GatewayRouting = .{ .order = &order, .strict = true };
    const base: ResolvedProviderOptions = .{ .fast = true, .prompt_caching = true };

    const agent_preferred = preferred.apply(base, .agent);
    try std.testing.expectEqualDeep(@as([]const []const u8, &order), agent_preferred.provider_order);
    try std.testing.expect(!agent_preferred.provider_strict);
    const side_preferred = preferred.apply(base, .side);
    try std.testing.expectEqual(@as(usize, 0), side_preferred.provider_order.len);
    try std.testing.expect(!side_preferred.provider_strict);

    for ([_]GatewayRouting.Purpose{ .agent, .side }) |purpose| {
        const routed = strict.apply(base, purpose);
        try std.testing.expectEqualDeep(@as([]const []const u8, &order), routed.provider_order);
        try std.testing.expect(routed.provider_strict);
        // The rest of the options stay as they were.
        try std.testing.expect(routed.fast and routed.prompt_caching);
    }

    // Off AI Gateway nothing is routed, and a request sends no list.
    const elsewhere = GatewayRouting.on(.codex, &order, true);
    const routed = elsewhere.apply(base, .side);
    try std.testing.expectEqual(@as(usize, 0), routed.provider_order.len);
    try std.testing.expect(!routed.provider_strict);
    try std.testing.expectEqualDeep(strict, GatewayRouting.on(.gateway, &order, true));
}

const EffortUpdates = struct {
    /// The efforts the model lists. A saved update to any other is left out,
    /// as the provider rejects it.
    listed: ReasoningEffortOptions,

    /// Whether a request writes the saved `update` as an update message.
    pub fn sends(self: *const EffortUpdates, update: types.ReasoningEffort) bool {
        return listsEffort(self.listed.slice(), update);
    }
};

pub const ReasoningEffortOptions = struct {
    values: [types.ReasoningEffort.max_options]types.ReasoningEffort = undefined,
    len: usize = 0,

    pub fn fromSlice(source: []const types.ReasoningEffort) ReasoningEffortOptions {
        var result: ReasoningEffortOptions = .{};
        result.len = @min(source.len, result.values.len);
        for (source[0..result.len], 0..) |value, index| result.values[index] = value;
        return result;
    }

    pub fn slice(self: *const ReasoningEffortOptions) []const types.ReasoningEffort {
        return self.values[0..self.len];
    }
};

pub const ImageInputSupport = image_route.Support;

pub const GatewayMetadata = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    supports_tool_use: bool = false,
    refuses_tools: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

pub const Capabilities = struct {
    supports_reasoning: bool = false,
    reasoning_efforts: ReasoningEffortOptions = .{},
    supports_fast_mode: bool = false,
    supports_ultrafast_mode: bool = false,
    /// True when a model catalog entry supplied these capabilities. It comes from the same read as the
    /// capabilities, so a decision and its explanation never see two different catalogs.
    catalog_listed: bool = false,
    /// True when the model catalog was still loading at the read that produced these capabilities, so an
    /// unlisted model may still get an entry.
    catalog_loading: bool = false,
    intrinsic_fast: bool = false,
    supports_tool_use: bool = false,
    /// True when the catalog lists the parameters the model accepts and
    /// `tools` is not one of them: a request that offers tools fails, so the
    /// model gets none and replies in text.
    refuses_tools: bool = false,
    supports_vision: bool = false,
    supports_file_input: bool = false,
    image_input_support: ImageInputSupport = .unknown,
    supports_web_search: bool = false,
    supports_explicit_caching: bool = false,
    supports_implicit_caching: bool = false,
    /// True for AI Gateway models verified to accept the higher long-decode
    /// full-window output bound when `max_output_tokens >= context_window` and
    /// `context_window >= full_window_long_decode_min_context_tokens`. Set by
    /// `vercel_model_policy.capabilitiesForModel`; `max_output_tokens` stays raw.
    /// A future change rendering `requestOutputTokens` in `/model` must pass
    /// `fallbackModelCapabilities` into `appendMenuItem` so this flag reaches it.
    full_window_long_decode: bool = false,
    parallel_tool_calls: ?bool = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

/// Compares two capabilities in a test. `reasoning_efforts.values` is
/// undefined past `len`, and `expectEqualDeep` on whole capabilities would
/// read it, so both copies get `.auto` there first.
pub fn expectCapabilitiesEqualForTest(expected: Capabilities, actual: Capabilities) !void {
    var defined = [2]Capabilities{ expected, actual };
    for (&defined) |*capabilities| {
        const efforts = &capabilities.reasoning_efforts;
        @memset(efforts.values[efforts.len..], .auto);
    }
    try std.testing.expectEqualDeep(defined[0], defined[1]);
}

pub const ResolveError = error{Cancelled};

pub const Resolver = struct {
    ctx: *anyopaque,
    resolve_fn: *const fn (
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        model: []const u8,
    ) ResolveError!Capabilities,
    /// Non-blocking read of already-loaded capabilities for `model`.
    /// Null when the host provides only `resolve_fn`.
    available_fn: ?*const fn (ctx: *anyopaque, model: []const u8) Capabilities = null,

    pub fn resolve(self: Resolver, arena: std.mem.Allocator, model: []const u8) ResolveError!Capabilities {
        return self.resolve_fn(self.ctx, arena, model);
    }
};

pub fn mergeCapabilities(capabilities_value: Capabilities, gateway_metadata: ?GatewayMetadata) Capabilities {
    var capabilities = capabilities_value;
    if (gateway_metadata) |metadata| {
        capabilities.catalog_listed = true;
        capabilities.supports_reasoning = metadata.supports_reasoning or metadata.reasoning_efforts.len > 0;
        capabilities.reasoning_efforts = metadata.reasoning_efforts;
        capabilities.supports_fast_mode = metadata.supports_fast_mode;
        capabilities.supports_ultrafast_mode = metadata.supports_ultrafast_mode;
        capabilities.supports_tool_use = metadata.supports_tool_use;
        capabilities.refuses_tools = metadata.refuses_tools;
        capabilities.supports_vision = metadata.supports_vision;
        capabilities.supports_file_input = metadata.supports_file_input;
        capabilities.image_input_support = image_route.supportFromCatalog(.{ .listed = .{
            .vision = metadata.supports_vision,
            .file_input = metadata.supports_file_input,
        } });
        capabilities.supports_web_search = metadata.supports_web_search;
        capabilities.supports_explicit_caching = metadata.supports_explicit_caching;
        capabilities.supports_implicit_caching = metadata.supports_implicit_caching;
        if (metadata.context_window) |window| capabilities.context_window = window;
        if (metadata.max_output_tokens) |tokens| capabilities.max_output_tokens = tokens;
    }
    return capabilities;
}

pub fn resolveCapabilities(model: []const u8, gateway_metadata: ?GatewayMetadata) Capabilities {
    return mergeCapabilities(capabilitiesForModel(model), gateway_metadata);
}

pub fn capabilitiesForModel(model: []const u8) Capabilities {
    return .{ .intrinsic_fast = std.mem.endsWith(u8, model, "-fast") };
}

pub fn resolveForApp(comptime App: type, app: *App, model: []const u8) Capabilities {
    const generic = capabilitiesForModel(model);
    var capabilities = if (comptime @hasDecl(App, "resolvedModelCapabilities"))
        app.resolvedModelCapabilities(model)
    else
        generic;
    capabilities.intrinsic_fast = capabilities.intrinsic_fast or generic.intrinsic_fast;
    return capabilities;
}

// A catalog output limit that fills the whole context window cannot bound a real request, and
// omitting the limit lets some providers stop replies at a few thousand tokens.
const full_window_output_tokens: u32 = 65_536;
const full_window_long_decode_output_tokens: u32 = 125_000;
const full_window_long_decode_min_context_tokens: u32 = 1_000_000;
const full_window_output_divisor: u32 = 8;

/// The output limit for the one retry of a reply the provider cut short before
/// any text, when the first request set no limit and the provider's default ran
/// out. A known context window bounds it as it bounds a full-window limit; null
/// when that leaves no room.
fn emptyLengthRetryOutputTokens(capabilities: Capabilities) ?u32 {
    const window = capabilities.context_window orelse return full_window_output_tokens;
    const bounded = @min(full_window_output_tokens, window / full_window_output_divisor);
    return if (bounded == 0) null else bounded;
}

test "empty length retry limit stays inside a known context window" {
    try std.testing.expectEqual(@as(?u32, 65_536), emptyLengthRetryOutputTokens(.{}));
    try std.testing.expectEqual(@as(?u32, 65_536), emptyLengthRetryOutputTokens(.{ .context_window = 1_000_000 }));
    try std.testing.expectEqual(@as(?u32, 8_192), emptyLengthRetryOutputTokens(.{ .context_window = 65_536 }));
    try std.testing.expectEqual(@as(?u32, null), emptyLengthRetryOutputTokens(.{ .context_window = 7 }));
}

/// The output limit for the rest of a turn after a reply was cut off, or null
/// to keep the limit the request had. Only an unset limit goes up, when the
/// provider's own default ran out; a catalog limit or fx's full-window bound
/// already starts at the safe ceiling and stays. When the cut reply already
/// produced more output tokens than the fallback, leave the limit unset so a
/// retry never caps output below what the provider already returned
/// (`tests/tla/agent_runtime/OutputLimit.tla` NeverLowerBelowObserved).
pub fn cutReplyOutputTokens(capabilities: Capabilities, observed_output_tokens: ?u64) ?u32 {
    if (capabilities.max_output_tokens != null) return null;
    const limit = emptyLengthRetryOutputTokens(capabilities) orelse return null;
    if (observed_output_tokens) |observed| {
        if (observed > @as(u64, limit)) return null;
    }
    return limit;
}

test "a cut reply raises only an unset limit" {
    const cases = [_]struct { capabilities: Capabilities, observed: ?u64 = null, expected: ?u32 }{
        .{ .capabilities = .{}, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 1_000_000 }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 400_000 }, .expected = 50_000 },
        .{ .capabilities = .{ .context_window = 7 }, .expected = null },
        .{ .capabilities = .{ .context_window = 256_000 }, .observed = 0, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 256_000 }, .observed = 1_000, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 256_000 }, .observed = 32_000, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 256_000 }, .observed = 32_001, .expected = null },
        .{ .capabilities = .{ .catalog_listed = true, .context_window = 1_000_000 }, .observed = 65_536, .expected = 65_536 },
        .{ .capabilities = .{ .catalog_listed = true, .context_window = 1_000_000 }, .observed = 65_537, .expected = null },
        .{ .capabilities = .{ .catalog_listed = true, .context_window = 1_000_000 }, .observed = 90_000, .expected = null },
        .{ .capabilities = .{}, .observed = @as(u64, std.math.maxInt(u32)) + 1, .expected = null },
        .{ .capabilities = .{}, .observed = std.math.maxInt(u64), .expected = null },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }, .expected = null },
        .{ .capabilities = .{ .context_window = 400_000, .max_output_tokens = 400_000 }, .expected = null },
        .{ .capabilities = .{ .context_window = 131_072, .max_output_tokens = 131_072 }, .expected = null },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 64_000 }, .observed = 1_000, .expected = null },
        .{ .capabilities = .{ .max_output_tokens = 8_192 }, .observed = 50_000, .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, cutReplyOutputTokens(case.capabilities, case.observed));
    }
}

/// Output tokens to request and reserve for one model call, or null to leave the limit unset.
pub fn requestOutputTokens(capabilities: Capabilities) ?u32 {
    const advertised = capabilities.max_output_tokens orelse return null;
    const window = capabilities.context_window orelse return advertised;
    if (advertised < window) return advertised;
    const cap = if (capabilities.full_window_long_decode and window >= full_window_long_decode_min_context_tokens)
        full_window_long_decode_output_tokens
    else
        full_window_output_tokens;
    return @min(cap, window / full_window_output_divisor);
}

test "request output limit bounds full-window catalog limits" {
    const cases = [_]struct {
        capabilities: Capabilities,
        expected: ?u32,
    }{
        .{ .capabilities = .{}, .expected = null },
        .{ .capabilities = .{ .max_output_tokens = 32_000 }, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 256_000 }, .expected = null },
        .{ .capabilities = .{ .context_window = 256_000, .max_output_tokens = 32_000 }, .expected = 32_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 131_072, .max_output_tokens = 131_072 }, .expected = 16_384 },
        .{ .capabilities = .{ .context_window = 128_000, .max_output_tokens = 256_000 }, .expected = 16_000 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, requestOutputTokens(case.capabilities));
    }
}

test "full-window output fallback allows 65536 tokens while staying inside one eighth of the context window" {
    try std.testing.expectEqual(@as(?u32, 65_536), requestOutputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }));
    try std.testing.expectEqual(@as(?u32, 65_536), requestOutputTokens(.{ .context_window = 1_048_576, .max_output_tokens = 1_048_576 }));
    try std.testing.expectEqual(@as(?u32, 62_500), requestOutputTokens(.{ .context_window = 500_000, .max_output_tokens = 500_000 }));
    try std.testing.expectEqual(@as(?u32, 32_768), requestOutputTokens(.{ .context_window = 262_144, .max_output_tokens = 262_144 }));
    try std.testing.expectEqual(@as(?u32, 65_536), emptyLengthRetryOutputTokens(.{}));
    try std.testing.expectEqual(@as(?u32, 65_536), emptyLengthRetryOutputTokens(.{ .context_window = 1_000_000 }));
    try std.testing.expectEqual(@as(?u32, 65_536), cutReplyOutputTokens(.{}, null));
    try std.testing.expectEqual(@as(?u32, 65_536), cutReplyOutputTokens(.{ .context_window = 1_000_000 }, null));
    try std.testing.expectEqual(@as(?u32, null), cutReplyOutputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }, null));
}

test "request output limit raises full-window bound to 125000 only with full_window_long_decode at or above 1M" {
    const cases = [_]struct {
        capabilities: Capabilities,
        expected: ?u32,
    }{
        // Default flag stays bounded at 65,536 even at 1M+.
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 1_000_000 }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 1_048_576, .max_output_tokens = 1_048_576 }, .expected = 65_536 },
        // Long-decode flag applies strictly at context_window >= 1,000,000 and stays capped at 125,000.
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 1_000_000, .full_window_long_decode = true }, .expected = 125_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 2_000_000, .full_window_long_decode = true }, .expected = 125_000 },
        .{ .capabilities = .{ .context_window = 1_048_576, .max_output_tokens = 1_048_576, .full_window_long_decode = true }, .expected = 125_000 },
        .{ .capabilities = .{ .context_window = 2_000_000, .max_output_tokens = 2_000_000, .full_window_long_decode = true }, .expected = 125_000 },
        .{ .capabilities = .{ .context_window = std.math.maxInt(u32), .max_output_tokens = std.math.maxInt(u32), .full_window_long_decode = true }, .expected = 125_000 },
        // Below 1,000,000 keeps the standard 65,536 ceiling / window / 8 bound.
        .{ .capabilities = .{ .context_window = 999_999, .max_output_tokens = 999_999, .full_window_long_decode = true }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 600_000, .max_output_tokens = 600_000, .full_window_long_decode = true }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 524_288, .max_output_tokens = 524_288, .full_window_long_decode = true }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 100_000, .max_output_tokens = 100_000, .full_window_long_decode = true }, .expected = 12_500 },
        .{ .capabilities = .{ .context_window = 7, .max_output_tokens = 7, .full_window_long_decode = true }, .expected = 0 },
        // Missing window or explicit limits below context_window pass through unchanged.
        .{ .capabilities = .{ .context_window = null, .max_output_tokens = 1_000_000, .full_window_long_decode = true }, .expected = 1_000_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = null, .full_window_long_decode = true }, .expected = null },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 0, .full_window_long_decode = true }, .expected = 0 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 60_000, .full_window_long_decode = true }, .expected = 60_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 65_536, .full_window_long_decode = true }, .expected = 65_536 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 200_000, .full_window_long_decode = true }, .expected = 200_000 },
        .{ .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 999_999, .full_window_long_decode = true }, .expected = 999_999 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, requestOutputTokens(case.capabilities));
    }
    // Cut-reply retries without an advertised limit remain bounded at 65,536.
    try std.testing.expectEqual(@as(?u32, 65_536), cutReplyOutputTokens(.{ .context_window = 1_000_000, .full_window_long_decode = true }, null));
    try std.testing.expectEqual(@as(?u32, null), cutReplyOutputTokens(.{ .context_window = 1_000_000, .max_output_tokens = 1_000_000, .full_window_long_decode = true }, null));
}

/// Whether a model's levels can refuse `effort`. The default effort names no
/// level, so every model takes it: no host checks it against a catalog, or
/// waits for one to check it.
pub fn effortNeedsCatalog(effort: types.ReasoningEffort) bool {
    return !effort.isDefault();
}

/// The mark a launch `--effort` puts on a session's turn settings
/// (`AgentTurnSettings.effort_if_unlisted`): `own`, the effort the session
/// runs at without the flag, which the turn that checks `launch` runs at
/// when the model does not list it. Null when `launch` needs no check
/// (`effortNeedsCatalog`), so no turn waits for the catalog.
pub fn launchEffortMark(launch: types.ReasoningEffort, own: types.ReasoningEffort) ?types.ReasoningEffort {
    return if (effortNeedsCatalog(launch)) own else null;
}

test "only a launch effort that names a level marks the turn's check" {
    const low = types.ReasoningEffort.literal("low");
    try std.testing.expectEqual(@as(?types.ReasoningEffort, low), launchEffortMark(.literal("xhigh"), low));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, low), launchEffortMark(low, low));
    // `--effort default`, `auto`, and `adaptive` all parse to the default.
    for ([_][]const u8{ "default", "auto", "adaptive" }) |name| {
        try std.testing.expectEqual(@as(?types.ReasoningEffort, null), launchEffortMark(types.ReasoningEffort.parse(name).?, low));
    }
}

pub fn reasoningEffortSupported(capabilities: Capabilities, effort: types.ReasoningEffort) bool {
    if (!effortNeedsCatalog(effort)) return true;
    for (capabilities.reasoning_efforts.slice()) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

/// Effort names from least to most reasoning. They place a level a model
/// does not list next to the ones it does; they are never sent on their own.
const effort_ladder = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

fn ladderRank(effort: types.ReasoningEffort) ?usize {
    for (effort_ladder, 0..) |name, rank| {
        if (std.mem.eql(u8, name, effort.label())) return rank;
    }
    return null;
}

/// The effort a model with the levels `listed` runs at when the person asked
/// for `wish`: the wish itself when the model lists it; otherwise the highest
/// listed level at or below it on `effort_ladder`, or the lowest listed level
/// when none is below. `auto`, a model that lists no level, and a name off the
/// ladder give `auto`, so the request names no effort and the provider uses
/// its own default. The levels come only from the provider's data for the
/// model; fx keeps no default level of its own. The wish itself stays saved,
/// so a model that lists it runs at it again.
pub fn effectiveEffortIn(listed: []const types.ReasoningEffort, wish: types.ReasoningEffort) types.ReasoningEffort {
    if (wish.isDefault() or listsEffort(listed, wish)) return wish;
    const wish_rank = ladderRank(wish) orelse return .auto;
    var below: ?types.ReasoningEffort = null;
    var below_rank: usize = 0;
    var lowest: ?types.ReasoningEffort = null;
    var lowest_rank: usize = 0;
    for (listed) |option| {
        const rank = ladderRank(option) orelse continue;
        if (rank <= wish_rank and (below == null or rank > below_rank)) {
            below = option;
            below_rank = rank;
        }
        if (lowest == null or rank < lowest_rank) {
            lowest = option;
            lowest_rank = rank;
        }
    }
    return below orelse lowest orelse .auto;
}

/// Why an effort the person chose for this run cannot be sent to `model` as
/// chosen, or null when the model lists it. A saved effort that the model
/// does not list runs at the nearest listed level (`effectiveEffort`); one
/// the person just named would change without a word, so every host says
/// so with this text (`effortVerdict`). Caller owns the returned text.
fn chosenEffortRejection(
    alloc: std.mem.Allocator,
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    model: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    if (reasoningEffortSupported(capabilities, effort)) return null;
    if (capabilities.reasoning_efforts.len == 0) {
        return try alloc.dupe(u8, "Reasoning effort is unavailable for the active model");
    }
    var set: std.ArrayList(u8) = .empty;
    defer set.deinit(alloc);
    for (capabilities.reasoning_efforts.slice(), 0..) |option, index| {
        if (index > 0) try set.appendSlice(alloc, ", ");
        try set.appendSlice(alloc, option.label());
    }
    // Every host shows this text as it is. An effort's name has only the
    // characters `types.ReasoningEffort` takes, but a model id comes from a
    // flag or a catalog and can hold escape bytes, so it is made
    // terminal-safe here, once for every host.
    return try alloc.print(
        "Reasoning effort \"{s}\" is not available for model \"{f}\" (available: {s})",
        .{ effort.label(), text_utils.terminalSafe(model), set.items },
    );
}

/// What a model's levels say about an effort the person chose for a run.
/// Every host decides with `effortVerdict` and applies its own rule to the
/// answer: fx ask refuses the run, fx acp refuses the request that set the
/// effort, and the terminal runs the turn at the session's own effort.
const EffortVerdict = union(enum) {
    /// The model lists it, or it is the default.
    listed,
    /// The model's catalog could not be read, so nothing names its levels,
    /// and the effort stands; the request fits it as it fits a saved effort.
    catalog_unread,
    /// The model does not list it: why, safe for a terminal. Owned.
    unlisted: []u8,

    pub fn deinit(self: EffortVerdict, alloc: std.mem.Allocator) void {
        switch (self) {
            .unlisted => |reason| alloc.free(reason),
            .listed, .catalog_unread => {},
        }
    }
};

/// A model's capabilities, and whether they came from its catalog.
pub const CatalogRead = struct {
    capabilities: Capabilities,
    catalog_read: bool,
};

/// What the turn that checked a launch effort settled: the effort it runs
/// at, and whether the model refused the launch effort, which no later
/// session of the launch tries again. A refused effort can equal the one
/// the turn runs at, such as a launch effort equal to the session's own.
pub const SettledLaunchEffort = struct {
    effort: types.ReasoningEffort,
    refused: bool,
};

/// The one decision on an effort the person chose: `catalog_read` says
/// whether `capabilities` came from the model's catalog, or only from what
/// fx knows without it.
pub fn effortVerdict(
    alloc: std.mem.Allocator,
    capabilities: Capabilities,
    catalog_read: bool,
    effort: types.ReasoningEffort,
    model: []const u8,
) std.mem.Allocator.Error!EffortVerdict {
    if (reasoningEffortSupported(capabilities, effort)) return .listed;
    if (!catalog_read) return .catalog_unread;
    return .{ .unlisted = (try chosenEffortRejection(alloc, capabilities, effort, model)).? };
}

test "effortVerdict lists, refuses with a terminal-safe reason, or lets the effort stand when the catalog was not read" {
    const alloc = std.testing.allocator;
    const capabilities = Capabilities{ .reasoning_efforts = .fromSlice(&.{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") }) };
    try std.testing.expectEqual(EffortVerdict.listed, try effortVerdict(alloc, capabilities, true, .literal("high"), "m"));
    try std.testing.expectEqual(EffortVerdict.listed, try effortVerdict(alloc, capabilities, false, .auto, "m"));
    try std.testing.expectEqual(EffortVerdict.catalog_unread, try effortVerdict(alloc, capabilities, false, .literal("xhigh"), "m"));
    const refused = try effortVerdict(alloc, capabilities, true, .literal("xhigh"), "openai/\x1b[31mred");
    defer refused.deinit(alloc);
    try std.testing.expect(std.mem.findScalar(u8, refused.unlisted, 0x1b) == null);
    try std.testing.expect(std.mem.find(u8, refused.unlisted, "(available: low, high)") != null);
}

/// The notice for a launch effort that the model does not list: why, from
/// `effortVerdict`, and the effort fx uses instead. Caller owns it.
pub fn unlistedEffortNotice(alloc: std.mem.Allocator, reason: []const u8, used: types.ReasoningEffort) std.mem.Allocator.Error![]u8 {
    if (used.isDefault()) return alloc.print("{s}. fx uses the model's default effort instead.", .{reason});
    return alloc.print("{s}. fx uses {s} instead.", .{ reason, used.displayLabel() });
}

pub fn effectiveEffort(capabilities: Capabilities, wish: types.ReasoningEffort) types.ReasoningEffort {
    return effectiveEffortIn(capabilities.reasoning_efforts.slice(), wish);
}

/// The lowest level on `effort_ladder` in `listed`, `none` included, or null
/// when none is ranked. Never returns `.auto` or truncates slices past
/// `types.ReasoningEffort.max_options`.
pub fn lowestReasoningEffortIn(listed: []const types.ReasoningEffort) ?types.ReasoningEffort {
    const lowest = effectiveEffortIn(listed, .literal("none"));
    return if (lowest.isDefault()) null else lowest;
}

/// The lowest ranked reasoning effort `capabilities` lists, or null.
pub fn lowestReasoningEffort(capabilities: Capabilities) ?types.ReasoningEffort {
    return lowestReasoningEffortIn(capabilities.reasoning_efforts.slice());
}

/// The name of the effort the model runs at for `wish`, as `effectiveEffort`
/// picks it, or "" for the provider's default. Borrows `wish` when the model
/// lists it; a level fitted in its place is a static ladder name.
pub fn effectiveEffortLabel(capabilities: Capabilities, wish: *const types.ReasoningEffort) []const u8 {
    const runs_at = effectiveEffort(capabilities, wish.*);
    if (runs_at.isDefault()) return "";
    if (runs_at.eql(wish.*)) return wish.displayLabel();
    const rank = ladderRank(runs_at) orelse return "";
    return effort_ladder[rank];
}

/// The menu position of the effort the model runs at for `effort`
/// (`effectiveEffort`): 0 for `default`, then each listed level.
pub fn reasoningEffortIndex(capabilities: Capabilities, effort: types.ReasoningEffort) usize {
    const runs_at = effectiveEffort(capabilities, effort);
    if (runs_at.isDefault()) return 0;
    for (capabilities.reasoning_efforts.slice(), 0..) |option, i| {
        if (option.eql(runs_at)) return i + 1;
    }
    return 0;
}

pub fn reasoningEffortAtIndex(capabilities: Capabilities, index: usize) types.ReasoningEffort {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return .auto;
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len];
}

fn reasoningEffortLabelAtIndex(capabilities: *const Capabilities, index: usize) []const u8 {
    if (index == 0 or capabilities.reasoning_efforts.len == 0) return "default";
    return capabilities.reasoning_efforts.values[(index - 1) % capabilities.reasoning_efforts.len].displayLabel();
}

pub fn reasoningEffortOptionCount(capabilities: Capabilities) usize {
    return if (capabilities.reasoning_efforts.len == 0) 0 else capabilities.reasoning_efforts.len + 1;
}

/// The effort after `current` in the cycle `default`, then each level the
/// model declares in its order, then `default` again. The Gateway catalog
/// lists levels lowest first; a custom connection keeps the order of its
/// settings. Null when the model declares no levels.
///
/// A level the model does not declare, such as one saved for another model,
/// steps on from the level the model runs at for it (`effectiveEffort`).
pub fn nextReasoningEffort(capabilities: Capabilities, current: types.ReasoningEffort) ?types.ReasoningEffort {
    const count = reasoningEffortOptionCount(capabilities);
    if (count == 0) return null;
    return reasoningEffortAtIndex(capabilities, (reasoningEffortIndex(capabilities, current) + 1) % count);
}

pub fn resolveProviderOptionsForCapabilities(
    capabilities: Capabilities,
    effort: types.ReasoningEffort,
    fast_mode: bool,
) ResolvedProviderOptions {
    var resolved: ResolvedProviderOptions = .{
        .parallel_tool_calls = capabilities.parallel_tool_calls,
    };
    const runs_at = effectiveEffort(capabilities, effort);
    if (!runs_at.isDefault()) resolved.reasoning = runs_at;
    resolved.fast = fast_mode and capabilities.supports_fast_mode;
    resolved.tool_history_as_text = capabilities.refuses_tools;
    return resolved;
}

test "a saved effort the model does not list runs at the highest listed level at or below it, else the lowest" {
    const effort = types.ReasoningEffort.literal;
    const neon = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high"), effort("xhigh") };
    const carbon = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high") };
    const gap = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const custom = [_]types.ReasoningEffort{ effort("fast"), effort("deep") };
    const Case = struct { listed: []const types.ReasoningEffort, wish: types.ReasoningEffort, sent: ?types.ReasoningEffort };
    const cases = [_]Case{
        .{ .listed = &neon, .wish = effort("max"), .sent = effort("xhigh") },
        .{ .listed = &neon, .wish = effort("high"), .sent = effort("high") },
        .{ .listed = &carbon, .wish = effort("xhigh"), .sent = effort("high") },
        .{ .listed = &carbon, .wish = effort("minimal"), .sent = effort("low") },
        .{ .listed = &carbon, .wish = effort("none"), .sent = effort("low") },
        .{ .listed = &gap, .wish = effort("medium"), .sent = effort("low") },
        // A name off the ladder cannot be placed, so nothing is sent and the
        // provider uses its own default.
        .{ .listed = &gap, .wish = effort("think-hard"), .sent = null },
        .{ .listed = &custom, .wish = effort("high"), .sent = null },
        .{ .listed = &custom, .wish = effort("deep"), .sent = effort("deep") },
        .{ .listed = &.{}, .wish = effort("high"), .sent = null },
        .{ .listed = &neon, .wish = .auto, .sent = null },
    };
    for (cases) |case| {
        const caps = Capabilities{ .reasoning_efforts = .fromSlice(case.listed) };
        const sent = resolveProviderOptionsForCapabilities(caps, case.wish, false).reasoning;
        if (case.sent) |want| {
            try std.testing.expect(sent != null and sent.?.eql(want));
        } else {
            try std.testing.expectEqual(@as(?types.ReasoningEffort, null), sent);
        }
    }

    // Menus and Ctrl+T stand on the level the model runs at, not on default.
    const neon_caps = Capabilities{ .reasoning_efforts = .fromSlice(&neon) };
    try std.testing.expectEqual(@as(usize, 4), reasoningEffortIndex(neon_caps, effort("max")));
    try std.testing.expect(nextReasoningEffort(neon_caps, effort("max")).?.eql(.auto));
    const carbon_caps = Capabilities{ .reasoning_efforts = .fromSlice(&carbon) };
    try std.testing.expect(nextReasoningEffort(carbon_caps, effort("minimal")).?.eql(effort("medium")));
}

test "effort updates send the session's first effort through the same check as the current one" {
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const caps = Capabilities{ .reasoning_efforts = .fromSlice(&listed) };
    const current = resolveProviderOptionsForCapabilities(caps, effort("low"), false);
    try std.testing.expect(current.reasoning.?.eql(effort("low")));

    const anchored = withEffortUpdates(caps, current, effort("high"));
    try std.testing.expect(anchored.reasoning.?.eql(effort("high")));
    try std.testing.expectEqual(@as(usize, 2), anchored.effort_updates.?.listed.len);
    // Auto sends no request effort, and a value the model does not list sends
    // the level it fits to.
    try std.testing.expect(withEffortUpdates(caps, current, .auto).reasoning == null);
    try std.testing.expect(withEffortUpdates(caps, current, effort("max")).reasoning.?.eql(effort("high")));
}

/// The effort an update names for a turn on `auto`, and the one the model
/// runs at for a request that names none: OpenAI's default. Only OpenAI
/// models take effort changes as messages.
const default_update_effort = types.ReasoningEffort.literal("medium");

/// Whether the model lists `effort`. The turn-start decision and the request
/// writer both ask this, so an update the writer leaves out never counts as
/// sent.
pub fn listsEffort(listed: []const types.ReasoningEffort, effort: types.ReasoningEffort) bool {
    for (listed) |option| {
        if (option.eql(effort)) return true;
    }
    return false;
}

/// How many effort update messages a request with `options` writes for
/// `messages`, as the request writer picks them (`EffortUpdates.sends`).
/// Their efforts go to `labels`, comma-separated. A label is written only
/// whole; when the next one does not fit, the list ends with "…", so a
/// trace never shows a cut label or hides that some are missing.
pub fn sentEffortUpdates(options: ResolvedProviderOptions, messages: []const types.ChatMessage, labels: *std.Io.Writer) usize {
    const updates = options.effort_updates orelse return 0;
    var count: usize = 0;
    var listed_all = true;
    for (messages) |message| {
        const update = message.effort_update orelse continue;
        if (!updates.sends(update)) continue;
        if (listed_all) listed_all = writeEffortLabel(labels, if (count > 0) "," else "", update.label());
        count += 1;
    }
    return count;
}

const more_labels = ",…";

/// Writes `separator` and `label` if they fit with room left for a later
/// `more_labels`, and returns true. Otherwise writes `separator` and "…"
/// and returns false.
fn writeEffortLabel(labels: *std.Io.Writer, separator: []const u8, label: []const u8) bool {
    const fits = labels.unusedCapacityLen() >= separator.len + label.len + more_labels.len;
    const text = if (fits) label else "…";
    // The room was checked above, and the labels only feed a trace line, so
    // a failed write could cost trace text but never the request.
    labels.print("{s}{s}", .{ separator, text }) catch {};
    return fits;
}

test "a request counts the effort updates its writer prints, and names them" {
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "one", .effort_update = effort("low") },
        .{ .role = .user, .content = "two", .effort_update = effort("max") },
        .{ .role = .user, .content = "three", .effort_update = effort("high") },
        .{ .role = .user, .content = "four" },
    };
    var buffer: [32]u8 = undefined;
    var labels: std.Io.Writer = .fixed(&buffer);
    const options: ResolvedProviderOptions = .{ .effort_updates = .{ .listed = .fromSlice(&listed) } };
    try std.testing.expectEqual(@as(usize, 2), sentEffortUpdates(options, &messages, &labels));
    try std.testing.expectEqualStrings("low,high", labels.buffered());
    var none: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectEqual(@as(usize, 0), sentEffortUpdates(.{}, &messages, &none));

    // A label that does not fit whole is not cut: the list says some are
    // missing, and the count still has them all.
    var short: std.Io.Writer = .fixed(buffer[0..10]);
    try std.testing.expectEqual(@as(usize, 2), sentEffortUpdates(options, &messages, &short));
    try std.testing.expectEqualStrings("low,…", short.buffered());
}

/// The effort the model runs at for a request whose own effort is `named`:
/// the level it fits to (`effectiveEffortIn`), or the provider's default when
/// it is `auto` or nothing fits, which the request leaves out.
pub fn requestEffort(listed: []const types.ReasoningEffort, named: types.ReasoningEffort) types.ReasoningEffort {
    const runs_at = effectiveEffortIn(listed, named);
    if (!runs_at.isDefault()) return runs_at;
    return default_update_effort;
}

/// The update a turn that asks for `asked` sends when the model runs at
/// `runs_at`: the level `asked` fits to (`effectiveEffortIn`), and none when
/// the model already runs there or nothing fits, since the provider rejects
/// a level it does not list.
pub fn effortUpdate(listed: []const types.ReasoningEffort, runs_at: types.ReasoningEffort, asked: types.ReasoningEffort) ?types.ReasoningEffort {
    const sent = if (asked.isDefault()) default_update_effort else effectiveEffortIn(listed, asked);
    if (sent.isDefault() or sent.eql(runs_at) or !listsEffort(listed, sent)) return null;
    return sent;
}

test "a turn's update is the effort it asks for, unless the model runs there or does not list it" {
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high") };
    try std.testing.expect(effortUpdate(&listed, effort("high"), effort("low")).?.eql(effort("low")));
    try std.testing.expect(effortUpdate(&listed, effort("low"), effort("low")) == null);
    try std.testing.expect(effortUpdate(&listed, effort("high"), .auto).?.eql(effort("medium")));
    try std.testing.expect(effortUpdate(&listed, effort("medium"), .auto) == null);
    // An effort the model does not list asks for the level it fits to.
    try std.testing.expect(effortUpdate(&listed, effort("high"), effort("max")) == null);
    try std.testing.expect(effortUpdate(&listed, effort("low"), effort("max")).?.eql(effort("high")));
    try std.testing.expect(effortUpdate(&listed, effort("low"), effort("think-hard")) == null);
    // A request that names auto runs at the default, and one that names an
    // effort the model does not list runs at the level it fits to.
    try std.testing.expect(requestEffort(&listed, .auto).eql(effort("medium")));
    try std.testing.expect(requestEffort(&listed, effort("max")).eql(effort("high")));
    try std.testing.expect(requestEffort(&listed, effort("think-hard")).eql(effort("medium")));
    try std.testing.expect(requestEffort(&listed, effort("high")).eql(effort("high")));
}

/// `options` for a model that takes effort changes as messages: the request
/// names the session's first effort, `anchor`, through the same check as the
/// current one, and later changes go as updates.
pub fn withEffortUpdates(capabilities: Capabilities, options: ResolvedProviderOptions, anchor: types.ReasoningEffort) ResolvedProviderOptions {
    var anchored = options;
    anchored.reasoning = resolveProviderOptionsForCapabilities(capabilities, anchor, false).reasoning;
    anchored.effort_updates = .{ .listed = capabilities.reasoning_efforts };
    return anchored;
}

/// Whether a turn's requests ask for Fast. Ultrafast replaces Fast while it is on, and the
/// setting keeps Fast so that it comes back when Ultrafast turns off.
pub fn requestsFastMode(fast_mode: bool, ultrafast_mode: bool) bool {
    return fast_mode and !ultrafast_mode;
}

/// Ultrafast is an explicit, catalog-verified OpenAI Gateway opt-in. Unlike Fast,
/// unsupported or unknown capabilities must not silently downgrade before sending.
pub fn resolveUltrafastProviderOptions(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
) error{UltrafastUnavailable}!ResolvedProviderOptions {
    var options = resolveProviderOptionsForCapabilities(capabilities, effort, fast_mode);
    if (!ultrafast_mode) return options;
    if (!ultrafastSupported(capabilities, provider, model)) return error.UltrafastUnavailable;
    options.fast = false;
    options.ultrafast = true;
    return options;
}

/// Ultrafast goes only to OpenAI models on AI Gateway.
pub fn ultrafastRoute(provider: model_provider.ProviderId, model: []const u8) bool {
    return provider == .gateway and std.mem.startsWith(u8, model, "openai/");
}

/// The one rule for whether fx may turn on, offer, or send Ultrafast for `model` under `provider`: the
/// model is on the Ultrafast route and its catalog entry has the tier. A catalog entry with the tier off
/// the route does not count, because every request for it would fail.
pub fn ultrafastSupported(capabilities: Capabilities, provider: model_provider.ProviderId, model: []const u8) bool {
    return ultrafastRoute(provider, model) and capabilities.supports_ultrafast_mode;
}

/// `capabilities` with Ultrafast kept only where `ultrafastSupported` allows it, for code that reads the
/// capability flag of a model under a known provider.
pub fn withUltrafastRule(capabilities: Capabilities, provider: model_provider.ProviderId, model: []const u8) Capabilities {
    var ruled = capabilities;
    ruled.supports_ultrafast_mode = ultrafastSupported(capabilities, provider, model);
    return ruled;
}

/// `loading` and `unconfirmed` are the two unknown answers: the catalog entry has not loaded yet, or the
/// catalog finished without it.
pub const UltrafastAvailability = enum { available, missing, loading, unconfirmed };

/// What fx knows about `model`'s Ultrafast mode, from one read of its capabilities. A model off the
/// Ultrafast route never has it. On the route only a catalog entry can say it has none, so before that
/// entry loads the answer is unknown.
pub fn ultrafastAvailability(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    model: []const u8,
) UltrafastAvailability {
    if (ultrafastSupported(capabilities, provider, model)) return .available;
    if (!ultrafastRoute(provider, model) or capabilities.catalog_listed) return .missing;
    return if (capabilities.catalog_loading) .loading else .unconfirmed;
}

/// What fx knows about a model's fast mode, with the same unknown answers as `UltrafastAvailability`.
pub const FastAvailability = enum { available, missing, loading, unconfirmed };

/// What fx knows about `model`'s fast mode, from one read of its capabilities. The providers whose catalog decides
/// fast mode are AI Gateway, Codex, and Grok. A model they do not list is unknown until the catalog finishes loading.
/// A model the catalog lists without fast mode has none, and so does any model of another provider.
pub fn fastAvailability(capabilities: Capabilities, provider: model_provider.ProviderId) FastAvailability {
    if (capabilities.supports_fast_mode) return .available;
    if (!catalogDecidesFast(provider) or capabilities.catalog_listed) return .missing;
    return if (capabilities.catalog_loading) .loading else .unconfirmed;
}

/// Whether the fast mark shows for the active model. Once the catalog answers, it shows exactly when requests run
/// fast, as `resolveProviderOptionsForCapabilities` decides, and a model that is fast by itself always shows it.
/// While the catalog still loads, `fast_mode_model_bound` (fast mode was chosen with this model) stands in for the
/// model's support so a bound choice does not flicker at startup, although a request sent before the catalog answers
/// does not ask for fast yet.
pub fn fastMarkShown(
    capabilities: Capabilities,
    provider: model_provider.ProviderId,
    fast_mode: bool,
    fast_mode_model_bound: bool,
) bool {
    if (capabilities.intrinsic_fast) return true;
    if (!fast_mode) return false;
    return switch (fastAvailability(capabilities, provider)) {
        .available => true,
        .loading => fast_mode_model_bound,
        .missing, .unconfirmed => false,
    };
}

test "fast mark follows the catalog's answer, and the model binding only while the catalog loads" {
    const listed_fast = Capabilities{ .supports_fast_mode = true, .catalog_listed = true };
    const listed_slow = Capabilities{ .catalog_listed = true };
    const loading = Capabilities{ .catalog_loading = true };
    const unlisted = Capabilities{};
    const intrinsic = Capabilities{ .intrinsic_fast = true, .catalog_listed = true };
    const cases = [_]struct {
        capabilities: Capabilities,
        provider: model_provider.ProviderId = .gateway,
        fast_mode: bool,
        bound: bool,
        expected: bool,
    }{
        .{ .capabilities = listed_fast, .fast_mode = true, .bound = false, .expected = true },
        .{ .capabilities = listed_fast, .fast_mode = false, .bound = true, .expected = false },
        .{ .capabilities = listed_slow, .fast_mode = true, .bound = true, .expected = false },
        .{ .capabilities = loading, .fast_mode = true, .bound = true, .expected = true },
        .{ .capabilities = loading, .fast_mode = true, .bound = false, .expected = false },
        .{ .capabilities = unlisted, .fast_mode = true, .bound = true, .expected = false },
        .{ .capabilities = loading, .provider = .google, .fast_mode = true, .bound = true, .expected = false },
        .{ .capabilities = intrinsic, .fast_mode = false, .bound = false, .expected = true },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, fastMarkShown(case.capabilities, case.provider, case.fast_mode, case.bound));
    }
}

fn catalogDecidesFast(provider: model_provider.ProviderId) bool {
    return provider == .gateway or provider == .codex or provider == .grok;
}

test "fast availability says what is known about a model's fast mode" {
    const fast = Capabilities{ .supports_fast_mode = true, .catalog_listed = true };
    const cases = [_]struct {
        capabilities: Capabilities,
        provider: model_provider.ProviderId,
        expected: FastAvailability,
    }{
        .{ .capabilities = fast, .provider = .gateway, .expected = .available },
        .{ .capabilities = .{ .supports_fast_mode = true }, .provider = .codex, .expected = .available },
        .{ .capabilities = .{ .catalog_listed = true }, .provider = .gateway, .expected = .missing },
        .{ .capabilities = .{ .catalog_listed = true, .catalog_loading = true }, .provider = .gateway, .expected = .missing },
        .{ .capabilities = .{}, .provider = .codex, .expected = .unconfirmed },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .codex, .expected = .loading },
        .{ .capabilities = .{ .catalog_listed = true }, .provider = .codex, .expected = .missing },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .grok, .expected = .loading },
        .{ .capabilities = .{}, .provider = .grok, .expected = .unconfirmed },
        .{ .capabilities = .{ .catalog_listed = true }, .provider = .grok, .expected = .missing },
        .{ .capabilities = .{}, .provider = .google, .expected = .missing },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .google, .expected = .missing },
        .{ .capabilities = .{}, .provider = .{ .configured = .{ .len = 0 } }, .expected = .missing },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .{ .configured = .{ .len = 0 } }, .expected = .missing },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .gateway, .expected = .loading },
        .{ .capabilities = .{}, .provider = .gateway, .expected = .unconfirmed },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, fastAvailability(case.capabilities, case.provider));
    }
}

test "Ultrafast availability is unknown only for a Gateway OpenAI model whose catalog entry has not loaded" {
    const priced = Capabilities{ .supports_ultrafast_mode = true, .catalog_listed = true };
    const listed = Capabilities{ .catalog_listed = true };
    const cases = [_]struct {
        capabilities: Capabilities,
        provider: model_provider.ProviderId,
        model: []const u8,
        expected: UltrafastAvailability,
        supported: bool,
    }{
        .{ .capabilities = priced, .provider = .gateway, .model = "openai/gpt-6-astra", .expected = .available, .supported = true },
        .{ .capabilities = listed, .provider = .gateway, .model = "openai/gpt-5.6-sol", .expected = .missing, .supported = false },
        .{ .capabilities = .{}, .provider = .gateway, .model = "openai/gpt-6-astra", .expected = .unconfirmed, .supported = false },
        .{ .capabilities = .{ .catalog_loading = true }, .provider = .gateway, .model = "openai/gpt-6-astra", .expected = .loading, .supported = false },
        // A loaded entry decides even when another catalog read is still in flight.
        .{ .capabilities = .{ .catalog_listed = true, .catalog_loading = true }, .provider = .gateway, .model = "openai/gpt-5.6-sol", .expected = .missing, .supported = false },
        .{ .capabilities = .{}, .provider = .gateway, .model = "google/gemini-4-neon", .expected = .missing, .supported = false },
        .{ .capabilities = .{}, .provider = .google, .model = "gemini-4-neon", .expected = .missing, .supported = false },
        .{ .capabilities = priced, .provider = .codex, .model = "openai/gpt-6-astra", .expected = .missing, .supported = false },
        // An OpenAI-owned catalog entry with the tier off the `openai/` route.
        .{ .capabilities = priced, .provider = .gateway, .model = "partner/gpt-6-astra", .expected = .missing, .supported = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, ultrafastAvailability(case.capabilities, case.provider, case.model));
        try std.testing.expectEqual(case.supported, ultrafastSupported(case.capabilities, case.provider, case.model));
        try std.testing.expectEqual(case.supported, withUltrafastRule(case.capabilities, case.provider, case.model).supports_ultrafast_mode);
    }
}

test "a merged catalog entry marks its capabilities as listed" {
    try std.testing.expect(!resolveCapabilities("openai/gpt-6-astra", null).catalog_listed);
    try std.testing.expect(resolveCapabilities("openai/gpt-6-astra", .{}).catalog_listed);
}

test "Ultrafast requires explicit opt-in and verified OpenAI Gateway capability" {
    const caps = Capabilities{ .supports_fast_mode = true, .supports_ultrafast_mode = true };
    const normal = try resolveUltrafastProviderOptions(caps, .gateway, "openai/gpt-6-astra", .auto, true, false);
    try std.testing.expect(normal.fast and !normal.ultrafast);
    const ultra = try resolveUltrafastProviderOptions(caps, .gateway, "openai/gpt-6-astra", .auto, true, true);
    try std.testing.expect(ultra.ultrafast and !ultra.fast);
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(.{}, .gateway, "openai/gpt-6-astra", .auto, false, true));
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(caps, .codex, "openai/gpt-6-astra", .auto, false, true));
    try std.testing.expectError(error.UltrafastUnavailable, resolveUltrafastProviderOptions(caps, .gateway, "anthropic/model", .auto, false, true));
}

test "capabilities infer intrinsic fast identity but not controls from model IDs" {
    const models = [_]struct { id: []const u8, intrinsic_fast: bool }{
        .{ .id = "openai/gpt-5.6-sol", .intrinsic_fast = false },
        .{ .id = "anthropic/claude-opus-4.8", .intrinsic_fast = false },
        .{ .id = "zai/glm-5.2", .intrinsic_fast = false },
        .{ .id = "zai/glm-5.2-fast", .intrinsic_fast = true },
        .{ .id = "provider/breakfast", .intrinsic_fast = false },
    };
    for (models) |model| {
        const capabilities = capabilitiesForModel(model.id);
        try std.testing.expectEqual(@as(usize, 0), capabilities.reasoning_efforts.len);
        try std.testing.expect(!capabilities.supports_fast_mode);
        try std.testing.expectEqual(model.intrinsic_fast, capabilities.intrinsic_fast);
    }
}

test "resolveForApp adds intrinsic fast identity to provider capabilities" {
    const App = struct {
        pub fn resolvedModelCapabilities(_: *@This(), _: []const u8) Capabilities {
            return .{};
        }
    };
    var app = App{};

    try std.testing.expect(resolveForApp(App, &app, "provider/model-fast").intrinsic_fast);
    try std.testing.expect(!resolveForApp(App, &app, "provider/model-default").intrinsic_fast);
}

test "mergeCapabilities preserves provider controls and supplied fallback policy" {
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const capabilities = mergeCapabilities(.{ .intrinsic_fast = true }, .{
        .reasoning_efforts = .fromSlice(&efforts),
        .supports_fast_mode = true,
        .supports_tool_use = true,
        .supports_vision = true,
        .supports_file_input = true,
        .supports_web_search = true,
        .supports_explicit_caching = true,
        .supports_implicit_caching = true,
        .context_window = 300_000,
        .max_output_tokens = 32_000,
    });

    try std.testing.expect(capabilities.supports_reasoning);
    try std.testing.expect(capabilities.intrinsic_fast);
    try std.testing.expectEqual(@as(usize, 2), capabilities.reasoning_efforts.len);
    try std.testing.expectEqualStrings("future-tier", capabilities.reasoning_efforts.values[0].label());
    try std.testing.expect(capabilities.supports_fast_mode);
    try std.testing.expect(capabilities.supports_tool_use);
    try std.testing.expect(capabilities.supports_vision);
    try std.testing.expect(capabilities.supports_file_input);
    try std.testing.expect(capabilities.supports_web_search);
    try std.testing.expect(capabilities.supports_explicit_caching);
    try std.testing.expect(capabilities.supports_implicit_caching);
    try std.testing.expectEqual(@as(?u32, 300_000), capabilities.context_window);
    try std.testing.expectEqual(@as(?u32, 32_000), capabilities.max_output_tokens);
}

test "image input support distinguishes unknown native and non native capability" {
    try std.testing.expectEqual(
        ImageInputSupport.unknown,
        capabilitiesForModel("provider/unknown").image_input_support,
    );

    for ([_]bool{ false, true }) |file_input| {
        const native = mergeCapabilities(.{}, .{
            .supports_vision = true,
            .supports_file_input = file_input,
        });
        try std.testing.expectEqual(ImageInputSupport.native, native.image_input_support);

        const non_native = mergeCapabilities(.{}, .{
            .supports_vision = false,
            .supports_file_input = file_input,
        });
        try std.testing.expectEqual(ImageInputSupport.non_native, non_native.image_input_support);
    }
}

test "reasoning effort picker helpers prepend default and preserve Gateway order" {
    const efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const capabilities = Capabilities{ .reasoning_efforts = .fromSlice(&efforts) };

    try std.testing.expectEqual(@as(usize, 3), reasoningEffortOptionCount(capabilities));
    try std.testing.expect(reasoningEffortAtIndex(capabilities, 0).isDefault());
    try std.testing.expectEqualStrings("future-tier", reasoningEffortLabelAtIndex(&capabilities, 1));
    try std.testing.expectEqualStrings("high", reasoningEffortLabelAtIndex(&capabilities, 2));
    try std.testing.expectEqual(@as(usize, 1), reasoningEffortIndex(capabilities, types.ReasoningEffort.literal("future-tier")));
    try std.testing.expectEqual(@as(usize, 0), reasoningEffortIndex(capabilities, types.ReasoningEffort.literal("stale")));
}

test "next reasoning effort steps from default through the declared levels and back to default" {
    const low = types.ReasoningEffort.literal("low");
    const medium = types.ReasoningEffort.literal("medium");
    const high = types.ReasoningEffort.literal("high");
    const capabilities = Capabilities{ .reasoning_efforts = .fromSlice(&.{ low, medium, high }) };

    try std.testing.expect(nextReasoningEffort(capabilities, .auto).?.eql(low));
    try std.testing.expect(nextReasoningEffort(capabilities, low).?.eql(medium));
    try std.testing.expect(nextReasoningEffort(capabilities, medium).?.eql(high));
    try std.testing.expect(nextReasoningEffort(capabilities, high).?.isDefault());
    // A level saved for another model steps on from the level it fits to; one
    // no listed level stands for runs at default, so the next is the first.
    try std.testing.expect(nextReasoningEffort(capabilities, types.ReasoningEffort.literal("max")).?.isDefault());
    try std.testing.expect(nextReasoningEffort(capabilities, types.ReasoningEffort.literal("stale")).?.eql(low));

    // One level toggles with `default`.
    const single = Capabilities{ .reasoning_efforts = .fromSlice(&.{high}) };
    try std.testing.expect(nextReasoningEffort(single, .auto).?.eql(high));
    try std.testing.expect(nextReasoningEffort(single, high).?.isDefault());

    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), nextReasoningEffort(.{}, .auto));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), nextReasoningEffort(.{}, high));
}

test "request controls form a total fail-closed state machine" {
    const declared_efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
    const selected = types.ReasoningEffort.literal("future-tier");
    const stale = types.ReasoningEffort.literal("stale");
    const cases = [_]struct {
        capabilities: Capabilities,
        effort: types.ReasoningEffort,
        fast_mode: bool,
        expected_effort: ?[]const u8,
        expected_fast: bool,
    }{
        .{ .capabilities = .{}, .effort = .auto, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{}, .effort = selected, .fast_mode = true, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = .auto, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = selected, .fast_mode = false, .expected_effort = "future-tier", .expected_fast = false },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = stale, .fast_mode = false, .expected_effort = null, .expected_fast = false },
        .{ .capabilities = .{ .supports_fast_mode = true }, .effort = .auto, .fast_mode = true, .expected_effort = null, .expected_fast = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts), .supports_fast_mode = true }, .effort = selected, .fast_mode = true, .expected_effort = "future-tier", .expected_fast = true },
    };

    for (cases) |case| {
        const resolved = resolveProviderOptionsForCapabilities(case.capabilities, case.effort, case.fast_mode);
        try std.testing.expectEqual(case.expected_fast, resolved.fast);
        if (case.expected_effort) |expected| {
            try std.testing.expectEqualStrings(expected, resolved.reasoning.?.label());
        } else {
            try std.testing.expect(resolved.reasoning == null);
        }
    }
}

test "request controls remain safe across repeated state transitions" {
    const declared_efforts = [_]types.ReasoningEffort{
        types.ReasoningEffort.literal("future-tier"),
        types.ReasoningEffort.literal("high"),
    };
    const states = [_]struct {
        capabilities: Capabilities,
        effort: types.ReasoningEffort,
        fast_mode: bool,
    }{
        .{ .capabilities = .{}, .effort = .auto, .fast_mode = false },
        .{ .capabilities = .{}, .effort = types.ReasoningEffort.literal("future-tier"), .fast_mode = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts) }, .effort = types.ReasoningEffort.literal("future-tier"), .fast_mode = true },
        .{ .capabilities = .{ .reasoning_efforts = .fromSlice(&declared_efforts), .supports_fast_mode = true }, .effort = types.ReasoningEffort.literal("high"), .fast_mode = true },
        .{ .capabilities = .{ .supports_fast_mode = true }, .effort = types.ReasoningEffort.literal("stale"), .fast_mode = false },
    };

    var transition: usize = 0;
    while (transition < 1_000) : (transition += 1) {
        const state = states[transition % states.len];
        const resolved = resolveProviderOptionsForCapabilities(state.capabilities, state.effort, state.fast_mode);
        if (resolved.reasoning) |effort| {
            try std.testing.expect(reasoningEffortSupported(state.capabilities, effort));
            try std.testing.expect(effort.eql(state.effort));
        }
        try std.testing.expect(!resolved.fast or (state.fast_mode and state.capabilities.supports_fast_mode));
    }
}

test "generic fallback capabilities contain no vendor policy" {
    const fallback = capabilitiesForModel("anthropic/claude-any");
    try std.testing.expect(fallback.context_window == null);
}

test "chosenEffortRejection accepts default and advertised efforts" {
    const alloc = std.testing.allocator;
    const capabilities = Capabilities{
        .reasoning_efforts = .fromSlice(&.{
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("high"),
        }),
    };
    try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(alloc, capabilities, .auto, "provider/model"));
    try std.testing.expectEqual(@as(?[]u8, null), try chosenEffortRejection(alloc, capabilities, .literal("high"), "provider/model"));
}

test "chosenEffortRejection names the advertised set" {
    const alloc = std.testing.allocator;
    const capabilities = Capabilities{
        .reasoning_efforts = .fromSlice(&.{
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("high"),
        }),
    };
    const rejection = (try chosenEffortRejection(alloc, capabilities, .literal("max"), "provider/model")).?;
    defer alloc.free(rejection);
    try std.testing.expect(std.mem.find(u8, rejection, "\"max\"") != null);
    try std.testing.expect(std.mem.find(u8, rejection, "provider/model") != null);
    try std.testing.expect(std.mem.find(u8, rejection, "low, high") != null);
}

test "chosenEffortRejection keeps the escape bytes of a model id off the terminal" {
    const alloc = std.testing.allocator;
    const capabilities = Capabilities{
        .reasoning_efforts = .fromSlice(&.{
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("high"),
        }),
    };
    const rejection = (try chosenEffortRejection(alloc, capabilities, .literal("xhigh"), "openai/evil\x1b[31mRED\x1b]0;t\x07")).?;
    defer alloc.free(rejection);
    try std.testing.expect(std.mem.findScalar(u8, rejection, 0x1b) == null);
    try std.testing.expect(std.mem.findScalar(u8, rejection, 0x07) == null);
    try std.testing.expect(std.mem.find(u8, rejection, "RED") != null);
}

test "chosenEffortRejection reports models without advertised efforts" {
    const alloc = std.testing.allocator;
    const rejection = (try chosenEffortRejection(alloc, .{}, .literal("high"), "provider/plain")).?;
    defer alloc.free(rejection);
    try std.testing.expectEqualStrings("Reasoning effort is unavailable for the active model", rejection);
}

test "lowestReasoningEffortIn picks the lowest ranked effort without truncating or returning auto" {
    const e = types.ReasoningEffort.literal;
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), lowestReasoningEffortIn(&.{}));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), lowestReasoningEffortIn(&.{.auto}));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), lowestReasoningEffortIn(&.{ e("fast"), e("deep") }));
    try std.testing.expect(lowestReasoningEffortIn(&.{ e("high"), e("low"), e("minimal") }).?.eql(e("minimal")));
    try std.testing.expect(lowestReasoningEffortIn(&.{ e("high"), e("low"), e("none") }).?.eql(e("none")));
    try std.testing.expect(lowestReasoningEffortIn(&.{ .auto, e("custom"), e("high") }).?.eql(e("high")));
    var wide: [types.ReasoningEffort.max_options + 1]types.ReasoningEffort = @splat(e("high"));
    wide[types.ReasoningEffort.max_options] = e("none");
    try std.testing.expect(lowestReasoningEffortIn(&wide).?.eql(e("none")));
    wide[types.ReasoningEffort.max_options] = e("low");
    try std.testing.expect(lowestReasoningEffortIn(&wide).?.eql(e("low")));
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = .fromSlice(&.{ e("high"), e("none") }) }).?.eql(e("none")));
    try std.testing.expect(lowestReasoningEffort(.{ .reasoning_efforts = .fromSlice(&.{ e("low"), e("high") }) }).?.eql(e("low")));
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), lowestReasoningEffort(.{}));
}

test "fuzz lowestReasoningEffort and main-chat effort resolution across random option lists" {
    const alloc = std.testing.allocator;
    const none = types.ReasoningEffort.literal("none");
    const Helpers = struct {
        const ladder = [_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" };

        fn rankOf(name: []const u8) ?usize {
            for (ladder, 0..) |entry, rank| {
                if (std.mem.eql(u8, entry, name)) return rank;
            }
            return null;
        }

        fn oracleLowest(items: []const types.ReasoningEffort) ?types.ReasoningEffort {
            var best_rank: ?usize = null;
            var best: ?types.ReasoningEffort = null;
            for (items) |item| {
                if (item.isDefault()) continue;
                const rank = rankOf(item.label()) orelse continue;
                if (best_rank == null or rank < best_rank.?) {
                    best_rank = rank;
                    best = item;
                }
            }
            return best;
        }

        fn containsEffort(items: []const types.ReasoningEffort, target: types.ReasoningEffort) bool {
            for (items) |item| {
                if (item.eql(target)) return true;
            }
            return false;
        }

        fn optionalEql(a: ?types.ReasoningEffort, b: ?types.ReasoningEffort) bool {
            const left = a orelse return b == null;
            const right = b orelse return false;
            return left.eql(right);
        }
    };

    const e = types.ReasoningEffort.literal;
    const long_over_cap: [types.ReasoningEffort.max_name_bytes + 16]u8 = @splat('a');
    const exact_cap: [types.ReasoningEffort.max_name_bytes]u8 = @splat('z');
    try std.testing.expect(types.ReasoningEffort.parse(&long_over_cap) == null);
    try std.testing.expect(types.ReasoningEffort.parse(&exact_cap) != null);
    try std.testing.expect(types.ReasoningEffort.parse("") == null);
    try std.testing.expect(types.ReasoningEffort.parse("none ") == null);
    try std.testing.expect(types.ReasoningEffort.parse("none\x00") == null);
    try std.testing.expect(types.ReasoningEffort.parse("auto").?.isDefault());
    try std.testing.expect(types.ReasoningEffort.parse("DEFAULT").?.isDefault());
    try std.testing.expect(types.ReasoningEffort.parse("Adaptive").?.isDefault());
    try std.testing.expect(!types.ReasoningEffort.parse("NONE").?.eql(none));
    try std.testing.expect(!types.ReasoningEffort.parse("None").?.eql(none));

    const token_pool = [_][]const u8{
        "none",      "minimal", "low",      "medium",   "high",     "xhigh",        "max",
        "auto",      "AUTO",    "default",  "DEFAULT",  "adaptive", "NONE",         "None",
        "off",       "fast",    "deep",     "custom-1", "tier_2.0", "",             " ",
        "bad value", "none ",   "none\x00", "low\n",    &exact_cap, &long_over_cap,
    };
    const wishes = [_]types.ReasoningEffort{
        .auto,     none,       e("minimal"), e("low"),      e("medium"),
        e("high"), e("xhigh"), e("max"),     e("custom-1"), e("deep"),
        e("NONE"),
    };
    const descending = [_]types.ReasoningEffort{
        e("max"), e("xhigh"), e("high"), e("medium"), e("low"), e("minimal"), none,
    };

    var prng = std.Random.DefaultPrng.init(0x7317_c0de_2026);
    const random = prng.random();
    var listed: std.ArrayList(types.ReasoningEffort) = .empty;
    defer listed.deinit(alloc);

    for (0..1_000) |iter| {
        listed.clearRetainingCapacity();
        const mode: usize = if (iter < 9) iter else random.uintLessThan(usize, 14);
        switch (mode) {
            0 => {},
            1 => try listed.append(alloc, none),
            2 => try listed.appendSlice(alloc, &descending),
            3 => try listed.appendSlice(alloc, &.{ e("minimal"), e("low") }),
            4 => try listed.appendSlice(alloc, &.{ e("low"), e("high") }),
            5 => try listed.appendSlice(alloc, &.{ e("high"), e("low"), none }),
            6 => try listed.appendSlice(alloc, &.{ e("low"), e("low"), none, e("high"), none }),
            7 => try listed.appendSlice(alloc, &.{ .auto, e("NONE"), e("fast"), e("deep") }),
            8 => {
                for (0..types.ReasoningEffort.max_options) |_| try listed.append(alloc, e("high"));
                try listed.append(alloc, none);
            },
            else => {
                const len = random.intRangeAtMost(usize, 0, types.ReasoningEffort.max_options * 2 + 8);
                for (0..len) |_| {
                    const raw = token_pool[random.uintLessThan(usize, token_pool.len)];
                    if (types.ReasoningEffort.parse(raw)) |parsed| {
                        try listed.append(alloc, parsed);
                    }
                }
            },
        }

        const expected_in = Helpers.oracleLowest(listed.items);
        const actual_in = lowestReasoningEffortIn(listed.items);
        try std.testing.expect(Helpers.optionalEql(expected_in, actual_in));
        try std.testing.expectEqual(
            Helpers.containsEffort(listed.items, none),
            actual_in != null and actual_in.?.eql(none),
        );
        if (actual_in) |got| {
            try std.testing.expect(!got.isDefault());
            try std.testing.expect(Helpers.containsEffort(listed.items, got));
        }

        const supports_flag = random.boolean();
        const fallback_with_none = random.boolean();
        const fallback: Capabilities = if (fallback_with_none)
            .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&.{ none, e("high") }) }
        else
            .{ .supports_reasoning = random.boolean() };
        const caps = mergeCapabilities(fallback, .{
            .supports_reasoning = supports_flag,
            .reasoning_efforts = .fromSlice(listed.items),
        });
        const capped = caps.reasoning_efforts.slice();
        try std.testing.expectEqual(@min(listed.items.len, types.ReasoningEffort.max_options), capped.len);

        const expected_caps = Helpers.oracleLowest(capped);
        const caps_before = caps;
        const fast_mode = random.boolean();
        var main_before: [wishes.len]ResolvedProviderOptions = undefined;
        for (wishes, 0..) |wish, i| {
            main_before[i] = resolveProviderOptionsForCapabilities(caps, wish, fast_mode);
        }

        const actual_caps = lowestReasoningEffort(caps);
        try std.testing.expect(Helpers.optionalEql(expected_caps, actual_caps));
        try std.testing.expectEqual(
            Helpers.containsEffort(capped, none),
            actual_caps != null and actual_caps.?.eql(none),
        );
        if (capped.len == 0) {
            try std.testing.expectEqual(@as(?types.ReasoningEffort, null), actual_caps);
        }
        if (actual_caps) |got| {
            try std.testing.expect(!got.isDefault());
            try std.testing.expect(Helpers.containsEffort(capped, got));
        }

        try expectCapabilitiesEqualForTest(caps_before, caps);
        for (wishes, 0..) |wish, i| {
            const main_after = resolveProviderOptionsForCapabilities(caps, wish, fast_mode);
            try std.testing.expect(Helpers.optionalEql(main_before[i].reasoning, main_after.reasoning));
            try std.testing.expectEqual(main_before[i].fast, main_after.fast);
            const expected_eff = effectiveEffort(caps, wish);
            if (wish.isDefault() or expected_eff.isDefault()) {
                try std.testing.expectEqual(@as(?types.ReasoningEffort, null), main_after.reasoning);
            } else {
                try std.testing.expect(main_after.reasoning != null and main_after.reasoning.?.eql(expected_eff));
            }
            if (Helpers.containsEffort(capped, e("high")) and wish.eql(e("high"))) {
                try std.testing.expect(main_after.reasoning != null and main_after.reasoning.?.eql(e("high")));
            }
        }
    }
}
