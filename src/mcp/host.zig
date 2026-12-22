//! What the host gives the engine: fx, or the dev lab. Everything else
//! the host does it does through the engine's API and events: showing input
//! forms, opening sign-in URLs, and rendering status.

const std = @import("std");
const http = @import("io/http.zig");
const process = @import("io/process.zig");

/// How an HTTP server's requests leave the machine: `http` and `https` are
/// the proxies the host reads, and `request` sends one request the host's
/// way, direct when the host says so. The default sends it direct.
pub const Proxy = struct {
    http: ?*std.http.Client.Proxy = null,
    https: ?*std.http.Client.Proxy = null,
    request: *const fn (client: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) RequestError!std.http.Client.Request = directRequest,
};

/// What `Proxy.request` can fail with: std's errors, an unsendable header, and
/// a proxy that refused the tunnel or its credentials.
pub const RequestError = std.http.Client.RequestError || error{ InvalidHttpHeader, ProxyAuthenticationRequired, ProxyConnectFailed };

/// Sends one request straight to its server, the engine's own way, for a
/// host that hands in none, such as the dev lab. Plain http to `[::1]`,
/// which `std.http` cannot open itself, gets its connection here, the one
/// place the engine opens a socket (`http.isIpv6Loopback`). fx's host hands
/// in `net_proxy.open`, which opens `[::1]` the same way after it holds
/// every request once a close saved the turns.
fn directRequest(client: *std.http.Client, method: std.http.Method, uri: std.Uri, options: std.http.Client.RequestOptions) RequestError!std.http.Client.Request {
    var with = options;
    const fresh = if (options.connection == null and http.isIpv6Loopback(uri))
        try client.connectTcp(http.ipv6_loopback, uri.port orelse 80, .plain)
    else
        null;
    if (fresh) |connection| with.connection = connection;
    return client.request(method, uri, with) catch |err| {
        if (fresh) |connection| client.connection_pool.release(connection, client.io);
        return err;
    };
}

pub const Host = struct {
    context: *anyopaque,
    /// Loads the trusted roots a server's client needs before a TLS
    /// request. Null uses the system store alone.
    prepare_tls: ?http.PrepareTls = null,
    /// Outbound HTTP for the servers that use it.
    proxy: Proxy = .{},
    /// How a stdio server's process starts: the host's own door, so its
    /// close can stop the server. The default spawns direct.
    spawner: process.Spawner = .{},
    /// Whether this exact tool call may run. Asked once per call,
    /// before anything about it is sent or any server starts for it. The
    /// tool's description and annotations are the server's, untrusted.
    allow: *const fn (context: *anyopaque, server: []const u8, tool: []const u8, arguments: ?[]const u8) bool,
    /// A line a server's process wrote to stderr, for logs only.
    /// Called from that server's reader task, so it must be safe
    /// to call from any thread, and it must not block for long.
    log: *const fn (context: *anyopaque, server: []const u8, line: []const u8) void,
    /// Called when `Engine` destroys a server slot after its process stopped
    /// (retired on reload, or engine deinit), with `Config.host_tag`.
    slot_destroyed: ?*const fn (context: *anyopaque, host_tag: u64) void = null,
};
