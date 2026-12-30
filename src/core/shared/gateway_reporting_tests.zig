const std = @import("std");
const config_runtime = @import("../config/config_runtime.zig");
const debug_trace = @import("debug_trace.zig");
const gr = @import("gateway_reporting.zig");
const io_mod = @import("io.zig");
const fuzz_buf_bytes = 1024;
const a65: [65]u8 = @splat('a');
const usr257: [257]u8 = @splat('u');
const Scratch = struct { t1: [gr.max_tags_bytes]u8, t2: [gr.max_tags_bytes]u8, u1: [gr.max_user_bytes]u8, u2: [gr.max_user_bytes]u8, st: gr.Storage, rb: [280]u8 };
fn deinitEnv(e: *std.process.Environ.Map) void {
    io_mod.resetEnvironForTest();
    e.deinit();
}
fn isPrint(s: []const u8) bool {
    for (s) |b| if (b < 0x20 or b > 0x7e) return false;
    return true;
}
fn kindOf(st: gr.Status) u2 {
    return if (st == .unset) 0 else if (st == .valid) 1 else 2;
}
fn refTags(raw: []const u8) u2 {
    if (std.mem.trim(u8, raw, " \t").len == 0) return 0;
    var it = std.mem.splitScalar(u8, raw, ',');
    var n: usize = 0;
    while (it.next()) |rp| {
        const p = std.mem.trim(u8, rp, " \t");
        n += 1;
        if (p.len == 0 or p.len > gr.max_tag_bytes or !isPrint(p) or n > gr.max_tags) return 2;
    }
    return 1;
}
fn parsedOk(raw: []const u8, s: *Scratch) bool {
    const pt = gr.parseTags(true, raw, &s.t1);
    const pu = gr.parseUser(true, raw, &s.u1);
    const tu = std.mem.trim(u8, raw, " \t");
    if (gr.parseTags(false, raw, &s.t2).status != .unset or gr.parseUser(false, raw, &s.u2).status != .unset) return false;
    if (kindOf(pt.status) != refTags(raw) or kindOf(pu.status) != (if (tu.len == 0) @as(u2, 0) else if (tu.len <= gr.max_user_bytes and isPrint(tu)) @as(u2, 1) else 2)) return false;
    return (if (pt.status == .valid) (pt.count >= 1 and pt.count <= gr.max_tags and pt.value.len >= 1 and isPrint(pt.value) and gr.parseTags(true, pt.value, &s.t2).status == .valid and gr.parseTags(true, pt.value, &s.t2).count == pt.count and std.mem.eql(u8, gr.parseTags(true, pt.value, &s.t2).value, pt.value)) else (pt.value.len == 0 and pt.count == 0)) and (if (pu.status == .valid) (pu.value.len >= 1 and pu.value.len <= gr.max_user_bytes and isPrint(pu.value) and gr.parseUser(true, pu.value, &s.u2).status == .valid and std.mem.eql(u8, gr.parseUser(true, pu.value, &s.u2).value, pu.value)) else pu.value.len == 0);
}
fn checkTrace(trace: *debug_trace.TestTraceFile, max: usize, needles: []const []const u8, ban: []const u8) !void {
    const log = try trace.read(std.testing.allocator, max);
    defer std.testing.allocator.free(log);
    for (needles) |s| try std.testing.expect(std.mem.find(u8, log, s) != null);
    try std.testing.expect(std.mem.find(u8, log, ban) == null);
}
fn fuzzGatewayReporting(_: void, smith: *std.testing.Smith) anyerror!void {
    var s: Scratch = undefined;
    var buf: [fuzz_buf_bytes]u8 = undefined;
    try std.testing.expect(parsedOk(buf[0..smith.slice(&buf)], &s));
}
test "gateway_reporting parses tags and user with gate" {
    try std.testing.expect(gr.max_headers == 2 and gr.max_tags == 10 and gr.max_tag_bytes == 64 and gr.max_tags_bytes == 649 and gr.max_user_bytes == 256);
    var s: Scratch = undefined;
    for ([_]?[]const u8{ null, "", "   ", "\t", " \t " }) |b| try std.testing.expect(gr.parseTags(true, b, &s.t1).status == .unset and gr.parseUser(true, b, &s.u1).status == .unset);
    for ([_]struct { []const u8, []const u8, u8 }{ .{ " a , \t b ", "a,b", 2 }, .{ "a\t,\tb", "a,b", 2 }, .{ "a b", "a b", 1 }, .{ "1,2,3,4,5,6,7,8,9,0", "1,2,3,4,5,6,7,8,9,0", 10 }, .{ &("  ".* ++ a65[0..64].*), a65[0..64], 1 } }) |c| try std.testing.expect(gr.parseTags(true, c[0], &s.t1).status == gr.Status.valid and gr.parseTags(true, c[0], &s.t1).count == c[2] and std.mem.eql(u8, gr.parseTags(true, c[0], &s.t1).value, c[1]));
    for ([_][]const u8{ "\r\n", "\n", "\r", " \r\n ", "a\r\n", "\x0b", "\x0c", "\x00", "\x01", "\x1f", "\x7f", "\x80", "\xc3\xa9", "\xff", "a\tb", "bot\r\nX-Evil: 1" }) |bad| try std.testing.expect(gr.parseTags(true, bad, &s.t1).status == .invalid_byte and gr.parseUser(true, bad, &s.u1).status == .invalid_byte and gr.parseTags(false, bad, &s.t1).status == .unset and gr.parseUser(false, bad, &s.u1).status == .unset);
    for ([_][]const u8{ ",", ",a", "a,", "a,,b", "a, ,b", "a,\t,b" }) |e| try std.testing.expect(gr.parseTags(true, e, &s.t1).status == .empty_tag);
    try std.testing.expect(gr.parseTags(true, "a,b,c,d,e,f,g,h,i,j,k", &s.t1).status == .too_many_tags and gr.parseTags(true, &a65, &s.t1).status == .tag_too_long and gr.parseUser(true, &usr257, &s.u1).status == .too_long and gr.parseUser(true, &(" \t".* ++ usr257[0..256].* ++ " ".*), &s.u1).status == .valid and std.mem.eql(u8, gr.parseUser(true, &(" \t".* ++ usr257[0..256].* ++ " ".*), &s.u1).value, usr257[0..256]));
    var hbuf: [15]std.http.Header = undefined;
    try std.testing.expect(gr.appendHeaders(hbuf[13..], gr.Headers{}) == 0 and gr.appendHeaders(hbuf[13..], .{ .tags = "a", .tags_count = 1 }) == 1 and std.mem.eql(u8, hbuf[13].name, gr.tags_header) and std.mem.eql(u8, hbuf[13].value, "a") and gr.appendHeaders(hbuf[13..], .{ .user = "u" }) == 1 and std.mem.eql(u8, hbuf[13].name, gr.user_header) and std.mem.eql(u8, hbuf[13].value, "u") and gr.appendHeaders(hbuf[13..], .{ .tags = "a,b", .user = "u", .tags_count = 2 }) == 2 and std.mem.eql(u8, hbuf[13].name, gr.tags_header) and std.mem.eql(u8, hbuf[13].value, "a,b") and std.mem.eql(u8, hbuf[14].name, gr.user_header) and std.mem.eql(u8, hbuf[14].value, "u"));
}
test "gateway_reporting env startup diagnostics and trace" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx.json", .data = "{\"ai_reporting_tags\":\"evil\"}" });
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer deinitEnv(&env);
    try env.put("HOME", root);
    io_mod.setEnvironMap(&env);
    var trace = try debug_trace.TestTraceFile.start(std.testing.allocator, "gr.log", "ai_reporting");
    defer trace.deinit(std.testing.allocator);
    var b: struct { st: gr.Storage, hb: [gr.max_headers]std.http.Header, rules: [2][]const u8 } = undefined;
    const v0 = gr.validateEnv();
    try std.testing.expect(v0.tags == .unset and v0.user == .unset and gr.current(&b.st).tags == null and gr.appendCurrentHeaders(&b.hb, &b.st, gr.Route.gateway_eval, .{}) == 0);
    try env.put("FX_AI_REPORTING_TAGS", " a , \t b ");
    try env.put("FX_AI_REPORTING_USER", " SENTINEL_RPT_UNIT_OK ");
    var good = try config_runtime.loadMergedSettingsDetailedFromHome(std.testing.allocator, root, root);
    defer good.deinit(std.testing.allocator);
    for (good.diagnostics) |d| try std.testing.expect(d.refusedEnvOverride() == null);
    const cur = gr.current(&b.st);
    const valid_ok = cur.tags_count == 2 and cur.tags != null and cur.user != null and std.mem.eql(u8, cur.tags.?, "a,b") and std.mem.eql(u8, cur.user.?, "SENTINEL_RPT_UNIT_OK") and gr.appendCurrentHeaders(&b.hb, &b.st, .gateway_stream, .{}) == 2;
    try env.put("FX_AI_REPORTING_TAGS", "a,,b");
    try std.testing.expect(gr.current(&b.st).tags == null and gr.current(&b.st).user == null);
    try env.put("FX_AI_REPORTING_TAGS", "SENTINEL_RPT_UNIT_9F\r\n");
    try env.put("FX_AI_REPORTING_USER", "SENTINEL_RPT_UNIT_9F\x01");
    var bad = try config_runtime.loadMergedSettingsDetailedFromHome(std.testing.allocator, root, root);
    defer bad.deinit(std.testing.allocator);
    var n: usize = 0;
    for (bad.diagnostics) |d| if (d.refusedEnvOverride()) |ov| {
        if (n < 2) b.rules[n] = ov.rule();
        n += 1;
    };
    try checkTrace(&trace, 64 * 1024, &.{ "event=env_checked v=1 field=tags status=unset", "event=headers_resolved v=1 route=gateway_eval attached=0 tags=0 user=0" }, "SENTINEL_RPT_UNIT_");
    try std.testing.expect(valid_ok and n == 2 and std.mem.eql(u8, b.rules[0], "FX_AI_REPORTING_TAGS accepts 1 to 10 comma-separated tags of 1 to 64 printable ASCII bytes with no control characters") and std.mem.eql(u8, b.rules[1], "FX_AI_REPORTING_USER accepts 1 to 256 printable ASCII bytes with no control characters"));
    try checkTrace(&trace, 64 * 1024, &.{ "v=1 field=tags status=valid", "event=headers_resolved v=1 route=gateway_stream attached=2 tags=2 user=20", "status=invalid_byte" }, "SENTINEL_RPT_UNIT_");
}
test "gateway_reporting seeded fuzz across four seeds" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer deinitEnv(&env);
    io_mod.setEnvironMap(&env);
    var trace = try debug_trace.TestTraceFile.start(std.testing.allocator, "gr-fuzz.log", "ai_reporting");
    defer trace.deinit(std.testing.allocator);
    var s: Scratch = undefined;
    var failed: u4 = 0;
    for ([_]u64{ 0x11a2_b3c4, 0x55d6_e7f8, 0x9901_2345, 0xcafe_babe }, 0..) |seed, si| {
        var prng: std.Random.DefaultPrng = .init(seed);
        for (0..64) |_| {
            const pick = prng.random().boolean();
            if (!pick) prng.random().bytes(&s.rb);
            const corpus = [_][]const u8{ "", " \t ", "a,,b", "a,b,c,d,e,f,g,h,i,j,k", &a65, &usr257, "SENTINEL_RPT_FUZZ", "SENTINEL_RPT_FUZZ\r\n", "SENTINEL_RPT_FUZZ\x00", "SENTINEL_RPT_FUZZ\xc3\xa9" };
            const tv = if (pick) corpus[prng.random().uintLessThan(usize, corpus.len)] else s.rb[0..prng.random().uintAtMost(usize, 140)];
            const uv = if (pick) corpus[prng.random().uintLessThan(usize, corpus.len)] else s.rb[140 .. 140 + prng.random().uintAtMost(usize, 140)];
            const pok = parsedOk(tv, &s) and parsedOk(uv, &s);
            try env.put("FX_AI_REPORTING_TAGS", tv);
            try env.put("FX_AI_REPORTING_USER", uv);
            const pt = gr.parseTags(true, tv, &s.t1);
            const pu = gr.parseUser(true, uv, &s.u1);
            const es = gr.validateEnv();
            const cur = gr.current(&s.st);
            if (!(pok and es.tags == pt.status and es.user == pu.status and if (kindOf(pt.status) == 2 or kindOf(pu.status) == 2) (cur.tags == null and cur.user == null and cur.tags_count == 0) else (cur.tags_count == pt.count and (if (pt.status == .valid) (cur.tags != null and std.mem.eql(u8, cur.tags.?, pt.value)) else cur.tags == null) and (if (pu.status == .valid) (cur.user != null and std.mem.eql(u8, cur.user.?, pu.value)) else cur.user == null)))) failed |= @as(u4, 1) << @intCast(si);
        }
    }
    try checkTrace(&trace, 256 * 1024, &.{"event=env_checked"}, "SENTINEL_RPT_FUZZ");
    try std.testing.expectEqual(@as(u4, 0), failed);
}
test "fuzz gateway_reporting parses or refuses arbitrary env bytes" {
    const seeds = @import("fuzz_seed").slices(.{ "", " \t", " a , \t b ", "a b", "a,,b", "a,b,c,d,e,f,g,h,i,j,k", &a65, &usr257, "\r\n", "\x00", "\x7f", "\xc3\xa9", "a\tb" });
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzGatewayReporting, &seeds);
    try std.testing.fuzz({}, fuzzGatewayReporting, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gateway_reporting.*) });
}
test "every saved input of the gateway_reporting fuzz target fits its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_reporting, fuzz_buf_bytes);
}
