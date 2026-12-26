//! Maker+family model alias rewriting between Gateway and direct subscriptions.
//!
//! Only the three locked pairs rewrite prefixes:
//! - `openai/gpt-*` <-> `gpt-*` for `.codex`
//! - `google/gemini-*` <-> `gemini-*` for `.google_subscription`
//! - `xai/grok-*` <-> `grok-*` for `.grok`
//!
//! Other models (such as `openai/o3`, `google/gemma-3`, or `anthropic/*`) and
//! other login kinds (`.gemini_api_key`, `.configured`) match only verbatim.
//! Every rewrite verifies the target string exists in the slot's `CatalogView`
//! so routing never fabricates an unlisted wire model.

const std = @import("std");
const routing = @import("routing.zig");

const CatalogView = routing.CatalogView;
const LoginKind = routing.LoginKind;

pub const Rule = struct {
    kind: LoginKind,
    maker_prefix: []const u8,
    family_prefix: []const u8,
};

pub const rules = [_]Rule{
    .{ .kind = .codex, .maker_prefix = "openai/", .family_prefix = "gpt-" },
    .{ .kind = .google_subscription, .maker_prefix = "google/", .family_prefix = "gemini-" },
    .{ .kind = .grok, .maker_prefix = "xai/", .family_prefix = "grok-" },
};

pub fn ruleFor(kind: LoginKind) ?Rule {
    for (rules) |rule| {
        if (rule.kind == kind) return rule;
    }
    return null;
}

/// Returns the literal slice inside `catalog` that serves `model` for `kind`,
/// or null if `catalog` does not list `model` verbatim or via its verified
/// maker+family alias. The returned slice borrows directly from `catalog`.
pub fn matchCatalog(kind: LoginKind, catalog: CatalogView, model: []const u8) ?[]const u8 {
    if (model.len == 0) return null;
    if (catalog.find(model)) |exact| return exact;
    switch (kind) {
        .codex, .google_subscription, .grok => {
            const rule = ruleFor(kind) orelse return null;
            if (stripPrefix(rule, model)) |bare| return catalog.find(bare);
            if (matchesBare(rule, model)) return findPrefixed(catalog, rule.maker_prefix, model);
            return null;
        },
        .vercel_login, .gateway_slot => {
            const rule = ruleForBare(model) orelse return null;
            return findPrefixed(catalog, rule.maker_prefix, model);
        },
        .gemini_api_key, .configured => return null,
    }
}

/// Whether `model` falls under `kind`'s maker+family prefix (prefixed or bare).
/// Used to decide when a `.loading` or `.failed` direct subscription must hold
/// resolution instead of falling through to a later paid login.
pub fn matchesSubscriptionPrefix(kind: LoginKind, model: []const u8) bool {
    const rule = ruleFor(kind) orelse return false;
    return stripPrefix(rule, model) != null or matchesBare(rule, model);
}

/// Returns the Gateway-prefixed entry in `catalog` corresponding to a direct
/// subscription's `wire_model`, or null when `kind` has no rule or `catalog`
/// does not list the prefixed form. The returned slice borrows from `catalog`.
pub fn findGatewayPrefixedFor(kind: LoginKind, catalog: CatalogView, wire_model: []const u8) ?[]const u8 {
    const rule = ruleFor(kind) orelse return null;
    if (matchesBare(rule, wire_model)) return findPrefixed(catalog, rule.maker_prefix, wire_model);
    if (stripPrefix(rule, wire_model) != null) return catalog.find(wire_model);
    return null;
}

fn ruleForBare(model: []const u8) ?Rule {
    for (rules) |rule| {
        if (matchesBare(rule, model)) return rule;
    }
    return null;
}

fn matchesBare(rule: Rule, model: []const u8) bool {
    return model.len > rule.family_prefix.len and std.mem.startsWith(u8, model, rule.family_prefix);
}

fn stripPrefix(rule: Rule, model: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, model, rule.maker_prefix)) return null;
    const bare = model[rule.maker_prefix.len..];
    if (!matchesBare(rule, bare)) return null;
    return bare;
}

fn findPrefixed(catalog: CatalogView, prefix: []const u8, bare: []const u8) ?[]const u8 {
    for (catalog.models) |entry| {
        if (entry.len > prefix.len and
            std.mem.startsWith(u8, entry, prefix) and
            std.mem.eql(u8, entry[prefix.len..], bare))
        {
            return entry;
        }
    }
    return null;
}

test "only the three locked maker and family pairs rewrite against a catalog" {
    const codex_cat: CatalogView = .{ .models = &.{ "gpt-5.4", "o3" } };
    const google_cat: CatalogView = .{ .models = &.{ "gemini-2.5-pro", "gemma-3" } };
    const grok_cat: CatalogView = .{ .models = &.{ "grok-4", "aurora" } };
    const gw_cat: CatalogView = .{ .models = &.{ "openai/gpt-5.4", "openai/o3", "google/gemini-2.5-pro", "xai/grok-4" } };

    try std.testing.expectEqualStrings("gpt-5.4", matchCatalog(.codex, codex_cat, "openai/gpt-5.4").?);
    try std.testing.expectEqualStrings("gpt-5.4", matchCatalog(.codex, codex_cat, "gpt-5.4").?);
    try std.testing.expectEqualStrings("gemini-2.5-pro", matchCatalog(.google_subscription, google_cat, "google/gemini-2.5-pro").?);
    try std.testing.expectEqualStrings("grok-4", matchCatalog(.grok, grok_cat, "xai/grok-4").?);

    // Gateway matches bare forms back to its prefixed entries only for the three pairs.
    try std.testing.expectEqualStrings("openai/gpt-5.4", matchCatalog(.vercel_login, gw_cat, "gpt-5.4").?);
    try std.testing.expectEqualStrings("google/gemini-2.5-pro", matchCatalog(.gateway_slot, gw_cat, "gemini-2.5-pro").?);
    try std.testing.expectEqualStrings("xai/grok-4", matchCatalog(.vercel_login, gw_cat, "grok-4").?);
    try std.testing.expect(matchCatalog(.vercel_login, gw_cat, "o3") == null);

    // Non-matching families are never rewritten.
    try std.testing.expect(matchCatalog(.codex, codex_cat, "openai/o3") == null);
    try std.testing.expect(matchCatalog(.google_subscription, google_cat, "google/gemma-3") == null);
    try std.testing.expect(matchCatalog(.grok, grok_cat, "xai/aurora") == null);

    // Unlisted models are never rewritten.
    try std.testing.expect(matchCatalog(.codex, codex_cat, "openai/gpt-99") == null);
    try std.testing.expect(matchCatalog(.vercel_login, gw_cat, "gpt-99") == null);

    // Exact match still works for non-rewritten models.
    const exact_cat: CatalogView = .{ .models = &.{"openai/o3"} };
    try std.testing.expectEqualStrings("openai/o3", matchCatalog(.codex, exact_cat, "openai/o3").?);
}

test "gemini api key, configured, and cross-subscription kinds never rewrite" {
    const bare_gemini: CatalogView = .{ .models = &.{"gemini-2.5-pro"} };
    const bare_gpt: CatalogView = .{ .models = &.{"gpt-5.4"} };

    try std.testing.expect(matchCatalog(.gemini_api_key, bare_gemini, "google/gemini-2.5-pro") == null);
    try std.testing.expectEqualStrings("gemini-2.5-pro", matchCatalog(.gemini_api_key, bare_gemini, "gemini-2.5-pro").?);
    try std.testing.expect(matchCatalog(.configured, bare_gpt, "openai/gpt-5.4") == null);
    try std.testing.expectEqualStrings("gpt-5.4", matchCatalog(.configured, bare_gpt, "gpt-5.4").?);
    try std.testing.expect(matchCatalog(.grok, bare_gpt, "openai/gpt-5.4") == null);
    try std.testing.expect(matchCatalog(.codex, bare_gemini, "google/gemini-2.5-pro") == null);
}

test "prefix matching ignores empty family suffixes, empty input, and unrelated makers" {
    try std.testing.expect(matchesSubscriptionPrefix(.codex, "openai/gpt-5.4"));
    try std.testing.expect(matchesSubscriptionPrefix(.codex, "gpt-5.4"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, "openai/gpt-"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, "gpt-"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, "openai/o3"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, "openai/chatgpt-4o"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, "anthropic/claude-opus-4.5"));
    try std.testing.expect(!matchesSubscriptionPrefix(.codex, ""));
    try std.testing.expect(matchesSubscriptionPrefix(.google_subscription, "google/gemini-2.5-flash"));
    try std.testing.expect(matchesSubscriptionPrefix(.google_subscription, "gemini-2.5-flash"));
    try std.testing.expect(!matchesSubscriptionPrefix(.google_subscription, "google/gemma-3"));
    try std.testing.expect(matchesSubscriptionPrefix(.grok, "xai/grok-4"));
    try std.testing.expect(matchesSubscriptionPrefix(.grok, "grok-4"));
    try std.testing.expect(!matchesSubscriptionPrefix(.gemini_api_key, "google/gemini-2.5-pro"));
    try std.testing.expect(!matchesSubscriptionPrefix(.vercel_login, "openai/gpt-5.4"));
    try std.testing.expect(!matchesSubscriptionPrefix(.configured, "openai/gpt-5.4"));
    try std.testing.expect(matchCatalog(.codex, .{ .models = &.{"gpt-"} }, "openai/gpt-") == null);
    try std.testing.expect(matchCatalog(.codex, .{ .models = &.{""} }, "") == null);
}
