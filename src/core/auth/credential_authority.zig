const std = @import("std");
const types = @import("../shared/types.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Full credential identity with no defaulted fields so callers must supply
/// every component explicitly.
const CredentialIdentity = struct {
    source: types.CredentialSource,
    account_id: ?[]const u8,
    grant_id: ?[]const u8,
    team_id: ?[]const u8,

    pub fn eql(self: CredentialIdentity, other: CredentialIdentity) bool {
        return self.source == other.source and
            optEql(self.account_id, other.account_id) and
            optEql(self.grant_id, other.grant_id) and
            optEql(self.team_id, other.team_id);
    }

    pub fn eqlIgnoringGrant(self: CredentialIdentity, other: CredentialIdentity) bool {
        return self.source == other.source and
            optEql(self.account_id, other.account_id) and
            optEql(self.team_id, other.team_id);
    }
};

fn optEql(left: ?[]const u8, right: ?[]const u8) bool {
    const a = left orelse return right == null;
    const b = right orelse return false;
    return std.mem.eql(u8, a, b);
}

fn hashOptional(hash: *Sha256, value: ?[]const u8) void {
    if (value) |bytes| {
        hash.update(&.{1});
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .big);
        hash.update(&len_buf);
        hash.update(bytes);
    } else {
        hash.update(&.{0});
    }
}

pub const Identity = struct {
    bytes: [Sha256.digest_length]u8,

    pub fn eql(self: Identity, other: Identity) bool {
        return std.mem.eql(u8, &self.bytes, &other.bytes);
    }

    pub fn toHex(self: Identity) [Sha256.digest_length * 2]u8 {
        return std.fmt.bytesToHex(self.bytes, .lower);
    }

    pub fn fromHex(hex: []const u8) ?Identity {
        if (hex.len != Sha256.digest_length * 2) return null;
        var bytes: [Sha256.digest_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch return null;
        const canonical = std.fmt.bytesToHex(bytes, .lower);
        if (!std.mem.eql(u8, &canonical, hex)) return null;
        return .{ .bytes = bytes };
    }
};

/// Derives a persistable, non-secret identity for `identity`. Intentionally
/// excludes `grant_id` so routine same-team SSO re-auth preserves prompt-cache
/// affinity (`J-16`).
pub fn deriveFor(identity: CredentialIdentity) ?Identity {
    var hash = Sha256.init(.{});
    hash.update("fx-credential-authority-v2\x00");
    hash.update(@tagName(identity.source));
    switch (identity.source) {
        .fx_login => {
            hash.update("\x00fx\x00");
            hashOptional(&hash, identity.account_id);
            hashOptional(&hash, identity.team_id);
        },
        .chatgpt_subscription,
        .grok_subscription,
        .google_subscription,
        => {
            const account = identity.account_id orelse return null;
            if (account.len == 0) return null;
            hash.update("\x00account\x00");
            hash.update(account);
        },
        .vercel_oidc_token,
        .ai_gateway_api_key,
        .stored_key,
        .gemini_api_key,
        .host_managed,
        .configured,
        => {
            hash.update("\x00slot\x00");
            hashOptional(&hash, identity.team_id);
        },
    }
    var bytes: [Sha256.digest_length]u8 = undefined;
    hash.final(&bytes);
    return .{ .bytes = bytes };
}

/// Derives a persistable, non-secret identity. Delegates to `deriveFor` without
/// grant or team scoping for transitional callers.
pub fn derive(
    source: types.CredentialSource,
    account_id: ?[]const u8,
) ?Identity {
    return deriveFor(.{
        .source = source,
        .account_id = account_id,
        .grant_id = null,
        .team_id = null,
    });
}

/// Derives a deterministic Gateway trace ID (`fxr_` + 32 lowercase hex chars,
/// always matching `[a-z0-9_-]` and 1..64 bytes) when a resumed session's saved
/// authority differs from the current authority (`J-16`).
pub fn deriveScopedSessionId(buf: *[64]u8, base_session_id: []const u8, authority: ?Identity) []const u8 {
    var hash = Sha256.init(.{});
    hash.update("fx-gateway-session-v2\x00");
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(base_session_id.len), .big);
    hash.update(&len_buf);
    hash.update(base_session_id);
    if (authority) |id| {
        hash.update(&.{1});
        hash.update(&id.bytes);
    } else {
        hash.update(&.{0});
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    const prefix = "fxr_";
    const hex_chars = 32;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..hex_chars], hex[0..hex_chars]);
    return buf[0 .. prefix.len + hex_chars];
}

test "credential authority uses account identity for provider subscriptions" {
    const first = derive(.chatgpt_subscription, "acct_1").?;
    const refreshed = derive(.chatgpt_subscription, "acct_1").?;
    const other = derive(.chatgpt_subscription, "acct_2").?;
    try std.testing.expect(first.eql(refreshed));
    try std.testing.expect(!first.eql(other));
    try std.testing.expect(derive(.chatgpt_subscription, null) == null);
    try std.testing.expect(derive(.grok_subscription, "") == null);
    const google_sub_1 = derive(.google_subscription, "1076915035").?;
    const google_sub_2 = derive(.google_subscription, "1076915036").?;
    try std.testing.expect(!google_sub_1.eql(google_sub_2));
    try std.testing.expect(derive(.google_subscription, null) == null);
    try std.testing.expect(derive(.google_subscription, "") == null);
    try std.testing.expect(@sizeOf(Identity) == 32);
    _ = types.CredentialSource;
}

test "credential authority uses non-secret Gateway credential slots" {
    const api_key = derive(.ai_gateway_api_key, null).?;
    const same_slot = derive(.ai_gateway_api_key, "ignored-account").?;
    const stored_key = derive(.stored_key, null).?;
    const gemini_key = derive(.gemini_api_key, null).?;
    const gemini_same_slot = derive(.gemini_api_key, "ignored-account").?;
    try std.testing.expect(api_key.eql(same_slot));
    try std.testing.expect(!api_key.eql(stored_key));
    try std.testing.expect(gemini_key.eql(gemini_same_slot));
    try std.testing.expect(!gemini_key.eql(api_key));
    try std.testing.expect(!gemini_key.eql(stored_key));
    try std.testing.expect(derive(.vercel_oidc_token, null) != null);
    try std.testing.expect(derive(.fx_login, null) != null);
    try std.testing.expect(derive(.host_managed, null) != null);
}

test "CredentialIdentity and deriveFor ignore grant_id while distinguishing account and team" {
    const base: CredentialIdentity = .{
        .source = .fx_login,
        .account_id = "acct_test_1",
        .grant_id = "g0001020304050607",
        .team_id = "team_1",
    };
    const reauthed: CredentialIdentity = .{
        .source = .fx_login,
        .account_id = "acct_test_1",
        .grant_id = "g08090a0b0c0d0e0f",
        .team_id = "team_1",
    };
    const other_team: CredentialIdentity = .{
        .source = .fx_login,
        .account_id = "acct_test_1",
        .grant_id = base.grant_id,
        .team_id = "team_2",
    };
    const other_account: CredentialIdentity = .{
        .source = .fx_login,
        .account_id = "acct_test_2",
        .grant_id = base.grant_id,
        .team_id = "team_1",
    };
    const empty_fx: CredentialIdentity = .{
        .source = .fx_login,
        .account_id = null,
        .grant_id = null,
        .team_id = null,
    };

    try std.testing.expect(base.eql(base));
    try std.testing.expect(!base.eql(reauthed));
    try std.testing.expect(base.eqlIgnoringGrant(reauthed));
    try std.testing.expect(!base.eqlIgnoringGrant(other_team));
    try std.testing.expect(!base.eqlIgnoringGrant(other_account));

    const id_base = deriveFor(base).?;
    const id_reauthed = deriveFor(reauthed).?;
    const id_other_team = deriveFor(other_team).?;
    const id_other_account = deriveFor(other_account).?;
    const id_empty = deriveFor(empty_fx).?;

    try std.testing.expect(id_base.eql(id_reauthed));
    try std.testing.expect(!id_base.eql(id_other_team));
    try std.testing.expect(!id_base.eql(id_other_account));
    try std.testing.expect(!id_base.eql(id_empty));

    // Slot sources distinguish team_id and ignore account_id and grant_id.
    const slot_a = deriveFor(.{ .source = .ai_gateway_api_key, .account_id = "acct_test_1", .grant_id = "g1", .team_id = "team_1" }).?;
    const slot_a_same = deriveFor(.{ .source = .ai_gateway_api_key, .account_id = "acct_test_2", .grant_id = "g2", .team_id = "team_1" }).?;
    const slot_b = deriveFor(.{ .source = .ai_gateway_api_key, .account_id = "acct_test_1", .grant_id = "g1", .team_id = "team_2" }).?;
    try std.testing.expect(slot_a.eql(slot_a_same));
    try std.testing.expect(!slot_a.eql(slot_b));

    // Hex round-trip and validation.
    const hex = id_base.toHex();
    try std.testing.expect(Identity.fromHex(&hex).?.eql(id_base));
    try std.testing.expect(Identity.fromHex(hex[0 .. hex.len - 1]) == null);
    var upper = hex;
    for (&upper) |*ch| ch.* = std.ascii.toUpper(ch.*);
    if (!std.mem.eql(u8, &upper, &hex)) {
        try std.testing.expect(Identity.fromHex(&upper) == null);
    }
    var bad = hex;
    bad[0] = 'z';
    try std.testing.expect(Identity.fromHex(&bad) == null);
}

test "deriveScopedSessionId returns deterministic lowercase trace IDs scoped by authority" {
    const auth_a = deriveFor(.{ .source = .fx_login, .account_id = "acct_test_1", .grant_id = null, .team_id = "team_1" }).?;
    const auth_b = deriveFor(.{ .source = .fx_login, .account_id = "acct_test_2", .grant_id = null, .team_id = "team_1" }).?;
    var buf1: [64]u8 = undefined;
    var buf2: [64]u8 = undefined;
    var buf3: [64]u8 = undefined;
    var buf_null: [64]u8 = undefined;

    const s1 = deriveScopedSessionId(&buf1, "sess_123", auth_a);
    const s2 = deriveScopedSessionId(&buf2, "sess_123", auth_a);
    const s3 = deriveScopedSessionId(&buf3, "sess_123", auth_b);
    const s_null = deriveScopedSessionId(&buf_null, "sess_123", null);

    try std.testing.expectEqualStrings(s1, s2);
    try std.testing.expect(!std.mem.eql(u8, s1, s3));
    try std.testing.expect(!std.mem.eql(u8, s1, s_null));
    try std.testing.expect(std.mem.startsWith(u8, s1, "fxr_"));
    try std.testing.expect(s1.len >= 1 and s1.len <= 64);
    for (s1) |byte| {
        const ok = (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '_' or byte == '-';
        try std.testing.expect(ok);
    }
}

fn fuzzOptionalSlice(data: []const u8, cursor: *usize, max_len: usize) ?[]const u8 {
    if (cursor.* >= data.len) return null;
    const tag = data[cursor.*];
    cursor.* += 1;
    if (tag & 1 == 0) return null;
    const want = @min(@as(usize, tag >> 1), max_len);
    const take = @min(want, data.len - cursor.*);
    const slice = data[cursor.* .. cursor.* + take];
    cursor.* += take;
    return slice;
}

fn fuzzCredentialAuthorityV2(_: void, smith: *std.testing.Smith) anyerror!void {
    var raw: [512]u8 = undefined;
    const len: usize = @intCast(smith.slice(&raw));
    const data = raw[0..len];
    if (Identity.fromHex(data)) |parsed| {
        const round_trip = parsed.toHex();
        try std.testing.expectEqualStrings(data, &round_trip);
    }
    const sources = std.enums.values(types.CredentialSource);
    const source = sources[if (data.len > 0) @as(usize, data[0]) % sources.len else 0];
    var cursor: usize = if (data.len > 0) 1 else 0;
    const account_id = fuzzOptionalSlice(data, &cursor, 64);
    const grant_a = fuzzOptionalSlice(data, &cursor, 64);
    const grant_b = fuzzOptionalSlice(data, &cursor, 64);
    const team_id = fuzzOptionalSlice(data, &cursor, 64);
    const base_session_id = data[cursor..];

    const first = deriveFor(.{ .source = source, .account_id = account_id, .grant_id = grant_a, .team_id = team_id });
    const second = deriveFor(.{ .source = source, .account_id = account_id, .grant_id = grant_a, .team_id = team_id });
    const other_grant = deriveFor(.{ .source = source, .account_id = account_id, .grant_id = grant_b, .team_id = team_id });
    if (first) |id| {
        try std.testing.expect(second != null and id.eql(second.?));
        try std.testing.expect(other_grant != null and id.eql(other_grant.?));
        const hex = id.toHex();
        for (hex) |ch| try std.testing.expect((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'));
        try std.testing.expect(Identity.fromHex(&hex).?.eql(id));
    } else {
        try std.testing.expect(second == null);
        try std.testing.expect(other_grant == null);
    }

    var scoped_buf: [64]u8 = undefined;
    const scoped = deriveScopedSessionId(&scoped_buf, base_session_id, first);
    try std.testing.expect(std.mem.startsWith(u8, scoped, "fxr_"));
    try std.testing.expect(scoped.len >= 1 and scoped.len <= 64);
    for (scoped) |byte| {
        const ok = (byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '_' or byte == '-';
        try std.testing.expect(ok);
    }
}

test "credential_authority_v2: v2 authority derivation and hex round-trip hold on fuzzed inputs" {
    try std.testing.fuzz({}, fuzzCredentialAuthorityV2, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x00\x09acct\x05g1\x05g2\x09teamsess_1",
            "\x02\x00\x00\x00\x00",
            "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
        }) ++ @import("fuzz_corpus").credential_authority_v2.*),
    });
}
