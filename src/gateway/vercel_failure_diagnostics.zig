const std = @import("std");
const vercel_protocol = @import("vercel_protocol.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
const secret = @import("../core/auth/secret.zig");
const types = @import("../core/shared/types.zig");

const Allocator = std.mem.Allocator;

pub const FailureDiagnostics = struct {
    schema: ?[]u8 = null,
    request_shape: ?[]u8 = null,

    pub fn deinit(self: *FailureDiagnostics, alloc: Allocator) void {
        if (self.schema) |owned| secret.zeroAndFree(alloc, owned);
        if (self.request_shape) |owned| secret.zeroAndFree(alloc, owned);
        self.* = .{};
    }

    pub fn schemaText(self: FailureDiagnostics) []const u8 {
        return self.schema orelse "";
    }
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

/// The display text, if any, borrowed from an Anthropic refusal's finish event.
pub fn anthropicRefusalField(root: std.json.Value, key: []const u8) ?[]const u8 {
    const details = objectPath(root, &.{ "providerMetadata", "anthropic", "stopDetails" }) orelse return null;
    const text = details.object.get(key) orelse return null;
    if (text != .string or text.string.len > max_error_body_bytes or std.mem.trim(u8, text.string, " \t\r\n").len == 0) return null;
    return text.string;
}
pub fn anthropicRefusalFallback(root: std.json.Value) types.RefusalFallback {
    const cat = (objectPath(root, &.{ "providerMetadata", "anthropic", "stopDetails" }) orelse return .allow).object.get("category") orelse return .allow;
    if (cat != .string or cat.string.len > 64) return if (cat == .null) .allow else .no_fallback;
    const trimmed = std.mem.trim(u8, cat.string, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "reasoning_extraction") or std.ascii.eqlIgnoreCase(trimmed, "general_harms")) return .stop;
    for ([_][]const u8{ "cyber", "bio", "frontier_llm", "cryptanalysis" }) |ok| if (std.mem.eql(u8, cat.string, ok)) return .allow;
    return .no_fallback;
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
    var diagnostics = collect(scan.allocator(), "{}", body);
    diagnostics.deinit(scan.allocator());
    // A raw body that quotes the key in its schema fields gives a schema that
    // holds it, and `deinit` wipes that too.
    const schema_body =
        \\{"error":{"message":"Invalid input","param":["prompt",0,"SECRET_MARK"],"received":"\u0053ECRET_MARK"}}
    ;
    var raw = collect(scan.allocator(), "{}", schema_body);
    try std.testing.expectEqualStrings("path=prompt.0.SECRET_MARK received=SECRET_MARK", raw.schemaText());
    raw.deinit(scan.allocator());
    try scan.expectWiped();
}

/// Returned diagnostics are owned by the caller and freed by calling `deinit`.
/// Pass the masked error body: the schema copies names from it as they are.
pub fn collect(alloc: Allocator, payload: []const u8, err_body: ?[]const u8) FailureDiagnostics {
    // A caller that passes a raw body still leaves no unwiped copy: the parse
    // goes back wiped, and `deinit` wipes the schema. `Wiping` hands out
    // `alloc`'s own blocks.
    var wiping: secret.Wiping = .init(alloc);
    return .{
        .schema = if (err_body) |body| gateway_error_format.formatSchemaDiagnostic(wiping.allocator(), body) catch null else null,
        .request_shape = vercel_protocol.formatGatewayRequestShapeSummary(alloc, payload) catch null,
    };
}
