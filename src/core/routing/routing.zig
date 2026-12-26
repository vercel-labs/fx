//! Pure model-to-login routing for simultaneous connected logins.
//!
//! Operates on opaque `u8` slot indices (`0..max_logins - 1`) in caller-supplied
//! priority order so the module imports only `std` and its own files, with zero
//! I/O, clock reads, threads, allocation, or mutable globals outside tests
//! (`scripts/check-routing-boundary.sh`).
//!
//! Rules pinned here (see also `tests/tla/routing/RouteResolution.tla`):
//! - `--provider` (`explicit_provider_mask`) strictly limits eligible slots
//!   (`ExplicitProviderWins`).
//! - The first eligible matching slot owns the request. If it is unhealthy,
//!   `resolve` stops with `.blocked` and lists verified ready alternatives rather
//!   than silently skipping to another login (`NoSilentPaidFallback`).
//! - An earlier direct subscription whose maker+family prefix matches a request
//!   and whose catalog is `.loading` returns `.wait_catalog` instead of billing a
//!   later Gateway login. Callers start catalog loads before calling `resolve`.
//! - An earlier direct subscription whose maker+family prefix matches a request
//!   and whose catalog is `.failed` (with no `.disk_copy`) returns `.blocked`
//!   rather than silently billing a later Gateway login.
//! - A later Gateway team is selected automatically only when the model is
//!   absent from every earlier eligible slot (`ExclusiveTeamOnlyWhenAbsent`).

const std = @import("std");
const alias = @import("alias.zig");
const order = @import("order.zig");

/// Maximum number of connected logins addressed by a `u64` slot bitmask.
pub const max_logins: usize = 64;
/// Maximum number of ready alternatives carried inside `Resolution.blocked`.
pub const max_alternatives: usize = 8;

pub const LoginKind = enum {
    codex,
    google_subscription,
    grok,
    vercel_login,
    gateway_slot,
    gemini_api_key,
    configured,

    pub fn isDirectSubscription(self: LoginKind) bool {
        return switch (self) {
            .codex, .google_subscription, .grok => true,
            .vercel_login, .gateway_slot, .gemini_api_key, .configured => false,
        };
    }

    pub fn isGateway(self: LoginKind) bool {
        return switch (self) {
            .vercel_login, .gateway_slot => true,
            .codex, .google_subscription, .grok, .gemini_api_key, .configured => false,
        };
    }
};

pub const CatalogState = enum {
    idle,
    loading,
    disk_copy,
    live,
    failed,

    pub fn isAvailable(self: CatalogState) bool {
        return switch (self) {
            .disk_copy, .live => true,
            .idle, .loading, .failed => false,
        };
    }
};

pub const SlotHealth = enum { ready, paused, needs_sign_in, unavailable };

pub const BlockReason = enum { paused, needs_sign_in, unavailable, catalog_unavailable };

pub const SlotView = struct {
    kind: LoginKind,
    health: SlotHealth,
    catalog_state: CatalogState,
};

pub const CatalogView = struct {
    models: []const []const u8 = &.{},

    pub fn contains(self: CatalogView, id: []const u8) bool {
        return self.find(id) != null;
    }

    /// Returns the stored slice in `models` equal to `id`, or null.
    pub fn find(self: CatalogView, id: []const u8) ?[]const u8 {
        for (self.models) |entry| {
            if (std.mem.eql(u8, entry, id)) return entry;
        }
        return null;
    }
};

pub const ResolveInput = struct {
    model: []const u8,
    slots: []const SlotView,
    catalogs: []const CatalogView,
    /// When non-null, only slot index `idx` with bit `1 << idx` set is eligible.
    explicit_provider_mask: ?u64 = null,
};

/// Result of `resolve`. Returned slices in `.selected` borrow directly from the
/// caller's `ResolveInput.catalogs` buffers.
pub const Resolution = union(enum) {
    selected: struct {
        login_index: u8,
        wire_model: []const u8,
        canonical_model: []const u8,
    },
    wait_catalog: struct {
        blocking_mask: u64,
    },
    blocked: struct {
        login_index: u8,
        reason: BlockReason,
        alt_count: u8,
        alts: [max_alternatives]u8,
    },
    not_found,
};

/// One deduplicated row returned by `dedupUnion`. Both slices borrow directly
/// from the caller's `catalogs` buffers.
pub const DedupEntry = struct {
    canonical_model: []const u8,
    wire_model: []const u8,
    login_index: u8,
};

pub const AliasRule = alias.Rule;
pub const alias_rules = alias.rules;
pub const aliasRuleFor = alias.ruleFor;
pub const matchCatalog = alias.matchCatalog;
pub const matchesSubscriptionPrefix = alias.matchesSubscriptionPrefix;

pub const defaultTier = order.defaultTier;
pub const defaultInsertIndex = order.defaultInsertIndex;
pub const defaultLoginIndex = order.defaultLoginIndex;

pub fn resolve(input: ResolveInput) Resolution {
    if (input.model.len == 0) return .not_found;
    const count = boundedCount(input.slots.len, input.catalogs.len);
    const slots = input.slots[0..count];
    const catalogs = input.catalogs[0..count];
    var blocking_mask: u64 = 0;

    for (slots, 0..) |slot, idx| {
        if (!isEligible(input.explicit_provider_mask, idx)) continue;
        switch (slot.catalog_state) {
            .disk_copy, .live => {
                const wire = alias.matchCatalog(slot.kind, catalogs[idx], input.model) orelse continue;
                if (blocking_mask != 0) return .{ .wait_catalog = .{ .blocking_mask = blocking_mask } };
                const login_index: u8 = @intCast(idx);
                if (blockReasonForHealth(slot.health)) |reason| {
                    return makeBlocked(login_index, reason, input.model, slots, catalogs, input.explicit_provider_mask);
                }
                const canonical = canonicalModelFor(slot.kind, wire, slots, catalogs, input.explicit_provider_mask);
                return .{ .selected = .{
                    .login_index = login_index,
                    .wire_model = wire,
                    .canonical_model = canonical,
                } };
            },
            .loading => {
                if (alias.matchesSubscriptionPrefix(slot.kind, input.model)) {
                    blocking_mask |= slotBit(idx);
                }
            },
            .failed => {
                if (!alias.matchesSubscriptionPrefix(slot.kind, input.model)) continue;
                if (blocking_mask != 0) return .{ .wait_catalog = .{ .blocking_mask = blocking_mask } };
                const login_index: u8 = @intCast(idx);
                const reason: BlockReason = switch (slot.health) {
                    .ready, .unavailable => .catalog_unavailable,
                    .paused => .paused,
                    .needs_sign_in => .needs_sign_in,
                };
                return makeBlocked(login_index, reason, input.model, slots, catalogs, input.explicit_provider_mask);
            },
            .idle => {},
        }
    }

    if (blocking_mask != 0) return .{ .wait_catalog = .{ .blocking_mask = blocking_mask } };
    return .not_found;
}

/// Builds the deduplicated union of models across available catalogs in priority
/// order without allocating. Keeps the Gateway-prefixed canonical ID whenever
/// both a Gateway slot and a direct subscription list the same model, and the
/// bare ID when only the subscription lists it.
pub fn dedupUnion(slots: []const SlotView, catalogs: []const CatalogView, out: []DedupEntry) usize {
    if (out.len == 0) return 0;
    const count = boundedCount(slots.len, catalogs.len);
    const active_slots = slots[0..count];
    const active_catalogs = catalogs[0..count];
    var written: usize = 0;

    for (active_slots, 0..) |slot, idx| {
        if (!slot.catalog_state.isAvailable()) continue;
        const login_index: u8 = @intCast(idx);
        for (active_catalogs[idx].models) |entry| {
            if (entry.len == 0) continue;
            const canonical = canonicalModelFor(slot.kind, entry, active_slots, active_catalogs, null);
            if (containsCanonical(out[0..written], canonical)) continue;
            out[written] = .{
                .canonical_model = canonical,
                .wire_model = entry,
                .login_index = login_index,
            };
            written += 1;
            if (written == out.len) return written;
        }
    }
    return written;
}

/// Writes up to `min(out.len, max_alternatives)` eligible `.ready` slot indices
/// other than `failed_idx` whose available catalog confirms `model`.
pub fn alternativesAfterFailure(
    failed_idx: u8,
    model: []const u8,
    slots: []const SlotView,
    catalogs: []const CatalogView,
    explicit_provider_mask: ?u64,
    out: []u8,
) u8 {
    if (model.len == 0 or out.len == 0) return 0;
    const count = boundedCount(slots.len, catalogs.len);
    const limit = @min(out.len, max_alternatives);
    var written: u8 = 0;
    for (slots[0..count], 0..) |slot, idx| {
        if (idx == failed_idx) continue;
        if (!isEligible(explicit_provider_mask, idx)) continue;
        if (slot.health != .ready or !slot.catalog_state.isAvailable()) continue;
        if (alias.matchCatalog(slot.kind, catalogs[idx], model) == null) continue;
        out[written] = @intCast(idx);
        written += 1;
        if (written == limit) break;
    }
    return written;
}

/// Shows the `· <login>` badge in the default status line only when enabled,
/// more than one login is connected, and the active login is not the default.
pub fn showStatusLineLogin(login_count: usize, active_index: usize, default_index: usize, enabled: bool) bool {
    return enabled and login_count > 1 and active_index < login_count and active_index != default_index;
}

fn boundedCount(slots_len: usize, catalogs_len: usize) usize {
    return @min(slots_len, @min(catalogs_len, max_logins));
}

fn slotBit(idx: usize) u64 {
    return @as(u64, 1) << @as(u6, @intCast(idx));
}

fn isEligible(mask: ?u64, idx: usize) bool {
    const allowed = mask orelse return true;
    return (allowed & slotBit(idx)) != 0;
}

fn blockReasonForHealth(health: SlotHealth) ?BlockReason {
    return switch (health) {
        .ready => null,
        .paused => .paused,
        .needs_sign_in => .needs_sign_in,
        .unavailable => .unavailable,
    };
}

fn makeBlocked(
    login_index: u8,
    reason: BlockReason,
    model: []const u8,
    slots: []const SlotView,
    catalogs: []const CatalogView,
    explicit_provider_mask: ?u64,
) Resolution {
    var alts: [max_alternatives]u8 = @splat(0);
    const alt_count = alternativesAfterFailure(login_index, model, slots, catalogs, explicit_provider_mask, &alts);
    return .{ .blocked = .{
        .login_index = login_index,
        .reason = reason,
        .alt_count = alt_count,
        .alts = alts,
    } };
}

fn canonicalModelFor(
    winner_kind: LoginKind,
    wire_model: []const u8,
    slots: []const SlotView,
    catalogs: []const CatalogView,
    explicit_provider_mask: ?u64,
) []const u8 {
    if (!winner_kind.isDirectSubscription()) return wire_model;
    for (slots, 0..) |slot, idx| {
        if (!isEligible(explicit_provider_mask, idx)) continue;
        if (!slot.kind.isGateway() or !slot.catalog_state.isAvailable()) continue;
        if (alias.findGatewayPrefixedFor(winner_kind, catalogs[idx], wire_model)) |prefixed| {
            return prefixed;
        }
    }
    return wire_model;
}

fn containsCanonical(entries: []const DedupEntry, canonical: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.canonical_model, canonical)) return true;
    }
    return false;
}

test "resolve prefers earlier direct subscription and keeps gateway canonical id" {
    const slots = [_]SlotView{
        .{ .kind = .codex, .health = .ready, .catalog_state = .live },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const catalogs = [_]CatalogView{
        .{ .models = &.{"gpt-5.4"} },
        .{ .models = &.{ "openai/gpt-5.4", "openai/o3" } },
    };

    for ([_][]const u8{ "openai/gpt-5.4", "gpt-5.4" }) |query| {
        const res = resolve(.{ .model = query, .slots = &slots, .catalogs = &catalogs });
        try std.testing.expectEqual(@as(u8, 0), res.selected.login_index);
        try std.testing.expectEqualStrings("gpt-5.4", res.selected.wire_model);
        try std.testing.expectEqualStrings("openai/gpt-5.4", res.selected.canonical_model);
    }

    // Without an eligible Gateway listing the model, canonical ID stays bare.
    const codex_only = resolve(.{
        .model = "openai/gpt-5.4",
        .slots = &slots,
        .catalogs = &catalogs,
        .explicit_provider_mask = 1 << 0,
    });
    try std.testing.expectEqual(@as(u8, 0), codex_only.selected.login_index);
    try std.testing.expectEqualStrings("gpt-5.4", codex_only.selected.wire_model);
    try std.testing.expectEqualStrings("gpt-5.4", codex_only.selected.canonical_model);

    // Non-rewritten openai/o3 goes straight to team-a even if codex lists bare o3.
    const catalogs_with_o3 = [_]CatalogView{
        .{ .models = &.{ "gpt-5.4", "o3" } },
        .{ .models = &.{ "openai/gpt-5.4", "openai/o3" } },
    };
    const o3 = resolve(.{ .model = "openai/o3", .slots = &slots, .catalogs = &catalogs_with_o3 });
    try std.testing.expectEqual(@as(u8, 1), o3.selected.login_index);
    try std.testing.expectEqualStrings("openai/o3", o3.selected.wire_model);
    try std.testing.expectEqualStrings("openai/o3", o3.selected.canonical_model);
}

test "resolve never silently skips an unhealthy matching slot" {
    const cases = [_]struct { health: SlotHealth, reason: BlockReason }{
        .{ .health = .paused, .reason = .paused },
        .{ .health = .needs_sign_in, .reason = .needs_sign_in },
        .{ .health = .unavailable, .reason = .unavailable },
    };
    const catalogs = [_]CatalogView{
        .{ .models = &.{"gpt-5.4"} },
        .{ .models = &.{"openai/gpt-5.4"} },
        .{ .models = &.{"openai/gpt-5.4"} },
    };
    for (cases) |case| {
        const slots = [_]SlotView{
            .{ .kind = .codex, .health = case.health, .catalog_state = .disk_copy },
            .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
            .{ .kind = .vercel_login, .health = .paused, .catalog_state = .live },
        };
        const res = resolve(.{ .model = "gpt-5.4", .slots = &slots, .catalogs = &catalogs });
        try std.testing.expectEqual(@as(u8, 0), res.blocked.login_index);
        try std.testing.expectEqual(case.reason, res.blocked.reason);
        try std.testing.expectEqualSlices(u8, &.{1}, res.blocked.alts[0..res.blocked.alt_count]);
    }
}

test "resolve waits on loading subscription only for matching maker prefix" {
    const slots = [_]SlotView{
        .{ .kind = .codex, .health = .ready, .catalog_state = .loading },
        .{ .kind = .google_subscription, .health = .ready, .catalog_state = .loading },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const catalogs = [_]CatalogView{
        .{},
        .{},
        .{ .models = &.{ "openai/gpt-5.4", "google/gemini-2.5-pro", "anthropic/claude-opus-4.5" } },
    };

    const gpt = resolve(.{ .model = "openai/gpt-5.4", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u64, 1 << 0), gpt.wait_catalog.blocking_mask);

    const gemini = resolve(.{ .model = "gemini-2.5-pro", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u64, 1 << 1), gemini.wait_catalog.blocking_mask);

    const claude = resolve(.{ .model = "anthropic/claude-opus-4.5", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 2), claude.selected.login_index);

    // Explicit --provider team-a bypasses the loading codex subscription.
    const explicit_gw = resolve(.{
        .model = "openai/gpt-5.4",
        .slots = &slots,
        .catalogs = &catalogs,
        .explicit_provider_mask = 1 << 2,
    });
    try std.testing.expectEqual(@as(u8, 2), explicit_gw.selected.login_index);

    // Two earlier loading subscriptions for the same prefix are both recorded.
    const two_codex = [_]SlotView{
        .{ .kind = .codex, .health = .ready, .catalog_state = .loading },
        .{ .kind = .codex, .health = .ready, .catalog_state = .loading },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const both = resolve(.{ .model = "gpt-5.4", .slots = &two_codex, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u64, (1 << 0) | (1 << 1)), both.wait_catalog.blocking_mask);
}

test "resolve blocks instead of billing gateway when matching subscription catalog failed" {
    const catalogs = [_]CatalogView{
        .{},
        .{ .models = &.{ "openai/gpt-5.4", "anthropic/claude-opus-4.5" } },
    };
    const ready_failed = [_]SlotView{
        .{ .kind = .codex, .health = .ready, .catalog_state = .failed },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const blocked = resolve(.{ .model = "openai/gpt-5.4", .slots = &ready_failed, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 0), blocked.blocked.login_index);
    try std.testing.expectEqual(BlockReason.catalog_unavailable, blocked.blocked.reason);
    try std.testing.expectEqualSlices(u8, &.{1}, blocked.blocked.alts[0..blocked.blocked.alt_count]);

    const sign_in_failed = [_]SlotView{
        .{ .kind = .codex, .health = .needs_sign_in, .catalog_state = .failed },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const needs_auth = resolve(.{ .model = "gpt-5.4", .slots = &sign_in_failed, .catalogs = &catalogs });
    try std.testing.expectEqual(BlockReason.needs_sign_in, needs_auth.blocked.reason);

    // Non-matching prefix ignores failed codex and selects team-a.
    const claude = resolve(.{ .model = "anthropic/claude-opus-4.5", .slots = &ready_failed, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 1), claude.selected.login_index);

    // Explicit --provider codex strips team-a from offered alternatives.
    const masked = resolve(.{
        .model = "openai/gpt-5.4",
        .slots = &ready_failed,
        .catalogs = &catalogs,
        .explicit_provider_mask = 1 << 0,
    });
    try std.testing.expectEqual(@as(u8, 0), masked.blocked.alt_count);
}

test "resolve picks earlier vercel team for shared models and later team only for exclusives" {
    const slots = [_]SlotView{
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const catalogs = [_]CatalogView{
        .{ .models = &.{"anthropic/claude-opus-4.5"} },
        .{ .models = &.{ "anthropic/claude-opus-4.5", "anthropic/claude-exclusive" } },
    };

    const shared = resolve(.{ .model = "anthropic/claude-opus-4.5", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 0), shared.selected.login_index);

    const exclusive = resolve(.{ .model = "anthropic/claude-exclusive", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 1), exclusive.selected.login_index);

    const missing = resolve(.{ .model = "anthropic/unknown", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(Resolution.not_found, missing);

    // Unhealthy earlier team blocks rather than silently billing team-b.
    const paused_a = [_]SlotView{
        .{ .kind = .vercel_login, .health = .paused, .catalog_state = .live },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const blocked = resolve(.{ .model = "anthropic/claude-opus-4.5", .slots = &paused_a, .catalogs = &catalogs });
    try std.testing.expectEqual(@as(u8, 0), blocked.blocked.login_index);
    try std.testing.expectEqualSlices(u8, &.{1}, blocked.blocked.alts[0..blocked.blocked.alt_count]);
}

test "resolve caps at 64 slots and accepts the 63rd bit mask" {
    var slots: [max_logins + 2]SlotView = @splat(.{ .kind = .configured, .health = .ready, .catalog_state = .idle });
    var catalogs: [max_logins + 2]CatalogView = @splat(.{});
    slots[63] = .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live };
    catalogs[63] = .{ .models = &.{"anthropic/claude-opus-4.5"} };
    slots[64] = .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live };
    catalogs[64] = .{ .models = &.{"anthropic/beyond-cap"} };

    const last = resolve(.{
        .model = "anthropic/claude-opus-4.5",
        .slots = &slots,
        .catalogs = &catalogs,
        .explicit_provider_mask = @as(u64, 1) << 63,
    });
    try std.testing.expectEqual(@as(u8, 63), last.selected.login_index);

    const beyond = resolve(.{ .model = "anthropic/beyond-cap", .slots = &slots, .catalogs = &catalogs });
    try std.testing.expectEqual(Resolution.not_found, beyond);
    try std.testing.expectEqual(Resolution.not_found, resolve(.{ .model = "", .slots = &slots, .catalogs = &catalogs }));
}

test "dedup union keeps gateway canonical ids, bare subscription-only ids, and priority order" {
    const slots = [_]SlotView{
        .{ .kind = .codex, .health = .paused, .catalog_state = .disk_copy },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
        .{ .kind = .vercel_login, .health = .ready, .catalog_state = .live },
    };
    const catalogs = [_]CatalogView{
        .{ .models = &.{ "gpt-5.4", "gpt-5.3-codex", "gpt-5.4" } },
        .{ .models = &.{ "anthropic/claude-opus-4.5", "openai/gpt-5.4" } },
        .{ .models = &.{ "anthropic/claude-opus-4.5", "anthropic/claude-exclusive" } },
    };

    var out: [8]DedupEntry = undefined;
    const count = dedupUnion(&slots, &catalogs, &out);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqualStrings("openai/gpt-5.4", out[0].canonical_model);
    try std.testing.expectEqualStrings("gpt-5.4", out[0].wire_model);
    try std.testing.expectEqual(@as(u8, 0), out[0].login_index);
    try std.testing.expectEqualStrings("gpt-5.3-codex", out[1].canonical_model);
    try std.testing.expectEqualStrings("gpt-5.3-codex", out[1].wire_model);
    try std.testing.expectEqual(@as(u8, 0), out[1].login_index);
    try std.testing.expectEqualStrings("anthropic/claude-opus-4.5", out[2].canonical_model);
    try std.testing.expectEqual(@as(u8, 1), out[2].login_index);
    try std.testing.expectEqualStrings("anthropic/claude-exclusive", out[3].canonical_model);
    try std.testing.expectEqual(@as(u8, 2), out[3].login_index);

    // Caller buffer truncation is bounded cleanly.
    var tiny: [2]DedupEntry = undefined;
    try std.testing.expectEqual(@as(usize, 2), dedupUnion(&slots, &catalogs, &tiny));
}

test "alternatives after failure caps at max_alternatives and excludes failed slot" {
    var slots: [12]SlotView = @splat(.{ .kind = .vercel_login, .health = .ready, .catalog_state = .live });
    const catalogs: [12]CatalogView = @splat(.{ .models = &.{"openai/gpt-5.4"} });
    slots[3].health = .paused;

    var out: [12]u8 = @splat(0);
    const n = alternativesAfterFailure(1, "gpt-5.4", &slots, &catalogs, null, &out);
    try std.testing.expectEqual(@as(u8, max_alternatives), n);
    try std.testing.expectEqualSlices(u8, &.{ 0, 2, 4, 5, 6, 7, 8, 9 }, out[0..n]);
}

test "status line login badge displays only for enabled multi-login non-default slots" {
    try std.testing.expect(!showStatusLineLogin(0, 0, 0, true));
    try std.testing.expect(!showStatusLineLogin(1, 0, 0, true));
    try std.testing.expect(!showStatusLineLogin(2, 1, 1, true));
    try std.testing.expect(showStatusLineLogin(2, 0, 1, true));
    try std.testing.expect(!showStatusLineLogin(2, 0, 1, false));
    try std.testing.expect(!showStatusLineLogin(2, 2, 1, true));
}
