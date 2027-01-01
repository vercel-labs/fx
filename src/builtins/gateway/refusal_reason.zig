//! AI Gateway's reason for a safety review it refused, for the permission
//! prompt and `/trace`. Each reviewer that sends through AI Gateway reads a
//! refusal's body here, so every route words it the same way.

const std = @import("std");
const chat_completions_protocol = @import("../../gateway/chat_completions_protocol.zig");
const gateway_error_format = @import("../../core/shared/gateway_error_format.zig");
const fmt_rt = @import("../../core/shared/fmt_rt.zig");
const permission_auto_classifier = @import("../../core/permissions/auto_classifier.zig");
const secret = @import("../../core/auth/secret.zig");
const text_utils = @import("../../core/shared/text_utils.zig");

/// The reason in `body`, as chat errors show it: the message, then the status
/// and code. `api_key`, the key the request sent, is masked in the whole body
/// before any cut (RULES S3), and the text is terminal-safe (RULES S8). Empty when
/// the answer had no body, or one fx cannot format, so the status alone shows.
pub fn of(
    alloc: std.mem.Allocator,
    status: std.http.Status,
    body: ?[]const u8,
    api_key: ?[]const u8,
    prior_api_key: ?[]const u8,
) std.mem.Allocator.Error!permission_auto_classifier.GatewayReason {
    return format(alloc, status, body, api_key, prior_api_key) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
}

fn format(
    alloc: std.mem.Allocator,
    status: std.http.Status,
    body: ?[]const u8,
    api_key: ?[]const u8,
    prior_api_key: ?[]const u8,
) !permission_auto_classifier.GatewayReason {
    const raw = body orelse return .{};
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .{};
    var key_slots: [2][]const u8 = undefined;
    const masked = try chat_completions_protocol.redact_error_detail(alloc, raw, chat_completions_protocol.secretPair(&key_slots, api_key, prior_api_key));
    defer secret.zeroAndFree(alloc, masked);
    const notice = try gateway_error_format.formatHttpErrorNotice(alloc, status, masked);
    defer notice.deinit(alloc);
    // Rows after the first line, such as Token Pass links, are for the transcript.
    const message = notice.body[0 .. std.mem.findScalar(u8, notice.body, '\n') orelse notice.body.len];
    const line = try fmt_rt.allocPrint(alloc, "{s} ({s})", .{ message, notice.codes });
    defer alloc.free(line);
    return .init(line);
}

test "a secret the provider cut short leaves no piece when the reason is cut" {
    // The token crosses the reason's byte limit, so the cut would drop its
    // `...` and leave a start that no later mask can find.
    const body = "{\"error\":{\"message\":\"" ++ text_utils.repeat("x", 148) ++ " ghp_SplitSecret123456... tail\"}}";
    const reason = try of(std.testing.allocator, .payment_required, body, "fake-key", null);
    try std.testing.expect(std.mem.find(u8, reason.text(), "ghp_Sp") == null);
    try std.testing.expect(std.mem.find(u8, reason.text(), "[redacted]") != null);

    const rotated = try of(std.testing.allocator, .bad_request, "{\"error\":{\"message\":\"rejected orig-key-111 and next-key-222\"}}", "next-key-222", "orig-key-111");
    try std.testing.expect(std.mem.find(u8, rotated.text(), "orig-key-111") == null);
    try std.testing.expect(std.mem.find(u8, rotated.text(), "next-key-222") == null);
    try std.testing.expect(std.mem.find(u8, rotated.text(), "rejected") != null);

    const overlap = try of(std.testing.allocator, .bad_request, "{\"error\":{\"message\":\"pair=opaq_l_shared_opaq_r\"}}", "shared_opaq_r", "opaq_l_shared");
    try std.testing.expect(std.mem.find(u8, overlap.text(), "opaq_l_") == null);
    try std.testing.expect(std.mem.find(u8, overlap.text(), "_opaq_r") == null);
}
