//! fx's side of the usage module: HTTP through the gateway client, or the
//! JS host's `fetch` in WebAssembly, the clock, and which sign-in `/usage`
//! reads with.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const usage = @import("../../usage/usage.zig");
const client = @import("../../gateway/client.zig");
const google_gemini = @import("../../gateway/google_gemini.zig");
const js_host_stream_provider = @import("../../gateway/js_host_stream_provider.zig");
const catalog_fetch_failure = @import("../../gateway/catalog_fetch_failure.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const host_target = @import("../hosts/target.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const gateway_endpoint = @import("../gateway_endpoint/gateway_endpoint.zig");
const oauth_session = @import("../auth/oauth_session.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const host_api = @import("../hosts/host.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const stored_login_testing = @import("../auth/stored_login_testing.zig");
const raw_answer_testing = @import("../../gateway/raw_answer_testing.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const vercel_api_origin = "https://api.vercel.com";
/// Test-only: a file holding the current time in milliseconds, so the E2E
/// driver can move `/usage`'s clock. Unset in normal use.
const clock_file_env = "FX_TEST_USAGE_CLOCK_FILE";

/// A host with no home directory, for a dashboard that `host` replaces once
/// the home is known.
pub const unset: usage.Host = .{ .fetch_fn = fetch, .now_fn = now, .io_fn = io, .home = "", .renew_fn = renewFromStore };

/// `home` is the user's home directory; the cache follows `$FX_HOME`.
pub fn host(home: []const u8) usage.Host {
    return .{
        .fetch_fn = fetch,
        .now_fn = now,
        .io_fn = io,
        .home = profile_paths.rootParent(home),
        .fx_dir_name = profile_paths.rootName(),
        .renew_fn = renewFromStore,
    };
}

/// `host` for the WebAssembly terminal, which runs each fetch inside its event
/// loop: while a request waits on the JS host, it pulses `app` so the
/// terminal keeps drawing and reading input. Quitting cancels the request.
pub fn cooperativeHost(comptime App: type, app: *App, home: []const u8) usage.Host {
    const Cooperative = struct {
        fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: usage.Request, cancel: *std.atomic.Value(bool)) usage.FetchError!usage.Response {
            return send(alloc, request, cancel, .{ .ctx = ctx.?, .run = pulse });
        }

        fn pulse(ctx: *anyopaque) anyerror!void {
            const owner: *App = @ptrCast(@alignCast(ctx));
            try owner.cooperativeTransportPulse(owner.screenAgent());
            if (owner.should_exit) return error.Cancelled;
        }
    };
    return .{ .ctx = app, .fetch_fn = Cooperative.fetch, .now_fn = now, .io_fn = io, .home = home };
}

fn io(_: ?*anyopaque) std.Io {
    return io_mod.getIo();
}

/// A newer token for a sign-in the provider refused, which another fx process
/// saved since this one read it: the stored fx login for the same account and
/// team, or the stored Codex or Grok sign-in for the same account. Never
/// refreshes the sign-in. Only a file-backed API key can change after a refusal.
fn renewFromStore(_: ?*anyopaque, alloc: Allocator, renewal: usage.Renewal) ?[]u8 {
    const sign_in: auth_runtime.SharedSignIn = switch (renewal.scope) {
        .member => .{ .source = .fx_login, .team = renewal.team, .account_id = renewal.account_id },
        .codex => .{ .source = .chatgpt_subscription, .account_id = renewal.account_id },
        .grok => .{ .source = .grok_subscription, .account_id = renewal.account_id },
        .google => .{ .source = .google_subscription, .account_id = renewal.account_id },
        .api_key => {
            const name = gateway_endpoint.requestFile() orelse return null;
            return gateway_endpoint.replacement(alloc, name, renewal.rejected) catch null;
        },
    };
    var stored = (auth_runtime.storedReplacement(alloc, sign_in, renewal.rejected) catch return null) orelse {
        debug_trace.logf("usage", "refused sign-in has no newer stored token scope={t}", .{renewal.scope});
        return null;
    };
    defer stored.deinit(alloc);
    debug_trace.logf("usage", "refused sign-in renewed from the store scope={t}", .{renewal.scope});
    return alloc.dupe(u8, stored.token) catch null;
}

/// Room for a credential's display label.
pub const LabelBuffer = [160]u8;

/// The sign-in `/usage` reads with, or null when fx is not signed in to AI
/// Gateway. Borrows from `auth` and `label_buf`.
pub fn credential(auth: *const auth_runtime.Runtime, label_buf: *LabelBuffer) ?usage.Credential {
    const current = auth.gatewayCredential() orelse {
        const selected = auth.selected_credential;
        debug_trace.logf("usage", "no gateway credential: source={s} selected={} needs_refresh={}", .{
            if (auth.credentialSource()) |source| @tagName(source) else "none",
            selected != null,
            if (selected) |c| c.needsRefreshAt(io_mod.milliTimestamp()) else false,
        });
        return null;
    };
    const mapped = fromParts(current.source, current.api_key, current.gateway_team, current.team_slug, current.account, label_buf);
    if (mapped == null) debug_trace.logf("usage", "gateway credential not usable: source={s}", .{@tagName(current.source)});
    return mapped;
}

/// Why `credential` found nothing: a provider token that needs renewing,
/// another provider, or no sign-in at all.
pub fn missingReason(auth: *const auth_runtime.Runtime) usage.Unavailable {
    const source = auth.credentialSource() orelse return .no_gateway_sign_in;
    return unavailableFor(source);
}

/// Why a sign-in with this source has no usage to show.
pub fn unavailableFor(source: credentials.Source) usage.Unavailable {
    return switch (source) {
        .fx_login, .stored_key, .ai_gateway_api_key => .no_gateway_sign_in,
        // Codex and Grok: the token expired; the next message renews it.
        .chatgpt_subscription, .grok_subscription => .refresh_needed,
        .google_subscription => .google_refresh_needed,
        .gemini_api_key => .google_api_key,
        else => .unsupported_provider,
    };
}

/// The same mapping for a credential loaded without the auth runtime, as
/// `fx usage` does. Borrows from `c` and `label_buf`.
pub fn fromCredential(c: credentials.Credential, label_buf: *LabelBuffer) ?usage.Credential {
    return fromParts(c.source, c.token, c.gatewayTeam(), c.team_slug, c.accountId(), label_buf);
}

fn fromParts(
    source: credentials.Source,
    token: ?[]const u8,
    team: ?[]const u8,
    team_slug: ?[]const u8,
    account: ?[]const u8,
    label_buf: *LabelBuffer,
) ?usage.Credential {
    const bearer = token orelse return null;
    const account_id = if (account) |id| (if (id.len > 0) id else null) else null;
    return switch (source) {
        .fx_login => .{
            .scope = .member,
            .bearer = bearer,
            .team = team,
            .subject = account_id orelse team orelse "",
            .account_id = account_id,
            .label = fmt_rt.bufPrint(label_buf, "{s} (fx login)", .{types.displayGatewayTeam(team_slug, team) orelse "no team"}) catch "fx login",
        },
        .stored_key, .ai_gateway_api_key => .{
            .scope = .api_key,
            .bearer = bearer,
            .team = null,
            .subject = bearer,
            .account_id = account_id,
            .label = if (source == .ai_gateway_api_key)
                fmt_rt.bufPrint(label_buf, "API key ({s})", .{credentials.sourceLabel(source)}) catch "API key"
            else
                "API key (stored)",
        },
        .chatgpt_subscription => .{
            .scope = .codex,
            .bearer = bearer,
            .team = null,
            .subject = account_id orelse bearer,
            .account_id = account_id,
            .label = "codex (ChatGPT)",
        },
        .grok_subscription => .{
            .scope = .grok,
            .bearer = bearer,
            .team = null,
            .subject = account_id orelse bearer,
            .account_id = account_id,
            .label = "grok (xAI)",
        },
        .google_subscription => .{
            .scope = .google,
            .bearer = bearer,
            .team = null,
            .subject = account_id orelse bearer,
            .account_id = account_id,
            .label = "Google AI Ultra plan",
        },
        else => null,
    };
}

/// What fx found signed in for each built-in provider. Owns the credentials;
/// free it with `deinit`.
const SignIns = struct {
    found: std.EnumArray(usage.Provider, Found) = .initFill(.not_connected),
    labels: std.EnumArray(usage.Provider, LabelBuffer) = undefined,

    const Found = union(enum) {
        not_connected,
        credential: credentials.Credential,
        unavailable: usage.Unavailable,
    };

    pub fn deinit(self: *SignIns, alloc: Allocator) void {
        for (&self.found.values) |*found| switch (found.*) {
            .credential => |*c| c.deinit(alloc),
            .not_connected, .unavailable => {},
        };
        self.* = .{};
    }

    /// The sign-ins for `usage.Accounts.open`. Borrows from `self` and
    /// `configured`, the configured connections' names.
    pub fn connections(self: *SignIns, configured: []const []const u8) usage.Connections {
        var result: usage.Connections = .{ .configured = configured };
        for (std.enums.values(usage.Provider)) |provider| {
            const sign_in: usage.SignIn = switch (self.found.get(provider)) {
                .not_connected => .not_connected,
                .unavailable => |reason| .{ .unavailable = reason },
                .credential => |c| if (fromCredential(c, self.labels.getPtr(provider))) |mapped|
                    .{ .credential = mapped }
                else
                    .{ .unavailable = unavailableFor(c.source) },
            };
            result.built_in.set(provider, sign_in);
        }
        return result;
    }
};

/// Reads what fx is signed in to for every built-in provider, the way a turn
/// reads a provider's credential, but from storage only: it never refreshes a
/// sign-in, starts a login, or uses the network, and it never changes the
/// active provider. `active`, the credential in use, stands for its own
/// provider. `preferred` is the profile's choice of credential source, and
/// each provider that honors it reads only that source, so the account is
/// the one fx would send with: for the AI Gateway an fx login's team or an
/// API key, never both, and for Google a Google AI Ultra login or a Gemini
/// API key, never both. A sign-in past its refresh deadline is unavailable
/// until a message renews it. Reads files and the secret store, so call it
/// off the input path. Caller owns the result.
fn readSignIns(
    alloc: Allocator,
    secret_store: host_api.SecretStore,
    active: ?credentials.Credential,
    preferred: ?credentials.Source,
    now_ms: i64,
) Allocator.Error!SignIns {
    var sign_ins: SignIns = .{};
    errdefer sign_ins.deinit(alloc);
    for (std.enums.values(usage.Provider)) |provider| {
        const found = try readSignIn(alloc, secret_store, provider, active, preferred);
        sign_ins.found.set(provider, usableAt(alloc, found, now_ms));
    }
    return sign_ins;
}

fn readSignIn(
    alloc: Allocator,
    secret_store: host_api.SecretStore,
    provider: usage.Provider,
    active: ?credentials.Credential,
    preferred: ?credentials.Source,
) Allocator.Error!SignIns.Found {
    const id = providerId(provider);
    const read_file = id == .gateway and gateway_endpoint.requestFile() != null;
    if (active) |current| if (!read_file and current.source != .host_managed and model_provider.authorizesCredential(id, current.source)) {
        return .{ .credential = try current.clone(alloc) };
    };
    const resolution = credentials.resolveForProvider(alloc, oauth_transport.unavailable_provider, secret_store, .stored, id, preferred) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        debug_trace.logf("usage", "stored sign-in read failed provider={t} err={s}", .{ provider, @errorName(err) });
        return .{ .unavailable = unreadable(provider) };
    };
    if (resolution.credential) |c| return .{ .credential = c };
    if (resolution.failure) |failure| return .{ .unavailable = unavailableFor(failure.source) };
    return .not_connected;
}

/// A credential past its refresh deadline reads as unavailable, so fx never
/// sends a token it knows has expired. Takes the credential.
fn usableAt(alloc: Allocator, found: SignIns.Found, now_ms: i64) SignIns.Found {
    var c = switch (found) {
        .credential => |c| c,
        .not_connected, .unavailable => return found,
    };
    if (!c.needsRefreshAt(now_ms)) return found;
    const reason: usage.Unavailable = if (c.source == .google_subscription) .google_refresh_needed else .refresh_needed;
    c.deinit(alloc);
    return .{ .unavailable = reason };
}

/// Why a provider whose sign-in could not be read shows no usage.
fn unreadable(provider: usage.Provider) usage.Unavailable {
    return switch (provider) {
        .gateway => .no_gateway_sign_in,
        .codex, .grok => .refresh_needed,
        .google => .google_refresh_needed,
    };
}

fn providerId(provider: usage.Provider) model_provider.ProviderId {
    return switch (provider) {
        .gateway => .gateway,
        .codex => .codex,
        .grok => .grok,
        .google => .google,
    };
}

const chatgpt_origin = "https://chatgpt.com";

/// `https://chatgpt.com`, or a loopback origin set by E2E tests.
fn chatgptOrigin() []const u8 {
    const override = io_mod.getenv("FX_TEST_CHATGPT_ORIGIN") orelse return chatgpt_origin;
    return if (client.isLoopbackHttpUrl(override)) override else chatgpt_origin;
}

const grok_origin = "https://cli-chat-proxy.grok.com/v1";

/// The Grok CLI proxy, or a loopback origin set by E2E tests.
fn grokOrigin() []const u8 {
    const override = io_mod.getenv("FX_TEST_GROK_ORIGIN") orelse return grok_origin;
    return if (client.isLoopbackHttpUrl(override)) override else grok_origin;
}

fn vercelApiOrigin() []const u8 {
    const issuer = oauth_session.configuredIssuerUrl() catch return vercel_api_origin;
    return if (oauth_session.isLoopbackE2EIssuer(issuer)) issuer else vercel_api_origin;
}

fn fetch(
    _: ?*anyopaque,
    alloc: Allocator,
    request: usage.Request,
    cancel: *std.atomic.Value(bool),
) usage.FetchError!usage.Response {
    return send(alloc, request, cancel, null);
}

/// One usage GET: through fx's HTTP client natively, and through the JS
/// host's `fetch` in WebAssembly, pulsing `pulse` while it waits.
fn send(
    alloc: Allocator,
    request: usage.Request,
    cancel: *std.atomic.Value(bool),
    pulse: ?stream_provider.CooperativePulse,
) usage.FetchError!usage.Response {
    const origin = switch (request.service) {
        .gateway => client.gatewayBaseUrl(),
        .vercel_api => vercelApiOrigin(),
        .chatgpt => chatgptOrigin(),
        .grok => grokOrigin(),
        .google => google_gemini.configuredBaseUrl() catch return error.BadResponse,
    };
    const account: client.UsageAccount = if (request.account_id) |id| switch (request.service) {
        .chatgpt => .{ .chatgpt = id },
        .grok => .{ .grok = id },
        .gateway, .vercel_api, .google => .none,
    } else .none;
    const url = try fmt_rt.allocPrint(alloc, "{s}{s}", .{ origin, request.path });
    defer alloc.free(url);
    const sent = if (comptime host_target.is_wasm)
        client.fetchUsageGetThroughHost(alloc, js_host_stream_provider.transport, request.bearer, request.team, account, url, cancel, pulse)
    else
        client.fetchUsageGet(alloc, request.bearer, request.team, account, url, cancel);
    const result = sent catch |err| switch (err) {
        error.Cancelled => return error.Cancelled,
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("usage", "usage fetch failed service={s} reason={s}", .{
                @tagName(request.service),
                @errorName(err),
            });
            // The size cap is fx's own limit, so classify does not sort it.
            const malformed = err == error.UsageResponseTooLarge or catalog_fetch_failure.classify(err).category == .malformed_response;
            return if (malformed) error.BadResponse else error.Unavailable;
        },
    };
    debug_trace.logf("usage", "usage fetch service={s} status={d}", .{
        @tagName(request.service),
        @backingInt(result.status),
    });
    return .{ .status = @backingInt(result.status), .body = result.body };
}

fn now(_: ?*anyopaque) i64 {
    if (io_mod.getenvAbsolutePath(clock_file_env)) |path| {
        if (readClockFile(path)) |ms| return ms;
    }
    return io_mod.milliTimestamp();
}

fn readClockFile(path: []const u8) ?i64 {
    var buf: [32]u8 = undefined;
    const file_io = io_mod.getIo();
    var file = std.Io.Dir.openFileAbsolute(file_io, path, .{}) catch return null;
    defer file.close(file_io);
    const len = file.readPositionalAll(file_io, &buf, 0) catch return null;
    return std.fmt.parseInt(i64, std.mem.trim(u8, buf[0..len], " \t\r\n"), 10) catch null;
}

test "a refused /usage sign-in renews only to a newer stored token for the same sign-in" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    // Another fx process renewed the login after this one read it.
    try home.store("rotated-token", "team-id", stored_login_testing.far_future_ms);

    const renewed = renewFromStore(null, alloc, .{ .scope = .member, .rejected = "launch-token", .team = "team-id", .account_id = null }).?;
    defer alloc.free(renewed);
    try std.testing.expectEqualStrings("rotated-token", renewed);
    // The store still holds the refused token: nothing newer to send.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .member, .rejected = "rotated-token", .team = "team-id", .account_id = null }) == null);
    // Another team's login is never sent.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .member, .rejected = "launch-token", .team = "team-other", .account_id = null }) == null);
    // An API key has nothing to renew.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .api_key, .rejected = "vck_key", .team = null, .account_id = null }) == null);
}

test "fx login /usage sign-ins propagate account_id and do not collide across accounts on the same team" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try oauth_session.seedLoginForTest(
        alloc,
        null,
        "{\"version\":2,\"issuer\":\"https://vercel.com\",\"client_id\":\"client\"," ++
            "\"access_token\":\"rotated-acct-1\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000," ++
            "\"scope\":\"openid offline_access\",\"token_type\":\"Bearer\",\"team_id\":\"team_1\",\"account_id\":\"acct_test_1\"}",
    );

    const renewed = renewFromStore(null, alloc, .{
        .scope = .member,
        .rejected = "launch-token",
        .team = "team_1",
        .account_id = "acct_test_1",
    }).?;
    defer alloc.free(renewed);
    try std.testing.expectEqualStrings("rotated-acct-1", renewed);
    try std.testing.expect(renewFromStore(null, alloc, .{
        .scope = .member,
        .rejected = "launch-token",
        .team = "team_1",
        .account_id = "acct_test_2",
    }) == null);
    try std.testing.expect(renewFromStore(null, alloc, .{
        .scope = .member,
        .rejected = "launch-token",
        .team = "team_1",
        .account_id = null,
    }) == null);

    var tok_1 = "tok-1".*;
    var tok_2 = "tok-2".*;
    var team = "team_1".*;
    var acct_1 = "acct_test_1".*;
    var acct_2 = "acct_test_2".*;
    var empty_acct = "".*;
    const raw_1: credentials.Credential = .{ .token = &tok_1, .source = .fx_login, .team_id = &team, .account_id = &acct_1 };
    const raw_2: credentials.Credential = .{ .token = &tok_2, .source = .fx_login, .team_id = &team, .account_id = &acct_2 };
    const raw_empty: credentials.Credential = .{ .token = &tok_1, .source = .fx_login, .team_id = &team, .account_id = &empty_acct };

    var buf_1: LabelBuffer = undefined;
    var buf_2: LabelBuffer = undefined;
    var buf_empty: LabelBuffer = undefined;
    const mapped_1 = fromCredential(raw_1, &buf_1).?;
    const mapped_2 = fromCredential(raw_2, &buf_2).?;
    const mapped_empty = fromCredential(raw_empty, &buf_empty).?;
    try std.testing.expectEqualStrings("acct_test_1", mapped_1.account_id.?);
    try std.testing.expectEqualStrings("acct_test_2", mapped_2.account_id.?);
    try std.testing.expect(mapped_empty.account_id == null);
    try std.testing.expectEqualStrings("team_1", mapped_empty.subject);
    try std.testing.expect(!std.mem.eql(
        u8,
        &usage.cache.identityOf(.member, mapped_1.subject, mapped_1.team.?),
        &usage.cache.identityOf(.member, mapped_2.subject, mapped_2.team.?),
    ));

    var sign_ins: SignIns = .{};
    defer sign_ins.deinit(alloc);
    sign_ins.found.set(.gateway, .{ .credential = try raw_1.clone(alloc) });
    const connections = sign_ins.connections(&.{});
    try std.testing.expectEqualStrings("acct_test_1", connections.built_in.get(.gateway).credential.account_id.?);
}

test "a refused ChatGPT or Grok /usage sign-in renews only to a newer stored token for the same account" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    const cases = [_]struct { scope: usage.Scope, file: []const u8 }{
        .{ .scope = .codex, .file = ".fx/chatgpt-auth.json" },
        .{ .scope = .grok, .file = ".fx/grok-auth.json" },
    };
    for (cases) |case| {
        // Another fx process renewed the sign-in after this one read it.
        try home.tmp.dir.writeFile(io_mod.getIo(), .{
            .sub_path = case.file,
            .data = "{\"version\":1,\"access_token\":\"rotated-token\",\"refresh_token\":\"refresh\",\"expires_at_ms\":4102444800000,\"account_id\":\"acct_1\"}",
            .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
        });
        const renewed = renewFromStore(null, alloc, .{ .scope = case.scope, .rejected = "launch-token", .team = null, .account_id = "acct_1" }).?;
        defer alloc.free(renewed);
        try std.testing.expectEqualStrings("rotated-token", renewed);
        // The store still holds the refused token: nothing newer to send.
        try std.testing.expect(renewFromStore(null, alloc, .{ .scope = case.scope, .rejected = "rotated-token", .team = null, .account_id = "acct_1" }) == null);
        // Another account's sign-in is never sent.
        try std.testing.expect(renewFromStore(null, alloc, .{ .scope = case.scope, .rejected = "launch-token", .team = null, .account_id = "acct_other" }) == null);
    }
}

test "the usage label names a login's team only by a valid team name" {
    var bad_buf: LabelBuffer = undefined;
    const bad = fromParts(.fx_login, "token", "team_123", "\x1b]2;title\x07", null, &bad_buf).?;
    try std.testing.expectEqualStrings("team_123 (fx login)", bad.label);
    var good_buf: LabelBuffer = undefined;
    const good = fromParts(.fx_login, "token", "team_123", "vercel-labs", null, &good_buf).?;
    try std.testing.expectEqualStrings("vercel-labs (fx login)", good.label);
    var neither_buf: LabelBuffer = undefined;
    const neither = fromParts(.fx_login, "token", "team 123", "\xe2\x80\xaeslug", null, &neither_buf).?;
    try std.testing.expectEqualStrings("no team (fx login)", neither.label);
}

test "the usage label names the gateway endpoint's key as the endpoint's" {
    var env_buf: LabelBuffer = undefined;
    try std.testing.expectEqualStrings("API key (AI_GATEWAY_API_KEY)", fromParts(.ai_gateway_api_key, "key", null, null, null, &env_buf).?.label);
    defer gateway_endpoint.resetForTest();
    gateway_endpoint.setForTest("http://127.0.0.1:8787", "a.key");
    var endpoint_buf: LabelBuffer = undefined;
    try std.testing.expectEqualStrings("API key (gateway endpoint)", fromParts(credentials.gateway_endpoint_source, "key", null, null, null, &endpoint_buf).?.label);
}

test "a clock file given as a relative path is not read" {
    const env = try raw_answer_testing.Env.install(std.testing.allocator, &.{.{ clock_file_env, "relative-clock" }});
    defer env.deinit();
    const before = io_mod.milliTimestamp();
    try std.testing.expect(now(null) >= before);
}

/// One usage GET to a loopback gateway that sends `answer` once.
fn sendUsageAnswer(answer: []const u8) !usage.Response {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const base = try server.url(alloc, "");
    defer alloc.free(base);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ "FX_GATEWAY_BASE_URL", base }});
    defer env.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const result = send(alloc, .{ .service = .gateway, .path = "/v1/report", .bearer = "usage-key", .team = null }, &cancel, null);
    try server.finish();
    return result;
}

test "a usage answer cut inside its Content-Length reads as a bad response" {
    try std.testing.expectError(error.BadResponse, sendUsageAnswer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 4096\r\nConnection: close\r\n\r\n{\"results\":[]}"));
}

test "a usage answer cut inside a chunk reads as a bad response" {
    try std.testing.expectError(error.BadResponse, sendUsageAnswer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nb\r\n{\"data\":[]}\r\n"));
}

test "a usage GET that gets no answer still reads as unavailable" {
    try std.testing.expectError(error.Unavailable, sendUsageAnswer(""));
}

test "a usage answer larger than the size cap reads as a bad response" {
    const alloc = std.testing.allocator;
    const body_len = 2 * 1024 * 1024;
    const head = try alloc.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body_len});
    defer alloc.free(head);
    const answer = try alloc.alloc(u8, head.len + body_len);
    defer alloc.free(answer);
    @memcpy(answer[0..head.len], head);
    @memset(answer[head.len..], 'x');
    try std.testing.expectError(error.BadResponse, sendUsageAnswer(answer));
}

test "Google subscription maps to scope .google and Gemini API key maps to unavailable .google_api_key" {
    var buf: LabelBuffer = undefined;
    const plan = fromParts(.google_subscription, "ya29.test", null, null, "google-sub-1", &buf).?;
    try std.testing.expectEqual(usage.Scope.google, plan.scope);
    try std.testing.expectEqualStrings("ya29.test", plan.bearer);
    try std.testing.expectEqual(@as(?[]const u8, null), plan.team);
    try std.testing.expectEqualStrings("google-sub-1", plan.subject);
    try std.testing.expectEqualStrings("google-sub-1", plan.account_id.?);
    try std.testing.expectEqualStrings("Google AI Ultra plan", plan.label);

    try std.testing.expect(fromParts(.gemini_api_key, "AIza-test", null, null, null, &buf) == null);
    try std.testing.expectEqual(usage.Unavailable.google_api_key, unavailableFor(.gemini_api_key));
    try std.testing.expectEqual(usage.Unavailable.google_refresh_needed, unavailableFor(.google_subscription));
}

test "a refused Google /usage sign-in renews only to a newer stored token for the same account" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try storeGooglePlan(alloc, "ya29.rotated-token");

    const renewed = renewFromStore(null, alloc, .{
        .scope = .google,
        .rejected = "ya29.launch-token",
        .team = null,
        .account_id = "google_sub_1",
    }).?;
    defer alloc.free(renewed);
    try std.testing.expectEqualStrings("ya29.rotated-token", renewed);
    try std.testing.expect(renewFromStore(null, alloc, .{
        .scope = .google,
        .rejected = "ya29.rotated-token",
        .team = null,
        .account_id = "google_sub_1",
    }) == null);
    try std.testing.expect(renewFromStore(null, alloc, .{
        .scope = .google,
        .rejected = "ya29.launch-token",
        .team = null,
        .account_id = "google_sub_other",
    }) == null);
}

test "a Google usage GET uses FX_TEST_GEMINI_BASE_URL and returns the body" {
    const alloc = std.testing.allocator;
    const json_body = "{\"remainingPercentage\":94.9}";
    const answer = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 28\r\nConnection: close\r\n\r\n" ++ json_body;
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const base = try server.url(alloc, "");
    defer alloc.free(base);
    const env = try raw_answer_testing.Env.install(alloc, &[_][2][]const u8{.{ google_gemini.base_url_env, base }});
    defer env.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const response = try send(alloc, .{
        .service = .google,
        .path = usage.google.path,
        .bearer = "ya29.test",
        .team = null,
        .account_id = "google_sub_1",
    }, &cancel, null);
    defer alloc.free(response.body);
    try server.finish();
    try std.testing.expectEqual(@as(u16, 200), response.status);
    try std.testing.expectEqualStrings(json_body, response.body);
}

fn writeStoredPlan(home: *stored_login_testing.StoredLoginHome, file: []const u8, token: []const u8, account: []const u8, expires_at_ms: i64) !void {
    var buf: [256]u8 = undefined;
    const json = try std.mem.print(&buf, "{{\"version\":1,\"access_token\":\"{s}\",\"refresh_token\":\"refresh\",\"expires_at_ms\":{d},\"account_id\":\"{s}\"}}", .{ token, expires_at_ms, account });
    try home.tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = file,
        .data = json,
        .flags = .{ .permissions = std.Io.File.Permissions.fromMode(0o600) },
    });
}

test "every built-in provider's sign-in is read from storage, and the active one stands for its own provider" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("login-token", "team-id", stored_login_testing.far_future_ms);
    try writeStoredPlan(&home, ".fx/chatgpt-auth.json", "stored-codex-token", "acct_codex", stored_login_testing.far_future_ms);
    // Past its refresh deadline: only a message renews it.
    try writeStoredPlan(&home, ".fx/grok-auth.json", "stale-grok-token", "acct_grok", 1000);

    var active_token = "active-codex-token".*;
    var active_account = "acct_codex".*;
    const active: credentials.Credential = .{ .token = &active_token, .source = .chatgpt_subscription, .account_id = &active_account };
    var sign_ins = try readSignIns(alloc, host_api.unavailable_secret_store, active, null, 1_800_000_000_000);
    defer sign_ins.deinit(alloc);
    const names = [_][]const u8{ "local", "lab" };
    const connections = sign_ins.connections(&names);

    const gateway = connections.built_in.get(.gateway).credential;
    try std.testing.expectEqual(usage.Scope.member, gateway.scope);
    try std.testing.expectEqualStrings("login-token", gateway.bearer);
    try std.testing.expectEqualStrings("team-id", gateway.team.?);
    const codex = connections.built_in.get(.codex).credential;
    try std.testing.expectEqualStrings("active-codex-token", codex.bearer);
    try std.testing.expectEqualStrings("acct_codex", codex.account_id.?);
    try std.testing.expectEqual(usage.SignIn{ .unavailable = .refresh_needed }, connections.built_in.get(.grok));
    try std.testing.expectEqual(usage.SignIn.not_connected, connections.built_in.get(.google));
    try std.testing.expectEqual(@as(usize, 2), connections.configured.len);
}

fn storeGooglePlan(alloc: Allocator, access_token: []const u8) !void {
    const dpop = @import("../auth/dpop.zig");
    const google_oauth = @import("../auth/google_oauth.zig");
    const google_session = @import("../auth/google_session.zig");
    const secret = @import("../auth/secret.zig");

    const now_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
    const seed: [dpop.seed_bytes]u8 = @splat(0x21);
    const kp = try dpop.keyPairFromSeed(seed);
    const dpop_key = try dpop.encodeSecretKeyAlloc(alloc, kp);
    defer secret.zeroAndFree(alloc, dpop_key);
    var mutation = try google_session.beginMutation(alloc);
    defer mutation.deinit(alloc);
    var record = google_session.Record{};
    defer record.deinit(alloc);
    try record.upsertAccount(alloc, .{
        .subject = "google_sub_1",
        .email = "ultra@example.com",
        .client_id = "test-client-id",
        .refresh_token = "1//refresh-token",
        .refresh_token_expires_at_s = now_s + 7 * std.time.s_per_day,
        .access_token = access_token,
        .access_token_expires_at_s = now_s + 3600,
        .dpop_private_key = dpop_key,
        .granted_scopes = &.{google_oauth.required_scope},
    }, true);
    try mutation.save(alloc, record);
}

test "a preferred Gemini API key is the Google account even when a Google AI Ultra login is stored" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try storeGooglePlan(alloc, "ya29.ultra-token");
    try home.map.put("GEMINI_API_KEY", "AIza-env-key");

    var sign_ins = try readSignIns(alloc, host_api.unavailable_secret_store, null, .gemini_api_key, io_mod.milliTimestamp());
    defer sign_ins.deinit(alloc);
    const connections = sign_ins.connections(&.{});
    try std.testing.expectEqual(usage.SignIn{ .unavailable = .google_api_key }, connections.built_in.get(.google));
}

test "a preferred Google AI Ultra login never falls back to a Gemini API key" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.map.put("GEMINI_API_KEY", "AIza-env-key");

    var sign_ins = try readSignIns(alloc, host_api.unavailable_secret_store, null, .google_subscription, io_mod.milliTimestamp());
    defer sign_ins.deinit(alloc);
    const connections = sign_ins.connections(&.{});
    try std.testing.expectEqual(usage.SignIn.not_connected, connections.built_in.get(.google));
}

test "a Gemini API key is connected but has no plan to read, and an API key is the Gateway account alone" {
    const alloc = std.testing.allocator;
    var home: stored_login_testing.StoredLoginHome = undefined;
    try home.install(alloc);
    defer home.deinit();
    try home.store("login-token", "team-id", stored_login_testing.far_future_ms);
    try home.map.put("GEMINI_API_KEY", "gemini-key");
    try home.map.put("AI_GATEWAY_API_KEY", "vck_env_key");

    var sign_ins = try readSignIns(alloc, host_api.unavailable_secret_store, null, .ai_gateway_api_key, 1_800_000_000_000);
    defer sign_ins.deinit(alloc);
    const connections = sign_ins.connections(&.{});
    try std.testing.expectEqual(usage.SignIn{ .unavailable = .google_api_key }, connections.built_in.get(.google));
    const gateway = connections.built_in.get(.gateway).credential;
    try std.testing.expectEqual(usage.Scope.api_key, gateway.scope);
    try std.testing.expectEqualStrings("vck_env_key", gateway.bearer);
    try std.testing.expectEqual(usage.SignIn.not_connected, connections.built_in.get(.codex));
}
