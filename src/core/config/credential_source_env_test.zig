const std = @import("std");
const cr = @import("config_runtime.zig");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const slt = @import("../auth/stored_login_testing.zig");
const dt = @import("../shared/debug_trace.zig");
const T = std.testing;
const valid_tags = [_]struct { []const u8, types.CredentialSource }{ .{ "vercel_oidc_token", .vercel_oidc_token }, .{ "ai_gateway_api_key", .ai_gateway_api_key }, .{ "fx_login", .fx_login }, .{ "stored_key", .stored_key }, .{ "chatgpt_subscription", .chatgpt_subscription }, .{ "grok_subscription", .grok_subscription }, .{ "gemini_api_key", .gemini_api_key }, .{ "google_subscription", .google_subscription } };
const edges = [_][]const u8{ "", "\r\n", "\t", " \t\r\n", "host_managed", "configured", "fx_log", "fx-login", "\x0bfx_login", "\x0c", "fx_login,a", "fx login", "fx\x07", "fx\x00login", "\xc2\xa0fx_login", "\xef\xbb\xbf", "\xef\xbb\xbffx_login", "é", "\xff" };
const big_a: [65536]u8 = @splat('a');
fn has(a: []const u8, b: []const u8) bool {
    return std.mem.find(u8, a, b) != null;
}
fn oracle(raw: []const u8) cr.CredentialSourceEnv {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    for (valid_tags) |e| if (std.mem.eql(u8, t, e[0])) return .{ .source = e[1] };
    return if (t.len == 0) .unset else .invalid;
}
fn fuzzRaw(rng: std.Random, buf: *[128]u8, pool: []const []const u8, i: usize, si: usize, full: bool, sec: []const u8) ![]const u8 {
    if ((full and i < pool.len) or (!full and i < 5)) return pool[(if (full) 0 else si * 5) + i];
    if ((full and i == pool.len) or (!full and si == 0 and i == 5)) return &big_a;
    if (!full and i == 6) return std.mem.print(buf, "{s}_{d}", .{ sec, rng.int(u16) });
    rng.bytes(buf[0..32]);
    return switch (rng.uintLessThan(u8, 4)) {
        0 => try std.mem.print(buf, " {s}\t", .{valid_tags[rng.uintLessThan(usize, 8)][0]}),
        1 => blk: {
            const s = valid_tags[rng.uintLessThan(usize, 8)][0];
            @memcpy(buf[0..s.len], s);
            buf[rng.uintLessThan(usize, s.len)] ^= 0x20;
            break :blk buf[0..s.len];
        },
        2 => if (sec.len > 0) try std.mem.print(buf, "{s}_{d}", .{ sec, rng.int(u16) }) else pool[rng.uintLessThan(usize, pool.len)],
        else => buf[0..rng.uintLessThan(usize, 32)],
    };
}
fn openHome(h: *slt.StoredLoginHome, json: []const u8) !void {
    try h.install(T.allocator);
    errdefer h.deinit();
    var d = try h.tmp.dir.openDir(io_mod.getIo(), ".fx", .{});
    defer d.close(io_mod.getIo());
    try d.setPermissions(io_mod.getIo(), .fromMode(0o700));
    try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/settings.json", .data = json, .flags = .{ .permissions = .fromMode(0o600) } });
}
const Expect = struct {
    mode: enum { none, emb, local, host } = .none,
    saved: ?types.CredentialSource = .fx_login,
    pref: ?types.CredentialSource = null,
    tok: enum { any, none, gw } = .any,
    err: []const u8 = "",
    diag: []const u8 = "",
    yes: []const []const u8 = &.{},
    sec: []const u8 = "",
};
fn check(h: *slt.StoredLoginHome, ws: []const u8, key: []const u8, val: []const u8, w: Expect) !void {
    try h.map.put(key, val);
    var out: std.Io.Writer.Allocating = .init(T.allocator);
    defer out.deinit();
    var dtr = try dt.TestTraceFile.start(T.allocator, "d.log", "config,auth");
    defer dtr.deinit(T.allocator);
    var det = try cr.loadMergedSettingsDetailedFromHome(T.allocator, h.home, ws);
    defer det.deinit(T.allocator);
    try T.expectEqual(w.saved, det.settings.credential_source);
    for (det.diagnostics) |d| try cr.writeDiagnosticLine(&out.writer, d);
    const dlog = try dtr.finish(T.allocator, 32768);
    defer T.allocator.free(dlog);
    var slog: ?[]u8 = null;
    defer if (slog) |s| T.allocator.free(s);
    var ge_name: []const u8 = "";
    var got_pref: ?types.CredentialSource = null;
    var tok_ok = true;
    if (w.mode != .none) {
        var str = try dt.TestTraceFile.start(T.allocator, "s.log", "config,auth");
        defer str.deinit(T.allocator);
        if (if (w.mode == .emb) @import("startup_state.zig").loadEmbeddedStartupState(T.allocator, h.home, ws, "default/model", 25, null, null) else @import("startup_state.zig").loadStartupStateWithAuthMode(T.allocator, @import("../auth/oauth_transport.zig").unavailable_provider, @import("../hosts/host.zig").unavailable_secret_store, "default/model", 25, if (w.mode == .host) .host_managed else .local)) |ok| {
            var st = ok;
            defer st.deinit(T.allocator);
            got_pref = st.credential_source_preference;
            tok_ok = if (w.tok == .any) true else if (w.tok == .none) st.credential == null else st.credential != null and std.mem.eql(u8, st.credential.?.token, "vck_gw_key");
        } else |e| ge_name = @errorName(e);
        slog = try str.finish(T.allocator, 32768);
    }
    const exp_ov: usize = if (std.mem.trim(u8, val, " \t\r\n").len == 0) 0 else 1;
    errdefer std.debug.print("val_len={d} pref={any} err={s} diag={s}\ndlog:\n{s}\nlog:\n{s}\n", .{ val.len, got_pref, ge_name, out.written(), dlog, slog orelse dlog });
    try T.expectEqualStrings(w.err, ge_name);
    for (w.yes) |n| try T.expect(has(slog orelse dlog, n));
    try T.expect(std.mem.count(u8, dlog, "credential_source_override") == exp_ov and (slog == null or (std.mem.count(u8, slog.?, "credential_source_override") == exp_ov and std.mem.count(u8, slog.?, "credential_source_selected") == (if (w.err.len == 0) @as(usize, 1) else 0))) and (w.mode == .none or w.err.len > 0 or (got_pref == w.pref and tok_ok)) and (if (w.diag.len == 0) !has(out.written(), key) else has(out.written(), w.diag)) and (w.sec.len == 0 or (!has(out.written(), w.sec) and !has(ge_name, w.sec) and !has(dlog, w.sec) and !has(slog orelse dlog, w.sec))));
}
test "credential_source_env valid tags blank padded and workspace" {
    var h: slt.StoredLoginHome = undefined;
    try openHome(&h, "{\"credential_source\":\"fx_login\"}\n");
    defer h.deinit();
    try h.tmp.dir.createDirPath(io_mod.getIo(), "ws");
    const ws = try io_mod.dirRealpathAlloc(T.allocator, h.tmp.dir, "ws");
    defer T.allocator.free(ws);
    try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "ws/.fx.json", .data = "{\"credential_source\":\"gemini_api_key\"}\n" });
    var b: [3][160]u8 = undefined;
    for (valid_tags) |vt| {
        const json = try std.mem.print(&b[0], "{{\"credential_source\":\"{s}\"}}\n", .{@as([]const u8, if (vt[1] == .fx_login) "stored_key" else "fx_login")});
        try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/settings.json", .data = json, .flags = .{ .permissions = .fromMode(0o600) } });
        try check(&h, ws, "FX_CREDENTIAL_SOURCE", vt[0], .{ .mode = .emb, .saved = if (vt[1] == .fx_login) .stored_key else .fx_login, .pref = vt[1], .yes = &.{ try std.mem.print(&b[1], "event=credential_source_selected v=1 mode=startup provider=gateway origin=env preferred={s}", .{vt[0]}), try std.mem.print(&b[2], "event=credential_source_override v=1 outcome=applied source={s}", .{vt[0]}) } });
        const after = try h.tmp.dir.readFileAlloc(io_mod.getIo(), ".fx/settings.json", T.allocator, .limited(1024));
        defer T.allocator.free(after);
        try T.expectEqualStrings(json, after);
    }
    try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/settings.json", .data = "{\"credential_source\":\"fx_login\"}\n" });
    for ([_][]const u8{ "", " \t\r\n" }) |bl| try check(&h, ws, "FX_CREDENTIAL_SOURCE", bl, .{ .mode = .emb, .pref = .fx_login, .yes = &.{"origin=settings"} });
    try check(&h, ws, "FX_CREDENTIAL_SOURCE", " ai_gateway_api_key \t\r\n", .{ .mode = .emb, .pref = .ai_gateway_api_key, .yes = &.{ "origin=env", "event=credential_source_override v=1 outcome=applied source=ai_gateway_api_key" } });
    const wsj = try T.allocator.print("{{\"credential_source\":\"fx_login\",\"workspaces\":{{\"{s}\":{{\"credential_source\":\"stored_key\"}}}}}}\n", .{ws});
    defer T.allocator.free(wsj);
    try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/settings.json", .data = wsj });
    try check(&h, ws, "FX_CREDENTIAL_SOURCE", "  ", .{ .mode = .emb, .saved = .stored_key, .pref = .stored_key, .yes = &.{"origin=settings"} });
    try check(&h, ws, "FX_CREDENTIAL_SOURCE", "gemini_api_key", .{ .mode = .emb, .saved = .stored_key, .pref = .gemini_api_key, .yes = &.{ "origin=env", "event=credential_source_override v=1 outcome=applied source=gemini_api_key" } });
}
test "credential_source_env refused values and no secret leak" {
    var h: slt.StoredLoginHome = undefined;
    try openHome(&h, "{\"credential_source\":\"fx_login\"}\n");
    defer h.deinit();
    var pb: [256]u8 = undefined;
    try T.expectEqualStrings("FX_CREDENTIAL_SOURCE accepts vercel_oidc_token, ai_gateway_api_key, fx_login, stored_key, chatgpt_subscription, grok_subscription, gemini_api_key, or google_subscription", types.plainErrorText("InvalidCredentialSourceOverride", &pb));
    for ([_][]const u8{ "host_managed", "configured", "AI_GATEWAY_API_KEY", "keychain", "fx-login", "fx_login,stored_key", "fx login", "fx_login\x07", "\x0bfx_login", "\x0c", "\xc2\xa0fx_login", "fx_login\x00", "vck_test_SECRET_SENTINEL_999" }) |bad| try check(&h, h.home, "FX_CREDENTIAL_SOURCE", bad, .{ .mode = .emb, .err = "InvalidCredentialSourceOverride", .diag = "FX_CREDENTIAL_SOURCE has a value fx can't use; it accepts vercel_oidc_token, ai_gateway_api_key, fx_login, stored_key, chatgpt_subscription, grok_subscription, gemini_api_key, or google_subscription", .yes = &.{"event=credential_source_override v=1 outcome=refused"}, .sec = "SECRET_SENTINEL_999" });
}
test "credential_source_env precedence and fail closed" {
    var h: slt.StoredLoginHome = undefined;
    try openHome(&h, "{\"credential_source\":\"fx_login\"}\n");
    defer h.deinit();
    defer @import("../gateway_endpoint/gateway_endpoint.zig").resetForTest();
    var ar: std.heap.ArenaAllocator = .init(T.allocator);
    defer ar.deinit();
    const oz = try ar.allocator().dupeSentinel(u8, try io_mod.realpathAlloc(ar.allocator(), "."), 0);
    const wz = try ar.allocator().dupeSentinel(u8, h.home, 0);
    try T.expect(std.c.chdir(wz.ptr) == 0);
    defer _ = std.c.chdir(oz.ptr);
    try check(&h, h.home, "FX_CREDENTIAL_SOURCE", "ai_gateway_api_key", .{ .mode = .host, .pref = .ai_gateway_api_key, .tok = .none, .yes = &.{ "origin=host_managed", "resolved=host_managed" } });
    try check(&h, h.home, "FX_CREDENTIAL_SOURCE", "bogus", .{ .mode = .host, .err = "InvalidCredentialSourceOverride", .diag = "FX_CREDENTIAL_SOURCE has a value fx can't use; it accepts ", .yes = &.{"event=credential_source_override v=1 outcome=refused"} });
    try h.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/gw.key", .data = "vck_gw_key\n", .flags = .{ .permissions = .fromMode(0o600) } });
    @import("../gateway_endpoint/gateway_endpoint.zig").setForTest("http://127.0.0.1:18080", "gw.key");
    try check(&h, h.home, "FX_CREDENTIAL_SOURCE", "fx_login", .{ .mode = .local, .pref = .fx_login, .tok = .gw, .yes = &.{ "origin=gateway_endpoint", "resolved=gateway_endpoint" } });
    @import("../gateway_endpoint/gateway_endpoint.zig").resetForTest();
    try h.map.put("AI_GATEWAY_API_KEY", "vck_env_1");
    try check(&h, h.home, "FX_CREDENTIAL_SOURCE", "fx_login", .{ .mode = .local, .pref = .fx_login, .tok = .none, .yes = &.{ "origin=env preferred=fx_login resolved=none", "explicit source unavailable source=fx_login" } });
    _ = h.map.swapRemove("AI_GATEWAY_API_KEY");
    try h.store("tok_login_1", "team_1", slt.far_future_ms);
    try check(&h, h.home, "FX_CREDENTIAL_SOURCE", "ai_gateway_api_key", .{ .mode = .local, .pref = .ai_gateway_api_key, .tok = .none, .yes = &.{ "origin=env preferred=ai_gateway_api_key resolved=none", "explicit source unavailable source=ai_gateway_api_key" } });
    try h.map.put("FX_CREDENTIAL_SOURCE", "gemini_api_key");
    var raw = try cr.loadMergedSettings(T.allocator, h.home);
    defer raw.deinit(T.allocator);
    try T.expectEqual(@as(?types.CredentialSource, .fx_login), raw.credential_source);
}
test "credential_source_env inside fuzz 4 seeds" {
    const sec = "tok_FUZZ_SECRET_777";
    var h: slt.StoredLoginHome = undefined;
    try openHome(&h, "{\"credential_source\":\"fx_login\"}\n");
    defer h.deinit();
    var b: [2][128]u8 = undefined;
    for ([_]u64{ 0x5eed_0001, 0x5eed_0002, 0x5eed_0003, 0x5eed_0004 }, 0..) |seed, si| {
        var prng: std.Random.DefaultPrng = .init(seed);
        for (0..25) |i| {
            const raw = try fuzzRaw(prng.random(), &b[0], &(edges ++ [_][]const u8{"FX_LOGIN"}), i, si, false, sec);
            const o = oracle(raw);
            try check(&h, h.home, "FX_CREDENTIAL_SOURCE", raw, if (o == .unset) .{ .sec = sec } else if (o == .source) .{ .yes = &.{try std.mem.print(&b[1], "event=credential_source_override v=1 outcome=applied source={s}", .{@tagName(o.source)})}, .sec = sec } else .{ .diag = "FX_CREDENTIAL_SOURCE has a value fx can't use; it accepts vercel_oidc_token, ai_gateway_api_key, fx_login, stored_key, chatgpt_subscription, grok_subscription, gemini_api_key, or google_subscription", .yes = &.{"event=credential_source_override v=1 outcome=refused"}, .sec = sec });
        }
    }
}
test "credential_source_env gate error and pure fuzz" {
    var h: slt.StoredLoginHome = undefined;
    try openHome(&h, "{\"credential_source\":\"fx_login\"}\n");
    defer h.deinit();
    for ([_]struct { []const u8, cr.CredentialSourceEnv, types.CredentialSource }{ .{ "ai_gateway_api_key", .{ .source = .ai_gateway_api_key }, .ai_gateway_api_key }, .{ "vck_bad", .invalid, .fx_login }, .{ " \t", .unset, .fx_login } }) |c| {
        try h.map.put("FX_CREDENTIAL_SOURCE", c[0]);
        try T.expect(std.meta.eql(cr.credentialSourceEnvOverride(), c[1]) and cr.resolveCredentialSource(.fx_login) == c[2] and cr.credentialSourceEnvOverrideFor(false) == .unset and cr.resolveCredentialSourceFor(false, .fx_login) == .fx_login);
    }
    _ = h.map.swapRemove("FX_CREDENTIAL_SOURCE");
    try T.expect(cr.credentialSourceEnvOverride() == .unset and cr.parseCredentialSourceOverride(null) == .unset and types.RefusedEnvOverride.credential_source.startupError() == error.InvalidCredentialSourceOverride and types.RefusedEnvOverride.fromErrorName("InvalidCredentialSourceOverride") == .credential_source);
    var buf: [128]u8 = undefined;
    for ([_]u64{ 0x5eed_0001, 0x5eed_0002, 0x5eed_0003, 0x5eed_0004 }, 0..) |seed, si| {
        var prng: std.Random.DefaultPrng = .init(seed);
        for (0..500) |i| {
            const raw = try fuzzRaw(prng.random(), &buf, &(edges ++ [_][]const u8{"FX_LOGIN"}), i, si, true, "");
            try T.expectEqual(oracle(raw), cr.parseCredentialSourceOverride(raw));
        }
    }
}
