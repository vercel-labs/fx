//! Fuzz target `routing_and_logins_config` (`tests/fuzz/targets.json`).
//! Lives beside `login_ref.zig` and imports `src/core/routing/routing.zig`
//! through its front door so `src/core/routing/` imports only `std`
//! (`scripts/check-routing-boundary.sh`).

const std = @import("std");
const routing = @import("../routing/routing.zig");
const login_ref = @import("login_ref.zig");

const testing = std.testing;

const routing_fuzz_buffer_bytes: usize = 2048;
const max_fuzz_slots: usize = 8;
const max_models_per_slot: usize = 6;

const model_pool = [_][]const u8{
    "gpt-5.4",
    "openai/gpt-5.4",
    "gpt-5.3-codex",
    "openai/o3",
    "o3",
    "gemini-2.5-pro",
    "google/gemini-2.5-pro",
    "google/gemma-3",
    "grok-4",
    "xai/grok-4",
    "xai/aurora",
    "anthropic/claude-opus-4.5",
    "anthropic/claude-exclusive",
    "openai/gpt-",
    "gpt-",
    "",
};

const all_kinds = [_]routing.LoginKind{
    .codex,
    .google_subscription,
    .grok,
    .vercel_login,
    .gateway_slot,
    .gemini_api_key,
    .configured,
};

const all_health = [_]routing.SlotHealth{ .ready, .paused, .needs_sign_in, .unavailable };
const all_catalog_states = [_]routing.CatalogState{ .idle, .loading, .disk_copy, .live, .failed };

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn nextByte(self: *Cursor) u8 {
        if (self.pos >= self.bytes.len) return 0;
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn nextSlice(self: *Cursor, max_len: usize) []const u8 {
        const len = @min(@as(usize, self.nextByte()), max_len);
        const avail = self.bytes.len - self.pos;
        const take = @min(len, avail);
        const slice = self.bytes[self.pos..][0..take];
        self.pos += take;
        return slice;
    }

    fn nextModel(self: *Cursor) []const u8 {
        const sel = self.nextByte();
        if (sel < model_pool.len) return model_pool[sel];
        return self.nextSlice(48);
    }
};

fn slotEligible(mask: ?u64, idx: usize) bool {
    const allowed = mask orelse return true;
    return (allowed & (@as(u64, 1) << @as(u6, @intCast(idx)))) != 0;
}

fn checkLoginRefConfig(cursor: *Cursor) !void {
    const count = cursor.nextByte() % (max_fuzz_slots + 1);
    var parsed_refs: [max_fuzz_slots]login_ref.LoginRef = undefined;
    var parsed_len: usize = 0;
    var fmt_buf: [login_ref.max_login_id_bytes]u8 = undefined;
    var label_buf: [512]u8 = undefined;
    const meta: login_ref.DisplayMeta = .{ .team_slug = "team-a", .team_id = "personal", .account_suffix = "acct-1" };

    for (0..count) |_| {
        const raw = cursor.nextSlice(login_ref.max_login_id_bytes + 8);
        const parsed: login_ref.ParseError!login_ref.LoginRef = login_ref.LoginRef.parse(raw);
        const ref = parsed catch continue;
        const formatted: login_ref.FormatError![]const u8 = ref.format(&fmt_buf);
        try testing.expectEqualStrings(raw, try formatted);
        const label = try ref.displayLabel(meta, &label_buf);
        for (label) |byte| try testing.expect(byte >= 0x20 and byte <= 0x7e);
        if (ref == .gateway_slot) {
            const gs: login_ref.GatewaySlot = ref.gateway_slot;
            try testing.expect(gs.wireName().len > 0 and gs.displayName().len > 0);
        }
        if (ref == .configured) {
            const cs: login_ref.ConfiguredSlot = ref.configured;
            const rebuilt = try login_ref.ConfiguredSlot.fromSlice(cs.slice());
            try testing.expectEqualStrings(cs.slice(), rebuilt.slice());
        }
        for (parsed_refs[0..parsed_len]) |prev| {
            if (prev.eql(ref)) try testing.expectEqual(prev.hash(), ref.hash());
        }
        parsed_refs[parsed_len] = ref;
        parsed_len += 1;
    }
}

fn checkResolution(input: routing.ResolveInput, res: routing.Resolution) !void {
    const slots = input.slots;
    const catalogs = input.catalogs;
    const mask = input.explicit_provider_mask;
    const model = input.model;

    switch (res) {
        .selected => |sel| {
            try testing.expect(model.len > 0);
            try testing.expect(sel.login_index < slots.len);
            try testing.expect(slotEligible(mask, sel.login_index));
            try testing.expectEqual(routing.SlotHealth.ready, slots[sel.login_index].health);
            try testing.expect(slots[sel.login_index].catalog_state.isAvailable());
            try testing.expect(catalogs[sel.login_index].contains(sel.wire_model));
            try testing.expect(sel.canonical_model.len > 0);
            for (0..sel.login_index) |earlier| {
                if (!slotEligible(mask, earlier)) continue;
                if (slots[earlier].catalog_state.isAvailable()) {
                    try testing.expect(routing.matchCatalog(slots[earlier].kind, catalogs[earlier], model) == null);
                } else if (slots[earlier].catalog_state == .loading or slots[earlier].catalog_state == .failed) {
                    try testing.expect(!routing.matchesSubscriptionPrefix(slots[earlier].kind, model));
                }
            }
        },
        .wait_catalog => |wait| {
            try testing.expect(wait.blocking_mask != 0);
            var first_blocker: ?usize = null;
            for (0..slots.len) |idx| {
                const bit = @as(u64, 1) << @as(u6, @intCast(idx));
                if ((wait.blocking_mask & bit) != 0) {
                    if (first_blocker == null) first_blocker = idx;
                    try testing.expect(slotEligible(mask, idx));
                    try testing.expectEqual(routing.CatalogState.loading, slots[idx].catalog_state);
                    try testing.expect(routing.matchesSubscriptionPrefix(slots[idx].kind, model));
                }
            }
            const upper_mask = if (slots.len == 64) 0 else (~@as(u64, 0)) << @as(u6, @intCast(slots.len));
            try testing.expectEqual(@as(u64, 0), wait.blocking_mask & upper_mask);
            for (0..first_blocker.?) |earlier| {
                if (!slotEligible(mask, earlier)) continue;
                if (slots[earlier].catalog_state.isAvailable()) {
                    try testing.expect(routing.matchCatalog(slots[earlier].kind, catalogs[earlier], model) == null);
                } else if (slots[earlier].catalog_state == .failed) {
                    try testing.expect(!routing.matchesSubscriptionPrefix(slots[earlier].kind, model));
                }
            }
        },
        .blocked => |blk| {
            const reason: routing.BlockReason = blk.reason;
            try testing.expect(blk.login_index < slots.len);
            try testing.expect(slotEligible(mask, blk.login_index));
            try testing.expect(blk.alt_count <= routing.max_alternatives);
            for (0..blk.alt_count) |i| {
                const alt = blk.alts[i];
                try testing.expect(alt < slots.len);
                try testing.expect(alt != blk.login_index);
                try testing.expect(slotEligible(mask, alt));
                try testing.expectEqual(routing.SlotHealth.ready, slots[alt].health);
                try testing.expect(slots[alt].catalog_state.isAvailable());
                try testing.expect(routing.matchCatalog(slots[alt].kind, catalogs[alt], model) != null);
                if (i > 0) try testing.expect(blk.alts[i - 1] < alt);
            }
            if (slots[blk.login_index].catalog_state.isAvailable()) {
                try testing.expect(slots[blk.login_index].health != .ready);
                try testing.expect(reason != .catalog_unavailable);
            } else {
                try testing.expectEqual(routing.CatalogState.failed, slots[blk.login_index].catalog_state);
                try testing.expect(routing.matchesSubscriptionPrefix(slots[blk.login_index].kind, model));
            }
        },
        .not_found => {
            if (model.len == 0) return;
            for (0..slots.len) |idx| {
                if (!slotEligible(mask, idx)) continue;
                if (slots[idx].catalog_state.isAvailable()) {
                    try testing.expect(routing.matchCatalog(slots[idx].kind, catalogs[idx], model) == null);
                } else if (slots[idx].catalog_state == .loading or slots[idx].catalog_state == .failed) {
                    try testing.expect(!routing.matchesSubscriptionPrefix(slots[idx].kind, model));
                }
            }
        },
    }
}

fn fuzzRouting(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [routing_fuzz_buffer_bytes]u8 = undefined;
    const data = buf[0..smith.slice(&buf)];
    var cursor: Cursor = .{ .bytes = data };

    try checkLoginRefConfig(&cursor);

    const slot_count = cursor.nextByte() % (max_fuzz_slots + 1);
    var slots_storage: [max_fuzz_slots]routing.SlotView = undefined;
    var model_storage: [max_fuzz_slots][max_models_per_slot][]const u8 = undefined;
    var catalogs_storage: [max_fuzz_slots]routing.CatalogView = undefined;

    for (0..slot_count) |idx| {
        const kind = all_kinds[cursor.nextByte() % all_kinds.len];
        const health = all_health[cursor.nextByte() % all_health.len];
        const cat_state = all_catalog_states[cursor.nextByte() % all_catalog_states.len];
        slots_storage[idx] = .{ .kind = kind, .health = health, .catalog_state = cat_state };

        const m_count = cursor.nextByte() % (max_models_per_slot + 1);
        for (0..m_count) |m_idx| {
            model_storage[idx][m_idx] = cursor.nextModel();
        }
        catalogs_storage[idx] = .{ .models = model_storage[idx][0..m_count] };
    }

    const slots = slots_storage[0..slot_count];
    const catalogs = catalogs_storage[0..slot_count];
    const use_mask = (cursor.nextByte() & 1) != 0;
    const mask: ?u64 = if (use_mask) @as(u64, cursor.nextByte()) else null;
    const query = cursor.nextModel();

    const input: routing.ResolveInput = .{
        .model = query,
        .slots = slots,
        .catalogs = catalogs,
        .explicit_provider_mask = mask,
    };
    try checkResolution(input, routing.resolve(input));

    var dedup_out: [max_fuzz_slots * max_models_per_slot]routing.DedupEntry = undefined;
    const dedup_cap = cursor.nextByte() % (dedup_out.len + 1);
    const dedup_len = routing.dedupUnion(slots, catalogs, dedup_out[0..dedup_cap]);
    try testing.expect(dedup_len <= dedup_cap);
    for (dedup_out[0..dedup_len], 0..) |entry, i| {
        try testing.expect(entry.login_index < slot_count);
        try testing.expect(slots[entry.login_index].catalog_state.isAvailable());
        try testing.expect(catalogs[entry.login_index].contains(entry.wire_model));
        try testing.expect(entry.canonical_model.len > 0);
        if (i > 0) try testing.expect(dedup_out[i - 1].login_index <= entry.login_index);
        for (0..i) |prev| {
            try testing.expect(!std.mem.eql(u8, dedup_out[prev].canonical_model, entry.canonical_model));
        }
    }

    const failed_idx = cursor.nextByte();
    const alt_cap = cursor.nextByte() % 11;
    var alt_buf: [10]u8 = @splat(0);
    const alt_len = routing.alternativesAfterFailure(failed_idx, query, slots, catalogs, mask, alt_buf[0..alt_cap]);
    try testing.expect(alt_len <= @min(alt_cap, routing.max_alternatives));
    for (0..alt_len) |i| {
        try testing.expect(alt_buf[i] != failed_idx);
        try testing.expect(alt_buf[i] < slot_count);
        if (i > 0) try testing.expect(alt_buf[i - 1] < alt_buf[i]);
    }

    const probe_kind = all_kinds[cursor.nextByte() % all_kinds.len];
    try testing.expect(routing.defaultTier(probe_kind) <= 3);
    try testing.expect(routing.defaultInsertIndex(slots, probe_kind) <= slot_count);
    const default_idx = routing.defaultLoginIndex(slots);
    try testing.expect(if (slot_count == 0) default_idx == 0 else default_idx < slot_count);
    const active_idx = cursor.nextByte() % (max_fuzz_slots + 2);
    const enabled = (cursor.nextByte() & 1) != 0;
    try testing.expectEqual(
        enabled and slot_count > 1 and active_idx < slot_count and active_idx != default_idx,
        routing.showStatusLineLogin(slot_count, active_idx, default_idx, enabled),
    );
    const rule: ?routing.AliasRule = routing.aliasRuleFor(probe_kind);
    try testing.expectEqual(probe_kind.isDirectSubscription(), rule != null);
    try testing.expect(!(probe_kind.isDirectSubscription() and probe_kind.isGateway()));
    try testing.expectEqual(@as(usize, 3), routing.alias_rules.len);
    try testing.expect(max_fuzz_slots <= routing.max_logins);
}

test "routing resolution, dedup union, and login refs keep their invariants on fuzzed input" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = fuzz_seed.slices(.{
        "",
        // 2 login refs ("codex", "vercel:acct-1.team-a"), 2 slots, query "openai/gpt-5.4".
        "\x02\x05codex\x14vercel:acct-1.team-a\x02\x00\x00\x03\x01\x00\x03\x00\x03\x01\x01\x00\x01",
        // Loading codex ahead of team-a with openai/gpt-5.4.
        "\x00\x02\x00\x00\x01\x00\x03\x00\x03\x01\x01\x00\x01",
        // Paused codex ahead of team-a and team-b with gpt-5.4.
        "\x00\x03\x00\x01\x02\x01\x00\x03\x00\x03\x01\x01\x03\x00\x03\x02\x0b\x0c\x00\x00",
        // Failed codex ahead of team-a with explicit mask selecting team-a.
        "\x00\x02\x00\x00\x04\x00\x03\x00\x03\x01\x01\x01\x02\x01",
    });
    try fuzz_seed.expectSeedsReadWhole({}, fuzzRouting, &seeds);
    try testing.fuzz({}, fuzzRouting, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").routing_and_logins_config.*),
    });
}

test "every saved input of the routing_and_logins_config fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").routing_and_logins_config, routing_fuzz_buffer_bytes);
}
