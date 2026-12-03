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
/// the terminal raw (R4.6).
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
