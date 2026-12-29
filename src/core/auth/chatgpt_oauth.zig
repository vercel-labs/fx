const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const jwt_claims = @import("jwt_claims.zig");
const credentials = @import("credentials.zig");
const browser_callback = @import("browser_callback.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_flow = @import("login_flow.zig");
const login_plan = @import("plan.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const subscription_logout = @import("subscription_logout.zig");
const types = @import("../shared/types.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");

const Allocator = std.mem.Allocator;
const FormBody = oauth.FormBody;
const pkceChallengeAlloc = oauth.pkceChallengeAlloc;
const randomUrlSafeSecret = oauth.randomUrlSafeSecret;

pub const client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const token_url = "https://auth.openai.com/oauth/token";
pub const issuer_url = "https://auth.openai.com";
const revoke_url = "https://auth.openai.com/oauth/revoke";
const e2e_token_url_env = "FX_TEST_CHATGPT_TOKEN_URL";
const e2e_issuer_url_env = "FX_TEST_CHATGPT_ISSUER_URL";
const e2e_revoke_url_env = "FX_TEST_CHATGPT_REVOKE_URL";
const jwt_auth_claim = "https://api.openai.com/auth";
const browser_scope = "openid profile email offline_access api.connectors.read api.connectors.invoke";
const browser_callback_ports = [_]u16{ 1455, 1457 };
const browser_login_timeout_seconds: i64 = 5 * 60;

pub const RefreshMode = union(enum) {
    if_needed,
    force,
    stored,
    /// OpenAI rejected this access token: rotate only as
    /// `oauth.rejectedLoginRotates` decides, so a login another fx already
    /// refreshed is used as it is.
    replace_rejected: []const u8,
};

pub const Access = struct {
    access_token: []u8,
    account_id: []u8,
    refresh_after_ms: i64,

    pub fn deinit(self: *Access, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        alloc.free(self.account_id);
        self.* = undefined;
    }
};

const TokenSet = oauth.BrowserTokenSet;

const BrowserLoginContext = struct {
    listener: ?std.Io.net.Server,
    redirect_uri: []u8,
    code_verifier: []u8,
    state: []u8,
    pending_callback: ?browser_callback.Accepted(BrowserCallback) = null,

    fn deinit(self: *BrowserLoginContext, alloc: Allocator) void {
        self.finishCallback(alloc, false);
        self.closeListener();
        alloc.free(self.redirect_uri);
        secret.zeroAndFree(alloc, self.code_verifier);
        secret.zeroAndFree(alloc, self.state);
        self.* = undefined;
    }

    /// The callback ports are fixed, so a newer sign-in may listen on the same
    /// one: a listener left open could take that sign-in's browser callback.
    fn closeListener(self: *BrowserLoginContext) void {
        if (self.listener) |*listener| {
            listener.deinit(io_mod.getIo());
            self.listener = null;
        }
    }

    fn finishCallback(self: *BrowserLoginContext, alloc: Allocator, saved: bool) void {
        var callback = self.pending_callback orelse return;
        self.pending_callback = null;
        defer callback.deinit();
        defer callback.callback.deinit(alloc);
        callback.respond(if (saved) .ok else .failed) catch |err| {
            debug_trace.logf("auth", "Codex completion response failed err={s}", .{@errorName(err)});
        };
    }
};

const PreparedBrowserLogin = struct {
    prepared: login_flow.PreparedLogin,
    context: *BrowserLoginContext,
};

pub fn startSignIn(
    runtime: *login_flow.SignInRuntime,
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !bool {
    try credentials.requireSignInStorage(.chatgpt_subscription);
    const browser = try prepareBrowserSignIn(alloc);
    return runtime.startPrepared(
        alloc,
        browser.prepared,
        .{
            .ctx = browser.context,
            .deinit_ctx = deinitBrowserLoginContext,
            .oauth_transport = transport,
            .poll = .{
                .ctx = browser.context,
                .poll_device_token = pollBrowserToken,
            },
            .complete = completeSignIn,
            .save = saveSignIn,
            .finish = finishSignIn,
        },
    );
}

fn prepareBrowserSignIn(alloc: Allocator) !PreparedBrowserLogin {
    const configured_issuer = try configuredEndpoint(alloc, e2e_issuer_url_env, issuer_url);
    defer alloc.free(configured_issuer);
    const configured_token_endpoint = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    var token_endpoint_owned = true;
    errdefer if (token_endpoint_owned) alloc.free(configured_token_endpoint);

    var listener = try bindBrowserCallback(io_mod.getenv(e2e_issuer_url_env) != null);
    var listener_owned = true;
    errdefer if (listener_owned) listener.deinit(io_mod.getIo());
    const callback_port = listener.socket.address.getPort();
    const redirect_uri = try alloc.print(
        "http://localhost:{d}/auth/callback",
        .{callback_port},
    );
    errdefer alloc.free(redirect_uri);
    const code_verifier = try randomUrlSafeSecret(alloc);
    errdefer secret.zeroAndFree(alloc, code_verifier);
    const state = try randomUrlSafeSecret(alloc);
    errdefer secret.zeroAndFree(alloc, state);
    const code_challenge = try pkceChallengeAlloc(alloc, code_verifier);
    defer alloc.free(code_challenge);
    const authorization_url = try buildBrowserAuthorizationUrl(
        alloc,
        configured_issuer,
        redirect_uri,
        code_challenge,
        state,
    );
    var authorization_url_owned = true;
    errdefer if (authorization_url_owned) alloc.free(authorization_url);

    var prepared = try login_flow.prepareBrowserLogin(alloc, .{
        .issuer = configured_issuer,
        .authorization_endpoint_suffix = "/oauth/authorize",
        .token_endpoint = configured_token_endpoint,
        .verification_uri = authorization_url,
        .client_id = client_id,
        .expires_in = browser_login_timeout_seconds,
    });
    token_endpoint_owned = false;
    authorization_url_owned = false;
    errdefer prepared.deinit(alloc);

    const context = try alloc.create(BrowserLoginContext);
    errdefer alloc.destroy(context);
    context.* = .{
        .listener = listener,
        .redirect_uri = redirect_uri,
        .code_verifier = code_verifier,
        .state = state,
    };
    listener_owned = false;

    return .{
        .prepared = prepared,
        .context = context,
    };
}

fn deinitBrowserLoginContext(raw: ?*anyopaque, alloc: Allocator) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.deinit(alloc);
    alloc.destroy(context);
}

fn bindBrowserCallback(e2e: bool) !std.Io.net.Server {
    if (e2e) {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return address.listen(io_mod.getIo(), .{ .reuse_address = true });
    }
    for (browser_callback_ports) |port| {
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        return address.listen(io_mod.getIo(), .{ .reuse_address = true }) catch |err| switch (err) {
            error.AddressInUse => continue,
            else => return err,
        };
    }
    return error.ChatGptOAuthCallbackPortUnavailable;
}

fn pollBrowserToken(
    raw: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    _: []const u8,
    _: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !oauth.PollResult {
    if (comptime host_target.is_wasm) return error.ChatGptOAuthUnavailable;
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    // A failed poll ends the sign-in, so its fixed port is free for the next one.
    errdefer context.closeListener();
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const listener = if (context.listener) |*server| server else return error.ChatGptOAuthCallbackListenerFailed;
    var accepted = (try awaitBrowserCallback(
        alloc,
        listener,
        context.state,
        cancel_flag,
    )) orelse return .pending;
    context.closeListener();
    var callback_owned = true;
    defer if (callback_owned) {
        accepted.callback.deinit(alloc);
        accepted.deinit();
    };

    var token = exchangeAuthorizationCodeForRedirectWithBounds(
        alloc,
        transport,
        metadata.token_endpoint,
        accepted.callback.code,
        context.code_verifier,
        context.redirect_uri,
        cancel_flag,
        deadline,
    ) catch |err| {
        accepted.respond(.failed) catch {};
        return err;
    };
    errdefer token.deinit(alloc);

    const result = try oauth.takeBrowserPollResult(alloc, &token);
    context.pending_callback = accepted;
    callback_owned = false;
    return result;
}

const BrowserCallbackParserContext = struct {
    expected_state: []const u8,
};

fn awaitBrowserCallback(
    alloc: Allocator,
    listener: *std.Io.net.Server,
    expected_state: []const u8,
    cancel_flag: *std.atomic.Value(bool),
) !?browser_callback.Accepted(BrowserCallback) {
    var parser_context = BrowserCallbackParserContext{ .expected_state = expected_state };
    return browser_callback.await(
        BrowserCallback,
        classifyBrowserCallback,
        alloc,
        listener,
        &parser_context,
        cancel_flag,
        null,
    ) catch |err| switch (err) {
        error.OAuthCallbackListenerFailed => error.ChatGptOAuthCallbackListenerFailed,
        else => err,
    };
}

fn classifyBrowserCallback(
    raw: ?*anyopaque,
    alloc: Allocator,
    target: []const u8,
) browser_callback.ParseResult(BrowserCallback) {
    const context: *BrowserCallbackParserContext = @ptrCast(@alignCast(raw.?));
    const callback = parseBrowserCallbackTarget(alloc, target, context.expected_state) catch |err| switch (err) {
        error.InvalidChatGptOAuthCallback, error.ChatGptOAuthStateMismatch => {
            if (err == error.ChatGptOAuthStateMismatch) {
                debug_trace.logf("auth", "ChatGPT callback ignored: state belongs to another attempt", .{});
            }
            return .unrelated;
        },
        else => return .{ .failed = err },
    };
    return .{ .accepted = callback };
}

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    _: oauth_transport.Provider,
    _: []const u8,
    _: []const u8,
    token: *oauth.TokenSet,
) !login_flow.SignInCompletion {
    const refresh_token = token.refresh_token orelse return error.ChatGptRefreshTokenMissing;
    const account_id = try extractAccountId(alloc, token.access_token);
    errdefer alloc.free(account_id);
    // The session store refuses to save this ID, so report a sign-in failure
    // now instead of a storage failure after sign-in succeeds.
    if (!types.validCredentialAccountId(account_id)) return error.InvalidChatGptAccessToken;
    const duration_ms = std.math.mul(i64, token.expires_in, std.time.ms_per_s) catch
        return error.InvalidChatGptOAuthResponse;
    const expires_at_ms = std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidChatGptOAuthResponse;
    const completion: login_flow.SignInCompletion = .{ .chatgpt = .{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    } };
    token.access_token = &.{};
    token.refresh_token = null;
    return completion;
}

fn saveSignIn(_: ?*anyopaque, alloc: Allocator, completion: login_flow.SignInCompletion, gate: login_flow.SaveGate) !void {
    const session = switch (completion) {
        .chatgpt => |session| session,
        .vercel, .grok, .google => return error.InvalidSignInCompletion,
    };
    try chatgpt_session.saveNewSessionGated(alloc, session, gate);
}

fn finishSignIn(raw: ?*anyopaque, alloc: Allocator, saved: bool) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.finishCallback(alloc, saved);
    // The worker ended, also on a timeout or cancel no poll saw.
    context.closeListener();
}

pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
) !void {
    // A hung-up terminal ends the sign-in before any request or address (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts` "fx login codex with stdin hung up and stdout captured prints no address and makes no request").
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    var runtime: login_flow.SignInRuntime = .{};
    defer {
        // A Ctrl+C or a hang-up after the grant leaves its tokens to the next
        // `fx login`, `fx logout`, or TUI start, which revokes them.
        _ = runtime.cancel(alloc);
        runtime.keepDiscarded(alloc, .codex);
        runtime.deinit(alloc);
    }
    if (!try startSignIn(&runtime, alloc, transport)) return error.ChatGptLoginBusy;

    const authorization_url = (try runtime.browserUrlAlloc(alloc)) orelse
        return error.ChatGptAuthorizationUrlMissing;
    defer alloc.free(authorization_url);
    try writeStdout("Open this URL to sign in with Codex:\n");
    try writeStdout(authorization_url);
    try writeStdout("\n\nWaiting for browser authorization...\n");
    if (terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) {
        _ = url_opener.open(alloc, authorization_url) catch false;
    }

    while (true) {
        switch (runtime.pollTransition(alloc)) {
            .none => {
                try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
                try io_mod.getIo().sleep(.fromMilliseconds(50), .awake);
            },
            .succeeded => |completion| {
                var owned = completion;
                defer owned.deinit(alloc);
                return;
            },
            .failed => |err| return err,
            .cancelled => return error.Cancelled,
        }
    }
}

const sign_out = subscription_logout.Provider(chatgpt_session, .codex, revokeToken, "Codex");
/// Deletes the saved Codex login, then revokes its refresh token at OpenAI.
pub const logout = sign_out.logout;
pub const logoutLocally = sign_out.logoutLocally;
pub const retryKeptSignOuts = sign_out.retryKeptSignOuts;

/// Revokes a Codex refresh token at OpenAI, which ends its login there.
pub fn revokeToken(alloc: Allocator, transport: oauth_transport.Provider, token: []const u8) !void {
    const endpoint_url = try configuredEndpoint(alloc, e2e_revoke_url_env, revoke_url);
    defer alloc.free(endpoint_url);
    try oauth.revokeToken(alloc, transport, endpoint_url, client_id, token, .refresh_token);
}

pub fn sourceExists(alloc: Allocator) !bool {
    var session = (try chatgpt_session.load(alloc)) orelse return false;
    defer session.deinit(alloc);
    return true;
}

pub fn loadAccess(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mode: RefreshMode,
) !?Access {
    return loadSessionAccess(Access, chatgpt_session, "Codex", refreshSession, alloc, transport, mode);
}

pub fn loadSessionAccess(
    comptime AccessType: type,
    comptime SessionStore: type,
    comptime trace_label: []const u8,
    comptime refresh_session: anytype,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mode: anytype,
) !?AccessType {
    if (mode == .stored) {
        var session = (try SessionStore.load(alloc)) orelse return null;
        defer session.deinit(alloc);
        return takeSessionAccess(AccessType, SessionStore, &session);
    }

    var mutation = (try SessionStore.beginExistingMutation()) orelse return null;
    defer mutation.deinit();
    var session = (try mutation.load(alloc)) orelse return null;
    defer session.deinit(alloc);

    const expired = session.expired(io_mod.milliTimestamp());
    const rotate = switch (mode) {
        .if_needed, .stored => expired,
        .force => true,
        .replace_rejected => |rejected| oauth.rejectedLoginRotates(session.access_token, rejected, expired),
    };
    if (rotate) {
        try refresh_session(alloc, transport, &mutation, &session);
    } else if (mode == .replace_rejected) {
        debug_trace.logf("auth", trace_label ++ " refresh skipped reason=saved_login_replaced", .{});
    }
    return takeSessionAccess(AccessType, SessionStore, &session);
}

fn takeSessionAccess(comptime AccessType: type, comptime SessionStore: type, session: *SessionStore.Session) AccessType {
    const access_token = session.access_token;
    session.access_token = &.{};
    const account_id = session.account_id;
    session.account_id = &.{};
    return .{
        .access_token = access_token,
        .account_id = account_id,
        .refresh_after_ms = SessionStore.refreshDeadlineMs(session.expires_at_ms),
    };
}

fn refreshSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mutation: *chatgpt_session.Mutation,
    session: *chatgpt_session.Session,
) !void {
    try mutation.requireWritable();
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    try body.writer.writeAll("{\"client_id\":");
    try text_utils.writeJsonCompact(client_id, &body.writer);
    try body.writer.writeAll(",\"grant_type\":\"refresh_token\",\"refresh_token\":");
    try text_utils.writeJsonCompact(session.refresh_token, &body.writer);
    try body.writer.writeByte('}');
    // The request has its whole budget from a fresh stamp, so another fx
    // waits for this one however slowly the issuer answers.
    mutation.restamp();
    var token = requestRefreshToken(alloc, transport, body.written()) catch |err| {
        _ = try settleFailedRefresh(alloc, mutation, session.*, refreshFailure(err), null);
        return err;
    };
    defer token.deinit(alloc);
    const openai_rotated = token.refresh_token != null;

    var replacement = refreshReplacement(alloc, &token, session.*) catch |err| {
        _ = try settleFailedRefresh(alloc, mutation, session.*, refreshFailure(err), token.refresh_token);
        return err;
    };
    errdefer replacement.deinit(alloc);
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "Codex refresh save failed err={s}", .{@errorName(err)});
        const rotated = if (openai_rotated) replacement.refresh_token else null;
        const settled = try settleFailedRefresh(alloc, mutation, session.*, .save_failed, rotated);
        // The kept login holds the rotated token, so a later refresh can use it.
        if (settled == .keep_with_rotated_token) return error.CredentialRefreshNotSaved;
        return error.CredentialRefreshPersistenceUncertain;
    };

    session.deinit(alloc);
    session.* = replacement;
    replacement.access_token = &.{};
    replacement.refresh_token = &.{};
    replacement.account_id = &.{};
}

/// The kind of failure `err` from a Codex refresh request or its reply's
/// checks is, for `login_plan.afterFailedRefresh`.
fn refreshFailure(err: anyerror) login_plan.RefreshFailure {
    return switch (err) {
        error.CredentialRefreshRejected => .issuer_refused,
        error.ChatGptAccountChanged => .account_changed,
        error.InvalidChatGptOAuthResponse,
        error.InvalidChatGptAccessToken,
        => .malformed_reply,
        else => .temporary,
    };
}

/// Carries out what `login_plan.afterFailedRefresh` says for the saved login
/// `saved` after a refresh failed, and returns that plan. `rotated` is the
/// refresh token OpenAI rotated that nothing has saved, if any.
fn settleFailedRefresh(
    alloc: Allocator,
    mutation: *chatgpt_session.Mutation,
    saved: chatgpt_session.Session,
    failure: login_plan.RefreshFailure,
    rotated: ?[]u8,
) !login_plan.SavedLoginPlan {
    return settleFailedSessionRefresh(chatgpt_session, "Codex", retireRefreshSession, alloc, mutation, saved, failure, rotated);
}

pub fn settleFailedSessionRefresh(
    comptime SessionStore: type,
    comptime trace_label: []const u8,
    comptime retire_session: anytype,
    alloc: Allocator,
    mutation: *SessionStore.Mutation,
    saved: SessionStore.Session,
    failure: login_plan.RefreshFailure,
    rotated: ?[]u8,
) !login_plan.SavedLoginPlan {
    const saved_login = login_plan.afterFailedRefresh(failure, rotated != null);
    debug_trace.logf("auth", trace_label ++ " refresh failed reason={t} saved_login={t}", .{ failure, saved_login });
    switch (saved_login) {
        .clear => try retire_session(mutation),
        .keep => {},
        // The new access token was not checked, or not saved, so the login
        // keeps the old one and refreshes again when it is due.
        .keep_with_rotated_token => {
            var kept = saved;
            kept.refresh_token = rotated.?;
            mutation.save(alloc, kept) catch |err| {
                debug_trace.logf("auth", trace_label ++ " rotated refresh token not saved err={s}", .{@errorName(err)});
                return error.CredentialRefreshPersistenceUncertain;
            };
        },
    }
    return saved_login;
}

fn refreshReplacement(
    alloc: Allocator,
    token: *RefreshTokenResponse,
    current: chatgpt_session.Session,
) !chatgpt_session.Session {
    const account_id = try extractAccountId(alloc, token.access_token);
    errdefer alloc.free(account_id);
    if (!std.mem.eql(u8, account_id, current.account_id)) {
        return error.ChatGptAccountChanged;
    }
    const expires_at_ms = try refreshedExpiresAtMs(alloc, token.*);
    // The reply keeps the rotated token until every check has passed, so a
    // failed one leaves it there for the plan to save (`settleFailedRefresh`).
    // Nothing after the take can fail.
    const refresh_token = if (token.refresh_token) |rotated| blk: {
        token.refresh_token = null;
        break :blk rotated;
    } else try alloc.dupe(u8, current.refresh_token);
    const replacement = chatgpt_session.Session{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    };
    token.access_token = &.{};
    return replacement;
}

/// When a refreshed login expires: `expires_in` seconds from now, or the
/// access token's `exp` claim when the reply gave no `expires_in`. Fails with
/// `error.InvalidChatGptOAuthResponse` for a lifetime that is no integer, one
/// of zero or less, or one that overflows an i64 in milliseconds from now.
fn refreshedExpiresAtMs(alloc: Allocator, token: RefreshTokenResponse) !i64 {
    const seconds = switch (token.expires_in) {
        .absent => return accessTokenExpiresAtMs(alloc, token.access_token),
        .not_integer => return error.InvalidChatGptOAuthResponse,
        .seconds => |seconds| seconds,
    };
    if (seconds <= 0) return error.InvalidChatGptOAuthResponse;
    const duration_ms = std.math.mul(i64, seconds, std.time.ms_per_s) catch
        return error.InvalidChatGptOAuthResponse;
    return std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidChatGptOAuthResponse;
}

fn retireRefreshSession(mutation: *chatgpt_session.Mutation) !void {
    const outcome = mutation.delete() catch return error.CredentialRefreshPersistenceUncertain;
    if (outcome == .deleted_not_durable) return error.CredentialRefreshPersistenceUncertain;
}

/// The lifetime a Codex refresh reply gave, unchecked.
const ReplyLifetime = union(enum) {
    /// No `expires_in`: the access token's `exp` claim stands in for it.
    absent,
    seconds: i64,
    not_integer,
};

const RefreshTokenResponse = struct {
    access_token: []u8,
    refresh_token: ?[]u8,
    expires_in: ReplyLifetime,

    fn deinit(self: *RefreshTokenResponse, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |token| secret.zeroAndFree(alloc, token);
        self.* = undefined;
    }
};

fn requestRefreshToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    payload: []const u8,
) !RefreshTokenResponse {
    const endpoint_url = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    defer alloc.free(endpoint_url);
    var response = try transport.execute(alloc, .{
        .method = .post_json,
        .url = endpoint_url,
        .payload = payload,
        .outlives_cancel = true,
    });
    defer response.deinit(alloc);
    // A redirect's body is not the token endpoint's answer, so its
    // `invalid_grant` must not end the saved login (RULES.md S3).
    if (response.redirected()) {
        debug_trace.logf("auth", "Codex refresh request redirected status={d}", .{response.status});
        return error.ChatGptOAuthRequestFailed;
    }
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", "Codex refresh request rejected status={d}", .{response.status});
        const refusal_status = response.status == 400 or response.status == 401;
        if (refusal_status and try chatGptRefreshRequiresSignIn(alloc, response.body)) {
            return error.CredentialRefreshRejected;
        }
        return error.ChatGptOAuthRequestFailed;
    }
    const bytes = response.takeBody();
    defer secret.zeroAndFree(alloc, bytes);
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidChatGptOAuthResponse;
    const object = parsed.value.object;
    const access_token_val = object.get("access_token") orelse return error.InvalidChatGptOAuthResponse;
    if (access_token_val != .string or !oauth.isValidBearerToken(access_token_val.string)) return error.InvalidChatGptOAuthResponse;
    const access_token = try alloc.dupe(u8, access_token_val.string);
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = if (object.get("refresh_token")) |value| blk: {
        if (value != .string or value.string.len == 0) return error.InvalidChatGptOAuthResponse;
        break :blk try alloc.dupe(u8, value.string);
    } else null;
    errdefer if (refresh_token) |token| secret.zeroAndFree(alloc, token);
    // refreshReplacement checks the lifetime, so a reply that rotated the
    // refresh token reaches the plan whatever lifetime it gave.
    const expires_in: ReplyLifetime = if (object.get("expires_in")) |value| switch (value) {
        .integer => |seconds| .{ .seconds = seconds },
        else => .not_integer,
    } else .absent;
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
    };
}

fn chatGptRefreshRequiresSignIn(alloc: Allocator, body: []const u8) Allocator.Error!bool {
    const terminal_codes = [_][]const u8{
        "refresh_token_expired",
        "refresh_token_reused",
        "refresh_token_invalidated",
        "invalid_grant",
    };
    return oauth_transport.hasOAuthErrorCode(alloc, body, true, &terminal_codes);
}

fn accessTokenExpiresAtMs(alloc: Allocator, token: []const u8) !i64 {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try accessTokenClaims(&wiping, token);
    defer parsed.deinit();
    const exp = parsed.value.object.get("exp") orelse return error.InvalidChatGptOAuthResponse;
    if (exp != .integer or exp.integer <= 0) return error.InvalidChatGptOAuthResponse;
    return std.math.mul(i64, exp.integer, std.time.ms_per_s) catch
        return error.InvalidChatGptOAuthResponse;
}

fn exchangeAuthorizationCodeForRedirectWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    authorization_code: []const u8,
    code_verifier: []const u8,
    redirect_uri: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) !TokenSet {
    return exchangeAuthCodeWithBounds(
        alloc,
        transport,
        endpoint_url,
        client_id,
        authorization_code,
        code_verifier,
        redirect_uri,
        cancel_flag,
        deadline,
        "ChatGPT",
        error.ChatGptOAuthRequestFailed,
        error.InvalidChatGptOAuthResponse,
    );
}

pub fn exchangeAuthCodeWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    oauth_client_id: []const u8,
    authorization_code: []const u8,
    code_verifier: []const u8,
    redirect_uri: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    comptime trace_label: []const u8,
    comptime request_failed_err: anytype,
    comptime invalid_response_err: anytype,
) !TokenSet {
    var form: FormBody = .{};
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    try form.append(&body.writer, "grant_type", "authorization_code");
    try form.append(&body.writer, "client_id", oauth_client_id);
    try form.append(&body.writer, "code", authorization_code);
    try form.append(&body.writer, "code_verifier", code_verifier);
    try form.append(&body.writer, "redirect_uri", redirect_uri);
    return requestTokenAtWithBounds(
        alloc,
        transport,
        endpoint_url,
        body.written(),
        cancel_flag,
        deadline,
        trace_label,
        request_failed_err,
        invalid_response_err,
    );
}

fn requestTokenAtWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    comptime trace_label: []const u8,
    comptime request_failed_err: anytype,
    comptime invalid_response_err: anytype,
) !TokenSet {
    const bytes = try requestAcceptedWithBounds(
        alloc,
        transport,
        .post_form,
        endpoint_url,
        payload,
        cancel_flag,
        deadline,
        trace_label,
        request_failed_err,
    );
    defer secret.zeroAndFree(alloc, bytes);
    return oauth.parseBrowserTokenSet(alloc, bytes) catch |err| switch (err) {
        error.InvalidOAuthResponse => return invalid_response_err,
        else => return err,
    };
}

fn configuredEndpoint(alloc: Allocator, env_name: []const u8, default_url: []const u8) ![]u8 {
    return oauth.configuredEndpoint(alloc, env_name, default_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidE2EChatGptEndpoint,
    };
}

fn requestAcceptedWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    method: oauth_transport.Method,
    url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    comptime trace_label: []const u8,
    comptime request_failed_err: anytype,
) ![]u8 {
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    var response = try transport.execute(alloc, .{
        .method = method,
        .url = url,
        .payload = payload,
        .cancel_flag = cancel_flag,
        .deadline = deadline,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", trace_label ++ " OAuth request rejected url={s}", .{url});
        return request_failed_err;
    }
    return response.takeBody();
}

pub fn extractAccountId(alloc: Allocator, token: []const u8) ![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try accessTokenClaims(&wiping, token);
    defer parsed.deinit();
    const claim = parsed.value.object.get(jwt_auth_claim) orelse return error.InvalidChatGptAccessToken;
    if (claim != .object) return error.InvalidChatGptAccessToken;
    return dupeRequiredString(alloc, claim.object, "chatgpt_account_id") catch
        return error.InvalidChatGptAccessToken;
}

fn accessTokenClaims(wiping: *secret.Wiping, token: []const u8) !std.json.Parsed(std.json.Value) {
    return jwt_claims.parse(wiping, token) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidJwt => error.InvalidChatGptAccessToken,
    };
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidChatGptOAuthResponse;
    if (value != .string or value.string.len == 0) return error.InvalidChatGptOAuthResponse;
    return alloc.dupe(u8, value.string);
}

const BrowserCallback = struct {
    code: []u8,

    fn deinit(self: *BrowserCallback, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.code);
        self.* = undefined;
    }
};

fn buildBrowserAuthorizationUrl(
    alloc: Allocator,
    issuer: []const u8,
    redirect_uri: []const u8,
    code_challenge: []const u8,
    state: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.print("{s}/oauth/authorize?", .{std.mem.trimEnd(u8, issuer, "/")});
    var form: FormBody = .{};
    try form.append(&out.writer, "response_type", "code");
    try form.append(&out.writer, "client_id", client_id);
    try form.append(&out.writer, "redirect_uri", redirect_uri);
    try form.append(&out.writer, "scope", browser_scope);
    try form.append(&out.writer, "code_challenge", code_challenge);
    try form.append(&out.writer, "code_challenge_method", "S256");
    try form.append(&out.writer, "id_token_add_organizations", "true");
    try form.append(&out.writer, "codex_cli_simplified_flow", "true");
    try form.append(&out.writer, "state", state);
    try form.append(&out.writer, "originator", "fx");
    return out.toOwnedSlice();
}

fn parseBrowserCallbackTarget(
    alloc: Allocator,
    target: []const u8,
    expected_state: []const u8,
) !BrowserCallback {
    const prefix = "/auth/callback?";
    if (!std.mem.startsWith(u8, target, prefix) or std.mem.findScalar(u8, target, '#') != null) {
        return error.InvalidChatGptOAuthCallback;
    }
    const query = target[prefix.len..];
    if (queryValueAlloc(alloc, query, "error")) |denial| {
        alloc.free(denial);
        const denial_state = queryValueAlloc(alloc, query, "state") catch
            return error.InvalidChatGptOAuthCallback;
        defer secret.zeroAndFree(alloc, denial_state);
        if (!std.mem.eql(u8, denial_state, expected_state)) return error.InvalidChatGptOAuthCallback;
        return error.ChatGptAuthorizationFailed;
    } else |_| {}
    const code = try queryValueAlloc(alloc, query, "code");
    errdefer secret.zeroAndFree(alloc, code);
    const state = try queryValueAlloc(alloc, query, "state");
    defer secret.zeroAndFree(alloc, state);
    if (!std.mem.eql(u8, state, expected_state)) return error.ChatGptOAuthStateMismatch;
    return .{ .code = code };
}

fn queryValueAlloc(alloc: Allocator, query: []const u8, key: []const u8) ![]u8 {
    return oauth.queryValueNonEmptyAlloc(alloc, query, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidChatGptOAuthCallback,
    };
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

test "ChatGPT E2E OAuth endpoint overrides accept only loopback HTTP" {
    try std.testing.expect(oauth.isLoopbackHttpUrl("http://127.0.0.1:1234/token"));
    try std.testing.expect(oauth.isLoopbackHttpUrl("http://localhost:1234/token"));
    try std.testing.expect(!oauth.isLoopbackHttpUrl("https://127.0.0.1:1234/token"));
    try std.testing.expect(!oauth.isLoopbackHttpUrl("http://example.com:1234/token"));
}

test "ChatGPT account id is extracted from the namespaced JWT claim" {
    const alloc = std.testing.allocator;
    const payload =
        \\{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_test"}}
    ;
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(payload.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    defer alloc.free(encoded);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, payload);
    const token = try alloc.print("header.{s}.signature", .{encoded});
    defer alloc.free(token);

    const account_id = try extractAccountId(alloc, token);
    defer alloc.free(account_id);
    try std.testing.expectEqualStrings("acct_test", account_id);
}

test "reading the claims of a Codex access token gives back no block that still holds them" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const accessToken = struct {
        fn make(claims: []const u8) ![]u8 {
            const a = std.testing.allocator;
            const encoded = try a.alloc(u8, std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(claims.len));
            defer a.free(encoded);
            _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, claims);
            return a.print("header.{s}.signature", .{encoded});
        }
    }.make;
    const signed_in = try accessToken("{\"sub\":\"SECRET_MARK\",\"exp\":1700000000,\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
    defer std.testing.allocator.free(signed_in);
    const no_account = try accessToken("{\"sub\":\"SECRET_MARK\"}");
    defer std.testing.allocator.free(no_account);
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        {
            const account_id = try extractAccountId(alloc, signed_in);
            defer alloc.free(account_id);
            try std.testing.expectEqualStrings("acct_test", account_id);
        }
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expectEqual(@as(i64, 1700000000 * std.time.ms_per_s), try accessTokenExpiresAtMs(scan.allocator(), signed_in));
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expectError(error.InvalidChatGptAccessToken, extractAccountId(scan.allocator(), no_account));
        try scan.expectWiped();
    }
}

test "ChatGPT sign-in refuses an account id unsafe for HTTP headers before saving" {
    const alloc = std.testing.allocator;
    const makeToken = struct {
        fn make(a: Allocator, account_id_json: []const u8) !oauth.TokenSet {
            const payload = try a.print("{{\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}}}", .{account_id_json});
            defer a.free(payload);
            const encoded = try a.alloc(u8, std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(payload.len));
            defer a.free(encoded);
            _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, payload);
            const access_token = try a.print("header.{s}.signature", .{encoded});
            errdefer a.free(access_token);
            return .{
                .access_token = access_token,
                .refresh_token = try a.dupe(u8, "refresh"),
                .expires_in = 3600,
                .scope = &.{},
                .token_type = &.{},
            };
        }
    }.make;

    var unsafe = try makeToken(alloc, "acct\\r\\ninjected");
    defer unsafe.deinit(alloc);
    try std.testing.expectError(error.InvalidChatGptAccessToken, completeSignIn(null, alloc, oauth_transport.unavailable_provider, "", "", &unsafe));

    var safe = try makeToken(alloc, "acct_test");
    defer safe.deinit(alloc);
    var completion = try completeSignIn(null, alloc, oauth_transport.unavailable_provider, "", "", &safe);
    defer completion.deinit(alloc);
    try std.testing.expectEqualStrings("acct_test", completion.chatgpt.account_id);
}

test "Codex refresh uses JSON and accepts omitted token rotation and lifetime" {
    const State = struct {
        method: ?oauth_transport.Method = null,
        payload: [512]u8 = undefined,
        payload_len: usize = 0,
        outlives_cancel: bool = false,

        fn execute(
            raw: ?*anyopaque,
            alloc: Allocator,
            request: oauth_transport.Request,
        ) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const payload = request.payload orelse &.{};
            self.method = request.method;
            self.outlives_cancel = request.outlives_cancel;
            self.payload_len = @min(payload.len, self.payload.len);
            @memcpy(self.payload[0..self.payload_len], payload[0..self.payload_len]);
            return .{
                .disposition = .accepted,
                .body = try alloc.dupe(u8, "{\"access_token\":\"header.payload.signature\"}"),
            };
        }
    };
    var state = State{};
    var response = try requestRefreshToken(
        std.testing.allocator,
        .{ .context = &state, .execute_fn = State.execute },
        "{\"client_id\":\"client\",\"grant_type\":\"refresh_token\",\"refresh_token\":\"refresh\"}",
    );
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(oauth_transport.Method.post_json, state.method.?);
    // A cancel never cuts the token request off (`oauth_transport.Request`).
    try std.testing.expect(state.outlives_cancel);
    try std.testing.expect(std.mem.find(u8, state.payload[0..state.payload_len], "\"grant_type\":\"refresh_token\"") != null);
    try std.testing.expect(response.refresh_token == null);
    try std.testing.expect(response.expires_in == .absent);
}

/// A token endpoint that refuses every refresh with `status` and `body`, and
/// counts the requests it gets.
const RefusingTokenEndpoint = struct {
    status: u16,
    body: []const u8,
    requests: usize = 0,

    fn provider(self: *RefusingTokenEndpoint) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RefusingTokenEndpoint = @ptrCast(@alignCast(raw.?));
        self.requests += 1;
        return .{ .disposition = .rejected, .status = self.status, .body = try alloc.dupe(u8, self.body) };
    }
};

test "a Codex refresh that gets a redirect fails as a request and keeps the login, whatever its body says" {
    // From the token endpoint itself, each body ends the saved login.
    const bodies = [_][]const u8{
        "{\"error\":\"invalid_grant\"}",
        "{\"error\":{\"code\":\"refresh_token_expired\"}}",
    };
    for (bodies) |body| {
        for ([_]u16{ 302, 307 }) |status| {
            var redirect: RefusingTokenEndpoint = .{ .status = status, .body = body };
            try std.testing.expectError(error.ChatGptOAuthRequestFailed, requestRefreshToken(std.testing.allocator, redirect.provider(), "{}"));
            try std.testing.expectEqual(@as(usize, 1), redirect.requests);
        }
        var refusal: RefusingTokenEndpoint = .{ .status = 400, .body = body };
        try std.testing.expectError(error.CredentialRefreshRejected, requestRefreshToken(std.testing.allocator, refusal.provider(), "{}"));
    }
}

test "a Codex refresh retires only on HTTP 400 or 401 with a parsed terminal JSON error code" {
    const alloc = std.testing.allocator;
    const terminal_bodies = [_][]const u8{
        "{\"error\":\"invalid_grant\"}",
        "{\"error\":\"invalid_grant\",\"error_description\":\"token revoked\"}",
        "{\"error\":\"refresh_token_reused\"}",
        "{\"error\":\"refresh_token_expired\"}",
        "{\"error\":\"refresh_token_invalidated\"}",
        "{\"error\":{\"code\":\"refresh_token_reused\"}}",
        "{\"error\":{\"code\":\"refresh_token_expired\"}}",
        "{\"error\":{\"code\":\"refresh_token_invalidated\"}}",
        "{\"error\":{\"code\":\"invalid_grant\"}}",
    };
    for ([_]u16{ 400, 401 }) |status| {
        for (terminal_bodies) |body| {
            var refusal: RefusingTokenEndpoint = .{ .status = status, .body = body };
            try std.testing.expectError(error.CredentialRefreshRejected, requestRefreshToken(alloc, refusal.provider(), "{}"));
        }
    }

    for ([_]u16{ 0, 403, 404, 429, 500, 503 }) |status| {
        for ([_][]const u8{ "{\"error\":\"invalid_grant\"}", "{\"error\":{\"code\":\"refresh_token_reused\"}}" }) |body| {
            var refusal: RefusingTokenEndpoint = .{ .status = status, .body = body };
            try std.testing.expectError(error.ChatGptOAuthRequestFailed, requestRefreshToken(alloc, refusal.provider(), "{}"));
        }
    }

    for ([_]u16{ 400, 401 }) |status| {
        for ([_][]const u8{
            "<html>\"invalid_grant\"</html>",
            "not json",
            "{\"error_description\":\"invalid_grant\"}",
            "{\"error_description\":\"refresh_token_expired\"}",
            "{\"error\":\"access_denied\"}",
            "{\"error\":\"temporarily_unavailable\"}",
            "{\"error\":{\"message\":\"invalid_grant\"}}",
            "[]",
        }) |body| {
            var refusal: RefusingTokenEndpoint = .{ .status = status, .body = body };
            try std.testing.expectError(error.ChatGptOAuthRequestFailed, requestRefreshToken(alloc, refusal.provider(), "{}"));
        }
    }
}

/// The saved login a refresh in these tests starts from, owned by the caller.
fn savedSession(alloc: Allocator) !chatgpt_session.Session {
    const access_token = try alloc.dupe(u8, "old-access");
    errdefer alloc.free(access_token);
    const refresh_token = try alloc.dupe(u8, "old-refresh");
    errdefer alloc.free(refresh_token);
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = 0,
        .account_id = try alloc.dupe(u8, "acct_test"),
    };
}

test "Codex refresh frees each token once when the reply's lifetime is unusable" {
    const alloc = std.testing.allocator;
    // The access token names the same account but carries no `exp`, so a
    // missing `expires_in` cannot be filled in from it either.
    const payload =
        \\{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_test"}}
    ;
    const encoded = try alloc.alloc(u8, std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(payload.len));
    defer alloc.free(encoded);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, payload);
    const access_token = try alloc.print("header.{s}.signature", .{encoded});
    defer alloc.free(access_token);

    var current = try savedSession(alloc);
    defer current.deinit(alloc);

    // A lifetime whose milliseconds overflow, one that overflows when added
    // to now, zero, below zero, none at all, and one that is no integer, with
    // and without a rotated refresh token.
    const lifetimes = [_]ReplyLifetime{
        .{ .seconds = std.math.maxInt(i64) },
        .{ .seconds = @divTrunc(std.math.maxInt(i64), std.time.ms_per_s) },
        .{ .seconds = 0 },
        .{ .seconds = -1 },
        .absent,
        .not_integer,
    };
    for (lifetimes) |expires_in| {
        for ([_]bool{ true, false }) |rotated| {
            var token = RefreshTokenResponse{
                .access_token = try alloc.dupe(u8, access_token),
                .refresh_token = if (rotated) try alloc.dupe(u8, "rotated-refresh") else null,
                .expires_in = expires_in,
            };
            // refreshSession releases the reply the same way after a failure.
            defer token.deinit(alloc);
            try std.testing.expectError(error.InvalidChatGptOAuthResponse, refreshReplacement(alloc, &token, current));
            // The rotated token stays in the reply for the plan to save.
            try std.testing.expectEqual(rotated, token.refresh_token != null);
        }
    }

    // A usable lifetime moves the rotated token into the new session.
    var token = RefreshTokenResponse{
        .access_token = try alloc.dupe(u8, access_token),
        .refresh_token = try alloc.dupe(u8, "rotated-refresh"),
        .expires_in = .{ .seconds = 3600 },
    };
    defer token.deinit(alloc);
    var replacement = try refreshReplacement(alloc, &token, current);
    defer replacement.deinit(alloc);
    try std.testing.expectEqualStrings("rotated-refresh", replacement.refresh_token);
    try std.testing.expect(token.refresh_token == null);
}

/// A Codex access token for `account`, with no `exp` claim, so a reply
/// without `expires_in` leaves the refresh no lifetime.
fn testAccessToken(comptime account: []const u8) []const u8 {
    return comptime blk: {
        const claims = "{\"" ++ jwt_auth_claim ++ "\":{\"chatgpt_account_id\":\"" ++ account ++ "\"}}";
        const encoder = std.base64.url_safe_no_pad.Encoder;
        var encoded: [encoder.calcSize(claims.len)]u8 = undefined;
        _ = encoder.encode(&encoded, claims);
        const payload = encoded;
        break :blk "header." ++ payload ++ ".signature";
    };
}

/// A HOME holding an expired Codex login, until `deinit`. `self` must stay in
/// place while it is installed.
const ExpiredCodexLogin = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    home: []u8,

    const account = "acct_codex_kept";
    const saved_access = testAccessToken(account);
    const saved_refresh = "fxsentinel-c0d3-2-saved-refresh";
    const fresh_access = testAccessToken(account);
    const rotated_refresh = "fxsentinel-c0d3-4-rotated-refresh";

    fn install(self: *ExpiredCodexLogin, alloc: Allocator) !void {
        self.* = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .env = .init(alloc), .home = &.{} };
        errdefer self.tmp.cleanup();
        errdefer self.env.deinit();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "");
        errdefer alloc.free(self.home);
        try self.env.put("HOME", self.home);
        try self.env.put("FX_DISABLE_KEYCHAIN", "1");
        io_mod.setEnvironMap(&self.env);
        errdefer io_mod.resetEnvironForTest();
        try chatgpt_session.saveNewSessionGated(alloc, .{
            .access_token = @constCast(saved_access),
            .refresh_token = @constCast(saved_refresh),
            .expires_at_ms = 0,
            .account_id = @constCast(account),
        }, @import("save_gate.zig").open);
    }

    /// The saved login, owned by the caller, or null when it was deleted.
    fn saved(self: *const ExpiredCodexLogin) !?chatgpt_session.Session {
        return chatgpt_session.load(self.alloc);
    }

    fn deinit(self: *ExpiredCodexLogin) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

/// OpenAI's token endpoint for one Codex refresh, which answers `reply`.
const FakeCodexIssuer = struct {
    reply: []const u8,
    token_calls: usize = 0,

    const rotated_reply = "{\"access_token\":\"" ++ ExpiredCodexLogin.fresh_access ++ "\",\"refresh_token\":\"" ++ ExpiredCodexLogin.rotated_refresh ++ "\",\"expires_in\":3600}";

    fn provider(self: *FakeCodexIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *FakeCodexIssuer = @ptrCast(@alignCast(raw.?));
        if (request.method != .post_json) return error.UnexpectedOAuthRequest;
        self.token_calls += 1;
        return .{ .disposition = .accepted, .status = 200, .body = try alloc.dupe(u8, self.reply) };
    }
};

/// Refreshes the expired Codex login through `issuer` and expects `want` back.
fn expectCodexRefreshError(issuer: *FakeCodexIssuer, want: anyerror) !void {
    if (loadAccess(std.testing.allocator, issuer.provider(), .if_needed)) |maybe_access| {
        if (maybe_access) |access_value| {
            var access = access_value;
            access.deinit(std.testing.allocator);
        }
        return error.TestExpectedRefreshError;
    } else |err| try std.testing.expectEqual(want, err);
    try std.testing.expectEqual(@as(usize, 1), issuer.token_calls);
}

test "a Codex refresh that rotates the token with an unusable lifetime keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    const rotated = "{\"access_token\":\"" ++ ExpiredCodexLogin.fresh_access ++ "\",\"refresh_token\":\"" ++ ExpiredCodexLogin.rotated_refresh ++ "\"";
    // No lifetime and no exp claim, zero, below zero, one whose milliseconds
    // overflow, null, and one that is no integer.
    const replies = [_][]const u8{
        rotated ++ "}",
        rotated ++ ",\"expires_in\":0}",
        rotated ++ ",\"expires_in\":-1}",
        rotated ++ ",\"expires_in\":9223372036854775807}",
        rotated ++ ",\"expires_in\":null}",
        rotated ++ ",\"expires_in\":\"3600\"}",
    };
    for (replies) |reply| {
        var login: ExpiredCodexLogin = undefined;
        try login.install(alloc);
        defer login.deinit();
        var issuer: FakeCodexIssuer = .{ .reply = reply };

        try expectCodexRefreshError(&issuer, error.InvalidChatGptOAuthResponse);
        var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
        defer kept.deinit(alloc);
        try std.testing.expectEqualStrings(ExpiredCodexLogin.rotated_refresh, kept.refresh_token);
        try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_access, kept.access_token);
    }
}

test "a Codex refresh whose new access token names no account keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    var login: ExpiredCodexLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var issuer: FakeCodexIssuer = .{ .reply = "{\"access_token\":\"not-a-jwt\",\"refresh_token\":\"" ++ ExpiredCodexLogin.rotated_refresh ++ "\",\"expires_in\":3600}" };

    try expectCodexRefreshError(&issuer, error.InvalidChatGptAccessToken);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.rotated_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_access, kept.access_token);
}

test "a Codex refresh reply without its token fields keeps the saved login as it was" {
    const alloc = std.testing.allocator;
    // JSON that is no token reply, as a captive portal or a proxy can answer.
    const replies = [_][]const u8{
        "{}",
        "[]",
        "{\"status\":\"ok\",\"portal\":\"https://login.example\"}",
        "{\"refresh_token\":\"" ++ ExpiredCodexLogin.rotated_refresh ++ "\"}",
    };
    for (replies) |reply| {
        var login: ExpiredCodexLogin = undefined;
        try login.install(alloc);
        defer login.deinit();
        var issuer: FakeCodexIssuer = .{ .reply = reply };

        try expectCodexRefreshError(&issuer, error.InvalidChatGptOAuthResponse);
        var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
        defer kept.deinit(alloc);
        try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_refresh, kept.refresh_token);
        try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_access, kept.access_token);
    }
}

test "a Codex refresh whose first save fails keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    var login: ExpiredCodexLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var issuer: FakeCodexIssuer = .{ .reply = FakeCodexIssuer.rotated_reply };
    chatgpt_session.Mutation.test_failing_saves = 1;
    defer chatgpt_session.Mutation.test_failing_saves = 0;

    // The kept login can refresh again, so fx says the refresh failed for now.
    try expectCodexRefreshError(&issuer, error.CredentialRefreshNotSaved);
    try std.testing.expectEqual(@as(usize, 0), chatgpt_session.Mutation.test_failing_saves);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.rotated_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_access, kept.access_token);
}

test "a Codex refresh whose every save fails keeps the saved login as it was" {
    const alloc = std.testing.allocator;
    var login: ExpiredCodexLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var issuer: FakeCodexIssuer = .{ .reply = FakeCodexIssuer.rotated_reply };
    chatgpt_session.Mutation.test_failing_saves = 2;
    defer chatgpt_session.Mutation.test_failing_saves = 0;

    try expectCodexRefreshError(&issuer, error.CredentialRefreshPersistenceUncertain);
    try std.testing.expectEqual(@as(usize, 0), chatgpt_session.Mutation.test_failing_saves);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredCodexLogin.saved_access, kept.access_token);
}

test "a Codex refresh whose new token names another account deletes the saved login" {
    const alloc = std.testing.allocator;
    var login: ExpiredCodexLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    const other_account = comptime testAccessToken("acct_codex_other");
    var issuer: FakeCodexIssuer = .{ .reply = "{\"access_token\":\"" ++ other_account ++ "\",\"refresh_token\":\"" ++ ExpiredCodexLogin.rotated_refresh ++ "\",\"expires_in\":3600}" };

    try expectCodexRefreshError(&issuer, error.ChatGptAccountChanged);
    try std.testing.expect((try login.saved()) == null);
}

fn fuzzRefreshReply(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    if (smith.valueRangeAtMost(u8, 0, 3) == 0) {
        // Bytes that need not be a reply at all.
        var raw: [192]u8 = undefined;
        try body.writer.writeAll(raw[0..smith.slice(&raw)]);
    } else {
        const rotated = smith.value(bool);
        const lifetime: ?i64 = switch (smith.valueRangeAtMost(u8, 0, 3)) {
            0 => null,
            1 => smith.value(i64),
            // Lifetimes whose sum with now is close to overflowing.
            2 => @divTrunc(std.math.maxInt(i64), std.time.ms_per_s) - smith.valueRangeAtMost(i64, -1000, 1000),
            else => smith.valueRangeAtMost(i64, 1, 1 << 40),
        };
        // The access token names an account, and may carry an exp claim
        // that stands in for a missing lifetime.
        var claims: std.Io.Writer.Allocating = .init(alloc);
        defer claims.deinit();
        const account = if (smith.value(bool)) "acct_test" else "acct_other";
        try claims.writer.print("{{\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}", .{account});
        if (smith.value(bool)) try claims.writer.print(",\"exp\":{d}", .{smith.value(i64)});
        try claims.writer.writeAll("}");
        const encoded = try alloc.alloc(u8, std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(claims.written().len));
        defer alloc.free(encoded);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, claims.written());

        try body.writer.print("{{\"access_token\":\"header.{s}.signature\"", .{encoded});
        if (rotated) try body.writer.writeAll(",\"refresh_token\":\"rotated-refresh\"");
        if (lifetime) |value| try body.writer.print(",\"expires_in\":{d}", .{value});
        try body.writer.writeAll("}");
    }
    const Issuer = struct {
        reply: []const u8,

        fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return .{ .disposition = .accepted, .body = try a.dupe(u8, self.reply) };
        }
    };
    var issuer = Issuer{ .reply = body.written() };
    const transport: oauth_transport.Provider = .{ .context = &issuer, .execute_fn = Issuer.execute };

    var token = requestRefreshToken(alloc, transport, "{\"grant_type\":\"refresh_token\"}") catch return;
    // refreshSession releases the reply the same way whatever happens next.
    defer token.deinit(alloc);
    // The refresh token the new session must hold: the rotated one, or a
    // copy of the saved one.
    const want = try alloc.dupe(u8, token.refresh_token orelse "old-refresh");
    defer alloc.free(want);
    var current = try savedSession(alloc);
    defer current.deinit(alloc);
    const rotated = token.refresh_token != null;
    var replacement = refreshReplacement(alloc, &token, current) catch {
        // A failed check leaves the rotated token in the reply for the plan.
        try std.testing.expectEqual(rotated, token.refresh_token != null);
        return;
    };
    defer replacement.deinit(alloc);
    try std.testing.expect(token.refresh_token == null);
    try std.testing.expectEqualStrings(want, replacement.refresh_token);
}

test "a Codex refresh frees each token once on fuzzed replies" {
    const fuzz_seed = @import("fuzz_seed");
    const yes = comptime fuzz_seed.value(bool, true);
    const no = comptime fuzz_seed.value(bool, false);
    // A reply is its kind (0 raw bytes, else a token reply), whether it rotates the refresh token, how
    // it gives a lifetime, which account its token names, and whether the token carries an exp claim.
    const seeds = [_][]const u8{
        "",
        // Bytes cut off inside a reply.
        fuzz_seed.encode(&.{ .{ .int = 0 }, .{ .bytes = "{\"access_token\":" } }),
        // A rotated refresh token and a lifetime of an hour.
        fuzz_seed.encode(&.{ .{ .int = 1 }, yes, .{ .int = 3 }, fuzz_seed.ranged(i64, 3600), yes, no }),
        // No rotation and no lifetime: the exp claim stands in for it.
        fuzz_seed.encode(&.{ .{ .int = 2 }, no, .{ .int = 0 }, yes, yes, fuzz_seed.value(i64, 4102444800) }),
        // A rotated token for the saved account whose lifetime overflows in milliseconds, then one
        // whose lifetime in milliseconds overflows when added to now: each is refused.
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, -1000), yes, no }),
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, 1000), yes, no }),
        // The first for another account, which is refused before its lifetime is read.
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, -1000), no, no }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzRefreshReply, &seeds);
    try std.testing.fuzz({}, fuzzRefreshReply, .{ .corpus = &(seeds ++ @import("fuzz_corpus").codex_refresh_reply.*) });
}

test "ChatGPT browser authorization URL uses PKCE without device authentication" {
    const url = try buildBrowserAuthorizationUrl(
        std.testing.allocator,
        "https://auth.openai.com",
        "http://localhost:1455/auth/callback",
        "challenge-value",
        "state-value",
    );
    defer std.testing.allocator.free(url);

    try std.testing.expect(std.mem.startsWith(u8, url, "https://auth.openai.com/oauth/authorize?"));
    try std.testing.expect(std.mem.find(u8, url, "response_type=code") != null);
    try std.testing.expect(std.mem.find(u8, url, "code_challenge=challenge-value") != null);
    try std.testing.expect(std.mem.find(u8, url, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.find(u8, url, "state=state-value") != null);
    try std.testing.expect(std.mem.find(u8, url, "originator=fx") != null);
    try std.testing.expect(std.mem.find(u8, url, "device") == null);
}

test "ChatGPT browser callback classifier keeps stale callbacks unrelated" {
    var context = BrowserCallbackParserContext{ .expected_state = "expected" };

    const stale_success = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/auth/callback?code=stale&state=other",
    );
    switch (stale_success) {
        .unrelated => {},
        else => return error.ExpectedUnrelatedCallback,
    }

    const stale_denial = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/auth/callback?error=access_denied&state=other",
    );
    switch (stale_denial) {
        .unrelated => {},
        else => return error.ExpectedUnrelatedCallback,
    }
}

test "ChatGPT browser callback classifier reports a current denial" {
    var context = BrowserCallbackParserContext{ .expected_state = "expected" };
    const denied = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/auth/callback?error=access_denied&state=expected",
    );
    switch (denied) {
        .failed => |err| try std.testing.expectEqual(error.ChatGptAuthorizationFailed, err),
        else => return error.ExpectedFailedCallback,
    }
}

test "ChatGPT browser callback requires the exact path and state" {
    var callback = try parseBrowserCallbackTarget(
        std.testing.allocator,
        "/auth/callback?code=auth%20code&state=expected",
        "expected",
    );
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("auth code", callback.code);

    try std.testing.expectError(
        error.ChatGptOAuthStateMismatch,
        parseBrowserCallbackTarget(
            std.testing.allocator,
            "/auth/callback?code=auth&state=other",
            "expected",
        ),
    );
    try std.testing.expectError(
        error.InvalidChatGptOAuthCallback,
        parseBrowserCallbackTarget(
            std.testing.allocator,
            "/other?code=auth&state=expected",
            "expected",
        ),
    );
}

test "a Codex refresh reply or code exchange gives back no block that still holds a secret" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const Issuer = struct {
        reply: []const u8,

        fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return .{ .disposition = .accepted, .body = try alloc.dupe(u8, self.reply) };
        }
    };
    {
        var issuer: Issuer = .{ .reply = "{\"access_token\":\"SECRET_MARK_access\",\"refresh_token\":\"SECRET_MARK_refresh\",\"expires_in\":3600}" };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var token = try requestRefreshToken(alloc, .{ .context = &issuer, .execute_fn = Issuer.execute }, "{\"grant_type\":\"refresh_token\"}");
        token.deinit(alloc);
        try scan.expectWiped();
    }
    {
        var issuer: Issuer = .{ .reply = "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"expires_in\":3600}" };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var set = try exchangeAuthorizationCodeForRedirectWithBounds(
            alloc,
            .{ .context = &issuer, .execute_fn = Issuer.execute },
            "http://127.0.0.1:1/oauth/token",
            "SECRET_MARK_code",
            "SECRET_MARK_verifier",
            "http://127.0.0.1:1/callback",
            null,
            null,
        );
        set.deinit(alloc);
        try scan.expectWiped();
    }
}

/// The token endpoint for a Codex browser sign-in test: it notes whether the
/// callback port still took connections while the code was exchanged.
const TestCodexIssuer = struct {
    callback_port: u16,
    fail: bool = false,
    exchanges: usize = 0,
    callback_port_open: bool = true,

    fn provider(self: *TestCodexIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *TestCodexIssuer = @ptrCast(@alignCast(raw.?));
        self.exchanges += 1;
        self.callback_port_open = try testPortTakesConnections(self.callback_port);
        if (self.fail) return error.TestCodeExchangeFailed;
        return .{
            .disposition = .accepted,
            .body = try a.dupe(u8, "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"expires_in\":3600}"),
        };
    }
};

fn testPortTakesConnections(port: u16) !bool {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = address.connect(io_mod.getIo(), .{ .mode = .stream }) catch |err| switch (err) {
        error.ConnectionRefused => return false,
        else => return err,
    };
    stream.close(io_mod.getIo());
    return true;
}

/// A sign-in's context that listens on a free port, with the state `test-state`.
fn testCodexLoginContext(alloc: Allocator) !BrowserLoginContext {
    var listener = try bindBrowserCallback(true);
    errdefer listener.deinit(io_mod.getIo());
    const redirect_uri = try alloc.dupe(u8, "http://localhost:1/auth/callback");
    errdefer alloc.free(redirect_uri);
    const code_verifier = try alloc.dupe(u8, "test-verifier");
    errdefer alloc.free(code_verifier);
    const state = try alloc.dupe(u8, "test-state");
    return .{ .listener = listener, .redirect_uri = redirect_uri, .code_verifier = code_verifier, .state = state };
}

/// Sends the browser's GET to `target`. The request waits in the listener's
/// queue until a poll accepts it.
fn testBrowserGet(port: u16, target: []const u8) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var stream = try address.connect(io_mod.getIo(), .{ .mode = .stream });
    errdefer stream.close(io_mod.getIo());
    var buffer: [256]u8 = undefined;
    var writer = stream.writer(io_mod.getIo(), &buffer);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{target});
    try writer.interface.flush();
    return stream;
}

/// The page fx sent the browser, as much as fits in `out`, read once fx
/// closed the connection. It gives up after 5 s without a byte, so a page
/// that never comes fails the test instead of hanging it.
fn testBrowserReply(stream: std.Io.net.Stream, out: []u8) []const u8 {
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 5000) catch 0) == 0) return out[0..0];
    var in: [512]u8 = undefined;
    var reader = stream.reader(io_mod.getIo(), &in);
    const got = reader.interface.readSliceShort(out) catch 0;
    return out[0..got];
}

/// Polls the sign-in until it ends or 5 s pass.
fn testPollCodexBrowser(
    context: *BrowserLoginContext,
    alloc: Allocator,
    issuer: *TestCodexIssuer,
    cancel_flag: *std.atomic.Value(bool),
) !oauth.PollResult {
    var issuer_url_buffer = "http://127.0.0.1:1".*;
    var token_endpoint_buffer = "http://127.0.0.1:1/oauth/token".*;
    const metadata: oauth.Metadata = .{
        .issuer = &issuer_url_buffer,
        .device_authorization_endpoint = &issuer_url_buffer,
        .token_endpoint = &token_endpoint_buffer,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromSeconds(5) });
    while (true) {
        if (std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).durationTo(deadline).raw.nanoseconds <= 0) {
            return error.TimedOutWaitingForBrowserCallback;
        }
        const result = try pollBrowserToken(context, alloc, issuer.provider(), metadata, client_id, "", cancel_flag, deadline);
        if (result != .pending) return result;
    }
}

test "a Codex sign-in stops listening for the browser once it accepts the callback, before the code exchange, and the browser still gets its page" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();
    var browser = try testBrowserGet(port, "/auth/callback?code=test-code&state=test-state");
    defer browser.close(io_mod.getIo());

    var issuer: TestCodexIssuer = .{ .callback_port = port };
    var cancel_flag = std.atomic.Value(bool).init(false);
    switch (try testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag)) {
        .success => |token| {
            var owned = token;
            owned.deinit(alloc);
        },
        else => return error.ExpectedTokens,
    }
    try std.testing.expectEqual(@as(usize, 1), issuer.exchanges);
    try std.testing.expect(!issuer.callback_port_open);
    try std.testing.expect(context.listener == null);

    // The accepted connection outlives the listener: the saved sign-in's page reaches the browser.
    context.finishCallback(alloc, true);
    var page: [256]u8 = undefined;
    try std.testing.expectStringStartsWith(testBrowserReply(browser, &page), "HTTP/1.1 200 OK");
}

test "a Codex sign-in keeps listening after a request for another sign-in, and its own callback still signs in" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();
    var stray = try testBrowserGet(port, "/auth/callback?code=stale-code&state=other-state");
    defer stray.close(io_mod.getIo());

    var issuer: TestCodexIssuer = .{ .callback_port = port };
    var cancel_flag = std.atomic.Value(bool).init(false);
    var issuer_url_buffer = "http://127.0.0.1:1".*;
    var token_endpoint_buffer = "http://127.0.0.1:1/oauth/token".*;
    const metadata: oauth.Metadata = .{
        .issuer = &issuer_url_buffer,
        .device_authorization_endpoint = &issuer_url_buffer,
        .token_endpoint = &token_endpoint_buffer,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromSeconds(5) });
    const first = try pollBrowserToken(&context, alloc, issuer.provider(), metadata, client_id, "", &cancel_flag, deadline);
    try std.testing.expect(first == .pending);
    var stray_page: [256]u8 = undefined;
    try std.testing.expectStringStartsWith(testBrowserReply(stray, &stray_page), "HTTP/1.1 404");
    try std.testing.expect(context.listener != null);
    try std.testing.expectEqual(@as(usize, 0), issuer.exchanges);

    var browser = try testBrowserGet(port, "/auth/callback?code=test-code&state=test-state");
    defer browser.close(io_mod.getIo());
    switch (try testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag)) {
        .success => |token| {
            var owned = token;
            owned.deinit(alloc);
        },
        else => return error.ExpectedTokens,
    }
    try std.testing.expectEqual(@as(usize, 1), issuer.exchanges);
    try std.testing.expect(context.listener == null);
}

test "a Codex poll whose listener is already closed fails instead of waiting" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();
    context.closeListener();

    var issuer: TestCodexIssuer = .{ .callback_port = port };
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(
        error.ChatGptOAuthCallbackListenerFailed,
        testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag),
    );
    try std.testing.expectEqual(@as(usize, 0), issuer.exchanges);
}

test "a failed Codex code exchange still answers the browser with the failure page after the listener closed" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();
    var browser = try testBrowserGet(port, "/auth/callback?code=test-code&state=test-state");
    defer browser.close(io_mod.getIo());

    var issuer: TestCodexIssuer = .{ .callback_port = port, .fail = true };
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.TestCodeExchangeFailed, testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag));
    try std.testing.expectEqual(@as(usize, 1), issuer.exchanges);
    try std.testing.expect(!issuer.callback_port_open);
    try std.testing.expect(context.pending_callback == null);
    var page: [256]u8 = undefined;
    try std.testing.expectStringStartsWith(testBrowserReply(browser, &page), "HTTP/1.1 400");
}

test "a Codex sign-in the browser refuses stops listening at once" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();
    var browser = try testBrowserGet(port, "/auth/callback?error=access_denied&state=test-state");
    defer browser.close(io_mod.getIo());

    var issuer: TestCodexIssuer = .{ .callback_port = port };
    var cancel_flag = std.atomic.Value(bool).init(false);
    try std.testing.expectError(error.ChatGptAuthorizationFailed, testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag));
    try std.testing.expect(context.listener == null);
    try std.testing.expect(!try testPortTakesConnections(port));
    try std.testing.expectEqual(@as(usize, 0), issuer.exchanges);
}

test "a cancelled Codex sign-in stops listening at once" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();

    var issuer: TestCodexIssuer = .{ .callback_port = port };
    var cancel_flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, testPollCodexBrowser(&context, alloc, &issuer, &cancel_flag));
    try std.testing.expect(context.listener == null);
    try std.testing.expect(!try testPortTakesConnections(port));
}

test "a Codex sign-in stops listening when it ends, however it ended" {
    const alloc = std.testing.allocator;
    var context = try testCodexLoginContext(alloc);
    defer context.deinit(alloc);
    const port = context.listener.?.socket.address.getPort();

    // As the sign-in's worker does when it exits, also on a timeout no poll saw.
    finishSignIn(&context, alloc, false);
    try std.testing.expect(context.listener == null);
    try std.testing.expect(!try testPortTakesConnections(port));
}
