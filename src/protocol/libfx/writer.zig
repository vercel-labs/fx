//! The writer of a connection's frames: each frame one line, to standard
//! output or to a host's callback, with one lock, and later notifications
//! dropped once the client closes its end. The fx host and the bindings both
//! write frames through it. The frames are `src/protocol/jsonrpc.zig`'s.
const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const io_mod = @import("../../libfx/lib.zig").io_mod;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;
const host_target = @import("../../libfx/lib.zig").host_target;

const Allocator = std.mem.Allocator;
const RequestId = jsonrpc.RequestId;
const RpcError = jsonrpc.RpcError;

pub const Writer = struct {
    pub const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;

    const Callback = struct {
        context: ?*anyopaque,
        write_fn: WriteFn,
    };

    mutex: std.Io.Mutex = .init,
    stdout: std.Io.File,
    callback: ?Callback = null,
    /// Set once a write fails because the client closed its end
    /// (`error.BrokenPipe`). Later notifications are dropped, so a turn that
    /// goes on after its client left doesn't fail on them; requests and
    /// responses still fail, so whoever waits on them stops waiting.
    dropping: bool = false,
    /// A leader-socket connection's queue: every frame goes into it, and the connection's drain
    /// thread sends it (`Outbox`). Null for a writer whose frames reach the client at once, such
    /// as `fx acp`'s own standard output.
    outbox: ?*Outbox = null,

    pub fn init() Writer {
        return .{ .stdout = std.Io.File.stdout() };
    }

    /// A writer whose frames go into `outbox`, which outlives every copy of it.
    pub fn initQueued(outbox: *Outbox) Writer {
        return .{ .stdout = std.Io.File.stdout(), .outbox = outbox };
    }

    /// The writer's queue. Only the leader socket's connections queue their frames, and the
    /// WebAssembly builds have no leader socket, so there it is null at compile time and the
    /// queue's code stays out of them.
    fn queue(self: *const Writer) ?*Outbox {
        if (comptime host_target.is_wasm) return null;
        return self.outbox;
    }

    /// Writes one notification from a thread that may hold an audience lock. A queued writer
    /// queues it or refuses it at once and never waits: past its limit it returns
    /// `error.OutboxFull` (see `refusal`), and the connection then ends. Any other writer writes
    /// it as `writeNotification` does.
    pub fn offerNotification(self: *Writer, alloc: Allocator, method: []const u8, params_json: []const u8) !void {
        const box = self.queue() orelse return self.writeNotification(alloc, method, params_json);
        return box.offer(try encodeFrame(box.alloc, .{ .notification = .{ .method = method, .params_json = params_json } }));
    }

    /// `offerNotification` for a request.
    pub fn offerRequest(self: *Writer, alloc: Allocator, id: RequestId, method: []const u8, params_json: []const u8) !void {
        const box = self.queue() orelse return self.writeRequest(alloc, id, method, params_json);
        return box.offer(try encodeFrame(box.alloc, .{ .request = .{ .id = id, .method = method, .params_json = params_json } }));
    }

    /// `offerNotification` for a frame `encodeFrame` made, which stays the caller's.
    pub fn offerEncoded(self: *Writer, frame: []const u8) !void {
        const box = self.queue() orelse return self.writeBytes(frame);
        return box.offer(try box.alloc.dupe(u8, frame));
    }

    /// Ends a queued writer's stream as a cut frame does, from any thread: each later write
    /// fails, a write that waits for room wakes and fails, and the drain ends the connection.
    /// A writer with no queue writes to its client at once, and is left as it is.
    pub fn cut(self: *Writer, reason: []const u8) void {
        const box = self.queue() orelse return;
        box.cut(reason);
    }

    /// What the queue held when it refused a frame, once it has.
    pub fn refusal(self: *Writer) ?Outbox.Refusal {
        const box = self.queue() orelse return null;
        const io = io_mod.getIo();
        box.mutex.lockUncancelable(io);
        defer box.mutex.unlock(io);
        return box.refused;
    }

    /// Whether the writer has stopped: its client closed, or its queue was cut or refused a frame.
    pub fn stopped(self: *Writer) bool {
        const io = io_mod.getIo();
        if (self.queue()) |box| {
            box.mutex.lockUncancelable(io);
            defer box.mutex.unlock(io);
            return box.broken;
        }
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.dropping;
    }

    pub fn initCallback(context: ?*anyopaque, write_fn: WriteFn) Writer {
        return .{
            .stdout = std.Io.File.stdout(),
            .callback = .{
                .context = context,
                .write_fn = write_fn,
            },
        };
    }

    pub fn writeResponse(self: *Writer, alloc: Allocator, id: ?RequestId, result_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .response = .{
            .id = id,
            .result_json = result_json,
        } }, false);
    }

    pub fn writeError(self: *Writer, alloc: Allocator, id: ?RequestId, err: RpcError) !void {
        try self.writeFrame(alloc, .{ .error_response = .{
            .id = id,
            .err = err,
        } }, false);
    }

    pub fn writeNotification(self: *Writer, alloc: Allocator, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .notification = .{
            .method = method,
            .params_json = params_json,
        } }, true);
    }

    /// Writes a notification as `writeNotification` does, except that one dropped for a closed
    /// client comes back as `BrokenPipe`, for a caller that must know whether the client got it.
    pub fn writeNotificationChecked(self: *Writer, alloc: Allocator, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .notification = .{
            .method = method,
            .params_json = params_json,
        } }, false);
    }

    pub fn writeRequest(self: *Writer, alloc: Allocator, id: RequestId, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .request = .{
            .id = id,
            .method = method,
            .params_json = params_json,
        } }, false);
    }

    fn writeFrame(self: *Writer, alloc: Allocator, frame: jsonrpc.OutgoingFrame, notification: bool) !void {
        // A queue that refuses every frame refuses this one before it is built, so a handler
        // that goes on after a cut or a stop, as the ACP handlers do, costs nothing per frame.
        if (self.queue()) |box| {
            if (box.closed()) {
                if (notification) return;
                return error.BrokenPipe;
            }
        }
        const slice = try encodeFrame(alloc, frame);
        defer alloc.free(slice);
        try self.writeSlice(slice, notification);
    }

    /// Writes one finished frame. A session's client writer forwards its frames
    /// here, so the connection's own writer keeps its lock and its rule for a closed
    /// client. A dropped notification comes back as `BrokenPipe`, and the caller
    /// decides whether that is an error.
    pub fn writeBytes(self: *Writer, slice: []const u8) !void {
        try self.writeSlice(slice, false);
    }

    /// The one place a finished frame reaches the client. It holds the writer's lock
    /// and applies the closed-client rule (R1.8).
    fn writeSlice(self: *Writer, slice: []const u8, notification: bool) !void {
        if (self.queue()) |box| return box.write(slice, notification);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.dropping) {
            if (notification) return;
            return error.BrokenPipe;
        }
        if (self.callback) |callback| {
            callback.write_fn(callback.context, slice) catch |err| return self.writeFailed(err, notification);
        } else {
            self.stdout.writeStreamingAll(io, slice) catch |err| return self.writeFailed(err, notification);
        }
    }

    /// Handles a failed write while `writeFrame` holds the mutex. Only a closed
    /// client (`error.BrokenPipe`) turns dropping on, and only a notification
    /// is then dropped without an error; every other error stays as it is.
    fn writeFailed(self: *Writer, err: anyerror, notification: bool) !void {
        if (err != error.BrokenPipe) return err;
        self.dropping = true;
        debug_trace.logf("acp", "event=client_output_closed dropping=later_notifications", .{});
        if (notification) return;
        return err;
    }
};

/// One frame as the bytes a writer sends: one line. The caller frees them with `alloc`.
pub fn encodeFrame(alloc: Allocator, frame: jsonrpc.OutgoingFrame) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try frame.write(&out.writer);
    return out.toOwnedSlice();
}

/// The frames of one connection that are not sent yet, in order (s14a3 part 4). Each write of the
/// connection's writer goes in here, and the drain thread the connection owns sends them, holding
/// no other lock. `write` waits for room, and only the connection's own thread uses it; `offer`
/// never waits, so a thread that holds an audience lock never waits on a client
/// (`tests/tla/acp/AcpJoin.tla` NoWriteUnderHold, OutboxBounded).
pub const Outbox = struct {
    alloc: Allocator,
    /// The bytes it may hold. One frame larger than this is still taken when it is empty.
    limit_bytes: usize,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// Owned frames; those before `head` are sent.
    frames: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    bytes: usize = 0,
    /// Set when a frame was cut or refused: a skipped frame breaks the stream, so nothing more is
    /// queued or sent, and the connection ends.
    broken: bool = false,
    /// Set at the connection's end: nothing more is queued, and the drain sends what is left
    /// until `stop_deadline_ms`.
    stopping: bool = false,
    stop_deadline_ms: i64 = 0,
    refused: ?Refusal = null,

    pub const Refusal = struct { queued_bytes: usize, frame_bytes: usize };

    /// Sent frames at the front of the list before it moves the rest down.
    const compact_after = 64;

    /// Where the drain sends: `write` sends one frame within its own time limit, or fails after
    /// it ended the connection; `end` ends the connection, so its reader stops as for a client
    /// that closed.
    pub const Sink = struct {
        context: ?*anyopaque,
        write: *const fn (context: ?*anyopaque, frame: []const u8) anyerror!void,
        end: *const fn (context: ?*anyopaque) void,
    };

    pub fn init(alloc: Allocator, limit_bytes: usize) Outbox {
        return .{ .alloc = alloc, .limit_bytes = limit_bytes };
    }

    /// Frees what is left. The drain has returned.
    pub fn deinit(self: *Outbox) void {
        for (self.frames.items[self.head..]) |frame| self.alloc.free(frame);
        self.frames.deinit(self.alloc);
    }

    /// Queues a copy of `slice`, waiting for room. A dropped notification is not an error, as on
    /// a writer whose client closed.
    fn write(self: *Outbox, slice: []const u8, notification: bool) !void {
        self.push(try self.alloc.dupe(u8, slice), true) catch |err| switch (err) {
            error.BrokenPipe => if (!notification) return err,
            else => return err,
        };
    }

    /// Queues `frame`, which it owns from here on, or refuses it at once when there is no room.
    fn offer(self: *Outbox, frame: []u8) !void {
        return self.push(frame, false);
    }

    fn push(self: *Outbox, frame: []u8, wait: bool) error{ BrokenPipe, OutboxFull, OutOfMemory }!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (true) {
            if (self.broken or self.stopping) {
                self.alloc.free(frame);
                return error.BrokenPipe;
            }
            if (self.bytes == 0 or self.bytes + frame.len <= self.limit_bytes) break;
            if (!wait) {
                self.refused = .{ .queued_bytes = self.bytes, .frame_bytes = frame.len };
                self.alloc.free(frame);
                self.breakLocked("outbox_full");
                return error.OutboxFull;
            }
            self.changed.waitUncancelable(io, &self.mutex);
        }
        self.frames.append(self.alloc, frame) catch {
            self.alloc.free(frame);
            return error.OutOfMemory;
        };
        self.bytes += frame.len;
        self.changed.broadcast(io);
    }

    /// Whether every later frame is refused: the stream broke, or the connection is ending.
    fn closed(self: *Outbox) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.broken or self.stopping;
    }

    /// Breaks the stream, as a cut frame does (`Writer.cut`).
    pub fn cut(self: *Outbox, reason: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.broken) self.breakLocked(reason);
    }

    /// Marks the stream broken and frees the frames not sent, tracing what they held (R3.8).
    fn breakLocked(self: *Outbox, reason: []const u8) void {
        self.broken = true;
        const left = self.frames.items[self.head..];
        if (left.len > 0) debug_trace.logf("acp", "event=connection_frames_discarded reason={s} frames={d} bytes={d}", .{ reason, left.len, self.bytes });
        for (left) |frame| self.alloc.free(frame);
        self.frames.clearRetainingCapacity();
        self.head = 0;
        self.bytes = 0;
        self.changed.broadcast(io_mod.getIo());
    }

    /// The drain thread's loop: sends each frame in order with no lock held, until the stream
    /// breaks or the connection ends. A broken stream ends the connection through `sink.end`.
    pub fn drain(self: *Outbox, sink: Sink) void {
        const io = io_mod.getIo();
        while (true) {
            const next: ?[]u8 = next: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                while (!self.broken and !self.stopping and self.head == self.frames.items.len) self.changed.waitUncancelable(io, &self.mutex);
                if (self.broken) break :next null;
                if (self.head == self.frames.items.len) return;
                if (self.stopping and io_mod.milliTimestamp() >= self.stop_deadline_ms) {
                    self.breakLocked("connection_ended");
                    return;
                }
                const frame = self.frames.items[self.head];
                self.head += 1;
                self.bytes -= frame.len;
                if (self.head == self.frames.items.len) {
                    self.frames.clearRetainingCapacity();
                    self.head = 0;
                } else if (self.head >= compact_after and self.head * 2 >= self.frames.items.len) {
                    // A queue that never empties moves its frames down, so the list stays bounded.
                    const left = self.frames.items.len - self.head;
                    @memmove(self.frames.items[0..left], self.frames.items[self.head..]);
                    self.frames.shrinkRetainingCapacity(left);
                    self.head = 0;
                }
                self.changed.broadcast(io);
                break :next frame;
            };
            const frame = next orelse return sink.end(sink.context);
            defer self.alloc.free(frame);
            sink.write(sink.context, frame) catch {
                // The sink traced the cut and ended the connection.
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.breakLocked("frame_cut");
                return;
            };
        }
    }

    /// The connection's end: nothing more is queued, and the drain sends what is left for at
    /// most `flush_ms`, then frees the rest. The caller joins the drain thread next.
    pub fn stop(self: *Outbox, flush_ms: i64) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopping = true;
        self.stop_deadline_ms = io_mod.milliTimestamp() + flush_ms;
        self.changed.broadcast(io);
    }
};

test "Writer keeps each frame on one line when caller JSON has line breaks" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        bytes: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(std.testing.allocator, frame);
        }
    };
    // A model's tool input as some models send it: pretty-printed with LF and
    // CRLF line breaks, holding an escaped newline that must survive.
    const input = "{\n  \"items\": [\r\n\t{\"text\": \"a\\nb\"}\n  ]\n}";
    var capture: Capture = .{};
    defer capture.bytes.deinit(alloc);
    var writer = Writer.initCallback(&capture, Capture.write);
    try writer.writeRequest(alloc, .{ .integer = 1 }, "_sh.fx/tools/call", "{\"name\":\"todo\",\"input\":" ++ input ++ "}");
    try writer.writeNotification(alloc, "session/update", input);
    try writer.writeResponse(alloc, .{ .integer = 2 }, input);

    const frames = capture.bytes.items;
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, frames, "\n"));
    try std.testing.expect(std.mem.endsWith(u8, frames, "\n"));
    try std.testing.expect(std.mem.findScalar(u8, frames, '\r') == null);

    const expected = try std.json.parseFromSlice(std.json.Value, alloc, input, .{});
    defer expected.deinit();
    const expected_json = try std.json.Stringify.valueAlloc(alloc, expected.value, .{});
    defer alloc.free(expected_json);
    var lines = std.mem.splitScalar(u8, frames[0 .. frames.len - 1], '\n');
    for ([_][]const u8{ "params", "params", "result" }, 0..) |field, index| {
        const frame = try std.json.parseFromSlice(std.json.Value, alloc, lines.next().?, .{});
        defer frame.deinit();
        var value = frame.value.object.get(field).?;
        if (index == 0) value = value.object.get("input").?;
        const actual_json = try std.json.Stringify.valueAlloc(alloc, value, .{});
        defer alloc.free(actual_json);
        try std.testing.expectEqualStrings(expected_json, actual_json);
    }
}

const ClosingClient = struct {
    calls: usize = 0,
    failure: anyerror,

    fn write(raw: ?*anyopaque, frame: []const u8) !void {
        _ = frame;
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        return self.failure;
    }
};

test "Writer drops notifications once the client closes its end, and fails requests" {
    const alloc = std.testing.allocator;
    var client: ClosingClient = .{ .failure = error.BrokenPipe };
    var writer = Writer.initCallback(&client, ClosingClient.write);

    // The first write finds the client gone: the notification is dropped, not failed.
    try writer.writeNotification(alloc, "session/update", "{}");
    try std.testing.expect(writer.dropping);
    try std.testing.expectEqual(@as(usize, 1), client.calls);

    // Later notifications are not written; requests and responses still fail.
    try writer.writeNotification(alloc, "session/update", "{}");
    try std.testing.expectError(error.BrokenPipe, writer.writeRequest(alloc, .{ .integer = 1 }, "session/request_permission", "{}"));
    try std.testing.expectError(error.BrokenPipe, writer.writeResponse(alloc, .{ .integer = 2 }, "{}"));
    try std.testing.expectEqual(@as(usize, 1), client.calls);
}

test "Writer keeps a write error other than a closed client" {
    const alloc = std.testing.allocator;
    var client: ClosingClient = .{ .failure = error.InputOutput };
    var writer = Writer.initCallback(&client, ClosingClient.write);

    try std.testing.expectError(error.InputOutput, writer.writeNotification(alloc, "session/update", "{}"));
    try std.testing.expect(!writer.dropping);
    try std.testing.expectEqual(@as(usize, 1), client.calls);
}

test "Outbox refuses an offer past its limit at once, and the connection's stream ends" {
    const alloc = std.testing.allocator;
    var outbox = Outbox.init(alloc, 120);
    defer outbox.deinit();
    var writer = Writer.initQueued(&outbox);
    try writer.offerNotification(alloc, "session/update", "{\"n\":1}");
    const queued = outbox.bytes;
    try std.testing.expect(!writer.stopped());
    var big: [100]u8 = @splat('a');
    big[0] = '"';
    big[big.len - 1] = '"';
    try std.testing.expectError(error.OutboxFull, writer.offerNotification(alloc, "session/update", &big));
    const refused = writer.refusal().?;
    try std.testing.expectEqual(queued, refused.queued_bytes);
    try std.testing.expect(refused.frame_bytes > big.len);
    // A skipped frame breaks the stream: nothing more is queued, and the queued frame is freed.
    try std.testing.expect(writer.stopped());
    try std.testing.expectEqual(@as(usize, 0), outbox.bytes);
    try writer.writeNotification(alloc, "session/update", "{}");
    try std.testing.expectError(error.BrokenPipe, writer.writeResponse(alloc, .{ .integer = 1 }, "{}"));
}

test "a cut queue refuses a frame before it is built: no allocation, BrokenPipe for a response, nothing for a notification" {
    var outbox = Outbox.init(std.testing.allocator, 1024);
    defer outbox.deinit();
    var writer = Writer.initQueued(&outbox);
    writer.cut("test");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const alloc = failing.allocator();
    try std.testing.expectError(error.BrokenPipe, writer.writeResponse(alloc, .{ .integer = 1 }, "{}"));
    try writer.writeNotification(alloc, "session/update", "{}");
    try std.testing.expectEqual(@as(usize, 0), failing.allocations);
}

test "Outbox drain sends every frame once in order, and a write waits for room instead of failing" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        mutex: std.Io.Mutex = .init,
        lines: usize = 0,
        bytes: std.ArrayList(u8) = .empty,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try self.bytes.appendSlice(std.testing.allocator, frame);
            self.lines += 1;
        }

        fn end(_: ?*anyopaque) void {}
    };
    var capture: Capture = .{};
    defer capture.bytes.deinit(alloc);
    // Room for about two frames, so most writes wait for the drain.
    var outbox = Outbox.init(alloc, 80);
    defer outbox.deinit();
    const drain = try std.Thread.spawn(.{}, Outbox.drain, .{ &outbox, Outbox.Sink{ .context = &capture, .write = Capture.write, .end = Capture.end } });
    var writer = Writer.initQueued(&outbox);
    const count = 200;
    for (0..count) |index| {
        var params: [32]u8 = undefined;
        try writer.writeNotification(alloc, "u", try std.mem.print(&params, "{{\"n\":{d}}}", .{index}));
    }
    outbox.stop(10_000);
    drain.join();
    try std.testing.expectEqual(@as(usize, count), capture.lines);
    var lines = std.mem.splitScalar(u8, capture.bytes.items, '\n');
    for (0..count) |index| {
        var want: [48]u8 = undefined;
        const expected = try std.mem.print(&want, "\"params\":{{\"n\":{d}}}", .{index});
        try std.testing.expect(std.mem.find(u8, lines.next().?, expected) != null);
    }
}
