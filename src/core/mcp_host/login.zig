//! The loopback redirect for an MCP sign-in (RFC 8252 §7.3): fx listens on
//! 127.0.0.1, the browser comes back to `GET /callback`, and the address it
//! came to goes to the engine's `finishSignIn`. Slack's app allows only a
//! `localhost` redirect, so for it the redirect and that address say
//! `localhost`, which browsers reach on 127.0.0.1.
//!
//! fx's browser callback reader reads the requests, so a connection that
//! stays silent, as a browser's spare one does, is dropped and the next one
//! served. Only a return carrying this sign-in's state ends the wait
//!: anything else, such as a request for an icon or a return with
//! another state, gets a 404 and the wait goes on.
//!
//! TLA+ model: `tests/tla/mcp_host/SignIn.tla`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const browser_callback = @import("../auth/browser_callback.zig");

const Allocator = std.mem.Allocator;

/// The reader's own cancellation; a login's wait is cancelled through `io`.
var never_canceled: std.atomic.Value(bool) = .init(false);

pub const Listener = struct {
    /// Null once the listener closed: its owner closed it, or `accept` took
    /// the sign-in's return.
    server: ?std.Io.net.Server,
    port: u16,
    /// The redirect says `localhost`, as Slack's app needs, not `127.0.0.1`.
    localhost: bool = false,
    /// The sign-in's state, from its authorization address (`expect`).
    /// Until it comes, every return is someone else's.
    state: struct {
        mutex: std.Io.Mutex = .init,
        buf: [64]u8 = undefined,
        len: usize = 0,
    } = .{},

    /// Listens on 127.0.0.1 at `port`, or at a free port when null.
    pub fn open(io: std.Io, port: ?u16) !Listener {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port orelse 0);
        var server = try address.listen(io, .{ .reuse_address = port != null });
        return .{ .port = server.socket.address.getPort(), .server = server };
    }

    /// Safe to call again once `accept` closed the listener, but not while
    /// `accept` waits on another thread: its owner cancels that wait first.
    pub fn close(l: *Listener, io: std.Io) void {
        if (l.server) |*server| {
            server.deinit(io);
            l.server = null;
        }
    }

    /// The redirect URI to sign in with, in `buffer`.
    pub fn redirectUri(l: *const Listener, buffer: *[64]u8) []const u8 {
        const origin = l.prefix();
        const path = "/callback";
        comptime std.debug.assert("http://127.0.0.1:".len + std.fmt.count("{d}", .{std.math.maxInt(@TypeOf(l.port))}) + path.len <= buffer.len);
        @memcpy(buffer[0..origin.len], origin);
        const port_end = origin.len + std.fmt.printInt(buffer[origin.len..], l.port, 10, .lower, .{});
        buffer[port_end..][0..path.len].* = path.*;
        return buffer[0 .. port_end + path.len];
    }

    /// The redirect's origin up to its port; both spellings are as long.
    fn prefix(l: *const Listener) []const u8 {
        return if (l.localhost) "http://localhost:" else "http://127.0.0.1:";
    }

    /// Takes the sign-in's state from `authorize`, its authorization address.
    /// Safe while `accept` waits on another thread.
    pub fn expect(l: *Listener, io: std.Io, authorize: []const u8) void {
        const query_at = std.mem.findScalar(u8, authorize, '?') orelse return;
        const state = param(authorize[query_at + 1 ..], "state") orelse return;
        if (state.len > l.state.buf.len) return;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        @memcpy(l.state.buf[0..state.len], state);
        l.state.len = state.len;
    }

    /// Whether `fields`, a query or a form, carry the sign-in's state.
    fn isOwn(l: *Listener, io: std.Io, fields: []const u8) bool {
        const state = param(fields, "state") orelse return false;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        return l.state.len != 0 and std.mem.eql(u8, state, l.state.buf[0..l.state.len]);
    }

    /// Waits for the browser's return of this sign-in, closes the listener,
    /// and returns the full address the browser came to, owned by `alloc`. A
    /// cancellation point: cancelling the task ends the wait with
    /// error.Canceled within one poll.
    pub fn accept(l: *Listener, io: std.Io, alloc: Allocator) ![]u8 {
        const server = if (l.server) |*server| server else return error.ListenerClosed;
        var waiting: Waiting = .{ .listener = l, .io = io };
        while (true) {
            try io.checkCancel();
            const taken = try browser_callback.await(Return, takeReturn, alloc, server, &waiting, &never_canceled, null);
            var got = taken orelse continue;
            defer got.deinit();
            // A fixed `callback_port` is free for the next sign-in while this
            // one redeems its code and checks its token; the accepted
            // connection still gets its page
            // (`tests/tla/mcp_host/SignIn.tla` NoListenerAfterReturn).
            l.close(io);
            got.respond(if (got.callback.refused) .failed else .ok) catch {};
            return got.callback.url;
        }
    }
};

const Waiting = struct { listener: *Listener, io: std.Io };

/// The browser's return: the address for the engine, and whether it refused.
const Return = struct { url: []u8, refused: bool };

/// `GET /callback` with the sign-in's state; anything else is unrelated.
fn takeReturn(context: ?*anyopaque, alloc: Allocator, target: []const u8) browser_callback.ParseResult(Return) {
    const w: *Waiting = @ptrCast(@alignCast(context.?));
    const query_at = std.mem.findScalar(u8, target, '?') orelse return .unrelated;
    const query = target[query_at + 1 ..];
    if (!std.mem.eql(u8, target[0..query_at], "/callback") or !w.listener.isOwn(w.io, query)) return .unrelated;
    const url = fmt_rt.allocPrint(alloc, "{s}{d}{s}", .{ w.listener.prefix(), w.listener.port, target }) catch |err| return .{ .failed = err };
    // A refusal comes back with an `error` (RFC 6749 §4.1.2.1); the engine reads
    // the rest from the address.
    return .{ .accepted = .{ .url = url, .refused = hasParam(query, "error") } };
}

/// The raw value of the parameter `name` in `query`, if it has one.
fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.findScalar(u8, p, '=') orelse p.len;
        if (std.mem.eql(u8, p[0..eq], name)) return if (eq < p.len) p[eq + 1 ..] else "";
    }
    return null;
}

fn hasParam(query: []const u8, name: []const u8) bool {
    return param(query, name) != null;
}

const testing = std.testing;

fn connect(port: u16) !std.Io.net.Stream {
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    return address.connect(testing.io, .{ .mode = .stream });
}

/// The reply, as much of it as fits in `out`. It gives up after 5 s without
/// a byte: a listener that stopped taking returns fails the test instead of
/// hanging it.
fn readReply(stream: std.Io.net.Stream, out: []u8) []const u8 {
    if (out.len == 0) return out[0..0];
    var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    if ((std.posix.poll(&fds, 5000) catch 0) == 0) return out[0..0];
    var in: [512]u8 = undefined;
    var reader = stream.reader(testing.io, &in);
    // `readSliceShort` reads until `out` is full or the stream ends, on a socket too.
    const got = reader.interface.readSliceShort(out) catch 0;
    return out[0..got];
}

/// Sends one GET and returns the reply, as much of it as fits in `out`.
fn get(port: u16, target: []const u8, out: []u8) ![]const u8 {
    const stream = try connect(port);
    defer stream.close(testing.io);
    var request: [512]u8 = undefined;
    var writer = stream.writer(testing.io, &request);
    try writer.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{target});
    try writer.interface.flush();
    return readReply(stream, out);
}

/// The authorization address of a sign-in whose state is `s1`.
const authorize_s1 = "https://as.example/authorize?response_type=code&client_id=c&state=s1&code_challenge=x";

test "the return of this sign-in is the callback address; other requests and returns get a 404 and the wait goes on" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    try testing.expect(listener.port != 0);
    var buffer: [64]u8 = undefined;
    const uri = listener.redirectUri(&buffer);
    try testing.expect(std.mem.startsWith(u8, uri, "http://127.0.0.1:"));
    try testing.expect(std.mem.endsWith(u8, uri, "/callback"));
    listener.expect(testing.io, authorize_s1);

    const Browser = struct {
        replies: [4][16384]u8 = undefined,
        reply: [4][]const u8 = .{ "", "", "", "" },
        fn run(b: *@This(), port: u16) void {
            const targets = [_][]const u8{ "/favicon.ico", "/callback?code=c0&state=s2", "/callback?code=c0", "/callback?code=c1&state=s1" };
            for (targets, 0..) |target, i| b.reply[i] = get(port, target, &b.replies[i]) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    defer testing.allocator.free(url);
    const want = try testing.allocator.print("http://127.0.0.1:{d}/callback?code=c1&state=s1", .{listener.port});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, url);
    for (browser.reply[0..3]) |reply| try testing.expect(std.mem.startsWith(u8, reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.reply[3], "HTTP/1.1 200 OK"));
    try testing.expect(std.mem.find(u8, browser.reply[3], "Authorization complete") != null);
}

test "the listener stops listening once it takes the sign-in's return, so a new sign-in can listen on the same port" {
    // A fixed port, as a server's `callback_port` gives: only such a listener
    // can listen again on a port whose closed connections wait out TIME_WAIT.
    var free = try Listener.open(testing.io, null);
    const fixed_port = free.port;
    free.close(testing.io);
    var listener = try Listener.open(testing.io, fixed_port);
    defer listener.close(testing.io);
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        page: [4096]u8 = undefined,
        reply: []const u8 = "",
        fn run(b: *@This(), port: u16) void {
            b.reply = get(port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 200 OK"));

    if (connect(listener.port)) |stream| {
        stream.close(testing.io);
        return error.TestExpectedListenerClosed;
    } else |err| try testing.expectEqual(error.ConnectionRefused, err);
    // As a fixed `callback_port` sign-in started next does.
    var next = try Listener.open(testing.io, listener.port);
    next.close(testing.io);
}

test "a return before the sign-in's state is known is a 404" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    const Browser = struct {
        listener: *Listener,
        early: [4096]u8 = undefined,
        early_reply: []const u8 = "",
        page: [4096]u8 = undefined,
        page_reply: []const u8 = "",
        fn run(b: *@This()) void {
            b.early_reply = get(b.listener.port, "/callback?code=c1&state=s1", &b.early) catch "";
            // As `.authorize` does on the owner thread while the wait goes on.
            b.listener.expect(testing.io, authorize_s1);
            b.page_reply = get(b.listener.port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{ .listener = &listener };
    const thread = try std.Thread.spawn(.{}, Browser.run, .{&browser});
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.early_reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.page_reply, "HTTP/1.1 200 OK"));
}

test "a silent connection, like a browser's spare one, doesn't hold up the return" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        page: [4096]u8 = undefined,
        reply: []const u8 = "",
        connected: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        spare_closed: std.atomic.Value(bool) = .init(false),
        fn spare(b: *@This(), port: u16) void {
            defer b.spare_closed.store(true, .release);
            defer b.connected.set(testing.io);
            const address = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch return;
            const stream = address.connect(testing.io, .{ .mode = .stream }) catch return;
            defer stream.close(testing.io);
            b.connected.set(testing.io);
            // Hold the spare socket open until the test finishes accepting the
            // callback (or the fallback cap elapses on failure).
            b.release.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
        }
        fn run(b: *@This(), port: u16) void {
            // Wait until the spare connection is queued in the listener before
            // sending the real callback, so the listener sees it first.
            b.connected.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch return;
            b.reply = get(port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const spare = try std.Thread.spawn(.{}, Browser.spare, .{ &browser, listener.port });
    defer spare.join();
    defer browser.release.set(testing.io);
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    var thread_joined = false;
    defer if (!thread_joined) thread.join();
    const url = try listener.accept(testing.io, testing.allocator);
    defer testing.allocator.free(url);
    // Taken while the spare connection is still open, not after it closes.
    try testing.expect(!browser.spare_closed.load(.acquire));
    browser.release.set(testing.io);
    thread.join();
    thread_joined = true;
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 200 OK"));
}

test "a localhost listener, as for Slack's app, says localhost in the redirect and in the address it hands on" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.localhost = true;
    var buffer: [64]u8 = undefined;
    const redirect = try testing.allocator.print("http://localhost:{d}/callback", .{listener.port});
    defer testing.allocator.free(redirect);
    try testing.expectEqualStrings(redirect, listener.redirectUri(&buffer));
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        page: [4096]u8 = undefined,
        reply: []const u8 = "",
        fn run(b: *@This(), port: u16) void {
            b.reply = get(port, "/callback?code=c1&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    defer testing.allocator.free(url);
    const want = try testing.allocator.print("http://localhost:{d}/callback?code=c1&state=s1", .{listener.port});
    defer testing.allocator.free(want);
    try testing.expectEqualStrings(want, url);
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 200 OK"));
}

test "a refused sign-in comes back to the failure page; someone else's refusal is a 404" {
    var listener = try Listener.open(testing.io, null);
    defer listener.close(testing.io);
    listener.expect(testing.io, authorize_s1);
    const Browser = struct {
        stray: [4096]u8 = undefined,
        stray_reply: []const u8 = "",
        page: [16384]u8 = undefined,
        reply: []const u8 = "",
        fn run(b: *@This(), port: u16) void {
            b.stray_reply = get(port, "/callback?error=access_denied&state=s2", &b.stray) catch "";
            b.reply = get(port, "/callback?error=access_denied&state=s1", &b.page) catch "";
        }
    };
    var browser: Browser = .{};
    const thread = try std.Thread.spawn(.{}, Browser.run, .{ &browser, listener.port });
    const url = listener.accept(testing.io, testing.allocator) catch |err| {
        thread.join();
        return err;
    };
    thread.join();
    testing.allocator.free(url);
    try testing.expect(std.mem.startsWith(u8, browser.stray_reply, "HTTP/1.1 404"));
    try testing.expect(std.mem.startsWith(u8, browser.reply, "HTTP/1.1 400"));
    try testing.expect(std.mem.find(u8, browser.reply, "Authorization failed") != null);
}

test "the redirect URI spells out every port in full" {
    var buffer: [64]u8 = undefined;
    for ([_]struct { u16, []const u8 }{
        .{ 1, "http://127.0.0.1:1/callback" },
        .{ 8080, "http://127.0.0.1:8080/callback" },
        .{ 65535, "http://127.0.0.1:65535/callback" },
    }) |case| {
        const listener: Listener = .{ .server = null, .port = case[0] };
        try testing.expectEqualStrings(case[1], listener.redirectUri(&buffer));
    }
    const slack_app: Listener = .{ .server = null, .port = 65535, .localhost = true };
    try testing.expectEqualStrings("http://localhost:65535/callback", slack_app.redirectUri(&buffer));
}
