//! The transport for ACP's JSON-RPC frames: stdin and stdout, or callbacks.
const std = @import("std");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const protocol = @import("protocol");

const Allocator = std.mem.Allocator;

const codec = @import("protocol").jsonrpc_codec;

pub const writeJsonStr = codec.writeJsonStr;
pub const ErrorCode = codec.ErrorCode;
pub const RequestId = codec.RequestId;
pub const Message = codec.Message;
pub const RpcError = codec.RpcError;
pub const TooDeep = codec.TooDeep;
pub const freeTooDeep = codec.freeTooDeep;
pub const parseMessage = codec.parseMessage;
pub const parseFrame = codec.parseFrame;
pub const max_value_depth = codec.max_value_depth;
pub const exceedsValueDepth = codec.exceedsValueDepth;
pub const freeMessage = codec.freeMessage;
const writeOneLine = codec.writeOneLine;
const stringifyValueAlloc = codec.stringifyValueAlloc;
const expectAnswerId = codec.expectAnswerId;

comptime {
    std.debug.assert(max_value_depth == json_depth.stringify_max_depth);
}

pub const Writer = struct {
    pub const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;

    const Callback = struct {
        context: ?*anyopaque,
        write_fn: WriteFn,
    };

    mutex: std.Io.Mutex = .init,
    stdout: std.Io.File,
    callback: ?Callback = null,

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
        } });
    }

    pub fn writeError(self: *Writer, alloc: Allocator, id: ?RequestId, err: RpcError) !void {
        try self.writeFrame(alloc, .{ .error_response = .{
            .id = id,
            .err = err,
        } });
    }

    pub fn writeNotification(self: *Writer, alloc: Allocator, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .notification = .{
            .method = method,
            .params_json = params_json,
        } });
    }

    pub fn writeRequest(self: *Writer, alloc: Allocator, id: RequestId, method: []const u8, params_json: []const u8) !void {
        try self.writeFrame(alloc, .{ .request = .{
            .id = id,
            .method = method,
            .params_json = params_json,
        } });
    }

    fn writeFrame(self: *Writer, alloc: Allocator, frame: codec.OutgoingFrame) !void {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();

        try frame.write(&out.writer);

        const slice = try out.toOwnedSlice();
        defer alloc.free(slice);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.callback) |callback| {
            try callback.write_fn(callback.context, slice);
        } else {
            try self.stdout.writeStreamingAll(io, slice);
        }
    }

    pub const writeId = codec.writeId;
};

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
    /// A bigger buffer that `readAhead` moves the bytes to once `buf` is full,
    /// up to `read_ahead_limit` bytes. Freed once its bytes are all taken.
    grown: ?Grown = null,
    /// How many bytes a read ahead may hold: one frame's limit, so a cancel
    /// sent after that much other input still ends a wait.
    read_ahead_limit: usize = frame_resource_byte_limit,
    pos: usize = 0,
    len: usize = 0,
    /// The file `read_fn` reads, so another thread can wait for its input
    /// (`input_watch`). Null for a reader that reads through a callback.
    fd: ?std.posix.fd_t = null,
    /// Set once a read found the end of the input. Nothing reads after it: a
    /// terminal reports its end only once.
    ended: bool = false,

    const Grown = struct { bytes: []u8, alloc: Allocator };

    pub fn init() Reader {
        if (comptime host_target.is_wasm) return .{ .read_fn = readStdin };
        return .{ .read_fn = readStdin, .fd = std.posix.STDIN_FILENO };
    }

    pub fn deinit(self: *Reader) void {
        self.freeGrown();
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

    fn buffer(self: *Reader) []u8 {
        return if (self.grown) |grown| grown.bytes else &self.buf;
    }

    fn freeGrown(self: *Reader) void {
        const grown = self.grown orelse return;
        grown.alloc.free(grown.bytes);
        self.grown = null;
    }

    fn readFromSource(self: *Reader) usize {
        if (self.ended) return 0;
        const count = self.read_fn(self.read_context, self.buffer());
        if (count == 0) self.ended = true;
        return count;
    }

    /// The bytes read but not yet returned as lines.
    pub fn unread(self: *const Reader) []const u8 {
        const all: []const u8 = if (self.grown) |grown| grown.bytes else &self.buf;
        return all[self.pos..self.len];
    }

    pub const ReadAhead = enum { read, ended, full };

    /// Reads once more into the buffer, after the bytes not yet returned,
    /// for a thread that reads while the reader's own thread waits
    /// (`input_watch`). The lines it reads are returned by `readLine` later,
    /// in order. A full buffer grows, with `alloc`, up to `read_ahead_limit`
    /// bytes. `.full` means it holds that much, or memory ran out, and
    /// nothing was read.
    pub fn readAhead(self: *Reader, alloc: Allocator) ReadAhead {
        if (self.ended) return .ended;
        if (self.pos > 0) {
            const kept = self.len - self.pos;
            const all = self.buffer();
            @memmove(all[0..kept], all[self.pos..self.len]);
            self.pos = 0;
            self.len = kept;
        }
        if (self.len == self.buffer().len) self.grow(alloc) catch return .full;
        const count = self.read_fn(self.read_context, self.buffer()[self.len..]);
        if (count == 0) {
            self.ended = true;
            return .ended;
        }
        self.len += count;
        return .read;
    }

    /// Moves the bytes to a buffer twice as big, up to `read_ahead_limit`.
    fn grow(self: *Reader, alloc: Allocator) error{ OutOfMemory, ReadAheadFull }!void {
        const old = self.buffer();
        if (old.len >= self.read_ahead_limit) return error.ReadAheadFull;
        const bigger = try alloc.alloc(u8, @min(old.len * 2, self.read_ahead_limit));
        @memcpy(bigger[0..self.len], old[0..self.len]);
        self.freeGrown();
        self.grown = .{ .bytes = bigger, .alloc = alloc };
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
                    self.buffer()[self.pos .. self.pos + nl_pos],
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
                self.buffer()[self.pos..self.len],
                resource_byte_limit,
            )) {
                overflow = true;
                line_buf.clearAndFree(alloc);
            }
            self.pos = 0;
            // Every byte read ahead is taken, so reads go back to `buf`.
            self.freeGrown();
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
        for (self.buffer()[self.pos..self.len], 0..) |c, i| {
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

test "an error code that ACP defines means in fx what ACP names it, and no two fx names share a code" {
    const alloc = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, protocol.acp_v1_schema_json, .{});
    defer parsed.deinit();
    const defined = parsed.value.object.get("$defs").?.object.get("ErrorCode").?.object.get("anyOf").?.array.items;
    const fx_names = comptime std.meta.declarations(ErrorCode);
    var codes: [fx_names.len]i64 = undefined;
    inline for (fx_names, 0..) |fx_name, index| {
        const code: i64 = @field(ErrorCode, fx_name);
        for (codes[0..index]) |earlier| try std.testing.expect(earlier != code);
        codes[index] = code;
        for (defined) |entry| {
            const value = entry.object.get("const") orelse continue;
            if (value.integer != code) continue;
            // ACP's title in snake case, such as `invalid_request` for "Invalid request".
            const title = entry.object.get("title").?.string;
            var name_buf: [64]u8 = undefined;
            const name = name_buf[0..title.len];
            for (title, name) |char, *out| out.* = if (char == ' ') '_' else std.ascii.toLower(char);
            try std.testing.expectEqualStrings(name, fx_name);
        }
    }
}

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

test "Reader returns the lines another thread read ahead, in order" {
    const alloc = std.testing.allocator;
    var source = ChunkedTestSource{
        .bytes = "{\"id\":1}\n{\"id\":2}\n{\"id\":3}\n{\"id\"",
        .max_chunk = 12,
    };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    defer reader.deinit();
    const first = (try reader.readLine(alloc)).?.line;
    defer alloc.free(first);
    try std.testing.expectEqualStrings("{\"id\":1}", first);
    try std.testing.expectEqualStrings("{\"i", reader.unread());
    while (reader.readAhead(alloc) == .read) {}
    try std.testing.expect(reader.ended);
    // What was left of the first read moved to the buffer's start.
    try std.testing.expectEqual(@as(usize, 0), reader.pos);
    try std.testing.expectEqualStrings("{\"id\":2}\n{\"id\":3}\n{\"id\"", reader.unread());

    for ([_][]const u8{ "{\"id\":2}", "{\"id\":3}" }) |expected| {
        const line = (try reader.readLine(alloc)).?.line;
        defer alloc.free(line);
        try std.testing.expectEqualStrings(expected, line);
    }
    // The cut line is dropped at the end, as it is without a read ahead.
    try std.testing.expect((try reader.readLine(alloc)) == null);
}

/// A source like a terminal, which gives input again after its end. Each read
/// gives its next chunk; an empty one is the end.
const AfterEndSource = struct {
    chunks: []const []const u8,
    next: usize = 0,

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *AfterEndSource = @ptrCast(@alignCast(raw.?));
        if (self.next == self.chunks.len) return 0;
        const chunk = self.chunks[self.next];
        self.next += 1;
        @memcpy(destination[0..chunk.len], chunk);
        return chunk.len;
    }
};

test "Reader reads nothing after a read ahead found the end, though a terminal would give input again" {
    const alloc = std.testing.allocator;
    var source = AfterEndSource{ .chunks = &.{ "{\"id\":1}\n{\"id\"", ":2}\n", "", "{\"late\":1}\n" } };
    var reader = Reader.initForTesting(&source, AfterEndSource.read);
    defer reader.deinit();
    const first = (try reader.readLine(alloc)).?.line;
    defer alloc.free(first);

    // Another thread reads ahead to the end, then would read again.
    try std.testing.expectEqual(Reader.ReadAhead.read, reader.readAhead(alloc));
    try std.testing.expectEqual(Reader.ReadAhead.ended, reader.readAhead(alloc));
    try std.testing.expectEqual(Reader.ReadAhead.ended, reader.readAhead(alloc));
    // The reader's own thread takes the line, then finds the end.
    const second = (try reader.readLine(alloc)).?.line;
    defer alloc.free(second);
    try std.testing.expectEqualStrings("{\"id\":2}", second);
    try std.testing.expect((try reader.readLine(alloc)) == null);
    // Neither read the input given after the end.
    try std.testing.expectEqual(@as(usize, 3), source.next);
}

/// `count` lines, `{"id":0}` to `{"id":count-1}`, each with its newline.
fn testLines(alloc: Allocator, count: usize) ![]u8 {
    var bytes: std.Io.Writer.Allocating = .init(alloc);
    defer bytes.deinit();
    for (0..count) |id| try bytes.writer.print("{{\"id\":{d}}}\n", .{id});
    return bytes.toOwnedSlice();
}

fn expectTestLines(reader: *Reader, alloc: Allocator, count: usize) !void {
    for (0..count) |id| {
        const line = (try reader.readLine(alloc)) orelse return error.TestExpectedLine;
        defer alloc.free(line.line);
        const expected = try alloc.print("{{\"id\":{d}}}", .{id});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, line.line);
    }
}

test "Reader grows its buffer for lines read ahead past 64 KiB, and goes back to it once they are taken" {
    const alloc = std.testing.allocator;
    // More than twice the buffer, in lines.
    const count = 15_000;
    const bytes = try testLines(alloc, count);
    defer alloc.free(bytes);
    try std.testing.expect(bytes.len > 2 * 64 * 1024);
    var source = ChunkedTestSource{ .bytes = bytes, .max_chunk = 4096 };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    defer reader.deinit();

    while (reader.readAhead(alloc) == .read) {}
    try std.testing.expect(reader.ended);
    try std.testing.expectEqual(bytes.len, reader.unread().len);
    try std.testing.expect(reader.grown != null);
    try expectTestLines(&reader, alloc, count);
    try std.testing.expect((try reader.readLine(alloc)) == null);
    try std.testing.expect(reader.grown == null);
}

test "Reader stops reading ahead at its limit, and the reader still takes every line" {
    const alloc = std.testing.allocator;
    const count = 15_000;
    const bytes = try testLines(alloc, count);
    defer alloc.free(bytes);
    var source = ChunkedTestSource{ .bytes = bytes, .max_chunk = 4096 };
    var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
    defer reader.deinit();
    reader.read_ahead_limit = 100 * 1024;

    var result = reader.readAhead(alloc);
    while (result == .read) result = reader.readAhead(alloc);
    try std.testing.expectEqual(Reader.ReadAhead.full, result);
    try std.testing.expectEqual(@as(usize, 100 * 1024), source.offset);
    // The rest is read as without a read ahead.
    try expectTestLines(&reader, alloc, count);
    try std.testing.expect((try reader.readLine(alloc)) == null);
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
    try writer.writeRequest(alloc, .{ .integer = 1 }, "libfx/tool_call", "{\"name\":\"todo\",\"input\":" ++ input ++ "}");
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
        const expected_text = try stringifyValueAlloc(alloc, expected.value);
        defer alloc.free(expected_text);
        const actual_text = try stringifyValueAlloc(alloc, object.get(field).?);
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
        try Writer.writeId(w, id);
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

    // The same lines however the reads split the stream, also when another
    // thread read ahead between them (`input_watch`).
    const chunks = [_]usize{ stream.items.len + 1, smith.valueRangeAtMost(u16, 1, 64), smith.valueRangeAtMost(u16, 1, 64) };
    for (chunks, 0..) |max_chunk, pass| {
        const reads_ahead = pass == 2;
        var source = ChunkedTestSource{ .bytes = stream.items, .max_chunk = max_chunk };
        var reader = Reader.initForTesting(&source, ChunkedTestSource.read);
        defer reader.deinit();
        for (expected.items) |want| {
            if (reads_ahead) for (0..smith.valueRangeAtMost(u8, 0, 2)) |_| {
                _ = reader.readAhead(alloc);
            };
            const got = (try reader.readLineWithLimit(alloc, limit)) orelse return error.TestExpectedLine;
            switch (got) {
                .line => |line| {
                    defer alloc.free(line);
                    try std.testing.expectEqualStrings(want orelse return error.TestExpectedOverflow, line);
                },
                .overflow => try std.testing.expect(want == null),
            }
        }
        if (reads_ahead) _ = reader.readAhead(alloc);
        try std.testing.expect((try reader.readLineWithLimit(alloc, limit)) == null);
    }
}
