const std = @import("std");
const base64_decode = @import("../shared/base64_decode.zig");
const credentials = @import("credentials.zig");
const browser_callback = @import("browser_callback.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const login_flow = @import("login_flow.zig");
const oauth = @import("oauth.zig");
const oauth_transport = @import("oauth_transport.zig");
const login_plan = @import("plan.zig");
const secret = @import("secret.zig");
const subscription_logout = @import("subscription_logout.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");

const Allocator = std.mem.Allocator;
const FormBody = oauth.FormBody;
const isLoopbackHttpUrl = oauth.isLoopbackHttpUrl;
const pkceChallengeAlloc = oauth.pkceChallengeAlloc;
const randomUrlSafeSecret = oauth.randomUrlSafeSecret;

const client_id = "b1a00492-073a-47ea-816f-4c329264a828";
const token_url = "https://auth.x.ai/oauth2/token";
const issuer_url = "https://auth.x.ai";
const userinfo_url = "https://auth.x.ai/oauth2/userinfo";
const revoke_url = "https://auth.x.ai/oauth2/revoke";
const e2e_token_url_env = "FX_TEST_GROK_TOKEN_URL";
const e2e_issuer_url_env = "FX_TEST_GROK_ISSUER_URL";
const e2e_userinfo_url_env = "FX_TEST_GROK_USERINFO_URL";
const e2e_revoke_url_env = "FX_TEST_GROK_REVOKE_URL";
const browser_scope = "openid profile email offline_access grok-cli:access api:access";
const browser_login_timeout_seconds: i64 = 5 * 60;

pub const RefreshMode = union(enum) {
    if_needed,
    force,
    stored,
    /// xAI rejected this access token: rotate only as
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
    manual_code_mutex: std.Io.Mutex = .init,
    manual_code: ?[]u8 = null,
    pending_callback: ?browser_callback.Accepted(BrowserCallback) = null,

    fn deinit(self: *BrowserLoginContext, alloc: Allocator) void {
        self.finishCallback(alloc, false);
        self.closeListener();
        alloc.free(self.redirect_uri);
        secret.zeroAndFree(alloc, self.code_verifier);
        secret.zeroAndFree(alloc, self.state);
        if (self.manual_code) |code| secret.zeroAndFree(alloc, code);
        self.* = undefined;
    }

    /// Once the sign-in has its code, nothing more may reach its port.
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
            debug_trace.logf("auth", "Grok completion response failed err={s}", .{@errorName(err)});
        };
    }

    fn submitManualCode(self: *BrowserLoginContext, alloc: Allocator, input: []const u8) !void {
        const code = std.mem.trim(u8, input, " \t\r\n");
        if (code.len == 0 or code.len > login_flow.max_manual_code_bytes) {
            return error.InvalidGrokAuthorizationCode;
        }
        for (code) |byte| {
            if (byte < 0x21 or byte > 0x7e) return error.InvalidGrokAuthorizationCode;
        }
        const owned = try alloc.dupe(u8, code);
        errdefer secret.zeroAndFree(alloc, owned);

        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        if (self.manual_code) |pending| secret.zeroAndFree(alloc, pending);
        self.manual_code = owned;
    }

    fn takeManualCode(self: *BrowserLoginContext) ?[]u8 {
        self.manual_code_mutex.lockUncancelable(io_mod.getIo());
        defer self.manual_code_mutex.unlock(io_mod.getIo());
        const code = self.manual_code;
        self.manual_code = null;
        return code;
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
    try credentials.requireSignInStorage(.grok_subscription);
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
            .submit_manual_code = submitBrowserManualCode,
        },
    );
}

fn submitBrowserManualCode(raw: ?*anyopaque, alloc: Allocator, code: []const u8) !void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    try context.submitManualCode(alloc, code);
}

fn prepareBrowserSignIn(alloc: Allocator) !PreparedBrowserLogin {
    const configured_issuer = try configuredEndpoint(alloc, e2e_issuer_url_env, issuer_url);
    defer alloc.free(configured_issuer);
    const configured_token_endpoint = try configuredEndpoint(alloc, e2e_token_url_env, token_url);
    var token_endpoint_owned = true;
    errdefer if (token_endpoint_owned) alloc.free(configured_token_endpoint);

    var listener = try bindBrowserCallback();
    var listener_owned = true;
    errdefer if (listener_owned) listener.deinit(io_mod.getIo());
    const callback_port = listener.socket.address.getPort();
    const redirect_uri = try alloc.print(
        "http://127.0.0.1:{d}/callback",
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
        .authorization_endpoint_suffix = "/oauth2/authorize",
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

fn bindBrowserCallback() !std.Io.net.Server {
    var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    return address.listen(io_mod.getIo(), .{ .reuse_address = true });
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
    if (comptime host_target.is_wasm) return error.GrokOAuthUnavailable;
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    const manual_code = context.takeManualCode();
    defer if (manual_code) |code| secret.zeroAndFree(alloc, code);
    var accepted: ?browser_callback.Accepted(BrowserCallback) = null;
    defer if (accepted) |*callback| {
        callback.callback.deinit(alloc);
        callback.deinit();
    };
    const code = manual_code orelse code: {
        const listener = if (context.listener) |*server| server else return error.GrokOAuthCallbackListenerFailed;
        accepted = (try awaitBrowserCallback(
            alloc,
            listener,
            context.state,
            cancel_flag,
        )) orelse return .pending;
        break :code accepted.?.callback.code;
    };
    context.closeListener();

    var token = exchangeAuthorizationCodeForRedirectWithBounds(
        alloc,
        transport,
        metadata.token_endpoint,
        code,
        context.code_verifier,
        context.redirect_uri,
        cancel_flag,
        deadline,
    ) catch |err| {
        if (accepted) |*callback| callback.respond(.failed) catch {};
        return err;
    };
    errdefer token.deinit(alloc);

    const result = try oauth.takeBrowserPollResult(alloc, &token);
    context.pending_callback = accepted;
    accepted = null;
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
        "https://accounts.x.ai",
    ) catch |err| switch (err) {
        error.OAuthCallbackListenerFailed => error.GrokOAuthCallbackListenerFailed,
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
        error.InvalidGrokOAuthCallback => return .unrelated,
        else => return .{ .failed = err },
    };
    return .{ .accepted = callback };
}

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    _: []const u8,
    _: []const u8,
    token: *oauth.TokenSet,
) !login_flow.SignInCompletion {
    const refresh_token = token.refresh_token orelse return error.GrokRefreshTokenMissing;
    // The sign-in's own transport, which a cancel stops, so Esc returns at once.
    const account_id = try fetchAccountId(alloc, transport, token.access_token, false);
    errdefer alloc.free(account_id);
    const duration_ms = std.math.mul(i64, token.expires_in, std.time.ms_per_s) catch
        return error.InvalidGrokOAuthResponse;
    const expires_at_ms = std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidGrokOAuthResponse;
    const completion: login_flow.SignInCompletion = .{ .grok = .{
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
        .grok => |session| session,
        .vercel, .chatgpt, .google => return error.InvalidSignInCompletion,
    };
    try grok_session.saveNewSessionGated(alloc, session, gate);
}

fn finishSignIn(raw: ?*anyopaque, alloc: Allocator, saved: bool) void {
    const context: *BrowserLoginContext = @ptrCast(@alignCast(raw.?));
    context.finishCallback(alloc, saved);
}

pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
) !void {
    // A hung-up terminal ends the sign-in before any request or address (`tests/tla/drivers/cli_hangup/cli_hangup.test.ts` "fx login grok with stdin hung up and stdout captured prints no address and makes no request").
    try login_flow.failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    var runtime: login_flow.SignInRuntime = .{};
    defer {
        // A Ctrl+C or a hang-up after the grant leaves its tokens to the next
        // `fx login`, `fx logout`, or TUI start, which revokes them.
        _ = runtime.cancel(alloc);
        runtime.keepDiscarded(alloc, .grok);
        runtime.deinit(alloc);
    }
    if (!try startSignIn(&runtime, alloc, transport)) return error.GrokLoginBusy;
    var sigint = login_flow.CliInterrupt.Scope.install(.{ .hang_up = true });
    defer sigint.deinit();

    const authorization_url = (try runtime.browserUrlAlloc(alloc)) orelse
        return error.GrokAuthorizationUrlMissing;
    defer alloc.free(authorization_url);
    try writeStdout("Open this URL to sign in with Grok:\n");
    try writeStdout(authorization_url);
    try writeStdout("\n\nWaiting for browser authorization...\n");
    try writeStdout("Paste the code shown by xAI and press enter if the browser doesn't return.\n");
    if (terminal_hangup.terminalHungUp(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
    if (io_mod.getenv("FX_NO_OPEN_BROWSER") == null) {
        _ = url_opener.open(alloc, authorization_url) catch false;
    }

    var stdin_code: StdinManualCodeReader = .{};
    defer stdin_code.deinit();
    while (true) {
        if (sigint.caught().stopError()) |stop_err| return endOnInterrupt(&runtime, alloc, stop_err);
        if (try stdin_code.poll()) |code| {
            _ = try runtime.submitManualCode(alloc, code);
            stdin_code.clear();
        }
        switch (runtime.pollTransition(alloc)) {
            .none => {
                try login_flow.failIfTerminalHungUp(if (stdin_code.closed) std.posix.STDIN_FILENO else null, std.posix.STDOUT_FILENO);
                io_mod.getIo().sleep(.fromMilliseconds(50), .awake) catch |err| {
                    if (sigint.caught().stopError()) |stop_err| return endOnInterrupt(&runtime, alloc, stop_err);
                    return err;
                };
            },
            .succeeded => |completion| {
                var owned = completion;
                defer owned.deinit(alloc);
                return;
            },
            .failed => |err| return err,
            .cancelled => return sigint.caught().stopError() orelse error.Cancelled,
        }
    }
}

fn endOnInterrupt(
    runtime: *login_flow.SignInRuntime,
    alloc: Allocator,
    stop_err: error{ Interrupted, TerminalHungUp },
) !void {
    if (runtime.cancel(alloc)) return stop_err;
    // A save that already passed its gate finishes on its own; report its actual outcome.
    runtime.awaitSave(null);
    return switch (runtime.pollTransition(alloc)) {
        .succeeded => |completion| {
            var owned = completion;
            owned.deinit(alloc);
        },
        .failed => |err| err,
        .none, .cancelled => stop_err,
    };
}

const StdinManualCodeReader = struct {
    buffer: [login_flow.max_manual_code_bytes]u8 = undefined,
    len: usize = 0,
    closed: bool = false,

    fn poll(self: *StdinManualCodeReader) !?[]const u8 {
        return self.pollFd(std.posix.STDIN_FILENO);
    }

    fn pollFd(self: *StdinManualCodeReader, fd: std.posix.fd_t) !?[]const u8 {
        if (self.closed) return null;
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 0) catch |err| {
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (ready == 0) return null;
        if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0 and
            terminal_hangup.terminalInputGone(fd))
        {
            return error.TerminalHungUp;
        }
        // POLLNVAL is what macOS reports for /dev/null, an open device, so read it to see end of file.
        if ((fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.NVAL)) == 0) return null;

        var chunk: [512]u8 = undefined;
        defer std.crypto.secureZero(u8, &chunk);
        const read_len = std.posix.read(fd, &chunk) catch |err| {
            if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
            return err;
        };
        if (read_len == 0) {
            if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
            self.closed = true;
            return if (self.len == 0) null else self.buffer[0..self.len];
        }
        // The command's paste tracker sees every byte read, also those after
        // the line's end that this read drops.
        login_flow.noteStdinBytes(chunk[0..read_len]);
        const line_end = std.mem.findScalar(u8, chunk[0..read_len], '\n') orelse read_len;
        if (line_end > self.buffer.len - self.len) return error.GrokAuthorizationCodeTooLong;
        @memcpy(self.buffer[self.len..][0..line_end], chunk[0..line_end]);
        self.len += line_end;
        if (line_end < read_len) {
            self.closed = true;
            return self.buffer[0..self.len];
        }
        return null;
    }

    fn clear(self: *StdinManualCodeReader) void {
        std.crypto.secureZero(u8, self.buffer[0..self.len]);
        self.len = 0;
    }

    fn deinit(self: *StdinManualCodeReader) void {
        std.crypto.secureZero(u8, &self.buffer);
        self.* = undefined;
    }
};

const sign_out = subscription_logout.Provider(grok_session, .grok, revokeToken, "Grok");
/// Deletes the saved Grok login, then revokes its refresh token at xAI.
pub const logout = sign_out.logout;
pub const logoutLocally = sign_out.logoutLocally;
pub const retryKeptSignOuts = sign_out.retryKeptSignOuts;

pub fn sourceExists(alloc: Allocator) !bool {
    var session = (try grok_session.load(alloc)) orelse return false;
    defer session.deinit(alloc);
    return true;
}

pub fn loadAccess(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mode: RefreshMode,
) !?Access {
    if (mode == .stored) {
        var session = (try grok_session.load(alloc)) orelse return null;
        defer session.deinit(alloc);
        return takeAccess(&session);
    }

    var mutation = (try grok_session.beginExistingMutation()) orelse return null;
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
        try refreshSession(alloc, transport, &mutation, &session);
    } else if (mode == .replace_rejected) {
        debug_trace.logf("auth", "Grok refresh skipped reason=saved_login_replaced", .{});
    }
    return takeAccess(&session);
}

fn takeAccess(session: *grok_session.Session) Access {
    const access_token = session.access_token;
    session.access_token = &.{};
    const account_id = session.account_id;
    session.account_id = &.{};
    return .{
        .access_token = access_token,
        .account_id = account_id,
        .refresh_after_ms = grok_session.refreshDeadlineMs(session.expires_at_ms),
    };
}

fn refreshSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    mutation: *grok_session.Mutation,
    session: *grok_session.Session,
) !void {
    try mutation.requireWritable();
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    var form: FormBody = .{};
    try form.append(&body.writer, "grant_type", "refresh_token");
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "refresh_token", session.refresh_token);
    appendTeamPrincipal(alloc, &form, &body.writer, session.access_token) catch |err| switch (err) {
        error.InvalidGrokAccessToken => {
            _ = try settleFailedRefresh(alloc, mutation, session.*, .saved_login_unusable, null);
            return error.CredentialRefreshRejected;
        },
        else => return err,
    };
    // Each request has its whole budget from a fresh stamp, so another fx
    // waits for this one however slowly xAI answers.
    mutation.restamp();
    var token = requestRefreshToken(alloc, transport, body.written()) catch |err| {
        _ = try settleFailedRefresh(alloc, mutation, session.*, refreshFailure(err), null);
        return err;
    };
    defer token.deinit(alloc);
    const xai_rotated = token.refresh_token != null;

    // The replacement asks xAI for the account the new token belongs to.
    mutation.restamp();
    var replacement = refreshReplacement(alloc, transport, &token, session.*) catch |err| {
        _ = try settleFailedRefresh(alloc, mutation, session.*, refreshFailure(err), token.refresh_token);
        return err;
    };
    errdefer replacement.deinit(alloc);
    mutation.save(alloc, replacement) catch |err| {
        debug_trace.logf("auth", "Grok refresh save failed err={s}", .{@errorName(err)});
        const rotated = if (xai_rotated) replacement.refresh_token else null;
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

/// The kind of failure `err` from a Grok refresh request or its account
/// lookup is, for `login_plan.afterFailedRefresh`.
fn refreshFailure(err: anyerror) login_plan.RefreshFailure {
    return switch (err) {
        error.CredentialRefreshRejected => .issuer_refused,
        error.GrokAccountChanged => .account_changed,
        error.InvalidGrokOAuthResponse,
        error.InvalidGrokUserInfoResponse,
        error.InvalidGrokAccessToken,
        => .malformed_reply,
        else => .temporary,
    };
}

/// Carries out what `login_plan.afterFailedRefresh` says for the saved login
/// `saved` after a refresh failed, and returns that plan. `rotated` is the
/// refresh token xAI rotated that nothing has saved, if any.
fn settleFailedRefresh(
    alloc: Allocator,
    mutation: *grok_session.Mutation,
    saved: grok_session.Session,
    failure: login_plan.RefreshFailure,
    rotated: ?[]u8,
) !login_plan.SavedLoginPlan {
    const saved_login = login_plan.afterFailedRefresh(failure, rotated != null);
    debug_trace.logf("auth", "Grok refresh failed reason={t} saved_login={t}", .{ failure, saved_login });
    switch (saved_login) {
        .clear => try retireRefreshSession(mutation),
        .keep, .mark_ended => {},
        // The new access token's account is unconfirmed, so the login keeps
        // the old one and refreshes again when it is due.
        .keep_with_rotated_token => {
            var kept = saved;
            kept.refresh_token = rotated.?;
            mutation.save(alloc, kept) catch |err| {
                debug_trace.logf("auth", "Grok rotated refresh token not saved err={s}", .{@errorName(err)});
                return error.CredentialRefreshPersistenceUncertain;
            };
        },
    }
    return saved_login;
}

fn refreshReplacement(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    token: *RefreshTokenResponse,
    current: grok_session.Session,
) !grok_session.Session {
    const account_id = try fetchAccountId(alloc, transport, token.access_token, true);
    errdefer alloc.free(account_id);
    if (!std.mem.eql(u8, account_id, current.account_id)) {
        return error.GrokAccountChanged;
    }
    const expires_at_ms = try refreshedExpiresAtMs(token.expires_in);
    // The reply keeps the rotated token until every check has passed, so a
    // failed one leaves it there for the plan to save (`settleFailedRefresh`).
    // Nothing after the take can fail.
    const refresh_token = if (token.refresh_token) |rotated| blk: {
        token.refresh_token = null;
        break :blk rotated;
    } else try alloc.dupe(u8, current.refresh_token);
    const replacement = grok_session.Session{
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .account_id = account_id,
    };
    token.access_token = &.{};
    return replacement;
}

/// When a refreshed login whose reply gave `expires_in` seconds expires, or
/// `error.InvalidGrokOAuthResponse` for no lifetime, one of zero or less, or
/// one that overflows an i64 in milliseconds from now.
fn refreshedExpiresAtMs(expires_in: ?i64) !i64 {
    const seconds = expires_in orelse return error.InvalidGrokOAuthResponse;
    if (seconds <= 0) return error.InvalidGrokOAuthResponse;
    const duration_ms = std.math.mul(i64, seconds, std.time.ms_per_s) catch
        return error.InvalidGrokOAuthResponse;
    return std.math.add(i64, io_mod.milliTimestamp(), duration_ms) catch
        return error.InvalidGrokOAuthResponse;
}

fn retireRefreshSession(mutation: *grok_session.Mutation) !void {
    const outcome = mutation.delete() catch return error.CredentialRefreshPersistenceUncertain;
    if (outcome == .deleted_not_durable) return error.CredentialRefreshPersistenceUncertain;
}

const RefreshTokenResponse = struct {
    access_token: []u8,
    refresh_token: ?[]u8,
    /// The lifetime in seconds as the reply gave it, unchecked, or null when
    /// it gave none that is an integer.
    expires_in: ?i64,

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
        .method = .post_form,
        .url = endpoint_url,
        .payload = payload,
        .outlives_cancel = true,
    });
    defer response.deinit(alloc);
    // A redirect's body is not the token endpoint's answer, so its
    // `invalid_grant` must not end the saved login (RULES.md R4.8).
    if (response.redirected()) {
        debug_trace.logf("auth", "Grok refresh request redirected status={d}", .{response.status});
        return error.GrokOAuthRequestFailed;
    }
    if (response.disposition != .accepted) {
        debug_trace.logf("auth", "Grok refresh request rejected status={d}", .{response.status});
        if (response.status == 400 and try oauth_transport.hasOAuthErrorCode(alloc, response.body, false, &.{"invalid_grant"})) {
            return error.CredentialRefreshRejected;
        }
        return error.GrokOAuthRequestFailed;
    }
    const bytes = response.takeBody();
    defer secret.zeroAndFree(alloc, bytes);
    var wiping: secret.Wiping = .init(alloc);
    var parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGrokOAuthResponse;
    const object = parsed.value.object;
    const access_token_val = object.get("access_token") orelse return error.InvalidGrokOAuthResponse;
    if (access_token_val != .string or !oauth.isValidBearerToken(access_token_val.string)) return error.InvalidGrokOAuthResponse;
    const access_token = try alloc.dupe(u8, access_token_val.string);
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = if (object.get("refresh_token")) |value| blk: {
        if (value != .string or value.string.len == 0) return error.InvalidGrokOAuthResponse;
        break :blk try alloc.dupe(u8, value.string);
    } else null;
    errdefer if (refresh_token) |token| secret.zeroAndFree(alloc, token);
    // refreshReplacement checks the lifetime, so a reply that rotated the
    // refresh token reaches the plan whatever lifetime it gave.
    const expires_in: ?i64 = if (object.get("expires_in")) |value| switch (value) {
        .integer => |seconds| seconds,
        else => null,
    } else null;
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
    };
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
    var form: FormBody = .{};
    var wiping: secret.Wiping = .init(alloc);
    var body: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer body.deinit();
    try form.append(&body.writer, "grant_type", "authorization_code");
    try form.append(&body.writer, "client_id", client_id);
    try form.append(&body.writer, "code", authorization_code);
    try form.append(&body.writer, "code_verifier", code_verifier);
    try form.append(&body.writer, "redirect_uri", redirect_uri);
    return requestTokenAtWithBounds(alloc, transport, endpoint_url, body.written(), cancel_flag, deadline);
}

fn requestTokenAtWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint_url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
) !TokenSet {
    const bytes = try requestAcceptedWithBounds(
        alloc,
        transport,
        .post_form,
        endpoint_url,
        payload,
        cancel_flag,
        deadline,
    );
    defer secret.zeroAndFree(alloc, bytes);
    return oauth.parseBrowserTokenSet(alloc, bytes) catch |err| switch (err) {
        error.InvalidOAuthResponse => return error.InvalidGrokOAuthResponse,
        else => return err,
    };
}

fn configuredEndpoint(alloc: Allocator, env_name: []const u8, default_url: []const u8) ![]u8 {
    return oauth.configuredEndpoint(alloc, env_name, default_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidE2EGrokEndpoint,
    };
}

/// The account `access_token` belongs to. Caller owns the returned id. Pass
/// `outlives_cancel` for a refresh, which has already retired the old
/// refresh token by the time it asks (`oauth_transport.Request`).
fn fetchAccountId(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    outlives_cancel: bool,
) ![]u8 {
    // userinfo has no personal identity for a Team token.
    if (try teamPrincipalId(alloc, access_token)) |team_id| return team_id;

    const endpoint_url = try configuredEndpoint(alloc, e2e_userinfo_url_env, userinfo_url);
    defer alloc.free(endpoint_url);
    const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, authorization);
    var response = try transport.execute(alloc, .{
        .method = .get,
        .url = endpoint_url,
        .authorization = authorization,
        .outlives_cancel = outlives_cancel,
    });
    defer response.deinit(alloc);
    if (response.disposition != .accepted) return error.GrokUserInfoRequestFailed;
    // The reply can quote the access token, so every block the parse gives back is wiped (R4.8).
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), response.body, .{}) catch
        return error.InvalidGrokUserInfoResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidGrokUserInfoResponse;
    const account_id = dupeRequiredString(alloc, parsed.value.object, "sub") catch
        return error.InvalidGrokUserInfoResponse;
    errdefer alloc.free(account_id);
    if (!grok_session.validAccountId(account_id)) return error.InvalidGrokUserInfoResponse;
    return account_id;
}

const team_principal_type = "Team";

/// The Grok Team `access_token` was issued for, from its `principal_type`
/// and `principal_id` claims, or null for a personal account or a token
/// without them. A Team token with no usable id is
/// `error.InvalidGrokAccessToken`. The token comes straight from xAI's token
/// endpoint over TLS, so its signature is not checked here. Caller owns the
/// returned id. (`tests/tla/grok_oauth/GrokIdentity.tla` UsableSignInCompletes)
fn teamPrincipalId(alloc: Allocator, access_token: []const u8) !?[]u8 {
    var parts = std.mem.splitScalar(u8, access_token, '.');
    _ = parts.next(); // the header
    const encoded = parts.next() orelse return null;
    _ = parts.next() orelse return null; // the signature
    if (parts.next() != null) return null;

    const payload = try alloc.alloc(u8, base64_decode.calcSizeForSliceUrlSafeNoPad(encoded) catch return null);
    defer secret.zeroAndFree(alloc, payload);
    base64_decode.decodeUrlSafeNoPad(payload, encoded) catch return null;
    // The parse's arena holds the token's claims, so every block it gives back is wiped.
    var wiping: secret.Wiping = .init(alloc);
    var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), payload, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const claims = parsed.value.object;

    const principal_type = claims.get("principal_type") orelse claims.get("principalType") orelse return null;
    if (principal_type != .string or !std.mem.eql(u8, principal_type.string, team_principal_type)) return null;
    const principal_id = claims.get("principal_id") orelse claims.get("principalId") orelse
        return error.InvalidGrokAccessToken;
    if (principal_id != .string or !grok_session.validAccountId(principal_id.string)) {
        return error.InvalidGrokAccessToken;
    }
    return try alloc.dupe(u8, principal_id.string);
}

/// Names the Team `access_token` was issued for in a refresh form. Without
/// it xAI refreshes into the person's own account, which fx then rejects as
/// another account. A personal token adds nothing.
/// (`tests/tla/grok_oauth/GrokIdentity.tla` RefreshKeepsAccount)
fn appendTeamPrincipal(
    alloc: Allocator,
    form: *FormBody,
    writer: *std.Io.Writer,
    access_token: []const u8,
) !void {
    const team_id = (try teamPrincipalId(alloc, access_token)) orelse return;
    defer alloc.free(team_id);
    try form.append(writer, "principal_type", team_principal_type);
    try form.append(writer, "principal_id", team_id);
}

pub fn revokeToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    token: []const u8,
) !void {
    const endpoint_url = try configuredEndpoint(alloc, e2e_revoke_url_env, revoke_url);
    defer alloc.free(endpoint_url);
    try oauth.revokeToken(alloc, transport, endpoint_url, client_id, token, null);
}

fn requestAcceptedWithBounds(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    method: oauth_transport.Method,
    url: []const u8,
    payload: []const u8,
    cancel_flag: ?*std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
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
        debug_trace.logf("auth", "Grok OAuth request rejected status={d}", .{response.status});
        return error.GrokOAuthRequestFailed;
    }
    return response.takeBody();
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return error.InvalidGrokOAuthResponse;
    if (value != .string or value.string.len == 0) return error.InvalidGrokOAuthResponse;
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
    try out.writer.print("{s}/oauth2/authorize?", .{std.mem.trimEnd(u8, issuer, "/")});
    var form: FormBody = .{};
    try form.append(&out.writer, "response_type", "code");
    try form.append(&out.writer, "client_id", client_id);
    try form.append(&out.writer, "redirect_uri", redirect_uri);
    try form.append(&out.writer, "scope", browser_scope);
    try form.append(&out.writer, "code_challenge", code_challenge);
    try form.append(&out.writer, "code_challenge_method", "S256");
    try form.append(&out.writer, "state", state);
    try form.append(&out.writer, "referrer", "fx");
    return out.toOwnedSlice();
}

fn parseBrowserCallbackTarget(
    alloc: Allocator,
    target: []const u8,
    expected_state: []const u8,
) !BrowserCallback {
    const prefix = "/callback?";
    if (!std.mem.startsWith(u8, target, prefix) or std.mem.findScalar(u8, target, '#') != null) {
        return error.InvalidGrokOAuthCallback;
    }
    const query = target[prefix.len..];
    if (queryValueAlloc(alloc, query, "error")) |denial| {
        alloc.free(denial);
        const denial_state = queryValueAlloc(alloc, query, "state") catch
            return error.InvalidGrokOAuthCallback;
        defer secret.zeroAndFree(alloc, denial_state);
        if (!std.mem.eql(u8, denial_state, expected_state)) return error.GrokOAuthStateMismatch;
        return error.GrokAuthorizationFailed;
    } else |_| {}
    const code = try queryValueAlloc(alloc, query, "code");
    errdefer secret.zeroAndFree(alloc, code);
    const state = try queryValueAlloc(alloc, query, "state");
    defer secret.zeroAndFree(alloc, state);
    if (!std.mem.eql(u8, state, expected_state)) return error.GrokOAuthStateMismatch;
    return .{ .code = code };
}

fn queryValueAlloc(alloc: Allocator, query: []const u8, key: []const u8) ![]u8 {
    return oauth.queryValueNonEmptyAlloc(alloc, query, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidGrokOAuthCallback,
    };
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

test "a Grok sign-in asks for its account through the sign-in's own transport, which a cancel stops" {
    const alloc = std.testing.allocator;
    const Userinfo = struct {
        calls: usize = 0,
        fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return .{ .disposition = .accepted, .body = try a.dupe(u8, "{\"sub\":\"acct_123\"}") };
        }
    };
    var userinfo: Userinfo = .{};
    var token: oauth.TokenSet = .{
        .access_token = try alloc.dupe(u8, "access"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_in = 3600,
        .scope = try alloc.dupe(u8, "openid"),
        .token_type = try alloc.dupe(u8, "Bearer"),
    };
    defer token.deinit(alloc);
    // No sign-in context: the request must go out on the transport given.
    var completion = try completeSignIn(null, alloc, .{ .context = &userinfo, .execute_fn = Userinfo.execute }, "", "", &token);
    defer completion.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), userinfo.calls);
    try std.testing.expectEqualStrings("acct_123", completion.grok.account_id);
}

test "Grok E2E OAuth endpoint overrides accept only loopback HTTP" {
    try std.testing.expect(isLoopbackHttpUrl("http://127.0.0.1:1234/token"));
    try std.testing.expect(isLoopbackHttpUrl("http://localhost:1234/token"));
    try std.testing.expect(!isLoopbackHttpUrl("https://127.0.0.1:1234/token"));
    try std.testing.expect(!isLoopbackHttpUrl("http://example.com:1234/token"));
}

test "Grok account identity comes from authenticated userinfo" {
    const State = struct {
        authorization_seen: bool = false,

        fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.authorization_seen = std.mem.eql(u8, request.authorization orelse "", "Bearer access-token");
            return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{\"sub\":\"acct_test\"}") };
        }
    };
    var state = State{};
    const account_id = try fetchAccountId(
        std.testing.allocator,
        .{ .context = &state, .execute_fn = State.execute },
        "access-token",
        false,
    );
    defer std.testing.allocator.free(account_id);
    try std.testing.expect(state.authorization_seen);
    try std.testing.expectEqualStrings("acct_test", account_id);
}

test "Grok account identity rejects unsafe userinfo bytes" {
    const State = struct {
        fn execute(_: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{\"sub\":\"acct\\ninjected\"}") };
        }
    };
    try std.testing.expectError(
        error.InvalidGrokUserInfoResponse,
        fetchAccountId(
            std.testing.allocator,
            .{ .execute_fn = State.execute },
            "access-token",
            false,
        ),
    );
}

/// Writes an access token whose payload is `payload`, between a header and a
/// signature that fx never checks.
fn writeTestAccessToken(writer: *std.Io.Writer, payload: []const u8) !void {
    try writer.writeAll("eyJhbGciOiJSUzI1NiJ9.");
    try std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encodeWriter(writer, payload);
    try writer.writeAll(".signature");
}

fn testAccessToken(alloc: Allocator, payload: []const u8) ![]u8 {
    var token: std.Io.Writer.Allocating = .init(alloc);
    errdefer token.deinit();
    try writeTestAccessToken(&token.writer, payload);
    return token.toOwnedSlice();
}

/// A userinfo endpoint that counts its requests. With `refuse_all` it answers
/// 403, as xAI's does for a Team token.
const TestUserInfo = struct {
    refuse_all: bool,
    requests: usize = 0,

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *TestUserInfo = @ptrCast(@alignCast(raw.?));
        self.requests += 1;
        if (self.refuse_all) {
            return .{ .disposition = .rejected, .body = try alloc.dupe(u8, "{\"error\":\"insufficient_scope\"}") };
        }
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{\"sub\":\"user_from_userinfo\"}") };
    }

    fn transport(self: *TestUserInfo) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }
};

test "a Grok Team account is named by the principal in its access token, not userinfo" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../shared/text_utils.zig");
    const longest_id = text_utils.repeat("t", 1024);
    const payloads = [_][]const u8{
        "{\"principal_type\":\"Team\",\"principal_id\":\"team_test\"}",
        "{\"principalType\":\"Team\",\"principalId\":\"team_test\"}",
        "{\"sub\":\"user\",\"principal_type\":\"Team\",\"principal_id\":\"team_test\",\"exp\":1}",
        "{\"principal_type\":\"Team\",\"principal_id\":\"" ++ longest_id ++ "\"}",
    };
    const ids = [_][]const u8{ "team_test", "team_test", "team_test", longest_id };
    for (payloads, ids) |payload, id| {
        const token = try testAccessToken(alloc, payload);
        defer alloc.free(token);
        var userinfo: TestUserInfo = .{ .refuse_all = true };
        const account_id = try fetchAccountId(alloc, userinfo.transport(), token, false);
        defer alloc.free(account_id);
        try std.testing.expectEqualStrings(id, account_id);
        try std.testing.expectEqual(@as(usize, 0), userinfo.requests);
    }
}

test "a Grok Team token without a usable principal_id is refused" {
    const alloc = std.testing.allocator;
    const text_utils = @import("../shared/text_utils.zig");
    const payloads = [_][]const u8{
        "{\"principal_type\":\"Team\"}",
        "{\"principal_type\":\"Team\",\"principal_id\":\"\"}",
        "{\"principal_type\":\"Team\",\"principal_id\":\"team test\"}",
        "{\"principal_type\":\"Team\",\"principal_id\":\"team\\ninjected\"}",
        "{\"principal_type\":\"Team\",\"principal_id\":42}",
        "{\"principal_type\":\"Team\",\"principal_id\":\"" ++ text_utils.repeat("t", 1025) ++ "\"}",
    };
    for (payloads) |payload| {
        const token = try testAccessToken(alloc, payload);
        defer alloc.free(token);
        var userinfo: TestUserInfo = .{ .refuse_all = true };
        try std.testing.expectError(error.InvalidGrokAccessToken, fetchAccountId(alloc, userinfo.transport(), token, false));
        try std.testing.expectEqual(@as(usize, 0), userinfo.requests);
    }
}

test "Grok personal and claimless tokens keep the userinfo path" {
    const alloc = std.testing.allocator;
    const payloads = [_][]const u8{
        "{\"principal_type\":\"User\",\"principal_id\":\"user_from_claim\"}",
        "{\"principal_type\":\"team\",\"principal_id\":\"user_from_claim\"}",
        "{\"sub\":\"user_from_claim\"}",
        "[\"principal_type\",\"Team\"]",
        "not json",
    };
    for (payloads) |payload| {
        const token = try testAccessToken(alloc, payload);
        defer alloc.free(token);
        var userinfo: TestUserInfo = .{ .refuse_all = false };
        const account_id = try fetchAccountId(alloc, userinfo.transport(), token, false);
        defer alloc.free(account_id);
        try std.testing.expectEqualStrings("user_from_userinfo", account_id);
        try std.testing.expectEqual(@as(usize, 1), userinfo.requests);
    }
    // Tokens that are not a three-part JWT, or whose payload is not base64url.
    for ([_][]const u8{ "access-token", "header.payload", "a.b.c.d", "header.!!!.signature", "header..signature" }) |token| {
        var userinfo: TestUserInfo = .{ .refuse_all = false };
        const account_id = try fetchAccountId(alloc, userinfo.transport(), token, false);
        defer alloc.free(account_id);
        try std.testing.expectEqualStrings("user_from_userinfo", account_id);
        try std.testing.expectEqual(@as(usize, 1), userinfo.requests);
    }
}

test "a Grok Team refresh names its Team, and a personal one names no principal" {
    const alloc = std.testing.allocator;
    const team_form = "refresh_token=r&principal_type=Team&principal_id=team-test";
    const cases = [_]struct { payload: []const u8, form: []const u8 }{
        .{ .payload = "{\"principal_type\":\"Team\",\"principal_id\":\"team-test\"}", .form = team_form },
        .{ .payload = "{\"principalType\":\"Team\",\"principalId\":\"team-test\"}", .form = team_form },
        .{ .payload = "{\"principal_type\":\"User\",\"principal_id\":\"user_test\"}", .form = "refresh_token=r" },
        .{ .payload = "{\"sub\":\"user_test\"}", .form = "refresh_token=r" },
    };
    for (cases) |case| {
        const token = try testAccessToken(alloc, case.payload);
        defer alloc.free(token);
        var body: std.Io.Writer.Allocating = .init(alloc);
        defer body.deinit();
        var form: FormBody = .{};
        try form.append(&body.writer, "refresh_token", "r");
        try appendTeamPrincipal(alloc, &form, &body.writer, token);
        try std.testing.expectEqualStrings(case.form, body.written());
    }

    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    var form: FormBody = .{};
    try appendTeamPrincipal(alloc, &form, &body.writer, "access-token");
    try std.testing.expectEqualStrings("", body.written());

    const unusable = try testAccessToken(alloc, "{\"principal_type\":\"Team\",\"principal_id\":\"team test\"}");
    defer alloc.free(unusable);
    try std.testing.expectError(error.InvalidGrokAccessToken, appendTeamPrincipal(alloc, &form, &body.writer, unusable));
}

test "reading the Team from a Grok access token gives back no block that still holds its claims" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    const team = try testAccessToken(std.testing.allocator, "{\"sub\":\"SECRET_MARK\",\"principal_type\":\"Team\",\"principal_id\":\"team_test\"}");
    defer std.testing.allocator.free(team);
    const personal = try testAccessToken(std.testing.allocator, "{\"sub\":\"SECRET_MARK\",\"principal_type\":\"User\"}");
    defer std.testing.allocator.free(personal);
    const unusable = try testAccessToken(std.testing.allocator, "{\"sub\":\"SECRET_MARK\",\"principal_type\":\"Team\",\"principal_id\":\"team test\"}");
    defer std.testing.allocator.free(unusable);
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        {
            const team_id = (try teamPrincipalId(alloc, team)) orelse return error.TestUnexpectedResult;
            defer alloc.free(team_id);
            try std.testing.expectEqualStrings("team_test", team_id);
        }
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expect((try teamPrincipalId(scan.allocator(), personal)) == null);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expectError(error.InvalidGrokAccessToken, teamPrincipalId(scan.allocator(), unusable));
        try scan.expectWiped();
    }
}

const quoted_grok_token = "SECRET_MARK_grok_access";

/// A userinfo endpoint that answers `body` to a request that sends
/// `quoted_grok_token`.
const QuotingUserInfo = struct {
    body: []const u8,

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *QuotingUserInfo = @ptrCast(@alignCast(raw.?));
        try std.testing.expectEqualStrings("Bearer " ++ quoted_grok_token, request.authorization.?);
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, self.body) };
    }

    fn transport(self: *QuotingUserInfo) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }
};

test "a Grok account lookup whose reply quotes the access token plain gives back no block that still holds it" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_grok_token };
    const alloc = scan.allocator();
    var userinfo: QuotingUserInfo = .{ .body = "{\"sub\":\"user_1\",\"echo\":\"" ++ quoted_grok_token ++ "\"}" };
    const account_id = try fetchAccountId(alloc, userinfo.transport(), quoted_grok_token, false);
    try std.testing.expectEqualStrings("user_1", account_id);
    alloc.free(account_id);
    try scan.expectWiped();
}

test "a Grok account lookup whose reply quotes the access token as a JSON escape gives back no block that still holds it" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_grok_token };
    const alloc = scan.allocator();
    const escaped = "\\u0053" ++ quoted_grok_token[1..];
    var userinfo: QuotingUserInfo = .{ .body = "{\"sub\":\"user_1\",\"echo\":\"" ++ escaped ++ "\"}" };
    const account_id = try fetchAccountId(alloc, userinfo.transport(), quoted_grok_token, true);
    try std.testing.expectEqualStrings("user_1", account_id);
    alloc.free(account_id);
    try scan.expectWiped();
}

test "a Grok account lookup whose reply fails its parse after the access token gives back no block that still holds it" {
    const testing_allocator = @import("../shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_grok_token };
    const escaped = "\\u0053" ++ quoted_grok_token[1..];
    var userinfo: QuotingUserInfo = .{ .body = "{\"echo\":\"" ++ escaped ++ "\",\"sub\":" };
    try std.testing.expectError(
        error.InvalidGrokUserInfoResponse,
        fetchAccountId(scan.allocator(), userinfo.transport(), quoted_grok_token, false),
    );
    try scan.expectWiped();
}

/// The most bytes of an input that `fuzzTeamPrincipal` reads. A saved input past it
/// reads as empty.
const grok_access_token_buffer_bytes = 256;

fn fuzzTeamPrincipal(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var raw: [grok_access_token_buffer_bytes]u8 = undefined;
    const bytes = raw[0..smith.slice(&raw)];
    var token: std.Io.Writer.Allocating = .init(alloc);
    defer token.deinit();
    // What a token built from chosen claims must give.
    var want: ?enum { none, team, refused } = null;
    switch (smith.valueRangeAtMost(u8, 0, 2)) {
        // Arbitrary bytes as the whole token.
        0 => try token.writer.writeAll(bytes),
        // Arbitrary bytes as the payload of a three-part token.
        1 => try writeTestAccessToken(&token.writer, bytes),
        // Claims with a chosen principal_type, spelled either way, and an
        // ASCII principal_id, so it survives JSON unchanged.
        else => {
            for (bytes) |*byte| byte.* &= 0x7f;
            const types = [_][]const u8{ team_principal_type, "User", "team", "" };
            const principal_type = types[smith.valueRangeAtMost(u8, 0, types.len - 1)];
            var claims: std.Io.Writer.Allocating = .init(alloc);
            defer claims.deinit();
            if (smith.valueRangeAtMost(u8, 0, 1) == 0) {
                try std.json.Stringify.value(.{ .principal_type = principal_type, .principal_id = bytes }, .{}, &claims.writer);
            } else {
                try std.json.Stringify.value(.{ .principalType = principal_type, .principalId = bytes }, .{}, &claims.writer);
            }
            try writeTestAccessToken(&token.writer, claims.written());
            want = if (!std.mem.eql(u8, principal_type, team_principal_type))
                .none
            else if (grok_session.validAccountId(bytes)) .team else .refused;
        },
    }

    const team_id = teamPrincipalId(alloc, token.written()) catch |err| {
        try std.testing.expect(err == error.InvalidGrokAccessToken);
        if (want) |expected| try std.testing.expect(expected == .refused);
        return;
    } orelse {
        if (want) |expected| try std.testing.expect(expected == .none);
        return;
    };
    defer alloc.free(team_id);
    try std.testing.expect(grok_session.validAccountId(team_id));
    if (want) |expected| {
        try std.testing.expect(expected == .team);
        try std.testing.expectEqualStrings(bytes, team_id);
    }
}

test "a Grok access token gives its Team, none, or a refusal on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    // Each id as the whole token, as the payload of a three-part token, and as the principal_id of a
    // Team in claims spelled either way, of a lowercase team, and of a User. The id with a space is
    // refused for a Team.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .int = 1 }}, &.{ .{ .int = 2 }, .{ .int = 0 }, .{ .int = 0 } }, &.{ .{ .int = 2 }, .{ .int = 0 }, .{ .int = 1 } }, &.{ .{ .int = 2 }, .{ .int = 2 }, .{ .int = 0 } }, &.{ .{ .int = 2 }, .{ .int = 1 }, .{ .int = 0 } } };
    const seeds = fuzz_seed.slicesThen(.{ "", "team_42", "team 42" }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzTeamPrincipal, &seeds);
    try std.testing.fuzz({}, fuzzTeamPrincipal, .{ .corpus = &(seeds ++ @import("fuzz_corpus").grok_access_token.*) });
}

test "every saved input of the grok_access_token fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").grok_access_token, grok_access_token_buffer_bytes);
}

test "Grok refresh uses form encoding and accepts omitted token rotation" {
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
                .body = try alloc.dupe(u8, "{\"access_token\":\"new-access\",\"expires_in\":3600}"),
            };
        }
    };
    var state = State{};
    var response = try requestRefreshToken(
        std.testing.allocator,
        .{ .context = &state, .execute_fn = State.execute },
        "client_id=client&grant_type=refresh_token&refresh_token=refresh",
    );
    defer response.deinit(std.testing.allocator);

    try std.testing.expectEqual(oauth_transport.Method.post_form, state.method.?);
    // A cancel never cuts the token request off (`oauth_transport.Request`).
    try std.testing.expect(state.outlives_cancel);
    try std.testing.expect(std.mem.find(u8, state.payload[0..state.payload_len], "grant_type=refresh_token") != null);
    try std.testing.expect(response.refresh_token == null);
    try std.testing.expectEqual(@as(?i64, 3600), response.expires_in);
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

test "a Grok refresh that gets a redirect fails as a request and keeps the login, whatever its body says" {
    // From the token endpoint itself, this body ends the saved login.
    const body = "{\"error\":\"invalid_grant\"}";
    for ([_]u16{ 302, 307 }) |status| {
        var redirect: RefusingTokenEndpoint = .{ .status = status, .body = body };
        try std.testing.expectError(error.GrokOAuthRequestFailed, requestRefreshToken(std.testing.allocator, redirect.provider(), "grant_type=refresh_token"));
        try std.testing.expectEqual(@as(usize, 1), redirect.requests);
    }
    var refusal: RefusingTokenEndpoint = .{ .status = 400, .body = body };
    try std.testing.expectError(error.CredentialRefreshRejected, requestRefreshToken(std.testing.allocator, refusal.provider(), "grant_type=refresh_token"));
}

test "a Grok refresh retires only on HTTP 400 with parsed top-level JSON invalid_grant" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 0, 401, 403, 404, 429, 500, 503 }) |status| {
        var refusal: RefusingTokenEndpoint = .{ .status = status, .body = "{\"error\":\"invalid_grant\"}" };
        try std.testing.expectError(error.GrokOAuthRequestFailed, requestRefreshToken(alloc, refusal.provider(), "grant_type=refresh_token"));
    }
    for ([_][]const u8{
        "<html>\"invalid_grant\"</html>",
        "{\"error_description\":\"invalid_grant\"}",
        "{\"error\":{\"code\":\"invalid_grant\"}}",
        "{\"error\":\"invalid_client\"}",
        "[]",
    }) |non_matching| {
        var refusal: RefusingTokenEndpoint = .{ .status = 400, .body = non_matching };
        try std.testing.expectError(error.GrokOAuthRequestFailed, requestRefreshToken(alloc, refusal.provider(), "grant_type=refresh_token"));
    }
}

/// The saved login a refresh in these tests starts from, owned by the caller.
fn savedSession(alloc: Allocator) !grok_session.Session {
    const access_token = try alloc.dupe(u8, "old-access");
    errdefer alloc.free(access_token);
    const refresh_token = try alloc.dupe(u8, "old-refresh");
    errdefer alloc.free(refresh_token);
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = 0,
        .account_id = try alloc.dupe(u8, "acct_grok"),
    };
}

test "Grok refresh frees each token once and leaves the rotated token in the reply when the lifetime is unusable" {
    const UserInfo = struct {
        fn execute(_: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
            return .{ .disposition = .accepted, .body = try alloc.dupe(u8, "{\"sub\":\"acct_grok\"}") };
        }
    };
    const alloc = std.testing.allocator;
    var current = try savedSession(alloc);
    defer current.deinit(alloc);

    // A missing lifetime, zero, one below zero, one whose milliseconds
    // overflow, and one that overflows when added to now, with and without a
    // rotated refresh token.
    const lifetimes = [_]?i64{ null, 0, -1, std.math.maxInt(i64), @divTrunc(std.math.maxInt(i64), std.time.ms_per_s) };
    for (lifetimes) |expires_in| {
        for ([_]bool{ true, false }) |rotated| {
            var token = RefreshTokenResponse{
                .access_token = try alloc.dupe(u8, "new-access"),
                .refresh_token = if (rotated) try alloc.dupe(u8, "rotated-refresh") else null,
                .expires_in = expires_in,
            };
            // refreshSession releases the reply the same way after a failure.
            defer token.deinit(alloc);
            try std.testing.expectError(
                error.InvalidGrokOAuthResponse,
                refreshReplacement(alloc, .{ .execute_fn = UserInfo.execute }, &token, current),
            );
            // The plan saves the rotated token from the reply (`settleFailedRefresh`).
            try std.testing.expectEqual(rotated, token.refresh_token != null);
        }
    }

    // A usable lifetime moves the rotated token into the new session.
    var token = RefreshTokenResponse{
        .access_token = try alloc.dupe(u8, "new-access"),
        .refresh_token = try alloc.dupe(u8, "rotated-refresh"),
        .expires_in = 3600,
    };
    defer token.deinit(alloc);
    var replacement = try refreshReplacement(alloc, .{ .execute_fn = UserInfo.execute }, &token, current);
    defer replacement.deinit(alloc);
    try std.testing.expectEqualStrings("rotated-refresh", replacement.refresh_token);
    try std.testing.expect(token.refresh_token == null);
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
        try body.writer.writeAll("{\"access_token\":\"new-access\"");
        if (smith.value(bool)) try body.writer.writeAll(",\"refresh_token\":\"rotated-refresh\"");
        switch (smith.valueRangeAtMost(u8, 0, 3)) {
            0 => {},
            1 => try body.writer.print(",\"expires_in\":{d}", .{smith.value(i64)}),
            // Lifetimes whose sum with now is close to overflowing.
            2 => try body.writer.print(",\"expires_in\":{d}", .{@divTrunc(std.math.maxInt(i64), std.time.ms_per_s) - smith.valueRangeAtMost(i64, -1000, 1000)}),
            else => try body.writer.print(",\"expires_in\":{d}", .{smith.valueRangeAtMost(i64, 1, 1 << 40)}),
        }
        try body.writer.writeAll("}");
    }
    const Issuer = struct {
        reply: []const u8,
        account: []const u8,

        fn execute(raw: ?*anyopaque, a: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const text = if (request.method == .get)
                try a.print("{{\"sub\":\"{s}\"}}", .{self.account})
            else
                try a.dupe(u8, self.reply);
            return .{ .disposition = .accepted, .body = text };
        }
    };
    var issuer = Issuer{ .reply = body.written(), .account = if (smith.value(bool)) "acct_grok" else "acct_other" };
    const transport: oauth_transport.Provider = .{ .context = &issuer, .execute_fn = Issuer.execute };

    var token = requestRefreshToken(alloc, transport, "grant_type=refresh_token") catch return;
    // refreshSession releases the reply the same way whatever happens next.
    defer token.deinit(alloc);
    // The refresh token the new session must hold: the rotated one, or a
    // copy of the saved one.
    const want = try alloc.dupe(u8, token.refresh_token orelse "old-refresh");
    defer alloc.free(want);
    var current = try savedSession(alloc);
    defer current.deinit(alloc);
    const rotated = token.refresh_token != null;
    var replacement = refreshReplacement(alloc, transport, &token, current) catch {
        // A failed check leaves the rotated token in the reply for the plan.
        try std.testing.expectEqual(rotated, token.refresh_token != null);
        return;
    };
    defer replacement.deinit(alloc);
    try std.testing.expect(token.refresh_token == null);
    try std.testing.expectEqualStrings(want, replacement.refresh_token);
}

test "a Grok refresh frees each token once on fuzzed replies" {
    const fuzz_seed = @import("fuzz_seed");
    const yes = comptime fuzz_seed.value(bool, true);
    const no = comptime fuzz_seed.value(bool, false);
    // A reply is its kind (0 raw bytes, else a token reply), whether it rotates the refresh token and
    // how it gives a lifetime, then which account the user info names.
    const seeds = [_][]const u8{
        "",
        // Bytes that are not JSON.
        fuzz_seed.encode(&.{ .{ .int = 0 }, .{ .bytes = "not json" }, yes }),
        // A rotated refresh token and a lifetime of an hour.
        fuzz_seed.encode(&.{ .{ .int = 1 }, yes, .{ .int = 3 }, fuzz_seed.ranged(i64, 3600), yes }),
        // No rotation, and a lifetime below zero.
        fuzz_seed.encode(&.{ .{ .int = 2 }, no, .{ .int = 1 }, fuzz_seed.value(i64, -1), yes }),
        // A rotated token for the saved account whose lifetime overflows in milliseconds, then one
        // whose lifetime in milliseconds overflows when added to now: each is refused.
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, -1000), yes }),
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, 1000), yes }),
        // The second for another account, which is refused before its lifetime is used.
        fuzz_seed.encode(&.{ .{ .int = 3 }, yes, .{ .int = 2 }, fuzz_seed.ranged(i64, 1000), no }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzRefreshReply, &seeds);
    try std.testing.fuzz({}, fuzzRefreshReply, .{ .corpus = &(seeds ++ @import("fuzz_corpus").grok_refresh_reply.*) });
}

test "Grok browser authorization URL uses PKCE without device authentication" {
    const url = try buildBrowserAuthorizationUrl(
        std.testing.allocator,
        "https://auth.x.ai",
        "http://127.0.0.1:1455/callback",
        "challenge-value",
        "state-value",
    );
    defer std.testing.allocator.free(url);

    try std.testing.expect(std.mem.startsWith(u8, url, "https://auth.x.ai/oauth2/authorize?"));
    try std.testing.expect(std.mem.find(u8, url, "response_type=code") != null);
    try std.testing.expect(std.mem.find(u8, url, "code_challenge=challenge-value") != null);
    try std.testing.expect(std.mem.find(u8, url, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.find(u8, url, "state=state-value") != null);
    try std.testing.expect(std.mem.find(u8, url, "referrer=fx") != null);
    try std.testing.expect(std.mem.find(u8, url, "nonce") == null);
    try std.testing.expect(std.mem.find(u8, url, "device") == null);
}

test "Grok browser callback uses an ephemeral port" {
    var listener = try bindBrowserCallback();
    defer listener.deinit(io_mod.getIo());

    const port = listener.socket.address.getPort();
    try std.testing.expect(port != 8976 and port != 8977);
}

test "Grok browser callback classifier rejects mismatched state" {
    var context = BrowserCallbackParserContext{ .expected_state = "expected" };

    const stale_success = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/callback?code=stale&state=other",
    );
    switch (stale_success) {
        .failed => |err| try std.testing.expectEqual(error.GrokOAuthStateMismatch, err),
        else => return error.ExpectedFailedCallback,
    }

    const stale_denial = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/callback?error=access_denied&state=other",
    );
    switch (stale_denial) {
        .failed => |err| try std.testing.expectEqual(error.GrokOAuthStateMismatch, err),
        else => return error.ExpectedFailedCallback,
    }
}

test "Grok browser callback classifier reports a current denial" {
    var context = BrowserCallbackParserContext{ .expected_state = "expected" };
    const denied = classifyBrowserCallback(
        &context,
        std.testing.allocator,
        "/callback?error=access_denied&state=expected",
    );
    switch (denied) {
        .failed => |err| try std.testing.expectEqual(error.GrokAuthorizationFailed, err),
        else => return error.ExpectedFailedCallback,
    }
}

test "Grok browser callback requires the exact path and state" {
    var callback = try parseBrowserCallbackTarget(
        std.testing.allocator,
        "/callback?code=auth%20code&state=expected",
        "expected",
    );
    defer callback.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("auth code", callback.code);

    try std.testing.expectError(
        error.GrokOAuthStateMismatch,
        parseBrowserCallbackTarget(
            std.testing.allocator,
            "/callback?code=auth&state=other",
            "expected",
        ),
    );
    try std.testing.expectError(
        error.InvalidGrokOAuthCallback,
        parseBrowserCallbackTarget(
            std.testing.allocator,
            "/other?code=auth&state=expected",
            "expected",
        ),
    );
}

test "a Grok refresh's account lookup is never cut off by a cancel" {
    const alloc = std.testing.allocator;
    const State = struct {
        outlives_cancel: bool = false,

        fn execute(raw: ?*anyopaque, a: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.outlives_cancel = request.outlives_cancel;
            return .{ .disposition = .accepted, .body = try a.dupe(u8, "{\"sub\":\"acct\"}") };
        }
    };
    var state = State{};
    var token: RefreshTokenResponse = .{ .access_token = try alloc.dupe(u8, "new-access"), .refresh_token = null, .expires_in = 3600 };
    defer token.deinit(alloc);
    // The token request has already used up the saved refresh token, so a
    // cancel must not cut off the lookup that lets the new login be saved.
    var replacement = try refreshReplacement(alloc, .{ .context = &state, .execute_fn = State.execute }, &token, .{
        .access_token = @constCast("old-access"),
        .refresh_token = @constCast("refresh"),
        .expires_at_ms = 0,
        .account_id = @constCast("acct"),
    });
    defer replacement.deinit(alloc);
    try std.testing.expect(state.outlives_cancel);
}

test "Grok StdinManualCodeReader returns TerminalHungUp on a closed TestPty" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;

    const pty = try test_pty.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |f| f.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());
    master.?.close(io_mod.getIo());
    master = null;

    var reader: StdinManualCodeReader = .{};
    defer reader.deinit();
    try std.testing.expectError(error.TerminalHungUp, reader.pollFd(slave.handle));
}

test "a Grok refresh reply, code exchange, or revocation gives back no block that still holds a secret" {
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
        var token = try requestRefreshToken(alloc, .{ .context = &issuer, .execute_fn = Issuer.execute }, "grant_type=refresh_token");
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
            "http://127.0.0.1:1/oauth2/token",
            "SECRET_MARK_code",
            "SECRET_MARK_verifier",
            "http://127.0.0.1:1/callback",
            null,
            null,
        );
        set.deinit(alloc);
        try scan.expectWiped();
    }
    {
        var issuer: Issuer = .{ .reply = "{}" };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try revokeToken(scan.allocator(), .{ .context = &issuer, .execute_fn = Issuer.execute }, "SECRET_MARK_refresh");
        try scan.expectWiped();
    }
}

/// A HOME holding an expired Grok login, until `deinit`. `self` must stay in
/// place while it is installed.
const ExpiredGrokLogin = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    home: []u8,

    const account = "acct_grok_kept";
    const saved_access = "fxsentinel-l1g7-1-saved-access";
    const saved_refresh = "fxsentinel-l1g7-2-saved-refresh";

    fn install(self: *ExpiredGrokLogin, alloc: Allocator) !void {
        self.* = .{ .alloc = alloc, .tmp = std.testing.tmpDir(.{}), .env = .init(alloc), .home = &.{} };
        errdefer self.tmp.cleanup();
        errdefer self.env.deinit();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "");
        errdefer alloc.free(self.home);
        try self.env.put("HOME", self.home);
        try self.env.put("FX_DISABLE_KEYCHAIN", "1");
        io_mod.setEnvironMap(&self.env);
        errdefer io_mod.resetEnvironForTest();
        try grok_session.saveNewSession(alloc, .{
            .access_token = @constCast(saved_access),
            .refresh_token = @constCast(saved_refresh),
            .expires_at_ms = 0,
            .account_id = @constCast(account),
        });
    }

    /// The saved login, owned by the caller, or null when it was deleted.
    fn saved(self: *const ExpiredGrokLogin) !?grok_session.Session {
        return grok_session.load(self.alloc);
    }

    fn authPath(self: *const ExpiredGrokLogin) ![]u8 {
        return std.Io.Dir.path.join(self.alloc, &.{ self.home, ".fx", "grok-auth.json" });
    }

    fn deinit(self: *ExpiredGrokLogin) void {
        io_mod.resetEnvironForTest();
        self.env.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

/// xAI for one Grok refresh: the token endpoint answers `token_reply`, and the
/// user-info endpoint answers as `userinfo` says.
const FakeXai = struct {
    /// The token request's HTTP status, which sets its disposition as every
    /// transport does: `accepted` only for a 200.
    token_status: u16 = 200,
    token_reply: []const u8,
    userinfo: union(enum) {
        same_account,
        unavailable,
        timeout,
        /// Answers, after it made this auth file read-only, so the save fails.
        same_account_read_only: []const u8,
    } = .same_account,
    token_calls: usize = 0,
    userinfo_calls: usize = 0,

    const rotated_reply = "{\"access_token\":\"fxsentinel-l1g7-3-new-access\",\"refresh_token\":\"fxsentinel-l1g7-4-rotated-refresh\",\"expires_in\":3600}";
    const unrotated_reply = "{\"access_token\":\"fxsentinel-l1g7-3-new-access\",\"expires_in\":3600}";
    const rotated_refresh = "fxsentinel-l1g7-4-rotated-refresh";

    fn provider(self: *FakeXai) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *FakeXai = @ptrCast(@alignCast(raw.?));
        if (request.method == .post_form) {
            self.token_calls += 1;
            return .{
                .disposition = if (self.token_status == 200) .accepted else .rejected,
                .status = self.token_status,
                .body = try alloc.dupe(u8, self.token_reply),
            };
        }
        self.userinfo_calls += 1;
        const same_account = "{\"sub\":\"" ++ ExpiredGrokLogin.account ++ "\"}";
        switch (self.userinfo) {
            .same_account => {},
            .unavailable => return .{ .disposition = .rejected, .status = 503, .body = try alloc.dupe(u8, "service unavailable") },
            .timeout => return error.Timeout,
            .same_account_read_only => |auth_path| {
                var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), auth_path, .{});
                defer file.close(io_mod.getIo());
                try file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o400));
            },
        }
        return .{ .disposition = .accepted, .status = 200, .body = try alloc.dupe(u8, same_account) };
    }
};

/// Refreshes the expired login through `xai` and expects `want` back.
fn expectGrokRefreshError(xai: *FakeXai, want: anyerror) !void {
    if (loadAccess(std.testing.allocator, xai.provider(), .if_needed)) |maybe_access| {
        if (maybe_access) |access_value| {
            var access = access_value;
            access.deinit(std.testing.allocator);
        }
        return error.TestExpectedRefreshError;
    } else |err| try std.testing.expectEqual(want, err);
    try std.testing.expectEqual(@as(usize, 1), xai.token_calls);
}

test "a Grok refresh whose user info answers 503 after xAI rotated the token keeps the login and saves the rotated token" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var xai: FakeXai = .{ .token_reply = FakeXai.rotated_reply, .userinfo = .unavailable };

    try expectGrokRefreshError(&xai, error.GrokUserInfoRequestFailed);
    try std.testing.expectEqual(@as(usize, 1), xai.userinfo_calls);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(FakeXai.rotated_refresh, kept.refresh_token);
    // The new access token's account is unconfirmed, so the login keeps the old one.
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.account, kept.account_id);
}

test "a Grok refresh whose user info times out after xAI rotated the token keeps the login and saves the rotated token" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var xai: FakeXai = .{ .token_reply = FakeXai.rotated_reply, .userinfo = .timeout };

    try expectGrokRefreshError(&xai, error.Timeout);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(FakeXai.rotated_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
}

test "a Grok refresh whose user info answers 503 without a rotation keeps the login as saved" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var xai: FakeXai = .{ .token_reply = FakeXai.unrotated_reply, .userinfo = .unavailable };

    try expectGrokRefreshError(&xai, error.GrokUserInfoRequestFailed);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
}

test "a Grok refresh whose every save fails keeps the saved login as it was" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    const auth_path = try login.authPath();
    defer alloc.free(auth_path);
    var xai: FakeXai = .{ .token_reply = FakeXai.rotated_reply, .userinfo = .{ .same_account_read_only = auth_path } };

    try expectGrokRefreshError(&xai, error.CredentialRefreshPersistenceUncertain);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_refresh, kept.refresh_token);
}

test "a Grok refresh whose first save fails keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var xai: FakeXai = .{ .token_reply = FakeXai.rotated_reply };
    grok_session.Mutation.test_failing_saves = 1;
    defer grok_session.Mutation.test_failing_saves = 0;

    // The kept login can refresh again, so fx says the refresh failed for now.
    try expectGrokRefreshError(&xai, error.CredentialRefreshNotSaved);
    try std.testing.expectEqual(@as(usize, 0), grok_session.Mutation.test_failing_saves);
    var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
    defer kept.deinit(alloc);
    try std.testing.expectEqualStrings(FakeXai.rotated_refresh, kept.refresh_token);
    try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
}

test "a Grok refresh that rotates the token with an unusable lifetime keeps the login with the rotated token" {
    const alloc = std.testing.allocator;
    const rotated = "{\"access_token\":\"fxsentinel-l1g7-3-new-access\",\"refresh_token\":\"" ++ FakeXai.rotated_refresh ++ "\"";
    // No lifetime, zero, below zero, one whose milliseconds overflow, and one
    // that is no integer.
    const replies = [_][]const u8{
        rotated ++ "}",
        rotated ++ ",\"expires_in\":0}",
        rotated ++ ",\"expires_in\":-1}",
        rotated ++ ",\"expires_in\":9223372036854775807}",
        rotated ++ ",\"expires_in\":\"3600\"}",
    };
    for (replies) |reply| {
        var login: ExpiredGrokLogin = undefined;
        try login.install(alloc);
        defer login.deinit();
        var xai: FakeXai = .{ .token_reply = reply };

        try expectGrokRefreshError(&xai, error.InvalidGrokOAuthResponse);
        var kept = (try login.saved()) orelse return error.TestExpectedSavedLogin;
        defer kept.deinit(alloc);
        try std.testing.expectEqualStrings(FakeXai.rotated_refresh, kept.refresh_token);
        try std.testing.expectEqualStrings(ExpiredGrokLogin.saved_access, kept.access_token);
    }
}

test "a Grok refresh that xAI refuses with invalid_grant deletes the saved login" {
    const alloc = std.testing.allocator;
    var login: ExpiredGrokLogin = undefined;
    try login.install(alloc);
    defer login.deinit();
    var xai: FakeXai = .{ .token_status = 400, .token_reply = "{\"error\":\"invalid_grant\"}" };

    try expectGrokRefreshError(&xai, error.CredentialRefreshRejected);
    try std.testing.expectEqual(@as(usize, 0), xai.userinfo_calls);
    try std.testing.expect((try login.saved()) == null);
}

/// The token endpoint for a Grok browser sign-in test: it notes whether the
/// callback port still took connections while the code was exchanged.
const TestGrokIssuer = struct {
    callback_port: u16,
    exchanges: usize = 0,
    callback_port_open: bool = true,

    fn execute(raw: ?*anyopaque, a: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *TestGrokIssuer = @ptrCast(@alignCast(raw.?));
        self.exchanges += 1;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", self.callback_port);
        if (address.connect(io_mod.getIo(), .{ .mode = .stream })) |stream| {
            stream.close(io_mod.getIo());
            self.callback_port_open = true;
        } else |err| switch (err) {
            error.ConnectionRefused => self.callback_port_open = false,
            else => return err,
        }
        return .{
            .disposition = .accepted,
            .body = try a.dupe(u8, "{\"access_token\":\"new-access\",\"refresh_token\":\"new-refresh\",\"expires_in\":3600}"),
        };
    }
};

/// Polls a Grok sign-in until it gets its tokens or 5 s pass, and checks that
/// the code was exchanged once with the callback port closed.
fn expectGrokExchangeAfterListenerClosed(context: *BrowserLoginContext, port: u16) !void {
    const alloc = std.testing.allocator;
    var issuer: TestGrokIssuer = .{ .callback_port = port };
    var issuer_url_buffer = "http://127.0.0.1:1".*;
    var token_endpoint_buffer = "http://127.0.0.1:1/oauth2/token".*;
    const metadata: oauth.Metadata = .{
        .issuer = &issuer_url_buffer,
        .device_authorization_endpoint = &issuer_url_buffer,
        .token_endpoint = &token_endpoint_buffer,
    };
    var cancel_flag = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromSeconds(5) });
    var result: oauth.PollResult = .pending;
    while (result == .pending) {
        if (std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake).durationTo(deadline).raw.nanoseconds <= 0) {
            return error.TimedOutWaitingForBrowserCallback;
        }
        result = try pollBrowserToken(context, alloc, .{ .context = &issuer, .execute_fn = TestGrokIssuer.execute }, metadata, client_id, "", &cancel_flag, deadline);
    }
    switch (result) {
        .success => |token| {
            var owned = token;
            owned.deinit(alloc);
        },
        else => return error.ExpectedTokens,
    }
    try std.testing.expectEqual(@as(usize, 1), issuer.exchanges);
    try std.testing.expect(!issuer.callback_port_open);
}

fn testGrokLoginContext(alloc: Allocator, listener: std.Io.net.Server) !BrowserLoginContext {
    const redirect_uri = try alloc.dupe(u8, "http://127.0.0.1:1/callback");
    errdefer alloc.free(redirect_uri);
    const code_verifier = try alloc.dupe(u8, "test-verifier");
    errdefer alloc.free(code_verifier);
    const state = try alloc.dupe(u8, "test-state");
    return .{ .listener = listener, .redirect_uri = redirect_uri, .code_verifier = code_verifier, .state = state };
}

test "a Grok sign-in stops listening for the browser once it accepts the callback, before the code exchange" {
    const alloc = std.testing.allocator;
    var listener = try bindBrowserCallback();
    const port = listener.socket.address.getPort();
    var context = testGrokLoginContext(alloc, listener) catch |err| {
        listener.deinit(io_mod.getIo());
        return err;
    };
    defer context.deinit(alloc);

    // The browser's request waits in the listener's queue until the poll accepts it.
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
    var browser = try address.connect(io_mod.getIo(), .{ .mode = .stream });
    defer browser.close(io_mod.getIo());
    var write_buffer: [256]u8 = undefined;
    var writer = browser.writer(io_mod.getIo(), &write_buffer);
    try writer.interface.writeAll("GET /callback?code=test-code&state=test-state HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
    try writer.interface.flush();

    try expectGrokExchangeAfterListenerClosed(&context, port);
}

test "a Grok sign-in stops listening for the browser once it takes a pasted code, before the code exchange" {
    const alloc = std.testing.allocator;
    var listener = try bindBrowserCallback();
    const port = listener.socket.address.getPort();
    var context = testGrokLoginContext(alloc, listener) catch |err| {
        listener.deinit(io_mod.getIo());
        return err;
    };
    defer context.deinit(alloc);

    try context.submitManualCode(alloc, "pasted-code");
    try expectGrokExchangeAfterListenerClosed(&context, port);
}
