//! Inline seeds for fuzz tests, in the form the tests read them.
//!
//! A fuzz test reads its input through `std.testing.Smith`, which reads a
//! `smith.slice` as a little-endian u32 length and then that many bytes. A
//! seed written as a plain string loses its first four bytes to the length,
//! so `"one"` replays as an empty slice. `build.zig` makes this file the
//! `fuzz_seed` module for fx's tests. The session manager imports nothing
//! from fx, so its targets keep their seeds in `tests/fuzz/corpus/`.
const std = @import("std");

/// Encodes each of `seeds`, a tuple of byte strings, as the input that makes
/// a fuzz test's first `smith.slice` return it.
pub fn slices(comptime seeds: anytype) [seeds.len][]const u8 {
    return comptime encoded: {
        var inputs: [seeds.len][]const u8 = undefined;
        for (&inputs, 0..) |*input, i| input.* = slice(seeds[i]);
        break :encoded inputs;
    };
}

/// Each of `bodies`, a tuple of byte strings, as the input of a fuzz test whose
/// first read is a `smith.slice`, once followed by each list in `tails`: the
/// reads the test makes after the slice. An empty tail replays those reads as
/// their least values, as a seed from `slices` does.
pub fn slicesThen(comptime bodies: anytype, comptime tails: []const []const Read) [bodies.len * tails.len][]const u8 {
    return comptime seeds: {
        @setEvalBranchQuota(100_000);
        var out: [bodies.len * tails.len][]const u8 = undefined;
        for (0..bodies.len) |b| {
            for (tails, 0..) |tail, t| out[b * tails.len + t] = encode(&([_]Read{.{ .bytes = bodies[b] }} ++ tail[0..tail.len].*));
        }
        break :seeds out;
    };
}

/// One read of a fuzz test's `std.testing.Smith`, as a seed holds it.
pub const Read = union(enum) {
    /// A `valueRangeAtMost`, `valueRangeLessThan`, `index` or `boolWeighted` read of an unsigned value:
    /// 8 little-endian bytes. A value outside the read's range replays as the range's least value.
    /// `value` and `ranged` write the other value reads.
    int: u64,
    /// A `slice` or `sliceWeightedBytes` read: a 4-byte little-endian length, then the bytes.
    bytes: []const u8,
    /// An `eos` read: one byte, not zero at the end. An input with no bytes left is at its end too.
    eos: bool,
};

/// The read of `smith.value(T)` that replays as `v`: a bool as 0 or 1, and an integer as its bits,
/// two's complement for a signed one.
pub fn value(comptime T: type, comptime v: T) Read {
    return .{ .int = switch (@typeInfo(T)) {
        .bool => @intFromBool(v),
        .int => |int| if (int.bits == 0)
            @compileError("a value of no bits is not a read")
        else if (int.bits > 64)
            @compileError("a value of more than 64 bits is more than one read")
        else
            @as(@Int(.unsigned, int.bits), @bitCast(v)),
        else => @compileError("not a value read: " ++ @typeName(T)),
    } };
}

/// The read of `smith.valueRangeAtMost(T, ...)` or `smith.valueRangeLessThan(T, ...)` that replays as `v`,
/// which must be in that range. Smith keeps a signed value with `minInt(T)` taken away, so it is not
/// its two's complement bits.
pub fn ranged(comptime T: type, comptime v: T) Read {
    const int = @typeInfo(T).int;
    return .{ .int = switch (int.signedness) {
        .unsigned => v,
        .signed => @as(@Int(.unsigned, int.bits), @bitCast(v -% std.math.minInt(T))),
    } };
}

/// Encodes `reads` as the input that makes a fuzz test's reads return them, in this order.
pub fn encode(comptime reads: []const Read) []const u8 {
    return comptime encoded: {
        @setEvalBranchQuota(100_000);
        var bytes: []const u8 = "";
        for (reads) |read| switch (read) {
            .int => |int| {
                var word: [8]u8 = undefined;
                std.mem.writeInt(u64, &word, int, .little);
                bytes = bytes ++ word;
            },
            .bytes => |text| bytes = bytes ++ slice(text),
            .eos => |end| bytes = bytes ++ [_]u8{@intFromBool(end)},
        };
        const done = bytes[0..bytes.len].*;
        break :encoded &done;
    };
}

/// Encodes `parts`, a tuple or slice of unsigned integers and byte strings, in the order a fuzz test reads
/// them: each integer as an `int` read and each string as a `bytes` read, as `encode` writes them.
pub fn sequence(comptime parts: anytype) []const u8 {
    return comptime encoded: {
        @setEvalBranchQuota(100_000);
        var reads: []const Read = &.{};
        for (parts) |part| reads = reads ++ [_]Read{switch (@typeInfo(@TypeOf(part))) {
            .pointer => .{ .bytes = part },
            else => .{ .int = part },
        }};
        break :encoded encode(reads);
    };
}

/// Runs `fuzz_fn` on each of `seeds` and fails when a seed has bytes left after
/// the run. A seed written read by read (`encode`) then has more reads than
/// the test makes, such as after a read was dropped or a seed got one too
/// many. A test that makes more reads than a seed holds reads past its end as
/// the least values, which no check can see from outside.
pub fn expectSeedsReadWhole(context: anytype, comptime fuzz_fn: anytype, seeds: []const []const u8) !void {
    for (seeds) |seed| {
        var smith: std.testing.Smith = .{ .in = seed };
        try fuzz_fn(context, &smith);
        const left = smith.in.?.len;
        if (left == 0) continue;
        std.debug.print("a seed has {d} bytes its fuzz test never reads: \"{f}\"\n", .{ left, preview(seed) });
        return error.TestUnexpectedResult;
    }
}

fn slice(comptime bytes: []const u8) []const u8 {
    return comptime encoded: {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, bytes.len, .little);
        const input = len ++ bytes[0..bytes.len].*;
        break :encoded &input;
    };
}

/// Fails when one of `inputs`, the saved inputs of a fuzz test whose first
/// read is a `smith.slice`, is not in that form, such as a plain file that
/// would replay without its first four bytes.
pub fn expectSavedSlices(inputs: []const []const u8) !void {
    for (inputs) |input| {
        if (startsWithLength(input)) continue;
        std.debug.print("a saved input has no length in front: \"{f}\"\n", .{preview(input)});
        return error.TestUnexpectedResult;
    }
}

/// `expectSavedSlices` for a fuzz test whose first `smith.slice` reads into a buffer of `max_len`
/// bytes. Smith reads a longer length as an empty slice, so an input whose length is past the
/// buffer fails too.
pub fn expectSavedSlicesWithin(inputs: []const []const u8, max_len: usize) !void {
    for (inputs) |input| {
        if (startsWithLength(input) and std.mem.readInt(u32, input[0..4], .little) <= max_len) continue;
        std.debug.print("a saved input has no length in front, or one past {d} bytes: \"{f}\"\n", .{ max_len, preview(input) });
        return error.TestUnexpectedResult;
    }
}

fn startsWithLength(input: []const u8) bool {
    return input.len >= 4 and std.mem.readInt(u32, input[0..4], .little) <= input.len - 4;
}

/// The most bytes of a saved input that a failure shows.
const max_preview_bytes: usize = 80;

/// The first `max_preview_bytes` of `input`, escaped as `Preview` shows it, for a failure message.
pub fn preview(input: []const u8) Preview {
    return .{ .bytes = input[0..@min(input.len, max_preview_bytes)] };
}

/// `std.testing.expectEqualStrings` for text that may hold control bytes or
/// bytes that are not UTF-8: it compares with `std.mem.eql`, and on a mismatch
/// prints both texts through `preview`, with their lengths, so no byte reaches
/// the terminal raw (RULES S8).
pub fn expectEqualEscaped(expected: []const u8, actual: []const u8) error{TestExpectedEqual}!void {
    if (std.mem.eql(u8, expected, actual)) return;
    std.debug.print("expected ({d} bytes): \"{f}\"\nfound ({d} bytes): \"{f}\"\n", .{ expected.len, preview(expected), actual.len, preview(actual) });
    return error.TestExpectedEqual;
}

/// Printable ASCII as it is, `\` and `"` after a backslash, and every other
/// byte as `\xNN`, so no byte of a saved input reaches the terminal as a
/// control code. `std.zig.fmtString` would keep a valid UTF-8 C1 control,
/// such as U+009B, raw.
const Preview = struct {
    bytes: []const u8,

    pub fn format(p: Preview, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.bytes) |byte| switch (byte) {
            '\\', '"' => try w.print("\\{c}", .{byte}),
            ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(byte),
            else => try w.print("\\x{x:0>2}", .{byte}),
        };
    }
};

test "every saved input is checked, not only the first" {
    const saved = slices(.{ "one", "split every field" });
    try expectSavedSlices(&saved);
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlices(&.{ saved[0], saved[1], "\x1b[31mred\x1b[0m" }));
}

test "a saved input is shown escaped and cut to its preview limit" {
    const alloc = std.testing.allocator;
    const shown = try alloc.print("{f}", .{preview("\x1b[31mred\x1b[0m\x00\xc2\x9b\x7f\\\"é")});
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("\\x1b[31mred\\x1b[0m\\x00\\xc2\\x9b\\x7f\\\\\\\"\\xc3\\xa9", shown);
    const hundred: [100]u8 = @splat('a');
    const long = try alloc.print("{f}", .{preview(&hundred)});
    defer alloc.free(long);
    try std.testing.expectEqual(max_preview_bytes, long.len);
}

test "an escaped comparison passes equal text and refuses other text, control bytes too" {
    try expectEqualEscaped("a\x1b]0;x\x07\xc2\x9b\xff", "a\x1b]0;x\x07\xc2\x9b\xff");
    try expectEqualEscaped("", "");
    try std.testing.expectError(error.TestExpectedEqual, expectEqualEscaped("a\xc2\x9bb", "a\xc2\x85b"));
    try std.testing.expectError(error.TestExpectedEqual, expectEqualEscaped("ab", "abc"));
}

test "a saved input needs a length in front that fits the bytes after it" {
    for (slices(.{ "", "one", "split every field" })) |input| try std.testing.expect(startsWithLength(input));
    for ([_][]const u8{ "", "one", "Thu, 01 Jan 1970", "\x05\x00\x00\x00abcd", "\x00\x00\x00\x04abcd" }) |input| {
        try std.testing.expect(!startsWithLength(input));
    }
    try std.testing.expect(startsWithLength("\x02\x00\x00\x00abcd"));
}

test "a saved input whose length is past the buffer it is read into is refused" {
    try expectSavedSlicesWithin(&slices(.{ "", "four" }), 4);
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlicesWithin(&slices(.{ "", "five!" }), 4));
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlicesWithin(&.{"plain text"}, 64));
}

test "a seed reads back through the fuzz input reader" {
    const inputs = slices(.{ "", "one", "split every field" });
    for (inputs, [_][]const u8{ "", "one", "split every field" }) |input, seed| {
        var smith: std.testing.Smith = .{ .in = input };
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings(seed, buffer[0..smith.slice(&buffer)]);
    }
}

test "a seed of every kind of read reads back through the fuzz input reader, to its last byte" {
    const seed = encode(&.{
        .{ .int = 4 },
        value(bool, true),
        value(i64, -7),
        ranged(i64, -3_600_000),
        ranged(i64, 59_000),
        ranged(u16, 300),
        .{ .bytes = "two\xff" },
        .{ .eos = false },
        .{ .int = 2 },
        .{ .eos = true },
    });
    var smith: std.testing.Smith = .{ .in = seed };
    try std.testing.expectEqual(4, smith.valueRangeAtMost(u8, 0, 6));
    try std.testing.expect(smith.value(bool));
    try std.testing.expectEqual(-7, smith.value(i64));
    try std.testing.expectEqual(-3_600_000, smith.valueRangeAtMost(i64, -3_600_000, 59_000));
    try std.testing.expectEqual(59_000, smith.valueRangeAtMost(i64, -3_600_000, 59_000));
    try std.testing.expectEqual(300, smith.valueRangeLessThan(u16, 1, 1000));
    var buffer: [8]u8 = undefined;
    try expectEqualEscaped("two\xff", buffer[0..smith.slice(&buffer)]);
    try std.testing.expect(!smith.eos());
    try std.testing.expectEqual(2, smith.index(3));
    try std.testing.expect(smith.eos());
    try std.testing.expectEqual(0, smith.in.?.len);
}

test "a body followed by each tail reads back as the body, then the tail's reads" {
    const seeds = slicesThen(.{ "one", "" }, &.{ &.{}, &.{ .{ .int = 5 }, value(bool, true) } });
    try std.testing.expectEqual(4, seeds.len);
    var buffer: [8]u8 = undefined;
    for (seeds, [_][]const u8{ "one", "one", "", "" }, [_]u8{ 0, 5, 0, 5 }) |seed, body, number| {
        var smith: std.testing.Smith = .{ .in = seed };
        try expectEqualEscaped(body, buffer[0..smith.slice(&buffer)]);
        try std.testing.expectEqual(number, smith.valueRangeAtMost(u8, 0, 9));
        try std.testing.expectEqual(number != 0, smith.value(bool));
        try std.testing.expectEqual(0, smith.in.?.len);
    }
}

test "a sequence of numbers and strings is the seed of an int read for each number and a bytes read for each string" {
    try std.testing.expectEqualSlices(u8, encode(&.{ .{ .int = 3 }, .{ .bytes = "two\xff" }, .{ .int = 0 }, .{ .bytes = "" } }), sequence(.{ 3, "two\xff", 0, "" }));
    const draws: []const u64 = &.{ 1, std.math.maxInt(u64), 7 };
    try std.testing.expectEqualSlices(u8, encode(&.{ .{ .int = 1 }, .{ .int = std.math.maxInt(u64) }, .{ .int = 7 } }), sequence(draws));
    try std.testing.expectEqualSlices(u8, "", sequence(.{}));
    var smith: std.testing.Smith = .{ .in = sequence(.{ 2, "ab", 40 }) };
    try std.testing.expectEqual(2, smith.index(3));
    var buffer: [8]u8 = undefined;
    try expectEqualEscaped("ab", buffer[0..smith.slice(&buffer)]);
    try std.testing.expectEqual(40, smith.valueRangeAtMost(u16, 1, 1000));
    try std.testing.expectEqual(0, smith.in.?.len);
}

test "a value read out of its range replays as the range's least value" {
    var smith: std.testing.Smith = .{ .in = encode(&.{ .{ .int = 9 }, ranged(i64, 5) }) };
    try std.testing.expectEqual(1, smith.valueRangeAtMost(u8, 1, 6));
    try std.testing.expectEqual(-2, smith.valueRangeAtMost(i64, -2, 4));
}

fn readsTwoValues(_: void, smith: *std.testing.Smith) !void {
    _ = smith.valueRangeAtMost(u8, 0, 9);
    _ = smith.value(bool);
}

test "a seed is read whole only when its fuzz test reads every byte of it" {
    try expectSeedsReadWhole({}, readsTwoValues, &.{ "", encode(&.{ .{ .int = 3 }, value(bool, true) }) });
    try std.testing.expectError(error.TestUnexpectedResult, expectSeedsReadWhole({}, readsTwoValues, &.{encode(&.{ .{ .int = 3 }, value(bool, true), .{ .int = 1 } })}));
}
