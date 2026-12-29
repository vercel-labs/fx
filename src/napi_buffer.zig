const std = @import("std");

/// Converts a Node-API `(data, len)` pair into a byte slice that borrows `data`
/// (owned by the caller or Node-API; nothing to free). Returns `&.{}` without
/// dereferencing `data` when `len == 0`, or an error when `null` with `len > 0`.
pub fn slice(data: ?*anyopaque, len: usize) error{BufferDataUnavailable}![]u8 {
    if (len == 0) return &.{};
    const ptr: [*]u8 = @ptrCast(data orelse return error.BufferDataUnavailable);
    return ptr[0..len];
}

test "slice handles empty, valid, and null-with-length buffers" {
    var buf = [_]u8{ 1, 2, 3, 4, 5, 6 };
    try std.testing.expectEqual(@as(usize, 0), (try slice(null, 0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try slice(@ptrCast(&buf), 0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try slice(@ptrCast(buf[buf.len..].ptr), 0)).len);
    try std.testing.expectError(error.BufferDataUnavailable, slice(null, 1));
    try std.testing.expectError(error.BufferDataUnavailable, slice(null, std.math.maxInt(usize)));
    const full = try slice(@ptrCast(&buf), buf.len);
    try std.testing.expectEqual(@as([*]u8, &buf), full.ptr);
    try std.testing.expectEqualSlices(u8, &buf, full);
    const sub = try slice(@ptrCast(buf[2..].ptr), 3);
    try std.testing.expectEqual(@as([*]u8, buf[2..].ptr), sub.ptr);
    try std.testing.expectEqualSlices(u8, buf[2..5], sub);
    sub[1] = 99;
    const ro: []const u8 = sub;
    try std.testing.expectEqual(@as(u8, 99), buf[3]);
    try std.testing.expectEqualSlices(u8, &.{ 3, 99, 5 }, ro);
}

test "slice fuzz across fixed seeds" {
    const seeds = [_]u64{ 0x9e3779b97f4a7c15, 0xbf58476d1ce4e5b9, 0x94d049bb133111eb, 0x2545f4914f6cdd1d };
    var backing: [64]u8 = undefined;
    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        for (0..256) |_| {
            const is_null = rng.boolean();
            const backing_len = rng.uintAtMost(usize, backing.len);
            rng.bytes(backing[0..backing_len]);
            const offset = rng.uintAtMost(usize, backing_len);
            const len: usize = if (is_null) switch (rng.int(u2)) {
                0 => 0,
                1 => 1,
                2 => rng.int(usize),
                3 => std.math.maxInt(usize),
            } else rng.uintAtMost(usize, backing_len - offset);
            const raw: ?*anyopaque = if (is_null) null else @ptrCast(backing[offset..].ptr);
            if (len == 0) {
                try std.testing.expectEqual(@as(usize, 0), (try slice(raw, len)).len);
            } else if (is_null) {
                try std.testing.expectError(error.BufferDataUnavailable, slice(raw, len));
            } else {
                const out = try slice(raw, len);
                try std.testing.expectEqual(@as([*]u8, backing[offset..].ptr), out.ptr);
                try std.testing.expectEqual(len, out.len);
                try std.testing.expectEqualSlices(u8, backing[offset .. offset + len], out);
            }
        }
    }
}
