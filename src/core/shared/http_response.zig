//! Bodiless HTTP response handling on top of Zig 0.17.1's `std.http.Client`.
//!
//! Per RFC 9110 §6.4.1 and §8.6, any response to `HEAD` and any response with
//! status `1xx` (Informational), `204 No Content`, or `304 Not Modified` is
//! terminated by the empty line after the headers and carries no message body,
//! regardless of `Content-Length`, `Transfer-Encoding`, or `Content-Encoding`.
//! Zig 0.17.1's `std.http.Client.Response.reader` only checks `HEAD` (and
//! `Request.deinit` discards unread bodies via `bodyReader` using
//! `response_content_length`), so an RFC-compliant `204`/`304` without
//! `Content-Length` on a keep-alive connection blocks until EOF or timeout
//! (tracked upstream in ziglang/zig#25181 and codeberg#36830).

const std = @import("std");

/// Whether `response` carries no message body per RFC 9110 §6.4.1.
pub fn isBodiless(response: *const std.http.Client.Response) bool {
    const status = response.head.status;
    return response.request.method == .HEAD or
        status.class() == .informational or
        status == .no_content or
        status == .not_modified;
}

/// Marks a bodiless response complete on its request so `Request.deinit` does
/// not attempt to discard a body until EOF and can reuse the keep-alive
/// connection cleanly. For `1xx` informational responses (where a final
/// response is still on the wire unless the caller calls `receiveHead` again)
/// or requests with an unsent payload (`payload_pending`), marks the
/// connection closing so `Request.deinit` cannot return a desynced socket to
/// the pool; a looping caller's next `receiveHead` overwrites `closing`.
/// No-op for responses that may carry a body.
pub fn finishIfBodiless(response: *std.http.Client.Response) void {
    if (!isBodiless(response)) return;
    if (response.head.status.class() == .informational or response.request.payload_pending) {
        if (response.request.connection) |conn| conn.closing = true;
    }
    response.request.response_transfer_encoding = .none;
    response.request.response_content_length = 0;
    response.request.reader.state = .ready;
}

/// Returns a body reader for `response`, returning `.ending` immediately
/// without waiting for EOF on `HEAD`, `1xx`, `204`, and `304` responses.
pub fn bodyReader(response: *std.http.Client.Response, transfer_buffer: []u8) *std.Io.Reader {
    if (isBodiless(response)) {
        finishIfBodiless(response);
        return .ending;
    }
    return response.reader(transfer_buffer);
}

const net_proxy = @import("net_proxy.zig");
const testing_listener = @import("testing_listener.zig");

const KeepAliveTestServer = struct {
    const Exchange = struct {
        raw_response: []const u8,
        close_after: bool = false,
    };

    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    exchanges: []const Exchange,
    accept_count: std.atomic.Value(usize) = .init(0),
    requests_served: std.atomic.Value(usize) = .init(0),
    failure: ?anyerror = null,

    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *@This()) !void {
        const zio = self.io_backend.io();
        var next_exchange: usize = 0;
        while (next_exchange < self.exchanges.len) {
            var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
            defer stream.close(zio);
            _ = self.accept_count.fetchAdd(1, .seq_cst);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(zio, &read_buf);
            var write_buf: [4096]u8 = undefined;
            var writer = stream.writer(zio, &write_buf);

            var close_now = false;
            while (next_exchange < self.exchanges.len) {
                var head: [8192]u8 = undefined;
                var len: usize = 0;
                var saw_eof = false;
                while (len < head.len) {
                    head[len] = reader.interface.takeByte() catch |err| switch (err) {
                        error.EndOfStream => {
                            saw_eof = true;
                            break;
                        },
                        else => return err,
                    };
                    len += 1;
                    if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) break;
                }
                if (saw_eof) break;
                const exchange = self.exchanges[next_exchange];
                next_exchange += 1;
                _ = self.requests_served.fetchAdd(1, .seq_cst);
                try writer.interface.writeAll(exchange.raw_response);
                try writer.interface.flush();
                if (exchange.close_after) {
                    close_now = true;
                    break;
                }
            }
            if (!close_now and next_exchange >= self.exchanges.len) {
                // Keep the final connection open until the client closes it (no sleep).
                _ = reader.interface.discardRemaining() catch {};
            }
        }
    }
};

fn setSocketReadTimeoutMs(stream: std.Io.net.Stream, timeout_ms: u32) void {
    const tv = std.posix.timeval{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    std.posix.setsockopt(
        stream.socket.handle,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&tv),
    ) catch {}; // Best-effort test timeout bound so an unfixed client fails fast instead of hanging.
}

fn runClientExchange(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
) !struct { status: std.http.Status, body: []u8, elapsed_ms: i64 } {
    const start_ms = std.Io.Clock.awake.now(client.io).toMilliseconds();
    var req = try net_proxy.open(client, method, try std.Uri.parse(url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = true,
        .headers = .{ .accept_encoding = .omit },
    });
    defer req.deinit();
    if (req.connection) |conn| setSocketReadTimeoutMs(conn.stream_reader.stream, 500);
    if (method.requestHasBody()) {
        var empty: [0]u8 = .{};
        try req.sendBodyComplete(&empty);
    } else {
        try req.sendBodiless();
    }
    var response = try req.receiveHead(&.{});
    var transfer: [1024]u8 = undefined;
    const reader = bodyReader(&response, &transfer);
    const body = try reader.allocRemaining(alloc, .limited(64 * 1024));
    const end_ms = std.Io.Clock.awake.now(client.io).toMilliseconds();
    return .{
        .status = response.head.status,
        .body = body,
        .elapsed_ms = end_ms - start_ms,
    };
}

test "bodiless HTTP 204 No Content without Content-Length returns immediately on keep-alive and reuses connection" {
    const alloc = std.testing.allocator;
    const exchanges = [_]KeepAliveTestServer.Exchange{
        .{ .raw_response = "HTTP/1.1 204 No Content\r\nDate: Wed, 23 Dec 2026 17:00:00 GMT\r\n\r\n" },
        .{ .raw_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" },
    };
    var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
    defer srv.server.deinit(srv.io_backend.io());
    const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
    defer {
        srv.stopping.store(true, .seq_cst);
        thread.join();
    }

    const url = try alloc.print("http://127.0.0.1:{d}/revoke", .{srv.server.socket.address.getPort()});
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
    defer client.deinit();

    const first = try runClientExchange(alloc, &client, .POST, url);
    defer alloc.free(first.body);
    try std.testing.expectEqual(std.http.Status.no_content, first.status);
    try std.testing.expectEqualStrings("", first.body);
    try std.testing.expect(first.elapsed_ms < 500);

    // Second request proves Request.deinit left the keep-alive connection reusable.
    const second = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(second.body);
    try std.testing.expectEqual(std.http.Status.ok, second.status);
    try std.testing.expectEqualStrings("ok", second.body);
    try std.testing.expectEqual(@as(usize, 2), srv.requests_served.load(.seq_cst));
    if (srv.failure) |err| return err;
}

test "bodiless HTTP 304 Not Modified without Content-Length returns immediately on keep-alive and reuses connection" {
    const alloc = std.testing.allocator;
    const exchanges = [_]KeepAliveTestServer.Exchange{
        .{ .raw_response = "HTTP/1.1 304 Not Modified\r\nETag: \"v1\"\r\n\r\n" },
        .{ .raw_response = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone" },
    };
    var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
    defer srv.server.deinit(srv.io_backend.io());
    const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
    defer {
        srv.stopping.store(true, .seq_cst);
        thread.join();
    }

    const url = try alloc.print("http://127.0.0.1:{d}/resource", .{srv.server.socket.address.getPort()});
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
    defer client.deinit();

    const first = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(first.body);
    try std.testing.expectEqual(std.http.Status.not_modified, first.status);
    try std.testing.expectEqualStrings("", first.body);
    try std.testing.expect(first.elapsed_ms < 500);

    const second = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(second.body);
    try std.testing.expectEqual(std.http.Status.ok, second.status);
    try std.testing.expectEqualStrings("done", second.body);
    try std.testing.expectEqual(@as(usize, 2), srv.requests_served.load(.seq_cst));
    if (srv.failure) |err| return err;
}

test "bodiless HTTP 200 with Connection close and no Content-Length still reads to EOF, and chunked still works" {
    const alloc = std.testing.allocator;
    // 1. 200 OK with Connection: close and no Content-Length -> must read full body until EOF.
    {
        const exchanges = [_]KeepAliveTestServer.Exchange{
            .{ .raw_response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nhello-eof", .close_after = true },
        };
        var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
        defer srv.server.deinit(srv.io_backend.io());
        const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
        defer {
            srv.stopping.store(true, .seq_cst);
            thread.join();
        }
        const url = try alloc.print("http://127.0.0.1:{d}/eof", .{srv.server.socket.address.getPort()});
        defer alloc.free(url);
        var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
        defer client.deinit();
        const res = try runClientExchange(alloc, &client, .GET, url);
        defer alloc.free(res.body);
        try std.testing.expectEqual(std.http.Status.ok, res.status);
        try std.testing.expectEqualStrings("hello-eof", res.body);
        if (srv.failure) |err| return err;
    }

    // 2. 200 OK with Transfer-Encoding: chunked -> must read all chunks cleanly.
    {
        const exchanges = [_]KeepAliveTestServer.Exchange{
            .{ .raw_response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n-chunk\r\n0\r\n\r\n" },
        };
        var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
        defer srv.server.deinit(srv.io_backend.io());
        const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
        defer {
            srv.stopping.store(true, .seq_cst);
            thread.join();
        }
        const url = try alloc.print("http://127.0.0.1:{d}/chunked", .{srv.server.socket.address.getPort()});
        defer alloc.free(url);
        var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
        defer client.deinit();
        const res = try runClientExchange(alloc, &client, .GET, url);
        defer alloc.free(res.body);
        try std.testing.expectEqual(std.http.Status.ok, res.status);
        try std.testing.expectEqualStrings("hello-chunk", res.body);
        if (srv.failure) |err| return err;
    }
}

test "bodiless HTTP 103 Early Hints without a second receiveHead closes connection instead of poisoning pool" {
    const alloc = std.testing.allocator;
    const exchanges = [_]KeepAliveTestServer.Exchange{
        .{ .raw_response = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nstale-200" },
        .{ .raw_response = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nfresh-200" },
    };
    var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
    defer srv.server.deinit(srv.io_backend.io());
    const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
    defer {
        srv.stopping.store(true, .seq_cst);
        thread.join();
    }

    const url = try alloc.print("http://127.0.0.1:{d}/hints", .{srv.server.socket.address.getPort()});
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
    defer client.deinit();

    // First caller stops after 103 without calling receiveHead() again:
    // the connection must close on deinit so stale-200 cannot leak into the pool.
    const first = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(first.body);
    try std.testing.expectEqual(std.http.Status.early_hints, first.status);
    try std.testing.expectEqualStrings("", first.body);

    const second = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(second.body);
    try std.testing.expectEqual(std.http.Status.ok, second.status);
    try std.testing.expectEqualStrings("fresh-200", second.body);
    try std.testing.expectEqual(@as(usize, 2), srv.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), srv.requests_served.load(.seq_cst));
    if (srv.failure) |err| return err;
}

test "bodiless HTTP 103 Early Hints followed by a second receiveHead still reuses the keep-alive connection" {
    const alloc = std.testing.allocator;
    const exchanges = [_]KeepAliveTestServer.Exchange{
        .{ .raw_response = "HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nafter103" },
        .{ .raw_response = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nnext" },
    };
    var srv: KeepAliveTestServer = .{ .exchanges = &exchanges };
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    srv.server = try addr.listen(srv.io_backend.io(), .{ .reuse_address = true });
    defer srv.server.deinit(srv.io_backend.io());
    const thread = try std.Thread.spawn(.{}, KeepAliveTestServer.run, .{&srv});
    defer {
        srv.stopping.store(true, .seq_cst);
        thread.join();
    }

    const url = try alloc.print("http://127.0.0.1:{d}/hints-loop", .{srv.server.socket.address.getPort()});
    defer alloc.free(url);

    var client: std.http.Client = .{ .allocator = alloc, .io = std.testing.io };
    defer client.deinit();

    {
        var req = try net_proxy.open(&client, .GET, try std.Uri.parse(url), .{
            .redirect_behavior = .unhandled,
            .keep_alive = true,
            .headers = .{ .accept_encoding = .omit },
        });
        defer req.deinit();
        if (req.connection) |conn| setSocketReadTimeoutMs(conn.stream_reader.stream, 500);
        try req.sendBodiless();

        var first_head = try req.receiveHead(&.{});
        try std.testing.expectEqual(std.http.Status.early_hints, first_head.head.status);
        var transfer: [1024]u8 = undefined;
        const hint_body = try bodyReader(&first_head, &transfer).allocRemaining(alloc, .limited(64 * 1024));
        defer alloc.free(hint_body);
        try std.testing.expectEqualStrings("", hint_body);

        // Looping caller reads the final 200 OK; receiveHead clears connection.closing.
        var final_head = try req.receiveHead(&.{});
        try std.testing.expectEqual(std.http.Status.ok, final_head.head.status);
        const final_body = try bodyReader(&final_head, &transfer).allocRemaining(alloc, .limited(64 * 1024));
        defer alloc.free(final_body);
        try std.testing.expectEqualStrings("after103", final_body);
    }

    const second = try runClientExchange(alloc, &client, .GET, url);
    defer alloc.free(second.body);
    try std.testing.expectEqual(std.http.Status.ok, second.status);
    try std.testing.expectEqualStrings("next", second.body);
    try std.testing.expectEqual(@as(usize, 1), srv.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), srv.requests_served.load(.seq_cst));
    if (srv.failure) |err| return err;
}
