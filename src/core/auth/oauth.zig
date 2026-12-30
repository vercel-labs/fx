const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const browser_callback = @import("browser_callback.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const oauth_transport = @import("oauth_transport.zig");
const secret = @import("secret.zig");
const jwt_claims = @import("jwt_claims.zig");
const types = @import("../shared/types.zig");
const url_authority = @import("../shared/url_authority.zig");

const Allocator = std.mem.Allocator;

// Sign in with Vercel supports exactly openid, email, profile and offline_access,
// and silently filters anything else. fx only needs identity plus a refresh token,
// so it asks for those two and nothing more. An earlier `use:ai-gateway` entry was
// never a real scope: it was dropped on every grant and bought nothing.
pub const default_scope = "openid offline_access";

/// Returns the first requested scope the issuer did not grant. A silently reduced
/// grant is otherwise invisible until some later request fails with a 401.
pub fn missingGrantedScope(requested: []const u8, granted: []const u8) ?[]const u8 {
    var wanted = std.mem.tokenizeScalar(u8, requested, ' ');
    while (wanted.next()) |scope| {
        var have = std.mem.tokenizeScalar(u8, granted, ' ');
        const found = while (have.next()) |candidate| {
            if (std.mem.eql(u8, candidate, scope)) break true;
        } else false;
        if (!found) return scope;
    }
    return null;
}
pub const OAuthError = error{
    InvalidIssuer,
    InvalidOAuthEndpoint,
    InvalidOAuthResponse,
    AuthorizationPending,
    SlowDown,
    AccessDenied,
    ExpiredToken,
    InvalidClient,
    InvalidGrant,
    OAuthRequestFailed,
};

pub const Metadata = struct {
    issuer: []u8,
    device_authorization_endpoint: []u8,
    token_endpoint: []u8,
    revocation_endpoint: ?[]u8 = null,
    /// Where an access token names its account (`accountOfAccessToken`).
    userinfo_endpoint: ?[]u8 = null,

    pub fn deinit(self: *Metadata, alloc: Allocator) void {
        alloc.free(self.issuer);
        alloc.free(self.device_authorization_endpoint);
        alloc.free(self.token_endpoint);
        if (self.revocation_endpoint) |value| alloc.free(value);
        if (self.userinfo_endpoint) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const DeviceAuthorization = struct {
    device_code: []u8,
    user_code: []u8,
    verification_uri: []u8,
    verification_uri_complete: ?[]u8 = null,
    expires_in: i64,
    interval: i64,

    pub fn deinit(self: *DeviceAuthorization, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.device_code);
        alloc.free(self.user_code);
        alloc.free(self.verification_uri);
        if (self.verification_uri_complete) |value| alloc.free(value);
        self.* = undefined;
    }
};

pub const TokenSet = struct {
    access_token: []u8,
    refresh_token: ?[]u8 = null,
    expires_in: i64,
    scope: []u8,
    token_type: []u8,
    /// The Vercel account the response's `id_token` names, if any.
    account_id: ?[]u8 = null,

    pub fn deinit(self: *TokenSet, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |value| secret.zeroAndFree(alloc, value);
        if (self.account_id) |value| alloc.free(value);
        if (self.scope.len > 0) alloc.free(self.scope);
        if (self.token_type.len > 0) alloc.free(self.token_type);
        self.* = undefined;
    }
};

/// A token endpoint's answer to a refresh. Unlike `TokenSet`, its lifetime is
/// as the reply gave it, unchecked, or null when the reply gave none that is
/// an integer. The caller checks it with `expiryTimestampMs` after it holds
/// the rotated refresh token, so a reply that rotated the token reaches the
/// caller's plan whatever lifetime it gave (`plan.afterFailedRefresh`).
const RefreshedTokenSet = struct {
    access_token: []u8,
    refresh_token: ?[]u8 = null,
    expires_in: ?i64,
    scope: []u8,
    token_type: []u8,
    /// The Vercel account the response's `id_token` names, if any.
    account_id: ?[]u8 = null,

    pub fn deinit(self: *RefreshedTokenSet, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |value| secret.zeroAndFree(alloc, value);
        if (self.account_id) |value| alloc.free(value);
        if (self.scope.len > 0) alloc.free(self.scope);
        if (self.token_type.len > 0) alloc.free(self.token_type);
        self.* = undefined;
    }
};

pub const BrowserTokenSet = struct {
    access_token: []u8,
    refresh_token: []u8,
    expires_in: i64,

    pub fn deinit(self: *BrowserTokenSet, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        secret.zeroAndFree(alloc, self.refresh_token);
        self.* = undefined;
    }
};

pub const PollResult = union(enum) {
    pending,
    slow_down,
    success: TokenSet,
};

pub fn takeBrowserPollResult(
    alloc: Allocator,
    token: *BrowserTokenSet,
) !PollResult {
    const scope = try alloc.dupe(u8, "");
    errdefer if (scope.len > 0) alloc.free(scope);
    const token_type = try alloc.dupe(u8, "Bearer");
    errdefer alloc.free(token_type);
    const access_token = token.access_token;
    token.access_token = &.{};
    const refresh_token = token.refresh_token;
    token.refresh_token = &.{};
    return .{ .success = .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = token.expires_in,
        .scope = scope,
        .token_type = token_type,
    } };
}

const TokenTypeHint = enum {
    access_token,
    refresh_token,
};

/// Whether a refresh forced by a 401 for `rejected_token` rotates a saved
/// login that holds `saved_access_token`, and is `saved_expired` when past
/// its refresh deadline: only while it still holds the rejected token or is
/// past that deadline. Otherwise another fx already replaced it, and rotating
/// again would make the token every other fx holds fail too
/// (`tests/tla/auth/SharedLoginRefresh.tla` NoRedundantRotation).
pub fn rejectedLoginRotates(saved_access_token: []const u8, rejected_token: []const u8, saved_expired: bool) bool {
    return saved_expired or std.mem.eql(u8, saved_access_token, rejected_token);
}

/// When a token that lives `expires_in_seconds` from `now_ms` expires, or
/// `InvalidOAuthResponse` for no lifetime, one of zero or less, or one that
/// overflows an i64 in milliseconds from now.
pub fn expiryTimestampMs(now_ms: i64, expires_in_seconds: ?i64) OAuthError!i64 {
    const seconds = expires_in_seconds orelse return OAuthError.InvalidOAuthResponse;
    if (seconds <= 0) return OAuthError.InvalidOAuthResponse;
    const duration_ms = std.math.mul(i64, seconds, std.time.ms_per_s) catch
        return OAuthError.InvalidOAuthResponse;
    return std.math.add(i64, now_ms, duration_ms) catch OAuthError.InvalidOAuthResponse;
}

pub fn randomUrlSafeSecret(alloc: Allocator) ![]u8 {
    var entropy: [32]u8 = undefined;
    try io_mod.getIo().randomSecure(&entropy);
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(entropy.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, &entropy);
    return encoded;
}

pub fn pkceChallengeAlloc(alloc: Allocator, verifier: []const u8) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(digest.len);
    const encoded = try alloc.alloc(u8, encoded_len);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(encoded, &digest);
    return encoded;
}

pub fn isLoopbackHttpUrl(url: []const u8) bool {
    // std.http writes the path into the request line as it is, so a CR or LF there would start a header.
    if (url_authority.hasSpaceOrControl(url)) return false;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return false;
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") or
        uri.user != null or
        uri.password != null or
        uri.port == null)
    {
        return false;
    }
    const host_component = uri.host orelse return false;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = host_component.toRaw(&host_buf) catch return false;
    return std.mem.eql(u8, host_name, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host_name, "localhost") or
        std.mem.eql(u8, host_name, "[::1]");
}

pub fn configuredEndpoint(
    alloc: Allocator,
    env_name: []const u8,
    default_url: []const u8,
) ![]u8 {
    const configured = io_mod.getenv(env_name);
    const candidate = configured orelse default_url;
    if (configured != null and !isLoopbackHttpUrl(candidate)) {
        return error.InvalidE2EOAuthEndpoint;
    }
    return alloc.dupe(u8, candidate);
}

/// Validates an OAuth discovery endpoint or device verification URL using the
/// shared opener rule. Loopback `http://` is allowed only when the issuer is
/// itself a loopback `http://` URL; cross-host `https://` endpoints stay
/// allowed because the default issuer (`https://vercel.com`) serves endpoints
/// on `https://api.vercel.com`.
fn isAllowedOAuthUrl(url: []const u8, allow_loopback_http: bool) bool {
    return url_authority.isAllowedOpenUrl(url) and
        (allow_loopback_http or std.mem.startsWith(u8, url, "https://"));
}

pub fn discover(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
) !Metadata {
    if (!url_authority.isAllowedOpenUrl(issuer_url) or std.mem.findAny(u8, issuer_url, "?#") != null) {
        return OAuthError.InvalidIssuer;
    }
    const url = try alloc.print("{s}/.well-known/openid-configuration", .{issuer_url});
    defer alloc.free(url);
    const bytes = try fetchMetadata(alloc, transport, url);
    defer alloc.free(bytes);
    var metadata = try parseMetadata(alloc, bytes);
    errdefer metadata.deinit(alloc);
    if (!std.mem.eql(u8, metadata.issuer, issuer_url)) return OAuthError.InvalidIssuer;
    return metadata;
}

pub fn requestDeviceAuthorization(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: Metadata,
    client_id: []const u8,
) !DeviceAuthorization {
    var form: FormBody = .{};
    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinit_writer_allocating(&writer);
    try form.append(&writer.writer, "client_id", client_id);
    try form.append(&writer.writer, "scope", default_scope);
    const bytes = try fetchJson(
        alloc,
        transport,
        .post_form,
        metadata.device_authorization_endpoint,
        writer.written(),
        .{},
    );
    defer secret.zeroAndFree(alloc, bytes);
    const allow_loopback = std.mem.startsWith(u8, metadata.issuer, "http://") and
        url_authority.isAllowedOpenUrl(metadata.issuer);
    return parseDeviceAuthorizationForIssuer(alloc, bytes, allow_loopback);
}

pub fn pollDeviceTokenBounded(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: Metadata,
    client_id: []const u8,
    device_code: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !PollResult {
    var form: FormBody = .{};
    var wiping: secret.Wiping = .init(alloc);
    var writer: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer mem_utils.deinit_writer_allocating(&writer);
    try form.append(&writer.writer, "client_id", client_id);
    try form.append(&writer.writer, "grant_type", "urn:ietf:params:oauth:grant-type:device_code");
    try form.append(&writer.writer, "device_code", device_code);

    const bytes = fetchJson(
        alloc,
        transport,
        .post_form,
        metadata.token_endpoint,
        writer.written(),
        .{
            .cancel_flag = cancel_flag,
            .deadline = deadline,
        },
    ) catch |err| {
        if (err == OAuthError.AuthorizationPending) return .pending;
        if (err == OAuthError.SlowDown) return .slow_down;
        return err;
    };
    defer secret.zeroAndFree(alloc, bytes);
    return .{ .success = try parseTokenSet(alloc, bytes) };
}

pub fn refreshToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: Metadata,
    client_id: []const u8,
    refresh_token: []const u8,
) !RefreshedTokenSet {
    var form: FormBody = .{};
    var wiping: secret.Wiping = .init(alloc);
    var writer: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer mem_utils.deinit_writer_allocating(&writer);
    try form.append(&writer.writer, "client_id", client_id);
    try form.append(&writer.writer, "grant_type", "refresh_token");
    try form.append(&writer.writer, "refresh_token", refresh_token);
    var response = try transport.execute(alloc, .{
        .method = .post_form,
        .url = metadata.token_endpoint,
        .payload = writer.written(),
        .outlives_cancel = true,
    });
    defer response.deinit(alloc);
    if (response.disposition == .accepted) return parseRefreshedTokenSet(alloc, response.body);
    // Only an HTTP 400 response with parsed top-level JSON error
    // `invalid_grant` retires a saved login; other statuses and bodies keep it.
    if (response.status == 400 and try oauth_transport.hasOAuthErrorCode(alloc, response.body, false, &.{"invalid_grant"})) {
        return OAuthError.InvalidGrant;
    }
    return OAuthError.OAuthRequestFailed;
}

/// The Vercel account `access_token` belongs to: the `sub` the issuer's
/// userinfo endpoint names for it. It spends no refresh token, so another fx
/// holding the same login is not disturbed. Null when the issuer advertises
/// no userinfo endpoint or names no account fx can use. The issuer refusing
/// the token, a 401 or a 403, is `error.OAuthRequestFailed`; any other answer,
/// such as a 429, a 5xx, or a redirect, is `error.UserInfoUnavailable`, which
/// says nothing about the token.
pub fn accountOfAccessToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: Metadata,
    access_token: []const u8,
) !?[]u8 {
    const endpoint = metadata.userinfo_endpoint orelse return null;
    const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, authorization);
    var response = try transport.execute(alloc, .{
        .method = .get,
        .url = endpoint,
        .authorization = authorization,
    });
    defer response.deinit(alloc);
    if (!response.redirected() and (response.status == 401 or response.status == 403)) return OAuthError.OAuthRequestFailed;
    if (response.redirected() or response.disposition != .accepted) return error.UserInfoUnavailable;
    var wiping: secret.Wiping = .init(alloc);
    const parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), response.body, .{}) catch return null;
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return null;
    const sub = parsed.value.object.get("sub") orelse return null;
    if (sub != .string or !types.validGatewayTeam(sub.string)) return null;
    return try alloc.dupe(u8, sub.string);
}

/// Runs once just before a logout asks the issuer to revoke its login, so the
/// command can say what it waits for. A logout with nothing to revoke never
/// runs it.
pub const BeforeRevocation = struct {
    context: *const anyopaque,
    run: *const fn (context: *const anyopaque) void,
};

pub fn revokeToken(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    endpoint: []const u8,
    client_id: []const u8,
    token: []const u8,
    token_type_hint: ?TokenTypeHint,
) !void {
    var wiping: secret.Wiping = .init(alloc);
    var writer: std.Io.Writer.Allocating = .init(wiping.allocator());
    defer mem_utils.deinit_writer_allocating(&writer);
    try writeRevocationForm(&writer.writer, client_id, token, token_type_hint);
    var response = try transport.execute(alloc, .{
        .method = .post_form,
        .url = endpoint,
        .payload = writer.written(),
    });
    defer response.deinit(alloc);
    // RFC 7009 section 2.2 specifies 200; some issuers return another 2xx
    // such as 204, so treat any 2xx response as revoked.
    const ok = response.isSuccess();
    debug_trace.eventf(
        "auth",
        "oauth_revoke_result",
        .{},
        "v=1 status={d} ok={}",
        .{ response.status, ok },
    );
    if (!ok) return OAuthError.OAuthRequestFailed;
}

fn writeRevocationForm(
    writer: *std.Io.Writer,
    client_id: []const u8,
    token: []const u8,
    token_type_hint: ?TokenTypeHint,
) !void {
    var form: FormBody = .{};
    try form.append(writer, "client_id", client_id);
    try form.append(writer, "token", token);
    if (token_type_hint) |hint| try form.append(writer, "token_type_hint", @tagName(hint));
}

pub fn parseMetadata(alloc: Allocator, bytes: []const u8) !Metadata {
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return OAuthError.InvalidOAuthResponse;
    const object = parsed.value.object;
    const issuer_value = try dupeRequiredString(alloc, object, "issuer");
    errdefer alloc.free(issuer_value);
    const device_authorization_endpoint = try dupeRequiredString(alloc, object, "device_authorization_endpoint");
    errdefer alloc.free(device_authorization_endpoint);
    const token_endpoint = try dupeRequiredString(alloc, object, "token_endpoint");
    errdefer alloc.free(token_endpoint);
    const revocation_endpoint = try dupeOptionalString(alloc, object, "revocation_endpoint");
    errdefer if (revocation_endpoint) |value| alloc.free(value);
    const userinfo_endpoint = try dupeOptionalString(alloc, object, "userinfo_endpoint");
    errdefer if (userinfo_endpoint) |value| alloc.free(value);
    if (!url_authority.isAllowedOpenUrl(issuer_value)) return OAuthError.InvalidOAuthResponse;
    const allow_loopback = std.mem.startsWith(u8, issuer_value, "http://");
    if (!isAllowedOAuthUrl(device_authorization_endpoint, allow_loopback)) return OAuthError.InvalidOAuthResponse;
    if (!isAllowedOAuthUrl(token_endpoint, allow_loopback)) return OAuthError.InvalidOAuthResponse;
    if (revocation_endpoint) |endpoint| if (!isAllowedOAuthUrl(endpoint, allow_loopback)) return OAuthError.InvalidOAuthEndpoint;
    if (userinfo_endpoint) |endpoint| if (!isAllowedOAuthUrl(endpoint, allow_loopback)) return OAuthError.InvalidOAuthResponse;
    return .{
        .issuer = issuer_value,
        .device_authorization_endpoint = device_authorization_endpoint,
        .token_endpoint = token_endpoint,
        .revocation_endpoint = revocation_endpoint,
        .userinfo_endpoint = userinfo_endpoint,
    };
}

pub fn parseDeviceAuthorizationForIssuer(alloc: Allocator, bytes: []const u8, allow_loopback_http: bool) !DeviceAuthorization {
    var wiping: secret.Wiping = .init(alloc);
    const parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return OAuthError.InvalidOAuthResponse;
    const object = parsed.value.object;
    const expires_in = try requiredInteger(object, "expires_in");
    const interval = requiredInteger(object, "interval") catch 5;
    const device_code = try dupeRequiredString(alloc, object, "device_code");
    errdefer secret.zeroAndFree(alloc, device_code);
    const user_code = try dupeRequiredString(alloc, object, "user_code");
    errdefer alloc.free(user_code);
    for (user_code) |byte| if (byte < 0x20 or byte == 0x7f) return OAuthError.InvalidOAuthResponse;
    const verification_uri = try dupeRequiredString(alloc, object, "verification_uri");
    errdefer alloc.free(verification_uri);
    if (!isAllowedOAuthUrl(verification_uri, allow_loopback_http)) return OAuthError.InvalidOAuthResponse;
    const verification_uri_complete = try dupeOptionalString(alloc, object, "verification_uri_complete");
    errdefer if (verification_uri_complete) |value| alloc.free(value);
    if (verification_uri_complete) |complete| if (!isAllowedOAuthUrl(complete, allow_loopback_http)) return OAuthError.InvalidOAuthResponse;
    return .{
        .device_code = device_code,
        .user_code = user_code,
        .verification_uri = verification_uri,
        .verification_uri_complete = verification_uri_complete,
        .expires_in = expires_in,
        .interval = interval,
    };
}

fn parseTokenSet(alloc: Allocator, bytes: []const u8) !TokenSet {
    var reply = try parseRefreshedTokenSet(alloc, bytes);
    const expires_in = reply.expires_in orelse {
        reply.deinit(alloc);
        return OAuthError.InvalidOAuthResponse;
    };
    return .{
        .access_token = reply.access_token,
        .refresh_token = reply.refresh_token,
        .expires_in = expires_in,
        .scope = reply.scope,
        .token_type = reply.token_type,
        .account_id = reply.account_id,
    };
}

fn parseRefreshedTokenSet(alloc: Allocator, bytes: []const u8) !RefreshedTokenSet {
    var wiping: secret.Wiping = .init(alloc);
    const parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return OAuthError.InvalidOAuthResponse;
    const object = parsed.value.object;
    const token_type = try dupeRequiredString(alloc, object, "token_type");
    errdefer alloc.free(token_type);
    if (!std.ascii.eqlIgnoreCase(token_type, "Bearer")) return OAuthError.InvalidOAuthResponse;
    const maybe_scope = try dupeOptionalString(alloc, object, "scope");
    const scope = maybe_scope orelse try alloc.dupe(u8, "");
    errdefer alloc.free(scope);
    const access_token = try dupeRequiredBearerToken(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try dupeOptionalString(alloc, object, "refresh_token");
    errdefer if (refresh_token) |value| secret.zeroAndFree(alloc, value);
    const expires_in: ?i64 = if (object.get("expires_in")) |value| switch (value) {
        .integer => |seconds| seconds,
        else => null,
    } else null;
    const account_id = try accountOf(alloc, object);
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
        .scope = scope,
        .token_type = token_type,
        .account_id = account_id,
    };
}

/// The Vercel account a token response names: the `sub` claim of its
/// `id_token`, or null when it has none that fx can use as a store name. The
/// response came straight from the token endpoint over TLS, so fx files the
/// login under it without checking the signature (OpenID Connect Core
/// 3.1.3.7). It never fails a sign-in: a login with no account is kept by
/// its team alone.
fn accountOf(alloc: Allocator, object: std.json.ObjectMap) Allocator.Error!?[]u8 {
    const value = object.get("id_token") orelse return null;
    if (value != .string) return null;
    var wiping: secret.Wiping = .init(alloc);
    const claims = jwt_claims.parse(&wiping, value.string) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJwt => return null,
    };
    defer mem_utils.deinitParsed(claims);
    const sub = claims.value.object.get("sub") orelse return null;
    if (sub != .string or !types.validGatewayTeam(sub.string)) return null;
    return try alloc.dupe(u8, sub.string);
}

pub fn parseBrowserTokenSet(
    alloc: Allocator,
    bytes: []const u8,
) !BrowserTokenSet {
    var wiping: secret.Wiping = .init(alloc);
    const parsed = try std.json.parseFromSlice(std.json.Value, wiping.allocator(), bytes, .{});
    defer mem_utils.deinitParsed(parsed);
    if (parsed.value != .object) return OAuthError.InvalidOAuthResponse;
    const object = parsed.value.object;
    const access_token = try dupeRequiredBearerToken(alloc, object, "access_token");
    errdefer secret.zeroAndFree(alloc, access_token);
    const refresh_token = try dupeRequiredString(alloc, object, "refresh_token");
    errdefer secret.zeroAndFree(alloc, refresh_token);
    const expires_in = try requiredPositiveInteger(object, "expires_in");
    return .{
        .access_token = access_token,
        .refresh_token = refresh_token,
        .expires_in = expires_in,
    };
}

fn fetchJson(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    method: oauth_transport.Method,
    url: []const u8,
    payload: ?[]const u8,
    bounds: struct {
        cancel_flag: ?*std.atomic.Value(bool) = null,
        deadline: ?std.Io.Clock.Timestamp = null,
    },
) ![]u8 {
    var response = try transport.execute(alloc, .{
        .method = method,
        .payload = payload,
        .url = url,
        .cancel_flag = bounds.cancel_flag,
        .deadline = bounds.deadline,
    });
    defer response.deinit(alloc);

    // A redirect's body, such as `authorization_pending`, must not keep a
    // device code poll going (RULES.md S3).
    if (response.redirected()) return OAuthError.OAuthRequestFailed;
    if (response.disposition == .accepted) return response.takeBody();
    if (response.status == 400) try mapOAuthHttpError(alloc, response.body);
    return OAuthError.OAuthRequestFailed;
}

/// Fetches the discovery document at `url`; the caller owns the bytes.
/// Discovery answers only with metadata, never with an OAuth error, so any
/// answer but a 200 is a failed request whatever its body says. A 429 or a
/// 5xx proxy page that quotes `invalid_grant` must not refuse a login.
fn fetchMetadata(alloc: Allocator, transport: oauth_transport.Provider, url: []const u8) ![]u8 {
    var response = try transport.execute(alloc, .{ .method = .get, .url = url });
    defer response.deinit(alloc);
    if (response.redirected() or response.disposition != .accepted) return OAuthError.OAuthRequestFailed;
    return response.takeBody();
}

fn mapOAuthHttpError(alloc: Allocator, body: []const u8) !void {
    // A refused reply can quote the device code or token it refused, so
    // every block the parse gives back is wiped (RULES S3).
    const code = (try oauth_transport.parseOAuthErrorCode(alloc, body, false)) orelse return OAuthError.OAuthRequestFailed;
    defer secret.zeroAndFree(alloc, code);
    if (std.mem.eql(u8, code, "authorization_pending")) return OAuthError.AuthorizationPending;
    if (std.mem.eql(u8, code, "slow_down")) return OAuthError.SlowDown;
    if (std.mem.eql(u8, code, "access_denied")) return OAuthError.AccessDenied;
    if (std.mem.eql(u8, code, "expired_token")) return OAuthError.ExpiredToken;
    if (std.mem.eql(u8, code, "invalid_client")) return OAuthError.InvalidClient;
    if (std.mem.eql(u8, code, "invalid_grant")) return OAuthError.InvalidGrant;
    return OAuthError.OAuthRequestFailed;
}

pub const FormBody = struct {
    first: bool = true,

    pub fn append(self: *FormBody, writer: *std.Io.Writer, key: []const u8, value: []const u8) !void {
        if (!self.first) try writer.writeByte('&');
        self.first = false;
        try percentEncode(writer, key);
        try writer.writeByte('=');
        try percentEncode(writer, value);
    }
};

fn percentEncode(writer: *std.Io.Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        const safe = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~';
        if (safe) {
            try writer.writeByte(byte);
        } else {
            try writer.writeByte('%');
            try writer.writeByte(hex[byte >> 4]);
            try writer.writeByte(hex[byte & 0x0f]);
        }
    }
}

const QueryError = std.mem.Allocator.Error || error{
    MissingQueryParameter,
    InvalidPercentEncoding,
    EmptyQueryValue,
};

/// Returns an owned decoded value for the first matching form/query key.
pub fn queryValueAlloc(
    alloc: Allocator,
    query: []const u8,
    key: []const u8,
) QueryError![]u8 {
    var pairs = std.mem.splitScalar(u8, query, '&');
    while (pairs.next()) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..equals], key)) continue;
        return percentDecodeAlloc(alloc, pair[equals + 1 ..]);
    }
    return error.MissingQueryParameter;
}

/// Returns an owned non-empty decoded value for the first matching key.
pub fn queryValueNonEmptyAlloc(
    alloc: Allocator,
    query: []const u8,
    key: []const u8,
) QueryError![]u8 {
    const value = try queryValueAlloc(alloc, query, key);
    errdefer alloc.free(value);
    if (value.len == 0) return error.EmptyQueryValue;
    return value;
}

fn percentDecodeAlloc(alloc: Allocator, value: []const u8) QueryError![]u8 {
    return percentDecodeAllocDetailed(alloc, value) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPercentEncoding,
    };
}

const PercentDecodeDetailedError = std.mem.Allocator.Error || error{
    TruncatedPercentEncoding,
    InvalidPercentDigit,
};

/// The value can be an authorization code, so the buffer it is decoded into is
/// wiped when it is refused or shrunk. The result comes straight from `alloc`.
fn percentDecodeAllocDetailed(alloc: Allocator, value: []const u8) PercentDecodeDetailedError![]u8 {
    var wiping: secret.Wiping = .init(alloc);
    const wiping_alloc = wiping.allocator();
    var out = try wiping_alloc.alloc(u8, value.len);
    errdefer wiping_alloc.free(out);
    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < value.len) {
        if (value[read_index] == '%') {
            if (read_index + 2 >= value.len) return error.TruncatedPercentEncoding;
            const high = std.fmt.charToDigit(value[read_index + 1], 16) catch
                return error.InvalidPercentDigit;
            const low = std.fmt.charToDigit(value[read_index + 2], 16) catch
                return error.InvalidPercentDigit;
            out[write_index] = @intCast(high * 16 + low);
            read_index += 3;
        } else {
            out[write_index] = if (value[read_index] == '+') ' ' else value[read_index];
            read_index += 1;
        }
        write_index += 1;
    }
    return wiping_alloc.realloc(out, write_index);
}

pub const FormCallback = struct {
    code: ?[]u8,
    denied: bool,

    pub fn deinit(self: *FormCallback, alloc: Allocator) void {
        if (self.code) |value| secret.zeroAndFree(alloc, value);
        self.* = undefined;
    }
};

pub const FormCallbackContext = struct {
    expected_state: []const u8,
    invalid_error: anyerror,
    max_value_bytes: usize,
    code_max_bytes: usize = 2048,
    consumed: bool = false,
};

pub fn parseFormCallback(
    raw: ?*anyopaque,
    alloc: Allocator,
    body: []const u8,
) browser_callback.ParseResult(FormCallback) {
    const context: *FormCallbackContext = @ptrCast(@alignCast(raw.?));
    if (context.consumed) return .unrelated;
    const callback = parseFormCallbackBody(alloc, body, context) catch |err| {
        if (err == error.OAuthFormStateMismatch) return .unrelated;
        return .{ .failed = err };
    };
    context.consumed = true;
    return .{ .accepted = callback };
}

fn decodeFormCallbackComponent(
    alloc: Allocator,
    value: []const u8,
    context: *const FormCallbackContext,
) ![]u8 {
    const decoded = percentDecodeAllocDetailed(alloc, value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TruncatedPercentEncoding => return context.invalid_error,
        error.InvalidPercentDigit => return error.InvalidCharacter,
    };
    errdefer secret.zeroAndFree(alloc, decoded);
    for (decoded) |byte| if (byte < 0x21 or byte > 0x7e) return context.invalid_error;
    return decoded;
}

fn parseFormCallbackBody(
    alloc: Allocator,
    body: []const u8,
    context: *const FormCallbackContext,
) !FormCallback {
    var values: [3]?[]u8 = @splat(null);
    defer for (values) |value| if (value) |bytes| secret.zeroAndFree(alloc, bytes);
    var fields = std.mem.splitScalar(u8, body, '&');
    while (fields.next()) |field| {
        const equals = std.mem.findScalar(u8, field, '=') orelse return context.invalid_error;
        const name = try decodeFormCallbackComponent(alloc, field[0..equals], context);
        defer alloc.free(name);
        const index: usize = if (std.mem.eql(u8, name, "state"))
            0
        else if (std.mem.eql(u8, name, "code"))
            1
        else if (std.mem.eql(u8, name, "error"))
            2
        else
            return context.invalid_error;
        if (values[index] != null) return context.invalid_error;
        const value = try decodeFormCallbackComponent(alloc, field[equals + 1 ..], context);
        values[index] = value;
        if (value.len == 0 or value.len > context.max_value_bytes) return context.invalid_error;
        if (index == 1 and value.len > context.code_max_bytes) return context.invalid_error;
    }
    if (!std.mem.eql(u8, values[0] orelse return error.OAuthFormStateMismatch, context.expected_state)) {
        return error.OAuthFormStateMismatch;
    }
    if ((values[1] == null) == (values[2] == null)) return context.invalid_error;
    const result: FormCallback = .{
        .code = values[1],
        .denied = values[2] != null,
    };
    values[1] = null;
    return result;
}

/// Reports whether `token` is a non-empty visible-ASCII Bearer token
/// (`0x21..0x7E`, rejecting empty, whitespace, CR/LF, NUL, DEL, and non-ASCII).
/// This is a superset of RFC 6750 section 2.1 `b64token` and prevents HTTP
/// header injection and blank/padded `Authorization: Bearer` headers.
pub fn isValidBearerToken(token: []const u8) bool {
    if (token.len == 0) return false;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

fn dupeRequiredBearerToken(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return OAuthError.InvalidOAuthResponse;
    if (value != .string or !isValidBearerToken(value.string)) return OAuthError.InvalidOAuthResponse;
    return alloc.dupe(u8, value.string);
}

fn dupeRequiredString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    const value = object.get(key) orelse return OAuthError.InvalidOAuthResponse;
    if (value != .string or value.string.len == 0) return OAuthError.InvalidOAuthResponse;
    return alloc.dupe(u8, value.string);
}

fn dupeOptionalString(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) !?[]u8 {
    const value = object.get(key) orelse return null;
    if (value == .null) return null;
    if (value != .string or value.string.len == 0) return OAuthError.InvalidOAuthResponse;
    return try alloc.dupe(u8, value.string);
}

fn requiredInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return OAuthError.InvalidOAuthResponse;
    if (value != .integer) return OAuthError.InvalidOAuthResponse;
    return value.integer;
}

fn requiredPositiveInteger(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = try requiredInteger(object, key);
    if (value <= 0) return OAuthError.InvalidOAuthResponse;
    return value;
}

test "a loopback endpoint override refuses a bracketed host with text after it, and keeps a loopback one" {
    // `std.Uri.parse` reads the first as host `[::1]` and port 43123, dropping `evil.test`.
    for ([_][]const u8{ "http://[::1]evil.test:43123/token", "http://[::1]x:43123/token", "http://[::1]:43123]x/token", "http://[]:43123/token" }) |url| {
        std.testing.expect(!isLoopbackHttpUrl(url)) catch |err| {
            std.debug.print("url {s}\n", .{url});
            return err;
        };
    }
    for ([_][]const u8{ "http://[::1]:43123/token", "http://127.0.0.1:43123/token", "http://localhost:43123/token" }) |url| {
        try std.testing.expect(isLoopbackHttpUrl(url));
    }
}

test "a loopback endpoint override refuses a space or a control byte, which std.http would write into the request line" {
    for ([_][]const u8{
        "http://127.0.0.1:43123/token\r\nX-Injected: 1",
        "http://127.0.0.1:43123/to\nken",
        "http://127.0.0.1:43123/to ken",
        "http://localhost:43123/to\tken",
        "http://[::1]:43123/to\x7fken",
    }) |url| {
        std.testing.expect(!isLoopbackHttpUrl(url)) catch |err| {
            std.debug.print("url {f}\n", .{std.zig.fmtString(url)});
            return err;
        };
    }
    try std.testing.expect(isLoopbackHttpUrl("http://127.0.0.1:43123/to%20ken"));
}

test "OAuth form codec preserves encoding and first-value query semantics" {
    const alloc = std.testing.allocator;
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    var form: FormBody = .{};
    try form.append(&encoded.writer, "first key", "one+two");
    try form.append(&encoded.writer, "empty", "");
    try std.testing.expectEqualStrings(
        "first%20key=one%2Btwo&empty=",
        encoded.written(),
    );

    const first = try queryValueNonEmptyAlloc(
        alloc,
        "ignored&value=first+result&value=second",
        "value",
    );
    defer alloc.free(first);
    try std.testing.expectEqualStrings("first result", first);

    const empty = try queryValueAlloc(alloc, "value=", "value");
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectError(
        error.EmptyQueryValue,
        queryValueNonEmptyAlloc(alloc, "value=", "value"),
    );
    try std.testing.expectError(
        error.MissingQueryParameter,
        queryValueAlloc(alloc, "other=value", "value"),
    );
    try std.testing.expectError(
        error.InvalidPercentEncoding,
        queryValueAlloc(alloc, "value=%zz", "value"),
    );
}

test "revocation form sends the token type hint when one is given" {
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    try writeRevocationForm(&writer.writer, "client-id", "a+b/c=", .refresh_token);
    try std.testing.expectEqualStrings(
        "client_id=client-id&token=a%2Bb%2Fc%3D&token_type_hint=refresh_token",
        writer.written(),
    );
}

test "revocation form omits the token type hint when none is given" {
    var writer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer writer.deinit();
    try writeRevocationForm(&writer.writer, "client-id", "a+b/c=", null);
    try std.testing.expectEqualStrings(
        "client_id=client-id&token=a%2Bb%2Fc%3D",
        writer.written(),
    );
}

fn checkQueryValueAllocationFailures(alloc: Allocator) !void {
    const value = try queryValueNonEmptyAlloc(
        alloc,
        "value=encoded%20result",
        "value",
    );
    defer alloc.free(value);
    try std.testing.expectEqualStrings("encoded result", value);
}

test "OAuth query decoding cleans up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkQueryValueAllocationFailures,
        .{},
    );
}

fn checkBrowserTokenAllocationFailures(alloc: Allocator) !void {
    var token = try parseBrowserTokenSet(
        alloc,
        "{\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_in\":3600}",
    );
    defer token.deinit(alloc);
    var result = try takeBrowserPollResult(alloc, &token);
    defer switch (result) {
        .success => |*value| value.deinit(alloc),
        .pending, .slow_down => {},
    };
    try std.testing.expectEqualStrings("access", result.success.access_token);
    try std.testing.expectEqualStrings("refresh", result.success.refresh_token.?);
    try std.testing.expectEqual(@as(i64, 3600), result.success.expires_in);
}

test "browser token parsing and transfer clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkBrowserTokenAllocationFailures,
        .{},
    );
}

fn checkMetadataAllocationFailures(alloc: Allocator) !void {
    var metadata = try parseMetadata(
        alloc,
        "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/device\",\"token_endpoint\":\"https://vercel.com/token\",\"revocation_endpoint\":\"https://vercel.com/revoke\"}",
    );
    defer metadata.deinit(alloc);
}

fn checkDeviceAuthorizationAllocationFailures(alloc: Allocator) !void {
    var device = try parseDeviceAuthorizationForIssuer(
        alloc,
        "{\"device_code\":\"device\",\"user_code\":\"user\",\"verification_uri\":\"https://vercel.com/verify\",\"verification_uri_complete\":\"https://vercel.com/verify?code=user\",\"expires_in\":600,\"interval\":5}",
        false,
    );
    defer device.deinit(alloc);
}

fn checkTokenSetAllocationFailures(alloc: Allocator) !void {
    var token = try parseTokenSet(
        alloc,
        "{\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
    );
    defer token.deinit(alloc);
}

const TransportProbe = struct {
    expected_method: oauth_transport.Method,
    expected_url: []const u8,
    expected_payload: ?[]const u8 = null,
    response_disposition: oauth_transport.Disposition = .accepted,
    response_status: u16 = 0,
    response_body: []const u8,
    expected_cancel_flag: ?*std.atomic.Value(bool) = null,
    expect_deadline: bool = false,
    matched: bool = false,

    fn provider(self: *TransportProbe) oauth_transport.Provider {
        return .{
            .context = self,
            .execute_fn = execute,
        };
    }

    fn execute(
        raw: ?*anyopaque,
        alloc: Allocator,
        request: oauth_transport.Request,
    ) !oauth_transport.Response {
        const self: *TransportProbe = @ptrCast(@alignCast(raw.?));
        self.matched = request.method == self.expected_method and
            std.mem.eql(u8, request.url, self.expected_url) and
            optionalBytesEqual(request.payload, self.expected_payload) and
            request.cancel_flag == self.expected_cancel_flag and
            (request.deadline != null) == self.expect_deadline;
        return .{
            .disposition = self.response_disposition,
            .status = self.response_status,
            .body = try alloc.dupe(u8, self.response_body),
        };
    }
};

fn optionalBytesEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

test "oauth discovery maps protocol input through the injected transport" {
    const issuer = "https://vercel.test";
    var probe = TransportProbe{
        .expected_method = .get,
        .expected_url = issuer ++ "/.well-known/openid-configuration",
        .response_body = "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\"}",
    };

    var metadata = try discover(std.testing.allocator, probe.provider(), issuer);
    defer metadata.deinit(std.testing.allocator);

    try std.testing.expect(probe.matched);
    try std.testing.expectEqualStrings("https://vercel.test/token", metadata.token_endpoint);
}

test "oauth device authorization owns form mapping while transport owns execution" {
    var probe = TransportProbe{
        .expected_method = .post_form,
        .expected_url = "https://vercel.test/device",
        .expected_payload = "client_id=client%20id&scope=openid%20offline_access",
        .response_body = "{\"device_code\":\"device\",\"user_code\":\"CODE\",\"verification_uri\":\"https://vercel.test/verify\",\"expires_in\":600,\"interval\":5}",
    };
    const metadata = Metadata{
        .issuer = @constCast("https://vercel.test"),
        .device_authorization_endpoint = @constCast("https://vercel.test/device"),
        .token_endpoint = @constCast("https://vercel.test/token"),
    };

    var device = try requestDeviceAuthorization(
        std.testing.allocator,
        probe.provider(),
        metadata,
        "client id",
    );
    defer device.deinit(std.testing.allocator);

    try std.testing.expect(probe.matched);
    try std.testing.expectEqualStrings("device", device.device_code);
}

test "oauth polling forwards bounds and preserves pending responses" {
    var cancel_flag = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(1),
    });
    var probe = TransportProbe{
        .expected_method = .post_form,
        .expected_url = "https://vercel.test/token",
        .expected_payload = "client_id=client&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code&device_code=device",
        .response_disposition = .rejected,
        .response_status = 400,
        .response_body = "{\"error\":\"authorization_pending\"}",
        .expected_cancel_flag = &cancel_flag,
        .expect_deadline = true,
    };
    const metadata = Metadata{
        .issuer = @constCast("https://vercel.test"),
        .device_authorization_endpoint = @constCast("https://vercel.test/device"),
        .token_endpoint = @constCast("https://vercel.test/token"),
    };

    const result = try pollDeviceTokenBounded(
        std.testing.allocator,
        probe.provider(),
        metadata,
        "client",
        "device",
        &cancel_flag,
        deadline,
    );

    try std.testing.expect(probe.matched);
    try std.testing.expectEqual(PollResult.pending, result);
}

/// An issuer that answers every request with a refusal, such as a redirect,
/// of status `status` and body `body`, and counts the requests it gets.
const RedirectingIssuer = struct {
    status: u16,
    body: []const u8,
    requests: usize = 0,

    fn provider(self: *RedirectingIssuer) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *RedirectingIssuer = @ptrCast(@alignCast(raw.?));
        self.requests += 1;
        return .{ .disposition = .rejected, .status = self.status, .body = try alloc.dupe(u8, self.body) };
    }
};

const redirect_test_metadata = Metadata{
    .issuer = @constCast("https://vercel.test"),
    .device_authorization_endpoint = @constCast("https://vercel.test/device"),
    .token_endpoint = @constCast("https://vercel.test/token"),
};

test "a device code poll that gets a redirect fails at once, whatever its body says" {
    for ([_][]const u8{ "{\"error\":\"authorization_pending\"}", "{\"error\":\"slow_down\"}" }) |body| {
        var issuer: RedirectingIssuer = .{ .status = 307, .body = body };
        var cancel_flag = std.atomic.Value(bool).init(false);
        const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(30_000) });
        try std.testing.expectError(OAuthError.OAuthRequestFailed, pollDeviceTokenBounded(
            std.testing.allocator,
            issuer.provider(),
            redirect_test_metadata,
            "client",
            "device",
            &cancel_flag,
            deadline,
        ));
        try std.testing.expectEqual(@as(usize, 1), issuer.requests);
    }
}

test "a device code start or a refresh that gets a redirect fails without reading its body" {
    // As an issuer's answer, invalid_client would make the sign-in ask again
    // with the default client, and invalid_grant would end the saved login.
    var start: RedirectingIssuer = .{ .status = 308, .body = "{\"error\":\"invalid_client\"}" };
    try std.testing.expectError(OAuthError.OAuthRequestFailed, requestDeviceAuthorization(std.testing.allocator, start.provider(), redirect_test_metadata, "client"));
    try std.testing.expectEqual(@as(usize, 1), start.requests);

    var refresh: RedirectingIssuer = .{ .status = 302, .body = "{\"error\":\"invalid_grant\"}" };
    try std.testing.expectError(OAuthError.OAuthRequestFailed, refreshToken(std.testing.allocator, refresh.provider(), redirect_test_metadata, "client", "refresh"));
    try std.testing.expectEqual(@as(usize, 1), refresh.requests);
}

test "refreshToken returns InvalidGrant only on HTTP 400 with top-level JSON invalid_grant" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"error\":\"invalid_grant\"}",
        "{\"error\":\"invalid_grant\",\"error_description\":\"token revoked\"}",
    }) |body| {
        var revoked: RedirectingIssuer = .{ .status = 400, .body = body };
        try std.testing.expectError(OAuthError.InvalidGrant, refreshToken(alloc, revoked.provider(), redirect_test_metadata, "client", "refresh"));
    }

    for ([_]u16{ 0, 401, 403, 404, 429, 500, 503 }) |status| {
        var non_400: RedirectingIssuer = .{ .status = status, .body = "{\"error\":\"invalid_grant\"}" };
        try std.testing.expectError(OAuthError.OAuthRequestFailed, refreshToken(alloc, non_400.provider(), redirect_test_metadata, "client", "refresh"));
    }

    for ([_][]const u8{
        "<html>\"invalid_grant\"</html>",
        "not json",
        "{\"error\":{\"code\":\"invalid_grant\"}}",
        "{\"error_description\":\"invalid_grant\"}",
        "{\"error\":\"access_denied\"}",
        "{\"error\":\"expired_token\"}",
        "{\"error\":\"invalid_client\"}",
        "[]",
    }) |non_terminal| {
        var refusal: RedirectingIssuer = .{ .status = 400, .body = non_terminal };
        try std.testing.expectError(OAuthError.OAuthRequestFailed, refreshToken(alloc, refusal.provider(), redirect_test_metadata, "client", "refresh"));
    }

    var cancel_flag = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{ .clock = .awake, .raw = .fromMilliseconds(30_000) });
    for ([_]u16{ 0, 401, 403, 404, 429, 500 }) |status| {
        var non_400_poll: RedirectingIssuer = .{ .status = status, .body = "{\"error\":\"authorization_pending\"}" };
        try std.testing.expectError(OAuthError.OAuthRequestFailed, pollDeviceTokenBounded(alloc, non_400_poll.provider(), redirect_test_metadata, "client", "device", &cancel_flag, deadline));
    }
    var denied_poll: RedirectingIssuer = .{ .status = 400, .body = "{\"error\":\"access_denied\"}" };
    try std.testing.expectError(OAuthError.AccessDenied, pollDeviceTokenBounded(alloc, denied_poll.provider(), redirect_test_metadata, "client", "device", &cancel_flag, deadline));
}

test "a discovery that is not answered with a 200 is a failed request, whatever its body says" {
    // A 429 or a 5xx proxy page that quotes invalid_grant used to make an fx
    // login refresh say the login was refused. Discovery never answers an
    // OAuth error.
    const bodies = [_][]const u8{
        "{\"error\":\"invalid_grant\"}",
        "{\"error\":\"invalid_client\"}",
        "{\"error\":\"access_denied\"}",
        "{\"error\":\"expired_token\"}",
        "{\"error\":\"slow_down\"}",
    };
    for ([_]u16{ 307, 400, 401, 404, 429, 500, 502, 503 }) |status| {
        for (bodies) |body| {
            var issuer: RedirectingIssuer = .{ .status = status, .body = body };
            try std.testing.expectError(OAuthError.OAuthRequestFailed, discover(std.testing.allocator, issuer.provider(), "https://vercel.test"));
            try std.testing.expectEqual(@as(usize, 1), issuer.requests);
        }
    }
}

test "a reduced grant names the scope the issuer withheld" {
    try std.testing.expect(missingGrantedScope("openid offline_access", "openid offline_access") == null);
    try std.testing.expect(missingGrantedScope("openid", "openid email profile") == null);
    try std.testing.expectEqualStrings(
        "offline_access",
        missingGrantedScope("openid offline_access", "openid").?,
    );
    // The scope fx used to request was never advertised, so every grant dropped it.
    try std.testing.expectEqualStrings(
        "use:ai-gateway",
        missingGrantedScope("openid offline_access use:ai-gateway", "openid offline_access").?,
    );
    try std.testing.expect(missingGrantedScope("", "openid") == null);
}

test "oauth parses metadata" {
    var metadata = try parseMetadata(
        std.testing.allocator,
        "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/device\",\"token_endpoint\":\"https://vercel.com/token\",\"revocation_endpoint\":\"https://vercel.com/revoke\"}",
    );
    defer metadata.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("https://vercel.com", metadata.issuer);
    try std.testing.expectEqualStrings("https://vercel.com/device", metadata.device_authorization_endpoint);
}

test "oauth maps provider errors" {
    try std.testing.expectError(OAuthError.AuthorizationPending, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"authorization_pending\"}"));
    try std.testing.expectError(OAuthError.SlowDown, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"slow_down\"}"));
    try std.testing.expectError(OAuthError.AccessDenied, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"access_denied\"}"));
    try std.testing.expectError(OAuthError.ExpiredToken, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"expired_token\"}"));
    try std.testing.expectError(OAuthError.OAuthRequestFailed, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"invalid_request\"}"));
    try std.testing.expectError(OAuthError.OAuthRequestFailed, mapOAuthHttpError(std.testing.allocator, "{\"error\":42}"));
    try std.testing.expectError(OAuthError.InvalidClient, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"invalid_client\"}"));
    try std.testing.expectError(OAuthError.InvalidGrant, mapOAuthHttpError(std.testing.allocator, "{\"error\":\"invalid_grant\"}"));
}

const quoted_device_code = "SECRET_MARK_device_code";
const escaped_device_code = "\\u0053" ++ quoted_device_code[1..];

test "an OAuth error reply that quotes a device code plain gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_device_code };
    try std.testing.expectError(
        OAuthError.AuthorizationPending,
        mapOAuthHttpError(scan.allocator(), "{\"error\":\"authorization_pending\",\"device_code\":\"" ++ quoted_device_code ++ "\"}"),
    );
    try scan.expectWiped();
}

test "an OAuth error reply that quotes a device code as a JSON escape gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_device_code };
    try std.testing.expectError(
        OAuthError.InvalidGrant,
        mapOAuthHttpError(scan.allocator(), "{\"error\":\"invalid_grant\",\"error_description\":\"code " ++ escaped_device_code ++ " expired\"}"),
    );
    try scan.expectWiped();
}

test "an OAuth error reply that fails its parse after a device code gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = quoted_device_code };
    try std.testing.expectError(
        OAuthError.OAuthRequestFailed,
        mapOAuthHttpError(scan.allocator(), "{\"device_code\":\"" ++ escaped_device_code ++ "\",\"error\":"),
    );
    try scan.expectWiped();
}

test "oauth parses token set" {
    var token = try parseTokenSet(
        std.testing.allocator,
        "{\"access_token\":\"access\",\"refresh_token\":\"refresh\",\"expires_in\":3600,\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\"}",
    );
    defer token.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("access", token.access_token);
    try std.testing.expectEqualStrings("refresh", token.refresh_token.?);
    try std.testing.expectEqual(@as(i64, 3600), token.expires_in);
}

test "oauth parsers clean up allocation failures" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkMetadataAllocationFailures, .{});
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkDeviceAuthorizationAllocationFailures, .{});
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkTokenSetAllocationFailures, .{});
}

test "oauth expiry timestamps reject invalid durations" {
    try std.testing.expectEqual(@as(i64, 11_000), try expiryTimestampMs(1_000, 10));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, expiryTimestampMs(1_000, 0));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, expiryTimestampMs(1_000, -1));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, expiryTimestampMs(1_000, std.math.maxInt(i64)));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, expiryTimestampMs(std.math.maxInt(i64), 1));
}

test "oauth parsers reject non-object JSON" {
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseMetadata(std.testing.allocator, "[]"));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseDeviceAuthorizationForIssuer(std.testing.allocator, "null", false));
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseTokenSet(std.testing.allocator, "\"token\""));
    try std.testing.expectError(OAuthError.OAuthRequestFailed, mapOAuthHttpError(std.testing.allocator, "42"));
}

/// An issuer that answers every request with `reply`.
const ReplyTransport = struct {
    reply: []const u8,

    fn provider(self: *ReplyTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *ReplyTransport = @ptrCast(@alignCast(raw.?));
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, self.reply) };
    }
};

test "a token reply names its Vercel account by the id_token's sub, and a reply fx cannot file by it names none" {
    const alloc = std.testing.allocator;
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const Case = struct { claims: []const u8, account: ?[]const u8 };
    const cases = [_]Case{
        .{ .claims = "{\"iss\":\"https://vercel.com\",\"sub\":\"user_X1\"}", .account = "user_X1" },
        // A sub that is no store name, such as one with a dot or a path.
        .{ .claims = "{\"sub\":\"a.b\"}", .account = null },
        .{ .claims = "{\"sub\":\"../x\"}", .account = null },
        .{ .claims = "{\"sub\":42}", .account = null },
        .{ .claims = "{}", .account = null },
    };
    for (cases) |case| {
        var payload: [256]u8 = undefined;
        const reply = try alloc.print(
            "{{\"access_token\":\"a\",\"refresh_token\":\"r\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"id_token\":\"eyJhbGciOiJSUzI1NiJ9.{s}.c2ln\"}}",
            .{encoder.encode(&payload, case.claims)},
        );
        defer alloc.free(reply);
        var set = try parseTokenSet(alloc, reply);
        defer set.deinit(alloc);
        if (case.account) |account| try std.testing.expectEqualStrings(account, set.account_id.?) else try std.testing.expect(set.account_id == null);
    }
    // A reply with no id_token, or one that is no JWT, still signs in.
    for ([_][]const u8{
        "{\"access_token\":\"a\",\"token_type\":\"Bearer\",\"expires_in\":3600}",
        "{\"access_token\":\"a\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"id_token\":\"not-a-jwt\"}",
    }) |reply| {
        var set = try parseTokenSet(alloc, reply);
        defer set.deinit(alloc);
        try std.testing.expect(set.account_id == null);
    }
}

test "parsing an OAuth reply gives back no block that still holds its secrets" {
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var set = try parseTokenSet(alloc,
            \\{"access_token":"SECRET_MARK_access","refresh_token":"SECRET_MARK_refresh","token_type":"Bearer","expires_in":3600,"scope":"openid"}
        );
        set.deinit(alloc);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var device = try parseDeviceAuthorizationForIssuer(
            alloc,
            \\{"device_code":"SECRET_MARK_device","user_code":"ABCD-EFGH","verification_uri":"https://vercel.com/device","expires_in":600,"interval":5}
        ,
            false,
        );
        device.deinit(alloc);
        try scan.expectWiped();
    }
    {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        var set = try parseBrowserTokenSet(alloc,
            \\{"access_token":"SECRET_MARK_access","refresh_token":"SECRET_MARK_refresh","expires_in":3600}
        );
        set.deinit(alloc);
        try scan.expectWiped();
    }
}

test "an OAuth device poll, refresh, or revocation gives back no block that still holds the secret it sends" {
    var issuer: ReplyTransport = .{ .reply =
        \\{"access_token":"new-access","refresh_token":"new-refresh","token_type":"Bearer","expires_in":3600,"scope":"openid"}
    };
    const metadata: Metadata = .{
        .issuer = @constCast("https://vercel.com"),
        .device_authorization_endpoint = @constCast("https://vercel.com/device"),
        .token_endpoint = @constCast("https://vercel.com/token"),
    };
    // A short secret, and one long enough to outgrow a buffer that grows.
    var long: [2048]u8 = @splat('x');
    @memcpy(long[0.."SECRET_MARK".len], "SECRET_MARK");
    for ([_][]const u8{ "SECRET_MARK", &long }) |value| {
        {
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            var cancel = std.atomic.Value(bool).init(false);
            const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
                .clock = .awake,
                .raw = .fromMilliseconds(30_000),
            });
            var result = try pollDeviceTokenBounded(alloc, issuer.provider(), metadata, "cl_test", value, &cancel, deadline);
            result.success.deinit(alloc);
            try scan.expectWiped();
        }
        {
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            const alloc = scan.allocator();
            var set = try refreshToken(alloc, issuer.provider(), metadata, "cl_test", value);
            set.deinit(alloc);
            try scan.expectWiped();
        }
        {
            var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
            try revokeToken(scan.allocator(), issuer.provider(), "https://vercel.com/revoke", "cl_test", value, .refresh_token);
            try scan.expectWiped();
        }
    }
}

const RevokeTraceEvent = struct {
    status: u16,
    ok: bool,
};

const RevokeProbe = struct {
    disposition: oauth_transport.Disposition = .rejected,
    status: u16 = 0,
    body: []const u8 = "",
    dpop_nonce: ?[]const u8 = null,
    date_header: ?[]const u8 = null,
    expected_url: []const u8,
    expected_client_id: []const u8,
    expected_token: []const u8,
    calls: usize = 0,
    last_matched: bool = false,

    fn provider(self: *RevokeProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(
        raw: ?*anyopaque,
        alloc: Allocator,
        req: oauth_transport.Request,
    ) !oauth_transport.Response {
        const self: *RevokeProbe = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        const payload = req.payload orelse "";
        const has_client = std.mem.find(u8, payload, "client_id=") != null and
            std.mem.find(u8, payload, self.expected_client_id) != null;
        const has_token = std.mem.find(u8, payload, "token=") != null and
            std.mem.find(u8, payload, self.expected_token) != null;
        self.last_matched = req.method == .post_form and
            std.mem.eql(u8, req.url, self.expected_url) and
            has_client and has_token;
        const body = try alloc.dupe(u8, self.body);
        errdefer secret.zeroAndFree(alloc, body);
        const nonce = if (self.dpop_nonce) |n| try alloc.dupe(u8, n) else null;
        errdefer if (nonce) |n| secret.zeroAndFree(alloc, n);
        const date = if (self.date_header) |d| try alloc.dupe(u8, d) else null;
        return .{
            .disposition = self.disposition,
            .body = body,
            .status = self.status,
            .dpop_nonce = nonce,
            .date_header = date,
        };
    }
};

fn expectedRevokeOk(status: u16, disposition: oauth_transport.Disposition) bool {
    if (status == 0) return disposition == .accepted;
    return status >= 200 and status <= 299;
}

fn parseRevokeTrace(alloc: Allocator, bytes: []const u8) ![]RevokeTraceEvent {
    const marker = " [auth] event=oauth_revoke_result v=1 status=";
    const ok_sep = " ok=";
    var list: std.ArrayList(RevokeTraceEvent) = .empty;
    errdefer list.deinit(alloc);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const idx = std.mem.find(u8, line, marker) orelse
            return error.TestUnexpectedTraceLine;
        _ = std.fmt.parseInt(i64, line[0..idx], 10) catch
            return error.TestUnexpectedTraceLine;
        const rest = line[idx + marker.len ..];
        const sep = std.mem.find(u8, rest, ok_sep) orelse
            return error.TestUnexpectedTraceLine;
        const status = std.fmt.parseInt(u16, rest[0..sep], 10) catch
            return error.TestUnexpectedTraceLine;
        const ok_text = rest[sep + ok_sep.len ..];
        const ok = if (std.mem.eql(u8, ok_text, "true"))
            true
        else if (std.mem.eql(u8, ok_text, "false"))
            false
        else
            return error.TestUnexpectedTraceLine;
        try list.append(alloc, .{ .status = status, .ok = ok });
    }
    return list.toOwnedSlice(alloc);
}

test "revokeToken accepts any 2xx status and records trace" {
    const alloc = std.testing.allocator;
    const Case = struct {
        status: u16,
        disposition: oauth_transport.Disposition,
        body: []const u8,
        ok: bool,
        headers: bool = false,
    };
    const cases = [_]Case{
        .{ .status = 204, .disposition = .rejected, .body = "", .ok = true },
        .{ .status = 200, .disposition = .accepted, .body = "", .ok = true },
        .{ .status = 200, .disposition = .rejected, .body = "", .ok = true },
        .{
            .status = 201,
            .disposition = .rejected,
            .body = "SECRET_MARK_reply_201",
            .ok = true,
            .headers = true,
        },
        .{ .status = 204, .disposition = .accepted, .body = "", .ok = true },
        .{ .status = 299, .disposition = .rejected, .body = "{}", .ok = true },
        .{ .status = 0, .disposition = .accepted, .body = "", .ok = true },
        .{ .status = 0, .disposition = .rejected, .body = "", .ok = false },
        .{ .status = 199, .disposition = .rejected, .body = "", .ok = false },
        .{ .status = 199, .disposition = .accepted, .body = "", .ok = false },
        .{ .status = 300, .disposition = .rejected, .body = "", .ok = false },
        .{ .status = 300, .disposition = .accepted, .body = "", .ok = false },
        .{ .status = 302, .disposition = .accepted, .body = "", .ok = false },
        .{
            .status = 307,
            .disposition = .rejected,
            .body = "{\"error\":\"invalid_grant\"}",
            .ok = false,
        },
        .{
            .status = 400,
            .disposition = .rejected,
            .body = "{\"error\":\"invalid_token\"}",
            .ok = false,
            .headers = true,
        },
        .{
            .status = 400,
            .disposition = .rejected,
            .body = "{\"error\":\"unsupported_token_type\"}",
            .ok = false,
        },
        .{
            .status = 400,
            .disposition = .rejected,
            .body = "{\"error\":\"invalid_client\"}",
            .ok = false,
        },
        .{ .status = 401, .disposition = .rejected, .body = "", .ok = false },
        .{ .status = 429, .disposition = .rejected, .body = "", .ok = false },
        .{
            .status = 500,
            .disposition = .rejected,
            .body = "SECRET_MARK_reply_500",
            .ok = false,
        },
        .{ .status = 503, .disposition = .rejected, .body = "", .ok = false },
        .{ .status = 600, .disposition = .accepted, .body = "", .ok = false },
        .{ .status = 999, .disposition = .accepted, .body = "", .ok = false },
        .{ .status = 1023, .disposition = .accepted, .body = "", .ok = false },
        .{ .status = 65535, .disposition = .rejected, .body = "", .ok = false },
    };

    var token: [1536]u8 = @splat('x');
    @memcpy(token[0.."SECRET_MARK".len], "SECRET_MARK");
    const endpoint = "https://issuer.test/revoke";
    var trace = try debug_trace.TestTraceFile.start(alloc, "oauth-revoke-table.log", "auth");
    defer trace.deinit(alloc);

    var expected: [cases.len]RevokeTraceEvent = undefined;
    var cur_status: u16 = 0;
    var cur_disp: oauth_transport.Disposition = .rejected;
    errdefer {
        std.debug.print(
            "revokeToken table failed status={d} disposition={s}\n",
            .{ cur_status, @tagName(cur_disp) },
        );
        if (trace.read(alloc, 64 * 1024)) |raw| {
            defer alloc.free(raw);
            std.debug.print("trace:\n{s}\n", .{raw});
        } else |_| {}
    }

    for (cases, 0..) |case, i| {
        cur_status = case.status;
        cur_disp = case.disposition;
        try std.testing.expectEqual(
            case.ok,
            expectedRevokeOk(case.status, case.disposition),
        );
        var probe: RevokeProbe = .{
            .disposition = case.disposition,
            .status = case.status,
            .body = case.body,
            .dpop_nonce = if (case.headers) "SECRET_MARK_nonce" else null,
            .date_header = if (case.headers) "Thu, 01 Jan 1970 00:00:00 GMT" else null,
            .expected_url = endpoint,
            .expected_client_id = "cl_test",
            .expected_token = &token,
        };
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const res = revokeToken(
            scan.allocator(),
            probe.provider(),
            endpoint,
            "cl_test",
            &token,
            .refresh_token,
        );
        if (case.ok) {
            try res;
        } else {
            try std.testing.expectError(OAuthError.OAuthRequestFailed, res);
        }
        try scan.expectWiped();
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
        try std.testing.expect(probe.last_matched);
        expected[i] = .{ .status = case.status, .ok = case.ok };
    }

    const raw = try trace.finish(alloc, 256 * 1024);
    defer alloc.free(raw);
    try std.testing.expect(std.mem.find(u8, raw, "SECRET_MARK") == null);
    try std.testing.expect(std.mem.find(u8, raw, &token) == null);
    const events = try parseRevokeTrace(alloc, raw);
    defer alloc.free(events);
    try std.testing.expectEqualSlices(RevokeTraceEvent, &expected, events);
}

test "revokeToken fuzz status matrix matches oracle and trace" {
    const alloc = std.testing.allocator;
    const extras = [_]u16{ 600, 999, 1023, 65535 };
    const status_count = 600 + extras.len;
    const dispositions = [_]oauth_transport.Disposition{ .rejected, .accepted };
    const total = status_count * dispositions.len;
    const endpoint = "https://issuer.test/revoke";
    const token = "SECRET_MARK_fuzz_tok";

    var prng: std.Random.DefaultPrng = .init(0x7009_2041);
    const rand = prng.random();
    var trace = try debug_trace.TestTraceFile.start(alloc, "oauth-revoke-fuzz.log", "auth");
    defer trace.deinit(alloc);

    var expected: [total]RevokeTraceEvent = undefined;
    var probe: RevokeProbe = .{
        .expected_url = endpoint,
        .expected_client_id = "cl_fuzz",
        .expected_token = token,
    };
    var idx: usize = 0;
    var cur_status: u16 = 0;
    var cur_disp: oauth_transport.Disposition = .rejected;
    errdefer {
        std.debug.print(
            "revokeToken fuzz failed i={d} status={d} disposition={s}\n",
            .{ idx, cur_status, @tagName(cur_disp) },
        );
        if (trace.read(alloc, 512 * 1024)) |raw| {
            defer alloc.free(raw);
            const start = raw.len -| 256;
            std.debug.print("trace tail:\n{s}\n", .{raw[start..]});
        } else |_| {}
    }

    var body_buf: [128]u8 = undefined;
    for (dispositions) |disposition| {
        for (0..status_count) |s_idx| {
            const status: u16 = if (s_idx < 600)
                @intCast(s_idx)
            else
                extras[s_idx - 600];
            cur_status = status;
            cur_disp = disposition;
            const kind = rand.intRangeAtMost(u8, 0, 3);
            const body: []const u8 = switch (kind) {
                0 => "",
                1 => "{\"error\":\"invalid_grant\"}",
                2 => blk: {
                    const n = rand.intRangeAtMost(usize, "SECRET_MARK".len, body_buf.len);
                    rand.bytes(body_buf[0..n]);
                    @memcpy(body_buf[0.."SECRET_MARK".len], "SECRET_MARK");
                    break :blk body_buf[0..n];
                },
                else => blk: {
                    const n = rand.intRangeAtMost(usize, 0, body_buf.len);
                    rand.bytes(body_buf[0..n]);
                    break :blk body_buf[0..n];
                },
            };
            probe.disposition = disposition;
            probe.status = status;
            probe.body = body;
            const before = probe.calls;
            const ok = expectedRevokeOk(status, disposition);
            if (kind == 2) {
                var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
                const res = revokeToken(
                    scan.allocator(),
                    probe.provider(),
                    endpoint,
                    "cl_fuzz",
                    token,
                    null,
                );
                if (ok) try res else try std.testing.expectError(
                    OAuthError.OAuthRequestFailed,
                    res,
                );
                try scan.expectWiped();
            } else {
                const res = revokeToken(
                    alloc,
                    probe.provider(),
                    endpoint,
                    "cl_fuzz",
                    token,
                    null,
                );
                if (ok) try res else try std.testing.expectError(
                    OAuthError.OAuthRequestFailed,
                    res,
                );
            }
            try std.testing.expectEqual(before + 1, probe.calls);
            try std.testing.expect(probe.last_matched);
            expected[idx] = .{ .status = status, .ok = ok };
            idx += 1;
        }
    }

    const raw = try trace.finish(alloc, 512 * 1024);
    defer alloc.free(raw);
    try std.testing.expect(std.mem.find(u8, raw, "SECRET_MARK") == null);
    const events = try parseRevokeTrace(alloc, raw);
    defer alloc.free(events);
    try std.testing.expectEqualSlices(RevokeTraceEvent, &expected, events);
}

test "an OAuth reply refused after its token was copied gives back no block that still holds it" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    const alloc = scan.allocator();
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseTokenSet(alloc,
        \\{"access_token":"SECRET_MARK_access","token_type":"mac","expires_in":3600}
    ));
    try scan.expectWiped();
}

test "decoding a callback value gives back no block that still holds it, also when it is refused" {
    // Safe build modes overwrite every block `free` gives back, so the wipes of
    // the refused values show only in ReleaseFast and ReleaseSmall builds. The
    // decoded code shrinks by realloc, which shows in every mode.
    var scan: testing_allocator.ReleaseScan = .{ .needle = "AUTH_CODE_MARK" };
    const alloc = scan.allocator();
    const code = try queryValueNonEmptyAlloc(alloc, "state=S1&code=AUTH_CODE_MARK%2Bplus", "code");
    try std.testing.expectEqualStrings("AUTH_CODE_MARK+plus", code);
    secret.zeroAndFree(alloc, code);
    try std.testing.expectError(error.InvalidPercentEncoding, percentDecodeAlloc(alloc, "AUTH_CODE_MARK%2"));
    var context: FormCallbackContext = .{
        .expected_state = "S1",
        .invalid_error = error.InvalidTestFormCallback,
        .max_value_bytes = 256,
    };
    switch (parseFormCallback(&context, alloc, "state=S1&code=AUTH_CODE_MARK%20x")) {
        .failed => |err| try std.testing.expectEqual(@as(anyerror, error.InvalidTestFormCallback), err),
        else => return error.TestUnexpectedResult,
    }
    try scan.expectWiped();
}

test "an OAuth reply gives back no block that still holds its secrets on fuzzed replies" {
    try std.testing.fuzz({}, fuzzReplySecrets, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            // A token reply with two long tokens, a Bearer type, and a lifetime.
            "\x00\x00\x80\x01\x00\x80\x03\x00\x00\x05\x02\x3c",
            // A device authorization reply.
            "\x02\x00\x10\x07\x00\x00\x08\x00\x00\x05\x02\x3c",
            // Escaped tokens, so only their decoded copies hold the marker.
            "\x00\x01\x00\x01\x01\x00\x03\x00\x00\x05\x02\x3c",
            // A reply cut off inside its refresh token.
            "\x00\x00\x40\x01\x00\xff\x05\x02\x3c\xc0",
            // A reply refused after its token was copied: the type is a number.
            "\x00\x00\x08\x03\x02\x00",
        }) ++ @import("fuzz_corpus").oauth_reply_secrets.*),
    });
}

test "every saved input of the oauth_reply_secrets fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").oauth_reply_secrets, oauth_reply_secrets_buffer_bytes);
}

/// The most bytes of an input that `fuzzReplySecrets` reads. A saved input past it
/// reads as empty.
const oauth_reply_secrets_buffer_bytes = 96;

/// Builds a reply from a fuzzed recipe, three bytes a field, in which only
/// the secret fields carry the marker; one byte left over cuts the reply
/// short. Then parses it every way fx parses a reply. Whether a parse
/// succeeds, refuses the reply, or finds no JSON, no block it gives back may
/// still hold the marker.
fn fuzzReplySecrets(_: void, smith: *std.testing.Smith) anyerror!void {
    const marker = "SECRET_MARK";
    // The fields below index 3 are the secrets.
    const names = [_][]const u8{
        "access_token", "refresh_token", "device_code", "token_type",       "scope",
        "expires_in",   "interval",      "user_code",   "verification_uri",
    };
    var recipe_buf: [oauth_reply_secrets_buffer_bytes]u8 = undefined;
    const recipe = recipe_buf[0..@intCast(smith.slice(&recipe_buf))];
    var reply: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reply.deinit();
    const w = &reply.writer;
    try w.writeByte('{');
    var at: usize = 0;
    while (at + 3 <= recipe.len) : (at += 3) {
        const index = recipe[at] % names.len;
        if (at > 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{names[index]});
        const carries = index < 3;
        switch (recipe[at + 1] % 5) {
            0 => if (carries) {
                try w.writeAll("\"" ++ marker);
                try w.splatByteAll('x', @as(usize, recipe[at + 2]) * 8);
                try w.writeByte('"');
            } else try w.writeAll("\"Bearer\""),
            1 => try w.writeAll(if (carries) "\"\\u0053ECRET_MARK\"" else "\"openid\""),
            2 => try w.print("{d}", .{@as(i32, recipe[at + 2]) * 60}),
            3 => try w.writeAll("null"),
            else => try w.writeAll("[\"a\",{\"b\":1}]"),
        }
    }
    try w.writeByte('}');
    const text = reply.written();
    const bytes = if (recipe.len % 3 == 1) text[0 .. text.len * recipe[recipe.len - 1] / 256] else text;

    const DeviceAuth = struct {
        fn parse(alloc: Allocator, input_bytes: []const u8) !DeviceAuthorization {
            return parseDeviceAuthorizationForIssuer(alloc, input_bytes, false);
        }
    };
    inline for (.{ parseTokenSet, parseRefreshedTokenSet, DeviceAuth.parse, parseBrowserTokenSet }) |parse| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = marker };
        const alloc = scan.allocator();
        if (parse(alloc, bytes)) |value| {
            var owned = value;
            owned.deinit(alloc);
        } else |_| {}
        try std.testing.expectEqual(@as(usize, 0), scan.holding);
    }
    var scan: testing_allocator.ReleaseScan = .{ .needle = marker };
    // The same bytes as a refused reply. Every reply maps to some error, and
    // only the blocks its parse gives back count here, so the error is dropped.
    mapOAuthHttpError(scan.allocator(), bytes) catch {};
    try std.testing.expectEqual(@as(usize, 0), scan.holding);
}

const UserInfoProbe = struct {
    status: u16 = 200,
    body: []const u8,
    authorization: [64]u8 = undefined,
    authorization_len: usize = 0,

    fn provider(self: *UserInfoProbe) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *UserInfoProbe = @ptrCast(@alignCast(raw.?));
        const authorization = request.authorization orelse return error.UnexpectedOAuthRequest;
        @memcpy(self.authorization[0..authorization.len], authorization);
        self.authorization_len = authorization.len;
        return .{ .disposition = if (self.status == 200) .accepted else .rejected, .status = self.status, .body = try alloc.dupe(u8, self.body) };
    }
};

test "an access token's account comes from the issuer's userinfo, without a refresh" {
    const alloc = std.testing.allocator;
    var metadata = try parseMetadata(alloc, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/device\",\"token_endpoint\":\"https://vercel.com/token\",\"userinfo_endpoint\":\"https://vercel.com/userinfo\"}");
    defer metadata.deinit(alloc);
    try std.testing.expectEqualStrings("https://vercel.com/userinfo", metadata.userinfo_endpoint.?);

    var probe: UserInfoProbe = .{ .body = "{\"sub\":\"user_x\",\"email\":\"a@example.com\"}" };
    const account = (try accountOfAccessToken(alloc, probe.provider(), metadata, "access")).?;
    defer alloc.free(account);
    try std.testing.expectEqualStrings("user_x", account);
    try std.testing.expectEqualStrings("Bearer access", probe.authorization[0..probe.authorization_len]);

    // No account fx can name, or none at all, is null; a refusal fails.
    probe.body = "{\"sub\":\"a.b\"}";
    try std.testing.expect((try accountOfAccessToken(alloc, probe.provider(), metadata, "access")) == null);
    probe.body = "not json";
    try std.testing.expect((try accountOfAccessToken(alloc, probe.provider(), metadata, "access")) == null);
    probe.body = "{\"sub\":\"user_x\"}";
    for ([_]u16{ 401, 403 }) |status| {
        probe.status = status;
        try std.testing.expectError(error.OAuthRequestFailed, accountOfAccessToken(alloc, probe.provider(), metadata, "access"));
    }
    // An answer that is not about the token, such as an outage, refuses
    // nothing.
    for ([_]u16{ 429, 500, 503 }) |status| {
        probe.status = status;
        try std.testing.expectError(error.UserInfoUnavailable, accountOfAccessToken(alloc, probe.provider(), metadata, "access"));
    }

    var without = try parseMetadata(alloc, "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://vercel.com/device\",\"token_endpoint\":\"https://vercel.com/token\"}");
    defer without.deinit(alloc);
    try std.testing.expect((try accountOfAccessToken(alloc, probe.provider(), without, "access")) == null);
}

test "OAuth token parsers reject CR/LF, control bytes, non-ASCII, and whitespace in access_token and wipe secrets" {
    const bad_tokens = [_][]const u8{
        "",
        "   ",
        "\\t",
        " tok",
        "tok ",
        "a b",
        "SECRET_MARK\\r\\nEvil: 1",
        "SECRET_MARK\\nEvil: 1",
        "SECRET_MARK\\rEvil: 1",
        "SECRET_MARK\\u00001",
        "SECRET_MARK\\u007f",
        "tok\\u00e9",
    };
    for (bad_tokens) |bad| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        const alloc = scan.allocator();
        const refresh_json = try std.testing.allocator.print(
            "{{\"token_type\":\"Bearer\",\"access_token\":\"{s}\",\"refresh_token\":\"ref-1\",\"expires_in\":3600,\"scope\":\"openid offline_access\"}}",
            .{bad},
        );
        defer std.testing.allocator.free(refresh_json);
        try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseRefreshedTokenSet(alloc, refresh_json));
        try scan.expectWiped();

        const browser_json = try std.testing.allocator.print(
            "{{\"access_token\":\"{s}\",\"refresh_token\":\"ref-1\",\"expires_in\":3600}}",
            .{bad},
        );
        defer std.testing.allocator.free(browser_json);
        try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseBrowserTokenSet(alloc, browser_json));
        try scan.expectWiped();
    }

    // Valid visible-ASCII tokens (including JWT/b64token/punctuation) and space-separated scopes still parse.
    const ok_json = "{\"token_type\":\"Bearer\",\"access_token\":\"ya29.a-b_c~d+e/f=g:h\",\"refresh_token\":\"ref-1\",\"expires_in\":3600,\"scope\":\"openid offline_access\"}";
    var ok = try parseRefreshedTokenSet(std.testing.allocator, ok_json);
    defer ok.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("ya29.a-b_c~d+e/f=g:h", ok.access_token);
    try std.testing.expectEqualStrings("openid offline_access", ok.scope);
}

test "OAuth discovery and device authorization validate URLs and user codes" {
    const alloc = std.testing.allocator;
    // Cross-host https endpoints match Vercel discovery.
    var cross_host = try parseMetadata(
        alloc,
        "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://api.vercel.com/login/oauth/device-authorization\",\"token_endpoint\":\"https://api.vercel.com/login/oauth/token\",\"revocation_endpoint\":\"https://api.vercel.com/login/oauth/revoke\"}",
    );
    defer cross_host.deinit(alloc);

    // An https issuer refuses loopback http and non-loopback http endpoints.
    try std.testing.expectError(OAuthError.InvalidIssuer, discover(alloc, oauth_transport.unavailable_provider, "http://other.test"));
    try std.testing.expectError(OAuthError.InvalidIssuer, discover(alloc, oauth_transport.unavailable_provider, "https://vercel.test?a=1"));
    try std.testing.expectError(OAuthError.InvalidIssuer, discover(alloc, oauth_transport.unavailable_provider, "https://vercel.test#frag"));
    var https_to_loopback: ReplyTransport = .{
        .reply = "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"http://127.0.0.1:43123/token\"}",
    };
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, discover(alloc, https_to_loopback.provider(), "https://vercel.test"));
    try std.testing.expectError(
        OAuthError.InvalidOAuthEndpoint,
        parseMetadata(alloc, "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\",\"revocation_endpoint\":\"http://other.test/revoke\"}"),
    );
    try std.testing.expectError(
        OAuthError.InvalidOAuthResponse,
        parseMetadata(alloc, "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\",\"userinfo_endpoint\":\"http://127.0.0.1:43123/userinfo\"}"),
    );

    // A loopback issuer allows loopback http metadata and verification URLs.
    var loopback_issuer: ReplyTransport = .{
        .reply = "{\"issuer\":\"http://127.0.0.1:43123\",\"device_authorization_endpoint\":\"http://127.0.0.1:43123/device\",\"token_endpoint\":\"http://127.0.0.1:43124/token\"}",
    };
    var metadata = try discover(alloc, loopback_issuer.provider(), "http://127.0.0.1:43123");
    defer metadata.deinit(alloc);

    var loopback_device: ReplyTransport = .{
        .reply = "{\"device_code\":\"d\",\"user_code\":\"ABCD EFGH\",\"verification_uri\":\"http://127.0.0.1:43123/verify\",\"verification_uri_complete\":\"http://127.0.0.1:43123/verify?code=U\",\"expires_in\":60,\"interval\":1}",
    };
    var device = try requestDeviceAuthorization(alloc, loopback_device.provider(), metadata, "client");
    defer device.deinit(alloc);
    try std.testing.expectError(OAuthError.InvalidOAuthResponse, requestDeviceAuthorization(alloc, loopback_device.provider(), redirect_test_metadata, "client"));

    // Invalid verification URLs and control bytes in user_code fail and wipe device_code.
    for ([_][]const u8{
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"U\",\"verification_uri\":\"file:///tmp/probe\",\"expires_in\":60}",
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"U\",\"verification_uri\":\"-xFLAG\",\"expires_in\":60}",
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"U\",\"verification_uri\":\"https://vercel.test/v\",\"verification_uri_complete\":\"javascript:void(0)\",\"expires_in\":60}",
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"U\",\"verification_uri\":\"https://user@vercel.test/v\",\"expires_in\":60}",
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"AB\\u001b[31mCD\",\"verification_uri\":\"https://vercel.test/v\",\"expires_in\":60}",
        "{\"device_code\":\"SECRET_MARK_dev\",\"user_code\":\"AB\\u007fCD\",\"verification_uri\":\"https://vercel.test/v\",\"expires_in\":60}",
    }) |bad| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        try std.testing.expectError(OAuthError.InvalidOAuthResponse, parseDeviceAuthorizationForIssuer(scan.allocator(), bad, false));
        try scan.expectWiped();
    }
}

/// The most bytes of an input that `fuzzSignInUrlValidation` reads. A saved
/// input past it reads as empty.
const oauth_signin_url_validation_buffer_bytes = 1024;

fn fuzzSignInUrlValidation(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [oauth_signin_url_validation_buffer_bytes]u8 = undefined;
    const input = buffer[0..@intCast(smith.slice(&buffer))];
    const alloc = std.testing.allocator;

    if (url_authority.isAllowedOpenUrl(input)) {
        try std.testing.expect(input.len > 0 and input[0] != '-');
        try std.testing.expect(!url_authority.hasSpaceOrControl(input));
        const sep = std.mem.find(u8, input, "://") orelse return error.TestUnexpectedResult;
        const after = input[sep + 3 ..];
        const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
        try std.testing.expect(authority.len > 0);
        try std.testing.expect(std.mem.findAny(u8, authority, "@\\") == null);
        const uri = try std.Uri.parse(input);
        try std.testing.expect(uri.host != null and uri.user == null and uri.password == null);
        if (uri.port) |port| try std.testing.expect(port != 0);
        if (std.mem.startsWith(u8, input, "http://")) {
            try std.testing.expect(
                std.mem.startsWith(u8, authority, "127.0.0.1:") or
                    std.mem.startsWith(u8, authority, "[::1]:") or
                    std.mem.startsWith(u8, authority, "localhost:"),
            );
        } else {
            try std.testing.expect(std.mem.startsWith(u8, input, "https://"));
        }
    }

    if (parseMetadata(alloc, input)) |value| {
        var metadata = value;
        defer metadata.deinit(alloc);
        try std.testing.expect(url_authority.isAllowedOpenUrl(metadata.issuer));
        const allow_loopback = std.mem.startsWith(u8, metadata.issuer, "http://");
        try std.testing.expect(isAllowedOAuthUrl(metadata.device_authorization_endpoint, allow_loopback));
        try std.testing.expect(isAllowedOAuthUrl(metadata.token_endpoint, allow_loopback));
        if (metadata.revocation_endpoint) |endpoint| try std.testing.expect(isAllowedOAuthUrl(endpoint, allow_loopback));
        if (metadata.userinfo_endpoint) |endpoint| try std.testing.expect(isAllowedOAuthUrl(endpoint, allow_loopback));
    } else |_| {}

    if (parseDeviceAuthorizationForIssuer(alloc, input, false)) |value| {
        var device = value;
        defer device.deinit(alloc);
        try std.testing.expect(url_authority.isAllowedOpenUrl(device.verification_uri));
        try std.testing.expect(std.mem.startsWith(u8, device.verification_uri, "https://"));
        if (device.verification_uri_complete) |complete| {
            try std.testing.expect(url_authority.isAllowedOpenUrl(complete));
            try std.testing.expect(std.mem.startsWith(u8, complete, "https://"));
        }
        for (device.user_code) |byte| try std.testing.expect(byte >= 0x20 and byte != 0x7f);
    } else |_| {}
}

test "OAuth sign-in URL validation enforces scheme, authority, and control-byte invariants on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSignInUrlValidation, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "https://vercel.com/oauth/device",
            "http://127.0.0.1:8080/callback",
            "http://[::1]:8080/callback",
            "http://localhost:8080/callback",
            "http://example.invalid/token",
            "https://user:pass@example.test/token",
            "-xflag",
            "{\"device_code\":\"d\",\"user_code\":\"ABCD-EFGH\",\"verification_uri\":\"https://vercel.com/verify\",\"expires_in\":60}",
            "{\"issuer\":\"https://vercel.com\",\"device_authorization_endpoint\":\"https://api.vercel.com/device\",\"token_endpoint\":\"https://api.vercel.com/token\"}",
        }) ++ @import("fuzz_corpus").oauth_signin_url_validation.*),
    });
}

test "every saved input of the oauth_signin_url_validation fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").oauth_signin_url_validation, oauth_signin_url_validation_buffer_bytes);
}
