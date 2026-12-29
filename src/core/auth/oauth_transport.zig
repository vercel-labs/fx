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
    /// The HTTP status, or 0 when the transport doesn't say (for example,
    /// an opaque or host-followed redirect on the JS host). Every other
    /// response sets it, so `redirected` sees each 3xx and `refusedByIssuer`
    /// each refusal. A caller that accepts any 2xx beyond RFC 7009 section
    /// 2.2's 200, such as token revocation, calls `isSuccess`.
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

    /// True for any 2xx status (`200..=299`), or `disposition == .accepted`
    /// when `status == 0` (the transport reported no status). When `status`
    /// is non-zero it decides regardless of `disposition`, so callers need
    /// no separate `redirected` check. Callers requiring strictly 200 (such
    /// as token endpoints) keep checking `disposition == .accepted`; this
    /// helper assumes transports set `.accepted` only for 200 when `status`
    /// is 0.
    pub fn isSuccess(self: Response) bool {
        if (self.status == 0) return self.disposition == .accepted;
        return self.status >= 200 and self.status <= 299;
    }

    /// True for a 3xx. No transport follows one, so its body is not the
    /// answer of the endpoint fx asked, and a caller fails it unread.
    pub fn redirected(self: Response) bool {
        return self.status >= 300 and self.status <= 399;
    }

    /// True for a 4xx other than 429: the only answer whose body can end a
    /// saved login, such as a refresh's `invalid_grant`. A 3xx, a 429, or a
    /// 5xx can be a proxy's or a CDN's page and passes on a retry, so the
    /// login stays whatever its body says. MCP logins keep the same rule in
    /// `src/mcp/auth/oauth.zig` `refreshRefusal`, since `src/mcp/` imports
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

test "isSuccess accepts 2xx statuses and falls back to disposition when status is 0" {
    const cases = [_]struct { status: u16, accepted: bool, rejected: bool }{
        .{ .status = 0, .accepted = true, .rejected = false },
        .{ .status = 199, .accepted = false, .rejected = false },
        .{ .status = 200, .accepted = true, .rejected = true },
        .{ .status = 201, .accepted = true, .rejected = true },
        .{ .status = 204, .accepted = true, .rejected = true },
        .{ .status = 299, .accepted = true, .rejected = true },
        .{ .status = 300, .accepted = false, .rejected = false },
        .{ .status = 302, .accepted = false, .rejected = false },
        .{ .status = 400, .accepted = false, .rejected = false },
        .{ .status = 500, .accepted = false, .rejected = false },
        .{ .status = 600, .accepted = false, .rejected = false },
        .{ .status = 999, .accepted = false, .rejected = false },
        .{ .status = 1023, .accepted = false, .rejected = false },
        .{ .status = 65535, .accepted = false, .rejected = false },
    };
    for (cases) |c| {
        const acc: Response = .{ .disposition = .accepted, .body = &.{}, .status = c.status };
        const rej: Response = .{ .disposition = .rejected, .body = &.{}, .status = c.status };
        try std.testing.expectEqual(c.accepted, acc.isSuccess());
        try std.testing.expectEqual(c.rejected, rej.isSuccess());
    }
    var r: Response = .{ .disposition = .rejected, .body = &.{}, .status = 204 };
    r.deinit(std.testing.allocator);
    try std.testing.expect(!r.isSuccess());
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
