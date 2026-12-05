//! The reader of a connection's frames: each frame one line, read from a
//! callback that gives the connection's bytes, at most 8 MiB a frame. The fx
//! host and the bindings both read frames through it; where the bytes come
//! from, such as standard input or a socket, is the caller's. The frames are
//! `src/protocol/jsonrpc.zig`'s, and `writer.zig` writes them.
const std = @import("std");

const Allocator = std.mem.Allocator;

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

    pub fn initCallback(context: ?*anyopaque, read_fn: ReadFn) Reader {
        return .{
            .read_context = context,
            .read_fn = read_fn,
        };
    }

    fn readFromSource(self: *Reader) usize {
        return self.read_fn(self.read_context, &self.buf);
    }

    pub fn readLine(self: *Reader, alloc: Allocator) !?LineRead {
        return self.readLineWithLimit(alloc, frame_resource_byte_limit);
    }

    /// `readLine` with another limit, so that tests, the transport's fuzz test
    /// among them, reach the overflow with short frames.
    pub fn readLineWithLimit(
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

/// A source for tests: `bytes`, at most `max_chunk` of them for each read.
pub const ChunkedTestSource = struct {
    bytes: []const u8,
    offset: usize = 0,
    max_chunk: usize,

    pub fn read(raw: ?*anyopaque, destination: []u8) usize {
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
    var reader = Reader.initCallback(&source, ChunkedTestSource.read);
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
    var reader = Reader.initCallback(&source, ChunkedTestSource.read);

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
    var reader = Reader.initCallback(&source, ChunkedTestSource.read);
    try std.testing.expect((try reader.readLineWithLimit(alloc, 8)).? == .overflow);
    try std.testing.expect((try reader.readLineWithLimit(alloc, 8)) == null);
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
