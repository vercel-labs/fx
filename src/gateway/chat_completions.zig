const std = @import("std");
const codec = @import("chat_completions_protocol.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const provider_set = @import("../core/gateway/provider_set.zig");
const catalog = @import("../core/gateway/model_catalog.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog_metadata = @import("../core/gateway/model_catalog_metadata.zig");
const classifier = @import("../core/permissions/auto_classifier.zig");
const gateway_step = @import("../core/agent/runtime/gateway_step.zig");
const review_messages = @import("vercel_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const io = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const model_provider = @import("../core/config/model_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const sse = @import("sse.zig");
const gateway_client = @import("client.zig");
const transport = @import("configured_transport.zig");
const responses = @import("configured_responses.zig");
const responses_protocol = @import("responses_protocol.zig");
const anthropic_messages = @import("anthropic_messages_protocol.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const Allocator = std.mem.Allocator;

/// Every callback borrows the immutable definition from the owning profile runtime.
pub fn bundle(definition: *const definitions.Definition) provider_set.Bundle {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{
        // The image fallback asks the connection's own vision model, so it
        // is on only when the settings name one.
        .capabilities = .{ .vision_fallback = definition.vision_model != null, .vision_model = definition.vision_model },
        .title_model = definition.title_model,
        // Each protocol sends signed or encrypted reasoning back, so a model
        // that binds it does here too.
        .agent_stream = .{
            .context = context,
            .stream_fn = stream,
            .build_request_fn = build,
            .project_replay_fn = replay_projection(definition.protocol),
            .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
            .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
            .image_limits_fn = switch (definition.protocol) {
                .@"anthropic-messages" => vercel_model_policy.configuredAnthropicImageLimits,
                .@"openai-chat-completions", .@"openai-responses" => vercel_model_policy.configuredOpenAIImageLimits,
            },
            .fixed_efforts_fn = declared_efforts,
        },
        .model_catalog = model_catalog_provider(definition),
        .cli_model_catalog = .{ .context = context, .fetch_fn = fetch_cli_catalog },
        .permission_reviewer = .{ .context = context, .review_fn = review, .records_network_calls = true },
    };
}

/// The models the definition declares, and the server's own when its
/// settings turn `fetch_models` on. Borrows the definition, which must
/// outlive the provider.
fn model_catalog_provider(definition: *const definitions.Definition) catalog.Provider {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{
        .context = context,
        .fetch_fn = fetch_catalog,
        .lookup_capabilities_fn = lookup_capabilities,
        .provider_id = bound_identity(definition),
        .fetch_starts_helper = definition.auth == .command and definition.fetch_models,
    };
}

/// The models the definition declares, with no request of its own: for a
/// host that owns the network and refuses `fetch_models`. Borrows the
/// definition, which must outlive the provider.
pub fn declared_model_catalog_provider(definition: *const definitions.Definition) catalog.Provider {
    const context: *anyopaque = @ptrCast(@constCast(definition));
    return .{ .context = context, .fetch_fn = fetch_declared_catalog, .lookup_capabilities_fn = lookup_capabilities, .provider_id = bound_identity(definition) };
}

fn definition_at(raw: ?*anyopaque) *const definitions.Definition {
    return @ptrCast(@alignCast(raw.?));
}

fn bound_identity(definition: *const definitions.Definition) model_provider.ProviderId {
    var identity = model_provider.parse(definition.id).?;
    identity.configured.binding = definition.binding_identity();
    return identity;
}

fn build(raw: ?*anyopaque, alloc: Allocator, request: streams.RequestData) ![]u8 {
    return build_for(definition_at(raw), alloc, request);
}

/// The request body for `definition`, omitting replay parts recorded for
/// another endpoint. Caller owns the result.
pub fn build_for(definition: *const definitions.Definition, alloc: Allocator, request: streams.RequestData) ![]u8 {
    const identity = bound_identity(definition);
    if (debug_trace.isScopeEnabled("gateway")) {
        for (request.messages) |message| if (message.provider_replay) |replay| {
            if (!replay.matches(.{ .provider = identity, .model = request.model })) {
                debug_trace.logf("gateway", "provider_replay_omitted reason=source_mismatch", .{});
                break;
            }
        };
    }
    const metadata = definition.metadata_for(request.model);
    const request_fields: request_fragment.Fragment = if (metadata) |known| known.request orelse .{} else .{};
    var outbound = request;
    if (outbound.provider_options.reasoning) |effort| {
        if (effort.isDefault()) outbound.provider_options.reasoning = null;
    }
    const level = effort_fields(metadata, outbound.provider_options.reasoning);
    return switch (definition.protocol) {
        .@"openai-chat-completions" => codec.build_request(alloc, outbound, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .output_limit_field = if (metadata) |known| known.output_limit_field orelse .max_tokens else .max_tokens,
            .request_fields = request_fields,
            .effort_fields = level,
        }),
        .@"openai-responses" => responses.build_request(alloc, outbound, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .request_fields = request_fields,
            .effort_fields = level,
            .include_reasoning = declares_efforts(metadata),
        }),
        .@"anthropic-messages" => anthropic_messages.build_request(alloc, outbound, .{
            .tool_choice_mode = definition.tool_choice_mode,
            .provider = &identity,
            .request_fields = request_fields,
            .effort_fields = level,
        }),
    };
}

/// How a connection's protocol reads a successful streamed reply.
fn consumer(protocol: definitions.Protocol) transport.ConsumeFn {
    return switch (protocol) {
        .@"openai-chat-completions" => consume,
        .@"openai-responses" => responses.consume,
        .@"anthropic-messages" => consume_messages,
    };
}

/// Which replay parts a connection's protocol keeps for a later request.
fn replay_projection(protocol: definitions.Protocol) *const fn (Allocator, ?types.ProviderReplay, []const types.ToolCall, bool, bool) anyerror!?types.ProviderReplay {
    return switch (protocol) {
        .@"openai-chat-completions" => project_replay,
        .@"openai-responses" => responses_protocol.selectReplayParts,
        .@"anthropic-messages" => anthropic_messages.project_replay,
    };
}

/// Whether the model's settings, its own or `model_defaults`, declare at
/// least one effort level: the settings' word that the model reasons.
fn declares_efforts(metadata: ?definitions.ModelMetadata) bool {
    const known = metadata orelse return false;
    const levels = known.reasoning_efforts orelse return false;
    return levels.len != 0;
}

/// The request fields of the level `effort` names, when the model declares it.
fn effort_fields(metadata: ?definitions.ModelMetadata, effort: ?types.ReasoningEffort) ?request_fragment.Fragment {
    const known = metadata orelse return null;
    const chosen = effort orelse return null;
    const level = known.effort(chosen.gatewayValue() orelse return null) orelse return null;
    return level.fields;
}

pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
    const selected = try codec.project_replay(alloc, replay, calls, text, reasoning);
    if (replay != null and selected == null) debug_trace.logf("gateway", "provider_replay_omitted reason={s}", .{if (reasoning) "associated_calls_removed" else "reasoning_removed"});
    return selected;
}

test "chat completions adapter binds replay to endpoint authority and wires projection" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    var changed_registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:5678/v1","auth":{"type":"none"}}}
    );
    defer changed_registry.deinit(alloc);
    const definition = registry.get("local").?;
    const adapter = bundle(definition).agent_stream.?;
    // A custom connection names models its own way; the model, not the protocol, says who made it.
    try std.testing.expect(adapter.fromOpenAIOrAnthropic("claude-opus-4-6"));
    try std.testing.expect(adapter.fromOpenAIOrAnthropic("openai/gpt-6.1-sol"));
    try std.testing.expect(!adapter.fromOpenAIOrAnthropic("local-model"));
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = bundle(definition).model_catalog.?.provider_id, .model = "model" },
        .parts_json = "{\"reasoning_details\":[{\"signature\":\"signed\"}],\"_tool_call_ids\":[]}",
    };
    const selected = (try adapter.projectReplay(alloc, replay, &.{}, false, true)).?;
    try std.testing.expect(selected.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try adapter.projectReplay(alloc, replay, &.{}, true, false) == null);
    const request: streams.RequestData = .{
        .model = "model",
        .instructions = &.{.{ .role = .system, .content = "instructions" }},
        .messages = &.{.{ .role = .assistant, .content = "answer", .provider_replay = replay }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const matching = try adapter.build_request_fn.?(adapter.context, alloc, request);
    defer alloc.free(matching);
    try std.testing.expect(std.mem.find(u8, matching, "reasoning_details") != null);
    const other = bundle(changed_registry.get("local").?).agent_stream.?;
    const stripped = try other.build_request_fn.?(other.context, alloc, request);
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "reasoning_details") == null);
    try std.testing.expect(request.messages[0].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
}

test "chat completions adapter clears auto reasoning across all protocols" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{
        \\  "chat":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "chathi":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"},"model_metadata":{"model":{"reasoning_efforts":{"high":{"reasoning_effort":"high"}}}}},
        \\  "resp":{"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "anth":{"protocol":"anthropic-messages","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}
        \\}
    );
    defer registry.deinit(alloc);
    const base: streams.RequestData = .{
        .model = "model",
        .messages = &.{.{ .role = .user, .content = "hello" }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    var auto_req = base;
    auto_req.provider_options.reasoning = types.ReasoningEffort.auto;
    for ([_][]const u8{ "chat", "chathi", "resp", "anth" }) |name| {
        const def = registry.get(name).?;
        const omitted = try build_for(def, alloc, base);
        defer alloc.free(omitted);
        const with_auto = try build_for(def, alloc, auto_req);
        defer alloc.free(with_auto);
        try std.testing.expectEqualStrings(omitted, with_auto);
    }
    try std.testing.expect(effort_fields(registry.get("chathi").?.metadata_for("model"), types.ReasoningEffort.auto) == null);
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: streams.ModelRequest) !streams.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    _ = try transport.tokenOf(definition_at(raw), request);
    const payload = request.prepared_request_body orelse try build(raw, alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    const definition = definition_at(raw);
    return transport.send(alloc, definition, request, payload, consumer(definition.protocol));
}

/// Parses a successful streamed Chat Completions reply from `reader`,
/// telling `progress` about each event when it is set. Its failures carry no
/// detail, so it masks no secret.
pub fn consume(alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress, _: []const []const u8) !streams.Result {
    var limits: codec.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return codec.consume_stream(alloc, reader, request.data(), limits, request.events, request.cancel_flag, progress);
}

/// The same for an Anthropic Messages reply. Its failures do carry detail:
/// an error event's whole data, or a fixed message in place of data past
/// the local limit, never a cut of it. So it masks no secret itself, and
/// `configured_transport` masks the whole detail after it returns.
fn consume_messages(alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest, progress: ?sse.Progress, _: []const []const u8) !streams.Result {
    var limits: anthropic_messages.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    return anthropic_messages.consume_stream(alloc, reader, request.data(), limits, request.events, request.cancel_flag, progress);
}

/// The returned entry borrows its strings and lists no effort levels;
/// fetch_catalog replaces the strings with owned copies and adds the levels.
fn metadata_entry(metadata: definitions.ModelMetadata) catalog.ModelCatalogEntry {
    const vision = metadata.supports_vision orelse false;
    return .{
        .id = @constCast(metadata.id),
        .model_type = @constCast("language"),
        .has_reasoning = if (metadata.reasoning_efforts) |levels| levels.len > 0 else false,
        .has_tool_use = metadata.supports_tool_use orelse false,
        // Chat completions sends images as inline base64 content parts, so
        // vision support implies file input through the same path.
        .has_vision = vision,
        .has_file_input = vision,
        .context_window = metadata.context_window orelse 0,
        .max_tokens = metadata.max_output_tokens orelse 0,
    };
}

/// The levels the connection's settings declare for `model`, its own or its
/// `model_defaults`, and none for a model they say nothing about: the only
/// levels `effort_fields` can send, known with no catalog.
fn declared_efforts(raw: ?*anyopaque, model: []const u8) model_capabilities.ReasoningEffortOptions {
    const metadata = definition_at(raw).metadata_for(model) orelse return .{};
    return effort_options(metadata);
}

/// The levels a model's settings declare, in their order.
fn effort_options(metadata: definitions.ModelMetadata) model_capabilities.ReasoningEffortOptions {
    var options: model_capabilities.ReasoningEffortOptions = .{};
    for (metadata.reasoning_efforts orelse return options) |level| {
        // The settings parser already holds names to this rule and count.
        options.values[options.len] = types.ReasoningEffort.parse(level.name) orelse continue;
        options.len += 1;
    }
    return options;
}

fn lookup_capabilities(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
    const metadata = definition_at(raw).metadata_for(model) orelse return .{};
    var listed = model_catalog_metadata.fromCatalogEntry(metadata_entry(metadata));
    listed.reasoning_efforts = effort_options(metadata);
    return model_capabilities.mergeCapabilities(.{}, listed);
}

fn fetch_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    var loaded = try load_models(definition_at(raw), alloc, input.cancel_flag);
    if (loaded.failure == .cancelled) {
        catalog.freeModelCatalog(alloc, &loaded.entries);
        return .{ .failure = .{ .category = .cancellation } };
    }
    return .{ .catalog = loaded.entries };
}

fn fetch_declared_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    return .{ .catalog = try declared_entries(definition_at(raw), alloc) };
}

const LoadedModels = struct {
    /// Owned entries: the declared models in the settings' order, then
    /// the ones only the server lists, in its order.
    entries: std.ArrayList(catalog.ModelCatalogEntry),
    /// Why the server's list is missing, when fx asked for it.
    failure: ?transport.ModelsFailure = null,
};

fn declared_entries(definition: *const definitions.Definition, alloc: Allocator) Allocator.Error!std.ArrayList(catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(catalog.ModelCatalogEntry) = .empty;
    errdefer catalog.freeModelCatalog(alloc, &entries);
    for (definition.model_metadata) |declared| {
        try append_entry(alloc, &entries, definition.metadata_for(declared.id).?);
    }
    return entries;
}

/// The declared models, with the server's after them when the settings turn
/// `fetch_models` on. A model only the server lists takes `model_defaults`.
/// A failed request leaves the declared models
/// (`tests/tla/configured_provider/ConfiguredCatalog.tla` FallbackIsDeclared).
fn load_models(definition: *const definitions.Definition, alloc: Allocator, cancel_flag: ?*std.atomic.Value(bool)) Allocator.Error!LoadedModels {
    var entries = try declared_entries(definition, alloc);
    errdefer catalog.freeModelCatalog(alloc, &entries);
    if (!definition.fetch_models) return .{ .entries = entries };
    var served = try transport.fetchModelIds(alloc, definition, cancel_flag);
    switch (served) {
        .failure => |failure| {
            debug_trace.logf("gateway", "event=configured_models_unavailable connection={s} reason={t}", .{ definition.id, failure });
            return .{ .entries = entries, .failure = failure };
        },
        .ids => |*ids| {
            defer transport.freeIds(alloc, ids);
            for (ids.items) |id| {
                if (definition.model(id) != null) continue;
                try append_entry(alloc, &entries, definition.metadata_for(id) orelse .{ .id = id });
            }
        },
    }
    return .{ .entries = entries };
}

/// Adds `metadata` to `entries` as an entry that owns its strings and levels.
fn append_entry(alloc: Allocator, entries: *std.ArrayList(catalog.ModelCatalogEntry), metadata: definitions.ModelMetadata) Allocator.Error!void {
    var entry = metadata_entry(metadata);
    entry.id = try alloc.dupe(u8, entry.id);
    errdefer alloc.free(entry.id);
    entry.model_type = try alloc.dupe(u8, entry.model_type);
    errdefer alloc.free(entry.model_type);
    errdefer entry.reasoning_efforts.deinit(alloc);
    try entry.reasoning_efforts.appendSlice(alloc, effort_options(metadata).slice());
    try entries.append(alloc, entry);
}

test "a custom connection never asks its provider for a compaction block, on every protocol, though its Claude and GPT replies still bind" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"chat":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\ "responses":{"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\ "messages":{"protocol":"anthropic-messages","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    for ([_][]const u8{ "chat", "responses", "messages" }) |id| {
        errdefer std.debug.print("failed connection: {s}\n", .{id});
        const adapter = bundle(registry.get(id).?).agent_stream.?;
        try std.testing.expect(adapter.provider_compaction_fn == null);
        for ([_][]const u8{ "claude-opus-4-6", "anthropic/claude-opus-5.5", "gpt-6.1-sol", "openai/gpt-6.3-astra" }) |model| {
            try std.testing.expect(adapter.providerCompaction(model) == null);
            // fx's own summary keeps no turn of these, as on any route.
            try std.testing.expect(adapter.bindsReasoning(model));
        }
    }
}

test "configured connections never claim an authoritative model catalog" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"},"fetch_models":true}}
    );
    defer registry.deinit(alloc);
    try std.testing.expect(!bundle(registry.get("local").?).capabilities.authoritative_model_catalog);
}

test "configured capability lookup matches catalog projection and preserves unknowns" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"},"model_metadata":{"small":{"context_window":8192,"max_output_tokens":512,"supports_tool_use":true,"supports_vision":true},"large":{"context_window":32768,"max_output_tokens":1024,"supports_tool_use":false},"partial":{"max_output_tokens":128},"unknown":{}}}}
    );
    defer registry.deinit(alloc);
    const provider = bundle(registry.get("local").?).model_catalog.?;
    var fetched = try provider.fetch(alloc, .{ .endpoint = "unused" });
    defer catalog.freeModelCatalog(alloc, &fetched.catalog);
    for (fetched.catalog.items) |entry| {
        const actual = provider.lookupCapabilities(entry.id).?;
        try model_capabilities.expectCapabilitiesEqualForTest(model_capabilities.mergeCapabilities(.{}, model_catalog_metadata.fromCatalogEntry(entry)), actual);
        const declared_vision = std.mem.eql(u8, entry.id, "small");
        try std.testing.expectEqual(declared_vision, actual.supports_vision);
        try std.testing.expectEqual(
            if (declared_vision) model_capabilities.ImageInputSupport.native else model_capabilities.ImageInputSupport.non_native,
            actual.image_input_support,
        );
    }
    try std.testing.expectEqual(@as(?u32, 512), provider.lookupCapabilities("small").?.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, 1024), provider.lookupCapabilities("large").?.max_output_tokens);
    try std.testing.expect(provider.lookupCapabilities("partial").?.context_window == null);
    try std.testing.expect(provider.lookupCapabilities("unknown").?.max_output_tokens == null);
    try model_capabilities.expectCapabilitiesEqualForTest(.{}, provider.lookupCapabilities("missing-fast").?);
}

test "a declared-only model catalog lists the declared models in order and stops on cancel" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"https://models.example/v1","auth":{"type":"none"},"model_metadata":{"first":{"context_window":8192},"second":{"context_window":32768}}}}
    );
    defer registry.deinit(alloc);
    const provider = declared_model_catalog_provider(registry.get("local").?);
    var listed = try provider.fetch(alloc, .{ .endpoint = "unused" });
    defer catalog.freeModelCatalog(alloc, &listed.catalog);
    try std.testing.expectEqual(@as(usize, 2), listed.catalog.items.len);
    try std.testing.expectEqualStrings("first", listed.catalog.items[0].id);
    try std.testing.expectEqualStrings("second", listed.catalog.items[1].id);

    var cancel_flag = std.atomic.Value(bool).init(true);
    var cancelled = try provider.fetch(alloc, .{ .endpoint = "unused", .cancel_flag = &cancel_flag });
    defer switch (cancelled) {
        .catalog => |*entries| catalog.freeModelCatalog(alloc, entries),
        .failure => {},
    };
    try std.testing.expect(cancelled == .failure);
    try std.testing.expectEqual(catalog.FailureCategory.cancellation, cancelled.failure.category);
}

fn fetch_cli_catalog(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
    const provenance = catalog.Provenance{ .access = catalog.AccessMetadata.init(input.access) };
    const exhausted: gateway_provider.CliModelCatalogResult = .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .resource_exhausted } } };
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    const definition = definition_at(raw);
    var loaded = load_models(definition, alloc, input.cancel_flag) catch return exhausted;
    defer catalog.freeModelCatalog(alloc, &loaded.entries);
    if (loaded.failure == .cancelled) return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    var ids = catalog.projectModelIds(alloc, loaded.entries.items) catch return exhausted;
    const notice = if (loaded.failure) |failure|
        alloc.print("could not get the model list of {s}: {s}; showing the models in settings", .{ definition.id, failure.text() }) catch {
            for (ids.items) |id| alloc.free(id);
            ids.deinit(alloc);
            return exhausted;
        }
    else
        null;
    return .{ .loaded = .{ .ids = ids, .provenance = provenance, .notice = notice } };
}

const Review = struct { definition: *const definitions.Definition, input: classifier.ProviderInput };
fn review(raw: ?*anyopaque, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
    var state = Review{ .definition = definition_at(raw), .input = input };
    return classifier.Reviewer.withTransportModel(.{ .context = &state, .build_fn = build_review, .send_fn = send_review }, input.cancel_flag, classifier.Reviewer.default_timeout_ms, state.definition.reviewer_model orelse request.review_turn.model).review(alloc, request);
}
fn build_review(raw: *anyopaque, alloc: Allocator, model: []const u8, _: []const u8, instructions: []const types.ChatMessage, messages: []const types.ChatMessage, follow_up: []const types.ChatMessage, target_id: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool)) ![]u8 {
    // This reviewer does not read stored answers, so it never gets read turns.
    if (follow_up.len > 0) return error.ReadTurnsUnsupported;
    const state: *Review = @ptrCast(@alignCast(raw));
    // A thinking endpoint such as DeepSeek's refuses an earlier assistant tool
    // call without its reasoning_content, or restores the reasoning from the
    // call ID, and the reviewer must never see that reasoning. So the pending
    // call stays out of the request; the user message carries the exact action
    // and its call ID as text (`tests/tla/auto_classifier/ReviewPacket.tla`
    // ReviewNeverRejected, NoReasoningToReviewer).
    const context = try review_messages.pendingToolReviewContext(alloc, messages, target_id, deadline, cancel);
    debug_trace.logf("permission", "event=auto_review_pending_call_omitted reason=chat_completions_text_only target_call_id={s}", .{target_id});
    const output_limit = if (state.definition.metadata_for(model)) |metadata| @min(metadata.max_output_tokens orelse 2048, 2048) else 2048;
    return build(@ptrCast(@constCast(state.definition)), alloc, .{ .model = model, .instructions = instructions, .messages = context, .tools = .{ .additional_functions = &.{classifier.function_schema} }, .tool_choice = .required, .provider_options = .{}, .max_output_tokens = output_limit });
}

test "chat completions review request sends only the instruction and the user context" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    var state = Review{ .definition = registry.get("local").?, .input = .{} };
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(1000) });
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Review the pending action." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "review_context_kind: normal\n\n<review_data encoding=\"xml-escaped-text\">target_tool_call_id: \"call_ds_1\"</review_data>\n" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "call_ds_1", .name = "shell", .arguments_json = "{\"request\":{\"action\":\"run\",\"command\":\"rm victim.txt\"}}" }} },
    };
    const body = try build_review(&state, alloc, "model", "", &instructions, &messages, &.{}, "call_ds_1", deadline, &cancel);
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"system\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"permission_decision\"") != null);
    // A thinking endpoint such as DeepSeek's refuses an assistant tool call
    // without its reasoning, or restores that reasoning from the call ID, so
    // neither the call nor its ID goes out natively. The ID stays only as text
    // in the user message, and the call's arguments not at all.
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"assistant\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"tool\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_calls\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_call_id\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "rm victim.txt") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "call_ds_1"));
}

fn ignore_event(_: *anyopaque, _: streams.Event) void {}
fn free_result(raw: *anyopaque, alloc: Allocator) void {
    const result: *streams.Result = @ptrCast(@alignCast(raw));
    result.deinit(alloc);
    alloc.destroy(result);
}
fn send_review(raw: *anyopaque, alloc: Allocator, model: []const u8, payload: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool)) !classifier.TransportOutcome {
    const state: *Review = @ptrCast(@alignCast(raw));
    var delivery: streams.DeliveryCertainty = .init();
    var evidence: streams.AttemptEvidence = .{};
    var event_context: u8 = 0;
    // This stream does not come from `provider_set.Set.select`, so it names
    // the connection for the trace itself, as `select` does.
    var review_stream = bundle(state.definition).agent_stream.?;
    review_stream.trace_name = state.definition.id;
    const sent = gateway_step.streamModelCompletion(review_stream, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = state.input.credential, .source = state.input.credential_source } },
        .model = model,
        .retry_count = 1,
        .messages = &.{},
        .tools = .{ .additional_functions = &.{classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .prepared_request_body = payload,
        .trace_ctx = .{},
        .content_capture_limit = 16 * 1024,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = ignore_event },
        .cancel_flag = cancel,
    });
    return reviewSendOutcome(alloc, sent, delivery.load(), cancel.load(.seq_cst));
}

/// How a review send ends, from what its stream returned, whether the request
/// may have left, and whether the review was cancelled by then. Takes ownership
/// of `sent`.
fn reviewSendOutcome(
    alloc: Allocator,
    sent: anyerror!streams.Result,
    delivery: streams.DeliveryCertainty.State,
    cancelled: bool,
) !classifier.TransportOutcome {
    var result = sent catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.RequiredToolMissing and !cancelled) return .{ .completion = .{ .completion = .{} } };
        const cause = if (gateway_client.networkFailureEvidence(err, delivery)) |evidence| evidence.cause else null;
        return classifier.TransportOutcome.ofSendError(err, cancelled, cause);
    };
    errdefer result.deinit(alloc);
    if (cancelled) {
        result.deinit(alloc);
        return .cancelled;
    }
    if (result == .failed) {
        const failure = classifier.TransportFailure.ofProvider(result.failed);
        result.deinit(alloc);
        return .{ .failed = failure };
    }
    // A review the output limit cut off holds no decision, and the same
    // review would be cut off again, so it stays unavailable.
    if (result.completed.completion.finish_reason == .length) {
        result.deinit(alloc);
        return .{ .failed = .{ .kind = .rejected, .error_name = "output_limit" } };
    }
    if (classifier.TransportFailure.ofFinishReason(result.completed.completion.finish_reason)) |failure| {
        result.deinit(alloc);
        return .{ .failed = failure };
    }
    const owned = try alloc.create(streams.Result);
    owned.* = result;
    return .{ .completion = .{ .completion = owned.completed.completion, .context = owned, .deinit_fn = free_result } };
}

test "a custom connection's review send ends like the other reviewers' sends" {
    const Tag = std.meta.Tag(classifier.TransportOutcome);
    const finished = struct {
        fn with(reason: ?types.ProviderFinishReason) streams.Result {
            return .{ .completed = .{ .completion = .{ .finish_reason = reason } } };
        }
    }.with;
    const cases = [_]struct {
        name: []const u8,
        sent: anyerror!streams.Result,
        delivery: streams.DeliveryCertainty.State = .definitely_unsent,
        cancelled: bool = false,
        outcome: Tag,
        kind: ?classifier.TransportFailure.Kind = null,
    }{
        .{ .name = "a cancel", .sent = error.Cancelled, .outcome = .cancelled },
        // The proxy tunnel spells a cancel `Canceled` (`typesafe_permission_reviewer.zig`).
        .{ .name = "a cancel spelled Canceled", .sent = error.Canceled, .outcome = .cancelled },
        // An Esc that lands while the send fails is a cancel, never a failure the person is asked about.
        .{ .name = "an Esc while a proxy refuses", .sent = error.ProxyAuthenticationRequired, .cancelled = true, .outcome = .cancelled },
        .{ .name = "an Esc after a finished reply", .sent = finished(.tool_calls), .cancelled = true, .outcome = .cancelled },
        // A filter refuses the same review again (`tests/tla/auto_classifier/ReviewWait.tla` NoRetryAfterPermanent).
        .{ .name = "a content filter", .sent = finished(.content_filter), .outcome = .failed, .kind = .content_filter },
        .{ .name = "a provider error", .sent = finished(.provider_error), .outcome = .failed, .kind = .server },
        .{ .name = "a reply cut at its limit", .sent = finished(.length), .outcome = .failed, .kind = .rejected },
        .{ .name = "a proxy that refuses the sign-in", .sent = error.ProxyAuthenticationRequired, .outcome = .failed, .kind = .rejected },
        .{ .name = "no connection", .sent = error.ConnectionRefused, .outcome = .failed, .kind = .offline },
        .{ .name = "timeout after send", .sent = error.ConnectionTimedOut, .delivery = .possibly_sent, .outcome = .failed, .kind = .dropped },
        .{ .name = "network down after send", .sent = error.NetworkDown, .delivery = .possibly_sent, .outcome = .failed, .kind = .dropped },
        .{ .name = "a rate limit", .sent = .{ .failed = .{ .kind = .rate_limited } }, .outcome = .failed, .kind = .rate_limited },
        .{ .name = "tool calls", .sent = finished(.tool_calls), .outcome = .completion },
        .{ .name = "no finish reason", .sent = finished(null), .outcome = .completion },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var outcome = try reviewSendOutcome(std.testing.allocator, case.sent, case.delivery, case.cancelled);
        defer if (outcome == .completion) outcome.completion.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.outcome, std.meta.activeTag(outcome));
        if (case.kind) |kind| try std.testing.expectEqual(kind, outcome.failed.kind);
    }
}

test "eb03: ChatMessage.input_id leaves configured protocol request bodies byte-identical" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{
        \\  "chat": {"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "resp": {"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "anth": {"protocol":"anthropic-messages","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}
        \\}
    );
    defer registry.deinit(alloc);

    const tool_call = types.ToolCall{ .id = "call_1", .name = "read_file", .arguments_json = "{}" };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const without_id = [_]types.ChatMessage{
        .{ .role = .user, .content = "initial prompt" },
        .{ .role = .assistant, .tool_calls = &.{tool_call} },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "ok", .tool_result_status = .success },
        .{ .role = .user, .content = "follow up steer", .restored_steering = true },
    };
    var with_id = without_id;
    with_id[0].input_id = 42;
    with_id[3].input_id = 43;

    for ([_][]const u8{ "chat", "resp", "anth" }) |name| {
        const definition = registry.get(name).?;
        const body_without = try build_for(definition, alloc, .{
            .model = "model",
            .instructions = &instructions,
            .messages = &without_id,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body_without);
        const body_with = try build_for(definition, alloc, .{
            .model = "model",
            .instructions = &instructions,
            .messages = &with_id,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body_with);
        try std.testing.expectEqualStrings(body_without, body_with);
    }
}

test "ChatMessage.permission_feedback_tool_call_id leaves protocol request bodies byte-identical and keeps non-tool tool_call_id rejected" {
    const gemini_interactions = @import("gemini_interactions_protocol.zig");
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{
        \\  "chat": {"protocol":"openai-chat-completions","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "resp": {"protocol":"openai-responses","base_url":"http://localhost:1234/v1","auth":{"type":"none"}},
        \\  "anth": {"protocol":"anthropic-messages","base_url":"http://localhost:1234/v1","auth":{"type":"none"}}
        \\}
    );
    defer registry.deinit(alloc);

    const tool_call = types.ToolCall{ .id = "call_1", .name = "write_file", .arguments_json = "{\"path\":\"b.txt\",\"content\":\"x\"}" };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const without_link = [_]types.ChatMessage{
        .{ .role = .user, .content = "write b.txt" },
        .{ .role = .assistant, .tool_calls = &.{tool_call} },
        .{
            .role = .tool,
            .tool_call_id = "call_1",
            .tool_name = "write_file",
            .content = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"user_denied\"}}",
            .tool_result_status = .failure,
        },
        .{ .role = .user, .content = "Permission denied by user", .permission_feedback = true },
    };
    var with_link = without_link;
    with_link[3].permission_feedback_tool_call_id = "call_1";

    for ([_][]const u8{ "chat", "resp", "anth" }) |name| {
        const definition = registry.get(name).?;
        const body_without = try build_for(definition, alloc, .{
            .model = "model",
            .instructions = &instructions,
            .messages = &without_link,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body_without);
        const body_with = try build_for(definition, alloc, .{
            .model = "model",
            .instructions = &instructions,
            .messages = &with_link,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body_with);
        try std.testing.expectEqualStrings(body_without, body_with);
    }

    const gemini_without = try gemini_interactions.build_request(alloc, .{
        .model = "gemini-3-flash",
        .instructions = &instructions,
        .messages = &without_link,
        .tool_choice = .auto,
        .provider_options = .{},
    }, .{ .provider = .google });
    defer alloc.free(gemini_without);
    const gemini_with = try gemini_interactions.build_request(alloc, .{
        .model = "gemini-3-flash",
        .instructions = &instructions,
        .messages = &with_link,
        .tool_choice = .auto,
        .provider_options = .{},
    }, .{ .provider = .google });
    defer alloc.free(gemini_with);
    try std.testing.expectEqualStrings(gemini_without, gemini_with);

    var malformed = without_link;
    malformed[3].tool_call_id = "call_1";
    const malformed_request: streams.RequestData = .{
        .model = "model",
        .instructions = &instructions,
        .messages = &malformed,
        .tool_choice = .auto,
        .provider_options = .{},
    };
    try std.testing.expectError(error.InvalidToolHistory, codec.build_request(alloc, malformed_request, .{}));
    try std.testing.expectError(error.InvalidToolHistory, anthropic_messages.build_request(alloc, malformed_request, .{}));
    try std.testing.expectError(error.InvalidToolHistory, gemini_interactions.build_request(alloc, malformed_request, .{ .provider = .google }));
}

// The Fast Talker of live steering v2 on a custom connection: the real
// attempts send on this adapter, over loopback HTTP, to the URL the
// connection's settings name (`tests/tla/talker/TalkerCustom.tla`).
const talker_route = @import("talker_route_testing.zig");
const talker_test_server = @import("responses_test_server.zig");
const talker_module = @import("../core/talker/talker.zig");
const profile_paths = @import("../core/shared/profile_paths.zig");
const custom_replies = talker_route.custom_replies;

const talker_key = "local-key";
const talker_team = "team-a";

/// A custom connection `local` on a loopback server, written to a private
/// home's settings.json as a person writes it and read as fx reads it at
/// launch, with real Talker attempts sending on it. Its `main` model
/// declares high before low, `unranked` fast and deep, which no ladder
/// ranks; each level sends its own `x_level` field.
const CustomTalker = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    protocol: talker_route.CustomProtocol,
    fetch: bool,
    base_url: []u8,
    registry: definitions.Registry,
    harness: *talker_route.Harness,

    fn start(alloc: Allocator, protocol: talker_route.CustomProtocol, fetch: bool, answers: []const talker_route.Reply) !*CustomTalker {
        const self = try alloc.create(CustomTalker);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .home = undefined, .protocol = protocol, .fetch = fetch, .base_url = undefined, .registry = undefined, .harness = undefined };
        errdefer self.tmp.cleanup();
        self.home = try io.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        const server = try talker_test_server.Server.start(alloc, std.testing.io, answers);
        errdefer server.stop();
        self.base_url = try server.url(alloc, "/v1");
        errdefer alloc.free(self.base_url);
        const providers = try self.providersJson(self.base_url);
        defer alloc.free(providers);
        try self.writeSettings(providers);
        self.registry = try definitions.Registry.parse_json(alloc, providers);
        errdefer self.registry.deinit(alloc);
        const definition = self.registry.get("local").?;
        var stream_value = bundle(definition).agent_stream.?;
        stream_value.trace_name = definition.id;
        const route: talker_route.Route = .{
            .provider = stream_value,
            .provider_id = try model_provider.parse("local").?.bind(self.registry),
            .endpoint_env = "",
            .catalog = null,
            .authoritative = false,
            .main_model = "main",
        };
        self.harness = try talker_route.Harness.adopt(alloc, std.testing.io, route, server, &.{
            .{ "HOME", self.home },
            .{ "LOCAL_KEY", talker_key },
            .{ "LOCAL_TEAM", talker_team },
        });
        return self;
    }

    fn stop(self: *CustomTalker) void {
        self.harness.stop();
        self.registry.deinit(self.alloc);
        self.alloc.free(self.base_url);
        self.alloc.free(self.home);
        self.tmp.cleanup();
        self.alloc.destroy(self);
    }

    fn providersJson(self: *const CustomTalker, base_url: []const u8) ![]u8 {
        const protocol_name = switch (self.protocol) {
            .chat => "openai-chat-completions",
            .responses => "openai-responses",
            .messages => "anthropic-messages",
        };
        return self.alloc.print(
            \\{{"local":{{"protocol":"{s}","base_url":"{s}","auth":{{"type":"bearer","env":"LOCAL_KEY"}},"headers":{{"x-team":{{"env":"LOCAL_TEAM"}}}},"fetch_models":{},"model_metadata":{{"main":{{"reasoning_efforts":{{"high":{{"x_level":"high"}},"low":{{"x_level":"low"}}}}}},"unranked":{{"reasoning_efforts":{{"fast":{{"x_level":"fast"}},"deep":{{"x_level":"deep"}}}}}}}}}}}}
        , .{ protocol_name, base_url, self.fetch });
    }

    /// Writes the profile's settings.json with `providers`, as a person does.
    fn writeSettings(self: *CustomTalker, providers: []const u8) !void {
        const path = try profile_paths.settingsPath(self.alloc, self.home);
        defer self.alloc.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.Io.Dir.path.dirname(path).?);
        const text = try self.alloc.print("{{\"providers\":{s}}}", .{providers});
        defer self.alloc.free(text);
        var file = try std.Io.Dir.createFileAbsolute(std.testing.io, path, .{ .truncate = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, text);
    }

    /// Writes the connection to settings.json at `base_url`, such as another
    /// one than fx launched with.
    fn rebind(self: *CustomTalker, base_url: []const u8) !void {
        const providers = try self.providersJson(base_url);
        defer self.alloc.free(providers);
        try self.writeSettings(providers);
    }

    fn credential() types.CredentialLease {
        return talker_route.signIn(.configured, talker_key, "");
    }

    /// Asks with the profile's `fast_talker` value `settings_json` and
    /// returns the report. The caller frees it with `Report.deinit`.
    fn ask(self: *CustomTalker, input: u64, settings_json: []const u8) !talker_module.Report {
        try self.harness.ask(input, settings_json, credential());
        return self.harness.report(input);
    }
};

/// The value of the level field a request body sends, or null.
fn sentLevel(alloc: Allocator, body: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const level = parsed.value.object.get("x_level") orelse return null;
    return try alloc.dupe(u8, level.string);
}

fn expectLevel(body: []const u8, want: ?[]const u8) !void {
    const level = try sentLevel(std.testing.allocator, body);
    defer if (level) |name| std.testing.allocator.free(name);
    try std.testing.expectEqualDeep(want, level);
}

fn expectNoModelList(requests: []const talker_route.Request) !void {
    for (requests) |request| try std.testing.expect(!std.mem.startsWith(u8, request.head, "GET "));
}

test "a custom connection's Fast Talker request keeps its endpoint, key, and headers on every protocol, at its lowest declared level, beside an unchanged main request" {
    const alloc = std.testing.allocator;
    inline for (comptime std.enums.values(talker_route.CustomProtocol)) |protocol| {
        errdefer std.debug.print("failed protocol: {t}\n", .{protocol});
        const answers = [_]talker_route.Reply{
            .{ .events = custom_replies.text(protocol, custom_replies.status_json) },
            .{ .events = custom_replies.text(protocol, "The database tests passed.") },
        };
        const custom = try CustomTalker.start(alloc, protocol, false, &answers);
        defer custom.stop();

        // The profile's other entries never apply to the connection.
        var report = try custom.ask(1, "{\"gateway\":{\"model\":\"openai/gpt-6-mini\",\"effort\":\"xhigh\"}}");
        defer report.deinit(alloc);
        try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.status, report.outcome.reply.intent);
        try std.testing.expectEqual(@as(?u64, 18), report.usage.output_tokens);
        var main = try custom.harness.startMain(CustomTalker.credential());
        const main_text = try main.finish(std.testing.io);
        defer alloc.free(main_text);
        try std.testing.expectEqualStrings("The database tests passed.", main_text);

        const requests = custom.harness.server.waitFor(2);
        const sent = requests[0];
        const path = comptime switch (protocol) {
            .chat => "/chat/completions",
            .responses => "/responses",
            .messages => "/messages",
        };
        try std.testing.expect(std.mem.startsWith(u8, sent.head, "POST /v1" ++ path ++ " "));
        try std.testing.expectEqualStrings("Bearer " ++ talker_key, sent.header("authorization").?);
        try std.testing.expectEqualStrings(talker_team, sent.header("x-team").?);
        try std.testing.expect(std.mem.find(u8, sent.body, "\"model\":\"main\"") != null);
        // High comes first in the settings; low is the lowest rank, sent at
        // once with no catalog, through its declared field.
        try expectLevel(sent.body, "low");
        try std.testing.expect(std.mem.find(u8, sent.body, "Did the connection test pass?") != null);
        try std.testing.expectEqual(@as(usize, 1), talker_route.count(sent.body, "\"name\":\"ask_user_question\""));
        try std.testing.expect(std.mem.find(u8, sent.body, "permission_decision") == null);
        try std.testing.expect(std.mem.find(u8, sent.body, "azure") == null);
        // The main request keeps its own model and effort.
        try std.testing.expect(std.mem.find(u8, requests[1].body, "\"model\":\"main\"") != null);
        try expectLevel(requests[1].body, "high");
        try expectNoModelList(requests);
        try custom.harness.expectNoGatewayRequest();
    }
}

test "on a custom connection an explicit fast sends its declared fields, and unranked levels or an undeclared one send none" {
    const alloc = std.testing.allocator;
    inline for (comptime std.enums.values(talker_route.CustomProtocol)) |protocol| {
        errdefer std.debug.print("failed protocol: {t}\n", .{protocol});
        const status: talker_route.Reply = .{ .events = custom_replies.text(protocol, custom_replies.status_json) };
        const custom = try CustomTalker.start(alloc, protocol, false, &.{ status, status, status, status });
        defer custom.stop();
        const Case = struct { settings: []const u8, model: []const u8, level: ?[]const u8 };
        const cases = [_]Case{
            .{ .settings = "{\"local\":{\"model\":\"unranked\",\"effort\":\"fast\"}}", .model = "unranked", .level = "fast" },
            .{ .settings = "{\"local\":{\"model\":\"unranked\"}}", .model = "unranked", .level = null },
            .{ .settings = "{\"local\":{\"model\":\"unranked\",\"effort\":\"low\"}}", .model = "unranked", .level = null },
            .{ .settings = "{\"local\":{\"effort\":\"auto\"}}", .model = "main", .level = null },
        };
        for (cases, 1..) |case, input| {
            errdefer std.debug.print("failed case: {s}\n", .{case.settings});
            var report = try custom.ask(input, case.settings);
            defer report.deinit(alloc);
            try std.testing.expect(report.outcome == .reply);
            const request = custom.harness.server.waitFor(input)[input - 1];
            var model_field: [64]u8 = undefined;
            try std.testing.expect(std.mem.find(u8, request.body, try std.mem.print(&model_field, "\"model\":\"{s}\"", .{case.model})) != null);
            try expectLevel(request.body, case.level);
        }
    }
}

test "a custom connection's Fast Talker never asks the server for its model list, with fetch_models off or on" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fetch| {
        const custom = try CustomTalker.start(alloc, .chat, fetch, &.{.{ .events = custom_replies.text(.chat, custom_replies.status_json) }});
        defer custom.stop();
        var report = try custom.ask(1, "{}");
        defer report.deinit(alloc);
        try std.testing.expect(report.outcome == .reply);
        try std.testing.expectEqual(@as(usize, 1), custom.harness.server.received().len);
        try expectNoModelList(custom.harness.server.received());
    }
}

test "a custom connection whose binding changed in settings.json, or was removed, sends no Fast Talker request and ends it as one failure" {
    const alloc = std.testing.allocator;
    const status: talker_route.Reply = .{ .events = custom_replies.text(.messages, custom_replies.status_json) };
    const custom = try CustomTalker.start(alloc, .messages, false, &.{ status, status });
    defer custom.stop();

    var sent = try custom.ask(1, "{}");
    defer sent.deinit(alloc);
    try std.testing.expect(sent.outcome == .reply);

    // Another base_url, then no connection at all: nothing goes out, and
    // live steering gets one failure, so one notice and one post.
    const moved = try alloc.print("{s}/moved", .{custom.base_url});
    defer alloc.free(moved);
    try custom.rebind(moved);
    var changed = try custom.ask(2, "{}");
    defer changed.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, changed.outcome);
    try std.testing.expect(changed.event(0).?.payload == .failed);
    try custom.writeSettings("{}");
    var removed = try custom.ask(3, "{}");
    defer removed.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, removed.outcome);
    try std.testing.expectEqual(@as(usize, 1), custom.harness.server.received().len);
    // A settings file caught mid-edit, which does not parse, proves no
    // binding either.
    try custom.writeSettings("{\"local\":");
    var unreadable = try custom.ask(6, "{}");
    defer unreadable.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, unreadable.outcome);
    try std.testing.expectEqual(@as(usize, 1), custom.harness.server.received().len);

    // Back to the binding fx launched with: the next steer goes out.
    try custom.rebind(custom.base_url);
    var restored = try custom.ask(4, "{}");
    defer restored.deinit(alloc);
    try std.testing.expect(restored.outcome == .reply);
    try std.testing.expectEqual(@as(usize, 2), custom.harness.server.waitFor(2).len);

    // A connection that names no binding has none to keep.
    custom.harness.route.provider_id.configured.binding = null;
    var unbound = try custom.ask(5, "{}");
    defer unbound.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, unbound.outcome);
    try std.testing.expectEqual(@as(usize, 2), custom.harness.server.received().len);
    try custom.harness.expectNoGatewayRequest();
}

test "a custom connection's Fast Talker reply: a refused model is one failure sent nowhere else, a question asks, and other text is malformed" {
    const alloc = std.testing.allocator;
    inline for (comptime std.enums.values(talker_route.CustomProtocol)) |protocol| {
        errdefer std.debug.print("failed protocol: {t}\n", .{protocol});
        const answers = [_]talker_route.Reply{
            .{ .refused = .{ .status = "404 Not Found", .body = "{\"error\":{\"message\":\"model 'small/chat' not found\",\"type\":\"not_found_error\"}}" } },
            .{ .events = custom_replies.call(protocol, "ask_user_question", talker_module.fixtures.question_args) },
            .{ .events = custom_replies.text(protocol, "Sure, I'll switch to Postgres.") },
        };
        const custom = try CustomTalker.start(alloc, protocol, false, &answers);
        defer custom.stop();

        var refused = try custom.ask(1, "{\"local\":{\"model\":\"small/chat\"}}");
        defer refused.deinit(alloc);
        try std.testing.expectEqual(talker_module.Outcome{ .failed = .unavailable }, refused.outcome);
        try std.testing.expectEqual(@as(usize, 1), custom.harness.server.received().len);

        var question = try custom.ask(2, "{}");
        defer question.deinit(alloc);
        try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.clarify, question.outcome.reply.intent);
        var malformed = try custom.ask(3, "{}");
        defer malformed.deinit(alloc);
        try std.testing.expectEqual(talker_module.Outcome{ .failed = .malformed }, malformed.outcome);
        try std.testing.expectEqual(@as(usize, 3), custom.harness.server.received().len);
        try custom.harness.expectNoGatewayRequest();
    }
}
