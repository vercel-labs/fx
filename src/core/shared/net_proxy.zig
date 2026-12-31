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
const fmt_rt = @import("fmt_rt.zig");
const url_authority = @import("url_authority.zig");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const signal_storm = @import("testing_signal_storm.zig");
const debug_trace = @import("debug_trace.zig");
const input_loop_guard = @import("input_loop_guard.zig");
const tls_roots = @import("tls_roots.zig");
const net_connect = @import("net_connect.zig");
const poll_once = @import("poll_once.zig");
const ipv6_loopback = @import("ipv6_loopback.zig");
const close_latch = @import("close_latch.zig");

const HostName = std.Io.net.HostName;
const Protocol = std.http.Client.Protocol;
const Connection = std.http.Client.Connection;

/// The longest proxy URL read. A longer one is ignored and traced.
const max_proxy_url_bytes = 2048;
/// The longest NO_PROXY value kept. The rest is ignored and traced.
const max_no_proxy_bytes = 4096;

/// One proxy, held in fixed buffers so its slices stay valid for the process.
const Route = struct {
    proxy: std.http.Client.Proxy = undefined,
    host_buf: [HostName.max_len]u8 = undefined,
    authorization_buf: [std.http.Client.basic_authorization.max_value_len]u8 = undefined,
    set: bool = false,
};

const Settings = struct {
    http: Route = .{},
    https: Route = .{},
    no_proxy_buf: [max_no_proxy_bytes]u8 = undefined,
    no_proxy_len: usize = 0,
    loaded: bool = false,
};

const Lookup = *const fn (name: []const u8) ?[]const u8;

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
    if (value.len > max_proxy_url_bytes) return .invalid;
    var url_buf: [max_proxy_url_bytes]u8 = undefined;
    const url = if (std.mem.find(u8, value, "://") != null)
        value
    else
        fmt_rt.bufPrint(&url_buf, "http://{s}", .{value}) catch return .invalid;
    // A bracketed host and an explicit port follow one rule, shared with the
    // rest of fx: a port is digits, and `userinfo@` is not a port.
    if (url_authority.bracketedAuthorityIsBad(url)) return .invalid;
    const uri = std.Uri.parse(url) catch return .invalid;
    const protocol = Protocol.fromUri(uri) orelse return .{ .unsupported_scheme = uri.scheme };
    if (url_authority.authorityPortIsBad(url)) return .invalid;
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
    const pair = fmt_rt.bufPrint(&pair_buf, "{s}:{s}", .{ user, password }) catch return null;
    const prefix = "Basic ";
    const encoder = comptime std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
    const encoded_len = encoder.calcSize(pair.len);
    if (prefix.len + encoded_len > out.len) return null;
    @memcpy(out[0..prefix.len], prefix);
    const encoded = encoder.encode(out[prefix.len..], pair);
    return out[0 .. prefix.len + encoded.len];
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

/// How many bytes of the NO_PROXY value `list` fit in `limit` bytes as whole
/// entries. A cut inside an entry would make a new one: `corp.example.com`
/// cut to `corp.ex` sends every host under `corp.ex` direct.
fn wholeEntriesLen(list: []const u8, limit: usize) usize {
    if (list.len <= limit) return list.len;
    return std.mem.findScalarLast(u8, list[0 .. limit + 1], ',') orelse 0;
}

/// Reads the proxy variables into `settings`. Pure apart from `lookup`.
fn loadFrom(target: *Settings, lookup: Lookup) void {
    loadRoute(&target.http, lookup, &http_names);
    loadRoute(&target.https, lookup, &https_names);
    target.no_proxy_len = 0;
    if (firstSet(lookup, &no_proxy_names)) |found| {
        const kept = wholeEntriesLen(found.value, target.no_proxy_buf.len);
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
    if (scheme) |s| return try fmt_rt.allocPrint(
        alloc,
        "{s} names a {s} proxy, which fx does not support, so fx connects directly. Use an http:// proxy URL.",
        .{ found.name, s },
    );
    return try fmt_rt.allocPrint(
        alloc,
        "{s} is not a valid proxy URL, so fx connects directly.",
        .{found.name},
    );
}

var settings_lock: std.Io.Mutex = .init;
var settings: Settings = .{};

/// The process settings, read from the environment on first use.
fn current() *Settings {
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
const Proxies = struct {
    http: ?*std.http.Client.Proxy,
    https: ?*std.http.Client.Proxy = null,
};

pub fn proxies() Proxies {
    const s = current();
    return .{ .http = if (s.http.set) &s.http.proxy else null };
}

/// Whether `open` sends `uri` through a configured proxy.
pub fn uses(uri: std.Uri) bool {
    const protocol = Protocol.fromUri(uri) orelse return false;
    var host_buf: [HostName.max_len]u8 = undefined;
    const host = (HostName.fromUri(uri, &host_buf) catch return false).bytes;
    const s = current();
    return (if (protocol == .tls) s.https.set else s.http.set) and !bypasses(noProxy(s), host);
}

/// Whether `text` is one or more ASCII digits: what `std.fmt.parseInt` takes
/// beyond the number itself, such as a sign or a separator, is not.
fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn ipv4Loopback(host: []const u8) bool {
    var parts = std.mem.splitScalar(u8, host, '.');
    const first = parts.next() orelse return false;
    if (!std.mem.eql(u8, first, "127")) return false;
    var count: usize = 1;
    while (parts.next()) |part| : (count += 1) {
        if (!allDigits(part)) return false;
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
    }
    return count == 4;
}

/// `localhost`, `127.0.0.0/8`, and `::1`. These go direct with or without
/// `NO_PROXY`.
fn isLoopback(host: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "::1") or
        ipv4Loopback(host);
}

/// Whether a request to `host` goes direct because of `no_proxy` or because
/// the host is loopback. An entry matches the host exactly or as a domain
/// suffix, with or without a leading dot. `*` matches every host. Ports and
/// CIDR ranges are not supported, so such an entry matches nothing.
fn bypasses(no_proxy: ?[]const u8, host_text: []const u8) bool {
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
const TunnelError = error{
    /// The proxy wants other credentials (407): those in the proxy URL are
    /// wrong or missing. Retrying cannot help.
    ProxyAuthenticationRequired,
    /// The proxy refused the tunnel or broke off: another status, a reply
    /// that is not HTTP, or a closed connection.
    ProxyConnectFailed,
};

pub const OpenError = std.http.Client.RequestError || TunnelError || error{InvalidHttpHeader};
const ConnectError = std.http.Client.ConnectError || TunnelError;

fn isHeaderNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

fn isHeaderNameSendable(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!isHeaderNameChar(c)) return false;
    }
    return true;
}

fn isHeaderValueSendable(value: []const u8) bool {
    for (value) |c| {
        if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    }
    return true;
}

/// Reports whether every header in `options` can be serialized safely onto an
/// HTTP/1.1 head without CRLF or control-byte injection. Keep in sync with
/// `src/mcp/protocol/http_headers.zig` `sendable` (RFC 9110 sections 5.5/5.6.2).
pub fn headersAreSendable(options: std.http.Client.RequestOptions) bool {
    inline for (@typeInfo(@TypeOf(options.headers)).@"struct".field_names) |field_name| {
        switch (@field(options.headers, field_name)) {
            .override => |value| if (!isHeaderValueSendable(value)) return false,
            else => {},
        }
    }
    for (options.extra_headers) |header| {
        if (!isHeaderNameSendable(header.name) or !isHeaderValueSendable(header.value)) return false;
    }
    for (options.privileged_headers) |header| {
        if (!isHeaderNameSendable(header.name) or !isHeaderValueSendable(header.value)) return false;
    }
    return true;
}

/// Connects to `host:port`: through a tunnel for HTTPS when a proxy is set,
/// direct for a host that bypasses the proxy, and otherwise with the
/// client's own `connect`.
pub fn connect(client: *std.http.Client, host: HostName, port: u16, protocol: Protocol) ConnectError!*Connection {
    // A connection opened ahead of its request, as the pool warms one, holds
    // as a request does (`open`).
    close_latch.holdWhileClosing("connection");
    switch (protocol) {
        .plain => if (plainNeedsDirect(client, host.bytes)) return connectPlainDirect(client, host, port),
        .tls => if (tunnelRoute(host.bytes)) |route| return tunnel(client, route, host, port),
    }
    return client.connect(host, port, protocol);
}

/// Opens a request, as `std.http.Client.request` does, on a connection that
/// follows the proxy rules of `connect`. A direct request goes through
/// `ipv6_loopback.request`, so plain http to `[::1]` still opens.
///
/// Every request fx sends opens here, a kept connection's too: each model
/// request of every agent and provider, the safety reviewer's, and the MCP
/// servers' and sign-in's around them (`scripts/check-request-door-boundary.sh`). So
/// once a close saved the turns, no request leaves: each holds here until
/// the closer ends fx (`tests/tla/recovery/HeadlessClose.tla`
/// NoStepAfterClose). A request whose open runs on a job of its own holds on
/// that job, and fx ends long before its caller's setup deadline.
pub fn open(
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) OpenError!std.http.Client.Request {
    if (!headersAreSendable(options)) return error.InvalidHttpHeader;
    input_loop_guard.noteBlockingWork(.request_open);
    close_latch.holdWhileClosing("request");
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
    return tunnelWithin(client, route, host, port, connect_reply_timeout);
}

/// How long fx waits for a proxy to answer its CONNECT. A proxy that takes
/// the connection and never answers fails the tunnel after this, as a
/// network error that the caller may retry.
const connect_reply_timeout: std.Io.Duration = .fromSeconds(30);

/// `tunnel`, waiting at most `reply_timeout` for the CONNECT reply.
fn tunnelWithin(client: *std.http.Client, route: *const Route, host: HostName, port: u16, reply_timeout: std.Io.Duration) ConnectError!*Connection {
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

    const status = exchangeConnect(io, stream, host.bytes, port, proxy.authorization, reply_timeout) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.SendFailed => {
            traceTunnel(proxy, host, port, "send_failed", null);
            return error.ProxyConnectFailed;
        },
        error.MalformedReply => {
            traceTunnel(proxy, host, port, "malformed_reply", null);
            return error.ProxyConnectFailed;
        },
        else => {
            traceTunnel(proxy, host, port, @errorName(err), null);
            return error.ProxyConnectFailed;
        },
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
    try fmt_rt.print(w, "CONNECT {s}{s}{s}:{d} HTTP/1.1\r\nHost: {s}{s}{s}:{d}\r\n", .{ open_b, host, close_b, port, open_b, host, close_b, port });
    if (authorization) |value| try fmt_rt.print(w, "Proxy-Authorization: {s}\r\n", .{value});
    try w.writeAll("\r\n");
    try w.flush();
}

const ExchangeError = error{ SendFailed, MalformedReply } || ReadHeadError;

/// Sends CONNECT for `host:port` on `stream` and returns the status of the
/// proxy's reply. std's socket reads have no deadline, so each read first
/// waits for a byte in `ByteWait`: the exchange fails `timeout` after it
/// starts, and ends with `error.Canceled` soon after its task is canceled.
fn exchangeConnect(
    io: std.Io,
    stream: std.Io.net.Stream,
    host: []const u8,
    port: u16,
    authorization: ?[]const u8,
    timeout: std.Io.Duration,
) ExchangeError!u16 {
    const wait: ByteWait = .{ .io = io, .fd = stream.socket.handle, .started = .now(io, .awake), .timeout = timeout };
    // A new connection's send buffer is empty, and the head is far smaller,
    // so this write does not wait on the proxy.
    var write_buf: [512]u8 = undefined;
    var writer = stream.writer(io, &write_buf);
    writeConnect(&writer.interface, host, port, authorization) catch {
        if (writer.err) |err| if (err == error.Canceled) return error.Canceled;
        return error.SendFailed;
    };
    // One byte at a time, so the read stops at the end of the head and every
    // later byte stays on the socket for TLS.
    var read_buf: [1]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var head_buf: [max_reply_head_bytes]u8 = undefined;
    const head = readReplyHead(&reader.interface, &head_buf, wait) catch |err| {
        if (reader.err) |read_err| if (read_err == error.Canceled) return error.Canceled;
        return err;
    };
    return replyStatus(head) orelse error.MalformedReply;
}

/// Waits until the proxy's socket has a byte to read, in slices of
/// `net_connect.cancel_check_ms` with a cancel check after each.
const ByteWait = struct {
    io: std.Io,
    fd: std.posix.fd_t,
    started: std.Io.Clock.Timestamp,
    timeout: std.Io.Duration,

    const Error = error{ ReplyTimedOut, ReadFailed } || std.Io.Cancelable;

    fn wait(w: ByteWait) Error!void {
        const timeout_ms = w.timeout.toMilliseconds();
        while (true) {
            try w.io.checkCancel();
            const waited_ms = w.started.untilNow(w.io).raw.toMilliseconds();
            if (waited_ms >= timeout_ms) return error.ReplyTimedOut;
            const slice_ms = @min(net_connect.cancel_check_ms, timeout_ms - waited_ms);
            var fds = [_]std.posix.pollfd{.{ .fd = w.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            // A hang-up or error also wakes poll; the read after it fails.
            // `pollOnce` hands a signal back, so a storm of them cannot hold
            // this wait past its deadline (RULES.md D10).
            switch (poll_once.pollOnce(&fds, slice_ms) catch return error.ReadFailed) {
                .ready => return,
                .timed_out, .interrupted => {},
            }
        }
    }
};

const ReadHeadError = error{ ReplyHeadTooLong, ProxyClosed, ReadFailed } || ByteWait.Error;

/// Reads a reply head into `buf` up to and including its blank line, and
/// nothing after it. With `wait`, each byte waits there first, so the read
/// ends by its deadline; a reader that never blocks needs none.
fn readReplyHead(r: *std.Io.Reader, buf: []u8, wait: ?ByteWait) ReadHeadError![]const u8 {
    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.ReplyHeadTooLong;
        if (r.bufferedLen() == 0) if (wait) |w| try w.wait();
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
    // `HTTP/1.x` then one space then the code, as RFC 9112 writes a status
    // line: `HTTP/1.junk` and a doubled space are not one.
    if (line.len < 12) return null;
    if (!std.mem.eql(u8, line[0..7], "HTTP/1.")) return null;
    if (!std.ascii.isDigit(line[7])) return null;
    if (line[8] != ' ') return null;
    if (line.len > 12 and line[12] != ' ') return null;
    const code = line[9..12];
    // Three digits make a status, and a status starts at 100: `099`, `+20`,
    // and `2_0` are three bytes that are not one.
    if (code.len != 3) return null;
    for (code) |byte| if (!std.ascii.isDigit(byte)) return null;
    const status = std.fmt.parseInt(u16, code, 10) catch return null;
    return if (status >= 100) status else null;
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

test "proxy URL: credentials with no port are a proxy on its default port" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "http://user:secret@proxy.corp") == .ok);
    try std.testing.expectEqualStrings("proxy.corp", route.proxy.host.bytes);
    try std.testing.expectEqual(@as(u16, 80), route.proxy.port);
    var bare: Route = .{};
    try std.testing.expect(parseInto(&bare, "user:secret@proxy.corp") == .ok);
    try std.testing.expectEqualStrings("proxy.corp", bare.proxy.host.bytes);
}

test "proxy URL: a bad port is refused wherever the rest of the URL puts a bracket" {
    var route: Route = .{};
    try std.testing.expect(parseInto(&route, "http://proxy.corp:+80/?q=://[") == .invalid);
    try std.testing.expect(parseInto(&route, "http://proxy.corp:8_0/://[") == .invalid);
    try std.testing.expect(parseInto(&route, "http://user:secret@proxy.corp:8_0/") == .invalid);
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

test "NO_PROXY: a value past its limit keeps only whole entries" {
    try std.testing.expectEqual(@as(usize, 3), wholeEntriesLen("abc", 5));
    try std.testing.expectEqual(@as(usize, 5), wholeEntriesLen("ab,cd,ef", 5));
    try std.testing.expectEqual(@as(usize, 2), wholeEntriesLen("ab,cdef", 5));
    try std.testing.expectEqual(@as(usize, 0), wholeEntriesLen("abcdef", 5));

    // The limit falls inside `internal.corp.example.com`. Cut there, the
    // entry would read `internal.co` and send every host under it direct.
    var value: [max_no_proxy_bytes + 64]u8 = undefined;
    const filler_len = max_no_proxy_bytes - 12;
    @memset(value[0..filler_len], 'a');
    const tail = ",internal.corp.example.com,10.0.0.0/8";
    @memcpy(value[filler_len..][0..tail.len], tail);
    const pairs = [_][2][]const u8{.{ "NO_PROXY", value[0 .. filler_len + tail.len] }};
    FakeEnv.pairs = &pairs;
    var s: Settings = .{};
    loadFrom(&s, FakeEnv.get);
    try std.testing.expectEqual(filler_len, s.no_proxy_len);
    try std.testing.expect(!bypasses(noProxy(&s), "build.internal.co"));
}

test "NO_PROXY: a cut inside a port or a CIDR range keeps whole entries" {
    // 8 bytes of `10.0.0.0/8` hold the address but not its range.
    try std.testing.expectEqual(@as(usize, 0), wholeEntriesLen("10.0.0.0/8", 8));
    try std.testing.expect(!bypasses("10.0.0.0/8", "10.1.2.3"));
    // A cut inside `proxy.test:8080` keeps `proxy.test` as nothing at all: a
    // port entry matches nothing, and the address alone is a different rule.
    try std.testing.expectEqual(@as(usize, 0), wholeEntriesLen("proxy.test:8080", 10));
    // A leading comma makes an empty first entry, and the entries after it stay whole.
    try std.testing.expectEqual(@as(usize, 0), wholeEntriesLen(",first", 3));
    try std.testing.expectEqual(@as(usize, 2), wholeEntriesLen(",a,b", 3));
    try std.testing.expect(bypasses(",a", "a"));
    try std.testing.expect(!bypasses(",a", "b"));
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

/// The most bytes of an input that `fuzzProxyUrl` reads. A saved input past it
/// reads as empty.
const proxy_url_buffer_bytes = max_proxy_url_bytes + 64;

fn fuzzProxyUrl(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [proxy_url_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const value = buffer[0..len];
    var route: Route = .{};
    switch (parseInto(&route, value)) {
        .ok => {
            // A URL that parses names a host and a plain proxy, and keeps its
            // parts inside the route's own buffers.
            try std.testing.expect(value.len <= max_proxy_url_bytes);
            try std.testing.expect(route.proxy.host.bytes.len > 0);
            try std.testing.expectEqual(Protocol.plain, route.proxy.protocol);
            const host_start = @intFromPtr(&route.host_buf);
            try std.testing.expect(@intFromPtr(route.proxy.host.bytes.ptr) >= host_start);
            try std.testing.expect(@intFromPtr(route.proxy.host.bytes.ptr) + route.proxy.host.bytes.len <= host_start + route.host_buf.len);
            if (route.proxy.authorization) |authorization| {
                try std.testing.expect(std.mem.startsWith(u8, authorization, "Basic "));
                const start = @intFromPtr(&route.authorization_buf);
                try std.testing.expect(@intFromPtr(authorization.ptr) >= start);
                try std.testing.expect(@intFromPtr(authorization.ptr) + authorization.len <= start + route.authorization_buf.len);
            }
        },
        // A refused URL is the other allowed outcome.
        .invalid => {},
        .unsupported_scheme => |scheme| try std.testing.expect(scheme.len > 0),
    }
}

test "a proxy URL parses into a route or is refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzProxyUrl, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "http://proxy.example.com:8080",
            "socks5://user:p%40ss@proxy.example.com:1080",
            "https://proxy.example.com:8443",
            "http://[::1]:8080",
            "proxy.example.com:3128",
            "",
            "http://",
            "http://user:pa:ss@proxy.example.com:8080/",
        }) ++ @import("fuzz_corpus").proxy_url.*),
    });
}

test "every saved input of the proxy_url fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").proxy_url, proxy_url_buffer_bytes);
}

/// The most bytes of an input that `fuzzProxyNoProxy` reads. A saved input past it
/// reads as empty.
const proxy_no_proxy_buffer_bytes = max_no_proxy_bytes + 64;

fn fuzzProxyNoProxy(_: void, smith: *std.testing.Smith) anyerror!void {
    var list_buffer: [proxy_no_proxy_buffer_bytes]u8 = undefined;
    const list_len: usize = @intCast(smith.slice(&list_buffer));
    var host_buffer: [64]u8 = undefined;
    const host_len: usize = @intCast(smith.slice(&host_buffer));
    const list = list_buffer[0..list_len];
    const host = host_buffer[0..host_len];

    const kept = wholeEntriesLen(list, max_no_proxy_bytes);
    // A value that fits is kept whole; one that does not is cut after a comma,
    // never inside an entry: the comma itself is not kept.
    try std.testing.expect(kept <= @min(list.len, max_no_proxy_bytes));
    try std.testing.expect(kept == list.len or kept == 0 or list[kept] == ',');
    // Cutting entries can only lose bypass rules, never add one.
    if (bypasses(list[0..kept], host)) try std.testing.expect(bypasses(list, host));
    // A host bypasses because it is loopback, because an entry names it or a
    // parent domain of it, or because of `*`.
    if (bypasses(list, host)) {
        const trimmed = std.mem.trim(u8, host, "[]");
        try std.testing.expect(isLoopback(trimmed) or namedBy(list, trimmed));
    }
}

/// Whether `list` holds an entry that names `host`, as `bypasses` reads one:
/// `*`, or the host itself or a parent domain of it.
fn namedBy(list: []const u8, host: []const u8) bool {
    var entries = std.mem.splitScalar(u8, list, ',');
    while (entries.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (std.mem.findAny(u8, entry, "/:") != null) continue;
        const domain = std.mem.trimStart(u8, entry, ".");
        if (domain.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(host, domain)) return true;
        if (host.len > domain.len and std.ascii.endsWithIgnoreCase(host, domain) and host[host.len - domain.len - 1] == '.') return true;
    }
    return false;
}

test "a NO_PROXY value cuts only at a comma and never adds a bypass on fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    // Each list with no host, a host under a listed domain, a loopback name, and a bracketed address.
    const tails: []const []const fuzz_seed.Read = &.{ &.{}, &.{.{ .bytes = "api.example.com" }}, &.{.{ .bytes = "localhost" }}, &.{.{ .bytes = "[::1]" }} };
    const seeds = fuzz_seed.slicesThen(.{
        "example.com,.internal.example.com",
        "localhost,127.0.0.1,::1",
        "*",
        "proxy.test:8080,10.0.0.0/8",
        "",
        ",,,",
        ".example.com",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzProxyNoProxy, &seeds);
    try std.testing.fuzz({}, fuzzProxyNoProxy, .{ .corpus = &(seeds ++ @import("fuzz_corpus").proxy_no_proxy.*) });
}

test "every saved input of the proxy_no_proxy fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").proxy_no_proxy, proxy_no_proxy_buffer_bytes);
}

/// The most bytes of an input that `fuzzProxyConnectReply` reads. A saved input past it
/// reads as empty.
const proxy_connect_reply_buffer_bytes = max_reply_head_bytes + 64;

fn fuzzProxyConnectReply(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [proxy_connect_reply_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const bytes = buffer[0..len];
    var reader: std.Io.Reader = .fixed(bytes);
    var head_buffer: [256]u8 = undefined;
    const head = readReplyHead(&reader, &head_buffer, null) catch return;
    // A head that reads ends at its blank line, and nothing after it is read.
    try std.testing.expect(std.mem.endsWith(u8, head, "\r\n\r\n"));
    try std.testing.expectEqual(bytes.len - head.len, reader.bufferedLen());
    // The status is either a three-digit code or nothing at all.
    if (replyStatus(head)) |status| try std.testing.expect(status >= 100 and status <= 999);
}

test "a CONNECT reply head is read to its blank line or refused on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzProxyConnectReply, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "HTTP/1.1 200 Connection established\r\n\r\n",
            "HTTP/1.0 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic\r\n\r\n\x16\x03\x01",
            "HTTP/1.1 502\r\n\r\n",
            "SSH-2.0-OpenSSH_9.0\r\n\r\n",
            "HTTP/1.1 200 OK\r\n",
            "",
        }) ++ @import("fuzz_corpus").proxy_connect_reply.*),
    });
}

test "every saved input of the proxy_connect_reply fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").proxy_connect_reply, proxy_connect_reply_buffer_bytes);
}

test "CONNECT head: the credentials go only in Proxy-Authorization, and none are sent without them" {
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

test "proxy URL: one longer than max_proxy_url_bytes is not used" {
    var url: [max_proxy_url_bytes + 1]u8 = @splat('a');
    const prefix = "http://127.0.0.1:9/";
    @memcpy(url[0..prefix.len], prefix);
    for ([_]usize{ max_proxy_url_bytes, max_proxy_url_bytes + 1 }, [_]bool{ true, false }) |len, used| {
        const pairs = [_][2][]const u8{.{ "HTTPS_PROXY", url[0..len] }};
        FakeEnv.pairs = &pairs;
        var s: Settings = .{};
        loadFrom(&s, FakeEnv.get);
        try std.testing.expectEqual(used, s.https.set);
    }
}

/// A route to a proxy on `port` that has no password.
fn testRoute(port: u16) Route {
    var route: Route = .{ .set = true };
    route.proxy = .{ .protocol = .plain, .host = .{ .bytes = "127.0.0.1" }, .port = port, .authorization = null, .supports_connect = false };
    return route;
}

/// A client whose trusted roots count as loaded, for tunnels that end
/// before TLS.
fn testClient() std.http.Client {
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    client.now = std.Io.Clock.real.now(std.testing.io);
    return client;
}

test "once a close saved, a request holds before it connects, and connects only when the hold ends" {
    if (comptime builtin.single_threaded or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var client = testClient();
    defer client.deinit();
    const Opener = struct {
        client: *std.http.Client,
        uri: std.Uri,
        opened: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            var request = open(self.client, .GET, self.uri, .{ .keep_alive = false }) catch |err| {
                self.failure = err;
                return;
            };
            request.deinit();
            self.opened.store(true, .seq_cst);
        }
    };
    var opener = Opener{
        .client = &client,
        .uri = .{ .scheme = "http", .host = .{ .raw = "127.0.0.1" }, .port = server.socket.address.getPort(), .path = .{ .raw = "/" } },
    };
    close_latch.close();
    const thread = try std.Thread.spawn(.{}, Opener.run, .{&opener});
    while (close_latch.heldForTest() == 0) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    // No connection waits at the server while the request holds.
    var fds = [_]std.posix.pollfd{.{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    const while_held = try poll_once.pollOnce(&fds, 100);
    const opened_while_held = opener.opened.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    try std.testing.expectEqual(poll_once.Outcome.timed_out, while_held);
    try std.testing.expect(!opened_while_held);
    try std.testing.expectEqual(@as(?anyerror, null), opener.failure);
    try std.testing.expect(opener.opened.load(.seq_cst));
    // The request connected once the hold ended.
    const stream = try server.accept(io);
    stream.close(io);
}

test "a proxy that takes the connection and never answers CONNECT fails the tunnel by its deadline" {
    if (comptime !net_connect.tunnels_supported) return error.SkipZigTest;
    const io = std.testing.io;
    // Nothing accepts on this listener, but the kernel still completes each
    // connection to it: a proxy that says nothing.
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const route = testRoute(server.socket.address.getPort());
    var client = testClient();
    defer client.deinit();

    const timeout_ms = 200;
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.ProxyConnectFailed, tunnelWithin(&client, &route, .{ .bytes = "model.test" }, 443, .fromMilliseconds(timeout_ms)));
    const waited_ms = started.untilNow(io).raw.toMilliseconds();
    try std.testing.expect(waited_ms >= timeout_ms);
    try std.testing.expect(waited_ms < timeout_ms + 2_000);
}

fn tunnelToModelTest(client: *std.http.Client, route: *const Route) ConnectError!*Connection {
    return tunnel(client, route, .{ .bytes = "model.test" }, 443);
}

test "a cancel ends a tunnel that waits for the CONNECT reply, as a cancel" {
    if (comptime !net_connect.tunnels_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const route = testRoute(server.socket.address.getPort());
    var client = testClient();
    defer client.deinit();

    var task = try io.concurrent(tunnelToModelTest, .{ &client, &route });
    errdefer _ = task.cancel(io) catch {};
    const stream = try server.accept(io);
    defer stream.close(io);
    // Once the whole CONNECT head is here, the tunnel waits for the reply.
    var in: [512]u8 = undefined;
    var r = stream.reader(io, &in);
    while (true) {
        const line = try r.interface.takeDelimiterInclusive('\n');
        if (std.mem.eql(u8, line, "\r\n")) break;
    }
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expect(started.untilNow(io).raw.toMilliseconds() < 1_000);
}

test "a storm of signals does not hold the CONNECT wait past its deadline" {
    if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.SkipZigTest;
    const io = std.testing.io;
    var ends: [2]std.posix.fd_t = undefined;
    if (std.posix.errno(std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &ends)) != .SUCCESS) return error.TestUnexpectedResult;
    defer for (ends) |fd| std.Io.Threaded.closeFd(fd);
    // The storm signals this thread every 5 ms for 2 s, faster than the 20 ms
    // slice the wait polls in and longer than its deadline: a wait that
    // restarted its slice on each signal is held until the storm ends.
    var storm: signal_storm.Storm = .{ .interval = 5, .signals = 400 };
    try storm.start();
    defer storm.stop();
    const timeout_ms: i64 = 300;
    // One timestamp for the wait and for the test, so neither can be ahead.
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const wait: ByteWait = .{ .io = io, .fd = ends[0], .started = started, .timeout = .fromMilliseconds(timeout_ms) };
    try std.testing.expectError(error.ReplyTimedOut, wait.wait());
    const waited_ms = started.untilNow(io).raw.toMilliseconds();
    try std.testing.expect(waited_ms >= timeout_ms);
    try std.testing.expect(waited_ms < timeout_ms + 500);
}

/// Accepts one connection, reads the CONNECT head, and answers it one byte
/// every `drip_ms`, so a deadline over the whole reply can be told from one
/// over each byte. It must not move once started.
const DripProxy = struct {
    server: std.Io.net.Server,
    serving: ?std.Io.Future(@typeInfo(@TypeOf(serveDrip)).@"fn".return_type.?) = null,

    fn serveDrip(server: *std.Io.net.Server, drip_ms: u32) !void {
        const stream = try server.accept(std.testing.io);
        defer stream.close(std.testing.io);
        var in: [512]u8 = undefined;
        var r = stream.reader(std.testing.io, &in);
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var out: [1]u8 = undefined;
        var w = stream.writer(std.testing.io, &out);
        for ("HTTP/1.1 200 Connection established\r\n\r\n") |byte| {
            try w.interface.writeAll(&.{byte});
            try w.interface.flush();
            try std.testing.io.sleep(.fromMilliseconds(drip_ms), .awake);
        }
    }

    fn start(d: *DripProxy, drip_ms: u32) !void {
        var address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        d.* = .{ .server = try address.listen(std.testing.io, .{ .reuse_address = true }) };
        d.serving = try std.testing.io.concurrent(serveDrip, .{ &d.server, drip_ms });
    }

    fn stop(d: *DripProxy) void {
        if (d.serving) |*f| f.cancel(std.testing.io) catch {};
        d.server.deinit(std.testing.io);
    }
};

test "a CONNECT reply that drips in byte by byte ends at the deadline of the whole reply" {
    if (comptime !net_connect.tunnels_supported) return error.SkipZigTest;
    const io = std.testing.io;
    var proxy: DripProxy = undefined;
    try proxy.start(60);
    defer proxy.stop();
    const route = testRoute(proxy.server.socket.address.getPort());
    var client = testClient();
    defer client.deinit();

    const timeout_ms = 200;
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    try std.testing.expectError(error.ProxyConnectFailed, tunnelWithin(&client, &route, .{ .bytes = "model.test" }, 443, .fromMilliseconds(timeout_ms)));
    const waited_ms = started.untilNow(io).raw.toMilliseconds();
    try std.testing.expect(waited_ms >= timeout_ms);
    // Each byte under its own deadline would take a whole minute.
    try std.testing.expect(waited_ms < timeout_ms + 1_000);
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
    const head = try readReplyHead(&r, &buf, null);
    try std.testing.expectEqualStrings("HTTP/1.1 200 Connection established\r\nVia: p\r\n\r\n", head);
    try std.testing.expectEqualStrings("\x16\x03\x01rest", r.buffered());
}

test "CONNECT reply: a head with no blank line within the limit, or a closed connection, fails" {
    var long: [64]u8 = @splat('a');
    var r: std.Io.Reader = .fixed(&long);
    var small: [32]u8 = undefined;
    try std.testing.expectError(error.ReplyHeadTooLong, readReplyHead(&r, &small, null));
    var closed: std.Io.Reader = .fixed("HTTP/1.1 200 OK\r\n");
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.ProxyClosed, readReplyHead(&closed, &buf, null));
}

test "CONNECT reply: the status code is read from the status line only" {
    try std.testing.expectEqual(@as(?u16, 200), replyStatus("HTTP/1.1 200 Connection established\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, 407), replyStatus("HTTP/1.0 407 Proxy Authentication Required\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, 502), replyStatus("HTTP/1.1 502\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("SSH-2.0-OpenSSH\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 2000 OK\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 abc\r\n\r\n"));
    // Three bytes that are not a status code: a leading zero below 100, a sign,
    // and a separator.
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 099 Continue\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 000 Continue\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 +20 OK\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1 2_0 OK\r\n\r\n"));
    // A version that is not `HTTP/1.x`, and a doubled space, are not a status
    // line either.
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.junk 200 OK\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, null), replyStatus("HTTP/1.1   200 OK\r\n\r\n"));
    try std.testing.expectEqual(@as(?u16, 200), replyStatus("HTTP/1.1 200\r\n\r\n"));
}

test "an octet is digits, so a loopback host with a sign or a separator is not one" {
    try std.testing.expect(allDigits("127"));
    try std.testing.expect(!allDigits("+27"));
    try std.testing.expect(!allDigits("1_27"));
    try std.testing.expect(!allDigits(""));
    try std.testing.expect(isLoopback("127.0.0.1"));
    try std.testing.expect(!isLoopback("127.+0.0.1"));
    try std.testing.expect(!isLoopback("127.0.0_0.1"));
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

test "net_proxy.open rejects CRLF and control bytes in authorization and extra headers" {
    var client: std.http.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io };
    defer client.deinit();
    const uri = try std.Uri.parse("http://127.0.0.1:1/");
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer tok\r\nEvil: 1" } },
    }));
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer tok\nEvil: 1" } },
    }));
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .headers = .{ .authorization = .{ .override = "Bearer tok\x00x" } },
    }));
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .extra_headers = &.{.{ .name = "x-test", .value = "ok\rInjected: 1" }},
    }));
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .extra_headers = &.{.{ .name = "bad:name", .value = "ok" }},
    }));
    try std.testing.expectError(error.InvalidHttpHeader, open(&client, .GET, uri, .{
        .privileged_headers = &.{.{ .name = "x-priv", .value = "bad\x7f" }},
    }));
    // Spaces, tabs, and non-ASCII obs-text stay allowed in generic header values.
    try std.testing.expect(headersAreSendable(.{
        .headers = .{ .authorization = .{ .override = "Bearer tok-123" } },
        .extra_headers = &.{.{ .name = "x-note", .value = "a b\tc \xc3\xa9" }},
    }));
}

test "net_proxy.uses matches configured http and https proxies and honors NO_PROXY and loopback" {
    defer settings = .{};
    FakeEnv.pairs = &.{
        .{ "HTTP_PROXY", "http://127.0.0.1:8080" },
        .{ "HTTPS_PROXY", "http://127.0.0.1:8443" },
        .{ "NO_PROXY", "direct.example, .corp.example" },
    };
    loadFrom(&settings, FakeEnv.get);
    settings.loaded = true;
    try std.testing.expect(uses(try std.Uri.parse("http://auth.example/token")));
    try std.testing.expect(uses(try std.Uri.parse("https://auth.example/token")));
    try std.testing.expect(!uses(try std.Uri.parse("https://direct.example/token")));
    try std.testing.expect(!uses(try std.Uri.parse("https://api.corp.example/token")));
    try std.testing.expect(!uses(try std.Uri.parse("http://127.0.0.1:9/mcp")));
    try std.testing.expect(!uses(try std.Uri.parse("http://localhost:9/mcp")));
    try std.testing.expect(!uses(try std.Uri.parse("http://[::1]:9/mcp")));
    FakeEnv.pairs = &.{.{ "HTTP_PROXY", "http://127.0.0.1:8080" }};
    loadFrom(&settings, FakeEnv.get);
    try std.testing.expect(uses(try std.Uri.parse("http://auth.example/token")));
    try std.testing.expect(!uses(try std.Uri.parse("https://auth.example/token")));
}
