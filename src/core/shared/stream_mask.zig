//! Masks one exact secret in a stream of output chunks, such as a command's
//! `fx mcp call` token (`FX_MCP_CALL_TOKEN`) in what the command prints. A
//! secret split across chunks is masked too: the bytes at the end of a chunk
//! that could start the secret wait for the next chunk. The replacement has
//! the secret's length, so every byte count and offset stays the same.
//!
//! Pure: no I/O, no clock, no allocation. The caller decides when the stream
//! is idle and when it ends, and gives the output room for the bytes it
//! emits (`out_room`).
//!
//! What it shows: output without the secret leaves byte for byte as it came,
//! in the same order; each whole secret leaves as `replacement` bytes. A
//! partial match that the stream breaks off leaves as it came. At an idle
//! point, `releaseIdle` lets out a partial match shorter than `hold_floor`,
//! so a prompt that ends in a few hex digits shows; the match goes on, so the
//! rest of a secret that arrives later is still masked. A partial match of
//! `hold_floor` bytes or more waits until the stream breaks it, completes it,
//! or ends.

const std = @import("std");

/// The longest secret a mask takes: the bridge token is 64 hex digits.
pub const max_secret_bytes = 64;

/// The shortest partial match `releaseIdle` keeps waiting. Output that ends
/// in this many bytes of the secret's start and then stops is, by chance,
/// one in 16^16 for a hex secret.
pub const hold_floor = 16;

/// The bytes a caller's output buffer needs beyond the chunk it feeds.
pub const out_room = max_secret_bytes;

const label = "[redacted fx mcp call token]";

/// The text that stands for a whole secret of `len` bytes: the label, then
/// `*` to the secret's length; only `*` for a secret shorter than the label.
pub fn replacementByte(len: usize, index: usize) u8 {
    if (len >= label.len and index < label.len) return label[index];
    return '*';
}

pub const Mask = struct {
    secret: [max_secret_bytes]u8 = undefined,
    len: u8,
    /// `border[i]` is the length of the longest proper border of
    /// `secret[0..i+1]`, as Knuth, Morris, and Pratt define it.
    border: [max_secret_bytes]u8 = undefined,
    /// How many of the last bytes seen equal the secret's first bytes.
    matched: u8 = 0,
    /// How many of those `matched` bytes have not left yet. They are always
    /// `secret[matched - held .. matched]`, so the mask keeps no copy.
    held: u8 = 0,

    /// A mask for `secret`, 1 to `max_secret_bytes` bytes; null otherwise.
    pub fn init(secret: []const u8) ?Mask {
        if (secret.len == 0 or secret.len > max_secret_bytes) return null;
        var mask: Mask = .{ .len = @intCast(secret.len) };
        @memcpy(mask.secret[0..secret.len], secret);
        mask.border[0] = 0;
        var k: u8 = 0;
        for (1..secret.len) |i| {
            while (k > 0 and secret[i] != secret[k]) k = mask.border[k - 1];
            if (secret[i] == secret[k]) k += 1;
            mask.border[i] = k;
        }
        return mask;
    }

    /// Masks `chunk` and returns the bytes that may leave now, written into
    /// `out`, which must hold `chunk.len + out_room` bytes.
    pub fn feed(self: *Mask, chunk: []const u8, out: []u8) []const u8 {
        std.debug.assert(out.len >= chunk.len + out_room);
        const secret = self.secret[0..self.len];
        var written: usize = 0;
        var index: usize = 0;
        while (index < chunk.len) {
            // With no match under way, copy up to the next byte that could
            // start the secret.
            if (self.matched == 0) {
                const next = std.mem.findScalarPos(u8, chunk, index, secret[0]) orelse chunk.len;
                @memcpy(out[written..][0 .. next - index], chunk[index..next]);
                written += next - index;
                index = next;
                if (index == chunk.len) break;
            }
            const byte = chunk[index];
            index += 1;
            while (self.matched > 0 and secret[self.matched] != byte) {
                const shorter = self.border[self.matched - 1];
                // The oldest held bytes fall out of the match and leave as they came.
                if (self.held > shorter) {
                    const start = self.matched - self.held;
                    const leaving = self.held - shorter;
                    @memcpy(out[written..][0..leaving], secret[start..][0..leaving]);
                    written += leaving;
                    self.held = shorter;
                }
                self.matched = shorter;
            }
            if (secret[self.matched] == byte) {
                self.matched += 1;
                self.held += 1;
                if (self.matched == self.len) {
                    // The held bytes are the secret's last ones; they leave masked.
                    for (self.len - self.held..self.len) |at| {
                        out[written] = replacementByte(self.len, at);
                        written += 1;
                    }
                    self.matched = 0;
                    self.held = 0;
                }
            } else {
                out[written] = byte;
                written += 1;
            }
        }
        return out[0..written];
    }

    /// At an idle point: lets out a held partial match shorter than
    /// `hold_floor`, and keeps matching, so the rest of a secret is masked.
    /// `out` must hold `out_room` bytes.
    pub fn releaseIdle(self: *Mask, out: []u8) []const u8 {
        if (self.held == 0 or self.matched >= hold_floor) return out[0..0];
        return self.releaseHeld(out);
    }

    /// At the end of the stream: lets out every held byte and starts over.
    /// `out` must hold `out_room` bytes.
    pub fn finish(self: *Mask, out: []u8) []const u8 {
        const released = self.releaseHeld(out);
        self.matched = 0;
        return released;
    }

    /// Whether bytes wait for the next chunk.
    pub fn holding(self: *const Mask) bool {
        return self.held > 0;
    }

    fn releaseHeld(self: *Mask, out: []u8) []const u8 {
        std.debug.assert(out.len >= out_room);
        const held = self.held;
        @memcpy(out[0..held], self.secret[self.matched - held .. self.matched]);
        self.held = 0;
        return out[0..held];
    }
};

const testing = std.testing;
const token = "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0";

fn maskedWhole(secret: []const u8) [max_secret_bytes]u8 {
    var out: [max_secret_bytes]u8 = undefined;
    for (0..secret.len) |at| out[at] = replacementByte(secret.len, at);
    return out;
}

/// Feeds `chunks` in order, then ends the stream; returns what left.
fn run(alloc: std.mem.Allocator, secret: []const u8, chunks: []const []const u8) ![]u8 {
    var mask = Mask.init(secret).?;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);
    for (chunks) |chunk| {
        const out = try alloc.alloc(u8, chunk.len + out_room);
        defer alloc.free(out);
        try result.appendSlice(alloc, mask.feed(chunk, out));
    }
    var tail: [out_room]u8 = undefined;
    try result.appendSlice(alloc, mask.finish(&tail));
    return result.toOwnedSlice(alloc);
}

test "a whole secret in one chunk leaves as the replacement, with its length" {
    const got = try run(testing.allocator, token, &.{"before " ++ token ++ " after\n"});
    defer testing.allocator.free(got);
    const want = "before " ++ maskedWhole(token) ++ " after\n";
    try testing.expectEqualStrings(want, got);
    try testing.expectEqual(("before " ++ token ++ " after\n").len, got.len);
    try testing.expect(std.mem.startsWith(u8, got[7..], "[redacted fx mcp call token]***"));
}

test "a secret split at every place and across many chunks is masked" {
    const text = "x" ++ token ++ "y";
    const want = "x" ++ maskedWhole(token) ++ "y";
    for (1..text.len) |cut| {
        const got = try run(testing.allocator, token, &.{ text[0..cut], text[cut..] });
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
    var bytes: [text.len][]const u8 = undefined;
    for (0..text.len) |at| bytes[at] = text[at .. at + 1];
    const one_by_one = try run(testing.allocator, token, &bytes);
    defer testing.allocator.free(one_by_one);
    try testing.expectEqualStrings(want, one_by_one);
}

test "output without the secret leaves byte for byte, however it is cut" {
    var prng: std.Random.DefaultPrng = .init(0x1391);
    const random = prng.random();
    // Hex text that shares long starts with the secret, so matches begin and break.
    var text: [4096]u8 = undefined;
    for (&text) |*byte| byte.* = "0123456789abcdef"[random.uintLessThan(u8, 16)];
    @memcpy(text[100..140], token[0..40]);
    @memcpy(text[500..563], token[0..63]);
    @memcpy(text[1000 .. 1000 + 63], token[1..64]);
    try testing.expect(std.mem.find(u8, &text, token) == null);
    for (0..200) |_| {
        var chunks: std.ArrayList([]const u8) = .empty;
        defer chunks.deinit(testing.allocator);
        var at: usize = 0;
        while (at < text.len) {
            const size = @min(text.len - at, 1 + random.uintLessThan(usize, 97));
            try chunks.append(testing.allocator, text[at .. at + size]);
            at += size;
        }
        const got = try run(testing.allocator, token, chunks.items);
        defer testing.allocator.free(got);
        try testing.expectEqualSlices(u8, &text, got);
    }
}

test "a secret after a broken start, two secrets, and a secret that overlaps itself" {
    const broken = try run(testing.allocator, token, &.{ token[0..30], "Z", token, "\n" });
    defer testing.allocator.free(broken);
    try testing.expectEqualStrings(token[0..30] ++ "Z" ++ maskedWhole(token) ++ "\n", broken);

    const twice = try run(testing.allocator, token, &.{ token ++ token[0..10], token[10..] ++ "." });
    defer testing.allocator.free(twice);
    try testing.expectEqualStrings(maskedWhole(token) ++ maskedWhole(token) ++ ".", twice);

    // "aab" inside "aaab": the match restarts on its own border.
    const short = "aab";
    const overlap = try run(testing.allocator, short, &.{ "a", "a", "a", "b", "aa" });
    defer testing.allocator.free(overlap);
    try testing.expectEqualStrings("a***aa", overlap);
}

test "at an idle point a short partial match leaves, a long one waits, and the rest of the secret is still masked" {
    var mask = Mask.init(token).?;
    var out: [128]u8 = undefined;
    var idle: [out_room]u8 = undefined;

    // A prompt that ends in the secret's first bytes shows when output stops.
    try testing.expectEqualStrings("prompt ", mask.feed("prompt " ++ token[0..3], &out));
    try testing.expectEqualStrings(token[0..3], mask.releaseIdle(&idle));
    // The secret goes on later: what had not left yet leaves masked.
    const rest = mask.feed(token[3..] ++ "\n", &out);
    try testing.expectEqualSlices(u8, maskedWhole(token)[3..64] ++ "\n", rest);

    // A long partial match waits through an idle point.
    try testing.expectEqualStrings("", mask.feed(token[0..hold_floor], &out));
    try testing.expectEqualStrings("", mask.releaseIdle(&idle));
    try testing.expect(mask.holding());
    try testing.expectEqualSlices(u8, maskedWhole(token)[0..64], mask.feed(token[hold_floor..], &out));

    // The end lets out what waits, as it came.
    try testing.expectEqualStrings("", mask.feed(token[0..20], &out));
    try testing.expectEqualStrings(token[0..20], mask.finish(&idle));
    try testing.expect(!mask.holding());
}

test "a mask takes a secret of 1 to 64 bytes only" {
    try testing.expect(Mask.init("") == null);
    try testing.expect(Mask.init(token ++ "0") == null);
    try testing.expect(Mask.init(token) != null);
    try testing.expect(Mask.init("k") != null);
}
