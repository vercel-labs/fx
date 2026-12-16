//! The route one steer takes on the active connection: the active
//! provider's own `fast_talker` entry, resolved against what that
//! provider's model catalog says now (`src/core/config/fast_talker.zig`
//! `resolve`). Another provider's entry never applies, and nothing here
//! waits for a catalog.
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
const model_provider = @import("../config/model_provider.zig");
const fast_talker = @import("../config/fast_talker.zig");

/// What the active provider's model catalog says now. Borrowed.
pub const Catalog = struct {
    /// Its entries, or null while it has not answered
    /// (`CapabilityResolver.catalogEntriesFor` the active provider).
    entries: ?[]const model_catalog.ModelCatalogEntry = null,
    /// The catalog lists every model the account can use
    /// (`provider_set.Bundle.Capabilities.authoritative_model_catalog`).
    authoritative: bool = false,

    /// The levels fx knows of `model`, as `fast_talker.resolve` asks.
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

/// The route a steer on `provider` takes. The result borrows `settings`,
/// `main_model`, and the catalog's entries.
pub fn forConnection(
    settings: *const fast_talker.Settings,
    provider: model_provider.ProviderId,
    main_model: []const u8,
    catalog: Catalog,
) fast_talker.Route {
    const entry = settings.entryFor(provider);
    switch (entry.model) {
        .id => |id| if (catalog.lacks(id)) return .fallback,
        .main, .invalid => {},
    }
    return fast_talker.resolve(entry, main_model, catalog);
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

test "on Codex the Talker takes the model's own lowest level, never before its catalog answers" {
    var settings = try parseSettings("{}");
    defer settings.deinit(testing.allocator);
    var catalog = try TestCatalog.codex();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = codex_authoritative };

    try expectRoute(forConnection(&settings, .codex, "gpt-main", .{ .authoritative = codex_authoritative }), "gpt-main", null);
    try expectRoute(forConnection(&settings, .codex, "gpt-main", ready), "gpt-main", "low");
    try expectRoute(forConnection(&settings, .codex, "gpt-mini", ready), "gpt-mini", "none");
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
        try expectRoute(forConnection(&settings, .codex, "gpt-main", ready), case.model, case.effort);
    }
}

test "a Codex model the account's catalog does not list falls back, and stands until the catalog answers" {
    var settings = try parseSettings("{\"codex\":{\"model\":\"gpt-gone\",\"effort\":\"low\"}}");
    defer settings.deinit(testing.allocator);
    var catalog = try TestCatalog.codex();
    defer catalog.deinit();
    try testing.expect(forConnection(&settings, .codex, "gpt-main", .{ .entries = catalog.entries.items, .authoritative = codex_authoritative }) == .fallback);
    try expectRoute(forConnection(&settings, .codex, "gpt-main", .{ .authoritative = codex_authoritative }), "gpt-gone", "low");
}

test "on Grok a model without effort support gets no effort, even a named one" {
    var catalog = try TestCatalog.grok();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = grok_authoritative };
    var unset = try parseSettings("{}");
    defer unset.deinit(testing.allocator);
    try expectRoute(forConnection(&unset, .grok, "grok-main", ready), "grok-main", null);
    var named = try parseSettings("{\"grok\":{\"effort\":\"low\"}}");
    defer named.deinit(testing.allocator);
    const route = forConnection(&named, .grok, "grok-main", ready);
    try expectRoute(route, "grok-main", null);
    try testing.expectEqual(fast_talker.Warning.unsupported_effort, route.ready.warning);
    var mini = try parseSettings("{\"grok\":{\"model\":\"grok-mini\"}}");
    defer mini.deinit(testing.allocator);
    try expectRoute(forConnection(&mini, .grok, "grok-main", ready), "grok-mini", "low");
}

test "a Grok model on another backend is not refused, and gets only a named effort" {
    var catalog = try TestCatalog.grok();
    defer catalog.deinit();
    const ready: Catalog = .{ .entries = catalog.entries.items, .authoritative = grok_authoritative };
    var unset = try parseSettings("{\"grok\":{\"model\":\"grok-chat\"}}");
    defer unset.deinit(testing.allocator);
    try expectRoute(forConnection(&unset, .grok, "grok-main", ready), "grok-chat", null);
    var named = try parseSettings("{\"grok\":{\"model\":\"grok-chat\",\"effort\":\"high\"}}");
    defer named.deinit(testing.allocator);
    try expectRoute(forConnection(&named, .grok, "grok-main", ready), "grok-chat", "high");
}

test "a steer reads only the active provider's entry, and after a switch the new one's" {
    var settings = try parseSettings("{\"codex\":{\"model\":\"gpt-mini\",\"effort\":\"low\"},\"grok\":{\"effort\":\"high\"},\"gateway\":{\"model\":\"openai/gpt-6-mini\"}}");
    defer settings.deinit(testing.allocator);
    var codex = try TestCatalog.codex();
    defer codex.deinit();
    var grok = try TestCatalog.grok();
    defer grok.deinit();
    try expectRoute(forConnection(&settings, .codex, "gpt-main", .{ .entries = codex.entries.items, .authoritative = codex_authoritative }), "gpt-mini", "low");
    // The Grok main model lists no high; its mini model does.
    try expectRoute(forConnection(&settings, .grok, "grok-mini", .{ .entries = grok.entries.items, .authoritative = grok_authoritative }), "grok-mini", "high");
    // Grok's catalog has not answered since the switch: the named effort stands.
    try expectRoute(forConnection(&settings, .grok, "grok-main", .{ .authoritative = grok_authoritative }), "grok-main", "high");
}
