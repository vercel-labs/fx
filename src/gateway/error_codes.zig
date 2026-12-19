//! What a provider's error code means, for every provider and both ways an
//! error arrives: in an HTTP body or inside a stream. Each code reads as the
//! failure its HTTP status would be, so recovery treats a code and a status
//! the same way. A code not listed here is unknown; each adapter decides what
//! an unknown code does.

const std = @import("std");
const stream_provider = @import("../core/agent/stream_provider.zig");

const FailureKind = stream_provider.FailureKind;

/// The codes are the names OpenAI, Anthropic, Google, and AI Gateway use.
const kinds = std.StaticStringMap(FailureKind).initComptime(.{
    // The request itself is wrong, so the same request fails again.
    .{ "invalid_request_error", .invalid_request },
    .{ "invalid_request", .invalid_request },
    .{ "invalid_argument", .invalid_request },
    .{ "invalid_prompt", .invalid_request },
    .{ "context_length_exceeded", .invalid_request },
    .{ "model_not_found", .invalid_request },
    .{ "request_too_large", .request_too_large },
    .{ "payload_too_large", .request_too_large },
    // The credential or the account is the problem.
    .{ "authentication_error", .unauthorized },
    .{ "unauthenticated", .unauthorized },
    .{ "unauthorized", .unauthorized },
    .{ "api_key_required", .unauthorized },
    .{ "permission_error", .forbidden },
    .{ "permission_denied", .forbidden },
    .{ "forbidden", .forbidden },
    .{ "RestrictedProvidersError", .forbidden },
    .{ "no_providers_available", .forbidden },
    // A used-up quota or spend cap: waiting does not restore it. AI Gateway
    // sends `insufficient_funds` with its 402 too (`gateway_error_format.zig`).
    // The Codex client names the last two with `insufficient_quota` as one
    // used-up quota (openai/codex `codex-rs/codex-api/src/api_bridge.rs`).
    .{ "insufficient_quota", .quota_exhausted },
    .{ "insufficient_funds", .quota_exhausted },
    .{ "credit_card_required", .quota_exhausted },
    .{ "credit_balance_exhausted", .quota_exhausted },
    .{ "organization_usage_limit_exceeded", .quota_exhausted },
    .{ "rate_limit_exceeded", .rate_limited },
    .{ "rate_limit_error", .rate_limited },
    .{ "rate_limited", .rate_limited },
    .{ "too_many_requests", .rate_limited },
    .{ "resource_exhausted", .rate_limited },
    // The provider failed; a resend can outlive it. AI Gateway pairs
    // `provider_error` and `no_available_providers` with HTTP 503 and names an
    // upstream stream that ended early `gateway_stream_terminated`. Anthropic
    // sends `overloaded_error` with its 529, a server error, and documents
    // `timeout_error` as a 504.
    .{ "server_error", .server_error },
    .{ "internal_server_error", .server_error },
    .{ "internal_error", .server_error },
    .{ "internal", .server_error },
    .{ "api_error", .server_error },
    .{ "provider_error", .server_error },
    .{ "gateway_stream_terminated", .server_error },
    .{ "overloaded_error", .server_error },
    .{ "bad_gateway", .bad_gateway },
    .{ "service_unavailable", .unavailable },
    .{ "unavailable", .unavailable },
    .{ "provider_unavailable", .unavailable },
    .{ "provider_down", .unavailable },
    .{ "no_available_providers", .unavailable },
    .{ "overloaded", .unavailable },
    .{ "gateway_timeout", .gateway_timeout },
    .{ "timeout_error", .gateway_timeout },
    .{ "deadline_exceeded", .gateway_timeout },
});

/// The failure `code` names, or null for a code this table does not know.
pub fn kindOf(code: []const u8) ?FailureKind {
    return kinds.get(code);
}

test "each provider's name for a failure reads as the same kind" {
    const cases = [_]struct { []const u8, FailureKind }{
        .{ "invalid_request_error", .invalid_request },
        .{ "invalid_argument", .invalid_request },
        .{ "authentication_error", .unauthorized },
        .{ "unauthenticated", .unauthorized },
        .{ "permission_denied", .forbidden },
        .{ "insufficient_quota", .quota_exhausted },
        .{ "rate_limit_exceeded", .rate_limited },
        .{ "resource_exhausted", .rate_limited },
        .{ "overloaded_error", .server_error },
        .{ "overloaded", .unavailable },
        .{ "internal", .server_error },
        .{ "deadline_exceeded", .gateway_timeout },
    };
    for (cases) |case| {
        errdefer std.debug.print("code: {s}\n", .{case[0]});
        try std.testing.expectEqual(@as(?FailureKind, case[1]), kindOf(case[0]));
    }
    try std.testing.expectEqual(@as(?FailureKind, null), kindOf("cyber_policy"));
    // Only a rate limit or the provider's own failure is worth a resend.
    try std.testing.expect(kindOf("overloaded_error").?.resendable());
    try std.testing.expect(!kindOf("invalid_prompt").?.resendable());
    try std.testing.expect(!kindOf("insufficient_quota").?.resendable());
}
