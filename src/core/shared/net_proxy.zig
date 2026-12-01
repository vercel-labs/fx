//! Outbound HTTP proxy for every `std.http.Client` fx makes. It reads the
//! proxy variables once per process and sends a request straight to a host
//! that `NO_PROXY` names or that is loopback.
//!
//! Plain HTTP goes through std's own proxy support: the client's
//! `http_proxy` sends each request in absolute form with the
//! Proxy-Authorization header. HTTPS never does. Zig 0.17.1's
//! `std.http.Client.connectProxied` sends its CONNECT without
//! Proxy-Authorization, never starts TLS on the tunnel, and after a refused
//! CONNECT sends the request in plain text to the proxy. So fx opens the
//! tunnel itself (`tunnel`), hands its socket to std through
//! `net_connect.tunnel_host`, and std runs TLS to the real host on it.
//! Clients never get an `https_proxy`, so a request that skips `open` goes
//! direct and is never sent in plain text. Zig tracks the std defects in
//! https://codeberg.org/ziglang/zig/issues/35294.

const std = @import("std");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");
const tls_roots = @import("tls_roots.zig");
const net_connect = @import("net_connect.zig");
const ipv6_loopback = @import("ipv6_loopback.zig");

const HostName = std.Io.net.HostName;
const Protocol = std.http.Client.Protocol;
const Connection = std.http.Client.Connection;

/// The longest proxy URL read. A longer one is ignored and traced.
pub const max_proxy_url_bytes = 2048;
/// The longest NO_PROXY value kept. The rest is ignored and traced.
pub const max_no_proxy_bytes = 4096;

/// One proxy, held in fixed buffers so its slices stay valid for the process.
pub const Route = struct {
    proxy: std.http.Client.Proxy = undefined,
    host_buf: [HostName.max_len]u8 = undefined,
    authorization_buf: [std.http.Client.basic_authorization.max_value_len]u8 = undefined,
    set: bool = false,
};

pub const Settings = struct {
    http: Route = .{},
    https: Route = .{},
    no_proxy_buf: [max_no_proxy_bytes]u8 = undefined,
    no_proxy_len: usize = 0,
    loaded: bool = false,
};

pub const Lookup = *const fn (name: []const u8) ?[]const u8;

/// The lowercase name wins over the uppercase one, as curl does. A specific
/// variable wins over `all_proxy`, and an empty value is unset.
const http_names = [_][]const u8{ "http_proxy", "HTTP_PROXY", "all_proxy", "ALL_PROXY" };
const https_names = [_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" };
const no_proxy_names = [_][]const u8{ "no_proxy", "NO_PROXY" };

const trace_scope = "proxy";

const Found = struct { name: []const u8, value: []const u8 };

fn firstSet(lookup: Lookup, names: []const []const u8) ?Found {
    for (names) |name| {
        const raw = lookup(name) orelse continue;
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len == 0) continue;
        return .{ .name = name, .value = value };
    }
    return null;
}

const Parsed = union(enum) {
    ok,
    unsupported_scheme: []const u8,
    invalid,
};

/// Fills `route` from a proxy URL. A value with no scheme is http, as curl
/// reads it. Only the scheme and the host and credentials that std needs are
/// kept, and no part of the URL is ever traced.
fn parseInto(route: *Route, value: []const u8) Parsed {
    var url_buf: [max_proxy_url_bytes]u8 = undefined;
    const url = if (std.mem.find(u8, value, "://") != null)
        value
    else
        std.mem.print(&url_buf, "http://{s}", .{value}) catch return .invalid;
    const uri = std.Uri.parse(url) catch return .invalid;
    const protocol = Protocol.fromUri(uri) orelse return .{ .unsupported_scheme = uri.scheme };
    // TLS to the proxy itself would need TLS inside TLS for an HTTPS request,
    // which std cannot do.
    if (protocol == .tls) return .{ .unsupported_scheme = uri.scheme };
    var host_tmp: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_tmp) catch return .invalid;
    @memcpy(route.host_buf[0..host.bytes.len], host.bytes);
    const authorization: ?[]const u8 = if (uri.user != null or uri.password != null)
        basicAuthorization(uri, &route.authorization_buf) orelse return .invalid
    else
        null;
    route.proxy = .{
        .protocol = protocol,
        .host = .{ .bytes = route.host_buf[0..host.bytes.len] },
        .authorization = authorization,
        .port = uri.port orelse defaultPort(protocol),
        // std's CONNECT never sends Proxy-Authorization; the absolute-form
        // request does. HTTPS uses `tunnel`, never this.
        .supports_connect = false,
    };
    return .ok;
}

const basic = std.http.Client.basic_authorization;

/// The `Basic` value for the URL's user and password, decoded first:
/// `u%40x:p%3A` sends `u@x:p:`. std's own helper sends them still encoded.
/// Null when either part is longer than 255 bytes.
fn basicAuthorization(uri: std.Uri, out: *[basic.max_value_len]u8) ?[]const u8 {
    var user_buf: [basic.max_user_len]u8 = undefined;
    var password_buf: [basic.max_password_len]u8 = undefined;
    const user = (uri.user orelse std.Uri.Component.empty).toRaw(&user_buf) catch return null;
    const password = (uri.password orelse std.Uri.Component.empty).toRaw(&password_buf) catch return null;
    // `toRaw` returns a part with no `%` as it is, at any length.
    if (user.len > basic.max_user_len or password.len > basic.max_password_len) return null;
    var pair_buf: [basic.max_user_len + 1 + basic.max_password_len]u8 = undefined;
    const pair = std.mem.print(&pair_buf, "{s}:{s}", .{ user, password }) catch return null;
    return std.mem.print(out, "Basic {b64}", .{pair}) catch null;
}

fn defaultPort(protocol: Protocol) u16 {
    return switch (protocol) {
        .plain => 80,
        .tls => 443,
    };
}

fn loadRoute(route: *Route, lookup: Lookup, names: []const []const u8) void {
    route.set = false;
    const found = firstSet(lookup, names) orelse return;
    switch (parseInto(route, found.value)) {
        .ok => route.set = true,
        .unsupported_scheme => |scheme| debug_trace.logf(trace_scope, "event=proxy_ignored variable={s} reason=unsupported_scheme scheme={s}", .{ found.name, scheme }),
        .invalid => debug_trace.logf(trace_scope, "event=proxy_ignored variable={s} reason=invalid_url", .{found.name}),
    }
}

/// Reads the proxy variables into `settings`. Pure apart from `lookup`.
pub fn loadFrom(target: *Settings, lookup: Lookup) void {
    loadRoute(&target.http, lookup, &http_names);
    loadRoute(&target.https, lookup, &https_names);
    target.no_proxy_len = 0;
    if (firstSet(lookup, &no_proxy_names)) |found| {
        const kept = @min(found.value.len, target.no_proxy_buf.len);
        @memcpy(target.no_proxy_buf[0..kept], found.value[0..kept]);
        target.no_proxy_len = kept;
        if (kept < found.value.len) {
            debug_trace.logf(trace_scope, "event=no_proxy_truncated variable={s} kept_bytes={d}", .{ found.name, kept });
        }
    }
    target.loaded = true;
}

/// The startup note for a proxy variable fx does not use, such as a socks5 or
/// https:// proxy or a URL that does not parse, or null when there is none.
/// It names the variable and scheme, never the URL, which can hold a
/// password. The caller owns the text.
pub fn ignoredProxyNote(alloc: std.mem.Allocator, lookup: Lookup) std.mem.Allocator.Error!?[]u8 {
    var first: ?Found = null;
    var scheme: ?[]const u8 = null;
    for ([_][]const []const u8{ &https_names, &http_names }) |names| {
        const found = firstSet(lookup, names) orelse continue;
        if (first) |seen| if (std.mem.eql(u8, seen.name, found.name)) continue;
        var route: Route = .{};
        switch (parseInto(&route, found.value)) {
            .ok => continue,
            .unsupported_scheme => |s| scheme = s,
            .invalid => scheme = null,
        }
        first = found;
        break;
    }
    const found = first orelse return null;
    if (scheme) |s| return try alloc.print(
        "{s} names a {s} proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.",
        .{ found.name, s },
    );
    return try alloc.print(
        "{s} is not a valid proxy URL, so fx connects directly.",
        .{found.name},
    );
}

var settings_lock: std.Io.Mutex = .init;
var settings: Settings = .{};

/// The process settings, read from the environment on first use.
pub fn current() *Settings {
    const io = io_mod.getIo();
    settings_lock.lockUncancelable(io);
    defer settings_lock.unlock(io);
    if (!settings.loaded) loadFrom(&settings, io_mod.getenv);
    return &settings;
}

/// A client with the environment's plain-HTTP proxy set. Use it for every
/// `std.http.Client` fx makes, and send its requests with `open`, which
/// tunnels HTTPS. `https_proxy` stays null: std's own CONNECT path is unsafe
/// (see the top of this file).
pub fn newClient(alloc: std.mem.Allocator) std.http.Client {
    const s = current();
    return .{
        .allocator = alloc,
        .io = io_mod.getIo(),
        .http_proxy = if (s.http.set) &s.http.proxy else null,
    };
}

/// The proxy for each scheme, for a client that another module holds.
/// `https` is always null, for the reason `newClient` gives.
pub const Proxies = struct {
    http: ?*std.http.Client.Proxy,
    https: ?*std.http.Client.Proxy = null,
};

pub fn proxies() Proxies {
    const s = current();
    return .{ .http = if (s.http.set) &s.http.proxy else null };
}

fn ipv4Loopback(host: []const u8) bool {
    var parts = std.mem.splitScalar(u8, host, '.');
    const first = parts.next() orelse return false;
    if (!std.mem.eql(u8, first, "127")) return false;
    var count: usize = 1;
    while (parts.next()) |part| : (count += 1) {
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
    }
    return count == 4;
}

/// `localhost`, `127.0.0.0/8`, and `::1`. These go direct with or without
/// `NO_PROXY`.
pub fn isLoopback(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "::1") or
        ipv4Loopback(host);
}

/// Whether a request to `host` goes direct because of `no_proxy` or because
/// the host is loopback. An entry matches the host exactly or as a domain
/// suffix, with or without a leading dot. `*` matches every host. Ports and
/// CIDR ranges are not supported, so such an entry matches nothing.
pub fn bypasses(no_proxy: ?[]const u8, host_text: []const u8) bool {
    const host = std.mem.trim(u8, host_text, "[]");
    if (isLoopback(host)) return true;
    const list = no_proxy orelse return false;
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (std.mem.findAny(u8, entry, "/:") != null) continue;
        const domain = std.mem.trimStart(u8, entry, ".");
        if (domain.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, domain)) return true;
        if (host.len > domain.len and host[host.len - domain.len - 1] == '.' and
            std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain)) return true;
    }
    return false;
}

fn noProxy(s: *const Settings) ?[]const u8 {
    if (s.no_proxy_len == 0) return null;
    return s.no_proxy_buf[0..s.no_proxy_len];
}

/// Whether a plain-HTTP request from `client` to `host` must skip the
/// client's proxy.
fn plainNeedsDirect(client: *const std.http.Client, host: []const u8) bool {
    return client.http_proxy != null and bypasses(noProxy(current()), host);
}

/// The proxy an HTTPS request to `host` tunnels through, or null to connect
/// directly.
fn tunnelRoute(host: []const u8) ?*const Route {
    const s = current();
    if (!s.https.set or bypasses(noProxy(s), host)) return null;
    return &s.https;
}

/// A plain-HTTP connection to `host:port` that skips the client's proxy.
fn connectPlainDirect(client: *std.http.Client, host: HostName, port: u16) std.http.Client.ConnectTcpError!*Connection {
    return client.connectTcp(host, port, .plain);
}

/// How a proxy answered fx's CONNECT.
pub const TunnelError = error{
    /// The proxy wants other credentials (407): those in the proxy URL are
    /// wrong or missing. Retrying cannot help.
    ProxyAuthenticationRequired,
    /// The proxy refused the tunnel or broke off: another status, a reply
    /// that is not HTTP, or a closed connection.
    ProxyConnectFailed,
};

pub const OpenError = std.http.Client.RequestError || TunnelError;
pub const ConnectError = std.http.Client.ConnectError || TunnelError;

/// Connects to `host:port`: through a tunnel for HTTPS when a proxy is set,
/// direct for a host that bypasses the proxy, and otherwise with the
/// client's own `connect`.
pub fn connect(client: *std.http.Client, host: HostName, port: u16, protocol: Protocol) ConnectError!*Connection {
    switch (protocol) {
        .plain => if (plainNeedsDirect(client, host.bytes)) return connectPlainDirect(client, host, port),
        .tls => if (tunnelRoute(host.bytes)) |route| return tunnel(client, route, host, port),
    }
    return client.connect(host, port, protocol);
}

/// Opens a request, as `std.http.Client.request` does, on a connection that
/// follows the proxy rules of `connect`. A direct request goes through
/// `ipv6_loopback.request`, so plain http to `[::1]` still opens.
pub fn open(
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) OpenError!std.http.Client.Request {
    if (options.connection != null) return ipv6_loopback.request(client, method, uri, options);
    const protocol = Protocol.fromUri(uri) orelse return ipv6_loopback.request(client, method, uri, options);
    var host_buf: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_buf) catch return ipv6_loopback.request(client, method, uri, options);
    const port = uri.port orelse defaultPort(protocol);
    const connection = switch (protocol) {
        .plain => if (plainNeedsDirect(client, host.bytes)) try connectPlainDirect(client, host, port) else null,
        .tls => if (tunnelRoute(host.bytes)) |route| try tunnel(client, route, host, port) else null,
    } orelse return ipv6_loopback.request(client, method, uri, options);
    var through = options;
    through.connection = connection;
    return client.request(method, uri, through) catch |err| {
        client.connection_pool.release(connection, client.io);
        return err;
    };
}

/// The trusted roots std's TLS connection needs before it is made. The
/// callers load them for the request first; this covers one that did not.
fn ensureRoots(client: *std.http.Client, host: HostName) std.http.Client.RequestError!void {
    const uri: std.Uri = .{ .scheme = "https", .host = .{ .raw = host.bytes } };
    tls_roots.prepareClient(client, uri) catch |err| return switch (err) {
        error.Canceled => error.Canceled,
        error.CertificateBundleLoadFailure, error.SslCertFileUnusable => error.CertificateBundleLoadFailure,
    };
}

/// The longest CONNECT reply head read. A proxy that sends more is refused.
const max_reply_head_bytes = 8192;

/// A TLS connection to `host:port` through the proxy in `route`. A pooled
/// connection to the same host is reused. Otherwise fx connects to the
/// proxy, sends CONNECT with the route's Proxy-Authorization, reads the reply
/// head and not one byte past it, and hands the socket to std, which runs TLS
/// to `host` on it and checks its certificate as on a direct connection.
fn tunnel(client: *std.http.Client, route: *const Route, host: HostName, port: u16) ConnectError!*Connection {
    const io = client.io;
    if (try client.connection_pool.findConnection(io, .{ .host = host, .port = port, .protocol = .tls })) |pooled| return pooled;
    if (comptime !net_connect.tunnels_supported) {
        debug_trace.logf(trace_scope, "event=tunnel result=unsupported_platform", .{});
        return error.ProxyConnectFailed;
    }
    try ensureRoots(client, host);

    const proxy = &route.proxy;
    const stream = try proxy.host.connect(io, proxy.port, .{ .mode = .stream });
    var handed_off = false;
    defer if (!handed_off) stream.close(io);

    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writeConnect(&writer.interface, host.bytes, port, proxy.authorization) catch {
        traceTunnel(proxy, host, port, "send_failed", null);
        return error.ProxyConnectFailed;
    };
    // One byte at a time, so the read stops at the end of the head and every
    // later byte stays on the socket for TLS.
    var read_buf: [1]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var head_buf: [max_reply_head_bytes]u8 = undefined;
    const head = readReplyHead(&reader.interface, &head_buf) catch |err| {
        traceTunnel(proxy, host, port, @errorName(err), null);
        return error.ProxyConnectFailed;
    };
    const status = replyStatus(head) orelse {
        traceTunnel(proxy, host, port, "malformed_reply", null);
        return error.ProxyConnectFailed;
    };
    switch (status) {
        200...299 => {},
        407 => {
            traceTunnel(proxy, host, port, "auth_required", status);
            return error.ProxyAuthenticationRequired;
        },
        else => {
            traceTunnel(proxy, host, port, "refused", status);
            return error.ProxyConnectFailed;
        },
    }

    const token = net_connect.putTunnel(io, stream.socket) catch {
        traceTunnel(proxy, host, port, "too_many_tunnels", status);
        return error.ProxyConnectFailed;
    };
    handed_off = true;
    // Closes the socket when std found a pooled connection and never took it.
    defer net_connect.dropTunnel(io, token);
    const connection = client.connectTcpOptions(.{
        .host = .{ .bytes = net_connect.tunnel_host },
        .port = token,
        .protocol = .tls,
        .proxied_host = host,
        .proxied_port = port,
    }) catch |err| {
        traceTunnel(proxy, host, port, @errorName(err), status);
        return err;
    };
    traceTunnel(proxy, host, port, "ok", status);
    return connection;
}

/// One line per tunnel. It names the proxy and target, never the
/// credentials.
fn traceTunnel(proxy: *const std.http.Client.Proxy, host: HostName, port: u16, result: []const u8, status: ?u16) void {
    debug_trace.logf(trace_scope, "event=tunnel result={s} status={?d} proxy={s}:{d} target={s}:{d}", .{
        result, status, proxy.host.bytes, proxy.port, host.bytes, port,
    });
}

/// Writes the CONNECT request for `host:port`, with `authorization` as its
/// Proxy-Authorization when the proxy URL has credentials.
fn writeConnect(w: *std.Io.Writer, host: []const u8, port: u16, authorization: ?[]const u8) std.Io.Writer.Error!void {
    const bracket = std.mem.findScalar(u8, host, ':') != null;
    const open_b: []const u8 = if (bracket) "[" else "";
    const close_b: []const u8 = if (bracket) "]" else "";
    try w.print("CONNECT {s}{s}{s}:{d} HTTP/1.1\r\nHost: {s}{s}{s}:{d}\r\n", .{ open_b, host, close_b, port, open_b, host, close_b, port });
    if (authorization) |value| try w.print("Proxy-Authorization: {s}\r\n", .{value});
    try w.writeAll("\r\n");
    try w.flush();
}

const ReadHeadError = error{ ReplyHeadTooLong, ProxyClosed, ReadFailed };

/// Reads a reply head into `buf` up to and including its blank line, and
/// nothing after it.
fn readReplyHead(r: *std.Io.Reader, buf: []u8) ReadHeadError![]const u8 {
    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.ReplyHeadTooLong;
        buf[len] = r.takeByte() catch |err| return switch (err) {
            error.EndOfStream => error.ProxyClosed,
            error.ReadFailed => error.ReadFailed,
        };
        len += 1;
        if (len >= 4 and std.mem.eql(u8, buf[len - 4 .. len], "\r\n\r\n")) return buf[0..len];
    }
}

/// The status code of a reply head's status line, such as 200 in
/// `HTTP/1.1 200 Connection established`, or null when it is not one.
fn replyStatus(head: []const u8) ?u16 {
    const line_end = std.mem.find(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    if (!std.mem.startsWith(u8, line, "HTTP/1.")) return null;
    var parts = std.mem.tokenizeScalar(u8, line, ' ');
    _ = parts.next();
    const code = parts.next() orelse return null;
    if (code.len != 3) return null;
    return std.fmt.parseInt(u16, code, 10) catch null;
}

const FakeEnv = struct {
    var pairs: []const [2][]const u8 = &.{};

    fn get(name: []const u8) ?[]const u8 {
        for (pairs) |pair| {
            if (std.mem.eql(u8, pair[0], name)) return pair[1];
        }
        return null;
    }
};

test "proxy variables: the lowercase name wins, and all_proxy is the fallback" {
    FakeEnv.pairs = &.{
        .{ "HTTPS_PROXY", "http://upper.test:1" },
        .{ "https_proxy", "http://lower.test:2" },
        .{ "all_proxy", "http://all.test:3" },
    };
    var s: Settings = .{};
    loadFrom(&s, FakeEnv.get);
    try std.testing.expect(s.https.set);
    try std.testing.expectEqualStrings("lower.test", s.https.proxy.host.bytes);
    try std.testing.expectEqual(@as(u16, 2), s.https.proxy.port);
    try std.testing.expect(s.http.set);
    try std.testing.expectEqualStrings("all.test", s.http.proxy.host.bytes);
}

test "proxy variables: an empty value is unset and the next name is read" {
    FakeEnv.pairs = &.{
        .{ "https_proxy", "" },
        .{ "HTTPS_PROXY", "http://upper.test:9" },
    };
    var s: Settings = .{};
    loadFrom(&s, FakeEnv.get);
    try std.testing.expect(s.https.set);
    try std.testing.expectEqualStrings("upper.test", s.https.proxy.host.bytes);
    try std.testing.expect(!s.http.set);
}

test "proxy variables: a socks5 proxy is not used and no fallback is taken" {
    FakeEnv.pairs = &.{
        .{ "HTTPS_PROXY", "socks5://user:secret@socks.test:1080" },
        .{ "all_proxy", "http://all.test:3" },
    };
    var s: Settings = .{};
    loadFrom(&s, FakeEnv.get);
    try std.testing.expect(!s.https.set);
    try std.testing.expect(s.http.set);
}

test "proxy URL: a proxy with no scheme is an http proxy on its port" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "proxy.corp:3128") == .ok);
    try std.testing.expectEqual(Protocol.plain, route.proxy.protocol);
    try std.testing.expectEqualStrings("proxy.corp", route.proxy.host.bytes);
    try std.testing.expectEqual(@as(u16, 3128), route.proxy.port);
    try std.testing.expect(route.proxy.authorization == null);
}

test "proxy URL: credentials become the Basic authorization and stay out of the host" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "http://user:secret@proxy.corp:8080") == .ok);
    try std.testing.expectEqualStrings("proxy.corp", route.proxy.host.bytes);
    try std.testing.expectEqual(@as(u16, 8080), route.proxy.port);
    try std.testing.expectEqualStrings("Basic dXNlcjpzZWNyZXQ=", route.proxy.authorization.?);
    try std.testing.expect(std.mem.find(u8, route.proxy.host.bytes, "secret") == null);
}

test "proxy URL: percent-encoded credentials are decoded before the Basic value" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "http://u%40x:p%3Ass%2F%25@proxy.corp:8080") == .ok);
    // base64("u@x:p:ss/%")
    try std.testing.expectEqualStrings("Basic dUB4OnA6c3MvJQ==", route.proxy.authorization.?);
    try std.testing.expectEqualStrings("proxy.corp", route.proxy.host.bytes);
}

test "proxy URL: a user name longer than Basic allows is not used" {
    var url_buf: [400]u8 = undefined;
    var route: Route = .{};
    const longest = try std.mem.print(&url_buf, "http://{s}:p@proxy.corp:8080", .{@as([255]u8, @splat('u'))});
    try std.testing.expect(parseInto(&route, longest) == .ok);
    const too_long = try std.mem.print(&url_buf, "http://{s}:p@proxy.corp:8080", .{@as([256]u8, @splat('u'))});
    try std.testing.expect(parseInto(&route, too_long) == .invalid);
}

test "proxy URL: an unsupported scheme is reported by name and not parsed" {
    var route: Route = .{};
    switch (parseInto(&route, "socks5://user:secret@socks.test:1080")) {
        .unsupported_scheme => |scheme| try std.testing.expectEqualStrings("socks5", scheme),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(!route.set);
}

test "NO_PROXY: an entry matches the host exactly or as a domain suffix" {
    const list = "example.com, .corp.test,10.0.0.0/8,proxy.test:8080";
    try std.testing.expect(bypasses(list, "example.com"));
    try std.testing.expect(bypasses(list, "API.Example.COM"));
    try std.testing.expect(bypasses(list, "api.example.com"));
    try std.testing.expect(bypasses(list, "a.corp.test"));
    try std.testing.expect(bypasses(list, "corp.test"));
    try std.testing.expect(!bypasses(list, "notexample.com"));
    try std.testing.expect(!bypasses(list, "example.com.evil.test"));
}

test "NO_PROXY: CIDR and port entries match nothing, and * matches every host" {
    const list = "10.0.0.0/8,proxy.test:8080";
    try std.testing.expect(!bypasses(list, "10.1.2.3"));
    try std.testing.expect(!bypasses(list, "proxy.test"));
    try std.testing.expect(bypasses("*", "anything.test"));
    try std.testing.expect(!bypasses(null, "example.com"));
}

test "loopback hosts go direct with or without NO_PROXY" {
    try std.testing.expect(bypasses(null, "localhost"));
    try std.testing.expect(bypasses("example.com", "LocalHost"));
    try std.testing.expect(bypasses(null, "127.0.0.1"));
    try std.testing.expect(bypasses(null, "127.255.0.9"));
    try std.testing.expect(bypasses(null, "::1"));
    try std.testing.expect(bypasses(null, "[::1]"));
    try std.testing.expect(!bypasses(null, "128.0.0.1"));
    try std.testing.expect(!bypasses(null, "127.0.0"));
    try std.testing.expect(!bypasses(null, "10.0.0.1"));
    try std.testing.expect(!bypasses("example.com", "localhost.example.org"));
}

test "proxy URL: an https:// proxy is not used, because std cannot run TLS inside TLS" {
    var route: Route = .{};
    switch (parseInto(&route, "https://user:secret@proxy.corp:443")) {
        .unsupported_scheme => |scheme| try std.testing.expectEqualStrings("https", scheme),
        else => return error.TestUnexpectedResult,
    }
}

test "proxy URL: plain HTTP uses std's absolute-form request, never std's CONNECT" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "http://user:secret@proxy.corp:8080") == .ok);
    try std.testing.expect(!route.proxy.supports_connect);
}

test "CONNECT head: credentials go only in Proxy-Authorization, and none are sent without them" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeConnect(&w, "api.example.com", 443, "Basic dXNlcjpzZWNyZXQ=");
    try std.testing.expectEqualStrings(
        "CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\nProxy-Authorization: Basic dXNlcjpzZWNyZXQ=\r\n\r\n",
        w.buffered(),
    );
    w = .fixed(&buf);
    try writeConnect(&w, "api.example.com", 8443, null);
    try std.testing.expectEqualStrings("CONNECT api.example.com:8443 HTTP/1.1\r\nHost: api.example.com:8443\r\n\r\n", w.buffered());
}

test "CONNECT head: an IPv6 target is bracketed" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeConnect(&w, "2001:db8::1", 443, null);
    try std.testing.expectEqualStrings("CONNECT [2001:db8::1]:443 HTTP/1.1\r\nHost: [2001:db8::1]:443\r\n\r\n", w.buffered());
}

test "CONNECT reply: the head is read up to its blank line and the next bytes stay unread" {
    var r: std.Io.Reader = .fixed("HTTP/1.1 200 Connection established\r\nVia: p\r\n\r\n\x16\x03\x01rest");
    var buf: [max_reply_head_bytes]u8 = undefined;
    const head = try readReplyHead(&r, &buf);
    try std.testing.expectEqualStrings("HTTP/1.1 200 Connection established\r\nVia: p\r\n\r\n", head);
    try std.testing.expectEqualStrings("\x16\x03\x01rest", r.buffered());
}

test "CONNECT reply: a head with no blank line within the limit, or a closed connection, fails" {
    var long: [64]u8 = @splat('a');
    var r: std.Io.Reader = .fixed(&long);
    var small: [32]u8 = undefined;
    try std.testing.expectError(error.ReplyHeadTooLong, readReplyHead(&r, &small));
    var closed: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\n");
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.ProxyClosed, readReplyHead(&closed, &buf));
}

test "CONNECT reply: the status code is read from the status line only" {
    try std.testing.expectEqual(@as(?u16, 200), replyStatus("HTTP/1.1 200 Connection established\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, 407), replyStatus("HTTP/1.0 407 Proxy Authentication Required\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, 502), replyStatus("HTTP/1.1 502\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("SSH-2.0-OpenSSH\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 2000 OK\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 abc\r\n\r\n"));
}

test "ignored proxy note: names the variable and scheme, never the URL or credentials" {
    FakeEnv.pairs = &.{.{ "HTTPS_PROXY", "socks5://user:secret@socks.test:1080" }};
    const note = (try ignoredProxyNote(std.testing.allocator, FakeEnv.get)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expectEqualStrings("HTTPS_PROXY names a socks5 proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.", note);
    try std.testing.expect(std.mem.find(u8, note, "secret") == null);
    try std.testing.expect(std.mem.find(u8, note, "socks.test") == null);
}

test "ignored proxy note: one note for all_proxy, none for a usable proxy, and one for a bad URL" {
    FakeEnv.pairs = &.{.{ "ALL_PROXY", "https://proxy.test:443" }};
    const all = (try ignoredProxyNote(std.testing.allocator, FakeEnv.get)).?;
    defer std.testing.allocator.free(all);
    try std.testing.expect(std.mem.startsWith(u8, all, "ALL_PROXY names a https proxy"));

    FakeEnv.pairs = &.{.{ "HTTPS_PROXY", "http://user:secret@proxy.test:8080" }};
    try std.testing.expect((try ignoredProxyNote(std.testing.allocator, FakeEnv.get)) == null);

    FakeEnv.pairs = &.{.{ "http_proxy", "http://[bad" }};
    const bad = (try ignoredProxyNote(std.testing.allocator, FakeEnv.get)).?;
    defer std.testing.allocator.free(bad);
    try std.testing.expectEqualStrings("http_proxy is not a valid proxy URL, so fx connects directly.", bad);
}
