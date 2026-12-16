//! The route one steer takes on the active connection: the active
//! provider's own `fast_talker` entry, resolved against what fx knows now of
//! the Talker model's levels (`src/core/config/fast_talker.zig` `resolve`).
//! Another provider's entry never applies, and nothing here waits for a
//! catalog.
//!
//! On Google the levels are the ones its adapter fixes in code
//! (`google_gemini_models.fixedEfforts`), known before any catalog answers:
//! by default low on Hydrogen, minimal on Flash-Lite, and none on a model
//! outside its table, and a named level the model does not take gives way to
//! that default, so no steer fails on the level fx chose.
//!
//! An entry model that the account cannot use, absent from a catalog that
//! lists every model the account can use, such as Codex's, gets no request:
//! the steer falls back to the main agent. The main model always stands. A
//! model the catalog does not list, such as a Grok model on another backend,
//! reads as unread, so the default sends no effort and only a named one is
//! sent (`tests/tla/talker/TalkerConnection.tla` UnlistedSendsNothing,
//! EffortListed). No I/O, clock, or allocation.

const std = @import("std");
const model_catalog = @import("../gateway/model_catalog.zig");
const fast_talker = @import("../config/fast_talker.zig");
const Connection = @import("talker.zig").Connection;

/// What the active provider's model catalog says now. Borrowed.
pub const Catalog = struct {
    /// Its entries, or null while it has not answered
    /// (`CapabilityResolver.catalogEntriesFor` the active provider).
    entries: ?[]const model_catalog.ModelCatalogEntry = null,
    /// The catalog lists every model the account can use
    /// (`provider_set.Bundle.Capabilities.authoritative_model_catalog`).
    authoritative: bool = false,

    /// The levels the catalog lists for `model`.
    pub fn levels(self: Catalog, model: []const u8) fast_talker.Levels {
        const entries = self.entries orelse return .unread;
        const entry = model_catalog.findEntry(entries, model) orelse return .unread;
        return .{ .listed = entry.reasoning_efforts.items };
    }

    fn lacks(self: Catalog, model: []const u8) bool {
        const entries = self.entries orelse return false;
        return self.authoritative and model_catalog.findEntry(entries, model) == null;
    }
};

/// What fx knows now of a model's levels on one connection, as
/// `fast_talker.resolve` asks: the levels the provider's adapter fixes in
/// code when it does, such as Google's, since it sends no other and they
/// need no catalog; otherwise the catalog's
/// (`tests/tla/talker/TalkerGoogle.tla` LowestAtOnce, NoEffortRefusal).
const Known = struct {
    connection: Connection,
    catalog: Catalog,

    pub fn levels(self: Known, model: []const u8) fast_talker.Levels {
        if (self.connection.provider.fixedEfforts(model)) |fixed| return .{ .listed = fixed };
        return self.catalog.levels(model);
    }
};

/// The route a steer on `connection` takes. The result borrows `settings`,
/// `main_model`, and the catalog's entries.
pub fn forConnection(
    settings: *const fast_talker.Settings,
    connection: Connection,
    main_model: []const u8,
    catalog: Catalog,
) fast_talker.Route {
    const entry = settings.entryFor(connection.provider_id);
    switch (entry.model) {
        .id => |id| if (catalog.lacks(id)) return .fallback,
        .main, .invalid => {},
    }
    return fast_talker.resolve(entry, main_model, Known{ .connection = connection, .catalog = catalog });
}

const testing = std.testing;
const fixtures = @import("fixtures.zig");
const providers = @import("../../builtins/providers.zig");
const openai_codex_models = @import("../../gateway/openai_codex_models.zig");
const xai_grok_models = @import("../../gateway/xai_grok_models.zig");

/// A parsed catalog the test frees.
const TestCatalog = struct {
    entries: std.ArrayList(model_catalog.ModelCatalogEntry),

    fn codex() !TestCatalog {
        return .{ .entries = try catalogOf(try openai_codex_models.catalogFromBody(testing.allocator, fixtures.codex_catalog)) };
    }

    fn grok() !TestCatalog {
        return .{ .entries = try catalogOf(try xai_grok_models.catalogFromBodies(testing.allocator, fixtures.grok_catalog, null)) };
    }

    /// Google's own table, the catalog of the plan route, and of an API
    /// key whose live list fails.
    fn google() !TestCatalog {
        const table = providers.native.google.model_catalog.?;
        return .{ .entries = try catalogOf(try table.fetch_fn(null, testing.allocator, .{ .endpoint = "" })) };
    }

    fn catalogOf(result: model_catalog.ProviderResult) !std.ArrayList(model_catalog.ModelCatalogEntry) {
        return switch (result) {
            .catalog => |catalog| catalog,
            .failure => error.TestCatalogRefused,
        };
    }

    fn deinit(self: *TestCatalog) void {
        model_catalog.freeModelCatalog(testing.allocator, &self.entries);
    }
};

fn parseSettings(text: []const u8) !fast_talker.Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    return fast_talker.parse(testing.allocator, parsed.value);
}

fn expectRoute(route: fast_talker.Route, model: []const u8, effort: ?[]const u8) !void {
    try testing.expect(route == .ready);
    try testing.expectEqualStrings(model, route.ready.model);
    if (effort) |name| {
        try testing.expectEqualStrings(name, route.ready.effort.?.label());
    } else try testing.expectEqual(null, route.ready.effort);
}

const codex_authoritative = providers.native.codex.capabilities.authoritative_model_catalog;
const grok_authoritative = providers.native.grok.capabilities.authoritative_model_catalog;
const google_authoritative = providers.native.google.capabilities.authoritative_model_catalog;

/// A connection on `provider`'s own stream provider. Route resolution reads
/// no credential, so it carries a placeholder one.
fn on(provider: @import("../config/model_provider.zig").ProviderId) Connection {
    return .{
        .provider = providers.native.select(provider).agent_stream.?,
        .provider_id = provider,
        .credential = .{ .direct = .{ .secret_bytes = "test-key", .source = .gemini_api_key } },
    };
}

test "on Codex the Talker takes the model's own lowest level, never before its catalog answers" {
    var settings = try parseSettings("{}");
    defer settings.deinit(testing.allocator);
    var catalog = try TestCatalog.codex();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = codex_authoritative };

    try expectRoute(forConnection(&settings, on(.codex), "gpt-main", .{ .authoritative = codex_authoritative }), "gpt-main", null);
    try expectRoute(forConnection(&settings, on(.codex), "gpt-main", ready), "gpt-main", "low");
    try expectRoute(forConnection(&settings, on(.codex), "gpt-mini", ready), "gpt-mini", "none");
}

test "Codex provider cases: model only, effort only, both, and auto" {
    var catalog = try TestCatalog.codex();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = codex_authoritative };
    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8 };
    const cases = [_]Case{
        .{ .settings = "{\"codex\":{\"model\":\"gpt-mini\"}}", .model = "gpt-mini", .effort = "none" },
        .{ .settings = "{\"codex\":{\"effort\":\"high\"}}", .model = "gpt-main", .effort = "high" },
        .{ .settings = "{\"codex\":{\"model\":\"gpt-mini\",\"effort\":\"low\"}}", .model = "gpt-mini", .effort = "low" },
        // The mini model lists no high: its lowest level, with a warning.
        .{ .settings = "{\"codex\":{\"model\":\"gpt-mini\",\"effort\":\"high\"}}", .model = "gpt-mini", .effort = "none" },
        .{ .settings = "{\"codex\":{\"effort\":\"auto\"}}", .model = "gpt-main", .effort = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        var settings = try parseSettings(case.settings);
        defer settings.deinit(testing.allocator);
        try expectRoute(forConnection(&settings, on(.codex), "gpt-main", ready), case.model, case.effort);
    }
}

test "a Codex model the account's catalog does not list falls back, and stands until the catalog answers" {
    var settings = try parseSettings("{\"codex\":{\"model\":\"gpt-gone\",\"effort\":\"low\"}}");
    defer settings.deinit(testing.allocator);
    var catalog = try TestCatalog.codex();
    defer catalog.deinit();
    try testing.expect(forConnection(&settings, on(.codex), "gpt-main", .{ .entries = catalog.entries.items, .authoritative = codex_authoritative }) == .fallback);
    try expectRoute(forConnection(&settings, on(.codex), "gpt-main", .{ .authoritative = codex_authoritative }), "gpt-gone", "low");
}

test "on Grok a model without effort support gets no effort, even a named one" {
    var catalog = try TestCatalog.grok();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = grok_authoritative };
    var unset = try parseSettings("{}");
    defer unset.deinit(testing.allocator);
    try expectRoute(forConnection(&unset, on(.grok), "grok-main", ready), "grok-main", null);
    var named = try parseSettings("{\"grok\":{\"effort\":\"low\"}}");
    defer named.deinit(testing.allocator);
    const route = forConnection(&named, on(.grok), "grok-main", ready);
    try expectRoute(route, "grok-main", null);
    try testing.expectEqual(fast_talker.Warning.unsupported_effort, route.ready.warning);
    var mini = try parseSettings("{\"grok\":{\"model\":\"grok-mini\"}}");
    defer mini.deinit(testing.allocator);
    try expectRoute(forConnection(&mini, on(.grok), "grok-main", ready), "grok-mini", "low");
}

test "a Grok model on another backend is not refused, and gets only a named effort" {
    var catalog = try TestCatalog.grok();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = grok_authoritative };
    var unset = try parseSettings("{\"grok\":{\"model\":\"grok-chat\"}}");
    defer unset.deinit(testing.allocator);
    try expectRoute(forConnection(&unset, on(.grok), "grok-main", ready), "grok-chat", null);
    var named = try parseSettings("{\"grok\":{\"model\":\"grok-chat\",\"effort\":\"high\"}}");
    defer named.deinit(testing.allocator);
    try expectRoute(forConnection(&named, on(.grok), "grok-main", ready), "grok-chat", "high");
}

test "a steer reads only the active provider's entry, and after a switch the new one's" {
    var settings = try parseSettings("{\"codex\":{\"model\":\"gpt-mini\",\"effort\":\"low\"},\"grok\":{\"effort\":\"high\"},\"gateway\":{\"model\":\"openai/gpt-6-mini\"}}");
    defer settings.deinit(testing.allocator);
    var codex = try TestCatalog.codex();
    defer codex.deinit();
    var grok = try TestCatalog.grok();
    defer grok.deinit();
    try expectRoute(forConnection(&settings, on(.codex), "gpt-main", .{ .entries = codex.entries.items, .authoritative = codex_authoritative }), "gpt-mini", "low");
    // The Grok main model lists no high; its mini model does.
    try expectRoute(forConnection(&settings, on(.grok), "grok-mini", .{ .entries = grok.entries.items, .authoritative = grok_authoritative }), "grok-mini", "high");
    // Grok's catalog has not answered since the switch: the named effort stands.
    try expectRoute(forConnection(&settings, on(.grok), "grok-main", .{ .authoritative = grok_authoritative }), "grok-main", "high");
}

test "on Google the Talker takes the model's own lowest level at once, whether or not a catalog answered" {
    var google = try TestCatalog.google();
    defer google.deinit();
    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8 };
    const cases = [_]Case{
        // Hydrogen takes no minimal: low.
        .{ .settings = "{}", .model = "gemini-4-hydrogen", .effort = "low" },
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.5-flash-lite\"}}", .model = "gemini-3.5-flash-lite", .effort = "minimal" },
        .{ .settings = "{\"google\":{\"model\":\"gemini-flash-lite-latest\"}}", .model = "gemini-flash-lite-latest", .effort = "minimal" },
        // A model only an API key's live list names takes no level: none is sent.
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.8-flash\"}}", .model = "gemini-3.8-flash", .effort = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        var settings = try parseSettings(case.settings);
        defer settings.deinit(testing.allocator);
        for ([_]Catalog{ .{}, .{ .entries = google.entries.items, .authoritative = google_authoritative } }) |catalog| {
            try expectRoute(forConnection(&settings, on(.google), "gemini-4-hydrogen", catalog), case.model, case.effort);
        }
    }
}

test "Google provider cases: effort only, both, auto, and a level the model does not take" {
    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8, warning: fast_talker.Warning = .none };
    const cases = [_]Case{
        .{ .settings = "{\"google\":{\"effort\":\"high\"}}", .model = "gemini-4-hydrogen", .effort = "high" },
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.5-flash-lite\",\"effort\":\"minimal\"}}", .model = "gemini-3.5-flash-lite", .effort = "minimal" },
        .{ .settings = "{\"google\":{\"effort\":\"auto\"}}", .model = "gemini-4-hydrogen", .effort = null },
        // A fixed minimal fails on Hydrogen: its lowest level, with a warning.
        .{ .settings = "{\"google\":{\"effort\":\"minimal\"}}", .model = "gemini-4-hydrogen", .effort = "low", .warning = .unsupported_effort },
        .{ .settings = "{\"google\":{\"model\":\"gemini-4-carbon\",\"effort\":\"xhigh\"}}", .model = "gemini-4-carbon", .effort = "low", .warning = .unsupported_effort },
        .{ .settings = "{\"google\":{\"model\":\"gemini-3.8-flash\",\"effort\":\"low\"}}", .model = "gemini-3.8-flash", .effort = null, .warning = .unsupported_effort },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        var settings = try parseSettings(case.settings);
        defer settings.deinit(testing.allocator);
        // No catalog has answered: Google's levels are known all the same.
        const route = forConnection(&settings, on(.google), "gemini-4-hydrogen", .{});
        try expectRoute(route, case.model, case.effort);
        try testing.expectEqual(case.warning, route.ready.warning);
    }
}

test "a Google steer reads only the google entry, and leaves a model the plan lacks to the adapter" {
    var settings = try parseSettings("{\"gateway\":{\"model\":\"google/gemini-3.8-flash\",\"effort\":\"high\"},\"codex\":{\"effort\":\"minimal\"}}");
    defer settings.deinit(testing.allocator);
    try expectRoute(forConnection(&settings, on(.google), "gemini-4-hydrogen", .{}), "gemini-4-hydrogen", "low");
    // Google's catalog never lists every model a key can use, so no entry
    // model is refused here; the plan route refuses one before it sends.
    var google = try TestCatalog.google();
    defer google.deinit();
    var outside = try parseSettings("{\"google\":{\"model\":\"gemini-3.8-flash\"}}");
    defer outside.deinit(testing.allocator);
    try testing.expect(!google_authoritative);
    try expectRoute(forConnection(&outside, on(.google), "gemini-4-hydrogen", .{ .entries = google.entries.items }), "gemini-3.8-flash", null);
}
