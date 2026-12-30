const std = @import("std");
const builtin = @import("builtin");
const secret = @import("../core/auth/secret.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const text_utils = @import("../core/shared/text_utils.zig");

const Error = error{ OutOfMemory, ReadFailed, Cancelled, EventTooLarge, StreamTooLarge };

const Line = union(enum) { boundary, data: []const u8, ignored };

fn classify(line: []const u8) Line {
    if (line.len == 0) return .boundary;
    const colon = std.mem.findScalar(u8, line, ':') orelse line.len;
    if (!std.mem.eql(u8, line[0..colon], "data")) return .ignored;
    var value = if (colon < line.len) line[colon + 1 ..] else "";
    if (value.len > 0 and value[0] == ' ') value = value[1..];
    return .{ .data = value };
}

fn line_end(bytes: []const u8) usize {
    var offset: usize = 0;
    if (std.simd.suggestVectorLength(u8)) |width| {
        const Vector = @Vector(width, u8);
        while (bytes.len - offset >= width) : (offset += width) {
            const chunk: Vector = bytes[offset..][0..width].*;
            const matches = @select(bool, chunk == @as(Vector, @splat('\r')), @as(@Vector(width, bool), @splat(true)), chunk == @as(Vector, @splat('\n')));
            if (std.simd.firstTrue(matches)) |index| return offset + index;
        }
    }
    for (bytes[offset..], offset..) |byte, index| {
        if (byte == '\r' or byte == '\n') return index;
    }
    return bytes.len;
}

/// Told about each ignored line (such as comment keepalives) and each
/// delivered data event, so a connection watch can measure how long a
/// response body has been silent.
pub const Progress = struct {
    context: *anyopaque,
    mark_fn: *const fn (*anyopaque) void,
};

/// Request-local SSE framing. The caller owns the source and all allocations.
/// Returned data is borrowed until the next next() call or deinit().
/// Every caller reads a model stream, whose error event can quote the
/// credential its request sent, so each block the lists give back to the
/// caller's allocator is wiped first, as they grow and at deinit().
pub const Reader = struct {
    max_event_bytes: usize,
    max_total_bytes: ?usize = null,
    progress: ?Progress = null,
    line: std.ArrayList(u8) = .empty,
    data: std.ArrayList(u8) = .empty,
    total_bytes: usize = 0,
    ignored_count: usize = 0,
    first_line: bool = true,
    skip_lf: bool = false,

    pub fn deinit(self: *Reader, alloc: std.mem.Allocator) void {
        var wiping: secret.Wiping = .init(alloc);
        self.line.deinit(wiping.allocator());
        self.data.deinit(wiping.allocator());
        self.* = undefined;
    }

    /// Reads through one blank-line delimiter without waiting for the next event.
    /// Cancellation is checked before reads; blocked I/O remains source-owned.
    pub fn next(self: *Reader, alloc: std.mem.Allocator, source: *std.Io.Reader, cancelled: *const std.atomic.Value(bool)) Error!?[]const u8 {
        // `Wiping` holds only `alloc`, and the lists keep no allocator, so a
        // new one each call frees and grows the same blocks.
        var wiping: secret.Wiping = .init(alloc);
        return self.read_event(wiping.allocator(), source, cancelled);
    }

    fn read_event(self: *Reader, alloc: std.mem.Allocator, source: *std.Io.Reader, cancelled: *const std.atomic.Value(bool)) Error!?[]const u8 {
        self.data.clearRetainingCapacity();
        var saw_data = false;
        while (try self.read_line(alloc, source, cancelled)) |raw| {
            const line = if (self.first_line and std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
            self.first_line = false;
            switch (classify(line)) {
                .ignored => {
                    self.ignored_count +|= 1;
                    if (self.progress) |progress| progress.mark_fn(progress.context);
                },
                .boundary => if (saw_data) {
                    if (self.progress) |progress| progress.mark_fn(progress.context);
                    return self.data.items;
                },
                .data => |value| {
                    if (saw_data) {
                        if (self.data.items.len == self.max_event_bytes) return error.EventTooLarge;
                        try self.data.append(alloc, '\n');
                    }
                    if (value.len > self.max_event_bytes - self.data.items.len) return error.EventTooLarge;
                    if (!saw_data and self.line.items.len > 0) {
                        // Reuse owned split-line storage instead of retaining a second large payload.
                        @memmove(self.line.items[0..value.len], value);
                        self.line.items.len = value.len;
                        std.mem.swap(std.ArrayList(u8), &self.line, &self.data);
                    } else try self.data.appendSlice(alloc, value);
                    saw_data = true;
                },
            }
        }
        // EOF is not an event delimiter; consumers still require terminal proof.
        return null;
    }

    noinline fn consume(self: *Reader, source: *std.Io.Reader, count: usize) Error!void {
        if (self.max_total_bytes) |limit| {
            if (count > limit - self.total_bytes) return error.StreamTooLarge;
            self.total_bytes += count;
        }
        source.toss(count);
    }

    fn read_line(self: *Reader, alloc: std.mem.Allocator, source: *std.Io.Reader, cancelled: *const std.atomic.Value(bool)) Error!?[]const u8 {
        self.line.clearRetainingCapacity();
        while (true) {
            if (cancelled.load(.seq_cst)) return error.Cancelled;
            var bytes = source.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
            if (cancelled.load(.seq_cst)) return error.Cancelled;
            if (self.skip_lf) {
                self.skip_lf = false;
                if (bytes[0] == '\n') {
                    try self.consume(source, 1);
                    bytes = bytes[1..];
                    if (bytes.len == 0) continue;
                }
            }
            const end = line_end(bytes);
            if (end > self.max_event_bytes - self.line.items.len) return error.EventTooLarge;
            if (end < bytes.len) {
                self.skip_lf = bytes[end] == '\r';
                try self.consume(source, end + 1);
                if (self.line.items.len == 0) return bytes[0..end];
                try self.line.appendSlice(alloc, bytes[0..end]);
                return self.line.items;
            }
            try self.consume(source, end);
            try self.line.appendSlice(alloc, bytes);
        }
    }
};

/// Linear-time streaming repetition detector (`RULES.md` A1, RULES A2, RULES D8).
/// Reports repetition only after `min_channel_bytes` on a channel and at least
/// `min_repeat_bytes` (and two full copies) of a consecutive pattern of period
/// `1..max_period_bytes`. Allocates `last_pos` lazily at `min_channel_bytes`.
pub const RepetitionDetector = struct {
    pub const min_channel_bytes: usize = 16 * 1024;
    pub const min_repeat_bytes: usize = 8 * 1024;
    pub const extended_repeat_bytes: usize = 64 * 1024;
    pub const window_bytes: usize = 16 * 1024;
    pub const max_period_bytes: usize = 8 * 1024;
    const hash_window_bytes: usize = 32;
    const ring_index_mask: u64 = window_bytes - 1;
    const slice_index_mask: u64 = std.math.maxInt(u64);

    pub const Options = struct {
        relaxed: bool = false,
        fingerprint_out: ?*?[32]u8 = null,
    };

    pub fn repeatLimitBytes(relaxed: bool) u32 {
        return if (relaxed) extended_repeat_bytes else min_repeat_bytes;
    }
    const table_len: usize = 4096;
    const table_mask: usize = table_len - 1;
    const hash_base: u64 = 1315423911;
    const hash_base_pow: u64 = powU64(hash_base, hash_window_bytes - 1);
    const scan_budget_per_byte: u32 = 8;
    const max_scan_budget: u32 = 32 * 1024;
    const CompareCount = if (builtin.is_test) u64 else u0;

    last_pos: ?*[table_len]u32 = null,
    total_bytes: u64 = 0,
    hash: u64 = 0,
    active_run: u32 = 0,
    scan_budget: u32 = 0,
    active_period: u16 = 0,
    comparisons: CompareCount = 0,

    fn powU64(base: u64, exp: usize) u64 {
        var result: u64 = 1;
        for (0..exp) |_| result *%= base;
        return result;
    }

    fn allocTable(self: *RepetitionDetector, alloc: std.mem.Allocator) std.mem.Allocator.Error!void {
        const table = try alloc.create([table_len]u32);
        table.* = @splat(0);
        self.last_pos = table;
    }

    /// Frees `last_pos` if allocated; safe to call multiple times.
    pub fn deinit(self: *RepetitionDetector, alloc: std.mem.Allocator) void {
        if (self.last_pos) |table| {
            alloc.destroy(table);
            self.last_pos = null;
        }
    }

    /// Scans `full[prev_len..]` directly against `full` without copying.
    /// Leaves `last_pos` unallocated below `min_channel_bytes`, priming
    /// `full[0..prev_len]` when the slice first crosses `min_channel_bytes`.
    pub noinline fn feedSliceWithLimit(self: *RepetitionDetector, alloc: std.mem.Allocator, full: []const u8, prev_len: usize, repeat_limit: u32) std.mem.Allocator.Error!bool {
        std.debug.assert(prev_len <= full.len);
        if (full.len < min_channel_bytes) return false;
        const start = if (self.last_pos == null) blk: {
            try self.allocTable(alloc);
            self.total_bytes = 0;
            self.hash = 0;
            self.active_period = 0;
            self.active_run = 0;
            self.scan_budget = 0;
            break :blk 0;
        } else prev_len;
        for (start..full.len) |idx| {
            if (self.step(full[idx], full, slice_index_mask, repeat_limit)) return true;
        }
        return false;
    }

    /// SHA-256 fingerprint of the cut channel kind, label (e.g. tool name), cut
    /// offset, detected period, and ordered trailing window bytes. Called only
    /// on the error path when repetition triggers so non-repeating streams pay
    /// no hashing cost and chunking differences produce the same digest.
    pub noinline fn cutFingerprint(self: *const RepetitionDetector, channel_tag: u8, label: []const u8, buf: []const u8, is_ring: bool) [32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var head_buf: [9]u8 = undefined;
        head_buf[0] = channel_tag;
        std.mem.writeInt(u64, head_buf[1..9], label.len, .little);
        hasher.update(&head_buf);
        hasher.update(label);
        var meta_buf: [10]u8 = undefined;
        std.mem.writeInt(u64, meta_buf[0..8], self.total_bytes, .little);
        std.mem.writeInt(u16, meta_buf[8..10], self.active_period, .little);
        hasher.update(&meta_buf);
        const keep: usize = @intCast(@min(self.total_bytes, window_bytes));
        if (is_ring) {
            const head: usize = @intCast((self.total_bytes - keep) & ring_index_mask);
            const first = @min(keep, window_bytes - head);
            hasher.update(buf[head .. head + first]);
            if (first < keep) hasher.update(buf[0 .. keep - first]);
        } else {
            const end: usize = @intCast(self.total_bytes);
            hasher.update(buf[end - keep .. end]);
        }
        var out: [32]u8 = undefined;
        hasher.final(&out);
        return out;
    }

    inline fn byteAt(buf: []const u8, index_mask: u64, pos: u64) u8 {
        return buf[@intCast(pos & index_mask)];
    }

    noinline fn step(self: *RepetitionDetector, byte: u8, buf: []const u8, index_mask: u64, repeat_limit: u32) bool {
        const pos = self.total_bytes;
        const end_pos = pos + 1;
        self.total_bytes = end_pos;
        if (pos >= hash_window_bytes) {
            self.hash -%= @as(u64, byteAt(buf, index_mask, pos - hash_window_bytes)) *% hash_base_pow;
        }
        self.hash = self.hash *% hash_base +% byte;
        self.scan_budget = @min(max_scan_budget, self.scan_budget + scan_budget_per_byte);
        if (end_pos < hash_window_bytes) return false;

        const table = self.last_pos.?;
        const bucket: usize = @intCast((self.hash ^ (self.hash >> 24) ^ (self.hash >> 48)) & table_mask);
        const prev = table[bucket];
        const tag: u32 = @truncate(end_pos);
        table[bucket] = tag;

        if (self.active_period != 0) {
            if (comptime builtin.is_test) self.comparisons += 1;
            if (byte == byteAt(buf, index_mask, pos - self.active_period)) {
                self.active_run +|= 1;
            } else {
                self.active_period = 0;
                self.active_run = 0;
            }
        }
        if (self.active_period == 0 and prev != 0 and tag != 0 and self.scan_budget >= hash_window_bytes) {
            const dist: usize = tag -% prev;
            const avail: usize = @intCast(@min(end_pos, window_bytes));
            if (dist >= 1 and dist <= max_period_bytes and dist + hash_window_bytes <= avail) {
                var matched: usize = 0;
                while (matched < hash_window_bytes) : (matched += 1) {
                    if (comptime builtin.is_test) self.comparisons += 1;
                    if (byteAt(buf, index_mask, pos - matched) != byteAt(buf, index_mask, pos - matched - dist)) break;
                }
                self.scan_budget -|= @intCast(matched + @intFromBool(matched < hash_window_bytes));
                if (matched == hash_window_bytes) {
                    const max_back = avail - dist;
                    while (matched < max_back and self.scan_budget > 0) {
                        self.scan_budget -= 1;
                        if (comptime builtin.is_test) self.comparisons += 1;
                        if (byteAt(buf, index_mask, pos - matched) != byteAt(buf, index_mask, pos - matched - dist)) break;
                        matched += 1;
                    }
                    self.active_period = @intCast(dist);
                    self.active_run = @intCast(dist + matched);
                }
            }
        }
        return end_pos >= min_channel_bytes and
            self.active_period != 0 and
            self.active_run >= repeat_limit and
            self.active_run >= @as(u32, self.active_period) * 2;
    }
};

/// Ring-buffered repetition detector for `text-delta` and `reasoning-delta`.
/// Allocates the `16 KiB` ring on first non-empty delta and `last_pos` only at
/// `min_channel_bytes`; the caller owns both via `deinit`.
pub const RepetitionChannel = struct {
    ring: ?*[RepetitionDetector.window_bytes]u8 = null,
    buffered: u16 = 0,
    detector: RepetitionDetector = .{},

    pub fn deinit(self: *RepetitionChannel, alloc: std.mem.Allocator) void {
        self.detector.deinit(alloc);
        if (self.ring) |ring| {
            alloc.destroy(ring);
            self.ring = null;
        }
    }

    pub fn feed(self: *RepetitionChannel, alloc: std.mem.Allocator, delta: []const u8) std.mem.Allocator.Error!bool {
        return self.feedWithLimit(alloc, delta, RepetitionDetector.min_repeat_bytes);
    }

    pub noinline fn feedWithLimit(self: *RepetitionChannel, alloc: std.mem.Allocator, delta: []const u8, repeat_limit: u32) std.mem.Allocator.Error!bool {
        if (delta.len == 0) return false;
        const ring = self.ring orelse blk: {
            const allocated = try alloc.create([RepetitionDetector.window_bytes]u8);
            allocated.* = undefined;
            self.ring = allocated;
            break :blk allocated;
        };
        if (self.detector.last_pos == null) {
            const buffered: usize = self.buffered;
            if (delta.len < RepetitionDetector.min_channel_bytes - buffered) {
                @memcpy(ring[buffered .. buffered + delta.len], delta);
                self.buffered = @intCast(buffered + delta.len);
                return false;
            }
            try self.detector.allocTable(alloc);
            self.buffered = 0;
            for (0..buffered) |idx| {
                _ = self.detector.step(ring[idx], ring, RepetitionDetector.ring_index_mask, repeat_limit);
            }
        }
        for (delta) |byte| {
            const pos: usize = @intCast(self.detector.total_bytes & RepetitionDetector.ring_index_mask);
            ring[pos] = byte;
            if (self.detector.step(byte, ring, RepetitionDetector.ring_index_mask, repeat_limit)) return true;
        }
        return false;
    }

    pub fn cutFingerprint(self: *const RepetitionChannel, channel_tag: u8) [32]u8 {
        return self.detector.cutFingerprint(channel_tag, "", self.ring.?[0..], true);
    }
};

test "provider framing preserves data across encoding and chunk boundaries" {
    const payloads = [_][]const u8{
        "data: one\ndata:  two \n\ndata:three\n\n",
        "\xef\xbb\xbf: heartbeat\r\nevent: message\r\ndata: one\r\ndata:  two \r\n\r\ndata:three\r\n\r\n",
        "data: one\rdata:  two \r\rdata:three\r\r",
    };
    for (payloads) |payload| for (1..payload.len + 1) |size| {
        const buffer = try std.testing.allocator.alloc(u8, size);
        defer std.testing.allocator.free(buffer);
        var fixed = std.Io.Reader.fixed(payload);
        var source = fixed.limited(.unlimited, buffer);
        var reader = Reader{ .max_event_bytes = 128 };
        defer reader.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectEqualStrings("one\n two ", (try reader.next(std.testing.allocator, &source.interface, &cancelled)).?);
        try std.testing.expectEqualStrings("three", (try reader.next(std.testing.allocator, &source.interface, &cancelled)).?);
        try std.testing.expectEqual(null, try reader.next(std.testing.allocator, &source.interface, &cancelled));
    };
}

test "provider framing never dispatches an unfinished event" {
    for ([_][]const u8{ "", ": comment\n\n", "data: partial", "data: partial\n", "data: one\ndata: two\n" }) |payload| {
        var source = std.Io.Reader.fixed(payload);
        var reader = Reader{ .max_event_bytes = 128 };
        defer reader.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectEqual(null, try reader.next(std.testing.allocator, &source, &cancelled));
    }
}

test "provider framing preserves long fields with mixed delimiters" {
    var text: [129]u8 = undefined;
    @memset(&text, 'x');
    const alloc = std.testing.allocator;
    for (0..text.len + 1) |size| {
        const wire = try std.mem.concat(alloc, u8, &.{ "data:", text[0..size], "\r\rdata:tail\n\n" });
        defer alloc.free(wire);
        var source = std.Io.Reader.fixed(wire);
        var reader = Reader{ .max_event_bytes = 256 };
        defer reader.deinit(alloc);
        const cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectEqualStrings(text[0..size], (try reader.next(alloc, &source, &cancelled)).?);
        try std.testing.expectEqualStrings("tail", (try reader.next(alloc, &source, &cancelled)).?);
    }
}

test "provider framing stops at the delimiter and observes cancellation" {
    const payload = "data: first\r\r";
    var source = std.Io.Reader.failing;
    source.buffer = @constCast(payload);
    source.end = payload.len;
    var reader = Reader{ .max_event_bytes = 128 };
    defer reader.deinit(std.testing.allocator);
    var cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectEqualStrings("first", (try reader.next(std.testing.allocator, &source, &cancelled)).?);
    cancelled.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, reader.next(std.testing.allocator, &source, &cancelled));
    cancelled.store(false, .seq_cst);
    try std.testing.expectError(error.ReadFailed, reader.next(std.testing.allocator, &source, &cancelled));
}

test "provider framing bounds lines assembled events and ignored wire" {
    const cases = [_]struct { name: []const u8, wire: []const u8, max: usize, expected: ?[]const u8 }{
        .{ .name = "an event at the limit", .wire = "data: 12\n\n", .max = 8, .expected = "12" },
        .{ .name = "an event one byte over the limit", .wire = "data: 12\n\n", .max = 7, .expected = null },
        .{ .name = "joined lines at the limit", .wire = "data:12\ndata:34\ndata:56\n\n", .max = 8, .expected = "12\n34\n56" },
        .{ .name = "joined lines one byte over the limit", .wire = "data:12\ndata:34\ndata:56\n\n", .max = 7, .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var source = std.Io.Reader.fixed(case.wire);
        var reader = Reader{ .max_event_bytes = case.max };
        defer reader.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        if (case.expected) |expected| {
            try std.testing.expectEqualStrings(expected, (try reader.next(std.testing.allocator, &source, &cancelled)).?);
        } else try std.testing.expectError(error.EventTooLarge, reader.next(std.testing.allocator, &source, &cancelled));
    }
    const wire = ": ignored\r\nevent: message\r\ndata:x\r\n\r\n";
    for ([_]usize{ wire.len, wire.len - 2 }) |limit| {
        var source = std.Io.Reader.fixed(wire);
        var reader = Reader{ .max_event_bytes = 64, .max_total_bytes = limit };
        defer reader.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        if (limit == wire.len) {
            try std.testing.expectEqualStrings("x", (try reader.next(std.testing.allocator, &source, &cancelled)).?);
            try std.testing.expectEqual(null, try reader.next(std.testing.allocator, &source, &cancelled));
        } else try std.testing.expectError(error.StreamTooLarge, reader.next(std.testing.allocator, &source, &cancelled));
    }
}

test "provider framing cancellation during a read prevents publication" {
    const Source = struct {
        reader: std.Io.Reader,
        cancelled: std.atomic.Value(bool) = .init(false),

        fn read_vec(raw: *std.Io.Reader, _: [][]u8) std.Io.Reader.Error!usize {
            const self: *@This() = @fieldParentPtr("reader", raw);
            self.cancelled.store(true, .seq_cst);
            raw.buffer[raw.end] = '\n';
            raw.end += 1;
            return 0;
        }
    };
    var buffer: [12]u8 = undefined;
    @memcpy(buffer[0..8], "data: x\n");
    var source = Source{ .reader = .{ .buffer = &buffer, .seek = 0, .end = 8, .vtable = &.{ .stream = std.Io.Reader.failing.vtable.stream, .readVec = Source.read_vec } } };
    var reader = Reader{ .max_event_bytes = 64 };
    defer reader.deinit(std.testing.allocator);
    try std.testing.expectError(error.Cancelled, reader.next(std.testing.allocator, &source.reader, &source.cancelled));
}

/// The most bytes of an input that the `sse_framing` fuzz function reads. A
/// saved input past it reads as empty.
const sse_framing_buffer_bytes = 128;

test "provider framing fuzzes chunk-invariant event data" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var text: [sse_framing_buffer_bytes]u8 = undefined;
            const len = smith.slice(&text);
            const bytes = text[0..len];
            for (bytes) |*byte| byte.* = 'a' + byte.* % 26;
            const alloc = std.testing.allocator;
            const wire = try std.mem.concat(alloc, u8, &.{ "\xef\xbb\xbf: ", bytes, "\r\nevent: msg\r\n\r\ndata:", bytes, "\r\ndata: tail\r\n\r\n" });
            defer alloc.free(wire);
            const expected = try std.mem.concat(alloc, u8, &.{ bytes, "\ntail" });
            defer alloc.free(expected);
            const Counter = struct {
                marks: usize = 0,
                fn mark(ctx: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.marks += 1;
                }
            };
            var counter: Counter = .{};
            var fixed = std.Io.Reader.fixed(wire);
            var buffer: [32]u8 = undefined;
            var source = fixed.limited(.unlimited, buffer[0 .. 1 + bytes.len % buffer.len]);
            var reader = Reader{ .max_event_bytes = 256, .progress = .{ .context = &counter, .mark_fn = Counter.mark } };
            defer reader.deinit(alloc);
            const cancelled = std.atomic.Value(bool).init(false);
            try std.testing.expectEqualStrings(expected, (try reader.next(alloc, &source.interface, &cancelled)).?);
            try std.testing.expectEqual(null, try reader.next(alloc, &source.interface, &cancelled));
            try std.testing.expectEqual(@as(usize, 2), reader.ignored_count);
            try std.testing.expectEqual(@as(usize, 3), counter.marks);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "", "one", "split every field" }) ++ @import("fuzz_corpus").sse_framing.*) });
}

test "sse reader marks progress and counts ignored lines across chunk splits" {
    const Counter = struct {
        marks: usize = 0,
        fn mark(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.marks += 1;
        }
        fn progress(self: *@This()) Progress {
            return .{ .context = self, .mark_fn = mark };
        }
    };
    const alloc = std.testing.allocator;
    const wire = ": ping\n\nevent: ping\r\n:\r\ndata: hi\n\n\n\n:";
    const cancelled = std.atomic.Value(bool).init(false);
    for ([_]usize{ 1, 2, 3, 7, wire.len }) |size| {
        errdefer std.debug.print("failed chunk size: {d}\n", .{size});
        const buf = try alloc.alloc(u8, size);
        defer alloc.free(buf);
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buf);
        var counter: Counter = .{};
        var reader = Reader{ .max_event_bytes = 128, .progress = counter.progress() };
        defer reader.deinit(alloc);
        try std.testing.expectEqualStrings("hi", (try reader.next(alloc, &source.interface, &cancelled)).?);
        try std.testing.expectEqual(null, try reader.next(alloc, &source.interface, &cancelled));
        try std.testing.expectEqual(@as(usize, 3), reader.ignored_count);
        try std.testing.expectEqual(@as(usize, 4), counter.marks);
    }

    // Bare empty lines never record progress or count as ignored lines.
    {
        var source = std.Io.Reader.fixed("\n\n\n");
        var counter: Counter = .{};
        var reader = Reader{ .max_event_bytes = 64, .progress = counter.progress() };
        defer reader.deinit(alloc);
        try std.testing.expectEqual(null, try reader.next(alloc, &source, &cancelled));
        try std.testing.expectEqual(@as(usize, 0), reader.ignored_count);
        try std.testing.expectEqual(@as(usize, 0), counter.marks);
    }

    // ignored_count saturates instead of overflowing.
    {
        var source = std.Io.Reader.fixed(":\n");
        var counter: Counter = .{};
        var reader = Reader{ .max_event_bytes = 64, .ignored_count = std.math.maxInt(usize), .progress = counter.progress() };
        defer reader.deinit(alloc);
        try std.testing.expectEqual(null, try reader.next(alloc, &source, &cancelled));
        try std.testing.expectEqual(std.math.maxInt(usize), reader.ignored_count);
        try std.testing.expectEqual(@as(usize, 1), counter.marks);
    }
}

test "sse reader cancels active ignored line flood" {
    const Counter = struct {
        marks: usize = 0,
        fn mark(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.marks += 1;
        }
    };
    const FloodSource = struct {
        const frame = ": ping\n";
        reader: std.Io.Reader,
        cancelled: std.atomic.Value(bool) = .init(false),
        lines_read: usize = 0,
        offset: usize = 0,

        fn fill(self: *@This(), dest: []u8) usize {
            const rem = frame[self.offset..];
            const n = @min(dest.len, rem.len);
            @memcpy(dest[0..n], rem[0..n]);
            self.offset += n;
            if (self.offset == frame.len) {
                self.offset = 0;
                self.lines_read += 1;
                if (self.lines_read == 5) self.cancelled.store(true, .seq_cst);
            }
            return n;
        }

        fn read_vec(raw: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
            const self: *@This() = @alignCast(@fieldParentPtr("reader", raw));
            for (data) |dest| if (dest.len > 0) return self.fill(dest);
            const dest = raw.buffer[raw.end..];
            if (dest.len == 0) return 0;
            raw.end += self.fill(dest);
            return 0;
        }
    };
    var buffer: [FloodSource.frame.len]u8 = undefined;
    var source = FloodSource{
        .reader = .{
            .buffer = &buffer,
            .seek = 0,
            .end = 0,
            .vtable = &.{ .stream = std.Io.Reader.failing.vtable.stream, .readVec = FloodSource.read_vec },
        },
    };
    var counter: Counter = .{};
    var reader = Reader{ .max_event_bytes = 64, .progress = .{ .context = &counter, .mark_fn = Counter.mark } };
    defer reader.deinit(std.testing.allocator);
    try std.testing.expectError(error.Cancelled, reader.next(std.testing.allocator, &source.reader, &source.cancelled));
    try std.testing.expect(source.lines_read <= 6);
    try std.testing.expect(reader.ignored_count >= 4);
    try std.testing.expectEqual(reader.ignored_count, counter.marks);
}

test "sse reader fuzz progress invariant" {
    const Counter = struct {
        marks: usize = 0,
        fn mark(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.marks += 1;
        }
    };
    const kinds = [_][]const u8{ ": c", "event: e", "retry: 1", "", "data: v" };
    const eols = [_][]const u8{ "\n", "\r", "\r\n" };
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x2026_1229);
    const rng = prng.random();
    const cancelled = std.atomic.Value(bool).init(false);

    for (0..200) |iter| {
        errdefer std.debug.print("failed fuzz iteration: {d}\n", .{iter});
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        const frame_count = rng.intRangeAtMost(usize, 1, 24);
        for (0..frame_count) |_| {
            const kind_idx = rng.intRangeLessThan(usize, 0, kinds.len);
            const eol = eols[rng.intRangeLessThan(usize, 0, eols.len)];
            try wire.appendSlice(alloc, kinds[kind_idx]);
            try wire.appendSlice(alloc, eol);
        }
        if (rng.boolean()) try wire.append(alloc, ':');

        // Derive expected counts from the concatenated wire so adjacent `\r`
        // and `\n` bytes from separate frames coalesce per SSE framing rules.
        var expected_ignored: usize = 0;
        var expected_data: usize = 0;
        var saw_data = false;
        var pos: usize = 0;
        var line_start: usize = 0;
        while (pos < wire.items.len) {
            const byte = wire.items[pos];
            if (byte != '\r' and byte != '\n') {
                pos += 1;
                continue;
            }
            const line = wire.items[line_start..pos];
            pos += if (byte == '\r' and pos + 1 < wire.items.len and wire.items[pos + 1] == '\n') 2 else 1;
            line_start = pos;
            if (line.len == 0) {
                if (saw_data) {
                    expected_data += 1;
                    saw_data = false;
                }
            } else if (std.mem.startsWith(u8, line, "data:") or std.mem.eql(u8, line, "data")) {
                saw_data = true;
            } else {
                expected_ignored += 1;
            }
        }

        var ref_events: std.ArrayList([]u8) = .empty;
        defer {
            for (ref_events.items) |item| alloc.free(item);
            ref_events.deinit(alloc);
        }
        var ref_counter: Counter = .{};
        var ref_source = std.Io.Reader.fixed(wire.items);
        var ref_reader = Reader{ .max_event_bytes = 256, .progress = .{ .context = &ref_counter, .mark_fn = Counter.mark } };
        defer ref_reader.deinit(alloc);
        while (try ref_reader.next(alloc, &ref_source, &cancelled)) |event| {
            try ref_events.append(alloc, try alloc.dupe(u8, event));
        }

        const chunk_size = rng.intRangeAtMost(usize, 1, 16);
        var chunk_buf: [16]u8 = undefined;
        var chunk_fixed = std.Io.Reader.fixed(wire.items);
        var chunk_source = chunk_fixed.limited(.unlimited, chunk_buf[0..chunk_size]);
        var chunk_counter: Counter = .{};
        var chunk_reader = Reader{ .max_event_bytes = 256, .progress = .{ .context = &chunk_counter, .mark_fn = Counter.mark } };
        defer chunk_reader.deinit(alloc);

        var idx: usize = 0;
        while (try chunk_reader.next(alloc, &chunk_source.interface, &cancelled)) |event| : (idx += 1) {
            try std.testing.expect(idx < ref_events.items.len);
            try std.testing.expectEqualStrings(ref_events.items[idx], event);
        }
        try std.testing.expectEqual(ref_events.items.len, idx);
        try std.testing.expectEqual(expected_data, idx);
        try std.testing.expectEqual(expected_ignored, ref_reader.ignored_count);
        try std.testing.expectEqual(expected_ignored, chunk_reader.ignored_count);
        try std.testing.expectEqual(expected_ignored + expected_data, ref_counter.marks);
        try std.testing.expectEqual(expected_ignored + expected_data, chunk_counter.marks);
    }
}

test "every saved input of the sse_framing fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").sse_framing, sse_framing_buffer_bytes);
}

/// An error event that quotes the key over two `data:` lines, padded past a
/// list's first capacity so the lists grow again after they hold it.
const quoting_error_event = "data: {\"error\":{\"message\":\"refused SECRET_MARK" ++ text_utils.repeat("x", 512) ++ "\",\n" ++
    "data: \"code\":\"invalid_api_key\"}}\n\n";

test "provider framing wipes each block a growing event that quotes the key gives back" {
    for ([_]usize{ 1, 7, 64 }) |size| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(quoting_error_event);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        var reader = Reader{ .max_event_bytes = 1024 };
        // The blocks come from `std.testing.allocator`, under the scan.
        defer reader.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        const event = (try reader.next(scan.allocator(), &source.interface, &cancelled)).?;
        try std.testing.expect(std.mem.find(u8, event, "SECRET_MARK") != null);
        // Before deinit, so only the blocks the growth gave back count.
        try scan.expectWiped();
    }
}

test "provider framing wipes the blocks that hold an event quoting the key at deinit" {
    for ([_]usize{ 1, 7, 64 }) |size| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(quoting_error_event);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        var reader = Reader{ .max_event_bytes = 1024 };
        const cancelled = std.atomic.Value(bool).init(false);
        _ = (try reader.next(scan.allocator(), &source.interface, &cancelled)).?;
        const released_before_deinit = scan.released;
        reader.deinit(scan.allocator());
        try std.testing.expect(scan.released > released_before_deinit);
        try scan.expectWiped();
    }
}

fn check_allocations(alloc: std.mem.Allocator) !void {
    var fixed = std.Io.Reader.fixed("data: first\ndata: second\n\n");
    var buffer: [3]u8 = undefined;
    var source = fixed.limited(.unlimited, &buffer);
    var reader = Reader{ .max_event_bytes = 128 };
    defer reader.deinit(alloc);
    const cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectEqualStrings("first\nsecond", (try reader.next(alloc, &source.interface, &cancelled)).?);
}

test "provider framing releases allocations on failure" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_allocations, .{});
}

test "provider framing reuses split-line storage for large events" {
    const alloc = testing_allocator.no_resize;
    const text = text_utils.repeat("x", 64 * 1024);
    var fixed = std.Io.Reader.fixed("data: " ++ text ++ "\n\n");
    var buffer: [128]u8 = undefined;
    var source = fixed.limited(.unlimited, &buffer);
    var tracked = std.testing.FailingAllocator.init(alloc, .{});
    var reader = Reader{ .max_event_bytes = 128 * 1024 };
    defer reader.deinit(tracked.allocator());
    const cancelled = std.atomic.Value(bool).init(false);
    try std.testing.expectEqualStrings(text, (try reader.next(tracked.allocator(), &source.interface, &cancelled)).?);
    try std.testing.expect(tracked.allocated_bytes - tracked.freed_bytes < 2 * text.len);
}

fn fillUniqueAscii(buf: []u8, seed: usize) void {
    for (buf, 0..) |*b, i| {
        const x = (i +% seed) *% 2654435761;
        b.* = @intCast('a' + ((x ^ (x >> 7) ^ (x >> 15)) % 26));
    }
}

test "streaming repetition breaker: triggers at 8 KiB for pattern sizes 1..8192 past 16 KiB" {
    const alloc = std.testing.allocator;
    var below = RepetitionChannel{};
    defer below.deinit(alloc);
    const short_rep = text_utils.repeat("a", RepetitionDetector.min_channel_bytes - 1);
    try std.testing.expect(!(try below.feed(alloc, short_rep)));

    var preamble: [RepetitionDetector.min_channel_bytes + 64]u8 = undefined;
    fillUniqueAscii(&preamble, 11);
    preamble[preamble.len - 1] = 0xff;

    for ([_]usize{ 1, 2, 7, 32, 64, 1_024, 4_096, 8_192 }) |period| {
        const unit = try alloc.alloc(u8, period);
        defer alloc.free(unit);
        fillUniqueAscii(unit, 10_000 + period * 13);
        const trigger_len = @max(RepetitionDetector.min_repeat_bytes, period * 2);

        var ch = RepetitionChannel{};
        defer ch.deinit(alloc);
        try std.testing.expect(!(try ch.feed(alloc, &preamble)));

        var fed: usize = 0;
        while (fed + 1 < trigger_len) {
            const want = @min(period, trigger_len - 1 - fed);
            const start = fed % period;
            const take = @min(want, period - start);
            try std.testing.expect(!(try ch.feed(alloc, unit[start .. start + take])));
            fed += take;
        }
        const final_byte = [_]u8{unit[(trigger_len - 1) % period]};
        try std.testing.expect(try ch.feed(alloc, &final_byte));
    }
}

test "streaming repetition breaker: allows boilerplate and good repeating files under 8 KiB and 100 KiB unique" {
    const alloc = std.testing.allocator;
    var preamble: [18 * 1024]u8 = undefined;
    fillUniqueAscii(&preamble, 3);
    const unit32 = "BOILERPLATE_32_BYTE_UNIT_0123456";
    var unit512: [512]u8 = undefined;
    fillUniqueAscii(&unit512, 77);
    const zeros_row = "  [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],\n";
    const fixture_row = "  {\"role\": \"member\", \"active\": true, \"tier\": 1},\n";
    const test_case = "test \"case\" { try std.testing.expectEqual(@as(u8, 1), 1); }\n";

    var ch = RepetitionChannel{};
    defer ch.deinit(alloc);
    try std.testing.expect(!(try ch.feed(alloc, &preamble)));
    for (0..20) |_| try std.testing.expect(!(try ch.feed(alloc, unit32)));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP1|")));
    for (0..8) |_| try std.testing.expect(!(try ch.feed(alloc, &unit512)));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP2|")));
    try std.testing.expect(!(try ch.feed(alloc, text_utils.repeat("z", 8_000))));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP3|")));
    for (0..80) |_| try std.testing.expect(!(try ch.feed(alloc, zeros_row)));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP4|")));
    for (0..75) |_| try std.testing.expect(!(try ch.feed(alloc, fixture_row)));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP5|")));
    for (0..70) |_| try std.testing.expect(!(try ch.feed(alloc, test_case)));
    try std.testing.expect(!(try ch.feed(alloc, "|SEP6|")));
    try std.testing.expect(!(try ch.feed(alloc, text_utils.repeat("|---", 300))));
    try std.testing.expect(!(try ch.feed(alloc, text_utils.repeat(" \t\r\n", 400))));

    const unique = try alloc.alloc(u8, 120 * 1024);
    defer alloc.free(unique);
    fillUniqueAscii(unique, 999);
    try std.testing.expect(!(try ch.feed(alloc, unique)));
}

test "streaming repetition breaker: stays linear on pathological input and allocates last_pos lazily" {
    const alloc = std.testing.allocator;
    // Alternating "ab" + unique break every 1 KiB keeps full 100 KiB running without triggering.
    var path_ch = RepetitionChannel{};
    defer path_ch.deinit(alloc);
    var total_fed: usize = 0;
    for (0..100) |i| {
        const ab = text_utils.repeat("ab", 512);
        var sep: [16]u8 = undefined;
        fillUniqueAscii(&sep, 50_000 + i * 29);
        try std.testing.expect(!(try path_ch.feed(alloc, ab)));
        try std.testing.expect(!(try path_ch.feed(alloc, &sep)));
        total_fed += ab.len + sep.len;
    }
    try std.testing.expect(path_ch.detector.comparisons <= total_fed * 10);

    // Pure "abab..." triggers immediately at min_channel_bytes in linear work.
    var ab_ch = RepetitionChannel{};
    defer ab_ch.deinit(alloc);
    try std.testing.expect(try ab_ch.feed(alloc, text_utils.repeat("ab", 64 * 1024)));
    try std.testing.expect(ab_ch.detector.comparisons <= RepetitionDetector.min_channel_bytes * 2);

    // Padding-interleaved input stays linear.
    var pad_ch = RepetitionChannel{};
    defer pad_ch.deinit(alloc);
    var pad_total: usize = 0;
    for (0..64) |i| {
        const spaces = text_utils.repeat(" ", 2_000);
        var sep: [16]u8 = undefined;
        fillUniqueAscii(&sep, 90_000 + i * 37);
        try std.testing.expect(!(try pad_ch.feed(alloc, spaces)));
        try std.testing.expect(!(try pad_ch.feed(alloc, &sep)));
        pad_total += spaces.len + sep.len;
    }
    try std.testing.expect(pad_ch.detector.comparisons <= pad_total * 10);

    // Lazy allocation: zero allocations in feedSliceWithLimit below 16_384 B, freed on deinit.
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });
    var slice_det = RepetitionDetector{};
    defer slice_det.deinit(alloc);
    const small = text_utils.repeat("a", RepetitionDetector.min_channel_bytes - 1);
    try std.testing.expect(!(try slice_det.feedSliceWithLimit(failing.allocator(), small, 0, RepetitionDetector.min_repeat_bytes)));
    try std.testing.expect(slice_det.last_pos == null);
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);

    const exact = text_utils.repeat("a", RepetitionDetector.min_channel_bytes);
    try std.testing.expect(try slice_det.feedSliceWithLimit(alloc, exact, small.len, RepetitionDetector.min_repeat_bytes));
    try std.testing.expect(slice_det.last_pos != null);
    slice_det.deinit(alloc);
    try std.testing.expect(slice_det.last_pos == null);

    // RepetitionChannel leaves last_pos null below 16_384 B.
    var lazy_ch = RepetitionChannel{};
    defer lazy_ch.deinit(alloc);
    try std.testing.expect(!(try lazy_ch.feed(alloc, small)));
    try std.testing.expect(lazy_ch.detector.last_pos == null);
}

const sse_repetition_buffer_bytes = 256;

test "streaming repetition breaker: fuzzes chunk-invariant repetition detection" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var seed: [sse_repetition_buffer_bytes]u8 = undefined;
            const len = smith.slice(&seed);
            const pattern = seed[0..len];
            if (pattern.len == 0) return;
            const alloc = std.testing.allocator;
            const repeated = (pattern[0] & 1) == 0;
            const total = RepetitionDetector.min_channel_bytes + RepetitionDetector.min_repeat_bytes + 64;
            const data = try alloc.alloc(u8, total);
            defer alloc.free(data);
            if (repeated) {
                for (data, 0..) |*b, i| b.* = pattern[i % pattern.len];
            } else {
                fillUniqueAscii(data, @as(usize, pattern[0]) * 17 + pattern.len);
                const copy_len = @min(pattern.len, 256);
                @memcpy(data[RepetitionDetector.min_channel_bytes..][0..copy_len], pattern[0..copy_len]);
            }
            var whole = RepetitionChannel{};
            defer whole.deinit(alloc);
            const expected = try whole.feed(alloc, data);
            var chunked = RepetitionChannel{};
            defer chunked.deinit(alloc);
            var sliced = RepetitionDetector{};
            defer sliced.deinit(alloc);
            const step_size: usize = 1 + (pattern[pattern.len - 1] % 64);
            var got_ch = false;
            var got_sl = false;
            var off: usize = 0;
            while (off < data.len) : (off += step_size) {
                const end = @min(off + step_size, data.len);
                if (!got_ch and try chunked.feed(alloc, data[off..end])) got_ch = true;
                if (!got_sl and try sliced.feedSliceWithLimit(alloc, data[0..end], off, RepetitionDetector.min_repeat_bytes)) got_sl = true;
                if (got_ch and got_sl) break;
            }
            try std.testing.expectEqual(expected, got_ch);
            try std.testing.expectEqual(expected, got_sl);
            if (repeated) try std.testing.expect(expected);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "", "a", "ab", "0123456789abcdef0123456789abcdef" }) ++ @import("fuzz_corpus").sse_repetition.*) });
}

test "every saved input of the sse_repetition fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").sse_repetition, sse_repetition_buffer_bytes);
}

test "streaming repetition breaker: extended 64 KiB limit allows 20 KiB zeros and cutFingerprint is chunk-independent" {
    const alloc = std.testing.allocator;
    const zeros_20k = try alloc.alloc(u8, 20 * 1024);
    defer alloc.free(zeros_20k);
    @memset(zeros_20k, '0');

    var strict: RepetitionDetector = .{};
    defer strict.deinit(alloc);
    try std.testing.expect(try strict.feedSliceWithLimit(alloc, zeros_20k, 0, RepetitionDetector.min_repeat_bytes));
    try std.testing.expectEqual(@as(u64, RepetitionDetector.min_channel_bytes), strict.total_bytes);

    var relaxed: RepetitionDetector = .{};
    defer relaxed.deinit(alloc);
    try std.testing.expect(!try relaxed.feedSliceWithLimit(alloc, zeros_20k, 0, RepetitionDetector.extended_repeat_bytes));

    const zeros_80k = try alloc.alloc(u8, 80 * 1024);
    defer alloc.free(zeros_80k);
    @memset(zeros_80k, '0');
    var relaxed_long: RepetitionDetector = .{};
    defer relaxed_long.deinit(alloc);
    try std.testing.expect(try relaxed_long.feedSliceWithLimit(alloc, zeros_80k, 0, RepetitionDetector.extended_repeat_bytes));
    try std.testing.expectEqual(@as(u64, RepetitionDetector.extended_repeat_bytes), relaxed_long.total_bytes);

    // Fingerprint matches across different chunking and between channel and slice detectors.
    var ch_a: RepetitionChannel = .{};
    defer ch_a.deinit(alloc);
    var ch_b: RepetitionChannel = .{};
    defer ch_b.deinit(alloc);
    var off: usize = 0;
    while (off < zeros_20k.len) : (off += 512) {
        if (try ch_a.feed(alloc, zeros_20k[off..@min(off + 512, zeros_20k.len)])) break;
    }
    off = 0;
    while (off < zeros_20k.len) : (off += 137) {
        if (try ch_b.feed(alloc, zeros_20k[off..@min(off + 137, zeros_20k.len)])) break;
    }
    const fp_a = ch_a.cutFingerprint('t');
    const fp_b = ch_b.cutFingerprint('t');
    const fp_slice = strict.cutFingerprint('t', "", zeros_20k, false);
    const fp_tool = strict.cutFingerprint('i', "write_file", zeros_20k, false);
    try std.testing.expectEqualSlices(u8, &fp_a, &fp_b);
    try std.testing.expectEqualSlices(u8, &fp_a, &fp_slice);
    try std.testing.expect(!std.mem.eql(u8, &fp_a, &fp_tool));
}
