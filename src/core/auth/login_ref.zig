//! Canonical identifier for a single connected login.
//!
//! `LoginRef` holds no secrets and stays distinct from one-way SHA-256
//! credential authority digests and from storage-layer `g<16hex>` grant IDs so
//! re-authenticating a SAML SSO team keeps the same `LoginRef`.

const std = @import("std");
const configured_provider = @import("../config/configured_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const routing = @import("../routing/routing.zig");
const types = @import("../shared/types.zig");
const login_store = @import("login_store.zig");

const vercel_prefix = "vercel:";
const configured_prefix = "provider:";

const max_encoded_bytes = @max(
    vercel_prefix.len + login_store.max_key_bytes,
    @max(configured_prefix.len + configured_provider.max_id_bytes, "gateway:stored-key".len),
);

/// Upper bound in bytes of any formatted `LoginRef`, derived from
/// `login_store.max_key_bytes` and `configured_provider.max_id_bytes` and
/// rounded up to a 16-byte stack-buffer boundary (264 raw bytes -> 272).
pub const max_login_id_bytes: usize = std.mem.alignForward(usize, max_encoded_bytes, 16);

comptime {
    std.debug.assert(max_encoded_bytes <= max_login_id_bytes);
    std.debug.assert(max_login_id_bytes == 272);
}

pub const ParseError = error{InvalidLoginId};
pub const FormatError = error{NoSpaceLeft};

pub const GatewaySlot = enum {
    env_api_key,
    stored_key,
    oidc,
    endpoint,
    host_managed,

    pub fn wireName(self: GatewaySlot) []const u8 {
        return switch (self) {
            .env_api_key => "gateway:api-key",
            .stored_key => "gateway:stored-key",
            .oidc => "gateway:oidc",
            .endpoint => "gateway:endpoint",
            .host_managed => "gateway:host",
        };
    }

    pub fn displayName(self: GatewaySlot) []const u8 {
        return switch (self) {
            .env_api_key => "gateway (env)",
            .stored_key => "gateway (key)",
            .oidc => "gateway (oidc)",
            .endpoint => "gateway (endpoint)",
            .host_managed => "gateway",
        };
    }
};

pub const ConfiguredSlot = struct {
    name: [configured_provider.max_id_bytes]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(self: *const ConfiguredSlot) []const u8 {
        return self.name[0..self.len];
    }

    pub fn fromSlice(raw: []const u8) ParseError!ConfiguredSlot {
        configured_provider.validate_id(raw) catch return error.InvalidLoginId;
        if (configured_provider.is_late_reserved_id(raw)) return error.InvalidLoginId;
        var slot: ConfiguredSlot = .{ .len = @intCast(raw.len) };
        @memcpy(slot.name[0..raw.len], raw);
        return slot;
    }
};

pub const DisplayMeta = struct {
    team_slug: ?[]const u8 = null,
    team_id: ?[]const u8 = null,
    account_suffix: ?[]const u8 = null,
};

pub const LoginRef = union(enum) {
    vercel_login: login_store.KeyBuffer,
    gateway_slot: GatewaySlot,
    codex,
    grok,
    google_subscription,
    gemini_api_key,
    configured: ConfiguredSlot,

    /// Parses a canonical login ID strictly. Every accepted slice round-trips
    /// verbatim through `format`.
    pub fn parse(raw: []const u8) ParseError!LoginRef {
        if (raw.len == 0 or raw.len > max_login_id_bytes) return error.InvalidLoginId;
        if (std.mem.eql(u8, raw, "codex")) return .codex;
        if (std.mem.eql(u8, raw, "grok")) return .grok;
        if (std.mem.eql(u8, raw, "google")) return .google_subscription;
        if (std.mem.eql(u8, raw, "google:api-key")) return .gemini_api_key;
        if (std.mem.eql(u8, raw, "gateway:api-key")) return .{ .gateway_slot = .env_api_key };
        if (std.mem.eql(u8, raw, "gateway:stored-key")) return .{ .gateway_slot = .stored_key };
        if (std.mem.eql(u8, raw, "gateway:oidc")) return .{ .gateway_slot = .oidc };
        if (std.mem.eql(u8, raw, "gateway:endpoint")) return .{ .gateway_slot = .endpoint };
        if (std.mem.eql(u8, raw, "gateway:host")) return .{ .gateway_slot = .host_managed };

        if (std.mem.startsWith(u8, raw, vercel_prefix)) {
            const key = raw[vercel_prefix.len..];
            var key_buf: login_store.KeyBuffer = .{ .bytes = @splat(0), .len = 0 };
            key_buf.set(key) catch return error.InvalidLoginId;
            return .{ .vercel_login = key_buf };
        }
        if (std.mem.startsWith(u8, raw, configured_prefix)) {
            const name = raw[configured_prefix.len..];
            return .{ .configured = try ConfiguredSlot.fromSlice(name) };
        }
        return error.InvalidLoginId;
    }

    /// Writes the canonical ID into `buf` and returns the written prefix.
    pub fn format(self: LoginRef, buf: []u8) FormatError![]const u8 {
        return switch (self) {
            .vercel_login => |*key| copyParts(buf, &.{ vercel_prefix, key.slice() }),
            .gateway_slot => |slot| copyInto(buf, slot.wireName()),
            .codex => copyInto(buf, "codex"),
            .grok => copyInto(buf, "grok"),
            .google_subscription => copyInto(buf, "google"),
            .gemini_api_key => copyInto(buf, "google:api-key"),
            .configured => |*slot| copyParts(buf, &.{ configured_prefix, slot.slice() }),
        };
    }

    pub fn eql(a: LoginRef, b: LoginRef) bool {
        return switch (a) {
            .vercel_login => |*ak| switch (b) {
                .vercel_login => |*bk| std.mem.eql(u8, ak.slice(), bk.slice()),
                else => false,
            },
            .gateway_slot => |ag| switch (b) {
                .gateway_slot => |bg| ag == bg,
                else => false,
            },
            .codex => b == .codex,
            .grok => b == .grok,
            .google_subscription => b == .google_subscription,
            .gemini_api_key => b == .gemini_api_key,
            .configured => |*ac| switch (b) {
                .configured => |*bc| std.mem.eql(u8, ac.slice(), bc.slice()),
                else => false,
            },
        };
    }

    /// Deterministic 64-bit hash over an explicit tag byte and canonical bytes,
    /// independent of unused tail bytes in fixed buffers.
    pub fn hash(self: LoginRef) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const tag: u8 = switch (self) {
            .vercel_login => 1,
            .gateway_slot => 2,
            .codex => 3,
            .grok => 4,
            .google_subscription => 5,
            .gemini_api_key => 6,
            .configured => 7,
        };
        hasher.update(&.{tag});
        switch (self) {
            .vercel_login => |*key| {
                hasher.update(vercel_prefix);
                hasher.update(key.slice());
            },
            .gateway_slot => |slot| hasher.update(slot.wireName()),
            .codex => hasher.update("codex"),
            .grok => hasher.update("grok"),
            .google_subscription => hasher.update("google"),
            .gemini_api_key => hasher.update("google:api-key"),
            .configured => |*slot| {
                hasher.update(configured_prefix);
                hasher.update(slot.slice());
            },
        }
        return hasher.final();
    }

    pub fn provider(self: LoginRef) model_provider.ProviderId {
        return switch (self) {
            .vercel_login, .gateway_slot => .gateway,
            .codex => .codex,
            .grok => .grok,
            .google_subscription, .gemini_api_key => .google,
            .configured => |*slot| blk: {
                var id: model_provider.ProviderId = .{ .configured = .{ .len = slot.len } };
                @memcpy(id.configured.bytes[0..slot.len], slot.slice());
                break :blk id;
            },
        };
    }

    pub fn kind(self: LoginRef) routing.LoginKind {
        return switch (self) {
            .vercel_login => .vercel_login,
            .gateway_slot => .gateway_slot,
            .codex => .codex,
            .grok => .grok,
            .google_subscription => .google_subscription,
            .gemini_api_key => .gemini_api_key,
            .configured => .configured,
        };
    }

    /// Formats a terminal-safe display label into `buf` and returns the written
    /// prefix. Invalid metadata fields are skipped rather than copied raw.
    pub fn displayLabel(self: LoginRef, meta: DisplayMeta, buf: []u8) FormatError![]const u8 {
        return switch (self) {
            .codex => copyInto(buf, "codex"),
            .grok => copyInto(buf, "grok"),
            .google_subscription => copyInto(buf, "google"),
            .gemini_api_key => copyInto(buf, "google api key"),
            .gateway_slot => |slot| copyInto(buf, slot.displayName()),
            .configured => |*slot| copyInto(buf, slot.slice()),
            .vercel_login => |*key| blk: {
                const raw_key = key.slice();
                const key_team = if (std.mem.findScalar(u8, raw_key, '.')) |dot| raw_key[dot + 1 ..] else raw_key;
                const fallback = if (key_team.len == 0 or std.mem.eql(u8, key_team, login_store.no_team))
                    "vercel"
                else
                    key_team;
                const base = types.displayGatewayTeam(meta.team_slug, meta.team_id) orelse fallback;
                if (meta.account_suffix) |suffix| {
                    if (types.validGatewayTeam(suffix)) {
                        break :blk copyParts(buf, &.{ base, " (", suffix, ")" });
                    }
                }
                break :blk copyInto(buf, base);
            },
        };
    }
};

fn copyInto(buf: []u8, text: []const u8) FormatError![]const u8 {
    if (buf.len < text.len) return error.NoSpaceLeft;
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

fn copyParts(buf: []u8, parts: []const []const u8) FormatError![]const u8 {
    var pos: usize = 0;
    for (parts) |part| {
        if (buf.len - pos < part.len) return error.NoSpaceLeft;
        @memcpy(buf[pos..][0..part.len], part);
        pos += part.len;
    }
    return buf[0..pos];
}

test "login ref parses and formats every canonical variant verbatim" {
    const valid = [_][]const u8{
        "codex",
        "grok",
        "google",
        "google:api-key",
        "gateway:api-key",
        "gateway:stored-key",
        "gateway:oidc",
        "gateway:endpoint",
        "gateway:host",
        "vercel:team-a",
        "vercel:acct-1.team-a",
        "vercel:acct-1.team-sso",
        "vercel:acct-1._",
        "vercel:_",
        "provider:acme",
        "provider:Local_2-test",
    };
    var buf: [max_login_id_bytes]u8 = undefined;
    for (valid) |text| {
        const ref = try LoginRef.parse(text);
        const formatted = try ref.format(&buf);
        try std.testing.expectEqualStrings(text, formatted);
        const reparsed = try LoginRef.parse(formatted);
        try std.testing.expect(ref.eql(reparsed));
        try std.testing.expectEqual(ref.hash(), reparsed.hash());
        try std.testing.expectError(error.NoSpaceLeft, ref.format(buf[0 .. formatted.len - 1]));
    }

    // Maximum-length vercel and configured login IDs fit and round-trip.
    const max_part: [128]u8 = @splat('a');
    var max_vercel: [max_encoded_bytes]u8 = undefined;
    const max_vercel_text = try copyParts(&max_vercel, &.{ "vercel:", &max_part, ".", &max_part });
    try std.testing.expectEqual(vercel_prefix.len + login_store.max_key_bytes, max_vercel_text.len);
    const max_vercel_ref = try LoginRef.parse(max_vercel_text);
    try std.testing.expectEqualStrings(max_vercel_text, try max_vercel_ref.format(&buf));

    const max_provider: [configured_provider.max_id_bytes]u8 = @splat('p');
    var max_cfg: [max_login_id_bytes]u8 = undefined;
    const max_cfg_text = try copyParts(&max_cfg, &.{ "provider:", &max_provider });
    const max_cfg_ref = try LoginRef.parse(max_cfg_text);
    try std.testing.expectEqualStrings(max_cfg_text, try max_cfg_ref.format(&buf));
}

test "login ref rejects malformed, overlong, reserved, and traversal inputs" {
    const invalid = [_][]const u8{
        "",
        "CODEX",
        " codex",
        "codex ",
        "codex\x00",
        "codex:acct-1",
        "grok:acct-1",
        "google:acct-1",
        "google:api_key",
        "gateway",
        "gateway:",
        "gateway:unknown",
        "vercel",
        "vercel:",
        "vercel:.",
        "vercel:..",
        "vercel:acct-1..team-a",
        "vercel:a.b.c",
        "vercel:.team-a",
        "vercel:acct-1.",
        "vercel:../auth",
        "vercel:acct-1\x00team-a",
        "vercel:acct-1\nteam-a",
        "vercel:acct-1:team-a",
        "provider",
        "provider:",
        "provider:1bad",
        "provider:bad.name",
        "provider:../x",
        "provider:a:b",
        "provider:codex",
        "provider:Gateway",
        "provider:grok",
        "provider:google",
        "provider:Google",
        "unknown:team-a",
    };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidLoginId, LoginRef.parse(text));
    }

    const too_long_part: [129]u8 = @splat('a');
    var over_vercel: [256]u8 = undefined;
    try std.testing.expectError(error.InvalidLoginId, LoginRef.parse(try copyParts(&over_vercel, &.{ "vercel:", &too_long_part })));

    const too_long_provider: [configured_provider.max_id_bytes + 1]u8 = @splat('p');
    var over_cfg: [128]u8 = undefined;
    try std.testing.expectError(error.InvalidLoginId, LoginRef.parse(try copyParts(&over_cfg, &.{ "provider:", &too_long_provider })));

    const too_long_raw: [max_login_id_bytes + 1]u8 = @splat('a');
    try std.testing.expectError(error.InvalidLoginId, LoginRef.parse(&too_long_raw));
}

test "login ref equality and hash ignore unused buffer bytes and separate variants" {
    var a: LoginRef = .{ .vercel_login = .{ .bytes = @splat(0xaa), .len = 0 } };
    try a.vercel_login.set("acct-1.team-a");
    var b: LoginRef = .{ .vercel_login = .{ .bytes = @splat(0x55), .len = 0 } };
    try b.vercel_login.set("acct-1.team-a");
    try std.testing.expect(a.eql(b));
    try std.testing.expectEqual(a.hash(), b.hash());

    const c = try LoginRef.parse("vercel:acct-1.team-b");
    try std.testing.expect(!a.eql(c));
    try std.testing.expect(a.hash() != c.hash());

    const d = try LoginRef.parse("provider:acme");
    const e = try LoginRef.parse("vercel:acme");
    try std.testing.expect(!d.eql(e));
    try std.testing.expect(d.hash() != e.hash());

    const g1 = try LoginRef.parse("gateway:api-key");
    const g2 = try LoginRef.parse("gateway:stored-key");
    try std.testing.expect(!g1.eql(g2));
    try std.testing.expect(g1.hash() != g2.hash());
}

test "login ref maps provider, kind, and terminal-safe display labels" {
    var buf: [256]u8 = undefined;

    const codex = try LoginRef.parse("codex");
    try std.testing.expectEqual(model_provider.ProviderId.codex, codex.provider());
    try std.testing.expectEqual(routing.LoginKind.codex, codex.kind());
    try std.testing.expectEqualStrings("codex", try codex.displayLabel(.{}, &buf));

    const grok = try LoginRef.parse("grok");
    try std.testing.expectEqual(model_provider.ProviderId.grok, grok.provider());
    try std.testing.expectEqual(routing.LoginKind.grok, grok.kind());
    try std.testing.expectEqualStrings("grok", try grok.displayLabel(.{}, &buf));

    const google = try LoginRef.parse("google");
    try std.testing.expectEqual(model_provider.ProviderId.google, google.provider());
    try std.testing.expectEqual(routing.LoginKind.google_subscription, google.kind());
    try std.testing.expectEqualStrings("google", try google.displayLabel(.{}, &buf));

    const gemini_key = try LoginRef.parse("google:api-key");
    try std.testing.expectEqual(model_provider.ProviderId.google, gemini_key.provider());
    try std.testing.expectEqual(routing.LoginKind.gemini_api_key, gemini_key.kind());
    try std.testing.expectEqualStrings("google api key", try gemini_key.displayLabel(.{}, &buf));

    const gw_cases = [_]struct { id: []const u8, label: []const u8 }{
        .{ .id = "gateway:api-key", .label = "gateway (env)" },
        .{ .id = "gateway:stored-key", .label = "gateway (key)" },
        .{ .id = "gateway:oidc", .label = "gateway (oidc)" },
        .{ .id = "gateway:endpoint", .label = "gateway (endpoint)" },
        .{ .id = "gateway:host", .label = "gateway" },
    };
    for (gw_cases) |case| {
        const ref = try LoginRef.parse(case.id);
        try std.testing.expectEqual(model_provider.ProviderId.gateway, ref.provider());
        try std.testing.expectEqual(routing.LoginKind.gateway_slot, ref.kind());
        try std.testing.expectEqualStrings(case.label, try ref.displayLabel(.{}, &buf));
    }

    const cfg = try LoginRef.parse("provider:acme");
    const cfg_provider = cfg.provider();
    try std.testing.expect(cfg_provider == .configured);
    try std.testing.expectEqualStrings("acme", cfg_provider.label());
    try std.testing.expectEqual(routing.LoginKind.configured, cfg.kind());
    try std.testing.expectEqualStrings("acme", try cfg.displayLabel(.{}, &buf));

    const team = try LoginRef.parse("vercel:acct-2.team-id-2");
    try std.testing.expectEqual(model_provider.ProviderId.gateway, team.provider());
    try std.testing.expectEqual(routing.LoginKind.vercel_login, team.kind());
    try std.testing.expectEqualStrings("team-b", try team.displayLabel(.{ .team_slug = "team-b", .team_id = "team-id-2" }, &buf));
    try std.testing.expectEqualStrings("team-b (acct-2)", try team.displayLabel(.{ .team_slug = "team-b", .account_suffix = "acct-2" }, &buf));
    try std.testing.expectEqualStrings("personal", try team.displayLabel(.{ .team_slug = "\x1b[31mbad", .team_id = "personal" }, &buf));
    try std.testing.expectEqualStrings("team-id-2", try team.displayLabel(.{ .account_suffix = "bad\x1b" }, &buf));

    const no_team = try LoginRef.parse("vercel:acct-1._");
    try std.testing.expectEqualStrings("vercel", try no_team.displayLabel(.{}, &buf));
    try std.testing.expectError(error.NoSpaceLeft, no_team.displayLabel(.{}, buf[0..2]));
}

/// Larger than `max_login_id_bytes` so fuzzing exercises overlong rejection.
const login_ref_fuzz_buffer_bytes: usize = 512;

fn fuzzParseLoginRef(_: void, smith: *std.testing.Smith) anyerror!void {
    var raw_buf: [login_ref_fuzz_buffer_bytes]u8 = undefined;
    const raw = raw_buf[0..smith.slice(&raw_buf)];
    const ref = LoginRef.parse(raw) catch |err| switch (err) {
        error.InvalidLoginId => return,
    };
    try std.testing.expect(raw.len > 0 and raw.len <= max_login_id_bytes);

    var fmt_buf: [max_login_id_bytes]u8 = undefined;
    const formatted = try ref.format(&fmt_buf);
    try std.testing.expectEqualStrings(raw, formatted);
    try std.testing.expectError(error.NoSpaceLeft, ref.format(fmt_buf[0 .. formatted.len - 1]));

    const reparsed = try LoginRef.parse(formatted);
    try std.testing.expect(ref.eql(reparsed));
    try std.testing.expect(reparsed.eql(ref));
    try std.testing.expectEqual(ref.hash(), reparsed.hash());
    _ = ref.kind();
    const prov = ref.provider();
    _ = prov.label();

    var label_buf: [512]u8 = undefined;
    const label = try ref.displayLabel(.{ .account_suffix = "acct-1" }, &label_buf);
    for (label) |byte| try std.testing.expect(byte >= 0x20 and byte <= 0x7e);
}

test "a login ref parses or is refused on fuzzed bytes, and what parses writes back the same" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = fuzz_seed.slices(.{
        "",
        "codex",
        "grok",
        "google",
        "google:api-key",
        "gateway:api-key",
        "gateway:stored-key",
        "gateway:oidc",
        "gateway:endpoint",
        "gateway:host",
        "vercel:acct-1.team-a",
        "vercel:acct-1.team-sso",
        "vercel:../auth",
        "vercel:acct-1..team-a",
        "vercel:acct-1\x00team-a",
        "provider:acme",
        "provider:google",
        "provider:codex",
        "unknown:team-b",
    });
    try fuzz_seed.expectSeedsReadWhole({}, fuzzParseLoginRef, &seeds);
    try std.testing.fuzz({}, fuzzParseLoginRef, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").login_ref_parse.*),
    });
}

test "every saved input of the login_ref_parse fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").login_ref_parse, login_ref_fuzz_buffer_bytes);
}
