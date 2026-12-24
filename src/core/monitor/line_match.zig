//! Streaming `until` line matcher for chunked raw monitor output.

const std = @import("std");
const regex = @import("../regex/regex.zig");
const event = @import("event.zig");

const Allocator = std.mem.Allocator;

pub const max_preview_bytes: usize = event.max_bytes;
const preview_capacity: usize = max_preview_bytes + 1;

/// Captures the first matching line across arbitrary chunk splits with bounded
/// memory. Owned by the arena passed to `init`; `matched` points to stable
/// bytes inside this matcher once set.
pub const Matcher = struct {
    matched: ?[]const u8 = null,
    stream: regex.Stream,
    preview: [preview_capacity]u8 = undefined,
    preview_len: usize = 0,
    pending_cr: usize = 0,
    line_started: bool = false,

    pub fn init(alloc: Allocator, pattern: []const u8) regex.CompileError!*Matcher {
        var re = try regex.compile(alloc, pattern);
        errdefer re.deinit(alloc);
        const self = try alloc.create(Matcher);
        self.* = .{ .stream = .{ .re = re } };
        self.stream.reset();
        return self;
    }

    pub fn feed(self: *Matcher, bytes: []const u8) void {
        if (self.matched != null or bytes.len == 0) return;

        var i: usize = 0;
        while (i < bytes.len) {
            if (self.stream.isDead() or (self.stream.isMatched() and self.preview_len == preview_capacity)) {
                const nl = std.mem.findScalarPos(u8, bytes, i, '\n') orelse {
                    self.line_started = true;
                    return;
                };
                if (self.stream.isMatched()) {
                    self.captureMatch();
                    return;
                }
                self.resetLine();
                i = nl + 1;
                continue;
            }

            const byte = bytes[i];
            i += 1;
            if (byte == '\n') {
                if (self.stream.finish()) {
                    self.captureMatch();
                    return;
                }
                self.resetLine();
                continue;
            }

            self.line_started = true;
            if (byte == '\r') {
                self.pending_cr += 1;
                continue;
            }
            if (self.pending_cr > 0) self.flushPendingCr();
            if (self.preview_len < preview_capacity) {
                self.preview[self.preview_len] = byte;
                self.preview_len += 1;
            }
            self.stream.feedByte(byte);
        }
    }

    pub fn finish(self: *Matcher) void {
        if (self.matched != null or !self.line_started) return;
        if (self.stream.finish()) self.captureMatch();
        self.resetLine();
    }

    fn flushPendingCr(self: *Matcher) void {
        const count = self.pending_cr;
        self.pending_cr = 0;
        const room = preview_capacity - self.preview_len;
        if (room > 0) {
            const copy_len = @min(count, room);
            @memset(self.preview[self.preview_len .. self.preview_len + copy_len], '\r');
            self.preview_len += copy_len;
        }
        var remaining = count;
        while (remaining > 0 and !self.stream.isMatched() and !self.stream.isDead()) : (remaining -= 1) {
            self.stream.feedByte('\r');
        }
    }

    fn captureMatch(self: *Matcher) void {
        self.matched = self.preview[0..previewEnd(self.preview[0..self.preview_len])];
    }

    fn resetLine(self: *Matcher) void {
        self.stream.reset();
        self.preview_len = 0;
        self.pending_cr = 0;
        self.line_started = false;
    }
};

fn previewEnd(buf: []const u8) usize {
    if (buf.len <= max_preview_bytes) return buf.len;
    var end: usize = max_preview_bytes;
    if ((buf[end] & 0xC0) != 0x80) return end;
    var back: usize = 0;
    while (end > 0 and back < 3) {
        end -= 1;
        back += 1;
        if ((buf[end] & 0xC0) != 0x80) {
            const seq_len = std.unicode.utf8ByteSequenceLength(buf[end]) catch return max_preview_bytes;
            return if (end + seq_len > max_preview_bytes) end else max_preview_bytes;
        }
    }
    return max_preview_bytes;
}

fn referenceFirstLine(re: *const regex.Regex, raw: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < raw.len) {
        const end = std.mem.findScalarPos(u8, raw, start, '\n') orelse raw.len;
        const line = std.mem.trimEnd(u8, raw[start..end], "\r");
        if (re.matches(line)) return line;
        start = end + 1;
    }
    return null;
}

test "line_match captures first line across chunks, trims CR, and handles EOF" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    const m = try Matcher.init(arena.allocator(), "READY\\s+\\d+$");
    m.feed("boot\nwait ");
    m.feed("REA");
    m.feed("DY 8080\r");
    try std.testing.expect(m.matched == null);
    m.feed("\r\nREADY 9999\n");
    const first = m.matched orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("wait READY 8080", first);
    m.feed("READY 1111\n");
    m.finish();
    try std.testing.expectEqual(first.ptr, m.matched.?.ptr);

    const eof_m = try Matcher.init(arena.allocator(), "^DONE$");
    eof_m.feed("DO");
    eof_m.feed("NE\r\r");
    eof_m.finish();
    eof_m.finish();
    try std.testing.expectEqualStrings("DONE", eof_m.matched.?);

    const empty_m = try Matcher.init(arena.allocator(), "^$");
    empty_m.feed("nope\n");
    empty_m.finish();
    try std.testing.expect(empty_m.matched == null);
}

test "line_match bounds memory on 10MB lines and 1M tiny lines" {
    const alloc = std.testing.allocator;

    // 10MB single line with UTF-8 split at max_preview_bytes and match at end.
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const m = try Matcher.init(arena.allocator(), "END_HIT$");
        const cap = arena.queryCapacity();
        m.feed("x");
        var utf8_buf: [2048]u8 = undefined;
        var pos: usize = 0;
        while (pos < utf8_buf.len) : (pos += 2) {
            utf8_buf[pos] = 0xC3;
            utf8_buf[pos + 1] = 0xA9;
        }
        m.feed(&utf8_buf);
        const fill: [64 * 1024]u8 = @splat('a');
        for (0..160) |_| m.feed(&fill);
        m.feed("END_HIT\r\n");
        const got = m.matched orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(cap, arena.queryCapacity());
        try std.testing.expectEqual(max_preview_bytes - 1, got.len);
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    }

    // 10MB CR run + 1M tiny lines with zero heap growth.
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const m = try Matcher.init(arena.allocator(), "^HIT$");
        const cap = arena.queryCapacity();
        const crs: [64 * 1024]u8 = @splat('\r');
        for (0..160) |_| m.feed(&crs);
        m.feed("x\n");
        var batch: [3 * 1024]u8 = undefined;
        var off: usize = 0;
        while (off < batch.len) : (off += 3) {
            batch[off] = 'n';
            batch[off + 1] = 'o';
            batch[off + 2] = '\n';
        }
        for (0..977) |_| m.feed(&batch);
        m.feed("HIT\r\n");
        try std.testing.expectEqual(cap, arena.queryCapacity());
        try std.testing.expectEqualStrings("HIT", m.matched orelse return error.TestUnexpectedResult);
    }
}

test "line_match agrees with Regex.matches across random chunk splits" {
    const alloc = std.testing.allocator;
    const patterns = [_][]const u8{
        "",         "abc", "^abc",      "abc$",  "^abc$", "^$",      "$^",      "$",
        "a$b",      "a^b", "^(a|b)+c$", "a\\sb", "a$$",   "^(a$)+$", "^($+)*$", "\r|x",
        "café$",
        "[^a-z]+$",
    };
    const alphabet = [_]u8{ 'a', 'b', 'c', 'x', '9', ' ', '\r', '\n', 0xC3, 0xA9 };
    var prng = std.Random.DefaultPrng.init(0x5EED_CAFE_1234_5678);
    const rand = prng.random();

    for (patterns) |pattern| {
        var re = try regex.compile(alloc, pattern);
        defer re.deinit(alloc);
        for (0..40) |_| {
            var buf: [96]u8 = undefined;
            const len = rand.uintAtMost(usize, buf.len);
            for (buf[0..len]) |*slot| slot.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
            const raw = buf[0..len];
            const expected = referenceFirstLine(&re, raw);

            for (0..4) |mode| {
                var arena = std.heap.ArenaAllocator.init(alloc);
                defer arena.deinit();
                const m = try Matcher.init(arena.allocator(), pattern);
                var pos: usize = 0;
                while (pos < raw.len) {
                    const step = if (mode == 0) 1 else 1 + rand.uintLessThan(usize, @min(raw.len - pos, 11));
                    m.feed(raw[pos .. pos + step]);
                    pos += step;
                }
                m.finish();
                if (expected) |want| {
                    try std.testing.expectEqualStrings(want, m.matched orelse return error.TestUnexpectedResult);
                } else {
                    try std.testing.expect(m.matched == null);
                }
            }
        }
    }
}
