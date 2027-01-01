//! When a failed safety review send goes again, and after how long.
//!
//! A review that cannot reach its reviewer tries again for a while before fx
//! holds the action or asks the person. The waits are the main chat's:
//! `src/core/recovery/` decides them, with a budget of two minutes from the
//! review's first failure (`tests/tla/recovery/Recovery.tla` BudgetEnds,
//! `tests/tla/auto_classifier/ReviewWait.tla` RetriesBounded). Only a
//! temporary failure goes again: no path to the server, a lost or cut
//! connection, a send past its deadline, a 5xx, or a 429. A sign-in failure,
//! a refused request, and a content filter end the review at once, since the
//! same send cannot pass (NoRetryAfterPermanent).
//!
//! Like the recovery module, this file performs no I/O, reads no clock, and
//! never allocates. `Reviewer.decide` in `auto_classifier.zig` waits and
//! sends.

const std = @import("std");
const recovery = @import("../recovery/recovery.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const types = @import("../shared/types.zig");

/// How long one review tries again after its first failure.
const default_budget_ms: u64 = 2 * 60 * 1_000;
/// The shortest budget `FX_TEST_REVIEW_RETRY_BUDGET_MS` may set.
const min_test_budget_ms: u64 = 100;
/// Whole-request deadline of a review's sends until one of them fails. Most
/// reviews answer in about a second, so a hung send is given up early.
const first_attempt_timeout_ms: u32 = 5_000;
/// Per-attempt whole-request deadlines after that, indexed by transport retry
/// count (0, 1, 2+). A read round or a confirming review counts from 0 again.
const attempt_timeout_schedule_ms = [_]u32{ 10_000, 20_000, 30_000 };
/// Floor when clamping an attempt deadline to the remaining retry budget,
/// unless the caller's own `max_timeout_ms` is smaller.
pub const min_attempt_timeout_ms: u32 = 1_000;

/// Returns `default_budget_ms`, or `value` when it is a whole number of
/// milliseconds from `min_test_budget_ms` to the default.
pub fn budgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_budget_ms;
    if (parsed < min_test_budget_ms or parsed > default_budget_ms) return default_budget_ms;
    return parsed;
}

/// Whole-request deadline for transport retry `retry_index`, bounded by
/// `max_timeout_ms` and clamped to `@max(min_attempt_timeout_ms, remaining)`
/// once the review's retry budget has started. `remaining_budget_ms` is null
/// until a send of the review fails; from then on no part of the review, such
/// as a read round or the confirming review, gets the short first deadline.
pub fn attemptTimeoutMs(retry_index: usize, remaining_budget_ms: ?u64, max_timeout_ms: u32) u32 {
    const scheduled = if (remaining_budget_ms == null) first_attempt_timeout_ms else attempt_timeout_schedule_ms[@min(retry_index, attempt_timeout_schedule_ms.len - 1)];
    const capped = @min(scheduled, max_timeout_ms);
    const remaining = remaining_budget_ms orelse return capped;
    const floor = @min(@as(u64, min_attempt_timeout_ms), @as(u64, max_timeout_ms));
    return @intCast(@min(@as(u64, capped), @max(floor, remaining)));
}

/// Bytes kept of AI Gateway's reason for a refused send.
const max_gateway_reason_bytes: usize = 160;

/// AI Gateway's reason for a refused send, as chat errors word it, such as
/// `User budget exceeded. (HTTP 402 · quota_for_entity_exceeded)`. The
/// reviewer masks the key and makes the text terminal-safe before `init`.
/// Held inline, so a failure and the attempt log copy it without allocating.
pub const GatewayReason = struct {
    buf: [max_gateway_reason_bytes]u8 = undefined,
    len: u8 = 0,

    /// Keeps the start of `value` that fits, never ending inside a UTF-8
    /// sequence.
    pub fn init(value: []const u8) GatewayReason {
        var end = @min(value.len, max_gateway_reason_bytes);
        if (end < value.len) {
            while (end > 0 and value[end] & 0xC0 == 0x80) end -= 1;
        }
        var reason: GatewayReason = .{ .len = @intCast(end) };
        @memcpy(reason.buf[0..end], value[0..end]);
        return reason;
    }

    pub fn text(self: *const GatewayReason) []const u8 {
        return self.buf[0..self.len];
    }
};

test "a gateway reason keeps whole characters within its bound" {
    try std.testing.expectEqualStrings("HTTP 402 · quota", GatewayReason.init("HTTP 402 · quota").text());
    var long: [max_gateway_reason_bytes + 8]u8 = @splat('a');
    // A two-byte character across the bound is left out whole.
    @memcpy(long[max_gateway_reason_bytes - 1 ..][0..2], "·");
    const kept = GatewayReason.init(&long);
    try std.testing.expectEqual(max_gateway_reason_bytes - 1, kept.text().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(kept.text()));
    try std.testing.expectEqualStrings("", (GatewayReason{}).text());
}

/// Why one review send failed. `kind` decides whether the review tries
/// again; the names tell `/trace` and the person what failed.
pub const Failure = struct {
    kind: Kind,
    /// The error or condition, such as `ConnectionRefused` or
    /// `content_filter`. Static text, so a record can keep it. Empty when
    /// the server answered with `http_status`.
    error_name: []const u8 = "",
    /// The server's HTTP status, or 0 when no status came.
    http_status: u16 = 0,
    /// The server's Retry-After, for `rate_limited` and `server`.
    retry_after_ms: ?u32 = null,
    /// The provider's own waits before each send again, which also cap the
    /// sends (`recovery.Failure.resend_waits_ms`). Static data.
    resend_waits_ms: ?[]const u32 = null,
    /// AI Gateway's reason for a refused send, such as a spent budget.
    gateway_reason: GatewayReason = .{},
    /// True when the server rejected the session's own credential as
    /// unauthorized (HTTP 401 or provider `.unauthorized` without a status),
    /// rather than 403 forbidden or a quota/account-change refusal.
    authentication_rejected: bool = false,
    /// True when the send failed because the connection's local address left
    /// the machine (`error.LocalAddressGone`).
    network_changed: bool = false,

    pub const Kind = enum {
        /// No path to the server; nothing was sent.
        offline,
        /// The connection was lost, or the answer was cut short or garbled.
        dropped,
        /// The send passed its deadline.
        timed_out,
        /// A 5xx, or a provider error the server reported.
        server,
        rate_limited,
        /// 401 or 403, or no credentials to send.
        sign_in,
        /// The server refused the request, as with 400 or 404, or fx could
        /// not send it. The same send cannot pass.
        rejected,
        content_filter,
    };

    /// Whether the review sends again after this failure.
    pub fn temporary(self: Failure) bool {
        return recoveryKind(self.kind) != null;
    }

    /// The failure for an answer with HTTP status `code`.
    pub fn ofHttpStatus(code: u16, retry_after_seconds: ?u64) Failure {
        const kind: Kind = if (code == 401 or code == 403)
            .sign_in
        else if (code == 408 or code == 425)
            .dropped
        else if (code == 429)
            .rate_limited
        else if (types.isRetryableServerStatus(code))
            .server
        else
            .rejected;
        return .{
            .kind = kind,
            .http_status = code,
            .retry_after_ms = retryAfterMs(kind, retry_after_seconds),
            .authentication_rejected = code == 401,
        };
    }

    /// The failure for a provider's failed answer. Its HTTP status decides
    /// when it has one, and a used-up quota or a needed account change
    /// cannot pass by waiting.
    pub fn ofProvider(failed: stream_provider.Failure) Failure {
        var failure: Failure = if (failed.http_status) |status|
            .ofHttpStatus(@backingInt(status), failed.retry_after_seconds)
        else switch (failed.kind) {
            .rate_limited => .{ .kind = .rate_limited, .retry_after_ms = retryAfterMs(.rate_limited, failed.retry_after_seconds) },
            .server_error, .bad_gateway, .unavailable, .gateway_timeout => .{ .kind = .server, .retry_after_ms = retryAfterMs(.server, failed.retry_after_seconds) },
            .unauthorized => .{ .kind = .sign_in, .authentication_rejected = true },
            .forbidden => .{ .kind = .sign_in },
            .invalid_request, .request_too_large, .quota_exhausted, .provider_error => .{ .kind = .rejected },
        };
        if (failed.kind == .quota_exhausted or failed.daily_limit or failed.needs_account_change) {
            failure.kind = .rejected;
            failure.retry_after_ms = null;
            failure.authentication_rejected = false;
        }
        if (failure.temporary()) failure.resend_waits_ms = failed.resend_waits_ms;
        failure.error_name = @tagName(failed.kind);
        return failure;
    }

    /// The failure for a completion that finished with `reason`, or null
    /// when its tool calls decide. A content filter refuses the same review
    /// again; a provider error is the server's own failure.
    pub fn ofFinishReason(reason: ?types.ProviderFinishReason) ?Failure {
        return switch (reason orelse return null) {
            .content_filter => .{ .kind = .content_filter, .error_name = "content_filter" },
            .provider_error => .{ .kind = .server, .error_name = "provider_error" },
            .stop, .length, .tool_calls, .other => null,
        };
    }

    /// The failure for a send that ended on `err`. `network` is how fx's
    /// network code classes it (`gateway_client.networkFailureEvidence`), or
    /// null when it is no network failure, such as a refused certificate.
    pub fn ofError(err: anyerror, network: ?stream_provider.NetworkFailureCause) Failure {
        const kind: Kind = if (err == error.Timeout)
            .timed_out
        else if (network) |cause| switch (cause) {
            .connectivity_lost => .offline,
            .transport_interrupted, .stream_stalled, .unreadable_reply, .unnamed_os_error => .dropped,
        } else .rejected;
        return .{
            .kind = kind,
            .error_name = @errorName(err),
            .network_changed = err == error.LocalAddressGone,
        };
    }
};

fn retryAfterMs(kind: Failure.Kind, seconds: ?u64) ?u32 {
    if (kind != .rate_limited and kind != .server) return null;
    const value = seconds orelse return null;
    if (value == 0) return null;
    return @intCast(@min(value *| 1_000, std.math.maxInt(u32)));
}

/// The recovery module's kind for a temporary failure, and null for one the
/// review never sends again.
fn recoveryKind(kind: Failure.Kind) ?recovery.Failure.Kind {
    return switch (kind) {
        .offline => .offline,
        .dropped, .timed_out => .dropped,
        .server => .server,
        .rate_limited => .rate_limited,
        .sign_in, .rejected, .content_filter => null,
    };
}

/// What the status line names in place of the failure, so a review's wait
/// reads as the main chat's does, with the review in its place:
/// `Waiting for safety review · in 3s (try 2)`, then
/// `Waiting for safety review · retrying (try 2)` while it sends again.
const review_cause = "Waiting for safety review";

/// The status line the recovery module plans for a review.
pub const Status = recovery.Status;

/// One review's retries, shared by its first and confirming sends, so the
/// budget covers the whole review. `Reviewer.decide` reports each failed
/// send to `failed`, and while it waits asks `due` whether to send again.
/// After each, `takeStatus` gives the status line the module planned, in
/// its own wording and with its own try count, so the review needs no words
/// or numbers of its own.
pub const Retry = struct {
    budget_ms: u64 = default_budget_ms,
    state: recovery.State = .{},
    started: bool = false,
    first_failure_ms: u64 = 0,
    /// The module's newest status that no one has taken yet.
    pending: ?Planned = null,

    /// A status line the module planned, and the try count a host reports
    /// beside it.
    const Planned = struct {
        status: Status,
        /// Sends of the review so far, as the module counts the tries its
        /// text names (`recovery.currentTry`): during the wait for try N,
        /// N - 1; while try N is on the wire, N. This is what a model
        /// request reports for the same text (`types.RouteRecoveryStatus`
        /// `attempt`). A send the module did not make, such as a confirming
        /// review's first or a read round, is not one of them.
        attempt: u16,
    };

    const Next = enum {
        /// Wait, asking `due`, then send again.
        wait,
        /// The review ends without a decision.
        stop,
    };

    /// Reports a send that failed at `now_ms`.
    pub fn failed(self: *Retry, failure: Failure, now_ms: u64) Next {
        const kind = recoveryKind(failure.kind) orelse return .stop;
        if (!self.started) {
            self.first_failure_ms = now_ms;
            _ = recovery.step(&self.state, .{ .start = .{ .retry_budget_ms = self.budget_ms } }, now_ms);
            self.started = true;
        }
        const plan = recovery.step(&self.state, .{ .failed = .{
            .kind = kind,
            .retry_after_ms = failure.retry_after_ms,
            .resend_waits_ms = failure.resend_waits_ms,
            .cause_text = review_cause,
            .network_changed = failure.network_changed,
        } }, now_ms);
        // A temporary failure either waits or, past the budget, finishes.
        if (plan.finish != null or plan.send != null) return .stop;
        self.note(plan);
        return .wait;
    }

    /// Whether the wait after the last failure is over at `now_ms`, so the
    /// next send goes now. Call it at least once a second while waiting,
    /// so the countdown the module plans each second reaches the screen.
    pub fn due(self: *Retry, now_ms: u64) bool {
        const plan = recovery.step(&self.state, .tick, now_ms);
        self.note(plan);
        return plan.send != null;
    }

    /// The status line the module planned since the last call, or null when
    /// it is unchanged: a wait with its countdown after `failed` and each
    /// second of the wait, and the resend's own line once `due` is true.
    pub fn takeStatus(self: *Retry) ?Planned {
        const planned = self.pending;
        self.pending = null;
        return planned;
    }

    /// The try the module sends on its own after the wait, as its text names
    /// it, or null when it sends none.
    pub fn nextTry(self: *const Retry) ?u16 {
        return recovery.nextAutomaticTry(&self.state);
    }

    /// Milliseconds remaining in the retry budget at `now_ms`, or null before
    /// the first retryable failure starts the budget.
    pub fn remainingBudgetMs(self: *const Retry, now_ms: u64) ?u64 {
        if (!self.started) return null;
        return self.budget_ms -| (now_ms -| self.first_failure_ms);
    }

    fn note(self: *Retry, plan: recovery.Plan) void {
        const status = plan.status orelse return;
        self.pending = .{ .status = status, .attempt = recovery.currentTry(&self.state) };
    }
};

const testing = std.testing;

/// Ticks from `from_ms` in 100 ms steps until the wait ends, and returns the
/// time it ended.
fn waitEnds(retry: *Retry, from_ms: u64) u64 {
    var now = from_ms;
    while (!retry.due(now)) now += 100;
    return now;
}

test "offline sends back off from 1 to 30 seconds with jitter, and the review stops past two minutes" {
    var retry: Retry = .{};
    const offline: Failure = .{ .kind = .offline, .error_name = "ConnectionRefused" };
    var now: u64 = 1_000_000;
    const expected = [_]u64{ 1_000, 2_000, 5_000, 10_000, 15_000, 30_000 };
    for (expected) |base| {
        try testing.expectEqual(Retry.Next.wait, retry.failed(offline, now));
        const ended = waitEnds(&retry, now);
        const waited = ended - now;
        try testing.expect(waited <= base + 100);
        try testing.expect(waited >= base * 80 / 100);
        now = ended;
    }
    var sends: usize = expected.len;
    while (retry.failed(offline, now) == .wait) {
        const ended = waitEnds(&retry, now);
        try testing.expect(ended - now <= 30_000);
        now = ended;
        sends += 1;
    }
    // Jittered 1, 2, 5, 10, 15, 30, 30... fits 7 or 8 waits in two minutes.
    try testing.expect(sends == 7 or sends == 8);
    try testing.expect(now - 1_000_000 <= default_budget_ms);
    try testing.expect(now - 1_000_000 + 30_000 > default_budget_ms);
}

test "server failures back off from 1 to 30 seconds and keep at least 80 percent of each wait" {
    var retry: Retry = .{};
    const failure = Failure.ofHttpStatus(503, null);
    try testing.expectEqual(Failure.Kind.server, failure.kind);
    const steps = [_]u64{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000 };
    var now: u64 = 5_000;
    for (steps) |base| {
        try testing.expectEqual(Retry.Next.wait, retry.failed(failure, now));
        const waited = waitEnds(&retry, now) - now;
        try testing.expect(waited <= base + 100);
        try testing.expect(waited >= base * 80 / 100);
        now += waited;
    }
    // Later waits stay at 30 seconds or less, and the review stops inside
    // its budget.
    while (retry.failed(failure, now) == .wait) {
        const ended = waitEnds(&retry, now);
        try testing.expect(ended - now <= 30_000);
        now = ended;
    }
    try testing.expect(now - 5_000 <= default_budget_ms);
    try testing.expect(now - 5_000 + 30_000 > default_budget_ms * 80 / 100);
}

test "a rate limit waits for its Retry-After" {
    var retry: Retry = .{};
    const failure = Failure.ofHttpStatus(429, 7);
    try testing.expectEqual(Failure.Kind.rate_limited, failure.kind);
    try testing.expectEqual(@as(?u32, 7_000), failure.retry_after_ms);
    try testing.expectEqual(Retry.Next.wait, retry.failed(failure, 0));
    try testing.expect(!retry.due(6_900));
    try testing.expect(retry.due(7_000));
    // A Retry-After past the budget ends the review at once.
    var long: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, long.failed(Failure.ofHttpStatus(429, 600), 0));
}

test "sign-in, refused, and content-filter failures never send again" {
    const failures = [_]Failure{
        Failure.ofHttpStatus(401, null),
        Failure.ofHttpStatus(403, null),
        Failure.ofHttpStatus(400, null),
        Failure.ofHttpStatus(404, null),
        Failure.ofHttpStatus(501, null),
        .{ .kind = .content_filter, .error_name = "content_filter" },
        Failure.ofError(error.TlsCertificateNotVerified, null),
    };
    for (failures) |failure| {
        var retry: Retry = .{};
        try testing.expect(!failure.temporary());
        try testing.expectEqual(Retry.Next.stop, retry.failed(failure, 0));
    }
}

test "transport errors map to the failure kinds the main chat uses" {
    try testing.expectEqual(Failure.Kind.timed_out, Failure.ofError(error.Timeout, .transport_interrupted).kind);
    try testing.expectEqual(Failure.Kind.offline, Failure.ofError(error.ConnectionSetupTimedOut, .connectivity_lost).kind);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofError(error.ConnectionResetByPeer, .transport_interrupted).kind);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofError(error.StreamStalled, .stream_stalled).kind);
    try testing.expectEqualStrings("ConnectionSetupTimedOut", Failure.ofError(error.ConnectionSetupTimedOut, .connectivity_lost).error_name);
    try testing.expect(Failure.ofError(error.LocalAddressGone, .transport_interrupted).network_changed);
    try testing.expect(!Failure.ofError(error.ConnectionResetByPeer, .transport_interrupted).network_changed);
    try testing.expectEqual(Failure.Kind.dropped, Failure.ofHttpStatus(408, null).kind);
    try testing.expectEqual(@as(u16, 503), Failure.ofHttpStatus(503, 3).http_status);
    try testing.expectEqual(@as(?u32, 3_000), Failure.ofHttpStatus(503, 3).retry_after_ms);
    try testing.expectEqual(@as(?u32, null), Failure.ofHttpStatus(401, 3).retry_after_ms);
    for ([_]Failure.Kind{ .offline, .dropped, .timed_out, .server, .rate_limited }) |kind| {
        try testing.expect((Failure{ .kind = kind }).temporary());
    }
}

test "a completion that a filter or the provider ended is a failure, and only the provider's is sent again" {
    const filtered = Failure.ofFinishReason(.content_filter).?;
    try testing.expectEqual(Failure.Kind.content_filter, filtered.kind);
    try testing.expect(!filtered.temporary());
    const provider = Failure.ofFinishReason(.provider_error).?;
    try testing.expectEqual(Failure.Kind.server, provider.kind);
    try testing.expectEqualStrings("provider_error", provider.error_name);
    try testing.expect(provider.temporary());
    for ([_]?types.ProviderFinishReason{ null, .stop, .length, .tool_calls, .other }) |reason| {
        try testing.expectEqual(@as(?Failure, null), Failure.ofFinishReason(reason));
    }
}

test "a provider's failed answer is sent again only when waiting can help" {
    const Case = struct { failed: stream_provider.Failure, kind: Failure.Kind };
    const cases = [_]Case{
        .{ .failed = .{ .kind = .rate_limited, .http_status = .too_many_requests, .retry_after_seconds = 4 }, .kind = .rate_limited },
        .{ .failed = .{ .kind = .unavailable, .http_status = .service_unavailable }, .kind = .server },
        .{ .failed = .{ .kind = .unauthorized, .http_status = .unauthorized }, .kind = .sign_in },
        .{ .failed = .{ .kind = .invalid_request, .http_status = .bad_request }, .kind = .rejected },
        .{ .failed = .{ .kind = .quota_exhausted, .http_status = .too_many_requests }, .kind = .rejected },
        .{ .failed = .{ .kind = .bad_gateway }, .kind = .server },
    };
    for (cases) |case| try testing.expectEqual(case.kind, Failure.ofProvider(case.failed).kind);
    try testing.expectEqual(@as(?u32, 4_000), Failure.ofProvider(cases[0].failed).retry_after_ms);
    try testing.expectEqual(@as(?u32, null), Failure.ofProvider(cases[4].failed).retry_after_ms);
    try testing.expectEqualStrings("unavailable", Failure.ofProvider(cases[1].failed).error_name);
}

test "a review whose provider names its own waits sends again after exactly those, then stops" {
    const waits = [_]u32{ 2_000, 4_000 };
    const failure = Failure.ofProvider(.{ .kind = .unavailable, .http_status = .service_unavailable, .retry_after_seconds = 30, .resend_waits_ms = &waits });
    try testing.expectEqual(@as(?[]const u32, &waits), failure.resend_waits_ms);
    // A failure that never goes again carries no waits.
    try testing.expectEqual(@as(?[]const u32, null), Failure.ofProvider(.{ .kind = .quota_exhausted, .daily_limit = true, .resend_waits_ms = &waits }).resend_waits_ms);

    var retry: Retry = .{};
    try testing.expectEqual(Retry.Next.wait, retry.failed(failure, 1_000));
    try testing.expectEqual(@as(u64, 3_000), waitEnds(&retry, 1_000));
    try testing.expectEqual(Retry.Next.wait, retry.failed(failure, 3_000));
    try testing.expectEqual(@as(u64, 7_000), waitEnds(&retry, 3_000));
    try testing.expectEqual(Retry.Next.stop, retry.failed(failure, 7_000));
}

test "the retry budget reads only test values up to two minutes" {
    try testing.expectEqual(default_budget_ms, budgetFromValue(null));
    try testing.expectEqual(@as(u64, 1_500), budgetFromValue("1500"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("99"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("120001"));
    try testing.expectEqual(default_budget_ms, budgetFromValue("soon"));
}

test "a review's wait counts down to its next try, then names the try it sends, in the main chat's wording" {
    var retry: Retry = .{};
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    try testing.expectEqual(Retry.Next.wait, retry.failed(Failure.ofHttpStatus(503, 3), 0));
    // The wait for try 2 comes after one send.
    const waiting = retry.takeStatus().?;
    try testing.expectEqual(Status.Kind.waiting, waiting.status.kind);
    try testing.expectEqualStrings("Waiting for safety review · in 3s (try 2)", waiting.status.text.slice());
    try testing.expectEqual(@as(u16, 1), waiting.attempt);
    try testing.expectEqual(@as(?u16, 2), retry.nextTry());
    // Each second of the wait plans the next count; the same second plans
    // nothing new.
    try testing.expect(!retry.due(500));
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    const expected = [_][]const u8{
        "Waiting for safety review · in 2s (try 2)",
        "Waiting for safety review · in 1s (try 2)",
    };
    for (expected, 1..) |text, second| {
        try testing.expect(!retry.due(second * 1_000));
        const counted = retry.takeStatus().?;
        try testing.expectEqual(Status.Kind.waiting, counted.status.kind);
        try testing.expectEqualStrings(text, counted.status.text.slice());
        try testing.expectEqual(@as(u16, 1), counted.attempt);
    }
    // The resend is a live line, whose bullet blinks while it is on the wire,
    // and it is the review's second send.
    try testing.expect(retry.due(3_000));
    const resending = retry.takeStatus().?;
    try testing.expectEqual(Status.Kind.retrying, resending.status.kind);
    try testing.expectEqualStrings("Waiting for safety review · retrying (try 2)", resending.status.text.slice());
    try testing.expectEqual(@as(u16, 2), resending.attempt);
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    // A second failure waits for try 3, under the review's name whatever
    // failed.
    try testing.expectEqual(Retry.Next.wait, retry.failed(.{ .kind = .offline, .error_name = "ConnectionRefused" }, 3_500));
    const again = retry.takeStatus().?;
    try testing.expectEqualStrings("Waiting for safety review · in 1s (try 3)", again.status.text.slice());
    try testing.expectEqual(@as(u16, 2), again.attempt);
    try testing.expectEqual(@as(?u16, 3), retry.nextTry());
}

test "a review that stops plans no status line" {
    var retry: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, retry.failed(Failure.ofHttpStatus(401, null), 0));
    try testing.expectEqual(@as(?Retry.Planned, null), retry.takeStatus());
    var long: Retry = .{};
    try testing.expectEqual(Retry.Next.stop, long.failed(Failure.ofHttpStatus(429, 600), 0));
    try testing.expectEqual(@as(?Retry.Planned, null), long.takeStatus());
}

test "authentication_rejected distinguishes 401 unauthorized from 403, 400, and account-change refusals" {
    try testing.expect(Failure.ofHttpStatus(401, null).authentication_rejected);
    try testing.expect(!Failure.ofHttpStatus(403, null).authentication_rejected);
    try testing.expect(!Failure.ofHttpStatus(400, null).authentication_rejected);
    try testing.expect(!Failure.ofHttpStatus(402, null).authentication_rejected);
    try testing.expect(Failure.ofProvider(.{ .kind = .unauthorized }).authentication_rejected);
    try testing.expect(!Failure.ofProvider(.{ .kind = .forbidden }).authentication_rejected);
    try testing.expect(!Failure.ofProvider(.{
        .kind = .unauthorized,
        .http_status = .unauthorized,
        .needs_account_change = true,
    }).authentication_rejected);
    try testing.expect(!Failure.ofProvider(.{
        .kind = .quota_exhausted,
        .http_status = .unauthorized,
    }).authentication_rejected);
}

test "attemptTimeoutMs gives 5s until a send fails, then escalates to 30s, and clamps to remaining budget" {
    try testing.expectEqual(@as(u32, 5_000), attemptTimeoutMs(0, null, 30_000));
    try testing.expectEqual(@as(u32, 10_000), attemptTimeoutMs(0, 120_000, 30_000));
    try testing.expectEqual(@as(u32, 20_000), attemptTimeoutMs(1, 120_000, 30_000));
    try testing.expectEqual(@as(u32, 30_000), attemptTimeoutMs(2, 120_000, 30_000));
    try testing.expectEqual(@as(u32, 30_000), attemptTimeoutMs(9, 120_000, 30_000));
    try testing.expectEqual(@as(u32, 12_000), attemptTimeoutMs(2, 12_000, 30_000));
    try testing.expectEqual(@as(u32, 1_000), attemptTimeoutMs(2, 400, 30_000));
    try testing.expectEqual(@as(u32, 50), attemptTimeoutMs(0, 0, 50));
    try testing.expectEqual(@as(u32, 0), attemptTimeoutMs(0, null, 0));

    var retry: Retry = .{ .budget_ms = 120_000 };
    try testing.expectEqual(@as(?u64, null), retry.remainingBudgetMs(5_000));
    try testing.expectEqual(Retry.Next.wait, retry.failed(Failure.ofHttpStatus(503, null), 10_000));
    try testing.expectEqual(@as(?u64, 120_000), retry.remainingBudgetMs(10_000));
    try testing.expectEqual(@as(?u64, 15_000), retry.remainingBudgetMs(115_000));
    try testing.expectEqual(@as(?u64, 0), retry.remainingBudgetMs(200_000));
}
