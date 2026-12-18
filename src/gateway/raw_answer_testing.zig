//! Loopback fixtures for the model-list tests: a server that sends one raw
//! HTTP answer, and environment overrides that point a provider at it.
const std = @import("std");
const io_mod = @import("../core/shared/io.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");

/// Sends `answer` to the first connection, then closes it.
pub const AnswerServer = struct {
    alloc: std.mem.Allocator,
    state: *State,
    thread: std.Thread,

    /// The request head an answer server read, kept for the test that started it.
    pub const RequestHead = struct {
        buf: [16 * 1024]u8 = undefined,
        len: usize = 0,

        pub fn bytes(self: *const RequestHead) []const u8 {
            return self.buf[0..self.len];
        }
    };

    const State = struct {
        server: std.Io.net.Server,
        answer: []const u8,
        failure: ?anyerror = null,
        captured: ?*RequestHead = null,

        fn run(self: *State) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *State) !void {
            const zio = io_mod.getIo();
            const stream = try self.server.accept(zio);
            defer stream.close(zio);
            try readRequestHead(zio, stream, self.captured);
            var write_buffer: [4096]u8 = undefined;
            var writer = stream.writer(zio, &write_buffer);
            // A client that stops reading early closes the connection. That
            // is expected for an answer over a size cap.
            writer.interface.writeAll(self.answer) catch {};
            // The same early close fails the flush.
            writer.interface.flush() catch {};
        }
    };

    pub fn start(alloc: std.mem.Allocator, answer: []const u8) !AnswerServer {
        return startWith(alloc, answer, null);
    }

    /// `start`, which also keeps the request head in `head`. Read `head` after `finish`.
    pub fn startCapturing(alloc: std.mem.Allocator, answer: []const u8, head: *RequestHead) !AnswerServer {
        return startWith(alloc, answer, head);
    }

    fn startWith(alloc: std.mem.Allocator, answer: []const u8, captured: ?*RequestHead) !AnswerServer {
        const zio = io_mod.getIo();
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        return serve(alloc, answer, try std.Io.net.IpAddress.listen(&address, zio, .{ .reuse_address = true }), captured);
    }

    /// `start` on the IPv6 loopback address, or `error.SkipZigTest` on a host without IPv6.
    pub fn startIpv6Loopback(alloc: std.mem.Allocator, answer: []const u8) !AnswerServer {
        return serve(alloc, answer, try testing_listener.listenIpv6Loopback(io_mod.getIo()), null);
    }

    fn serve(alloc: std.mem.Allocator, answer: []const u8, server: std.Io.net.Server, captured: ?*RequestHead) !AnswerServer {
        const zio = io_mod.getIo();
        const state = alloc.create(State) catch |err| {
            var unused = server;
            unused.deinit(zio);
            return err;
        };
        errdefer alloc.destroy(state);
        state.* = .{ .server = server, .answer = answer, .captured = captured };
        errdefer state.server.deinit(zio);
        const thread = try std.Thread.spawn(.{}, State.run, .{state});
        return .{ .alloc = alloc, .state = state, .thread = thread };
    }

    /// The URL of `path` on this server, its address as a URL writes it,
    /// such as `127.0.0.1:4321` or `[::1]:4321`. The caller frees it.
    pub fn url(self: AnswerServer, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        return alloc.print("http://{f}{s}", .{ self.state.server.socket.address, path });
    }

    /// Waits for the answer to be sent and releases the server. Returns the
    /// server's own failure, if any.
    pub fn finish(self: AnswerServer) !void {
        self.thread.join();
        self.state.server.deinit(io_mod.getIo());
        const failure = self.state.failure;
        self.alloc.destroy(self.state);
        if (failure) |err| return err;
    }

    /// Releases a server whose client never connected, so its thread does not wait in `accept` forever.
    pub fn abandon(self: AnswerServer) void {
        const zio = io_mod.getIo();
        const wake = std.Io.net.IpAddress.connect(&self.state.server.socket.address, zio, .{ .mode = .stream }) catch {
            // Nothing can wake `accept` now, so a join would wait forever. Leave the thread and its State alive: the test's leak check then fails.
            self.thread.detach();
            return;
        };
        wake.close(zio);
        self.thread.join();
        self.state.server.deinit(zio);
        self.alloc.destroy(self.state);
    }
};

fn readRequestHead(zio: std.Io, stream: std.Io.net.Stream, captured: ?*AnswerServer.RequestHead) !void {
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(zio, &read_buffer);
    var head: [16 * 1024]u8 = undefined;
    var len: usize = 0;
    while (len < head.len) {
        head[len] = try reader.interface.takeByte();
        len += 1;
        if (std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) {
            if (captured) |kept| {
                @memcpy(kept.buf[0..len], head[0..len]);
                kept.len = len;
            }
            // Read the request's body too: a server that closes with it
            // unread resets the connection under the answer.
            try reader.interface.discardAll(contentLength(head[0..len]));
            return;
        }
    }
    return error.TestRequestTooLarge;
}

fn contentLength(head: []const u8) usize {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) continue;
        return std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
    }
    return 0;
}

/// A JSON error body that quotes `secret` the way a server that echoes the
/// key it refused does: once as it is and once JSON-escaped, so a parse of it
/// decodes a copy, then `pad` bytes, so a reader of it grows its buffer. The
/// caller frees it.
pub fn echoingErrorBody(alloc: std.mem.Allocator, secret: []const u8, pad: usize) ![]u8 {
    const filler = try alloc.alloc(u8, pad);
    defer alloc.free(filler);
    @memset(filler, 'x');
    return alloc.print("{{\"error\":{{\"message\":\"refused {s}\",\"code\":\"\\u{x:0>4}{s}\",\"detail\":\"{s}\"}}}}", .{ secret, secret[0], secret[1..], filler });
}

/// The message of an error event that quotes `secret` from byte `at` of the
/// message: `x` filler, a space, the secret, a space, and `trailing` bytes of
/// `y`. With `escaped`, the secret's first byte is a JSON `\u` escape, so
/// only a parse decodes the secret. Ready to go inside a JSON string. The
/// caller frees it.
pub fn messageQuotingAt(alloc: std.mem.Allocator, secret: []const u8, at: usize, escaped: bool, trailing: usize) ![]u8 {
    const filler = try alloc.alloc(u8, at - 1);
    defer alloc.free(filler);
    @memset(filler, 'x');
    const after = try alloc.alloc(u8, trailing);
    defer alloc.free(after);
    @memset(after, 'y');
    if (escaped) return alloc.print("{s} \\u{x:0>4}{s} {s}", .{ filler, secret[0], secret[1..], after });
    return alloc.print("{s} {s} {s}", .{ filler, secret, after });
}

/// A Responses stream that ends on an error event whose detail reads
/// `invalid_api_key: <message>`, with the message of `messageQuotingAt`. The
/// caller frees it.
pub fn responsesErrorQuotingAt(alloc: std.mem.Allocator, secret: []const u8, at: usize, escaped: bool, trailing: usize) ![]u8 {
    const message = try messageQuotingAt(alloc, secret, at, escaped, trailing);
    defer alloc.free(message);
    return alloc.print("data: {{\"type\":\"error\",\"code\":\"invalid_api_key\",\"message\":\"{s}\"}}\n\n", .{message});
}

/// A whole HTTP answer with `status_line`, such as `401 Unauthorized`, and
/// `body`. The caller frees it.
pub fn httpAnswer(alloc: std.mem.Allocator, status_line: []const u8, body: []const u8) ![]u8 {
    return alloc.print("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status_line, body.len, body });
}

/// Environment overrides for one test. They replace the process environment
/// until `deinit`.
pub const Env = struct {
    alloc: std.mem.Allocator,
    map: std.process.Environ.Map,

    pub fn install(alloc: std.mem.Allocator, pairs: []const [2][]const u8) !*Env {
        const self = try alloc.create(Env);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        for (pairs) |pair| try self.map.put(pair[0], pair[1]);
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    pub fn deinit(self: *Env) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        self.alloc.destroy(self);
    }
};

test "an answer server that no client reaches is released by abandon" {
    const server = try AnswerServer.start(std.testing.allocator, "HTTP/1.1 200 OK\r\n\r\n");
    server.abandon();
}
