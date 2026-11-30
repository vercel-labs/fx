//! Reads the client's input on a thread of its own while the reader's thread
//! waits inside a request, such as for the model catalog's load. Nothing else
//! reads the input then, so without it EOF and a cancel would wait for the
//! load (RULES R2.4, R2.5). The end of the input, or a cancel of the waiting
//! request, sets the wait's cancel flag. Every byte it reads stays in the
//! reader's buffer, and the reader handles each line after the wait, in
//! order, as if it had read it itself (`tests/tla/acp_eof/CatalogWait.tla`).

const std = @import("std");
const builtin = @import("builtin");
const jsonrpc = @import("jsonrpc.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Watch = struct {
    alloc: Allocator,
    /// Null when nothing reads the client's input, as outside the read loop.
    /// While the thread runs, only the thread touches it.
    reader: ?*jsonrpc.Reader,
    /// The request that waits. A `$/cancel_request` for it ends the wait, and
    /// so does a `session/cancel` of the session a `session/load` or
    /// `session/resume` opens.
    request: ?*const jsonrpc.Message,
    /// The wait's cancel flag.
    cancelled: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    /// `stop` writes to it to wake the thread.
    stop_pipe: [2]std.posix.fd_t = .{ -1, -1 },

    /// Starts the thread. The watch must stay where it is until `stop`. After
    /// the end of the input it only sets the flag. A reader that reads
    /// through a callback, such as libfx's, has no file to wait on, so its
    /// wait goes on as before.
    pub fn start(self: *Watch) void {
        const reader = self.reader orelse return;
        if (reader.ended) {
            self.cancelled.store(true, .seq_cst);
            return;
        }
        if (comptime builtin.single_threaded) return;
        if (reader.fd == null) return;
        self.stop_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            return;
        };
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            self.closeStopPipe();
            return;
        };
    }

    /// Ends the thread and gives the reader back to the reader's thread.
    pub fn stop(self: *Watch) void {
        const thread = self.thread orelse return;
        const byte = [1]u8{0};
        _ = std.c.write(self.stop_pipe[1], &byte, 1);
        thread.join();
        self.thread = null;
        self.closeStopPipe();
    }

    fn closeStopPipe(self: *Watch) void {
        _ = std.c.close(self.stop_pipe[0]);
        _ = std.c.close(self.stop_pipe[1]);
        self.stop_pipe = .{ -1, -1 };
    }

    /// Reads until the input ends, a line cancels the request, the buffer is
    /// full, or `stop` wakes it. It checks the lines already in the buffer
    /// first: the client can send a cancel together with its request.
    fn run(self: *Watch) void {
        const reader = self.reader.?;
        // How much of `reader.unread()` was checked for cancels.
        var checked: usize = 0;
        while (true) {
            const rest = reader.unread()[checked..];
            var lines = rest;
            while (std.mem.findScalar(u8, lines, '\n')) |end| {
                if (cancels(self.alloc, lines[0..end], self.request)) {
                    debug_trace.logf("acp", "input watch: the waiting request was cancelled", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                }
                lines = lines[end + 1 ..];
            }
            checked += rest.len - lines.len;

            var fds = [_]std.posix.pollfd{
                .{ .fd = reader.fd.?, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.stop_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = std.posix.poll(&fds, -1) catch |err| {
                debug_trace.logf("acp", "input watch stopped err={s}", .{@errorName(err)});
                return;
            };
            if (fds[1].revents != 0) return;
            if (fds[0].revents == 0) continue;
            // macOS does not poll some devices. A read there could block
            // past `stop`, so the reader reads after the wait, as without the
            // watch.
            if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                debug_trace.logf("acp", "input watch stopped: the input cannot be polled", .{});
                return;
            }
            switch (reader.readAhead()) {
                .read => {},
                .ended => {
                    debug_trace.logf("acp", "input watch: the input ended", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                },
                // The reader takes the rest of the line itself after the wait.
                .full => {
                    debug_trace.logf("acp", "input watch stopped: a line fills the buffer bytes={d}", .{reader.unread().len});
                    return;
                },
            }
        }
    }
};

/// Whether `line`, a message from the client, cancels `request`.
fn cancels(alloc: Allocator, line: []const u8, request: ?*const jsonrpc.Message) bool {
    const waiting = request orelse return false;
    // Most lines are not cancels; only these are parsed.
    if (std.mem.find(u8, line, "cancel") == null) return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, line, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const message = parsed.value.object;
    // A cancel is a notification.
    if (message.get("id") != null) return false;
    const method = message.get("method") orelse return false;
    const params = message.get("params") orelse return false;
    if (method != .string or params != .object) return false;
    if (std.mem.eql(u8, method.string, "$/cancel_request")) {
        const named = jsonrpc.RequestId.fromJson(params.object.get("requestId") orelse return false) orelse return false;
        const id = waiting.id orelse return false;
        return id.eql(named);
    }
    if (std.mem.eql(u8, method.string, "session/cancel")) {
        const named = params.object.get("sessionId") orelse return false;
        if (named != .string) return false;
        return opensSession(alloc, waiting, named.string);
    }
    return false;
}

/// Whether `request` is a `session/load` or `session/resume` of `session_id`.
fn opensSession(alloc: Allocator, request: *const jsonrpc.Message, session_id: []const u8) bool {
    if (!std.mem.eql(u8, request.method, "session/load") and !std.mem.eql(u8, request.method, "session/resume")) return false;
    const raw = request.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const opened = parsed.value.object.get("sessionId") orelse return false;
    return opened == .string and std.mem.eql(u8, opened.string, session_id);
}

test "a $/cancel_request ends the wait of the request it names, and only that one" {
    const alloc = std.testing.allocator;
    var numbered = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &numbered);
    var named = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":\"seven\",\"method\":\"initialize\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &named);

    try std.testing.expect(cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":7}}", &numbered));
    try std.testing.expect(cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":\"seven\"}}", &named));
    // Another request, an id of another kind, a request rather than a
    // notification, and lines that are not cancels.
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":8}}", &numbered));
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":\"7\"}}", &numbered));
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"$/cancel_request\",\"params\":{\"requestId\":7}}", &numbered));
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/list\",\"params\":{}}", &numbered));
    try std.testing.expect(!cancels(alloc, "{\"cancel\"", &numbered));
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":7}}", null));
}

test "a session/cancel ends the wait of a session/load or session/resume of its session only" {
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s-1\"}}";
    for ([_][]const u8{ "session/load", "session/resume" }) |method| {
        const line = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"{s}\",\"params\":{{\"sessionId\":\"s-1\"}}}}", .{method});
        defer alloc.free(line);
        var request = try jsonrpc.parseMessage(alloc, line);
        defer jsonrpc.freeMessage(alloc, &request);
        try std.testing.expect(cancels(alloc, cancel, &request));
        try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s-2\"}}", &request));
    }
    // A new session has no session for it to name.
    var created = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{\"sessionId\":\"s-1\"}}");
    defer jsonrpc.freeMessage(alloc, &created);
    try std.testing.expect(!cancels(alloc, cancel, &created));
}

/// A reader over a pipe, as the read loop's is over stdin.
const PipeInput = struct {
    fds: [2]std.posix.fd_t,
    reader: jsonrpc.Reader,
    /// Counted on the watch's thread.
    reads: std.atomic.Value(usize) = .init(0),

    fn init(self: *PipeInput) !void {
        self.* = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }), .reader = undefined };
        self.reader = jsonrpc.Reader.initCallback(self, read);
        self.reader.fd = self.fds[0];
    }

    fn deinit(self: *PipeInput) void {
        _ = std.c.close(self.fds[0]);
        if (self.fds[1] >= 0) _ = std.c.close(self.fds[1]);
    }

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *PipeInput = @ptrCast(@alignCast(raw.?));
        const count = std.posix.read(self.fds[0], destination) catch 0;
        _ = self.reads.fetchAdd(1, .seq_cst);
        return count;
    }

    /// Waits, up to 10 s of real time, until the watch has read `count` times.
    fn awaitReads(self: *PipeInput, count: usize) !void {
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        while (self.reads.load(.seq_cst) < count) {
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestWatchDidNotRead;
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
    }

    fn send(self: *PipeInput, bytes: []const u8) !void {
        if (std.c.write(self.fds[1], bytes.ptr, bytes.len) != @as(isize, @intCast(bytes.len))) return error.TestUnexpectedResult;
    }

    fn end(self: *PipeInput) void {
        _ = std.c.close(self.fds[1]);
        self.fds[1] = -1;
    }

    fn expectLine(self: *PipeInput, alloc: Allocator, expected: []const u8) !void {
        const got = (try self.reader.readLine(alloc)) orelse return error.TestExpectedLine;
        switch (got) {
            .line => |line| {
                defer alloc.free(line);
                try std.testing.expectEqualStrings(expected, line);
            },
            .overflow => return error.TestUnexpectedResult,
        }
    }
};

test "the end of the input ends the wait, and the reader still returns each line read during it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try input.send("{\"id\":3}\n{\"id\":4}\n{\"id\"");
    input.end();
    // The thread ends on its own at the end of the input.
    watch.thread.?.join();
    watch.thread = null;
    watch.closeStopPipe();

    try std.testing.expect(watch.cancelled.load(.seq_cst));
    const reads = input.reads.load(.seq_cst);
    try input.expectLine(alloc, "{\"id\":3}");
    try input.expectLine(alloc, "{\"id\":4}");
    // The cut line is dropped at the end, as without the watch, and nothing
    // reads after the end.
    try std.testing.expect((try input.reader.readLine(alloc)) == null);
    try std.testing.expectEqual(reads, input.reads.load(.seq_cst));

    // A wait that starts after the end is cancelled at once.
    var later: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    later.start();
    defer later.stop();
    try std.testing.expect(later.cancelled.load(.seq_cst));
    try std.testing.expect(later.thread == null);
}

test "a cancel ends the wait, also one the reader read with the request" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}";
    for ([_]bool{ false, true }) |read_with_request| {
        var input: PipeInput = undefined;
        try input.init();
        defer input.deinit();
        const sent = try alloc.print("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{{}}}}\n{{\"id\":3}}\n{s}\n", .{if (read_with_request) cancel else "{\"id\":4}"});
        defer alloc.free(sent);
        try input.send(sent);
        const line = (try input.reader.readLine(alloc)).?.line;
        defer alloc.free(line);
        var request = try jsonrpc.parseMessage(alloc, line);
        defer jsonrpc.freeMessage(alloc, &request);

        var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
        watch.start();
        if (!read_with_request) try input.send(cancel ++ "\n");
        // The input ends after the cancel, so a watch that missed the cancel
        // would read the end, and the check below fails rather than hangs.
        input.end();
        // The thread ends on its own once it reads the cancel.
        watch.thread.?.join();
        watch.thread = null;
        watch.closeStopPipe();

        try std.testing.expect(watch.cancelled.load(.seq_cst));
        try input.expectLine(alloc, "{\"id\":3}");
        try input.expectLine(alloc, if (read_with_request) cancel else "{\"id\":4}");
        if (!read_with_request) try input.expectLine(alloc, cancel);
        // The cancel, not the end of the input, ended the watch.
        try std.testing.expect(!input.reader.ended);
    }
}

test "stop keeps the lines the watch read for the reader" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try input.send("{\"id\":3}\n{\"id\":4}\n");
    try input.awaitReads(1);
    // The wait ends with the load, with no EOF and no cancel.
    watch.stop();
    // So a reader that lost the lines reads the end, and the check fails
    // rather than hangs.
    input.end();

    try std.testing.expect(!watch.cancelled.load(.seq_cst));
    try input.expectLine(alloc, "{\"id\":3}");
    try input.expectLine(alloc, "{\"id\":4}");
    // Both came from the watch's one read.
    try std.testing.expectEqual(@as(usize, 1), input.reads.load(.seq_cst));
    try std.testing.expect((try input.reader.readLine(alloc)) == null);
}

test "stop ends a watch that read nothing and leaves the input to the reader" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try std.testing.expect(watch.thread != null);
    watch.stop();

    try std.testing.expect(!watch.cancelled.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), input.reads.load(.seq_cst));
    try input.send("{\"id\":3}\n");
    try input.expectLine(alloc, "{\"id\":3}");
}

test "a watch outside the read loop, or of a reader with no file, starts nothing" {
    const alloc = std.testing.allocator;
    var outside: Watch = .{ .alloc = alloc, .reader = null, .request = null };
    outside.start();
    defer outside.stop();
    try std.testing.expect(outside.thread == null);

    const Empty = struct {
        fn read(_: ?*anyopaque, _: []u8) usize {
            return 0;
        }
    };
    var callback = jsonrpc.Reader.initCallback(null, Empty.read);
    var watch: Watch = .{ .alloc = alloc, .reader = &callback, .request = null };
    watch.start();
    defer watch.stop();
    try std.testing.expect(watch.thread == null);
    try std.testing.expect(!watch.cancelled.load(.seq_cst));
}
