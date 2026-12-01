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

fn startsWithLength(input: []const u8) bool {
    return input.len >= 4 and std.mem.readInt(u32, input[0..4], .little) <= input.len - 4;
}

/// The first 80 bytes of `input`, escaped as in a Zig string, so a saved
/// input that holds terminal codes prints them as text.
fn preview(input: []const u8) @TypeOf(std.zig.fmtString("")) {
    return std.zig.fmtString(input[0..@min(input.len, 80)]);
}

test "every saved input is checked, not only the first" {
    const saved = slices(.{ "one", "split every field" });
    try expectSavedSlices(&saved);
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlices(&.{ saved[0], saved[1], "\x1b[31mred\x1b[0m" }));
}

test "a saved input is shown escaped and cut to 80 bytes" {
    const alloc = std.testing.allocator;
    const shown = try alloc.print("{f}", .{preview("\x1b[31mred\x1b[0m\x00")});
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("\\x1b[31mred\\x1b[0m\\x00", shown);
    const hundred: [100]u8 = @splat('a');
    const long = try alloc.print("{f}", .{preview(&hundred)});
    defer alloc.free(long);
    try std.testing.expectEqual(@as(usize, 80), long.len);
}

test "a saved input needs a length in front that fits the bytes after it" {
    for (slices(.{ "", "one", "split every field" })) |input| try std.testing.expect(startsWithLength(input));
    for ([_][]const u8{ "", "one", "Thu, 01 Jan 1970", "\x05\x00\x00\x00abcd", "\x00\x00\x00\x04abcd" }) |input| {
        try std.testing.expect(!startsWithLength(input));
    }
    try std.testing.expect(startsWithLength("\x02\x00\x00\x00abcd"));
}

test "a seed reads back through the fuzz input reader" {
    const inputs = slices(.{ "", "one", "split every field" });
    for (inputs, [_][]const u8{ "", "one", "split every field" }) |input, seed| {
        var smith: std.testing.Smith = .{ .in = input };
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings(seed, buffer[0..smith.slice(&buffer)]);
    }
}
