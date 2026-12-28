//! The Google model list. With a Gemini API key, fx reads the live list from
//! Google's `GET /v1beta/models`, keeps the models that can run a text chat
//! with tools, and falls back to the fixed table below when Google cannot be
//! reached in time or answers with something fx cannot read. The plan route
//! always uses the table. The table also gives the thinking levels and names
//! of the models fx knows.
const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const credentials = @import("../core/auth/credentials.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const json_decode = @import("../core/shared/json_decode.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const secret = @import("../core/auth/secret.zig");
const types = @import("../core/shared/types.zig");
const gateway_client = @import("client.zig");
const gemini_interactions_protocol = @import("gemini_interactions_protocol.zig");
const google_gemini = @import("google_gemini.zig");

const Allocator = std.mem.Allocator;
const ThinkingLevel = gemini_interactions_protocol.ThinkingLevel;

const helium_id = "gemini-helium";
const hydrogen_id = "gemini-4-hydrogen";
const neon_id = "gemini-4-neon";
const carbon_id = "gemini-4-carbon";
const flash_lite_id = "gemini-3.5-flash-lite";
const flash_lite_alias = "gemini-flash-lite-latest";

pub const title_model = flash_lite_id;
/// Helium is generally available, on the plan and the free tier, at
/// Hydrogen's price per token, and Google says it does better work with fewer
/// tokens. The Google route lists it first, then
/// `model_catalog.gemini_lineup`; AI Gateway keeps its own default and order.
pub const default_model = helium_id;
/// What fx names when an account cannot use its model, the first one the
/// account lists: Hydrogen also works on the free tier.
pub const fallback_models = [_][]const u8{ hydrogen_id, neon_id, carbon_id, flash_lite_id, flash_lite_alias, api_key_reviewer_model };

/// Puts `default_model` first and the rest of the lineup after it, so every
/// pick of a list's first model on the Google route gets the default.
fn leadWithDefault(entries: []model_catalog.ModelCatalogEntry) void {
    model_catalog.leadWithGeminiLineup(entries);
    for (entries, 0..) |entry, index| {
        if (!std.mem.eql(u8, entry.id, default_model)) continue;
        var at = index;
        while (at > 0) : (at -= 1) entries[at] = entries[at - 1];
        entries[0] = entry;
        return;
    }
}

/// The auto mode safety reviewer on each route. On the corpus in
/// `tests/evals/auto-permission-reliability.test.ts`, gemini-3.5-flash-lite
/// cleared 9 of 23 actions that must be held, and these two held all 23. The
/// plan route serves no gemini-3.8-flash, so it reviews with hydrogen.
pub const api_key_reviewer_model = "gemini-3.8-flash";
pub const plan_reviewer_model = hydrogen_id;

const language_model_type = "language";
const context_window_tokens: u32 = 1_048_576;
const max_output_tokens: u32 = 65_536;

const max_list_bytes: usize = 1024 * 1024;
const max_list_pages: usize = 4;
const max_listed_models: usize = 512;
const max_model_id_bytes: usize = durable_model.max_bytes;
const max_display_name_bytes: usize = 128;
/// A chat request waits for the first list of its session or `fx ask`, so a
/// slow list gives way to the fixed table well before the 30 s catalog
/// deadline. Google answers the list in about 0.3 s.
const list_deadline_ms: i64 = 5_000;
const listed_name_prefix = "models/";
const text_generation_method = "generateContent";

/// Listed models that answer `generateContent` but cannot run fx's text chat
/// with tools: speech, music, image, embedding, live audio, and agent models.
/// A listed id that contains one of these is left out.
const non_chat_markers = [_][]const u8{
    "-tts",
    "-image",
    "nano-banana",
    "lyria",
    "transcribe",
    "embedding",
    "-live",
    "native-audio",
    "computer-use",
    "robotics",
    "deep-research",
    "antigravity",
    "genie",
};

const Model = struct {
    id: []const u8,
    alias: ?[]const u8 = null,
    name: []const u8,
    /// The thinking levels Google documents for the model. fx keeps no
    /// default level: a request on `auto` names none, and Google picks.
    levels: []const ThinkingLevel,
};

/// `catalogEntries` and the live list put `default_model` first, then
/// `model_catalog.gemini_lineup`, whatever this order.
const models = [_]Model{
    .{
        .id = neon_id,
        .name = "Gemini 4 Neon",
        .levels = &.{ .low, .medium, .high, .xhigh },
    },
    .{
        .id = carbon_id,
        .name = "Gemini 4 Carbon",
        .levels = &.{ .low, .medium, .high },
    },
    .{
        .id = helium_id,
        .name = "Gemini Helium",
        .levels = &.{ .minimal, .low, .medium, .high, .xhigh },
    },
    .{
        .id = hydrogen_id,
        .name = "Gemini 4 Hydrogen",
        .levels = &.{ .low, .medium, .high, .xhigh },
    },
    .{
        .id = flash_lite_id,
        .alias = flash_lite_alias,
        .name = "Gemini 3.5 Flash-Lite",
        .levels = &.{ .minimal, .low, .medium, .high },
    },
};

pub const model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchCatalogForProvider,
    .provider_id = .google,
    .shows_display_names = true,
};

/// The fixed table only, for hosts such as libfx that own the network and
/// hold no Google credential. It keeps the live fetch out of their binaries.
pub const fixed_model_catalog_provider = model_catalog.Provider{
    .fetch_fn = fetchFixedCatalog,
    .provider_id = .google,
    .shows_display_names = true,
};

fn fetchFixedCatalog(
    _: ?*anyopaque,
    alloc: Allocator,
    _: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    return .{ .catalog = try catalogEntries(alloc) };
}

pub const cli_model_catalog_provider = gateway_provider.CliModelCatalogProvider{
    .fetch_fn = fetchCliModelCatalog,
};

/// Maps fx's effort to the thinking level sent to `model_id`. `auto` gives
/// null: the request names no level and Google uses the model's own default.
/// A named effort maps to the level of the same name, and gives null when the
/// model does not list that level.
pub fn thinkingLevel(model_id: []const u8, effort: types.ReasoningEffort) ?ThinkingLevel {
    const model = findModel(model_id) orelse return null;
    const level = switch (effort) {
        .auto => return null,
        .named => std.meta.stringToEnum(ThinkingLevel, effort.label()) orelse return null,
    };
    if (std.mem.findScalar(ThinkingLevel, model.levels, level) == null) return null;
    return level;
}

/// Each table model's levels as efforts, in the table's order.
const model_efforts = blk: {
    var all: [models.len][]const types.ReasoningEffort = undefined;
    for (models, &all) |model, *efforts| {
        var named: [model.levels.len]types.ReasoningEffort = undefined;
        for (model.levels, &named) |level, *effort| effort.* = types.ReasoningEffort.literal(@tagName(level));
        const fixed = named;
        efforts.* = &fixed;
    }
    break :blk all;
};

/// The only levels the Google route sends for `model_id`, as efforts: its
/// table levels, or none for a model outside the table, since
/// `thinkingLevel` refuses every named level there. No catalog changes them.
pub fn fixedEfforts(model_id: []const u8) []const types.ReasoningEffort {
    return model_efforts[modelIndex(model_id) orelse return &.{}];
}

/// What fx knows of a table model that the account's live list leaves out. The
/// request then goes to Google, whose answer says that the account cannot use
/// the model, instead of failing first on its level. Only the levels are here:
/// the first request still loads the list, and no image goes to a model the list
/// has not confirmed (ImageRoute.tla L5).
pub fn unlistedCapabilities(model_id: []const u8) model_capabilities.Capabilities {
    if (findModel(model_id) == null) return .{};
    return .{
        .supports_reasoning = true,
        .reasoning_efforts = .fromSlice(fixedEfforts(model_id)),
    };
}

test "a table model the live list leaves out keeps its levels, and stays unlisted" {
    const helium = unlistedCapabilities(helium_id);
    try std.testing.expectEqual(@as(usize, 5), helium.reasoning_efforts.len);
    try std.testing.expect(helium.image_input_support == .unknown);
    try std.testing.expect(!helium.catalog_listed and helium.context_window == null);
    try std.testing.expectEqual(@as(usize, 0), unlistedCapabilities("gemini-3.8-flash").reasoning_efforts.len);
}

fn findModel(model_id: []const u8) ?Model {
    return models[modelIndex(model_id) orelse return null];
}

fn modelIndex(model_id: []const u8) ?usize {
    for (models, 0..) |model, index| {
        if (std.mem.eql(u8, model.id, model_id)) return index;
        if (model.alias) |alias| {
            if (std.mem.eql(u8, alias, model_id)) return index;
        }
    }
    return null;
}

pub fn planSupports(model_id: []const u8) bool {
    return findModel(model_id) != null;
}

fn fetchCatalogForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    input: model_catalog.FetchInput,
) Allocator.Error!model_catalog.ProviderResult {
    const loaded = try loadCatalog(alloc, input);
    return loaded.result;
}

const CatalogLoad = struct {
    result: model_catalog.ProviderResult,
    built_in: bool = false,
    fallback_failure: ?model_catalog.Failure = null,
};

fn loadCatalog(alloc: Allocator, input: model_catalog.FetchInput) Allocator.Error!CatalogLoad {
    const auth = listAuth(input.access) orelse return .{
        .result = .{ .catalog = try catalogEntries(alloc) },
        .built_in = true,
    };
    var fallback_cancel = std.atomic.Value(bool).init(false);
    const cancel_flag = input.cancel_flag orelse &fallback_cancel;
    const result: model_catalog.ProviderResult = fetchLiveCatalog(alloc, auth, cancel_flag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Cancelled => return .{ .result = .{ .failure = .{ .category = .cancellation } } },
        else => failed: {
            debug_trace.logf("catalog", "google_model_list_fallback reason={t}", .{err});
            break :failed .{ .failure = .{ .category = switch (err) {
                error.GoogleModelListEmpty, error.GoogleModelListMalformed, error.GoogleModelListTooLarge, error.GoogleModelListTooManyPages => .malformed_response,
                else => .transport,
            } } };
        },
    };
    return switch (result) {
        .catalog => .{ .result = result },
        .failure => |failure| .{
            .result = .{ .catalog = try catalogEntries(alloc) },
            .built_in = true,
            .fallback_failure = failure,
        },
    };
}

fn fetchCliModelCatalog(
    _: ?*anyopaque,
    alloc: Allocator,
    input: gateway_provider.CliModelCatalogInput,
) gateway_provider.CliModelCatalogResult {
    const access = model_catalog.AccessMetadata.init(input.access);
    const loaded = loadCatalog(alloc, .{
        .access = input.access,
        .endpoint = input.endpoint,
        .cancel_flag = input.cancel_flag,
    }) catch return resourceExhausted(access);
    var entries = switch (loaded.result) {
        .catalog => |entries| entries,
        .failure => |failure| return .{ .failure = .{
            .access = access,
            .anonymous_fallback_used = false,
            .failure = failure,
        } },
    };
    const ids = model_catalog.projectModelIds(alloc, entries.items) catch {
        model_catalog.freeModelCatalog(alloc, &entries);
        return resourceExhausted(access);
    };
    return .{ .loaded = .{
        .ids = ids,
        .entries = entries,
        .provenance = .{ .access = access, .fallback_failure = loaded.fallback_failure },
        .built_in = loaded.built_in,
    } };
}

fn resourceExhausted(access: model_catalog.AccessMetadata) gateway_provider.CliModelCatalogResult {
    return .{ .failure = .{
        .access = access,
        .anonymous_fallback_used = false,
        .failure = .{ .category = .resource_exhausted },
    } };
}

const ListAuth = struct {
    api_key: []const u8,
};

/// Only a Gemini API key reads the live list. Google refuses the list to a
/// plan sign-in (403 PERMISSION_DENIED), and the plan route
/// (`interactions:createPerUserQuota`) serves only the models in the table,
/// refusing every other listed text model with 400 "model unavailable on
/// this route" (checked Nov 2026), so the plan route uses the table and sends
/// no list request.
fn listAuth(access: credentials.CatalogAccess) ?ListAuth {
    const authenticated = switch (access) {
        .authenticated => |value| value,
        .public_only, .host_managed => return null,
    };
    if (authenticated.source != .gemini_api_key) return null;
    if (!google_gemini.validApiKey(authenticated.credential)) return null;
    return .{ .api_key = authenticated.credential };
}

/// Reads every page of the live list. Caller owns the returned entries.
fn fetchLiveCatalog(
    alloc: Allocator,
    auth: ListAuth,
    cancel_flag: *std.atomic.Value(bool),
) !model_catalog.ProviderResult {
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(list_deadline_ms),
    });
    // A page can quote the key the request sent, and its parse copies every
    // string into the arena, so the arena's blocks go back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var arena_state = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var listed: std.ArrayList(ListedModel) = .empty;
    var page_token: ?[]const u8 = null;
    for (0..max_list_pages) |_| {
        const url = try google_gemini.modelsUrl(alloc, page_token);
        defer alloc.free(url);
        var response = try fetchPage(alloc, url, auth, cancel_flag, deadline);
        defer response.deinit(alloc);
        if (response.status != .ok) {
            var status_buf: [max_refusal_status_bytes]u8 = undefined;
            debug_trace.logf("catalog", "google_model_list_status status={d} google_status={s}", .{
                @backingInt(response.status),
                refusalStatus(alloc, response.body, &status_buf),
            });
            return .{ .failure = model_catalog.failureForHttpStatus(response.status) };
        }
        const page = try parsePage(arena, response.body);
        if (listed.items.len + page.models.len > max_listed_models) return error.GoogleModelListTooLarge;
        try listed.appendSlice(arena, page.models);
        page_token = page.nextPageToken;
        if (page_token == null or page_token.?.len == 0) return .{ .catalog = try catalogFromListed(alloc, listed.items) };
    }
    return error.GoogleModelListTooManyPages;
}

const ListedModel = struct {
    name: []const u8,
    displayName: ?[]const u8 = null,
    inputTokenLimit: ?u64 = null,
    outputTokenLimit: ?u64 = null,
    supportedGenerationMethods: []const []const u8 = &.{},
    thinking: ?bool = null,
};

const ListPage = struct {
    models: []const ListedModel = &.{},
    nextPageToken: ?[]const u8 = null,
};

const max_refusal_status_bytes: usize = 64;

/// Google's error status, such as `PERMISSION_DENIED`, from a refusal body;
/// "unknown" when the body has none fx can trace. Only an upper-case enum
/// name passes, so no text from the body reaches the trace. Returns a slice
/// of `out` or static text.
fn refusalStatus(alloc: Allocator, body: []const u8, out: *[max_refusal_status_bytes]u8) []const u8 {
    // The body can quote the key, and the parse decodes escaped field names
    // and the status into its arena, so the arena goes back wiped.
    var wiping: secret.Wiping = .init(alloc);
    var arena_state = std.heap.ArenaAllocator.init(wiping.allocator());
    defer arena_state.deinit();
    const Refusal = struct { @"error": struct { status: []const u8 = "" } };
    const parsed = json_decode.parseFromSliceLeaky(Refusal, arena_state.allocator(), body, .{ .ignore_unknown_fields = true }) catch return "unknown";
    const status = parsed.@"error".status;
    if (status.len == 0 or status.len > max_refusal_status_bytes) return "unknown";
    for (status) |byte| {
        if (!std.ascii.isUpper(byte) and byte != '_') return "unknown";
    }
    @memcpy(out[0..status.len], status);
    return out[0..status.len];
}

/// Every string in the page is a copy in `arena`.
fn parsePage(arena: Allocator, body: []const u8) !ListPage {
    return json_decode.parseFromSliceLeaky(ListPage, arena, body, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.GoogleModelListMalformed,
    };
}

/// The catalog of the listed models that run a text chat: the Gemini lineup
/// first, then the rest in Google's order. Fails when none does, so the
/// caller falls back to the fixed table. Caller owns the returned entries.
fn catalogFromListed(
    alloc: Allocator,
    listed: []const ListedModel,
) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    for (listed) |model| {
        const id = listedId(model.name) orelse continue;
        if (!runsTextChat(model, id) or retiredForNewProjects(id)) continue;
        if (containsId(entries.items, id)) continue;
        const entry = if (findModel(id)) |known|
            try knownEntry(alloc, known, id, model)
        else
            try listedEntry(alloc, id, model);
        errdefer model_catalog.freeModelCatalogEntry(alloc, entry);
        try entries.append(alloc, entry);
    }
    if (entries.items.len == 0) return error.GoogleModelListEmpty;
    leadWithDefault(entries.items);
    return entries;
}

/// The model id from a listed `models/<id>` name, or null when it is not a
/// plain id fx can send back.
fn listedId(name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, name, listed_name_prefix)) return null;
    const id = name[listed_name_prefix.len..];
    if (id.len == 0 or id.len > max_model_id_bytes) return null;
    for (id) |byte| {
        const allowed = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '.' or byte == '_';
        if (!allowed) return null;
    }
    return id;
}

fn runsTextChat(model: ListedModel, id: []const u8) bool {
    var generates = false;
    for (model.supportedGenerationMethods) |method| {
        if (std.mem.eql(u8, method, text_generation_method)) generates = true;
    }
    return generates and !isNonChat(id);
}

/// Whether `id` names a model that cannot run fx's text chat with tools.
pub fn isNonChat(id: []const u8) bool {
    for (non_chat_markers) |marker| {
        if (std.mem.find(u8, id, marker) != null) return true;
    }
    return false;
}

/// Listed, but refused with 404 "no longer available to new users"
/// (checked Nov 2026).
const retired_prefix = "gemini-2.5-";

fn retiredForNewProjects(id: []const u8) bool {
    return std.mem.startsWith(u8, id, retired_prefix);
}

fn containsId(entries: []const model_catalog.ModelCatalogEntry, id: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return true;
    }
    return false;
}

/// A model fx knows keeps its table name and levels; an alias such as
/// `gemini-flash-lite-latest` keeps Google's name.
fn knownEntry(alloc: Allocator, known: Model, id: []const u8, listed: ListedModel) Allocator.Error!model_catalog.ModelCatalogEntry {
    const name = if (std.mem.eql(u8, known.id, id)) known.name else displayName(listed) orelse known.name;
    return catalogEntry(alloc, .{
        .id = id,
        .alternate_id = if (std.mem.eql(u8, known.id, id)) known.alias else known.id,
        .name = name,
        .levels = known.levels,
        .has_reasoning = true,
        .has_vision = true,
        .context_window = context_window_tokens,
        .max_tokens = max_output_tokens,
    });
}

/// A model only the live list names gets safe defaults: no named thinking
/// levels, so fx sends none and Google uses the model's own, and no vision,
/// so fx never sends it an image it may refuse.
fn listedEntry(alloc: Allocator, id: []const u8, listed: ListedModel) Allocator.Error!model_catalog.ModelCatalogEntry {
    return catalogEntry(alloc, .{
        .id = id,
        .name = displayName(listed) orelse id,
        .levels = &.{},
        .has_reasoning = listed.thinking orelse false,
        .has_vision = false,
        .context_window = tokenLimit(listed.inputTokenLimit, context_window_tokens),
        .max_tokens = tokenLimit(listed.outputTokenLimit, max_output_tokens),
    });
}

/// Google's display name when it is short printable ASCII, so it is safe to
/// draw; otherwise null.
fn displayName(listed: ListedModel) ?[]const u8 {
    const name = std.mem.trim(u8, listed.displayName orelse return null, " ");
    if (name.len == 0 or name.len > max_display_name_bytes) return null;
    for (name) |byte| {
        if (byte < 0x20 or byte > 0x7e) return null;
    }
    return name;
}

fn tokenLimit(listed: ?u64, fallback: u32) u32 {
    const value = listed orelse return fallback;
    if (value == 0) return fallback;
    return std.math.cast(u32, value) orelse std.math.maxInt(u32);
}

fn catalogEntries(alloc: Allocator) Allocator.Error!std.ArrayList(model_catalog.ModelCatalogEntry) {
    var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
    errdefer model_catalog.freeModelCatalog(alloc, &entries);
    try entries.ensureTotalCapacity(alloc, models.len);
    for (models) |model| {
        const entry = try catalogEntry(alloc, .{
            .id = model.id,
            .alternate_id = model.alias,
            .name = model.name,
            .levels = model.levels,
            .has_reasoning = true,
            .has_vision = true,
            .context_window = context_window_tokens,
            .max_tokens = max_output_tokens,
        });
        entries.appendAssumeCapacity(entry);
    }
    leadWithDefault(entries.items);
    return entries;
}

const EntrySpec = struct {
    id: []const u8,
    alternate_id: ?[]const u8 = null,
    name: []const u8,
    levels: []const ThinkingLevel,
    has_reasoning: bool,
    has_vision: bool,
    context_window: u32,
    max_tokens: u32,
};

fn catalogEntry(alloc: Allocator, spec: EntrySpec) Allocator.Error!model_catalog.ModelCatalogEntry {
    const id = try alloc.dupe(u8, spec.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, spec.name);
    errdefer alloc.free(name);
    const model_type = try alloc.dupe(u8, language_model_type);
    errdefer alloc.free(model_type);
    var efforts = try effortList(alloc, spec.levels);
    errdefer efforts.deinit(alloc);
    return .{
        .id = id,
        .alternate_id = spec.alternate_id,
        .name = name,
        .model_type = model_type,
        .has_tool_use = true,
        .has_reasoning = spec.has_reasoning,
        .reasoning_efforts = efforts,
        .has_vision = spec.has_vision,
        .context_window = spec.context_window,
        .max_tokens = spec.max_tokens,
    };
}

fn effortList(alloc: Allocator, levels: []const ThinkingLevel) Allocator.Error!std.ArrayList(types.ReasoningEffort) {
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(alloc);
    try efforts.ensureTotalCapacity(alloc, levels.len);
    for (levels) |level| {
        efforts.appendAssumeCapacity(types.ReasoningEffort.parse(@tagName(level)) orelse unreachable);
    }
    return efforts;
}

/// A refusal of the list request can quote `x-goog-api-key`, so the body and
/// its read buffer go back wiped.
const PageResponse = struct {
    status: std.http.Status,
    body: []u8,

    pub fn deinit(self: *PageResponse, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        self.* = undefined;
    }
};

const PageFetch = struct {
    alloc: Allocator,
    url: []const u8,
    auth: ListAuth,

    pub fn run(self: *@This()) !PageResponse {
        const headers: std.http.Client.Request.Headers = .{
            .user_agent = .{ .override = gateway_client.user_agent },
            .accept_encoding = .omit,
        };
        const extra_headers = [_]std.http.Header{
            .{ .name = "accept", .value = "application/json" },
            .{ .name = "x-goog-api-key", .value = self.auth.api_key },
        };
        const body_buffer = try self.alloc.alloc(u8, max_list_bytes + 1);
        defer secret.zeroAndFree(self.alloc, body_buffer);
        var response_writer = std.Io.Writer.fixed(body_buffer);
        const result = gateway_client.fetchWholeBodyOnOpenJob(.{
            .location = .{ .url = self.url },
            .method = .GET,
            .headers = headers,
            .extra_headers = &extra_headers,
            .response_writer = &response_writer,
            .redirect_behavior = .unhandled,
        }) catch |err| switch (err) {
            error.WriteFailed => return error.GoogleModelListTooLarge,
            else => return err,
        };
        const body = response_writer.buffered();
        if (body.len > max_list_bytes) return error.GoogleModelListTooLarge;
        return .{ .status = result.status, .body = try self.alloc.dupe(u8, body) };
    }
};

fn fetchPage(
    alloc: Allocator,
    url: []const u8,
    auth: ListAuth,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !PageResponse {
    var operation = PageFetch{ .alloc = alloc, .url = url, .auth = auth };
    return gateway_client.runBoundedHttpOperation(PageResponse, alloc, cancel_flag, deadline, &operation);
}

// Tests.

test "cli catalog lists Helium, Neon, Carbon, Hydrogen, then Flash-Lite" {
    const alloc = std.testing.allocator;
    const result = cli_model_catalog_provider.fetch(alloc, .{ .endpoint = "" });
    var loaded = switch (result) {
        .loaded => |value| value,
        .failure => return error.CatalogFailed,
    };
    defer collections.freeStringList(alloc, &loaded.ids);
    defer model_catalog.freeModelCatalog(alloc, &loaded.entries);
    const expected = fixed_table_ids;
    try std.testing.expectEqual(expected.len, loaded.ids.items.len);
    for (expected, loaded.ids.items) |want, got| {
        try std.testing.expectEqualStrings(want, got);
    }
}

test "each catalog model lists its thinking levels" {
    const alloc = std.testing.allocator;
    const result = cli_model_catalog_provider.fetch(alloc, .{ .endpoint = "" });
    var loaded = switch (result) {
        .loaded => |value| value,
        .failure => return error.CatalogFailed,
    };
    defer collections.freeStringList(alloc, &loaded.ids);
    defer model_catalog.freeModelCatalog(alloc, &loaded.entries);
    const expected_levels = [_][]const []const u8{
        &.{ "minimal", "low", "medium", "high", "xhigh" },
        &.{ "low", "medium", "high", "xhigh" },
        &.{ "low", "medium", "high" },
        &.{ "low", "medium", "high", "xhigh" },
        &.{ "minimal", "low", "medium", "high" },
    };
    try std.testing.expectEqual(expected_levels.len, loaded.entries.items.len);
    for (expected_levels, loaded.entries.items) |want_levels, entry| {
        try std.testing.expectEqual(want_levels.len, entry.reasoning_efforts.items.len);
        for (want_levels, entry.reasoning_efforts.items) |want, effort| {
            try std.testing.expectEqualStrings(want, effort.label());
        }
    }
}

test "auto names no thinking level on any model, so Google uses the model's own default" {
    const auto: types.ReasoningEffort = .auto;
    for ([_][]const u8{ neon_id, carbon_id, helium_id, hydrogen_id, flash_lite_id, flash_lite_alias }) |id| {
        try std.testing.expectEqual(@as(?ThinkingLevel, null), thinkingLevel(id, auto));
    }
}

test "fixedEfforts names exactly the levels thinkingLevel sends, and the catalog lists the same" {
    var catalog = try catalogEntries(std.testing.allocator);
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    for ([_][]const u8{ neon_id, carbon_id, helium_id, hydrogen_id, flash_lite_id, flash_lite_alias, "gemini-3.8-flash", "gemini-unknown" }) |id| {
        errdefer std.debug.print("failed case: {s}\n", .{id});
        const fixed = fixedEfforts(id);
        for (std.meta.tags(ThinkingLevel)) |level| {
            const effort = types.ReasoningEffort.parse(@tagName(level)).?;
            var listed = false;
            for (fixed) |named| listed = listed or std.mem.eql(u8, named.label(), effort.label());
            try std.testing.expectEqual(thinkingLevel(id, effort) != null, listed);
        }
        if (model_catalog.findEntry(catalog.items, id)) |entry| {
            try std.testing.expectEqual(entry.reasoning_efforts.items.len, fixed.len);
            for (entry.reasoning_efforts.items, fixed) |listed, named| try std.testing.expectEqualStrings(listed.label(), named.label());
        }
    }
    try std.testing.expectEqualStrings("low", fixedEfforts(hydrogen_id)[0].label());
    try std.testing.expectEqualStrings("minimal", fixedEfforts(flash_lite_alias)[0].label());
    try std.testing.expectEqual(@as(usize, 0), fixedEfforts("gemini-3.8-flash").len);
}

test "thinkingLevel refuses minimal on gemini-4-hydrogen" {
    const minimal = types.ReasoningEffort.literal("minimal");
    try std.testing.expect(thinkingLevel(hydrogen_id, minimal) == null);
}

test "thinkingLevel refuses xhigh on gemini-4-carbon" {
    const xhigh = types.ReasoningEffort.literal("xhigh");
    try std.testing.expect(thinkingLevel(carbon_id, xhigh) == null);
}

test "thinkingLevel refuses xhigh on gemini-3.5-flash-lite" {
    const xhigh = types.ReasoningEffort.literal("xhigh");
    try std.testing.expect(thinkingLevel(flash_lite_id, xhigh) == null);
}

test "gemini-flash-lite-latest maps like gemini-3.5-flash-lite" {
    const minimal = types.ReasoningEffort.literal("minimal");
    const auto: types.ReasoningEffort = .auto;
    try std.testing.expectEqual(@as(?ThinkingLevel, .minimal), thinkingLevel(flash_lite_alias, minimal));
    try std.testing.expectEqual(@as(?ThinkingLevel, null), thinkingLevel(flash_lite_alias, auto));
}

test "Google catalog providers resolve the flash-lite alias without duplicating catalog entries" {
    const alloc = std.testing.allocator;
    for ([_]model_catalog.Provider{ model_catalog_provider, fixed_model_catalog_provider }) |provider| {
        const result = try provider.fetch(alloc, .{ .endpoint = "" });
        var catalog = switch (result) {
            .catalog => |entries| entries,
            .failure => return error.CatalogFailed,
        };
        defer model_catalog.freeModelCatalog(alloc, &catalog);
        try expectIds(catalog.items, &fixed_table_ids);
        try std.testing.expectEqualStrings(
            flash_lite_id,
            model_catalog.findEntry(catalog.items, flash_lite_alias).?.id,
        );
        try std.testing.expect(model_catalog.findEntry(catalog.items, "gemini-not-a-model") == null);
    }
}

test "thinkingLevel gives no level for an id outside the list" {
    const auto: types.ReasoningEffort = .auto;
    try std.testing.expect(thinkingLevel("gemini-unknown", auto) == null);
}

test "model catalog fetch returns the fixed list without a transport" {
    const alloc = std.testing.allocator;
    const result = try model_catalog_provider.fetch(alloc, .{ .endpoint = "" });
    var catalog = switch (result) {
        .catalog => |entries| entries,
        .failure => return error.CatalogFailed,
    };
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    try std.testing.expectEqual(models.len, catalog.items.len);
    try std.testing.expectEqualStrings(helium_id, catalog.items[0].id);
    try std.testing.expectEqualStrings(neon_id, catalog.items[1].id);
}

test "the Google route's default model is Helium, and AI Gateway's lineup still leads with Neon" {
    try std.testing.expectEqualStrings("gemini-helium", default_model);
    try std.testing.expectEqualStrings(neon_id, model_catalog.gemini_lineup[0]);
    try std.testing.expectEqualStrings(carbon_id, model_catalog.gemini_lineup[1]);
    try std.testing.expectEqualStrings(helium_id, model_catalog.gemini_lineup[2]);
    try std.testing.expectEqualStrings(hydrogen_id, model_catalog.gemini_lineup[3]);
}

const testing_listener = @import("../core/shared/testing_listener.zig");
const raw_answer_testing = @import("raw_answer_testing.zig");

/// A trimmed copy of a real `GET /v1beta/models` answer: text chat models,
/// one alias, a model retired for new projects, and models fx leaves out
/// (speech, image, music, embedding, live).
const live_list_fixture =
    \\{"models":[
    \\{"name":"models/gemini-4-hydrogen","displayName":"Gemini 4 Hydrogen","inputTokenLimit":1048576,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent","countTokens","batchGenerateContent"],"thinking":true},
    \\{"name":"models/gemini-3.8-flash","displayName":"Gemini 3.8 Flash","inputTokenLimit":1048576,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent","countTokens","createCachedContent","batchGenerateContent"],"thinking":true},
    \\{"name":"models/gemini-flash-lite-latest","displayName":"Gemini Flash-Lite Latest","inputTokenLimit":1048576,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent"],"thinking":true},
    \\{"name":"models/gemini-2.5-flash","displayName":"Gemini 2.5 Flash","supportedGenerationMethods":["generateContent"],"thinking":true},
    \\{"name":"models/gemma-4-31b-it","displayName":"Gemma 4 31B IT","inputTokenLimit":262144,"outputTokenLimit":32768,"supportedGenerationMethods":["generateContent","countTokens"],"thinking":true},
    \\{"name":"models/gemini-3.8-flash-tts","displayName":"Gemini 3.8 Flash TTS","inputTokenLimit":8192,"outputTokenLimit":16384,"supportedGenerationMethods":["generateContent","countTokens"]},
    \\{"name":"models/gemini-3.1-flash-image","displayName":"Nano Banana 2","supportedGenerationMethods":["generateContent"],"thinking":true},
    \\{"name":"models/lyria-3.5","displayName":"Lyria 3.5","supportedGenerationMethods":["generateContent"]},
    \\{"name":"models/gemini-embedding-2","displayName":"Gemini Embedding 2","supportedGenerationMethods":["embedContent"]},
    \\{"name":"models/gemini-3.8-live","displayName":"Gemini 3.8 Live","supportedGenerationMethods":["bidiGenerateContent"]},
    \\{"name":"models/aqa","displayName":"Model that performs Attributed Question Answering.","supportedGenerationMethods":["generateAnswer"]}
    \\]}
;

/// The fixed table as every list shows it.
const fixed_table_ids = [_][]const u8{ helium_id, neon_id, carbon_id, hydrogen_id, flash_lite_id };

fn expectIds(entries: []const model_catalog.ModelCatalogEntry, want: []const []const u8) !void {
    try std.testing.expectEqual(want.len, entries.len);
    for (want, entries) |id, entry| try std.testing.expectEqualStrings(id, entry.id);
}

fn findEntry(entries: []const model_catalog.ModelCatalogEntry, id: []const u8) !model_catalog.ModelCatalogEntry {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry;
    }
    return error.TestModelMissing;
}

fn catalogFromBody(alloc: Allocator, body: []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const page = try parsePage(arena_state.allocator(), body);
    return catalogFromListed(alloc, page.models);
}

test "the live list keeps text chat models and leaves out the rest" {
    const alloc = std.testing.allocator;
    var catalog = try catalogFromBody(alloc, live_list_fixture);
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    try expectIds(catalog.items, &.{ hydrogen_id, "gemini-3.8-flash", flash_lite_alias, "gemma-4-31b-it" });
}

test "the live list leads with Helium, Neon, Carbon, Hydrogen and keeps the rest in Google's order" {
    const alloc = std.testing.allocator;
    var catalog = try catalogFromBody(alloc,
        \\{"models":[
        \\{"name":"models/gemini-4-hydrogen","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemini-4-carbon","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemma-4-31b-it","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemini-helium","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemini-4-neon","supportedGenerationMethods":["generateContent"]}
        \\]}
    );
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    try expectIds(catalog.items, &.{ helium_id, neon_id, carbon_id, hydrogen_id, "gemini-3.8-flash", "gemma-4-31b-it" });
}

test "a refused list traces only Google's upper-case error status" {
    const alloc = std.testing.allocator;
    var out: [max_refusal_status_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("PERMISSION_DENIED", refusalStatus(alloc,
        \\{"error":{"code":403,"message":"Request had insufficient authentication scopes.","status":"PERMISSION_DENIED"}}
    , &out));
    try std.testing.expectEqualStrings("unknown", refusalStatus(alloc, "{\"error\":{\"status\":\"secret ya29.x\"}}", &out));
    try std.testing.expectEqualStrings("unknown", refusalStatus(alloc, "not json", &out));
}

test "a model fx knows keeps its table name and thinking levels" {
    const alloc = std.testing.allocator;
    var catalog = try catalogFromBody(alloc, live_list_fixture);
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    const hydrogen = try findEntry(catalog.items, hydrogen_id);
    try std.testing.expectEqualStrings("Gemini 4 Hydrogen", hydrogen.name.?);
    try std.testing.expectEqual(@as(usize, 4), hydrogen.reasoning_efforts.items.len);
    try std.testing.expect(hydrogen.has_vision);
    const alias = try findEntry(catalog.items, flash_lite_alias);
    try std.testing.expectEqualStrings("Gemini Flash-Lite Latest", alias.name.?);
    try std.testing.expectEqualStrings("minimal", alias.reasoning_efforts.items[0].label());
}

test "a model only the live list names gets safe defaults" {
    const alloc = std.testing.allocator;
    var catalog = try catalogFromBody(alloc, live_list_fixture);
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    const flash = try findEntry(catalog.items, "gemini-3.8-flash");
    try std.testing.expectEqualStrings("Gemini 3.8 Flash", flash.name.?);
    try std.testing.expectEqual(@as(usize, 0), flash.reasoning_efforts.items.len);
    try std.testing.expect(flash.has_reasoning);
    try std.testing.expect(flash.has_tool_use);
    try std.testing.expect(!flash.has_vision);
    try std.testing.expectEqual(@as(u32, 1_048_576), flash.context_window);
    try std.testing.expectEqual(@as(u32, 65_536), flash.max_tokens);
    const gemma = try findEntry(catalog.items, "gemma-4-31b-it");
    try std.testing.expectEqual(@as(u32, 262_144), gemma.context_window);
}

test "a listed name fx cannot send back or draw is refused or replaced" {
    const alloc = std.testing.allocator;
    var catalog = try catalogFromBody(alloc,
        \\{"models":[
        \\{"name":"gemini-no-prefix","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/Gemini Upper","supportedGenerationMethods":["generateContent"]},
        \\{"name":"models/gemini-test-model","displayName":"bad\u001b[31m","supportedGenerationMethods":["generateContent"],"inputTokenLimit":99999999999},
        \\{"name":"models/gemini-test-model","displayName":"Second copy","supportedGenerationMethods":["generateContent"]}
        \\]}
    );
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    try expectIds(catalog.items, &.{"gemini-test-model"});
    try std.testing.expectEqualStrings("gemini-test-model", catalog.items[0].name.?);
    try std.testing.expectEqual(std.math.maxInt(u32), catalog.items[0].context_window);
}

fn listedIdBody(alloc: Allocator, id_len: usize) ![]u8 {
    const id = try alloc.alloc(u8, id_len);
    defer alloc.free(id);
    @memset(id, 'a');
    return alloc.print(
        "{{\"models\":[{{\"name\":\"models/{s}\",\"supportedGenerationMethods\":[\"generateContent\"]}}]}}",
        .{id},
    );
}

test "gemini model list keeps a model id of 300 and 1024 bytes" {
    const alloc = std.testing.allocator;
    inline for (.{ 300, 1024 }) |len| {
        const body = try listedIdBody(alloc, len);
        defer alloc.free(body);
        var catalog = try catalogFromBody(alloc, body);
        defer model_catalog.freeModelCatalog(alloc, &catalog);
        try std.testing.expectEqual(@as(usize, len), catalog.items[0].id.len);
    }
}

test "gemini model list drops a model id of 1025 bytes" {
    const alloc = std.testing.allocator;
    const body = try listedIdBody(alloc, 1025);
    defer alloc.free(body);
    try std.testing.expectError(error.GoogleModelListEmpty, catalogFromBody(alloc, body));
}

test "a live list with no text chat model is refused" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.GoogleModelListEmpty, catalogFromBody(alloc,
        \\{"models":[{"name":"models/gemini-embedding-2","supportedGenerationMethods":["embedContent"]}]}
    ));
    try std.testing.expectError(error.GoogleModelListMalformed, catalogFromBody(alloc, "{\"models\":7}"));
}

/// The most bytes of an input that `fuzzLiveList` reads. A saved input past it
/// reads as empty.
const google_model_list_buffer_bytes = 4096;

fn fuzzLiveList(_: void, smith: *std.testing.Smith) !void {
    var body_buf: [google_model_list_buffer_bytes]u8 = undefined;
    const body = body_buf[0..smith.slice(&body_buf)];
    {
        var out: [max_refusal_status_bytes]u8 = undefined;
        const status = refusalStatus(std.testing.allocator, body, &out);
        try std.testing.expect(status.len > 0 and status.len <= max_refusal_status_bytes);
        if (!std.mem.eql(u8, status, "unknown")) {
            for (status) |byte| try std.testing.expect(std.ascii.isUpper(byte) or byte == '_');
        }
    }
    var catalog = catalogFromBody(std.testing.allocator, body) catch |err| switch (err) {
        error.GoogleModelListMalformed, error.GoogleModelListEmpty => return,
        else => return err,
    };
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    for (catalog.items) |entry| {
        try std.testing.expect(entry.id.len > 0 and entry.id.len <= max_model_id_bytes);
        for (entry.name.?) |byte| try std.testing.expect(byte >= 0x20 and byte <= 0x7e);
    }
}

test "google model list parses or refuses fuzzed list bytes cleanly" {
    try std.testing.fuzz({}, fuzzLiveList, .{
        .corpus = &(@import("fuzz_corpus").google_model_list.*),
    });
}

test "every saved input of the google_model_list fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").google_model_list, google_model_list_buffer_bytes);
}

/// Serves one raw HTTP answer for each request, in order, and keeps the head
/// of each request.
const ListServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    answers: []const []const u8,
    heads: [max_answers][4096]u8 = undefined,
    head_lens: [max_answers]usize = @splat(0),
    served: usize = 0,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    closed: bool = false,

    const max_answers = 4;

    fn init(answers: []const []const u8) !ListServer {
        std.debug.assert(answers.len <= max_answers);
        var fixture: ListServer = .{ .server = undefined, .answers = answers };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *ListServer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Joins the server thread, so `served` is final; safe to call again.
    fn deinit(self: *ListServer) void {
        if (self.closed) return;
        self.closed = true;
        self.stopping.store(true, .seq_cst);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.server.deinit(self.io());
    }

    fn io(self: *ListServer) std.Io {
        return self.io_backend.io();
    }

    fn head(self: *const ListServer, index: usize) []const u8 {
        return self.heads[index][0..self.head_lens[index]];
    }

    fn run(self: *ListServer) void {
        for (self.answers, 0..) |answer, index| {
            self.serveOne(answer, index) catch |err| {
                self.failure = err;
                return;
            } orelse return;
        }
    }

    fn serveOne(self: *ListServer, answer: []const u8, index: usize) !?void {
        const zio = self.io();
        var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return null;
        defer stream.close(zio);
        var socket_buffer: [4096]u8 = undefined;
        var reader = stream.reader(zio, &socket_buffer);
        const buf = &self.heads[index];
        var len: usize = 0;
        while (len < buf.len) {
            buf[len] = try reader.interface.takeByte();
            len += 1;
            if (std.mem.endsWith(u8, buf[0..len], "\r\n\r\n")) break;
        } else return error.TestRequestTooLarge;
        self.head_lens[index] = len;
        var writer_buffer: [4096]u8 = undefined;
        var writer = stream.writer(zio, &writer_buffer);
        try writer.interface.writeAll(answer);
        try writer.interface.flush();
        self.served = index + 1;
    }
};

fn okAnswer(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
}

/// Points `google_gemini.modelsUrl` at `server` until the returned
/// environment's `deinit`.
fn installBaseUrl(server: *ListServer) !*raw_answer_testing.Env {
    var url: [64]u8 = undefined;
    const base_url = try std.mem.print(&url, "http://127.0.0.1:{d}", .{server.server.socket.address.getPort()});
    return raw_answer_testing.Env.install(std.testing.allocator, &.{.{ google_gemini.base_url_env, base_url }});
}

fn fetchFromServer(server: *ListServer, access: credentials.CatalogAccess) !model_catalog.ProviderResult {
    const env = try installBaseUrl(server);
    defer env.deinit();
    try server.start();
    return model_catalog_provider.fetch(std.testing.allocator, .{ .access = access, .endpoint = "" });
}

fn expectCatalog(result: model_catalog.ProviderResult) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    return switch (result) {
        .catalog => |catalog| catalog,
        .failure => error.TestExpectedCatalog,
    };
}

fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

test "the Gemini API key route lists models with x-goog-api-key and no Authorization" {
    var server = try ListServer.init(&.{okAnswer(live_list_fixture)});
    defer server.deinit();
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try expectIds(catalog.items, &.{ hydrogen_id, "gemini-3.8-flash", flash_lite_alias, "gemma-4-31b-it" });
    try std.testing.expect(std.mem.startsWith(u8, server.head(0), "GET /v1beta/models?pageSize=1000 HTTP/1.1\r\n"));
    try std.testing.expectEqualStrings("test-gemini-key", headerValue(server.head(0), "x-goog-api-key").?);
    try std.testing.expect(headerValue(server.head(0), "authorization") == null);
}

test "a plan sign-in uses the fixed table and sends no list request" {
    var server = try ListServer.init(&.{okAnswer(live_list_fixture)});
    defer server.deinit();
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.google_subscription, "ya29.plan-token", null, null)));
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try expectIds(catalog.items, &fixed_table_ids);
    try std.testing.expectEqual(@as(usize, 0), server.served);
}

test "the live list reads every page and percent-encodes the page token" {
    const first =
        \\{"models":[{"name":"models/gemini-4-hydrogen","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"pg/2+x="}
    ;
    const second =
        \\{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}]}
    ;
    var server = try ListServer.init(&.{ okAnswer(first), okAnswer(second) });
    defer server.deinit();
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try expectIds(catalog.items, &.{ hydrogen_id, "gemini-3.8-flash" });
    try std.testing.expectEqualStrings("test-gemini-key", headerValue(server.head(1), "x-goog-api-key").?);
    try std.testing.expect(std.mem.startsWith(u8, server.head(1), "GET /v1beta/models?pageSize=1000&pageToken=pg%2F2%2Bx%3D HTTP/1.1\r\n"));
}

test "a refused or unreadable live list falls back to the fixed table" {
    const answers = [_][]const u8{
        "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
        okAnswer("{\"models\":"),
        okAnswer("{\"models\":[]}"),
    };
    for (answers) |answer| {
        var server = try ListServer.init(&.{answer});
        defer server.deinit();
        var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
        defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
        try expectIds(catalog.items, &fixed_table_ids);
    }
}

/// Lists models with the key `SECRET_MARK` from a server that refuses with
/// `body`, and checks that fx falls back to the fixed table and gives back
/// no block that still holds the key.
fn expectRefusedListWiped(body: []const u8) !void {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const answer = try raw_answer_testing.httpAnswer(std.testing.allocator, "400 Bad Request", body);
    defer std.testing.allocator.free(answer);
    var server = try ListServer.init(&.{answer});
    defer server.deinit();
    const env = try installBaseUrl(&server);
    defer env.deinit();
    try server.start();

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var catalog = try expectCatalog(try model_catalog_provider.fetch(scan.allocator(), .{
        .access = credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "SECRET_MARK", null, null),
        .endpoint = "",
    }));
    try expectIds(catalog.items, &fixed_table_ids);
    model_catalog.freeModelCatalog(scan.allocator(), &catalog);
    try scan.expectWiped();
}

test "a live list page that quotes a secret gives back wiped every block of its parse" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    // Escaped, the secret is only in the copies the parse decodes, here the
    // name of a model the catalog leaves out.
    const page =
        \\{"models":[{"name":"models/gemini-4-hydrogen","supportedGenerationMethods":["generateContent"]},{"name":"models/text-embedding-9","displayName":"refused SECRET\u005fMARK","supportedGenerationMethods":["embedContent"]}]}
    ;
    var server = try ListServer.init(&.{okAnswer(page)});
    defer server.deinit();
    const env = try installBaseUrl(&server);
    defer env.deinit();
    try server.start();

    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var catalog = try expectCatalog(try model_catalog_provider.fetch(scan.allocator(), .{
        .access = credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null),
        .endpoint = "",
    }));
    try expectIds(catalog.items, &.{hydrogen_id});
    model_catalog.freeModelCatalog(scan.allocator(), &catalog);
    try scan.expectWiped();
}

test "a refused live list wipes every block that held its body, which quotes the key" {
    for ([_]usize{ 64, 16 * 1024 }) |pad| {
        const body = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", pad);
        defer std.testing.allocator.free(body);
        try expectRefusedListWiped(body);
    }
}

// In the escaped bodies below the key never appears as it is, so only the
// copies the refusal's parse decodes can hold it.

test "a refused live list wipes the key its parse decodes from an escaped error.status" {
    try expectRefusedListWiped("{\"error\":{\"status\":\"invalid \\u0053ECRET_MARK\",\"message\":\"refused\"}}");
}

test "a refused live list wipes the key its parse decodes from an escaped field name" {
    try expectRefusedListWiped("{\"error\":{\"\\u0053ECRET_MARK\":\"refused\",\"status\":\"PERMISSION_DENIED\"}}");
    try expectRefusedListWiped("{\"\\u0053ECRET_MARK\":{},\"error\":{\"status\":\"PERMISSION_DENIED\"}}");
}

test "a refused live list over the status or the body limit wipes every copy of the key" {
    const long_status = "\\u0053ECRET_MARK_" ++ @as([max_refusal_status_bytes]u8, @splat('A'));
    try expectRefusedListWiped("{\"error\":{\"status\":\"" ++ long_status ++ "\"}}");
    // A body over the list limit is never parsed; its read buffer still held it.
    const over_limit = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", max_list_bytes);
    defer std.testing.allocator.free(over_limit);
    try expectRefusedListWiped(over_limit);
}

/// A 200 answer with `body`. Caller owns it.
fn okAnswerAlloc(alloc: Allocator, body: []const u8) ![]u8 {
    return alloc.print(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
}

fn expectFixedTableFrom(answers: []const []const u8, want_served: usize) !void {
    var server = try ListServer.init(answers);
    defer server.deinit();
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try expectIds(catalog.items, &fixed_table_ids);
    server.deinit();
    try std.testing.expectEqual(want_served, server.served);
}

test "a list that still has a next page after max_list_pages falls back to the fixed table" {
    const page =
        \\{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"more"}
    ;
    const answers: [max_list_pages][]const u8 = @splat(okAnswer(page));
    try expectFixedTableFrom(&answers, max_list_pages);
}

test "a list of max_list_pages pages is read whole" {
    const more =
        \\{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}],"nextPageToken":"more"}
    ;
    const last =
        \\{"models":[{"name":"models/gemma-4-31b-it","supportedGenerationMethods":["generateContent"]}]}
    ;
    const answers = [_][]const u8{ okAnswer(more), okAnswer(more), okAnswer(more), okAnswer(last) };
    comptime std.debug.assert(answers.len == max_list_pages);
    var server = try ListServer.init(&answers);
    defer server.deinit();
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
    defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
    try expectIds(catalog.items, &.{ "gemini-3.8-flash", "gemma-4-31b-it" });
}

/// A list of `count` text chat models, gemini-test-model-0 and up. Caller owns it.
fn listOfModels(alloc: Allocator, count: usize) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(alloc);
    errdefer body.deinit();
    try body.writer.writeAll("{\"models\":[");
    for (0..count) |index| {
        if (index != 0) try body.writer.writeByte(',');
        try body.writer.print("{{\"name\":\"models/gemini-test-model-{d}\",\"supportedGenerationMethods\":[\"generateContent\"]}}", .{index});
    }
    try body.writer.writeAll("]}");
    return body.toOwnedSlice();
}

/// A list with gemini-3.8-flash, padded to exactly `size` bytes. Caller owns it.
fn paddedList(alloc: Allocator, size: usize) ![]u8 {
    const prefix = "{\"models\":[{\"name\":\"models/gemini-3.8-flash\",\"supportedGenerationMethods\":[\"generateContent\"]}],\"pad\":\"";
    const suffix = "\"}";
    const body = try alloc.alloc(u8, size);
    @memset(body, 'a');
    @memcpy(body[0..prefix.len], prefix);
    @memcpy(body[body.len - suffix.len ..], suffix);
    return body;
}

fn fetchApiKeyCatalogFrom(answer: []const u8) !std.ArrayList(model_catalog.ModelCatalogEntry) {
    var server = try ListServer.init(&.{answer});
    defer server.deinit();
    return expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
}

test "a list of 512 models is kept and a list of 513 falls back to the fixed table" {
    const alloc = std.testing.allocator;
    const at_limit = try listOfModels(alloc, 512);
    defer alloc.free(at_limit);
    const at_limit_answer = try okAnswerAlloc(alloc, at_limit);
    defer alloc.free(at_limit_answer);
    var kept = try fetchApiKeyCatalogFrom(at_limit_answer);
    defer model_catalog.freeModelCatalog(alloc, &kept);
    try std.testing.expectEqual(@as(usize, 512), kept.items.len);

    const over = try listOfModels(alloc, 513);
    defer alloc.free(over);
    const over_answer = try okAnswerAlloc(alloc, over);
    defer alloc.free(over_answer);
    try expectFixedTableFrom(&.{over_answer}, 1);
}

test "a list body of exactly 1 MiB is kept and one byte more falls back to the fixed table" {
    const alloc = std.testing.allocator;
    const at_limit = try paddedList(alloc, 1024 * 1024);
    defer alloc.free(at_limit);
    const at_limit_answer = try okAnswerAlloc(alloc, at_limit);
    defer alloc.free(at_limit_answer);
    var kept = try fetchApiKeyCatalogFrom(at_limit_answer);
    defer model_catalog.freeModelCatalog(alloc, &kept);
    try expectIds(kept.items, &.{"gemini-3.8-flash"});

    const over = try paddedList(alloc, 1024 * 1024 + 1);
    defer alloc.free(over);
    const over_answer = try okAnswerAlloc(alloc, over);
    defer alloc.free(over_answer);
    try expectFixedTableFrom(&.{over_answer}, 1);
}

test "a redirected list is not followed and falls back to the fixed table" {
    const alloc = std.testing.allocator;
    // The redirect points back at this server, which would answer a followed
    // request with a live list, so following it changes the result.
    var answers: [2][]const u8 = .{
        "",
        okAnswer(
            \\{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["generateContent"]}]}
        ),
    };
    var server = try ListServer.init(&answers);
    defer server.deinit();
    const redirect = try alloc.print(
        "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/v1beta/models?pageSize=1000\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{server.server.socket.address.getPort()},
    );
    defer alloc.free(redirect);
    // The server thread reads `redirect`, so join it before the free above
    // runs on every exit path. `deinit` is safe to call again.
    defer server.deinit();
    answers[0] = redirect;
    var catalog = try expectCatalog(try fetchFromServer(&server, credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null)));
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    try expectIds(catalog.items, &fixed_table_ids);
    server.deinit();
    try std.testing.expectEqual(@as(usize, 1), server.served);
}

test "without a Google credential the list is the fixed table and fx sends nothing" {
    var server = try ListServer.init(&.{okAnswer(live_list_fixture)});
    defer server.deinit();
    for ([_]credentials.CatalogAccess{ .host_managed, .{ .public_only = .no_credential } }) |access| {
        var catalog = try expectCatalog(try model_catalog_provider.fetch(std.testing.allocator, .{ .access = access, .endpoint = "" }));
        defer model_catalog.freeModelCatalog(std.testing.allocator, &catalog);
        try std.testing.expectEqual(models.len, catalog.items.len);
    }
    try std.testing.expectEqual(@as(usize, 0), server.served);
}

test "a cancelled live list fetch reports a cancellation" {
    var server = try ListServer.init(&.{});
    defer server.deinit();
    const env = try installBaseUrl(&server);
    defer env.deinit();
    var cancel = std.atomic.Value(bool).init(true);
    const result = try model_catalog_provider.fetch(std.testing.allocator, .{
        .access = credentials.catalogAccessForCredentialAndAccount(.gemini_api_key, "test-gemini-key", null, null),
        .endpoint = "",
        .cancel_flag = &cancel,
    });
    try std.testing.expect(result == .failure);
    try std.testing.expectEqual(model_catalog.FailureCategory.cancellation, result.failure.category);
}
