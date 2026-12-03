//! The connection an ACP server reads frames from: its standard input, or a
//! host's callback. It writes them with `src/protocol/libfx/writer.zig`, and the
//! frames themselves are `src/protocol/jsonrpc.zig`'s.
const std = @import("std");
const jsonrpc = @import("../protocol/jsonrpc.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const Writer = @import("../protocol/libfx/writer.zig").Writer;

const Allocator = std.mem.Allocator;
const RequestId = jsonrpc.RequestId;
const ErrorCode = jsonrpc.ErrorCode;
const TooDeep = jsonrpc.TooDeep;
const max_value_depth = jsonrpc.max_value_depth;
const writeJsonStr = jsonrpc.writeJsonStr;
const writeOneLine = jsonrpc.writeOneLine;
const writeId = jsonrpc.writeId;
const parseFrame = jsonrpc.parseFrame;
const parseMessage = jsonrpc.parseMessage;
const freeMessage = jsonrpc.freeMessage;
const freeTooDeep = jsonrpc.freeTooDeep;

pub const Reader = struct {
    pub const ReadFn = *const fn (?*anyopaque, []u8) usize;

    pub const frame_resource_byte_limit: usize = 8 * 1024 * 1024;
    pub const LineRead = union(enum) {
        line: []u8,
        overflow,
    };

    read_context: ?*anyopaque = null,
    read_fn: ReadFn,
    buf: [64 * 1024]u8 = undefined,
    pos: usize = 0,
    len: usize = 0,

    pub fn init() Reader {
        return .{ .read_fn = readStdin };
    }

    pub fn initCallback(context: ?*anyopaque, read_fn: ReadFn) Reader {
        return .{
            .read_context = context,
            .read_fn = read_fn,
        };
    }

    fn initForTesting(context: *anyopaque, read_fn: ReadFn) Reader {
        return initCallback(context, read_fn);
    }

    // Native ACP uses raw read(2) because Linux may pass socket-based stdin to
    // child processes. WASI has no std.posix surface, so use the injected std.Io
    // backend and let the host's fd_read import suspend through JSPI.
    fn readStdin(_: ?*anyopaque, destination: []u8) usize {
        if (comptime host_target.is_wasm) {
            return std.Io.File.stdin().readStreaming(
                io_mod.getIo(),
                &.{destination},
            ) catch return 0;
        }
        return std.posix.read(std.posix.STDIN_FILENO, destination) catch return 0;
    }

    fn readFromSource(self: *Reader) usize {
        return self.read_fn(self.read_context, &self.buf);
    }

    pub fn readLine(self: *Reader, alloc: Allocator) !?LineRead {
        return self.readLineWithLimit(alloc, frame_resource_byte_limit);
    }

    fn readLineWithLimit(
        self: *Reader,
        alloc: Allocator,
        resource_byte_limit: usize,
    ) !?LineRead {
        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(alloc);
        var overflow = false;

        while (true) {
            if (self.findNewline()) |nl_pos| {
                if (!overflow and !try appendFrameChunk(
                    alloc,
                    &line_buf,
                    self.buf[self.pos .. self.pos + nl_pos],
                    resource_byte_limit,
                )) {
                    overflow = true;
                    line_buf.clearAndFree(alloc);
                }
                self.pos += nl_pos + 1;
                if (overflow) return .overflow;
                if (line_buf.items.len == 0) continue;
                return .{ .line = try line_buf.toOwnedSlice(alloc) };
            }

            if (!overflow and self.pos < self.len and !try appendFrameChunk(
                alloc,
                &line_buf,
                self.buf[self.pos..self.len],
                resource_byte_limit,
            )) {
                overflow = true;
                line_buf.clearAndFree(alloc);
            }
            self.pos = 0;
            self.len = self.readFromSource();
            if (self.len == 0) return if (overflow) .overflow else null;
        }
    }

    fn appendFrameChunk(
        alloc: Allocator,
        line_buf: *std.ArrayList(u8),
        chunk: []const u8,
        resource_byte_limit: usize,
    ) !bool {
        const next_len = std.math.add(usize, line_buf.items.len, chunk.len) catch
            return false;
        if (next_len > resource_byte_limit) return false;
        try line_buf.appendSlice(alloc, chunk);
        return true;
    }

    fn findNewline(self: *Reader) ?usize {
        for (self.buf[self.pos..self.len], 0..) |c, i| {
            if (c == '\n') return i;
        }
        return null;
    }
};

const ChunkedTestSource = struct {
    bytes: []const u8,
    offset: usize = 0,
    max_chunk: usize,

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *ChunkedTestSource = @ptrCast(@alignCast(raw.?));
        if (self.offset == self.bytes.len) return 0;
        const remaining = self.bytes.len - self.offset;
        const count = @min(@min(remaining, destination.len), self.max_chunk);
        @memcpy(destination[0..count], self.bytes[self.offset .. self.offset + count]);
        self.offset += count;
        return count;
    }
};

test "Reader accepts an exact fragmented frame" {
    const alloc = std.testing.allocator;
    var source = ChunkedTestSource{
        .bytes = "12345678\n",
        .max_chunk = 2,
    };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    const result = (try reader.readLineWithLimit(alloc, 8)).?;
    switch (result) {
        .line => |line| {
            defer alloc.free(line);
            try std.testing.expectEqualStrings("12345678", line);
        },
        .overflow => return error.TestUnexpectedResult,
    }
}

test "Reader drains one oversized fragmented frame and resumes at the next frame" {
    const alloc = std.testing.allocator;
    var source = ChunkedTestSource{
        .bytes = "123456789\n{\"id\":2}\n",
        .max_chunk = 3,
    };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);

    const overflow = (try reader.readLineWithLimit(alloc, 8)).?;
    try std.testing.expect(overflow == .overflow);

    const next = (try reader.readLineWithLimit(alloc, 8)).?;
    switch (next) {
        .line => |line| {
            defer alloc.free(line);
            try std.testing.expectEqualStrings("{\"id\":2}", line);
        },
        .overflow => return error.TestUnexpectedResult,
    }
}

test "Reader reports one overflow when an oversized frame ends at EOF" {
    const alloc = std.testing.allocator;
    var source = ChunkedTestSource{
        .bytes = "123456789",
        .max_chunk = 2,
    };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    try std.testing.expect((try reader.readLineWithLimit(alloc, 8)).? == .overflow);
    try std.testing.expect((try reader.readLineWithLimit(alloc, 8)) == null);
}

test "Reader propagates allocation failure without publishing a partial frame" {
    var source = ChunkedTestSource{
        .bytes = "12345678\n",
        .max_chunk = 2,
    };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        reader.readLineWithLimit(failing.allocator(), 8),
    );
}

test "Reader.readLine takes a frame of exactly 8 MiB, answers one overflow for a longer one, then reads the next frame" {
    const alloc = std.testing.allocator;
    const limit = Reader.frame_resource_byte_limit;
    const bytes = try alloc.alloc(u8, (limit + 1) + (limit + 2) + "{\"id\":3}\n".len);
    defer alloc.free(bytes);
    @memset(bytes[0..limit], 'a');
    bytes[limit] = '\n';
    @memset(bytes[limit + 1 .. limit + 1 + limit + 1], 'b');
    bytes[2 * limit + 2] = '\n';
    @memcpy(bytes[2 * limit + 3 ..], "{\"id\":3}\n");
    var source = ChunkedTestSource{ .bytes = bytes, .max_chunk = 64 * 1024 };
    var reader = Reader.initCallback(&source, ChunkedTestSource.read);

    switch ((try reader.readLine(alloc)).?) {
        .line => |line| {
            defer alloc.free(line);
            try std.testing.expectEqual(limit, line.len);
        },
        .overflow => return error.TestUnexpectedResult,
    }
    try std.testing.expect((try reader.readLine(alloc)).? == .overflow);
    switch ((try reader.readLine(alloc)).?) {
        .line => |line| {
            defer alloc.free(line);
            try std.testing.expectEqualStrings("{\"id\":3}", line);
        },
        .overflow => return error.TestUnexpectedResult,
    }
    try std.testing.expect((try reader.readLine(alloc)) == null);
}

test "Reader.readLine skips empty lines between frames" {
    const alloc = std.testing.allocator;
    var source = ChunkedTestSource{ .bytes = "\n\n{\"id\":1}\n\n\n{\"id\":2}\n\n", .max_chunk = 3 };
    var reader = Reader.initCallback(&source, ChunkedTestSource.read);
    for ([_][]const u8{ "{\"id\":1}", "{\"id\":2}" }) |expected| {
        switch ((try reader.readLine(alloc)).?) {
            .line => |line| {
                defer alloc.free(line);
                try std.testing.expectEqualStrings(expected, line);
            },
            .overflow => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect((try reader.readLine(alloc)) == null);
}

test "ACP frames stay one parseable line and read the same however they are split" {
    try std.testing.fuzz({}, fuzzAcpFrames, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").acp_jsonrpc.*),
    });
}

const fuzz_text_pieces = [_][]const u8{
    "a",      "Z",        " ",         "\"",       "\\", "\n", "\r", "\t", "\x00", "\x08", "\x1f", "\x7f", "/", "{", "]",
    "\u{e9}", "\u{754c}", "\u{1f600}", "\u{2028}",
};

const FuzzFrameSink = struct {
    alloc: Allocator,
    out: std.ArrayList(u8) = .empty,

    fn write(raw: ?*anyopaque, bytes: []const u8) anyerror!void {
        const self: *FuzzFrameSink = @ptrCast(@alignCast(raw.?));
        try self.out.appendSlice(self.alloc, bytes);
    }
};

fn appendFuzzText(smith: *std.testing.Smith, w: *std.Io.Writer) !void {
    for (0..smith.valueRangeAtMost(u8, 0, 12)) |_| try w.writeAll(fuzz_text_pieces[smith.index(fuzz_text_pieces.len)]);
}

/// Writes a JSON value, sometimes pretty-printed across lines as a model's
/// tool input can be.
fn appendFuzzJson(alloc: Allocator, smith: *std.testing.Smith, w: *std.Io.Writer, depth: u8) !void {
    const spaces = [_][]const u8{ "", " ", "\n", "\r\n", "\t" };
    try w.writeAll(spaces[smith.index(spaces.len)]);
    switch (smith.valueRangeAtMost(u8, 0, if (depth >= 3) 4 else 6)) {
        0 => try w.writeAll("null"),
        1 => try w.writeAll(if (smith.value(bool)) "true" else "false"),
        2 => try w.print("{d}", .{smith.value(i32)}),
        3, 4 => {
            var text: std.Io.Writer.Allocating = .init(alloc);
            defer text.deinit();
            try appendFuzzText(smith, &text.writer);
            try writeJsonStr(text.written(), w);
        },
        5 => {
            try w.writeByte('[');
            for (0..smith.valueRangeAtMost(u8, 0, 3)) |index| {
                if (index > 0) try w.writeByte(',');
                try appendFuzzJson(alloc, smith, w, depth + 1);
            }
            try w.writeByte(']');
        },
        else => {
            try w.writeByte('{');
            for (0..smith.valueRangeAtMost(u8, 0, 3)) |index| {
                if (index > 0) try w.writeByte(',');
                try w.print("\"k{d}\":", .{index});
                try appendFuzzJson(alloc, smith, w, depth + 1);
            }
            try w.writeByte('}');
        },
    }
    try w.writeAll(spaces[smith.index(spaces.len)]);
}

fn fuzzAcpFrames(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    try expectFuzzFrame(alloc, smith);
    try expectFuzzTooDeepFrame(alloc, smith);
    try expectFuzzLines(alloc, smith);
}

fn expectFuzzFrame(alloc: Allocator, smith: *std.testing.Smith) !void {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    try appendFuzzText(smith, &text.writer);
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try appendFuzzJson(alloc, smith, &json.writer, 0);
    var id_text: std.Io.Writer.Allocating = .init(alloc);
    defer id_text.deinit();
    try appendFuzzText(smith, &id_text.writer);
    const id: RequestId = switch (smith.valueRangeAtMost(u8, 0, 2)) {
        0 => .{ .integer = smith.value(i64) },
        1 => .{ .string = id_text.written() },
        else => .null,
    };

    var sink: FuzzFrameSink = .{ .alloc = alloc };
    defer sink.out.deinit(alloc);
    var writer = Writer.initCallback(&sink, FuzzFrameSink.write);
    const kind = smith.valueRangeAtMost(u8, 0, 3);
    switch (kind) {
        0 => try writer.writeRequest(alloc, id, text.written(), json.written()),
        1 => try writer.writeNotification(alloc, text.written(), json.written()),
        2 => try writer.writeResponse(alloc, id, json.written()),
        else => try writer.writeError(alloc, id, .{ .code = ErrorCode.invalid_params, .message = text.written() }),
    }

    // One frame is one line of JSON.
    const frame = sink.out.items;
    try std.testing.expect(frame.len > 0 and frame[frame.len - 1] == '\n');
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, frame, "\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame[0 .. frame.len - 1], .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("2.0", object.get("jsonrpc").?.string);

    // It carries what the caller wrote.
    if (kind != 1) try expectFuzzId(id, object.get("id").?);
    if (kind <= 1) try std.testing.expectEqualStrings(text.written(), object.get("method").?.string);
    if (kind == 3) try std.testing.expectEqualStrings(text.written(), object.get("error").?.object.get("message").?.string);
    if (kind <= 2) {
        const field = if (kind == 2) "result" else "params";
        const expected = try std.json.parseFromSlice(std.json.Value, alloc, json.written(), .{});
        defer expected.deinit();
        const expected_text = try std.json.Stringify.valueAlloc(alloc, expected.value, .{});
        defer alloc.free(expected_text);
        const actual_text = try std.json.Stringify.valueAlloc(alloc, object.get(field).?, .{});
        defer alloc.free(actual_text);
        try std.testing.expectEqualStrings(expected_text, actual_text);
    }

    // The server's own parser reads it back, and parseFrame reads the same frame.
    if (kind >= 2 or text.written().len > 0) {
        var message = try parseMessage(alloc, frame[0 .. frame.len - 1]);
        defer freeMessage(alloc, &message);
        if (kind <= 1) try std.testing.expectEqualStrings(text.written(), message.method);
        if (kind >= 2) try std.testing.expect(message.isResponse());
        switch (try parseFrame(alloc, frame[0 .. frame.len - 1])) {
            .message => |read| {
                var copy = read;
                defer freeMessage(alloc, &copy);
                try std.testing.expectEqualStrings(message.method, copy.method);
                try std.testing.expectEqual(message.isResponse(), copy.isResponse());
            },
            .too_deep => return error.TestUnexpectedResult,
        }
    }
}

/// A frame too deep to stringify, built from fuzzed bytes: its params, or its
/// result, sit inside more arrays than max_value_depth allows. parseFrame must
/// refuse it. A notification needs a method, no id, and no result or error;
/// any other refused frame is answered with its integer or string id when it
/// has a method, and with a null id when it has none.
fn expectFuzzTooDeepFrame(alloc: Allocator, smith: *std.testing.Smith) !void {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    try appendFuzzText(smith, &text.writer);
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try appendFuzzJson(alloc, smith, &json.writer, 0);
    var id_text: std.Io.Writer.Allocating = .init(alloc);
    defer id_text.deinit();
    try appendFuzzText(smith, &id_text.writer);
    const id: RequestId = switch (smith.valueRangeAtMost(u8, 0, 2)) {
        0 => .{ .integer = smith.value(i64) },
        1 => .{ .string = id_text.written() },
        else => .null,
    };
    const with_id = smith.value(bool);
    // 0: a method with params, a request or a notification by its id.
    // 1: a response, with no method. 2: a method with a result, a mixed frame.
    const kind = smith.valueRangeAtMost(u8, 0, 2);

    var line: std.Io.Writer.Allocating = .init(alloc);
    defer line.deinit();
    const w = &line.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\"");
    if (with_id) {
        try w.writeAll(",\"id\":");
        try writeId(w, id);
    }
    if (kind != 1) {
        try w.writeAll(",\"method\":");
        try writeJsonStr(text.written(), w);
    }
    try w.writeAll(if (kind == 0) ",\"params\":" else ",\"result\":");
    for (0..max_value_depth + 1) |_| try w.writeByte('[');
    try writeOneLine(w, json.written());
    for (0..max_value_depth + 1) |_| try w.writeByte(']');
    try w.writeByte('}');

    const method_ok = kind != 1 and text.written().len > 0;
    const is_notification = kind == 0 and method_ok and !with_id;
    const expected_id: ?RequestId = if (method_ok and with_id) switch (id) {
        .integer, .string => id,
        .null => null,
    } else null;

    const frame = line.written();
    try std.testing.expect(std.mem.findScalar(u8, frame, '\n') == null);
    const too_deep = switch (try parseFrame(alloc, frame)) {
        .too_deep => |value| value,
        .message => return error.TestExpectedTooDeep,
    };
    defer freeTooDeep(alloc, too_deep);
    if (is_notification) {
        switch (too_deep) {
            .notification => |method| try std.testing.expectEqualStrings(text.written(), method),
            .answer => return error.TestUnexpectedResult,
        }
    } else {
        try expectAnswerId(too_deep, expected_id);
    }
}

fn expectFuzzId(expected: RequestId, actual: std.json.Value) !void {
    switch (expected) {
        .integer => |n| try std.testing.expectEqual(n, actual.integer),
        .string => |s| try std.testing.expectEqualStrings(s, actual.string),
        .null => try std.testing.expect(actual == .null),
    }
}

fn expectFuzzLines(alloc: Allocator, smith: *std.testing.Smith) !void {
    var stream: std.ArrayList(u8) = .empty;
    defer stream.deinit(alloc);
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |_| {
        if (smith.valueRangeAtMost(u8, 0, 3) == 0) {
            try stream.append(alloc, '\n');
        } else {
            for (0..smith.valueRangeAtMost(u8, 0, 40)) |_| try stream.append(alloc, 'a' + smith.valueRangeAtMost(u8, 0, 25));
        }
    }
    const limit: usize = smith.valueRangeAtMost(u16, 1, 48);

    // A line ends at a newline. An empty line is skipped, a line over the
    // limit is reported once as an overflow, and a final line without a
    // newline is dropped unless it is over the limit.
    var expected: std.ArrayList(?[]const u8) = .empty;
    defer expected.deinit(alloc);
    var rest: []const u8 = stream.items;
    while (std.mem.findScalar(u8, rest, '\n')) |end| {
        const line = rest[0..end];
        if (line.len > limit) try expected.append(alloc, null) else if (line.len > 0) try expected.append(alloc, line);
        rest = rest[end + 1 ..];
    }
    if (rest.len > limit) try expected.append(alloc, null);

    for ([_]usize{ stream.items.len + 1, smith.valueRangeAtMost(u16, 1, 64) }) |max_chunk| {
        var source = ChunkedTestSource{ .bytes = stream.items, .max_chunk = max_chunk };
        var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
        for (expected.items) |want| {
            const got = (try reader.readLineWithLimit(alloc, limit)) orelse return error.TestExpectedLine;
            switch (got) {
                .line => |line| {
                    defer alloc.free(line);
                    try std.testing.expectEqualStrings(want orelse return error.TestExpectedOverflow, line);
                },
                .overflow => try std.testing.expect(want == null),
            }
        }
        try std.testing.expect((try reader.readLineWithLimit(alloc, limit)) == null);
    }
}

fn expectAnswerId(too_deep: TooDeep, expected: ?RequestId) !void {
    const actual = switch (too_deep) {
        .answer => |id| id,
        .notification => return error.TestUnexpectedResult,
    };
    const want = expected orelse return std.testing.expect(actual == null);
    const got = actual orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
    switch (want) {
        .integer => |n| try std.testing.expectEqual(n, got.integer),
        .string => |s| try std.testing.expectEqualStrings(s, got.string),
        .null => {},
    }
}
