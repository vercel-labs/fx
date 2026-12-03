//! The writer of a connection's frames: each frame one line, to standard
//! output or to a host's callback, with one lock, and later notifications
//! dropped once the client closes its end. The fx host and the bindings both
//! write frames through it. The frames are `src/protocol/jsonrpc.zig`'s.
const std = @import("std");
const jsonrpc = @import("../jsonrpc.zig");
const io_mod = @import("../../libfx/lib.zig").io_mod;
const debug_trace = @import("../../libfx/lib.zig").debug_trace;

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

    pub fn init() Writer {
        return .{ .stdout = std.Io.File.stdout() };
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
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try frame.write(&out.writer);

        const slice = try out.toOwnedSlice();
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
