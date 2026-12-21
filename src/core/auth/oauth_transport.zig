const std = @import("std");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;

pub const Method = enum {
    get,
    post_form,
    post_json,
};

/// How long a request without its own deadline may take, in milliseconds,
/// in the transport fx sends sign-in requests through (`builtins/gateway.zig`).
pub const default_request_timeout_ms: i64 = 15_000;

pub const Request = struct {
    method: Method,
    url: []const u8,
    payload: ?[]const u8 = null,
    /// Optional preformatted Authorization value, borrowed for this request.
    authorization: ?[]const u8 = null,
    /// Optional DPoP proof header value, borrowed for this request.
    dpop: ?[]const u8 = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    /// Overrides the transport's response size limit for a request whose
    /// body is expected to be larger than an OAuth response.
    max_response_bytes: ?usize = null,
    /// Set on a refresh's requests, from its token request until it saves the
    /// new tokens. Once sent, `Cancellable` never cuts one off: an issuer
    /// that rotates refresh tokens has retired the stored one by the time it
    /// answers, so a dropped answer would sign out every fx process that
    /// shares the sign-in. Only the request's deadline ends it.
    outlives_cancel: bool = false,
    /// Set by a `Cancellable` with `cancel_until_sent` on a request that
    /// `outlives_cancel`. The transport ends the request at a cancel only
    /// until it starts to send.
    send_gate: ?*SendGate = null,
};

/// Decides, once, whether a cancel or the send of a refresh's request wins.
/// A cancel claims the gate only while no send has started, and a send claims
/// it only while no cancel has, so a request is never cut off after it starts
/// to send, and never sent after its cancel won.
pub const SendGate = struct {
    cancel_flag: *std.atomic.Value(bool),
    state: std.atomic.Value(State) = .init(.waiting),

    const State = enum(u8) { waiting, sending, cancelled };

    /// Returns true when a set cancel flag ends the request before its send.
    pub fn cancelBeforeSend(self: *SendGate) bool {
        if (!self.cancel_flag.load(.seq_cst)) return false;
        return self.state.cmpxchgStrong(.waiting, .cancelled, .seq_cst, .seq_cst) == null;
    }

    /// Called before the first byte of the request is written.
    pub fn beginSend(self: *SendGate) error{Cancelled}!void {
        if (self.state.cmpxchgStrong(.waiting, .sending, .seq_cst, .seq_cst) != null) return error.Cancelled;
    }

    /// True once a cancel ended the request before its send.
    pub fn cancelled(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .cancelled;
    }

    /// True once the request started to send.
    fn sent(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .sending;
    }
};

pub const Disposition = enum {
    accepted,
    rejected,
};

pub const Response = struct {
    /// `accepted` only for a 200.
    disposition: Disposition,
    /// Owned bytes allocated with the allocator passed to `Provider.execute`.
    body: []u8,
    /// The HTTP status, or 0 when the transport doesn't say. Every transport
    /// fx sends requests through sets it, so `redirected` sees each 3xx and
    /// `refusedByIssuer` each refusal. A caller that takes any 2xx, as an
    /// RFC 7009 revocation does, reads it.
    status: u16 = 0,
    /// Optional `DPoP-Nonce` response header, owned by `Response`.
    dpop_nonce: ?[]u8 = null,
    /// Optional `Date` response header, owned by `Response`.
    date_header: ?[]u8 = null,

    pub fn deinit(self: *Response, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        if (self.dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
        if (self.date_header) |date| alloc.free(date);
        self.* = .{
            .disposition = .rejected,
            .body = &.{},
        };
    }

    /// True for a 3xx. No transport follows one, so its body is not the
    /// answer of the endpoint fx asked, and a caller fails it unread.
    /// `status == 0` returns false.
    pub fn redirected(self: Response) bool {
        return self.status >= 300 and self.status <= 399;
    }

    /// True when the response was accepted and carries an explicit HTTP 200
    /// status. `status == 0` (unspecified status) is never accepted.
    pub fn isAccepted(self: Response) bool {
        return self.disposition == .accepted and self.status == 200;
    }

    /// True for a 4xx other than 429 (`status == 0` returns false). Refresh
    /// retirement is further restricted by each provider: Vercel and Grok
    /// require HTTP 400 with parsed JSON `error == "invalid_grant"`, and Codex
    /// requires HTTP 400 or 401 with a parsed terminal JSON error code. A 3xx,
    /// a 429, or a 5xx can be a proxy's or a CDN's page and passes on a retry,
    /// so the login stays whatever its body says. MCP logins keep the same rule
    /// in `src/mcp/auth/oauth.zig` `refreshRefusal`, since `src/mcp/` imports
    /// only `std` and its own files.
    pub fn refusedByIssuer(self: Response) bool {
        return self.status >= 400 and self.status <= 499 and self.status != 429;
    }

    /// Transfers ownership of `body` to the caller.
    pub fn takeBody(self: *Response) []u8 {
        const body = self.body;
        self.body = &.{};
        return body;
    }
};

/// Maximum OAuth error code byte length copied out of an error JSON body.
pub const max_error_code_bytes: usize = 128;

/// Parses `body` inside `secret.Wiping` as a JSON object and returns a bounded
/// owned copy of its string `error` field, or (when `allow_nested_code` is true
/// and `error` is a JSON object) its string `error.code` field. Returns null
/// for non-JSON, HTML, malformed JSON, non-object JSON, missing/non-string
/// fields, empty values, or values longer than `max_error_code_bytes`. Every
/// intermediate parse allocation is wiped before returning (`RULES.md` R4.8).
/// The caller owns a non-null result and must release it with
/// `secret.zeroAndFree`.
pub fn parseOAuthErrorCode(
    alloc: Allocator,
    body: []const u8,
    allow_nested_code: bool,
) Allocator.Error!?[]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const err_value = parsed.value.object.get("error") orelse return null;
    const code = switch (err_value) {
        .string => |value| value,
        .object => |object| if (allow_nested_code) blk: {
            const nested = object.get("code") orelse return null;
            break :blk switch (nested) {
                .string => |value| value,
                else => return null,
            };
        } else return null,
        else => return null,
    };
    if (code.len == 0 or code.len > max_error_code_bytes) return null;
    return try alloc.dupe(u8, code);
}

/// True when `body` parses via `parseOAuthErrorCode` to any entry in `codes`.
pub fn hasOAuthErrorCode(
    alloc: Allocator,
    body: []const u8,
    allow_nested_code: bool,
    codes: []const []const u8,
) Allocator.Error!bool {
    const code = (try parseOAuthErrorCode(alloc, body, allow_nested_code)) orelse return false;
    defer secret.zeroAndFree(alloc, code);
    for (codes) |expected| {
        if (std.mem.eql(u8, code, expected)) return true;
    }
    return false;
}

pub const ExecuteFn = *const fn (
    ?*anyopaque,
    Allocator,
    Request,
) anyerror!Response;

pub const Provider = struct {
    context: ?*anyopaque = null,
    execute_fn: ExecuteFn,

    pub fn execute(self: Provider, alloc: Allocator, request: Request) !Response {
        return self.execute_fn(self.context, alloc, request);
    }
};

/// Sends every request through `inner` with `cancel_flag` set, so the owner
/// of a background request can stop it. A request that `outlives_cancel` is
/// not sent once cancelled, and runs to the end once sent. With
/// `cancel_until_sent`, the cancel also ends such a request while it has not
/// started to send (`SendGate`). Once one such request has started to send,
/// the refresh's later ones, such as Grok's userinfo request, ignore the
/// cancel too: the issuer has already retired the stored refresh token, so
/// the refresh must run to its end and save the new one. It carries one
/// refresh, so make one for each. Must outlive the requests it sends.
pub const Cancellable = struct {
    inner: Provider,
    cancel_flag: *std.atomic.Value(bool),
    cancel_until_sent: bool = false,
    refresh_sent: std.atomic.Value(bool) = .init(false),

    pub fn provider(self: *Cancellable) Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *Cancellable = @ptrCast(@alignCast(raw.?));
        if (request.outlives_cancel) return self.executeRefresh(alloc, request);
        var bounded = request;
        bounded.cancel_flag = self.cancel_flag;
        return self.inner.execute(alloc, bounded);
    }

    fn executeRefresh(self: *Cancellable, alloc: Allocator, request: Request) !Response {
        if (self.refresh_sent.load(.seq_cst)) return self.inner.execute(alloc, request);
        if (self.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (!self.cancel_until_sent) {
            self.refresh_sent.store(true, .seq_cst);
            return self.inner.execute(alloc, request);
        }
        var gate: SendGate = .{ .cancel_flag = self.cancel_flag };
        defer if (gate.sent()) self.refresh_sent.store(true, .seq_cst);
        var gated = request;
        gated.send_gate = &gate;
        return self.inner.execute(alloc, gated);
    }
};

fn unavailable(
    _: ?*anyopaque,
    _: Allocator,
    _: Request,
) !Response {
    return error.OAuthTransportUnavailable;
}

test "cancellable transport adds its cancel flag to every request" {
    const Recorder = struct {
        seen: ?*std.atomic.Value(bool) = null,

        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.seen = request.cancel_flag;
            return .{ .disposition = .accepted, .body = &.{} };
        }
    };
    var recorder: Recorder = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var cancellable: Cancellable = .{
        .inner = .{ .context = &recorder, .execute_fn = Recorder.execute },
        .cancel_flag = &cancel,
    };
    var response = try cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test" });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqual(&cancel, recorder.seen.?);

    // A refresh's request runs without the flag, so a cancel never cuts it off.
    recorder.seen = &cancel;
    var refresh = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer refresh.deinit(std.testing.allocator);
    try std.testing.expect(recorder.seen == null);
    // Once cancelled, a refresh that has not sent is never sent.
    var next_refresh: Cancellable = .{
        .inner = .{ .context = &recorder, .execute_fn = Recorder.execute },
        .cancel_flag = &cancel,
    };
    recorder.seen = &cancel;
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, next_refresh.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectEqual(&cancel, recorder.seen.?);
}

test "a refresh stopped by a cancel before its send returns Cancelled" {
    const Lookup = struct {
        cancel: *std.atomic.Value(bool),
        polls: usize = 0,

        // Stands in for a lookup that hangs: it polls until a cancel arrives,
        // and never sends.
        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            while (self.polls < 1000) : (self.polls += 1) {
                if (self.polls == 2) self.cancel.store(true, .seq_cst);
                if (gate.cancelBeforeSend()) return error.Cancelled;
            }
            return error.TestUnexpectedResult;
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var lookup: Lookup = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{
        .inner = .{ .context = &lookup, .execute_fn = Lookup.execute },
        .cancel_flag = &cancel,
        .cancel_until_sent = true,
    };
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectEqual(@as(usize, 2), lookup.polls);
}

test "a refresh that has started to send ignores a cancel" {
    const Answer = struct {
        cancel: *std.atomic.Value(bool),

        fn execute(raw: ?*anyopaque, _: Allocator, request: Request) !Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const gate = request.send_gate orelse return error.TestUnexpectedResult;
            try gate.beginSend();
            self.cancel.store(true, .seq_cst);
            if (gate.cancelBeforeSend()) return error.TestUnexpectedResult;
            return .{ .disposition = .accepted, .body = try std.testing.allocator.dupe(u8, "tokens") };
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    var answer: Answer = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{
        .inner = .{ .context = &answer, .execute_fn = Answer.execute },
        .cancel_flag = &cancel,
        .cancel_until_sent = true,
    };
    var response = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer response.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("tokens", response.body);
}

test "a send gate lets a cancel win only before the send starts" {
    var cancel = std.atomic.Value(bool).init(true);
    var cancelled_first: SendGate = .{ .cancel_flag = &cancel };
    try std.testing.expect(cancelled_first.cancelBeforeSend());
    try std.testing.expect(cancelled_first.cancelled());
    try std.testing.expectError(error.Cancelled, cancelled_first.beginSend());

    cancel.store(false, .seq_cst);
    var sent_first: SendGate = .{ .cancel_flag = &cancel };
    try sent_first.beginSend();
    cancel.store(true, .seq_cst);
    try std.testing.expect(!sent_first.cancelBeforeSend());
    try std.testing.expect(!sent_first.cancelled());
}

/// Stands in for an issuer whose refresh sends two requests, as Grok's token
/// and userinfo requests do. The cancel comes during the first request,
/// before or after it starts to send. Like the real transport, a gate or a
/// cancel flag on a request ends it at a cancel.
const TwoRequestRefresh = struct {
    cancel: *std.atomic.Value(bool),
    cancel_before_send: bool = false,
    calls: usize = 0,

    fn provider(self: *TwoRequestRefresh) Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *TwoRequestRefresh = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1 and self.cancel_before_send) self.cancel.store(true, .seq_cst);
        if (request.send_gate) |gate| {
            if (gate.cancelBeforeSend()) return error.Cancelled;
            try gate.beginSend();
        }
        if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        if (self.calls == 1) self.cancel.store(true, .seq_cst);
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, if (self.calls == 1) "tokens" else "account") };
    }
};

test "a cancel after a refresh starts to send lets the rest of the refresh run" {
    for ([_]bool{ false, true }) |cancel_until_sent| {
        var cancel = std.atomic.Value(bool).init(false);
        var issuer: TwoRequestRefresh = .{ .cancel = &cancel };
        var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = cancel_until_sent };
        var token = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
        defer token.deinit(std.testing.allocator);
        try std.testing.expect(cancel.load(.seq_cst));

        var account = try cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/userinfo", .outlives_cancel = true });
        defer account.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("account", account.body);
        try std.testing.expectEqual(@as(usize, 2), issuer.calls);
    }
}

test "a refresh cancelled before its first send sends none of its later requests" {
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: TwoRequestRefresh = .{ .cancel = &cancel, .cancel_before_send = true };
    var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true }));
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/userinfo", .outlives_cancel = true }));
    try std.testing.expectEqual(@as(usize, 1), issuer.calls);
}

test "a cancel after a refresh sent still cuts off a request outside the refresh" {
    var cancel = std.atomic.Value(bool).init(false);
    var issuer: TwoRequestRefresh = .{ .cancel = &cancel };
    var cancellable: Cancellable = .{ .inner = issuer.provider(), .cancel_flag = &cancel, .cancel_until_sent = true };
    var token = try cancellable.provider().execute(std.testing.allocator, .{ .method = .post_form, .url = "https://issuer.test/token", .outlives_cancel = true });
    defer token.deinit(std.testing.allocator);
    try std.testing.expectError(error.Cancelled, cancellable.provider().execute(std.testing.allocator, .{ .method = .get, .url = "https://issuer.test/models" }));
}

pub const unavailable_provider = Provider{
    .execute_fn = unavailable,
};

test "only a 4xx other than 429 is a refusal by the issuer" {
    const cases = [_]struct { status: u16, refused: bool }{
        .{ .status = 0, .refused = false },
        .{ .status = 200, .refused = false },
        .{ .status = 399, .refused = false },
        .{ .status = 400, .refused = true },
        .{ .status = 428, .refused = true },
        .{ .status = 429, .refused = false },
        .{ .status = 430, .refused = true },
        .{ .status = 499, .refused = true },
        .{ .status = 500, .refused = false },
    };
    for (cases) |case| {
        const response: Response = .{ .disposition = .rejected, .body = &.{}, .status = case.status };
        try std.testing.expectEqual(case.refused, response.refusedByIssuer());
    }
}

test "response transfers owned bytes exactly once" {
    var response = Response{
        .disposition = .accepted,
        .body = try std.testing.allocator.dupe(u8, "secret"),
        .dpop_nonce = try std.testing.allocator.dupe(u8, "nonce-secret"),
        .date_header = try std.testing.allocator.dupe(u8, "Thu, 01 Jan 1970 00:00:00 GMT"),
    };
    const body = response.takeBody();
    defer secret.zeroAndFree(std.testing.allocator, body);

    response.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), response.body.len);
    try std.testing.expect(response.dpop_nonce == null);
    try std.testing.expect(response.date_header == null);
    try std.testing.expectEqualStrings("secret", body);
}

test "status zero is never redirected, refusedByIssuer, or accepted" {
    const accepted_zero: Response = .{ .disposition = .accepted, .body = &.{}, .status = 0 };
    try std.testing.expect(!accepted_zero.redirected());
    try std.testing.expect(!accepted_zero.refusedByIssuer());
    try std.testing.expect(!accepted_zero.isAccepted());

    const rejected_zero: Response = .{ .disposition = .rejected, .body = &.{}, .status = 0 };
    try std.testing.expect(!rejected_zero.redirected());
    try std.testing.expect(!rejected_zero.refusedByIssuer());
    try std.testing.expect(!rejected_zero.isAccepted());

    const accepted_ok: Response = .{ .disposition = .accepted, .body = &.{}, .status = 200 };
    try std.testing.expect(accepted_ok.isAccepted());

    const accepted_mismatch: Response = .{ .disposition = .accepted, .body = &.{}, .status = 403 };
    try std.testing.expect(!accepted_mismatch.isAccepted());
}

test "parseOAuthErrorCode extracts bounded top-level and nested codes and wipes intermediate memory" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();

    const top = (try parseOAuthErrorCode(alloc, "{\"error\":\"invalid_grant\",\"token\":\"SECRET_MARK\"}", false)).?;
    try std.testing.expectEqualStrings("invalid_grant", top);
    secret.zeroAndFree(alloc, top);

    // Nested error.code is returned only when requested.
    try std.testing.expect((try parseOAuthErrorCode(alloc, "{\"error\":{\"code\":\"refresh_token_expired\",\"detail\":\"\\u0053ECRET_MARK\"}}", false)) == null);
    const nested = (try parseOAuthErrorCode(alloc, "{\"error\":{\"code\":\"refresh_token_expired\",\"detail\":\"\\u0053ECRET_MARK\"}}", true)).?;
    try std.testing.expectEqualStrings("refresh_token_expired", nested);
    secret.zeroAndFree(alloc, nested);

    // Non-JSON, HTML, non-object, empty, malformed, and unrelated fields yield null.
    for ([_][]const u8{
        "",
        "<html>\"invalid_grant\"</html>",
        "[]",
        "\"invalid_grant\"",
        "null",
        "{\"error\":\"\"}",
        "{\"error\":400}",
        "{\"error\":{\"message\":\"invalid_grant\"}}",
        "{\"error_description\":\"invalid_grant\"}",
        "{\"error\":\"invalid_grant\"",
    }) |body| {
        try std.testing.expect((try parseOAuthErrorCode(alloc, body, true)) == null);
    }

    // Overlong error codes are ignored.
    const too_long: [max_error_code_bytes + 1]u8 = @splat('a');
    const overlong_json = try alloc.print("{{\"error\":\"{s}\"}}", .{too_long[0..]});
    defer alloc.free(overlong_json);
    try std.testing.expect((try parseOAuthErrorCode(alloc, overlong_json, true)) == null);

    try std.testing.expect(try hasOAuthErrorCode(alloc, "{\"error\":\"invalid_grant\"}", false, &.{"invalid_grant"}));
    try std.testing.expect(!try hasOAuthErrorCode(alloc, "{\"error\":\"invalid_request\"}", false, &.{"invalid_grant"}));
    try scan.expectWiped();
}

fn fuzzOAuthErrorClassify(_: void, smith: *std.testing.Smith) anyerror!void {
    const alloc = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const body = buffer[0..len];

    if (try parseOAuthErrorCode(alloc, body, false)) |code| {
        defer secret.zeroAndFree(alloc, code);
        try std.testing.expect(code.len > 0 and code.len <= max_error_code_bytes);
    }
    if (try parseOAuthErrorCode(alloc, body, true)) |code| {
        defer secret.zeroAndFree(alloc, code);
        try std.testing.expect(code.len > 0 and code.len <= max_error_code_bytes);
    }
    _ = try hasOAuthErrorCode(alloc, body, true, &.{ "invalid_grant", "refresh_token_expired" });
}

test "oauth_error_classify: OAuth error codes parse or refuse on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzOAuthErrorClassify, .{
        .corpus = &@import("fuzz_seed").slices(.{
            "",
            "{}",
            "{\"error\":\"invalid_grant\"}",
            "{\"error\":{\"code\":\"refresh_token_expired\"}}",
            "<html>\"invalid_grant\"</html>",
            "{\"error\":400}",
        }),
    });
}
