//! fx's side of the usage module: HTTP through the gateway client, or the
//! JS host's `fetch` in WebAssembly, the clock, and which sign-in `/usage`
//! reads with.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const usage = @import("../../usage/usage.zig");
const client = @import("../../gateway/client.zig");
const js_host_stream_provider = @import("../../gateway/js_host_stream_provider.zig");
const catalog_fetch_failure = @import("../../gateway/catalog_fetch_failure.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const host_target = @import("../hosts/target.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const oauth_session = @import("../auth/oauth_session.zig");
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
/// saved since this one read it: the stored fx login for the same team, or
/// the stored Codex or Grok sign-in for the same account, or the key the
/// gateway endpoint's key file holds now. Never refreshes the sign-in; any
/// other API key has nothing to renew.
fn renewFromStore(_: ?*anyopaque, alloc: Allocator, renewal: usage.Renewal) ?[]u8 {
    const sign_in: auth_runtime.SharedSignIn = switch (renewal.scope) {
        .member => .{ .source = .fx_login, .team = renewal.team, .route = .public },
        .codex => .{ .source = .chatgpt_subscription, .account_id = renewal.account_id, .route = .public },
        .grok => .{ .source = .grok_subscription, .account_id = renewal.account_id, .route = .public },
        .api_key => return switch (renewal.gateway) {
            .endpoint => |base| renewEndpointKey(alloc, base, renewal.rejected),
            .public => null,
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

/// The key the gateway endpoint's key file holds now, when it differs from
/// the refused one and the settings still name the address the fetch went
/// to. Allocated with `alloc`.
fn renewEndpointKey(alloc: Allocator, base: types.gateway_route.Url, rejected: []const u8) ?[]u8 {
    var stored = (credentials.loadStoredSource(alloc, .gateway_endpoint) catch |err| {
        debug_trace.logf("usage", "gateway endpoint key not read err={s}", .{@errorName(err)});
        return null;
    }) orelse return null;
    defer stored.deinit(alloc);
    const at_same_address = switch (stored.gatewayRoute()) {
        .endpoint => |endpoint| std.mem.eql(u8, endpoint.base.bytes[0..endpoint.base.len], base.bytes[0..base.len]),
        .public, .unavailable => false,
    };
    if (!at_same_address) {
        debug_trace.logf("usage", "gateway endpoint key not renewed reason=address_changed", .{});
        return null;
    }
    if (std.mem.eql(u8, stored.token, rejected)) {
        debug_trace.logf("usage", "gateway endpoint key not renewed reason=unchanged", .{});
        return null;
    }
    debug_trace.logf("usage", "refused gateway endpoint key renewed from its key file", .{});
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
    const mapped = fromParts(current.source, current.route, current.api_key, current.gateway_team, current.team_slug, current.account, label_buf);
    if (mapped == null) debug_trace.logf("usage", "gateway credential not usable: source={s}", .{@tagName(current.source)});
    return mapped;
}

/// Why `credential` found nothing: a provider token that needs renewing,
/// another provider, or no sign-in at all.
pub fn missingReason(auth: *const auth_runtime.Runtime) usage.Unavailable {
    const source = auth.credentialSource() orelse return .no_gateway_sign_in;
    return switch (source) {
        .fx_login, .stored_key, .ai_gateway_api_key, .gateway_endpoint => .no_gateway_sign_in,
        // Codex and Grok: the token expired; the next message renews it.
        .chatgpt_subscription, .grok_subscription => .refresh_needed,
        else => .unsupported_provider,
    };
}

/// The same mapping for a credential loaded without the auth runtime, as
/// `fx usage` does. Borrows from `c` and `label_buf`.
pub fn fromCredential(c: credentials.Credential, label_buf: *LabelBuffer) ?usage.Credential {
    return fromParts(c.source, c.gatewayRoute(), c.token, c.gatewayTeam(), c.team_slug, c.account_id, label_buf);
}

fn fromParts(
    source: credentials.Source,
    route: types.GatewayRoute,
    token: ?[]const u8,
    team: ?[]const u8,
    team_slug: ?[]const u8,
    account: ?[]const u8,
    label_buf: *LabelBuffer,
) ?usage.Credential {
    const bearer = token orelse return null;
    const gateway: usage.Gateway = switch (route) {
        .public => .public,
        .endpoint => |endpoint| .{ .endpoint = endpoint.base },
        // A selected gateway with no usable address reads no usage at all.
        .unavailable => return null,
    };
    return switch (source) {
        .fx_login => .{
            .scope = .member,
            .bearer = bearer,
            .team = team,
            .subject = account orelse team orelse "",
            .label = fmt_rt.bufPrint(label_buf, "{s} (fx login)", .{types.displayGatewayTeam(team_slug, team) orelse "no team"}) catch "fx login",
            .gateway = gateway,
        },
        // Only an endpoint route reaches here: the agreement check below.
        .gateway_endpoint => if (gateway == .endpoint) .{
            .scope = .api_key,
            .bearer = bearer,
            .team = null,
            .subject = bearer,
            .label = "API key (gateway endpoint)",
            .gateway = gateway,
        } else null,
        .stored_key, .ai_gateway_api_key => if (gateway != .public) null else .{
            .scope = .api_key,
            .bearer = bearer,
            .team = null,
            .subject = bearer,
            .label = if (source == .ai_gateway_api_key) "API key (AI_GATEWAY_API_KEY)" else "API key (stored)",
            .gateway = gateway,
        },
        .chatgpt_subscription => .{
            .scope = .codex,
            .bearer = bearer,
            .team = null,
            .subject = account orelse bearer,
            .account_id = account,
            .label = "codex (ChatGPT)",
            .gateway = .public,
        },
        .grok_subscription => .{
            .scope = .grok,
            .bearer = bearer,
            .team = null,
            .subject = account orelse bearer,
            .account_id = account,
            .label = "grok (xAI)",
            .gateway = .public,
        },
        else => null,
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
    var gateway_base_buf: [types.gateway_route.max_url_bytes]u8 = undefined;
    const origin = switch (request.service) {
        .gateway => |*gateway| switch (gateway.*) {
            .public => client.gatewayBaseUrl(),
            .endpoint => |*base| base.copyTo(&gateway_base_buf),
        },
        .vercel_api => vercelApiOrigin(),
        .chatgpt => chatgptOrigin(),
        .grok => grokOrigin(),
    };
    const account: client.UsageAccount = if (request.account_id) |id| switch (request.service) {
        .chatgpt => .{ .chatgpt = id },
        .grok => .{ .grok = id },
        .gateway, .vercel_api => .none,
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

    const renewed = renewFromStore(null, alloc, .{ .scope = .member, .rejected = "launch-token", .team = "team-id", .account_id = null, .gateway = .public }).?;
    defer alloc.free(renewed);
    try std.testing.expectEqualStrings("rotated-token", renewed);
    // The store still holds the refused token: nothing newer to send.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .member, .rejected = "rotated-token", .team = "team-id", .account_id = null, .gateway = .public }) == null);
    // Another team's login is never sent.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .member, .rejected = "launch-token", .team = "team-other", .account_id = null, .gateway = .public }) == null);
    // An API key has nothing to renew.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .api_key, .rejected = "vck_key", .team = null, .account_id = null, .gateway = .public }) == null);
}

test "a refused /usage gateway endpoint key renews from its key file only at the same address" {
    if (comptime !@import("../gateway_endpoint/key_file.zig").supported) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".fx");
    try tmp.dir.setPermissions(std.testing.io, .fromMode(0o700));
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("HOME", home);
    io_mod.setEnvironMap(&map);
    defer io_mod.resetEnvironForTest();
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = ".fx/settings.json", .data = "{\"credential_source\":\"gateway_endpoint\",\"gateway_endpoint\":{\"base_url\":\"http://127.0.0.1:8787\",\"key_file\":\"a.key\"}}" });
    const key_file = try tmp.dir.createFile(io_mod.getIo(), ".fx/a.key", .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
    try key_file.writeStreamingAll(io_mod.getIo(), "vck_new\n");
    key_file.close(io_mod.getIo());

    const here: usage.Gateway = .{ .endpoint = try types.gateway_route.Url.init("http://127.0.0.1:8787") };
    const renewed = renewFromStore(null, alloc, .{ .scope = .api_key, .rejected = "vck_old", .team = null, .account_id = null, .gateway = here }).?;
    defer alloc.free(renewed);
    try std.testing.expectEqualStrings("vck_new", renewed);
    // The key file still holds the refused key.
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .api_key, .rejected = "vck_new", .team = null, .account_id = null, .gateway = here }) == null);
    // The fetch went to another address than the settings name now.
    const elsewhere: usage.Gateway = .{ .endpoint = try types.gateway_route.Url.init("http://127.0.0.1:8788") };
    try std.testing.expect(renewFromStore(null, alloc, .{ .scope = .api_key, .rejected = "vck_old", .team = null, .account_id = null, .gateway = elsewhere }) == null);
}

test "the usage label names a login's team only by a valid team name" {
    var bad_buf: LabelBuffer = undefined;
    const bad = fromParts(.fx_login, .public, "token", "team_123", "\x1b]2;title\x07", null, &bad_buf).?;
    try std.testing.expectEqualStrings("team_123 (fx login)", bad.label);
    var good_buf: LabelBuffer = undefined;
    const good = fromParts(.fx_login, .public, "token", "team_123", "vercel-labs", null, &good_buf).?;
    try std.testing.expectEqualStrings("vercel-labs (fx login)", good.label);
    var neither_buf: LabelBuffer = undefined;
    const neither = fromParts(.fx_login, .public, "token", "team 123", "\xe2\x80\xaeslug", null, &neither_buf).?;
    try std.testing.expectEqualStrings("no team (fx login)", neither.label);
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
    const result = send(alloc, .{ .service = .{ .gateway = .public }, .path = "/v1/report", .bearer = "usage-key", .team = null }, &cancel, null);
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

test "usage goes to the gateway its request names" {
    const alloc = std.testing.allocator;
    var fixture = try client.TestModelCatalogFixture.init();
    defer fixture.deinit();
    try fixture.start();
    try std.testing.expect(fixture.waitForAcceptStart(5000));
    var map = std.process.Environ.Map.init(alloc);
    defer map.deinit();
    try map.put("FX_GATEWAY_BASE_URL", "http://127.0.0.1:9");
    io_mod.setEnvironMap(&map);
    defer io_mod.resetEnvironForTest();
    var cancel = std.atomic.Value(bool).init(false);

    // The same key on the public route follows today's rules: the override.
    try std.testing.expectError(error.Unavailable, send(alloc, .{
        .service = .{ .gateway = .public },
        .path = "/v1/report",
        .bearer = "endpoint-key",
        .team = null,
    }, &cancel, null));
    try std.testing.expect(fixture.requestLine() == null);

    var base_buf: [64]u8 = undefined;
    const response = try send(alloc, .{
        .service = .{ .gateway = .{ .endpoint = try types.gateway_route.Url.init(try fixture.baseUrl(&base_buf)) } },
        .path = "/v1/report",
        .bearer = "endpoint-key",
        .team = null,
    }, &cancel, null);
    defer alloc.free(response.body);
    try std.testing.expect(std.mem.startsWith(u8, fixture.requestLine().?, "GET /v1/report "));
    try std.testing.expectEqualStrings("Bearer endpoint-key", fixture.capturedHeaderValue("authorization").?);
}

test "a selected gateway with no usable address reads no usage" {
    var buf: LabelBuffer = undefined;
    try std.testing.expect(fromParts(.gateway_endpoint, .unavailable, "key", null, null, null, &buf) == null);
    const endpoint: types.GatewayRoute = .{ .endpoint = try types.gateway_route.resolve("http://127.0.0.1:8787", .{}) };
    const mapped = fromParts(.gateway_endpoint, endpoint, "key", null, null, null, &buf).?;
    var base_buf: [types.gateway_route.max_url_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("http://127.0.0.1:8787", mapped.gateway.endpoint.copyTo(&base_buf));
}

test "a gateway endpoint key reads usage from its own address under its own label" {
    var buf: LabelBuffer = undefined;
    const endpoint: types.GatewayRoute = .{ .endpoint = try types.gateway_route.resolve("http://127.0.0.1:8787", .{}) };
    const mapped = fromParts(.gateway_endpoint, endpoint, "key", null, null, null, &buf).?;
    try std.testing.expectEqualStrings("API key (gateway endpoint)", mapped.label);
    try std.testing.expect(mapped.gateway == .endpoint);
    // A source and route that disagree read nothing.
    try std.testing.expect(fromParts(.gateway_endpoint, .public, "key", null, null, null, &buf) == null);
    try std.testing.expect(fromParts(.ai_gateway_api_key, endpoint, "key", null, null, null, &buf) == null);
}
