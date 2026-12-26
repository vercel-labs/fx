//! Default ordering and default-login derivation for the ordered `logins` list.
//!
//! Default tiers put direct subscriptions first, Vercel/Gateway logins next,
//! metered Gemini API keys after Gateway so adding one does not override the
//! default Vercel team, and custom configured connections last.

const std = @import("std");
const routing = @import("routing.zig");

const LoginKind = routing.LoginKind;
const SlotView = routing.SlotView;

pub fn defaultTier(kind: LoginKind) u8 {
    return switch (kind) {
        .codex, .google_subscription, .grok => 0,
        .vercel_login, .gateway_slot => 1,
        .gemini_api_key => 2,
        .configured => 3,
    };
}

/// Index at which a newly connected login of `kind` belongs in `slots`.
/// Places a new login right after existing logins of the same tier (so adding
/// `team-b` never jumps ahead of `team-a`), or before the first higher tier.
pub fn defaultInsertIndex(slots: []const SlotView, kind: LoginKind) usize {
    const tier = defaultTier(kind);
    var last_same_tier: ?usize = null;
    var first_higher_tier: ?usize = null;
    for (slots, 0..) |slot, idx| {
        const slot_tier = defaultTier(slot.kind);
        if (slot_tier == tier) {
            last_same_tier = idx + 1;
        } else if (slot_tier > tier and first_higher_tier == null) {
            first_higher_tier = idx;
        }
    }
    return last_same_tier orelse first_higher_tier orelse slots.len;
}

/// Derived default login used to hide redundant status-line badges: the first
/// `.vercel_login` or `.gateway_slot`, else `0`.
pub fn defaultLoginIndex(slots: []const SlotView) usize {
    for (slots, 0..) |slot, idx| {
        if (slot.kind.isGateway()) return idx;
    }
    return 0;
}

fn readySlot(kind: LoginKind) SlotView {
    return .{ .kind = kind, .health = .ready, .catalog_state = .live };
}

test "default tiers place direct subscriptions, gateway, gemini api key, then configured" {
    try std.testing.expectEqual(@as(u8, 0), defaultTier(.codex));
    try std.testing.expectEqual(@as(u8, 0), defaultTier(.google_subscription));
    try std.testing.expectEqual(@as(u8, 0), defaultTier(.grok));
    try std.testing.expectEqual(@as(u8, 1), defaultTier(.vercel_login));
    try std.testing.expectEqual(@as(u8, 1), defaultTier(.gateway_slot));
    try std.testing.expectEqual(@as(u8, 2), defaultTier(.gemini_api_key));
    try std.testing.expectEqual(@as(u8, 3), defaultTier(.configured));
}

test "default insert index groups by tier and appends after existing peers" {
    const empty: []const SlotView = &.{};
    try std.testing.expectEqual(@as(usize, 0), defaultInsertIndex(empty, .vercel_login));

    const sorted = [_]SlotView{
        readySlot(.codex),
        readySlot(.vercel_login),
        readySlot(.configured),
    };
    try std.testing.expectEqual(@as(usize, 1), defaultInsertIndex(&sorted, .grok));
    try std.testing.expectEqual(@as(usize, 2), defaultInsertIndex(&sorted, .vercel_login));
    try std.testing.expectEqual(@as(usize, 2), defaultInsertIndex(&sorted, .gemini_api_key));
    try std.testing.expectEqual(@as(usize, 3), defaultInsertIndex(&sorted, .configured));

    const gateway_first = [_]SlotView{
        readySlot(.vercel_login),
        readySlot(.configured),
    };
    try std.testing.expectEqual(@as(usize, 0), defaultInsertIndex(&gateway_first, .codex));

    // When the user moved team-a ahead of codex, another subscription joins after codex.
    const reordered = [_]SlotView{
        readySlot(.vercel_login),
        readySlot(.codex),
    };
    try std.testing.expectEqual(@as(usize, 2), defaultInsertIndex(&reordered, .google_subscription));
    try std.testing.expectEqual(@as(usize, 1), defaultInsertIndex(&reordered, .vercel_login));
}

test "default login index picks the first gateway slot or zero" {
    const empty: []const SlotView = &.{};
    try std.testing.expectEqual(@as(usize, 0), defaultLoginIndex(empty));

    const subs_only = [_]SlotView{ readySlot(.codex), readySlot(.grok) };
    try std.testing.expectEqual(@as(usize, 0), defaultLoginIndex(&subs_only));

    const mixed = [_]SlotView{ readySlot(.codex), readySlot(.vercel_login), readySlot(.gateway_slot) };
    try std.testing.expectEqual(@as(usize, 1), defaultLoginIndex(&mixed));

    const slot_only = [_]SlotView{ readySlot(.configured), readySlot(.gateway_slot) };
    try std.testing.expectEqual(@as(usize, 1), defaultLoginIndex(&slot_only));
}
