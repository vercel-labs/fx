const std = @import("std");
const image_data = @import("../core/images/image_data.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const ascii_case = @import("../core/shared/ascii_case.zig");

pub fn capabilitiesForModel(model: []const u8) model_capabilities.Capabilities {
    var capabilities = model_capabilities.capabilitiesForModel(model);
    if (std.mem.startsWith(u8, model, "xai/")) {
        capabilities.parallel_tool_calls = true;
    }
    capabilities.context_window = contextWindowSize(model);
    capabilities.full_window_long_decode = isLongDecodeFullWindowModel(model);
    return capabilities;
}

/// Temporary allowlist until AI Gateway exposes a separate long-decode limit or
/// clamps `maxOutputTokens` instead of rejecting requests. AI Gateway lists
/// `max_tokens` equal to `context_window` for these verified Gemini 4 models
/// because outputs past 65,536 tokens use long decode; explicit catalog limits
/// below `context_window` pass through unchanged.
const gateway_long_decode_output_models = [_][]const u8{
    "google/gemini-4-neon",
    "google/gemini-4-neon-fast",
    "google/gemini-4-hydrogen",
    "google/gemini-4-carbon",
    "google/gemini-4-argon",
};

fn isLongDecodeFullWindowModel(model: []const u8) bool {
    for (gateway_long_decode_output_models) |candidate| {
        if (std.mem.eql(u8, model, candidate)) return true;
    }
    return false;
}

/// The cache markers fx sends for `model`. AI Gateway's automatic caching
/// covers most families; fx adds markers only where the provider honors them:
/// Anthropic models, OpenAI GPT-5.6 and later through explicit breakpoints,
/// and Amazon Nova through Bedrock cache points, which the Gateway never adds.
pub fn cacheMarkers(model: []const u8) model_capabilities.CacheMarkers {
    if (std.mem.startsWith(u8, model, "anthropic/")) return .anthropic;
    if (takesPromptCacheOptions(model)) return .openai;
    if (takesBedrockCachePoints(model)) return .bedrock;
    return .none;
}

/// Whether `model` is an Amazon Nova chat model that reads its prompt cache
/// from a Bedrock cache point. Without one, Nova reports no cache reads.
/// A model joins the list once the Gateway prices its cache reads.
fn takesBedrockCachePoints(model: []const u8) bool {
    for ([_][]const u8{ "amazon/nova-micro", "amazon/nova-lite", "amazon/nova-pro", "amazon/nova-2-lite" }) |candidate| {
        if (std.mem.eql(u8, model, candidate)) return true;
    }
    return false;
}

/// Whether `model` takes only one system message, at the start. Qwen's chat
/// template rejects a second one once a tool call is in the history ("System
/// message must be at the beginning"). Gemini has one system instruction, and
/// AI Gateway joins several messages into it with nothing between them, so the
/// last word of one runs into the first word of the next.
pub fn singleSystemMessage(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "alibaba/") or std.mem.startsWith(u8, model, "google/");
}

pub fn namesAlias(model: []const u8) bool {
    for (alias_prefixes) |prefix| {
        if (std.mem.startsWith(u8, model, prefix)) return true;
    }
    return false;
}

const alias_prefixes = [_][]const u8{ "vercel/", "vmc/", "router/" };

pub const OpenAITextMetadata = enum { keep, strip };
pub const CapturedProvider = enum { absent, openai, other_or_malformed };
const GatewayProviderTarget = enum { unrestricted, only_openai, only_other };

pub fn isOpenAIServedGatewayModel(model: []const u8) bool {
    const prefix = "openai/";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    const rest = model[prefix.len..];
    if (std.mem.startsWith(u8, rest, "gpt-")) return rest.len > "gpt-".len and std.ascii.isDigit(rest["gpt-".len]);
    return std.mem.startsWith(u8, rest, "chatgpt-") or
        std.mem.startsWith(u8, rest, "codex-") or
        isOpenAIReasoningSeries(rest);
}

pub fn isGeminiGatewayModel(model: []const u8) bool {
    return std.mem.startsWith(u8, model, "google/gemini-") and model.len > "google/gemini-".len;
}

pub fn gatewayProviderTarget(options: model_capabilities.ResolvedProviderOptions) GatewayProviderTarget {
    if (options.ultrafast) return .only_openai;
    if (!options.provider_strict or options.provider_order.len == 0) return .unrestricted;
    if (options.provider_order.len == 1 and std.mem.eql(u8, options.provider_order[0], "openai")) return .only_openai;
    return .only_other;
}

pub fn openAITextMetadataForCapture(
    requested_model: ?[]const u8,
    provider: CapturedProvider,
    routed_model: ?[]const u8,
) OpenAITextMetadata {
    const model = requested_model orelse return .strip;
    const keep = switch (provider) {
        .absent => isOpenAIServedGatewayModel(model),
        .openai => isOpenAIServedGatewayModel(model) or
            (namesAlias(model) and routed_model != null and isOpenAIServedGatewayModel(routed_model.?)),
        .other_or_malformed => false,
    };
    return if (keep) .keep else .strip;
}

pub fn openAITextMetadataForSend(model: []const u8, options: model_capabilities.ResolvedProviderOptions) OpenAITextMetadata {
    const target = gatewayProviderTarget(options);
    const keep = (isOpenAIServedGatewayModel(model) and target != .only_other) or
        (namesAlias(model) and target == .only_openai);
    return if (keep) .keep else .strip;
}

const ProviderCompaction = model_capabilities.ProviderCompaction;

/// The provider whose own on-demand compaction writes `model`'s compaction
/// block. Its block keeps the reasoning of the turns sent after it, which
/// fx's own summary cannot: the provider binds that reasoning to everything
/// sent before it. Claude 4.6 and later answer Anthropic's on-demand
/// compaction (Claude 4.5 rejects it), and GPT-6 and later answer OpenAI's.
pub fn providerCompaction(model: []const u8) ?ProviderCompaction {
    if (claudeVersion(model)) |version| {
        if (version.atLeast(first_claude_compaction)) return .anthropic;
    }
    if (gptVersion(model)) |version| {
        if (version.atLeast(first_gpt_compaction)) return .openai;
    }
    return null;
}

/// Whether turns stay unchanged after `model`'s own compaction block. GPT-6.3
/// Astra drops the reasoning of every reply sent after its block: measured
/// live in December 2026, its next request reported `inputTransformations`
/// `removed` with `prefix_mismatch` and counted none of that reasoning, where
/// GPT-6.1 Sol and Claude kept it. Strip at most one trailing `-fast` suffix
/// so Astra's fast variant shares the same rule: its block takes everything
/// and only the running turn's first message follows it
/// (`tests/tla/compaction/ProviderCompaction.tla` WholeCompaction).
pub fn keepsTurnsAfterBlock(model: []const u8) bool {
    const base = std.mem.cutSuffix(u8, model, "-fast") orelse model;
    return !std.mem.eql(u8, base, "openai/gpt-6.3-astra");
}

/// A reply `model` wrote keeps its reasoning only after the exact messages it
/// was written after: Claude 4.6 and later and GPT-6 and later, whose
/// provider writes compaction blocks. A session can hold replies that any
/// route wrote, so every route's stream asks this for every form a route
/// names a model in: with or without the `anthropic/` or `openai/` prefix,
/// and in Anthropic's own `claude-opus-4-6` form, with a date or another
/// suffix after it or not. fx's own summary keeps such a reply without its
/// reasoning.
pub fn bindsReasoningAnyForm(model: []const u8) bool {
    const bare = withoutVendor(model);
    if (std.mem.startsWith(u8, bare, "claude-")) {
        const version = claudeVersionAnyForm(bare["claude-".len..]) orelse return false;
        return version.atLeast(first_claude_compaction);
    }
    if (std.mem.startsWith(u8, bare, "gpt-")) {
        const version = leadingVersion(bare["gpt-".len..]) orelse return false;
        return version.atLeast(first_gpt_compaction);
    }
    return false;
}

/// Whether OpenAI or Anthropic made `model`, at any version and in every form
/// a route names it: a Gateway id, a bare id, a Codex id, a Bedrock or Vertex
/// id, or a custom connection's id. Their APIs keep a reply's saved thinking
/// only while the conversation before it goes out unchanged, which a manual
/// compaction does not keep. Wider than `bindsReasoningAnyForm` on purpose:
/// older versions count too.
pub fn fromOpenAIOrAnthropic(model: []const u8) bool {
    if (std.ascii.startsWithIgnoreCase(model, "anthropic/") or
        std.ascii.startsWithIgnoreCase(model, "openai/")) return true;
    const name = modelTail(model);
    return isAnthropicTail(name) or isOpenAITail(name);
}

/// Bedrock names Anthropic's models "anthropic.claude-…", with an optional
/// region before it, as in "us.anthropic.claude-…".
const bedrock_anthropic_vendor = "anthropic.";

fn modelTail(model: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, model, '/')) |slash| model[slash + 1 ..] else model;
}

noinline fn isOpenAITail(tail: []const u8) bool {
    for ([_][]const u8{ "gpt-", "chatgpt-", "codex-" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(tail, prefix)) return true;
    }
    return isOpenAIReasoningSeries(tail);
}

noinline fn isAnthropicTail(tail: []const u8) bool {
    return ascii_case.containsIgnoreCase(tail, bedrock_anthropic_vendor) or
        std.ascii.startsWithIgnoreCase(tail, "claude");
}

/// OpenAI's "o1", "o3-mini", "o4-mini": an "o" and then a digit.
fn isOpenAIReasoningSeries(name: []const u8) bool {
    return name.len >= 2 and std.ascii.toLower(name[0]) == 'o' and std.ascii.isDigit(name[1]);
}

/// `model` without the vendor prefix of its own family: "anthropic/" before
/// "claude-" and "openai/" before "gpt-". Another vendor's prefix stays, so
/// "openai/claude-opus-4.6" names no Claude model.
fn withoutVendor(model: []const u8) []const u8 {
    for ([_][2][]const u8{ .{ "anthropic/", "claude-" }, .{ "openai/", "gpt-" } }) |vendor| {
        const prefix = vendor[0];
        const family = vendor[1];
        if (std.mem.startsWith(u8, model, prefix) and std.mem.startsWith(u8, model[prefix.len..], family)) return model[prefix.len..];
    }
    return model;
}

/// The most digits a minor version has. A longer number after the major, as
/// in "opus-4-20250514", is a date.
const max_minor_digits = 2;

/// "opus-4-6", "opus-4.6", "opus-4-6@20260115", "opus-4-6:thinking",
/// "sonnet-4-5-20250929" and "3-7-sonnet" read 4.6, 4.6, 4.6, 4.6, 4.5 and
/// 3.7: the first part that starts with a digit holds the major version, and
/// when it is only digits, the digits that start the next part are the minor.
fn claudeVersionAnyForm(rest: []const u8) ?ModelVersion {
    var parts = std.mem.splitScalar(u8, rest, '-');
    while (parts.next()) |part| {
        if (part.len == 0 or !std.ascii.isDigit(part[0])) continue;
        if (leadingDigits(part) < part.len) return leadingVersion(part);
        const major = std.fmt.parseUnsigned(u32, part, 10) catch return null;
        const next = parts.peek() orelse return .{ .major = major, .minor = 0 };
        const minor_end = leadingDigits(next);
        if (minor_end == 0 or minor_end > max_minor_digits) return .{ .major = major, .minor = 0 };
        const minor = std.fmt.parseUnsigned(u32, next[0..minor_end], 10) catch return null;
        return .{ .major = major, .minor = minor };
    }
    return null;
}

/// How many ASCII digits `text` starts with.
fn leadingDigits(text: []const u8) usize {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end;
}

const first_claude_compaction: ModelVersion = .{ .major = 4, .minor = 6 };
const first_gpt_compaction: ModelVersion = .{ .major = 6, .minor = 0 };

/// Whether `model` takes a change of reasoning effort as a message in the
/// conversation: GPT-6 and later. A change of the request's own `reasoning`
/// drops its whole prompt cache and its earlier reasoning, so a session keeps
/// its first effort there and sends each later change as an update (D106).
pub fn effortUpdates(model: []const u8) bool {
    const version = gptVersion(model) orelse return false;
    return version.atLeast(first_gpt_effort_updates);
}

const first_gpt_effort_updates: ModelVersion = .{ .major = 6, .minor = 0 };

/// Whether `model` sends the notes it writes for the person between tool
/// calls as progress-update thinking blocks, which Anthropic leaves empty
/// unless a request asks `thinking.display: "updates"`. Under that display a
/// reasoning block with text is such a note, so it is reply text.
pub fn writesProgressUpdates(model: []const u8) bool {
    const prefix = "anthropic/claude-";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    const rest = model[prefix.len..];
    const dash = std.mem.findScalar(u8, rest, '-') orelse return false;
    const family = rest[0..dash];
    const version = leadingVersion(rest[dash + 1 ..]) orelse return false;
    for (first_progress_update_versions) |first| {
        if (std.mem.eql(u8, family, first.family)) return version.atLeast(first.version);
    }
    return false;
}

/// The first version of each Claude family that writes progress updates.
const first_progress_update_versions = [_]struct { family: []const u8, version: ModelVersion }{
    .{ .family = "opus", .version = .{ .major = 5, .minor = 5 } },
    .{ .family = "sonnet", .version = .{ .major = 5, .minor = 5 } },
    .{ .family = "fable", .version = .{ .major = 5, .minor = 0 } },
    .{ .family = "mythos", .version = .{ .major = 5, .minor = 1 } },
};

test "Claude Opus and Sonnet 5.5, Fable 5, and Mythos 5.1 and later write progress updates" {
    for ([_][]const u8{ "anthropic/claude-opus-5.5", "anthropic/claude-sonnet-5.5", "anthropic/claude-opus-6", "anthropic/claude-fable-5", "anthropic/claude-fable-5.1", "anthropic/claude-mythos-5.1", "anthropic/claude-opus-5.5-fast" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(writesProgressUpdates(model));
    }
    for ([_][]const u8{ "anthropic/claude-opus-5", "anthropic/claude-opus-4.8", "anthropic/claude-sonnet-5", "anthropic/claude-mythos-5", "anthropic/claude-haiku-5.5", "anthropic/claude-", "anthropic/claude-opus", "openai/gpt-6.1-sol", "claude-opus-5.5", "bedrock/anthropic.claude-opus-5.5" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!writesProgressUpdates(model));
    }
}

const ModelVersion = struct {
    major: u32,
    minor: u32,

    fn atLeast(self: ModelVersion, first: ModelVersion) bool {
        return self.major > first.major or (self.major == first.major and self.minor >= first.minor);
    }
};

/// "anthropic/claude-opus-4.6" reads 4.6: the version follows the family name.
fn claudeVersion(model: []const u8) ?ModelVersion {
    const prefix = "anthropic/claude-";
    if (!std.mem.startsWith(u8, model, prefix)) return null;
    const rest = model[prefix.len..];
    const dash = std.mem.findScalar(u8, rest, '-') orelse return null;
    return leadingVersion(rest[dash + 1 ..]);
}

/// "openai/gpt-6.1-sol" reads 6.1.
fn gptVersion(model: []const u8) ?ModelVersion {
    const prefix = "openai/gpt-";
    if (!std.mem.startsWith(u8, model, prefix)) return null;
    return leadingVersion(model[prefix.len..]);
}

/// The `major[.minor]` that `rest` starts with; no minor part reads as .0.
fn leadingVersion(rest: []const u8) ?ModelVersion {
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
    const major = std.fmt.parseUnsigned(u32, rest[0..end], 10) catch return null;
    if (end >= rest.len or rest[end] != '.') return .{ .major = major, .minor = 0 };
    var minor_end = end + 1;
    while (minor_end < rest.len and std.ascii.isDigit(rest[minor_end])) minor_end += 1;
    const minor = std.fmt.parseUnsigned(u32, rest[end + 1 .. minor_end], 10) catch return null;
    return .{ .major = major, .minor = minor };
}

// Test names, not models: versions no vendor uses. The first stands for any
// GPT after the ones released, the second for a minor of more than one digit.
const test_later_gpt = "openai/gpt-4000000000";
const test_long_minor_gpt = "openai/gpt-5.4000000000";

test "only GPT-6.3 Astra and its fast variant keep no turn after their own compaction block" {
    for ([_][]const u8{ "openai/gpt-6.3-astra", "openai/gpt-6.3-astra-fast" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!keepsTurnsAfterBlock(model));
    }
    for ([_][]const u8{
        "openai/gpt-6.1-sol",
        "openai/gpt-6-luna",
        "openai/gpt-6.2-astra",
        "openai/gpt-6.2-astra-fast",
        "openai/gpt-6.3-astra-fast-fast",
        "openai/gpt-6.3-astra-mini",
        "openai/gpt-6.3-astra-pro",
        "openai/gpt-6.3-astra-20270101",
        "openai/gpt-6.3-astra-ultrafast",
        "openai/gpt-6.3-astra-FAST",
        "gpt-6.3-astra-fast",
        "-fast",
        "",
        "anthropic/claude-sonnet-5",
        "anthropic/claude-opus-5.5",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(keepsTurnsAfterBlock(model));
    }
}

test "Claude 4.6 and later and GPT-6 and later compact through their provider" {
    for ([_][]const u8{ "anthropic/claude-opus-4.6", "anthropic/claude-sonnet-4.6", "anthropic/claude-opus-4.8-fast", "anthropic/claude-haiku-5.5", "anthropic/claude-fable-5", "anthropic/claude-fable-5.2", "anthropic/claude-opus-5.5-batch" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(@as(?ProviderCompaction, .anthropic), providerCompaction(model));
    }
    for ([_][]const u8{ "openai/gpt-6-sol", "openai/gpt-6.1-sol", "openai/gpt-6.1-terra-fast", test_later_gpt }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(@as(?ProviderCompaction, .openai), providerCompaction(model));
    }
    for ([_][]const u8{ "anthropic/claude-haiku-4.5", "anthropic/claude-opus-4.5", "anthropic/claude-sonnet-4.5", "anthropic/claude-sonnet", "anthropic/claude-", "openai/gpt-5.6-sol", "openai/gpt-5", "openai/gpt-oss-120b", "openai/gpt-", "zai/glm-5.3", "google/gemini-4-argon", "fixture/compaction" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(@as(?ProviderCompaction, null), providerCompaction(model));
        try std.testing.expect(!bindsReasoningAnyForm(model));
    }
    try std.testing.expect(bindsReasoningAnyForm("anthropic/claude-opus-5.5"));
    try std.testing.expect(bindsReasoningAnyForm("openai/gpt-6.1-sol"));
}

/// Every Anthropic and OpenAI language model in the AI Gateway catalog
/// (`/v1/models`, December 2026), with the path its provider's published
/// support gives it. `providerCompaction` must match it, so a change to the
/// version cutoffs, or an id the version parser reads differently, is a
/// deliberate edit of this table.
///
/// Anthropic: on-demand compaction lists Claude Fable 5 to 5.2, Mythos 5 to
/// 5.2 and Mythos Preview, Opus 4.6 to 5.5, Sonnet 4.6 to 5.5 and Haiku 5.5,
/// and not Haiku 4.5, Opus 4.5 or Sonnet 4.5
/// (https://platform.claude.com/docs/en/build-with-claude/compaction-on-demand,
/// "Availability", December 2026). Threshold compaction lists Haiku 4.5 only
/// for Managed Agents, not the Messages API that AI Gateway calls
/// (https://platform.claude.com/docs/en/build-with-claude/compaction-threshold,
/// December 2026).
///
/// OpenAI publishes no list of the models that take `compaction_trigger`
/// (https://developers.openai.com/api/docs/guides/compaction, December 2026;
/// its examples use gpt-6.3-astra). GPT-6 and later write a block in fx's
/// recorded fixtures (`tests/e2e/fixtures/provider-compaction/`). Whether
/// GPT-5.x does is unverified, so it keeps fx's summary.
const PublishedPath = struct { id: []const u8, compaction: ?ProviderCompaction, keeps_turns_after_block: bool = true };
const published_paths = [_]PublishedPath{
    .{ .id = "anthropic/claude-fable-5.2", .compaction = .anthropic },
    .{ .id = "anthropic/claude-fable-5.2-fast", .compaction = .anthropic },
    .{ .id = "anthropic/claude-fable-5.1", .compaction = .anthropic },
    .{ .id = "anthropic/claude-fable-5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-5.5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-5.5-fast", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-5-fast", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-4.8", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-4.8-fast", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-4.7", .compaction = .anthropic },
    .{ .id = "anthropic/claude-opus-4.6", .compaction = .anthropic },
    .{ .id = "anthropic/claude-sonnet-5.5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-sonnet-5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-sonnet-4.6", .compaction = .anthropic },
    .{ .id = "anthropic/claude-haiku-5.5", .compaction = .anthropic },
    .{ .id = "anthropic/claude-haiku-4.5", .compaction = null },
    .{ .id = "anthropic/claude-opus-4.5", .compaction = null },
    .{ .id = "anthropic/claude-sonnet-4.5", .compaction = null },
    .{ .id = "openai/gpt-6.3-astra", .compaction = .openai, .keeps_turns_after_block = false },
    .{ .id = "openai/gpt-6.3-astra-fast", .compaction = .openai, .keeps_turns_after_block = false },
    .{ .id = "openai/gpt-6.2-astra", .compaction = .openai },
    .{ .id = "openai/gpt-6.2-astra-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6.2-sol", .compaction = .openai },
    .{ .id = "openai/gpt-6.2-sol-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6.1-terra", .compaction = .openai },
    .{ .id = "openai/gpt-6.1-terra-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6.1-sol", .compaction = .openai },
    .{ .id = "openai/gpt-6.1-sol-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6-luna", .compaction = .openai },
    .{ .id = "openai/gpt-6-luna-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6-sol", .compaction = .openai },
    .{ .id = "openai/gpt-6-sol-fast", .compaction = .openai },
    .{ .id = "openai/gpt-6-astra", .compaction = .openai },
    .{ .id = "openai/gpt-6-astra-fast", .compaction = .openai },
    .{ .id = "openai/gpt-5.6-luna", .compaction = null },
    .{ .id = "openai/gpt-5.6-luna-fast", .compaction = null },
    .{ .id = "openai/gpt-5.6-sol", .compaction = null },
    .{ .id = "openai/gpt-5.6-sol-fast", .compaction = null },
    .{ .id = "openai/gpt-5.6-terra", .compaction = null },
    .{ .id = "openai/gpt-5.6-terra-fast", .compaction = null },
    .{ .id = "openai/gpt-5.5", .compaction = null },
    .{ .id = "openai/gpt-5.5-fast", .compaction = null },
    .{ .id = "openai/gpt-5.5-pro", .compaction = null },
    .{ .id = "openai/gpt-5.4", .compaction = null },
    .{ .id = "openai/gpt-5.4-fast", .compaction = null },
    .{ .id = "openai/gpt-5.4-pro", .compaction = null },
    .{ .id = "openai/gpt-5.4-mini", .compaction = null },
    .{ .id = "openai/gpt-5.4-mini-fast", .compaction = null },
    .{ .id = "openai/gpt-5.4-nano", .compaction = null },
    .{ .id = "openai/gpt-5.3-codex", .compaction = null },
    .{ .id = "openai/gpt-5.3-codex-fast", .compaction = null },
    .{ .id = "openai/gpt-5.2", .compaction = null },
    .{ .id = "openai/gpt-5.2-fast", .compaction = null },
    .{ .id = "openai/gpt-5.2-pro", .compaction = null },
    .{ .id = "openai/gpt-5.2-codex", .compaction = null },
    .{ .id = "openai/gpt-5.1-codex", .compaction = null },
    .{ .id = "openai/gpt-5.1-codex-max", .compaction = null },
    .{ .id = "openai/gpt-5.1-codex-mini", .compaction = null },
    .{ .id = "openai/gpt-5.1-thinking", .compaction = null },
    .{ .id = "openai/gpt-5.1-thinking-fast", .compaction = null },
    .{ .id = "openai/gpt-5", .compaction = null },
    .{ .id = "openai/gpt-5-codex", .compaction = null },
    .{ .id = "openai/gpt-5-mini", .compaction = null },
    .{ .id = "openai/gpt-5-nano", .compaction = null },
    .{ .id = "openai/gpt-oss-120b", .compaction = null },
    .{ .id = "openai/gpt-oss-20b", .compaction = null },
    .{ .id = "openai/gpt-oss-safeguard-120b", .compaction = null },
    .{ .id = "openai/gpt-oss-safeguard-20b", .compaction = null },
    .{ .id = "openai/gpt-4.1", .compaction = null },
    .{ .id = "openai/gpt-4.1-fast", .compaction = null },
    .{ .id = "openai/gpt-4.1-mini", .compaction = null },
    .{ .id = "openai/gpt-4.1-mini-fast", .compaction = null },
    .{ .id = "openai/gpt-4.1-nano", .compaction = null },
    .{ .id = "openai/gpt-4o", .compaction = null },
    .{ .id = "openai/gpt-4o-fast", .compaction = null },
    .{ .id = "openai/gpt-4o-mini", .compaction = null },
    .{ .id = "openai/gpt-4o-mini-fast", .compaction = null },
    .{ .id = "openai/o3-mini", .compaction = null },
};

test "every Claude and GPT model in the AI Gateway catalog compacts through its provider exactly as the provider publishes" {
    for (published_paths) |entry| {
        errdefer std.debug.print("failed case: {s}\n", .{entry.id});
        try std.testing.expectEqual(entry.compaction, providerCompaction(entry.id));
        // fx's own summary keeps no turn of a model whose provider compacts,
        // and keeps the newest turns of any other.
        try std.testing.expectEqual(entry.compaction != null, bindsReasoningAnyForm(entry.id));
        try std.testing.expectEqual(entry.keeps_turns_after_block, keepsTurnsAfterBlock(entry.id));
        if (std.mem.cutSuffix(u8, entry.id, "-fast")) |base_id| {
            var found_base = false;
            for (published_paths) |base_entry| {
                if (std.mem.eql(u8, base_entry.id, base_id)) {
                    try std.testing.expectEqual(keepsTurnsAfterBlock(base_entry.id), keepsTurnsAfterBlock(entry.id));
                    found_base = true;
                    break;
                }
            }
            try std.testing.expect(found_base);
        }
    }
    // A published model whose id names no version reads as none, so it keeps
    // fx's summary until the policy names it: Anthropic lists Claude Mythos
    // Preview for on-demand compaction, and AI Gateway does not list it
    // (December 2026).
    try std.testing.expectEqual(@as(?ProviderCompaction, null), providerCompaction("anthropic/claude-mythos-preview"));
}

test "every OpenAI and Anthropic model is theirs, at any version and in any form a route names it" {
    for ([_][]const u8{
        "anthropic/claude-fable-5.2",   "anthropic/claude-opus-5.5",     "anthropic/claude-sonnet-4.5", "anthropic/claude-3-haiku",
        "openai/gpt-6.2-sol",           "openai/gpt-6.2-astra",          "openai/gpt-5.4-mini",         "openai/gpt-oss-120b",
        "openai/o3",                    "openai/text-embedding-3-small", "claude-opus-4-6",             "claude-3-7-sonnet-20250219",
        "Claude-Opus-4-6",              "gpt-6.1-sol",                   "gpt-5.3-codex",               "chatgpt-4o-latest",
        "codex-mini-latest",            "o1",                            "o3-mini",                     "o4-mini",
        "anthropic.claude-opus-4-6",    "us.anthropic.claude-sonnet",    "bedrock/anthropic.claude-3",  "vertex/claude-opus-4@20260115",
        "openrouter/openai/gpt-6-luna", "azure/gpt-6.1-sol",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(fromOpenAIOrAnthropic(model));
    }
    // xai/test-model and meta/test-model are test names, not models.
    for ([_][]const u8{
        "google/gemini-3-flash", "gemini-4-hydrogen", "xai/test-model",    "grok-4.20",       "deepseek/deepseek-r1", "moonshotai/kimi-k2",
        "zai/glm-5.3",           "local-model",       "mistral/codestral", "oxygen-1",        "o",                    "",
        "claud",                 "gpt",               "fixture/model",     "meta/test-model",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!fromOpenAIOrAnthropic(model));
    }
    // Wider than the models whose provider compacts: older versions count too.
    for ([_][]const u8{ "anthropic/claude-sonnet-4.5", "openai/gpt-5.6-sol", "claude-3-7-sonnet-20250219", "gpt-5.4-mini" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!bindsReasoningAnyForm(model));
        try std.testing.expect(fromOpenAIOrAnthropic(model));
    }
}

test "only GPT-6 and later take effort changes as messages" {
    for ([_][]const u8{ "openai/gpt-6-luna", "openai/gpt-6-sol", "openai/gpt-6.1-sol", "openai/gpt-6.1-terra-fast", test_later_gpt }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(effortUpdates(model));
    }
    for ([_][]const u8{ "openai/gpt-5.5", "openai/gpt-5.6-sol", "openai/gpt-5", "openai/gpt-oss-120b", "openai/gpt-", "anthropic/claude-fable-5.2", "anthropic/claude-opus-4.8", "xai/gpt-6-luna" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!effortUpdates(model));
    }
}

test "a route's own model ids bind their reasoning from Claude 4.6 and GPT-6 on, in every form" {
    for ([_][]const u8{ "claude-opus-4-6", "claude-opus-4-6-20260115", "claude-sonnet-4.6", "anthropic/claude-opus-4.6", "anthropic/claude-opus-4.8-fast", "claude-fable-5", "claude-haiku-5-5", "gpt-6-luna", "gpt-6.1-sol", test_later_gpt }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(bindsReasoningAnyForm(model));
    }
    for ([_][]const u8{ "claude-sonnet-4-5-20250929", "claude-opus-4-20250514", "claude-3-7-sonnet-20250219", "claude-opus-4-1", "claude-sonnet", "claude-", "gpt-5.4-mini", "gpt-5.6-luna", "gpt-oss-120b", "gpt-", "o3", "grok-4.5", "google/gemini-3-flash", "local-model" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!bindsReasoningAnyForm(model));
    }
    // Every Gateway id gets the same answer in either form.
    for ([_][]const u8{ "anthropic/claude-opus-4.6", "anthropic/claude-haiku-5.5", "anthropic/claude-opus-5.5-batch", "anthropic/claude-sonnet-4.5", "openai/gpt-6.1-terra-fast", "openai/gpt-5.6-sol", "openai/gpt-oss-120b", "zai/glm-5.3" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(providerCompaction(model) != null, bindsReasoningAnyForm(model));
    }
}

test "a Claude id reads the version before its suffix, and a date after the major is no minor" {
    for ([_][]const u8{
        "claude-opus-4-6@20260115",
        "claude-opus-4-6:thinking",
        "claude-opus-4-6[1m]",
        "anthropic/claude-sonnet-4-6:thinking",
        "claude-opus-4-7-20260301:thinking",
        "claude-opus-4.6@20260115",
        "claude-opus-4.6:thinking",
        "claude-opus-4.6[1m]",
        "claude-fable-5@20261001",
        "claude-fable-5:thinking",
        "claude-fable-5[1m]",
        "claude-haiku-5-5[1m]",
        "claude-opus-4-6-20260115",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(bindsReasoningAnyForm(model));
    }
    for ([_][]const u8{
        "claude-opus-4-5@20251101",
        "claude-sonnet-4-5:thinking",
        "claude-opus-4-1[1m]",
        "claude-opus-4.5:thinking",
        "claude-sonnet-4@20250514",
        "claude-opus-4-20250514",
        "claude-opus-4-20250514:thinking",
        "claude-opus-4-123",
        "claude-opus-4-",
        "claude-opus-4-:thinking",
        "claude-opus-4-@6",
        "",
        "claude-opus-99999999999-6",
        "claude-opus-4294967296.6",
        "claude-opus-4.99999999999",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!bindsReasoningAnyForm(model));
    }
    // A minor of two digits is still a minor.
    try std.testing.expect(bindsReasoningAnyForm("claude-opus-4-99"));
    try std.testing.expect(bindsReasoningAnyForm("claude-opus-5-99999999999"));
}

test "a vendor prefix counts only before its own family" {
    for ([_][]const u8{ "openai/claude-opus-4.6", "openai/claude-opus-4-6", "anthropic/gpt-6-luna", "anthropic/gpt-6.1-sol", "google/claude-opus-4.6", "xai/gpt-6-luna" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!bindsReasoningAnyForm(model));
    }
    for ([_][]const u8{ "anthropic/claude-opus-4.6", "anthropic/claude-opus-4-6", "openai/gpt-6-luna", "openai/gpt-6.1-sol" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(bindsReasoningAnyForm(model));
    }
}

test "every Gateway id binds its reasoning exactly when its provider compacts it" {
    // The Gateway stream answers both questions, from these two policies, so
    // the two never disagree for a Gateway id.
    for ([_][]const u8{
        "anthropic/claude-opus-4.6",     "anthropic/claude-sonnet-4.6", "anthropic/claude-opus-4.8-fast",  "anthropic/claude-haiku-5.5",
        "anthropic/claude-fable-5",      "anthropic/claude-fable-5.2",  "anthropic/claude-opus-5.5-batch", "anthropic/claude-opus-5.5",
        "anthropic/claude-opus-4.8",     "anthropic/claude-sonnet-5.5", "anthropic/claude-haiku-4.5",      "anthropic/claude-opus-4.5",
        "anthropic/claude-sonnet-4.5",   "anthropic/claude-sonnet",     "anthropic/claude-",               "anthropic",
        "openai/gpt-6-sol",              "openai/gpt-6.1-sol",          "openai/gpt-6.1-terra-fast",       test_later_gpt,
        "openai/gpt-5.6-sol",            "openai/gpt-5.6-luna",         test_long_minor_gpt,               "openai/gpt-5.5-pro",
        "openai/gpt-5.4",                "openai/gpt-5",                "openai/gpt-5.",                   "openai/gpt-4o",
        "openai/gpt-oss-120b",           "openai/gpt-",                 "zai/glm-5.3",                     "google/gemini-4-argon",
        "google/gemini-3.1-pro-preview", "google/gemini-3-flash",       "xai/grok-4",                      "spacexai/grok-4.7",
        "alibaba/qwen3.8-max",           "alibaba/qwen3.7-plus",        "moonshotai/kimi-k3",              "moonshotai/kimi-k3-fast",
        "deepseek/deepseek-v4.1-flash",  "minimax/minimax-m3",          "amazon/nova-micro",               "amazon/nova-lite",
        "amazon/nova-pro",               "amazon/nova-2-lite",          "amazon/nova",                     "amazon/titan-embed-text-v2",
        "bedrock/anthropic.claude",      "fixture/compaction",          "openai/gpt-6-luna",               "openai/gpt-5.5",
        "xai/gpt-6-luna",
    }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(providerCompaction(model) != null, bindsReasoningAnyForm(model));
    }
}

/// The most bytes of an input that `fuzzBindsReasoning` reads. A saved input past it
/// reads as empty.
const model_reasoning_binding_buffer_bytes = 96;

/// The fuzzed bytes up to their first 0 byte are a model id, and the rest
/// give a suffix. Their letters and digits also build a Gateway id.
fn fuzzBindsReasoning(_: void, smith: *std.testing.Smith) anyerror!void {
    var input: [model_reasoning_binding_buffer_bytes]u8 = undefined;
    const bytes = input[0..@intCast(smith.slice(&input))];
    const split = std.mem.findScalar(u8, bytes, 0) orelse bytes.len;
    const model = bytes[0..split];
    const rest = if (split < bytes.len) bytes[split + 1 ..] else "";

    var buffer: [256]u8 = undefined;
    try expectSameAnswerWithSuffix(model, rest);
    for ([_][2][]const u8{ .{ "claude-", "anthropic/" }, .{ "gpt-", "openai/" } }, [_][]const u8{ "openai/", "anthropic/" }) |family, other_vendor| {
        var id_buffer: [128]u8 = undefined;
        const id = joined(&id_buffer, &.{ family[0], model });
        const binds = bindsReasoningAnyForm(id);
        try expectSameAnswerWithSuffix(id, rest);
        // The vendor prefix of the id's own family changes nothing, and the
        // other vendor's prefix names no model that binds.
        try std.testing.expectEqual(binds, bindsReasoningAnyForm(joined(&buffer, &.{ family[1], id })));
        try std.testing.expect(!bindsReasoningAnyForm(joined(&buffer, &.{ other_vendor, id })));
    }

    // A Gateway id gets the answer its provider's compaction policy gives.
    var name_buffer: [16]u8 = undefined;
    var digit_buffer: [24]u8 = undefined;
    var word_buffer: [16]u8 = undefined;
    const name = kept(&name_buffer, model, std.ascii.isLower);
    const digits = kept(&digit_buffer, model, std.ascii.isDigit);
    const word = kept(&word_buffer, rest, std.ascii.isLower);
    const cut = if (digits.len == 0) 0 else 1 + rest.len % digits.len;
    const major = if (digits.len == 0) "4" else digits[0..cut];
    const minor = digits[cut..];
    const dot: []const u8 = if (minor.len == 0) "" else ".";
    const dash: []const u8 = if (word.len == 0) "" else "-";
    for ([_][]const []const u8{
        &.{ "anthropic/claude-", if (name.len == 0) "opus" else name, "-", major, dot, minor, dash, word },
        &.{ "openai/gpt-", major, dot, minor, dash, word },
    }) |parts| {
        const id = joined(&buffer, parts);
        try std.testing.expectEqual(providerCompaction(id) != null, bindsReasoningAnyForm(id));
    }
}

/// A suffix such as ":thinking", "[1m]" or "@20260115" names the same model.
fn expectSameAnswerWithSuffix(model: []const u8, rest: []const u8) !void {
    var suffix_buffer: [97]u8 = undefined;
    var suffix_len: usize = 1;
    for (rest) |byte| {
        if (byte == '-') continue;
        suffix_buffer[suffix_len] = byte;
        suffix_len += 1;
    }
    var buffer: [256]u8 = undefined;
    const binds = bindsReasoningAnyForm(model);
    for (":[@") |start| {
        suffix_buffer[0] = start;
        try std.testing.expectEqual(binds, bindsReasoningAnyForm(joined(&buffer, &.{ model, suffix_buffer[0..suffix_len] })));
    }
}

/// `parts` one after another in `buffer`, which holds them all.
fn joined(buffer: []u8, parts: []const []const u8) []const u8 {
    var len: usize = 0;
    for (parts) |part| {
        @memcpy(buffer[len..][0..part.len], part);
        len += part.len;
    }
    return buffer[0..len];
}

/// The bytes of `text` that `keep` accepts, as many as `buffer` holds.
fn kept(buffer: []u8, text: []const u8, keep: fn (u8) bool) []const u8 {
    var len: usize = 0;
    for (text) |byte| {
        if (len == buffer.len) break;
        if (!keep(byte)) continue;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

test "a model id binds its reasoning the same way in every form on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzBindsReasoning, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "opus-4-6\x00thinking",
            "claude-opus-4-20250514\x00[1m]",
            "sonnet-4.5\x00-batch",
            "opus-4294967296-6\x00@20260115",
        }) ++ @import("fuzz_corpus").model_reasoning_binding.*),
    });
}

test "every saved input of the model_reasoning_binding fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").model_reasoning_binding, model_reasoning_binding_buffer_bytes);
}

/// Whether `model` takes OpenAI's `promptCacheOptions`: GPT-5.6 and later.
fn takesPromptCacheOptions(model: []const u8) bool {
    const prefix = "openai/gpt-";
    if (!std.mem.startsWith(u8, model, prefix)) return false;
    const version = model[prefix.len..];
    var end: usize = 0;
    while (end < version.len and std.ascii.isDigit(version[end])) end += 1;
    const major = std.fmt.parseUnsigned(u32, version[0..end], 10) catch return false;
    if (major != 5) return major > 5;
    if (end >= version.len or version[end] != '.') return false;
    var minor_end = end + 1;
    while (minor_end < version.len and std.ascii.isDigit(version[minor_end])) minor_end += 1;
    const minor = std.fmt.parseUnsigned(u32, version[end + 1 .. minor_end], 10) catch return false;
    return minor >= 6;
}

test "only GPT-5.6 and later take OpenAI prompt cache options" {
    for ([_][]const u8{ "openai/gpt-5.6-luna", "openai/gpt-5.6-sol", "openai/gpt-6-sol", "openai/gpt-6.1-sol", test_long_minor_gpt }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(takesPromptCacheOptions(model));
    }
    for ([_][]const u8{ "openai/gpt-5", "openai/gpt-5.5-pro", "openai/gpt-4o", "openai/gpt-oss-120b", "anthropic/claude-sonnet-5.5", "openai/gpt-", "openai/gpt-5." }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!takesPromptCacheOptions(model));
    }
}

test "only Qwen and Google models take their instructions as one system message" {
    try std.testing.expect(singleSystemMessage("alibaba/qwen3.8-max"));
    try std.testing.expect(singleSystemMessage("google/gemini-4-neon"));
    try std.testing.expect(singleSystemMessage("google/gemma-4-31b-it"));
    try std.testing.expect(singleSystemMessage("alibaba/qwen3.7-plus"));
    for ([_][]const u8{ "anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "spacexai/grok-4.7", "zai/glm-5.3", "moonshotai/kimi-k3", "gemini-4-neon", "deepseek/deepseek-v4.1-flash", "minimax/minimax-m3" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!singleSystemMessage(model));
    }
}

test "cache markers follow the model family" {
    try std.testing.expectEqual(.anthropic, cacheMarkers("anthropic/claude-sonnet-5.5"));
    try std.testing.expectEqual(.openai, cacheMarkers("openai/gpt-6.1-sol"));
    try std.testing.expectEqual(.openai, cacheMarkers("openai/gpt-5.6-luna"));
    for ([_][]const u8{ "amazon/nova-micro", "amazon/nova-lite", "amazon/nova-pro", "amazon/nova-2-lite" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(.bedrock, cacheMarkers(model));
    }
    for ([_][]const u8{ "openai/gpt-5", "openai/gpt-5.5-pro", "bedrock/anthropic.claude", "anthropic", "google/gemini-3-flash", "amazon/titan-embed-text-v2", "amazon/nova", "nova-pro" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(.none, cacheMarkers(model));
    }
}

const anthropic_million_context_tokens: u32 = 1_000_000;
const anthropic_default_context_tokens: u32 = 200_000;
const first_claude_million_context: ModelVersion = .{ .major = 4, .minor = 6 };
const million_context_claude_families = [_][]const u8{
    "anthropic/claude-opus-",
    "anthropic/claude-sonnet-",
    "anthropic/claude-fable-",
};

fn isAnthropicMillionContext(model: []const u8) bool {
    for (million_context_claude_families) |prefix| {
        if (!std.mem.startsWith(u8, model, prefix)) continue;
        const rest = model[prefix.len..];
        if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return false;
        const version = claudeVersionAnyForm(rest) orelse return false;
        return version.atLeast(first_claude_million_context);
    }
    return false;
}

fn contextWindowSize(model: []const u8) ?u32 {
    if (std.mem.startsWith(u8, model, "anthropic/")) {
        return if (isAnthropicMillionContext(model))
            anthropic_million_context_tokens
        else
            anthropic_default_context_tokens;
    }
    if (std.mem.startsWith(u8, model, "openai/")) {
        if (ascii_case.hasMajorVersionAtLeast(model, "gpt-", 5)) return 256_000;
        if (ascii_case.hasWordIgnoreCase(model, "o3") or
            ascii_case.hasWordIgnoreCase(model, "o4") or
            ascii_case.hasWordIgnoreCase(model, "o1")) return 200_000;
        return 128_000;
    }
    if (std.mem.startsWith(u8, model, "xai/")) return 131_072;
    if (std.mem.startsWith(u8, model, "google/")) return 1_000_000;
    return null;
}

const anthropic_large_image_limits: image_data.ImageLimits = .{ .max_images = 600 };
const deepseek_vision_image_limits: image_data.ImageLimits = .{
    .max_images = 600,
    .max_dimension_px = 8192,
    .cliff = .{ .max_full_res_images = 14, .max_dimension_px = 4096 },
};
const openai_image_limits: image_data.ImageLimits = .{ .max_images = 1500, .cliff = null };
const gemini_gateway_image_limits: image_data.ImageLimits = .{ .max_images = 3000, .cliff = null };
// A tool result takes PNG, JPEG, and WebP only (aistudio.google.com/docs/function-calling).
const gemini_studio_image_limits: image_data.ImageLimits = .{ .max_images = 3600, .cliff = null, .tool_gifs = false };

const large_image_claude_families = [_][]const u8{
    "claude-opus-",
    "claude-sonnet-",
    "claude-fable-",
    "claude-mythos-",
};

fn isAnthropicLargeImageModel(model: []const u8) bool {
    const bare = if (std.ascii.startsWithIgnoreCase(model, "anthropic/")) model["anthropic/".len..] else model;
    for (large_image_claude_families) |prefix| {
        if (!std.ascii.startsWithIgnoreCase(bare, prefix)) continue;
        const rest = bare[prefix.len..];
        if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return false;
        const version = claudeVersionAnyForm(rest) orelse return false;
        return version.atLeast(first_claude_million_context);
    }
    return false;
}

const ImageLimitMode = enum(u8) { gateway, configured_openai, configured_anthropic };

noinline fn matchImageLimits(model: []const u8, mode: ImageLimitMode) image_data.ImageLimits {
    const tail = modelTail(model);
    if ((std.ascii.startsWithIgnoreCase(model, "deepseek/") or std.ascii.startsWithIgnoreCase(tail, "deepseek-")) and
        ascii_case.containsIgnoreCase(tail, "flash"))
    {
        return deepseek_vision_image_limits;
    }
    if (mode != .configured_anthropic) {
        const allow_bare = mode == .configured_openai;
        if (std.ascii.startsWithIgnoreCase(model, "openai/") or (allow_bare and isOpenAITail(tail))) {
            return openai_image_limits;
        }
        if (!std.ascii.startsWithIgnoreCase(model, "anthropic/") and !(allow_bare and isAnthropicTail(tail))) {
            if (std.ascii.startsWithIgnoreCase(model, "google/") or (allow_bare and std.ascii.startsWithIgnoreCase(tail, "gemini"))) {
                return gemini_gateway_image_limits;
            }
            return .conservative;
        }
    }
    return if (isAnthropicLargeImageModel(model)) anthropic_large_image_limits else .conservative;
}

pub fn conservativeImageLimits(_: []const u8) image_data.ImageLimits {
    return .conservative;
}

pub fn openaiImageLimits(_: []const u8) image_data.ImageLimits {
    return openai_image_limits;
}

pub fn geminiStudioImageLimits(_: []const u8) image_data.ImageLimits {
    return gemini_studio_image_limits;
}

pub fn configuredAnthropicImageLimits(model: []const u8) image_data.ImageLimits {
    return matchImageLimits(model, .configured_anthropic);
}

pub fn configuredOpenAIImageLimits(model: []const u8) image_data.ImageLimits {
    return matchImageLimits(model, .configured_openai);
}

pub fn gatewayImageLimits(model: []const u8) image_data.ImageLimits {
    return matchImageLimits(model, .gateway);
}

test "Vercel fallback policy owns vendor model heuristics" {
    try std.testing.expect(!capabilitiesForModel("moonshotai/kimi-k3").intrinsic_fast);
    try std.testing.expect(capabilitiesForModel("moonshotai/kimi-k3-fast").intrinsic_fast);
    try std.testing.expect(capabilitiesForModel("anthropic/claude-opus-4.8-fast").intrinsic_fast);
    try std.testing.expect(!capabilitiesForModel("moonshotai/kimi-k3-fast").supports_fast_mode);
    try std.testing.expectEqual(@as(?u32, 1_000_000), contextWindowSize("anthropic/claude-opus-4.8"));
    try std.testing.expectEqual(@as(?bool, true), capabilitiesForModel("xai/grok-4").parallel_tool_calls);
}

test "Vercel fallback policy marks only verified Gemini 4 models for full-window long decode" {
    for (gateway_long_decode_output_models) |model| {
        const fallback = capabilitiesForModel(model);
        try std.testing.expect(fallback.full_window_long_decode);
        try std.testing.expectEqual(@as(?u32, 1_000_000), fallback.context_window);

        // Full-window catalog entry (with or without explicit context_window) gets 125,000 while keeping raw max_output_tokens.
        for ([_]?u32{ 1_000_000, null }) |catalog_window| {
            const merged = model_capabilities.mergeCapabilities(fallback, .{
                .context_window = catalog_window,
                .max_output_tokens = 1_000_000,
            });
            try std.testing.expectEqual(@as(?u32, 1_000_000), merged.max_output_tokens);
            try std.testing.expectEqual(@as(?u32, 125_000), model_capabilities.requestOutputTokens(merged));
        }

        // Explicit catalog limit below context_window passes through unchanged.
        const explicit = model_capabilities.mergeCapabilities(fallback, .{
            .context_window = 1_000_000,
            .max_output_tokens = 60_000,
        });
        try std.testing.expectEqual(@as(?u32, 60_000), model_capabilities.requestOutputTokens(explicit));
    }

    for ([_][]const u8{
        "",
        "amazon/nova-2-lite",
        "stepfun/step-5-preview",
        "deepseek/deepseek-v4-pro",
        "google/gemini-3.5-flash",
        "gemini-4-neon",
        "google/gemini-4-neon-unknown",
        "google/gemini-4-neon ",
        "GOOGLE/GEMINI-4-NEON",
    }) |model| {
        const fallback = capabilitiesForModel(model);
        try std.testing.expect(!fallback.full_window_long_decode);
        const merged = model_capabilities.mergeCapabilities(fallback, .{
            .context_window = 1_000_000,
            .max_output_tokens = 1_000_000,
        });
        try std.testing.expectEqual(@as(?u32, 65_536), model_capabilities.requestOutputTokens(merged));
    }
}

test "an OpenAI o-series fallback context window needs o1, o3, or o4 as a word of the id" {
    try std.testing.expectEqual(@as(?u32, 200_000), contextWindowSize("openai/o3"));
    try std.testing.expectEqual(@as(?u32, 200_000), contextWindowSize("openai/o4-mini"));
    // A test name with o3 inside a word.
    try std.testing.expectEqual(@as(?u32, 128_000), contextWindowSize("openai/test-photo3d"));
}

test "fallback context window covers every GPT major from 5" {
    for ([_][]const u8{ "openai/gpt-5.4", "openai/gpt-6-sol", "openai/gpt-6.1-sol" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expectEqual(@as(?u32, 256_000), contextWindowSize(model));
    }
    try std.testing.expectEqual(@as(?u32, 128_000), contextWindowSize("openai/gpt-4o"));
}

test "fallback context window gives 1M to Claude Opus, Sonnet, and Fable 4.6 and later, including variants, and 200K to older and Haiku models" {
    for ([_][]const u8{
        "anthropic/claude-opus-4.6",
        "anthropic/claude-opus-4-6",
        "anthropic/claude-opus-4.7",
        "anthropic/claude-opus-4-7",
        "anthropic/claude-opus-4.8",
        "anthropic/claude-opus-4-8",
        "anthropic/claude-opus-4.8-fast",
        "anthropic/claude-opus-5",
        "anthropic/claude-opus-5-fast",
        "anthropic/claude-opus-5.5",
        "anthropic/claude-opus-5.5-fast",
        "anthropic/claude-opus-5.5-batch",
        "anthropic/claude-fable-5",
        "anthropic/claude-fable-5.1",
        "anthropic/claude-fable-5.2",
        "anthropic/claude-fable-5.2-fast",
        "anthropic/claude-sonnet-4.6",
        "anthropic/claude-sonnet-4-6",
        "anthropic/claude-sonnet-5",
        "anthropic/claude-sonnet-5.5",
        "anthropic/claude-sonnet-5.5-fast",
    }) |model| {
        errdefer std.debug.print("failed case: {s}, 1M context\n", .{model});
        try std.testing.expectEqual(@as(?u32, 1_000_000), contextWindowSize(model));
    }
    for ([_][]const u8{
        "anthropic/claude-opus-4",
        "anthropic/claude-opus-4-20250514",
        "anthropic/claude-opus-4.5",
        "anthropic/claude-sonnet-4",
        "anthropic/claude-sonnet-4.5",
        "anthropic/claude-sonnet-4-5",
        "anthropic/claude-haiku-4.5",
        "anthropic/claude-haiku-5.5",
        "anthropic/claude-3-haiku",
        "anthropic/claude-beta",
        "anthropic/claude-opus-test-5.5",
    }) |model| {
        errdefer std.debug.print("failed case: {s}, 200K context\n", .{model});
        try std.testing.expectEqual(@as(?u32, 200_000), contextWindowSize(model));
    }
}

test "a Vercel-managed model, a team's virtual model and a team's router are aliases" {
    for ([_][]const u8{ "vercel/v0-1.5-md", "vmc/team-alias", "router/coding" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(namesAlias(model));
    }
    for ([_][]const u8{ "anthropic/claude-opus-4.8", "openai/gpt-5", "vercel", "vmc", "router", "Vercel/v0-1.5-md", "fixture/vercel/model", "" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!namesAlias(model));
    }
}

test "imageLimits resolves all seven provider and model matrix rows" {
    const Case = struct {
        fn_ptr: *const fn ([]const u8) image_data.ImageLimits,
        model: []const u8,
        expected: image_data.ImageLimits,
    };
    const cases = [_]Case{
        // Anthropic <=200k vs >200k (bare and prefixed, incl. mythos)
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-haiku-4.5", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-opus-4.5", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-sonnet-4.6", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-opus-4-6", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-fable-5", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "anthropic/claude-mythos-5.1", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = configuredAnthropicImageLimits, .model = "claude-sonnet-4.6", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = configuredAnthropicImageLimits, .model = "claude-mythos-5.1", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = configuredAnthropicImageLimits, .model = "claude-haiku-4.5", .expected = .conservative },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "claude-sonnet-4.6", .expected = anthropic_large_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "claude-haiku-4.5", .expected = .conservative },
        // DeepSeek flash across Gateway and configured protocols (pro stays conservative)
        .{ .fn_ptr = gatewayImageLimits, .model = "deepseek/deepseek-v4.1-flash", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "private/deepseek-v4.1-flash-1214", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "deepseek/deepseek-v4-flash-vision-exp", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = gatewayImageLimits, .model = "deepseek/deepseek-v4-pro", .expected = .conservative },
        .{ .fn_ptr = configuredAnthropicImageLimits, .model = "deepseek-v4.1-flash", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "deepseek-v4.1-flash", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "private/DEEPSEEK-V4.1-FLASH", .expected = deepseek_vision_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "deepseek-v4-pro", .expected = .conservative },
        // OpenAI (direct/Gateway/configured)
        .{ .fn_ptr = gatewayImageLimits, .model = "openai/gpt-5", .expected = openai_image_limits },
        .{ .fn_ptr = openaiImageLimits, .model = "gpt-5-codex", .expected = openai_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "gpt-5", .expected = openai_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "o3-mini", .expected = openai_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "chatgpt-4o-latest", .expected = openai_image_limits },
        // Google Gemini: 3000 Gateway/configured vs 3600 direct AI Studio
        .{ .fn_ptr = gatewayImageLimits, .model = "google/gemini-2.5-pro", .expected = gemini_gateway_image_limits },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "gemini-2.5-pro", .expected = gemini_gateway_image_limits },
        .{ .fn_ptr = geminiStudioImageLimits, .model = "gemini-2.5-pro", .expected = gemini_studio_image_limits },
        // Grok / unknown / unrecognized
        .{ .fn_ptr = conservativeImageLimits, .model = "grok-4", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "xai/grok-4", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "sdk/vision-model", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "acme/unknown-vision-model", .expected = .conservative },
        .{ .fn_ptr = gatewayImageLimits, .model = "acme/gpt-5", .expected = .conservative },
        .{ .fn_ptr = configuredOpenAIImageLimits, .model = "acme/gpt-5", .expected = openai_image_limits },
        .{ .fn_ptr = configuredAnthropicImageLimits, .model = "openai/gpt-5", .expected = .conservative },
    };
    for (cases) |c| {
        errdefer std.debug.print("failed imageLimits case: {s}\n", .{c.model});
        try std.testing.expectEqual(c.expected, c.fn_ptr(c.model));
    }
    // DeepSeek cliff triggers at >=15 (max_full_res_images = 14) and abs cap is 8192.
    try std.testing.expectEqual(@as(usize, 14), deepseek_vision_image_limits.cliff.?.max_full_res_images);
    try std.testing.expectEqual(@as(u32, 4096), deepseek_vision_image_limits.cliff.?.max_dimension_px);
    try std.testing.expectEqual(@as(u32, 8192), deepseek_vision_image_limits.max_dimension_px);
    // contextWindowSize remains unchanged.
    try std.testing.expectEqual(@as(?u32, 1_000_000), contextWindowSize("anthropic/claude-sonnet-4.6"));
    try std.testing.expectEqual(@as(?u32, null), contextWindowSize("claude-sonnet-4.6"));
}

const image_limits_policy_buffer_bytes = 128;

fn expectValidImageLimitsTier(limits: image_data.ImageLimits) !void {
    try std.testing.expect(limits.max_images == 100 or
        limits.max_images == 600 or
        limits.max_images == 1500 or
        limits.max_images == 3000);
    try std.testing.expect(limits.max_dimension_px == 8000 or limits.max_dimension_px == 8192);
    if (limits.cliff) |cliff| {
        const is_conservative = cliff.max_full_res_images == 20 and cliff.max_dimension_px == 2000;
        const is_deepseek = cliff.max_full_res_images == 14 and cliff.max_dimension_px == 4096;
        try std.testing.expect(is_conservative or is_deepseek);
    }
}

fn isDeepSeekVisionId(model: []const u8) bool {
    const tail = modelTail(model);
    return (std.ascii.startsWithIgnoreCase(model, "deepseek/") or std.ascii.startsWithIgnoreCase(tail, "deepseek-")) and
        ascii_case.containsIgnoreCase(tail, "flash");
}

fn fuzzImageLimitsPolicy(_: void, smith: *std.testing.Smith) anyerror!void {
    var input_buf: [image_limits_policy_buffer_bytes]u8 = undefined;
    const input = input_buf[0..@intCast(smith.slice(&input_buf))];
    var upper_buf: [image_limits_policy_buffer_bytes]u8 = undefined;
    var lower_buf: [image_limits_policy_buffer_bytes]u8 = undefined;
    for (input, 0..) |byte, i| {
        upper_buf[i] = std.ascii.toUpper(byte);
        lower_buf[i] = std.ascii.toLower(byte);
    }
    const upper = upper_buf[0..input.len];
    const lower = lower_buf[0..input.len];

    const gw = gatewayImageLimits(input);
    const co = configuredOpenAIImageLimits(input);
    const ca = configuredAnthropicImageLimits(input);
    const oa = fromOpenAIOrAnthropic(input);

    try expectValidImageLimitsTier(gw);
    try expectValidImageLimitsTier(co);
    try expectValidImageLimitsTier(ca);

    try std.testing.expectEqual(gw, gatewayImageLimits(upper));
    try std.testing.expectEqual(gw, gatewayImageLimits(lower));
    try std.testing.expectEqual(co, configuredOpenAIImageLimits(upper));
    try std.testing.expectEqual(co, configuredOpenAIImageLimits(lower));
    try std.testing.expectEqual(ca, configuredAnthropicImageLimits(upper));
    try std.testing.expectEqual(ca, configuredAnthropicImageLimits(lower));
    try std.testing.expectEqual(oa, fromOpenAIOrAnthropic(upper));
    try std.testing.expectEqual(oa, fromOpenAIOrAnthropic(lower));

    const conservative: image_data.ImageLimits = .conservative;
    try std.testing.expect(std.meta.eql(ca, conservative) or
        std.meta.eql(ca, anthropic_large_image_limits) or
        std.meta.eql(ca, deepseek_vision_image_limits));

    var prefixed_buf: [16 + image_limits_policy_buffer_bytes]u8 = undefined;
    const acme = joined(&prefixed_buf, &.{ "acme/", input });
    if (isDeepSeekVisionId(acme)) {
        try std.testing.expectEqual(deepseek_vision_image_limits, gatewayImageLimits(acme));
    } else {
        try std.testing.expectEqual(conservative, gatewayImageLimits(acme));
    }

    for ([_][]const u8{ "anthropic/", "openai/", "google/", "deepseek/" }) |prefix| {
        const model = joined(&prefixed_buf, &.{ prefix, input });
        try expectValidImageLimitsTier(gatewayImageLimits(model));
        try expectValidImageLimitsTier(configuredOpenAIImageLimits(model));
        const anth = configuredAnthropicImageLimits(model);
        try std.testing.expect(std.meta.eql(anth, conservative) or
            std.meta.eql(anth, anthropic_large_image_limits) or
            std.meta.eql(anth, deepseek_vision_image_limits));
        _ = fromOpenAIOrAnthropic(model);
    }
}

test "image limits policy stays within valid tiers and ignores ASCII case on fuzzed model ids" {
    try std.testing.fuzz({}, fuzzImageLimitsPolicy, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "anthropic/claude-opus-4.6",
            "deepseek/deepseek-v4.1-flash",
            "private/DEEPSEEK-v4-Flash",
            "openai/gpt-5",
            "google/gemini-2.5-pro",
            "claude-mythos-5.1",
            "us.anthropic.claude-sonnet-4-6",
        }) ++ @import("fuzz_corpus").image_limits_policy.*),
    });
}

test "every saved input of the image_limits_policy fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").image_limits_policy, image_limits_policy_buffer_bytes);
}

test "gateway replay policy keeps OpenAI text metadata only for OpenAI-served models and routes" {
    const Routing = model_capabilities.GatewayRouting;
    for ([_][]const u8{ "openai/gpt-4o", "openai/gpt-5.5", "openai/gpt-6.1-sol", "openai/chatgpt-4o-latest", "openai/codex-mini-latest", "openai/o1", "openai/o3-mini", "openai/O4" }) |model| {
        errdefer std.debug.print("failed allowed: {s}\n", .{model});
        try std.testing.expect(isOpenAIServedGatewayModel(model));
    }
    for ([_][]const u8{ "openai/gpt-oss-120b", "openai/gpt-oss-20b", "openai/gpt-", "openai/text-embedding-3-small", "openai/whisper-1", "OpenAI/gpt-5", "openai/GPT-5", "azure/gpt-6.1-sol", "openrouter/openai/gpt-6-luna", "zai/glm-5.3", "anthropic/claude-opus-5.5", "vercel/auto", "vmc/team", "router/coding", "test", "" }) |model| {
        errdefer std.debug.print("failed excluded: {s}\n", .{model});
        try std.testing.expect(!isOpenAIServedGatewayModel(model));
    }
    const only_openai = Routing.on(.gateway, &.{"openai"}, true).apply(.{}, .agent);
    const order_openai = Routing.on(.gateway, &.{"openai"}, false).apply(.{}, .agent);
    const dup_openai = Routing.on(.gateway, &.{ "openai", "openai" }, true).apply(.{}, .agent);
    const mixed = Routing.on(.gateway, &.{ "openai", "bedrock" }, true).apply(.{}, .agent);
    const empty_strict = Routing.on(.gateway, &.{}, true).apply(.{}, .agent);
    const side_strict = Routing.on(.gateway, &.{"openai"}, true).apply(.{}, .side);
    const side_order = Routing.on(.gateway, &.{"openai"}, false).apply(.{}, .side);
    try std.testing.expectEqual(GatewayProviderTarget.only_openai, gatewayProviderTarget(only_openai));
    try std.testing.expectEqual(GatewayProviderTarget.only_openai, gatewayProviderTarget(side_strict));
    try std.testing.expectEqual(GatewayProviderTarget.only_openai, gatewayProviderTarget(.{ .ultrafast = true }));
    try std.testing.expectEqual(GatewayProviderTarget.unrestricted, gatewayProviderTarget(order_openai));
    try std.testing.expectEqual(GatewayProviderTarget.unrestricted, gatewayProviderTarget(side_order));
    try std.testing.expectEqual(GatewayProviderTarget.unrestricted, gatewayProviderTarget(empty_strict));
    try std.testing.expectEqual(GatewayProviderTarget.only_other, gatewayProviderTarget(dup_openai));
    try std.testing.expectEqual(GatewayProviderTarget.only_other, gatewayProviderTarget(mixed));

    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture(null, .openai, "openai/gpt-5"));
    try std.testing.expectEqual(OpenAITextMetadata.keep, openAITextMetadataForCapture("openai/gpt-5", .absent, null));
    try std.testing.expectEqual(OpenAITextMetadata.keep, openAITextMetadataForCapture("openai/gpt-5", .openai, null));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture("openai/gpt-5", .other_or_malformed, null));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture("openai/gpt-oss-120b", .openai, null));
    try std.testing.expectEqual(OpenAITextMetadata.keep, openAITextMetadataForCapture("router/coding", .openai, "openai/gpt-5"));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture("router/coding", .openai, null));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture("router/coding", .openai, "openai/gpt-oss-120b"));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForCapture("router/coding", .absent, "openai/gpt-5"));

    try std.testing.expectEqual(OpenAITextMetadata.keep, openAITextMetadataForSend("openai/gpt-5", .{}));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForSend("openai/gpt-5", dup_openai));
    try std.testing.expectEqual(OpenAITextMetadata.keep, openAITextMetadataForSend("vmc/team", only_openai));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForSend("vmc/team", order_openai));
    try std.testing.expectEqual(OpenAITextMetadata.strip, openAITextMetadataForSend("openai/gpt-oss-120b", .{ .ultrafast = true }));
}
