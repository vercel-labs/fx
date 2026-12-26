//! Reads the client's input in a task of its own while the reader's thread
//! waits inside a request, such as for the model catalog's load. Nothing else
//! reads the input then, so without it EOF and a cancel would wait for the
//! load (RULES D6, RULES P2). The end of the input, or a cancel of the waiting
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
    /// While the task runs, only the task touches it.
    reader: ?*jsonrpc.Reader,
    /// The request that waits. A `$/cancel_request` for it ends the wait, and
    /// so does a `session/cancel` of the session a `session/load` or
    /// `session/resume` opens or a `session/prompt` runs in.
    request: ?*const jsonrpc.Message,
    /// The wait's cancel flag.
    cancelled: std.atomic.Value(bool) = .init(false),
    /// The task that runs `run`, from `start` until `stop` awaits it.
    task: ?std.Io.Future(void) = null,
    /// `stop` writes to it to wake the task.
    stop_pipe: [2]std.posix.fd_t = .{ -1, -1 },

    /// Starts the task. The watch must stay where it is until `stop`. After
    /// the end of the input it only sets the flag. A reader that reads
    /// through a callback, such as libfx's, has no file to wait on, and an Io
    /// that cannot run the task beside this thread starts nothing, so their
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
        self.task = std.Io.concurrent(io_mod.getIo(), run, .{self}) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            self.closeStopPipe();
            return;
        };
    }

    /// Ends the task and gives the reader back to the reader's thread.
    pub fn stop(self: *Watch) void {
        const task = if (self.task) |*task| task else return;
        const byte = [1]u8{0};
        _ = std.c.write(self.stop_pipe[1], &byte, 1);
        task.await(io_mod.getIo());
        self.task = null;
        self.closeStopPipe();
    }

    fn closeStopPipe(self: *Watch) void {
        _ = std.c.close(self.stop_pipe[0]);
        _ = std.c.close(self.stop_pipe[1]);
        self.stop_pipe = .{ -1, -1 };
    }

    /// Reads until the input ends, a line cancels the request, the read ahead
    /// holds its limit (`Reader.read_ahead_limit`), or `stop` wakes it. It checks the lines already in the buffer
    /// first: the client can send a cancel together with its request.
    fn run(self: *Watch) void {
        const reader = self.reader.?;
        // How much of `reader.unread()` was checked for cancels.
        var checked: usize = 0;
        while (true) {
            if (self.checkLines(reader, &checked)) return;

            var fds = [_]std.posix.pollfd{
                .{ .fd = reader.fd.?, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.stop_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = std.posix.poll(&fds, -1) catch |err| {
                debug_trace.logf("acp", "input watch stopped err={s}", .{@errorName(err)});
                return;
            };
            // macOS does not poll some devices. A read there could block
            // past `stop`, so the reader reads after the wait, as without the
            // watch.
            if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                debug_trace.logf("acp", "input watch stopped: the input cannot be polled", .{});
                return;
            }
            if (fds[1].revents != 0) {
                // The input can be ready in the same poll as the stop: a
                // cancel or EOF that came before the wait ended still counts.
                if (fds[0].revents != 0) self.readArrived(reader, &checked);
                return;
            }
            if (fds[0].revents == 0) continue;
            if (!self.readAhead(reader)) return;
        }
    }

    /// Checks the lines in `reader.unread()` past `checked.*` for a cancel of
    /// the request, sets the flag on one, and returns whether it did.
    fn checkLines(self: *Watch, reader: *jsonrpc.Reader, checked: *usize) bool {
        const rest = reader.unread()[checked.*..];
        var lines = rest;
        while (std.mem.findScalar(u8, lines, '\n')) |end| {
            if (cancels(self.alloc, lines[0..end], self.request)) {
                debug_trace.logf("acp", "input watch: the waiting request was cancelled", .{});
                self.cancelled.store(true, .seq_cst);
                return true;
            }
            lines = lines[end + 1 ..];
        }
        checked.* += rest.len - lines.len;
        return false;
    }

    /// Reads all the input that has arrived, EOF included, and checks it for
    /// a cancel, before the watch ends on its stop
    /// (`tests/tla/acp_eof/CatalogWait.tla` `WatchLastRead`). Each read
    /// follows a poll that says it does not block, and the read ahead's
    /// limit bounds the reads.
    fn readArrived(self: *Watch, reader: *jsonrpc.Reader, checked: *usize) void {
        while (true) {
            if (!self.readAhead(reader)) return;
            if (self.checkLines(reader, checked)) return;
            var input = [_]std.posix.pollfd{.{ .fd = reader.fd.?, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&input, 0) catch |err| {
                debug_trace.logf("acp", "input watch stopped err={s}", .{@errorName(err)});
                return;
            };
            if (ready == 0 or input[0].revents & std.posix.POLL.NVAL != 0) return;
        }
    }

    /// Reads once more into the reader's buffer. Returns whether the watch
    /// goes on: not at the end of the input, which sets the flag, nor when
    /// the read ahead is full.
    fn readAhead(self: *Watch, reader: *jsonrpc.Reader) bool {
        switch (reader.readAhead(self.alloc)) {
            .read => return true,
            .ended => {
                debug_trace.logf("acp", "input watch: the input ended", .{});
                self.cancelled.store(true, .seq_cst);
                return false;
            },
            // The read ahead holds its limit, one frame's, or memory ran
            // out. The reader takes the rest itself after the wait, which
            // then goes on until the load ends.
            .full => {
                debug_trace.logf("acp", "input watch stopped: the read ahead is full bytes={d}", .{reader.unread().len});
                return false;
            },
        }
    }
};

/// Whether `line`, a message from the client, cancels `request`. The line is
/// read as the reader reads it (`jsonrpc.parseMessage`), so a frame the reader
/// refuses, such as one nested deeper than `jsonrpc.max_value_depth`, ends
/// nothing here either.
fn cancels(alloc: Allocator, line: []const u8, request: ?*const jsonrpc.Message) bool {
    const waiting = request orelse return false;
    // Most lines are not cancels; only these are parsed.
    if (std.mem.find(u8, line, "cancel") == null) return false;
    var message = jsonrpc.parseMessage(alloc, line) catch return false;
    defer jsonrpc.freeMessage(alloc, &message);
    // A cancel is a notification.
    if (message.id != null) return false;
    const raw = message.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const params = parsed.value.object;
    if (std.mem.eql(u8, message.method, "$/cancel_request")) {
        const named = jsonrpc.RequestId.fromJson(params.get("requestId") orelse return false) orelse return false;
        const id = waiting.id orelse return false;
        return id.eql(named);
    }
    if (std.mem.eql(u8, message.method, "session/cancel")) {
        const named = params.get("sessionId") orelse return false;
        if (named != .string) return false;
        return waitsInSession(alloc, waiting, named.string);
    }
    return false;
}

/// Whether `request` is a `session/load` or `session/resume` of
/// `session_id`, or a `session/prompt` to it, such as the first prompt that
/// waits for the catalog (`catalog_update.beforePrompt`): a `session/cancel`
/// of the session cancels the prompt.
fn waitsInSession(alloc: Allocator, request: *const jsonrpc.Message, session_id: []const u8) bool {
    const methods = [_][]const u8{ "session/load", "session/resume", "session/prompt" };
    for (methods) |method| {
        if (std.mem.eql(u8, request.method, method)) break;
    } else return false;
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

test "a cancel the reader refuses ends nothing: params nested past the depth limit, or a result beside the method" {
    const alloc = std.testing.allocator;
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);
    // Inside the params object, `levels` arrays nest the params `levels + 1`
    // deep, one past the limit at `max_value_depth`.
    for ([_]usize{ jsonrpc.max_value_depth - 1, jsonrpc.max_value_depth }) |levels| {
        const arrays = try alloc.alloc(u8, 2 * levels);
        defer alloc.free(arrays);
        @memset(arrays[0..levels], '[');
        @memset(arrays[levels..], ']');
        const line = try alloc.print("{{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{{\"requestId\":7,\"padding\":{s}}}}}", .{arrays});
        defer alloc.free(line);
        try std.testing.expectEqual(levels < jsonrpc.max_value_depth, cancels(alloc, line, &request));
    }
    try std.testing.expect(!cancels(alloc, "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":7},\"result\":1}", &request));
}

test "a session/cancel ends the wait of a session/load, session/resume or session/prompt of its session only" {
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s-1\"}}";
    for ([_][]const u8{ "session/load", "session/resume", "session/prompt" }) |method| {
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
    /// Counted in the watch's task.
    reads: std.atomic.Value(usize) = .init(0),
    /// When set, each read waits for `release` first, so a test can catch
    /// the watch inside a read.
    hold: bool = false,
    in_read: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    /// When set, the watch's first read takes at most this many bytes, so
    /// what the test sends after them waits in the pipe.
    first_read_bytes: ?usize = null,

    fn init(self: *PipeInput) !void {
        self.* = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }), .reader = undefined };
        self.reader = jsonrpc.Reader.initCallback(self, read);
        self.reader.fd = self.fds[0];
    }

    fn deinit(self: *PipeInput) void {
        self.reader.deinit();
        _ = std.c.close(self.fds[0]);
        if (self.fds[1] >= 0) _ = std.c.close(self.fds[1]);
    }

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *PipeInput = @ptrCast(@alignCast(raw.?));
        if (self.hold) {
            self.in_read.store(true, .seq_cst);
            // A read the test never releases ends the input, so the test
            // fails rather than hangs.
            awaitFlag(&self.release) catch {
                self.in_read.store(false, .seq_cst);
                return 0;
            };
        }
        const first_limit = if (self.reads.load(.seq_cst) == 0) self.first_read_bytes else null;
        const count = std.posix.read(self.fds[0], destination[0..@min(destination.len, first_limit orelse destination.len)]) catch 0;
        _ = self.reads.fetchAdd(1, .seq_cst);
        self.in_read.store(false, .seq_cst);
        return count;
    }

    /// Waits, up to 10 s of real time, until `flag` is set.
    fn awaitFlag(flag: *const std.atomic.Value(bool)) !void {
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        while (!flag.load(.seq_cst)) {
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestFlagNotSet;
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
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

    /// Blocks while the pipe is full, until a reader takes enough.
    fn send(self: *PipeInput, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            const written = std.c.write(self.fds[1], rest.ptr, rest.len);
            if (written <= 0) return error.TestUnexpectedResult;
            rest = rest[@intCast(written)..];
        }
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

/// Waits for a watch that ends on its own, at the end of the input, a cancel,
/// or the read ahead's limit, without waking it as `stop` does.
fn awaitOwnEnd(watch: *Watch) void {
    watch.task.?.await(io_mod.getIo());
    watch.task = null;
    watch.closeStopPipe();
}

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
    // The task ends on its own at the end of the input.
    awaitOwnEnd(&watch);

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
    try std.testing.expect(later.task == null);
}

test "an input that cannot be polled stops the watch before it reads, and the reader takes the input after the wait" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);
    // A watch that read this cancel would end the wait, and the task with it.
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}";
    try input.send(cancel ++ "\n");
    // poll reports a descriptor that is not open as it reports a device it
    // cannot wait on, such as a terminal on macOS: POLLNVAL.
    input.reader.fd = std.math.maxInt(std.posix.fd_t);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    // The task ends on its own, without a read.
    awaitOwnEnd(&watch);

    try std.testing.expect(!watch.cancelled.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), input.reads.load(.seq_cst));
    try input.expectLine(alloc, cancel);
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
        // The task ends on its own once it reads the cancel.
        awaitOwnEnd(&watch);

        try std.testing.expect(watch.cancelled.load(.seq_cst));
        try input.expectLine(alloc, "{\"id\":3}");
        try input.expectLine(alloc, if (read_with_request) cancel else "{\"id\":4}");
        if (!read_with_request) try input.expectLine(alloc, cancel);
        // The cancel, not the end of the input, ended the watch.
        try std.testing.expect(!input.reader.ended);
    }
}

test "a cancel or EOF ready in the same poll as the stop still ends the wait, also EOF behind lines" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}";
    const first = "{\"id\":3}\n";
    // EOF behind lines shows only on a read after the one that takes them.
    const Case = struct { lines_before: usize, ends: bool };
    for ([_]Case{
        .{ .lines_before = 0, .ends = false },
        .{ .lines_before = 0, .ends = true },
        .{ .lines_before = 1, .ends = true },
        .{ .lines_before = 50, .ends = true },
    }) |case| {
        const ends = case.ends;
        var input: PipeInput = undefined;
        try input.init();
        defer input.deinit();
        var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
        defer jsonrpc.freeMessage(alloc, &request);

        input.hold = true;
        input.first_read_bytes = first.len;
        var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
        watch.start();
        try input.send(first);
        try PipeInput.awaitFlag(&input.in_read);
        // While the watch reads the first line, the cancel or EOF and the
        // stop both arrive, so its next poll finds the two ready at once.
        const before = try testLines(alloc, case.lines_before);
        defer alloc.free(before);
        try input.send(before);
        if (ends) input.end() else try input.send(cancel ++ "\n");
        _ = std.c.write(watch.stop_pipe[1], &[1]u8{0}, 1);
        input.release.store(true, .seq_cst);
        watch.stop();

        try std.testing.expect(watch.cancelled.load(.seq_cst));
        try input.expectLine(alloc, "{\"id\":3}");
        if (case.lines_before > 0) try expectTestLines(&input, alloc, case.lines_before);
        if (ends) {
            try std.testing.expect((try input.reader.readLine(alloc)) == null);
        } else {
            try input.expectLine(alloc, cancel);
        }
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
    try std.testing.expect(watch.task != null);
    watch.stop();

    try std.testing.expect(!watch.cancelled.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), input.reads.load(.seq_cst));
    try input.send("{\"id\":3}\n");
    try input.expectLine(alloc, "{\"id\":3}");
}

test "stop returns only once the watch's task has ended, also when the task is inside a read" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    input.hold = true;
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try input.send("{\"id\":3}\n");
    // The watch's task is inside its read, held there.
    try PipeInput.awaitFlag(&input.in_read);
    const Stopper = struct {
        fn run(target: *Watch, returned: *std.atomic.Value(bool)) void {
            target.stop();
            returned.store(true, .seq_cst);
        }
    };
    var returned = std.atomic.Value(bool).init(false);
    const stopper = try std.Thread.spawn(.{}, Stopper.run, .{ &watch, &returned });
    // A stop that does not await the task returns within this window, while
    // the read is still held. A stop that awaits it returns only after the
    // release below, so the window adds no wait to what the test proves.
    const window_end_ms = io_mod.milliTimestamp() + 200;
    while (!returned.load(.seq_cst) and io_mod.milliTimestamp() < window_end_ms) {
        // A failed yield only spins once more.
        std.Thread.yield() catch {};
    }
    const returned_during_read = returned.load(.seq_cst);
    input.release.store(true, .seq_cst);
    stopper.join();

    try std.testing.expect(!returned_during_read);
    try std.testing.expect(watch.task == null);
    // The line the held read took is the reader's.
    input.end();
    try input.expectLine(alloc, "{\"id\":3}");
    try std.testing.expect((try input.reader.readLine(alloc)) == null);
}

/// From `install` until `deinit`, `io_mod.getIo()` counts the tasks it is
/// asked to start with `concurrent` and the futures it awaits. With
/// `.refuse = true` it starts none: `concurrent` fails with
/// `error.ConcurrencyUnavailable`, as on an Io that cannot run a task beside
/// its caller.
const CountingIo = struct {
    previous: ?std.Io,

    var vtable: std.Io.VTable = undefined;
    var base: std.Io = undefined;
    var refuse: bool = false;
    var asked: std.atomic.Value(u32) = .init(0);
    var awaited: std.atomic.Value(u32) = .init(0);

    fn install(options: struct { refuse: bool = false }) CountingIo {
        base = io_mod.getIo();
        vtable = base.vtable.*;
        vtable.concurrent = concurrent;
        vtable.await = countAwait;
        refuse = options.refuse;
        asked.store(0, .seq_cst);
        awaited.store(0, .seq_cst);
        return .{ .previous = io_mod.replaceIoForTest(.{ .userdata = base.userdata, .vtable = &vtable }) };
    }

    fn deinit(self: *CountingIo) void {
        io_mod.restoreIoForTest(self.previous);
    }

    fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        _ = asked.fetchAdd(1, .seq_cst);
        if (refuse) return error.ConcurrencyUnavailable;
        return base.vtable.concurrent(userdata, result_len, result_alignment, context, context_alignment, start);
    }

    fn countAwait(userdata: ?*anyopaque, any_future: *std.Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
        _ = awaited.fetchAdd(1, .seq_cst);
        base.vtable.await(userdata, any_future, result, result_alignment);
    }
};

test "the watch runs as a task of the Io, and stop awaits it" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var counting = CountingIo.install(.{});
    defer counting.deinit();
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try std.testing.expectEqual(@as(u32, 1), CountingIo.asked.load(.seq_cst));
    // The task reads what the client sends, so it is the one that runs.
    try input.send("{\"id\":3}\n");
    try input.awaitReads(1);
    try std.testing.expectEqual(@as(u32, 0), CountingIo.awaited.load(.seq_cst));
    watch.stop();
    try std.testing.expectEqual(@as(u32, 1), CountingIo.awaited.load(.seq_cst));
    input.end();
    try input.expectLine(alloc, "{\"id\":3}");
}

/// The number of file descriptors the process has open.
fn openFileDescriptorCount() !usize {
    const path = switch (builtin.target.os.tag) {
        .linux => "/proc/self/fd",
        .macos => "/dev/fd",
        else => return error.SkipZigTest,
    };
    var dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), path, .{ .iterate = true });
    defer dir.close(io_mod.getIo());
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io_mod.getIo())) |_| count += 1;
    return count;
}

test "an Io that cannot start the watch's task leaves no task and no open pipe, and stop does nothing" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(dir);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ dir, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    var refusing = CountingIo.install(.{ .refuse = true });
    defer refusing.deinit();
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);

    const open_before = try openFileDescriptorCount();
    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    try std.testing.expectEqual(@as(u32, 1), CountingIo.asked.load(.seq_cst));
    try std.testing.expect(watch.task == null);
    try std.testing.expectEqual([2]std.posix.fd_t{ -1, -1 }, watch.stop_pipe);
    try std.testing.expectEqual(open_before, try openFileDescriptorCount());
    // With no task, `stop` has nothing to wake or await.
    watch.stop();
    try std.testing.expectEqual(@as(u32, 0), CountingIo.awaited.load(.seq_cst));
    try std.testing.expect(watch.task == null);
    try std.testing.expectEqual([2]std.posix.fd_t{ -1, -1 }, watch.stop_pipe);
    try std.testing.expectEqual(open_before, try openFileDescriptorCount());

    // The wait goes on as without the watch: nothing read the input, and the
    // reader takes it after the wait.
    try input.send("{\"id\":3}\n");
    input.end();
    try std.testing.expect(!watch.cancelled.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), input.reads.load(.seq_cst));
    try input.expectLine(alloc, "{\"id\":3}");

    // The trace says why the watch did not start, and nothing more of it.
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "input watch"));
    try std.testing.expect(std.mem.find(u8, trace, "input watch not started err=ConcurrencyUnavailable") != null);
}

/// `count` lines, `{"id":0}` to `{"id":count-1}`, each with its newline.
fn testLines(alloc: Allocator, count: usize) ![]u8 {
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    for (0..count) |id| try bytes.writer.print("{{\"id\":{d}}}\n", .{id});
    return bytes.toOwnedSlice();
}

fn expectTestLines(input: *PipeInput, alloc: Allocator, count: usize) !void {
    for (0..count) |id| {
        const expected = try alloc.print("{{\"id\":{d}}}", .{id});
        defer alloc.free(expected);
        try input.expectLine(alloc, expected);
    }
}

test "a cancel behind more than 64 KiB of other lines still ends the wait, and the reader takes every line" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}";
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);
    const count = 15_000;
    const lines = try testLines(alloc, count);
    defer alloc.free(lines);
    try std.testing.expect(lines.len > 2 * 64 * 1024);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    // The pipe holds less than this, so the send goes on only as the watch
    // reads; another thread sends, so a watch that stops early fails the
    // checks below rather than hanging the test.
    const sender = try std.Thread.spawn(.{}, sendThenEnd, .{ &input, lines, cancel ++ "\n" });
    // The task ends on its own once it reads the cancel.
    awaitOwnEnd(&watch);
    const cancelled = watch.cancelled.load(.seq_cst);
    const ended = input.reader.ended;
    // The reader takes what the watch left, which lets the sender finish.
    try expectTestLines(&input, alloc, count);
    try input.expectLine(alloc, cancel);
    sender.join();

    try std.testing.expect(cancelled);
    try std.testing.expect(!ended);
    try std.testing.expect((try input.reader.readLine(alloc)) == null);
}

/// Sends `bytes`, then `last`, then ends the input, from a thread of its own.
fn sendThenEnd(input: *PipeInput, bytes: []const u8, last: []const u8) void {
    input.send(bytes) catch return;
    input.send(last) catch return;
    input.end();
}

test "past the read ahead's limit the watch stops reading, and the reader takes every line itself" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const cancel = "{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel_request\",\"params\":{\"requestId\":2}}";
    var input: PipeInput = undefined;
    try input.init();
    defer input.deinit();
    input.reader.read_ahead_limit = 128 * 1024;
    var request = try jsonrpc.parseMessage(alloc, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{}}");
    defer jsonrpc.freeMessage(alloc, &request);
    // More than the limit and a full pipe: the sender still waits when the
    // watch stops.
    const count = 20_000;
    const lines = try testLines(alloc, count);
    defer alloc.free(lines);
    try std.testing.expect(lines.len > 128 * 1024 + 64 * 1024);

    var watch: Watch = .{ .alloc = alloc, .reader = &input.reader, .request = &request };
    watch.start();
    // The watch stops at the limit, so the rest waits in the pipe until the
    // reader takes it: another thread sends.
    const sender = try std.Thread.spawn(.{}, sendThenEnd, .{ &input, lines, cancel ++ "\n" });
    // The task ends on its own at the limit, without the cancel.
    awaitOwnEnd(&watch);
    const cancelled = watch.cancelled.load(.seq_cst);
    const held = input.reader.unread().len;
    // The reader takes the rest, which lets the sender finish.
    try expectTestLines(&input, alloc, count);
    try input.expectLine(alloc, cancel);
    sender.join();

    try std.testing.expect(!cancelled);
    try std.testing.expectEqual(@as(usize, 128 * 1024), held);
    try std.testing.expect((try input.reader.readLine(alloc)) == null);
}

test "a watch outside the read loop, or of a reader with no file, starts nothing" {
    const alloc = std.testing.allocator;
    var outside: Watch = .{ .alloc = alloc, .reader = null, .request = null };
    outside.start();
    defer outside.stop();
    try std.testing.expect(outside.task == null);

    const Empty = struct {
        fn read(_: ?*anyopaque, _: []u8) usize {
            return 0;
        }
    };
    var callback = jsonrpc.Reader.initCallback(null, Empty.read);
    var watch: Watch = .{ .alloc = alloc, .reader = &callback, .request = null };
    watch.start();
    defer watch.stop();
    try std.testing.expect(watch.task == null);
    try std.testing.expect(!watch.cancelled.load(.seq_cst));
}
