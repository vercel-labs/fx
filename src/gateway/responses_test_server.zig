//! A loopback server for the Fast Talker tests of the Codex, Grok, and
//! Google routes (`openai_codex.zig`, `xai_grok.zig`, `google_gemini.zig`):
//! it keeps the head and body of each request it gets, in the order they
//! come, and answers each as the test set it: an event stream at once or
//! once the test releases it, an HTTP error, or never. Its tasks
//! run in one `std.Io.Group` that `stop` cancels, and every wait is on a
//! signal (RULES.md R3.9, R7.3).

const std = @import("std");

pub const max_requests = 8;

pub const Reply = union(enum) {
    /// A 200 event stream with this body, sent at once.
    events: []const u8,
    /// The same, sent once the test calls `release` with its index.
    held: []const u8,
    /// A 200 event stream whose headers are sent at once, then held open until `stop`.
    stalled_sse,
    /// An HTTP error with this status and JSON body, sent at once.
    refused: Refusal,
    /// No answer: the connection stays open until `stop`.
    silent,

    pub const Refusal = struct {
        /// The status line's code and reason, such as `503 Service Unavailable`.
        status: []const u8,
        body: []const u8,
    };
};

/// One request the server read. Owned by the server.
pub const Request = struct {
    head: []u8,
    body: []u8,

    /// The value of header `name`, matched without case. Borrowed.
    pub fn header(self: *const Request, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
        return null;
    }
};

pub const Server = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    listener: std.Io.net.Server,
    replies: []const Reply,
    group: std.Io.Group = .init,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    released: [max_requests]bool = @splat(false),
    requests: [max_requests]Request = undefined,
    count: usize = 0,
    /// The first error a connection task met, other than its cancel.
    failure: ?anyerror = null,

    /// Listens on the IPv4 loopback address and waits for one connection
    /// for each of `replies`, which must outlive the server. The caller
    /// frees the result with `stop`.
    pub fn start(alloc: std.mem.Allocator, io: std.Io, replies: []const Reply) !*Server {
        std.debug.assert(replies.len <= max_requests);
        const address: std.Io.net.IpAddress = .{ .ip4 = std.Io.net.Ip4Address.loopback(0) };
        var listener = try std.Io.net.IpAddress.listen(&address, io, .{ .reuse_address = true });
        const self = alloc.create(Server) catch |err| {
            listener.deinit(io);
            return err;
        };
        self.* = .{ .alloc = alloc, .io = io, .listener = listener, .replies = replies };
        errdefer self.stop();
        for (replies) |_| try self.group.concurrent(io, serveOne, .{self});
        return self;
    }

    /// Cancels every connection task, waits for each, and frees the server.
    pub fn stop(self: *Server) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
        for (self.requests[0..self.count]) |request| {
            self.alloc.free(request.head);
            self.alloc.free(request.body);
        }
        self.alloc.destroy(self);
    }

    /// The URL of `path` on this server. The caller frees it.
    pub fn url(self: *const Server, alloc: std.mem.Allocator, path: []const u8) ![]u8 {
        return alloc.print("http://{f}{s}", .{ self.listener.socket.address, path });
    }

    /// Waits until `count` requests came, and returns them.
    pub fn waitFor(self: *Server, count: usize) []const Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.count < count) self.changed.waitUncancelable(self.io, &self.mutex);
        return self.requests[0..self.count];
    }

    /// The requests so far.
    pub fn received(self: *Server) []const Request {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.requests[0..self.count];
    }

    /// Lets the held reply of request `index` go.
    pub fn release(self: *Server, index: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.released[index] = true;
        self.changed.broadcast(self.io);
    }

    fn serveOne(self: *Server) void {
        self.serve() catch |err| {
            // `stop` ends the tasks that still wait; a client that gave up,
            // such as past its deadline, closes its end first.
            if (err == error.Canceled or err == error.WriteFailed or err == error.ReadFailed or err == error.EndOfStream) return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.failure == null) self.failure = err;
        };
    }

    fn serve(self: *Server) !void {
        const io = self.io;
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        const index = try self.keep(&reader.interface);
        const status: []const u8, const kind: []const u8, const body: []const u8 = switch (self.replies[index]) {
            .events => |events| .{ "200 OK", "text/event-stream", events },
            .held => |events| held: {
                try self.waitReleased(index);
                break :held .{ "200 OK", "text/event-stream", events };
            },
            .stalled_sse => {
                var write_buffer: [256]u8 = undefined;
                var writer = stream.writer(io, &write_buffer);
                try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n");
                try writer.interface.flush();
                return self.waitReleased(max_requests);
            },
            .refused => |refusal| .{ refusal.status, "application/json", refusal.body },
            .silent => return self.waitReleased(max_requests),
        };
        var write_buffer: [4096]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.print(
            "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ status, kind, body.len, body },
        );
        try writer.interface.flush();
    }

    /// Waits, cancelably, until request `index` is released; an index past
    /// the last one is never released.
    fn waitReleased(self: *Server, index: usize) !void {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        while (index >= max_requests or !self.released[index]) try self.changed.wait(self.io, &self.mutex);
    }

    /// Reads one request and keeps it; returns its index.
    fn keep(self: *Server, reader: *std.Io.Reader) !usize {
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.alloc);
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
            if (head.items.len > 64 * 1024) return error.TestRequestHeadTooLarge;
            try head.append(self.alloc, try reader.takeByte());
        }
        var request: Request = .{ .head = &.{}, .body = &.{} };
        request.head = try head.toOwnedSlice(self.alloc);
        errdefer self.alloc.free(request.head);
        const length = std.fmt.parseUnsigned(usize, request.header("content-length") orelse "0", 10) catch return error.TestBadContentLength;
        request.body = try self.alloc.alloc(u8, length);
        errdefer self.alloc.free(request.body);
        try reader.readSliceAll(request.body);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const index = self.count;
        self.requests[index] = request;
        self.count += 1;
        self.changed.broadcast(self.io);
        return index;
    }
};

/// A Responses event stream whose message is `text`, with usage.
pub fn textEvents(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":" ++ comptime jsonString(text) ++ "}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":120,\"output_tokens\":18}}}\n\n";
}

/// `text` as a JSON string, quotes included.
pub fn jsonString(comptime text: []const u8) []const u8 {
    comptime var out: []const u8 = "\"";
    inline for (text) |byte| out = out ++ switch (byte) {
        '"' => "\\\"",
        '\\' => "\\\\",
        else => &[_]u8{byte},
    };
    return out ++ "\"";
}

test "a server that no request reaches stops at once" {
    const server = try Server.start(std.testing.allocator, std.testing.io, &.{ .silent, .{ .events = "" } });
    server.stop();
}

/// An `Io` that counts socket closes and passes only the first one on, so a
/// second close of the same descriptor fails the test instead of the process.
const CloseCounter = struct {
    var base: std.Io = undefined;
    var vtable: std.Io.VTable = undefined;
    var closes: usize = 0;

    fn io(real: std.Io) std.Io {
        base = real;
        closes = 0;
        vtable = real.vtable.*;
        vtable.netClose = netClose;
        return .{ .userdata = real.userdata, .vtable = &vtable };
    }

    fn netClose(userdata: ?*anyopaque, sockets: []const std.Io.net.Socket) void {
        closes += 1;
        if (closes == 1) base.vtable.netClose(userdata, sockets);
    }
};

test "a server whose tasks cannot start closes its listener once" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const io = CloseCounter.io(threaded.io());
    try std.testing.expectError(error.ConcurrencyUnavailable, Server.start(std.testing.allocator, io, &.{.silent}));
    try std.testing.expectEqual(1, CloseCounter.closes);
}
