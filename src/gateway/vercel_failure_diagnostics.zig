const std = @import("std");
const vercel_protocol = @import("vercel_protocol.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
const secret = @import("../core/auth/secret.zig");
const types = @import("../core/shared/types.zig");

const Allocator = std.mem.Allocator;

pub const FailureDiagnostics = struct {
    schema: ?[]u8 = null,
    request_shape: ?[]u8 = null,
};

/// Gateway error bodies are small; anything larger is not one.
const max_error_body_bytes: usize = 64 * 1024;

/// Reports whether a Gateway error body records a provider attempt rejected
/// with HTTP 413. Gateway returns the status of the last provider it tried,
/// so a size rejection from one provider can arrive as a 400 from a later
/// fallback. Malformed or unrecognized bodies report false.
pub fn providerRejectedRequestSize(alloc: Allocator, err_body: []const u8) bool {
    if (err_body.len > max_error_body_bytes) return false;
    // The body can quote the key it refused, and the parse decodes copies of it.
    var wiping: secret.Wiping = .init(alloc);
    const parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), err_body, .{}) catch return false;
    defer parsed.deinit();
    const routing = objectPath(parsed.value, &.{ "providerMetadata", "gateway", "routing" }) orelse return false;
    const model_attempts = routing.object.get("modelAttempts") orelse return false;
    if (model_attempts != .array) return false;
    for (model_attempts.array.items) |model_attempt| {
        if (model_attempt != .object) continue;
        const provider_attempts = model_attempt.object.get("providerAttempts") orelse continue;
        if (provider_attempts != .array) continue;
        for (provider_attempts.array.items) |attempt| {
            if (attempt != .object) continue;
            const status = attempt.object.get("statusCode") orelse continue;
            if (status == .integer and status.integer == 413) return true;
        }
    }
    return false;
}

pub noinline fn anthropicRefusal(root: std.json.Value, fallback: *types.RefusalFallback) ?[]const u8 {
    fallback.* = .allow;
    const obj = (objectPath(root, &.{ "providerMetadata", "anthropic", "stopDetails" }) orelse return null).object;
    if (obj.get("category")) |cat| fallback.* = if (cat == .null) .allow else if (cat != .string or cat.string.len > 64) .no_fallback else blk: {
        for (@as([]const []const u8, &.{ "reasoning_extraction", "general_harms" })) |b| if (@call(.never_inline, std.ascii.eqlIgnoreCase, .{ std.mem.trim(u8, cat.string, " \t\r\n"), b })) break :blk .stop;
        for ([_][]const u8{ "cyber", "bio", "frontier_llm", "cryptanalysis" }, [_]types.RefusalFallback{ .cyber, .bio, .frontier_llm, .cryptanalysis }) |ok, tag| if (std.mem.eql(u8, cat.string, ok)) break :blk tag;
        break :blk .no_fallback;
    };
    return if (obj.get("explanation")) |t| if (t == .string and t.string.len <= max_error_body_bytes and std.mem.trim(u8, t.string, " \t\r\n").len > 0) t.string else null else null;
}

fn objectPath(root: std.json.Value, keys: []const []const u8) ?std.json.Value {
    var value = root;
    for (keys) |key| {
        if (value != .object) return null;
        value = value.object.get(key) orelse return null;
    }
    return if (value == .object) value else null;
}

test "a provider 413 behind a Gateway fallback reports a size rejection" {
    const alloc = std.testing.allocator;
    // Shapes Gateway returned on 2026-10-07 for a 34 MB request to
    // anthropic/claude-haiku-4.5, reduced to the fields that matter.
    const default_route =
        \\{"error":{"message":"Bad Request","type":"AI_APICallError","param":{"statusCode":400}},
        \\"providerMetadata":{"gateway":{"routing":{"resolvedProvider":"anthropic","modelAttemptCount":1,
        \\"modelAttempts":[{"canonicalSlug":"anthropic/claude-haiku-4.5","success":false,"providerAttempts":[
        \\{"provider":"anthropic","success":false,"error":"Payload Too Large","statusCode":413},
        \\{"provider":"bedrock","success":false,"error":"Input is too long.","statusCode":400},
        \\{"provider":"vertexAnthropic","success":false,"error":"Bad Request","statusCode":400}]}]}}}}
    ;
    const vertex_only =
        \\{"error":{"message":"Bad Request","type":"AI_APICallError"},
        \\"providerMetadata":{"gateway":{"routing":{"modelAttempts":[{"providerAttempts":[
        \\{"provider":"vertexAnthropic","success":false,"error":"Bad Request","statusCode":400}]}]}}}}
    ;
    const bedrock_only =
        \\{"error":{"message":"Input is too long."},
        \\"providerMetadata":{"gateway":{"routing":{"modelAttempts":[{"providerAttempts":[
        \\{"provider":"bedrock","success":false,"error":"Input is too long.","statusCode":400}]}]}}}}
    ;
    try std.testing.expect(providerRejectedRequestSize(alloc, default_route));
    try std.testing.expect(!providerRejectedRequestSize(alloc, vertex_only));
    try std.testing.expect(!providerRejectedRequestSize(alloc, bedrock_only));
    try std.testing.expect(!providerRejectedRequestSize(alloc, "AI_APICallError: Bad Request"));
    try std.testing.expect(!providerRejectedRequestSize(alloc, "{\"providerMetadata\":{\"gateway\":{\"routing\":{\"modelAttempts\":[{\"providerAttempts\":[{\"statusCode\":\"413\"}]}]}}}}"));
    try std.testing.expect(!providerRejectedRequestSize(alloc, "{\"providerMetadata\":[]}"));
}

test "the size check and the diagnostics wipe their parse of an error body that quotes the key" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const body = try raw_answer_testing.echoingErrorBody(std.testing.allocator, "SECRET_MARK", 64);
    defer std.testing.allocator.free(body);
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    try std.testing.expect(!providerRejectedRequestSize(scan.allocator(), body));
    const freeDiagnostics = struct {
        fn run(a: Allocator, d: FailureDiagnostics) void {
            if (d.schema) |owned| secret.zeroAndFree(a, owned);
            if (d.request_shape) |owned| secret.zeroAndFree(a, owned);
        }
    }.run;
    const diagnostics = collect(scan.allocator(), "{}", body);
    freeDiagnostics(scan.allocator(), diagnostics);
    // A raw body that quotes the key in its schema fields gives a schema that
    // holds it; wiping on release clears that too.
    const schema_body =
        \\{"error":{"message":"Invalid input","param":["prompt",0,"SECRET_MARK"],"received":"\u0053ECRET_MARK"}}
    ;
    const raw = collect(scan.allocator(), "{}", schema_body);
    try std.testing.expectEqualStrings("path=prompt.0.SECRET_MARK received=SECRET_MARK", raw.schema orelse "");
    freeDiagnostics(scan.allocator(), raw);
    try scan.expectWiped();
}

test "refusal fallback category minIndex and chain alignment fixed-seed fuzz" {
    const recovery = @import("../core/recovery/recovery.zig");
    const mem_utils = @import("../core/shared/mem_utils.zig");
    const alloc = std.testing.allocator;
    const expected_chain = [_][]const u8{
        "anthropic/claude-opus-5.6",
        "anthropic/claude-opus-5.5",
        "anthropic/claude-opus-5",
        "anthropic/claude-opus-4.8",
    };
    comptime {
        if (recovery.opus_chain.len != 4) @compileError("expected 4-model Opus chain");
        if (@typeInfo(types.RefusalFallback).@"enum".field_names.len != 7) @compileError("expected 7 RefusalFallback variants");
        if (types.RefusalFallback.allow.minIndex().? != 0) @compileError("allow");
        if (types.RefusalFallback.frontier_llm.minIndex().? != 1) @compileError("frontier_llm");
        if (types.RefusalFallback.cryptanalysis.minIndex().? != 1) @compileError("cryptanalysis");
        if (types.RefusalFallback.bio.minIndex().? != 2) @compileError("bio");
        if (types.RefusalFallback.cyber.minIndex().? != 3) @compileError("cyber");
        if (types.RefusalFallback.stop.minIndex() != null) @compileError("stop");
        if (types.RefusalFallback.no_fallback.minIndex() != null) @compileError("no_fallback");
    }
    for (expected_chain, recovery.opus_chain) |want_id, entry| try std.testing.expectEqualStrings(want_id, entry.id);

    const Case = struct { stop_details: []const u8, want_fb: types.RefusalFallback, want_min: ?u2 };
    const cases = [_]Case{
        .{ .stop_details = "{\"category\":\"cyber\"}", .want_fb = .cyber, .want_min = 3 },
        .{ .stop_details = "{\"category\":\"bio\"}", .want_fb = .bio, .want_min = 2 },
        .{ .stop_details = "{\"category\":\"frontier_llm\"}", .want_fb = .frontier_llm, .want_min = 1 },
        .{ .stop_details = "{\"category\":\"cryptanalysis\"}", .want_fb = .cryptanalysis, .want_min = 1 },
        .{ .stop_details = "{\"category\":null}", .want_fb = .allow, .want_min = 0 },
        .{ .stop_details = "{}", .want_fb = .allow, .want_min = 0 },
        .{ .stop_details = "{\"category\":\"future_cat\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"CYBER\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\" cyber \"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"allow\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"stop\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"no_fallback\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"" ++ @as([65]u8, @splat('c')) ++ "\"}", .want_fb = .no_fallback, .want_min = null },
        .{ .stop_details = "{\"category\":\"reasoning_extraction\"}", .want_fb = .stop, .want_min = null },
        .{ .stop_details = "{\"category\":\"general_harms\"}", .want_fb = .stop, .want_min = null },
        .{ .stop_details = "{\"category\":\" GENERAL_HARMS \"}", .want_fb = .stop, .want_min = null },
        .{ .stop_details = "{\"category\":42}", .want_fb = .no_fallback, .want_min = null },
    };

    var prng = std.Random.DefaultPrng.init(0x5eed_0c01_0001_0001);
    const rng = prng.random();
    for (0..500) |iter| {
        errdefer std.debug.print("refusal fallback fuzz failed iter={d}\n", .{iter});
        const pos: u2 = rng.int(u2);
        const c = cases[rng.uintLessThan(usize, cases.len)];
        const mask: u4 = rng.int(u4);
        const payload = try alloc.print("{{\"providerMetadata\":{{\"anthropic\":{{\"stopDetails\":{s}}}}}}}", .{c.stop_details});
        defer alloc.free(payload);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
        defer mem_utils.deinitParsed(parsed);
        var fb: types.RefusalFallback = .stop;
        try std.testing.expectEqual(@as(?[]const u8, null), anthropicRefusal(parsed.value, &fb));
        try std.testing.expectEqual(c.want_fb, fb);
        const min_idx = fb.minIndex();
        try std.testing.expectEqual(c.want_min, min_idx);

        const start = if (min_idx) |m| @max(@as(usize, pos) + 1, m) else recovery.opus_chain.len;
        try std.testing.expect(start >= 1 and start <= recovery.opus_chain.len);
        var chosen: ?usize = null;
        for (recovery.opus_chain[start..], start..) |_, cand| {
            if ((mask & (@as(u4, 1) << @intCast(cand))) != 0) {
                chosen = cand;
                break;
            }
        }
        var oracle: ?usize = null;
        if (c.want_min) |wm| {
            for (0..recovery.opus_chain.len) |j| {
                if (j > pos and j >= wm and (mask & (@as(u4, 1) << @intCast(j))) != 0) {
                    oracle = j;
                    break;
                }
            }
        }
        try std.testing.expectEqual(oracle, chosen);
        if (chosen) |ch| {
            try std.testing.expect(ch > pos);
            try std.testing.expect(ch >= min_idx.?);
            try std.testing.expect((mask & (@as(u4, 1) << @intCast(ch))) != 0);
        }
    }
}

/// Returned diagnostics are owned by the caller; free `.schema` and `.request_shape` with `secret.zeroAndFree`.
/// Pass the masked error body: the schema copies names from it as they are.
pub fn collect(alloc: Allocator, payload: []const u8, err_body: ?[]const u8) FailureDiagnostics {
    // A caller that passes a raw body still leaves no unwiped copy: the parse
    // goes back wiped, and the caller wipes the schema on free. `Wiping` hands out
    // `alloc`'s own blocks.
    var wiping: secret.Wiping = .init(alloc);
    return .{
        .schema = if (err_body) |body| gateway_error_format.formatSchemaDiagnostic(wiping.allocator(), body) catch null else null,
        .request_shape = vercel_protocol.formatGatewayRequestShapeSummary(alloc, payload) catch null,
    };
}
