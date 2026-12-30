//! Pointer-free compile-time packing for cold static string lists and pairs.
//!
//! Each string is stored with a one-byte length prefix inside a single flat
//! `[N]u8` array in read-only data (`.rodata` / `__TEXT.__const`), eliminating
//! pointer-bearing `[]const u8` slice tables and dynamic relocations from
//! `__DATA_CONST.__const`.

const std = @import("std");

fn packedLen(comptime words: anytype) usize {
    @setEvalBranchQuota(100_000);
    comptime var total: usize = 0;
    inline for (words) |word| {
        if (word.len > std.math.maxInt(u8)) @compileError("packed word exceeds 255 bytes");
        total += 1 + word.len;
    }
    return total;
}

pub fn pack(comptime words: anytype) [packedLen(words)]u8 {
    @setEvalBranchQuota(200_000);
    var buf: [packedLen(words)]u8 = undefined;
    comptime var offset: usize = 0;
    inline for (words) |word| {
        buf[offset] = word.len;
        offset += 1;
        @memcpy(buf[offset..][0..word.len], word);
        offset += word.len;
    }
    return buf;
}

fn packedPairsLen(comptime pairs: anytype) usize {
    @setEvalBranchQuota(100_000);
    comptime var total: usize = 0;
    inline for (pairs) |pair| {
        const a: []const u8 = pair[0];
        const b: []const u8 = pair[1];
        if (a.len > std.math.maxInt(u8) or b.len > std.math.maxInt(u8)) {
            @compileError("packed pair entry exceeds 255 bytes");
        }
        total += 2 + a.len + b.len;
    }
    return total;
}

pub fn packPairs(comptime pairs: anytype) [packedPairsLen(pairs)]u8 {
    @setEvalBranchQuota(200_000);
    var buf: [packedPairsLen(pairs)]u8 = undefined;
    comptime var offset: usize = 0;
    inline for (pairs) |pair| {
        const a: []const u8 = pair[0];
        const b: []const u8 = pair[1];
        buf[offset] = a.len;
        offset += 1;
        @memcpy(buf[offset..][0..a.len], a);
        offset += a.len;
        buf[offset] = b.len;
        offset += 1;
        @memcpy(buf[offset..][0..b.len], b);
        offset += b.len;
    }
    return buf;
}

pub const Iter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *Iter) ?[]const u8 {
        if (self.offset >= self.bytes.len) return null;
        const len = self.bytes[self.offset];
        self.offset += 1;
        const word = self.bytes[self.offset..][0..len];
        self.offset += len;
        return word;
    }

    pub fn count(self: Iter) usize {
        var iter = self;
        var n: usize = 0;
        while (iter.next() != null) n += 1;
        return n;
    }

    pub fn at(self: Iter, index: usize) ?[]const u8 {
        var iter = self;
        var i: usize = 0;
        while (iter.next()) |word| : (i += 1) {
            if (i == index) return word;
        }
        return null;
    }
};

const Pair = struct {
    first: []const u8,
    second: []const u8,
};

const PairIter = struct {
    bytes: []const u8,
    offset: usize = 0,

    pub fn next(self: *PairIter) ?Pair {
        if (self.offset >= self.bytes.len) return null;
        const a_len = self.bytes[self.offset];
        self.offset += 1;
        const first = self.bytes[self.offset..][0..a_len];
        self.offset += a_len;
        const b_len = self.bytes[self.offset];
        self.offset += 1;
        const second = self.bytes[self.offset..][0..b_len];
        self.offset += b_len;
        return .{ .first = first, .second = second };
    }
};

pub fn contains(packed_bytes: []const u8, target: []const u8) bool {
    var iter: Iter = .{ .bytes = packed_bytes };
    while (iter.next()) |word| {
        if (std.mem.eql(u8, target, word)) return true;
    }
    return false;
}

pub fn containsIgnoreCase(packed_bytes: []const u8, target: []const u8) bool {
    var iter: Iter = .{ .bytes = packed_bytes };
    while (iter.next()) |word| {
        if (std.ascii.eqlIgnoreCase(target, word)) return true;
    }
    return false;
}

pub fn startsWithAnyIgnoreCase(packed_bytes: []const u8, target: []const u8) bool {
    var iter: Iter = .{ .bytes = packed_bytes };
    while (iter.next()) |prefix| {
        if (std.ascii.startsWithIgnoreCase(target, prefix)) return true;
    }
    return false;
}

pub fn endsWithAnyIgnoreCase(packed_bytes: []const u8, target: []const u8) bool {
    var iter: Iter = .{ .bytes = packed_bytes };
    while (iter.next()) |suffix| {
        if (std.ascii.endsWithIgnoreCase(target, suffix)) return true;
    }
    return false;
}

pub fn lookup(packed_pairs: []const u8, key: []const u8) ?[]const u8 {
    var iter: PairIter = .{ .bytes = packed_pairs };
    while (iter.next()) |pair| {
        if (std.mem.eql(u8, key, pair.first)) return pair.second;
    }
    return null;
}

pub fn hasPairIgnoreCase(packed_pairs: []const u8, first: []const u8, second: []const u8) bool {
    var iter: PairIter = .{ .bytes = packed_pairs };
    while (iter.next()) |pair| {
        if (std.ascii.eqlIgnoreCase(first, pair.first) and
            std.ascii.eqlIgnoreCase(second, pair.second)) return true;
    }
    return false;
}

pub fn typeContainsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |opt| typeContainsPointer(opt.child),
        .@"struct" => |info| inline for (info.field_types) |field_type| {
            if (typeContainsPointer(field_type)) break true;
        } else false,
        .array => |arr| typeContainsPointer(arr.child),
        else => false,
    };
}

test "pack and packPairs round-trip every entry without pointers" {
    const words_src = [_][]const u8{ "alpha", "", "beta-2" };
    const words = pack(words_src);
    try std.testing.expectEqual(u8, @typeInfo(@TypeOf(words)).array.child);

    var iter: Iter = .{ .bytes = &words };
    for (words_src, 0..) |expected, i| {
        try std.testing.expectEqualStrings(expected, iter.next().?);
        try std.testing.expectEqualStrings(expected, (Iter{ .bytes = &words }).at(i).?);
    }
    try std.testing.expect(iter.next() == null);
    try std.testing.expectEqual(@as(usize, 3), (Iter{ .bytes = &words }).count());
    try std.testing.expect(contains(&words, "beta-2"));
    try std.testing.expect(!contains(&words, "BETA-2"));
    try std.testing.expect(containsIgnoreCase(&words, "BETA-2"));
    try std.testing.expect(startsWithAnyIgnoreCase(&words, "ALPHA-extra"));
    try std.testing.expect(endsWithAnyIgnoreCase(&words, "file-BETA-2"));

    const pairs_src = [_][2][]const u8{ .{ "amp", "&" }, .{ "api", "key" } };
    const pairs = packPairs(pairs_src);
    try std.testing.expectEqual(u8, @typeInfo(@TypeOf(pairs)).array.child);
    try std.testing.expectEqualStrings("&", lookup(&pairs, "amp").?);
    try std.testing.expect(lookup(&pairs, "missing") == null);
    try std.testing.expect(hasPairIgnoreCase(&pairs, "API", "Key"));
    try std.testing.expect(!hasPairIgnoreCase(&pairs, "api", "token"));
}
