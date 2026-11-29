//! Outbound HTTP proxy for every `std.http.Client` fx makes. It reads the
//! proxy variables once per process, gives each client the proxies the
//! environment names, and sends a request straight to a host that `NO_PROXY`
//! names or that is loopback. `std.http.Client` has one proxy per scheme and
//! cannot skip it per request, so a direct request opens its own connection
//! and passes it on.

const std = @import("std");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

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
    const url = if (std.mem.indexOf(u8, value, "://") != null)
        value
    else
        std.fmt.bufPrint(&url_buf, "http://{s}", .{value}) catch return .invalid;
    const uri = std.Uri.parse(url) catch return .invalid;
    const protocol = Protocol.fromUri(uri) orelse return .{ .unsupported_scheme = uri.scheme };
    var host_tmp: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_tmp) catch return .invalid;
    @memcpy(route.host_buf[0..host.bytes.len], host.bytes);
    const authorization: ?[]const u8 = if (uri.user != null or uri.password != null) auth: {
        const length = std.http.Client.basic_authorization.valueLengthFromUri(uri);
        if (length > route.authorization_buf.len) return .invalid;
        break :auth std.http.Client.basic_authorization.value(uri, route.authorization_buf[0..length]);
    } else null;
    route.proxy = .{
        .protocol = protocol,
        .host = .{ .bytes = route.host_buf[0..host.bytes.len] },
        .authorization = authorization,
        .port = uri.port orelse defaultPort(protocol),
        .supports_connect = true,
    };
    return .ok;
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

/// A client with the environment's proxies set. Use it for every
/// `std.http.Client` fx makes.
pub fn newClient(alloc: std.mem.Allocator) std.http.Client {
    const s = current();
    return .{
        .allocator = alloc,
        .io = io_mod.getIo(),
        .http_proxy = if (s.http.set) &s.http.proxy else null,
        .https_proxy = if (s.https.set) &s.https.proxy else null,
    };
}

/// The proxy for each scheme, for a client that another module holds.
pub const Proxies = struct {
    http: ?*std.http.Client.Proxy,
    https: ?*std.http.Client.Proxy,
};

pub fn proxies() Proxies {
    const s = current();
    return .{
        .http = if (s.http.set) &s.http.proxy else null,
        .https = if (s.https.set) &s.https.proxy else null,
    };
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
        if (std.mem.indexOfAny(u8, entry, "/:") != null) continue;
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

fn hasProxy(client: *const std.http.Client, protocol: Protocol) bool {
    return switch (protocol) {
        .plain => client.http_proxy != null,
        .tls => client.https_proxy != null,
    };
}

/// Whether `client` must connect straight to `host` for a request.
fn needsDirect(client: *const std.http.Client, protocol: Protocol, host: []const u8) bool {
    return hasProxy(client, protocol) and bypasses(noProxy(current()), host);
}

/// The certificate preamble that `request` runs for TLS. `connect` skips it,
/// so a direct TLS connection made here must run it first.
pub fn ensureCertificates(client: *std.http.Client) std.http.Client.RequestError!void {
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

fn connectDirect(client: *std.http.Client, host: HostName, port: u16, protocol: Protocol) std.http.Client.RequestError!*Connection {
    if (protocol == .tls) try ensureCertificates(client);
    return client.connectTcp(host, port, protocol);
}

/// Connects to `host:port`. A host that goes direct gets a connection with
/// no proxy, and any other host gets the client's own `connect`.
pub fn connect(client: *std.http.Client, host: HostName, port: u16, protocol: Protocol) std.http.Client.ConnectError!*Connection {
    if (!needsDirect(client, protocol, host.bytes)) return client.connect(host, port, protocol);
    return connectDirect(client, host, port, protocol);
}

/// Opens a request. A request that goes direct gets its own connection, and
/// every other request is `std.http.Client.request` as it is.
pub fn open(
    client: *std.http.Client,
    method: std.http.Method,
    uri: std.Uri,
    options: std.http.Client.RequestOptions,
) std.http.Client.RequestError!std.http.Client.Request {
    const protocol = Protocol.fromUri(uri) orelse return client.request(method, uri, options);
    var host_buf: [HostName.max_len]u8 = undefined;
    const host = HostName.fromUri(uri, &host_buf) catch return client.request(method, uri, options);
    if (options.connection != null or !needsDirect(client, protocol, host.bytes)) {
        return client.request(method, uri, options);
    }
    const port = uri.port orelse defaultPort(protocol);
    const connection = try connectDirect(client, host, port, protocol);
    var direct = options;
    direct.connection = connection;
    return client.request(method, uri, direct) catch |err| {
        client.connection_pool.release(connection, client.io);
        return err;
    };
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
    try std.testing.expect(std.mem.indexOf(u8, route.proxy.host.bytes, "secret") == null);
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
