//! Saved-input checks for the session manager's fuzz targets. The session
//! manager imports nothing from fx, so it cannot use `fuzz_seed`.
const std = @import("std");

/// The session manager's form of `fuzz_seed.expectSavedSlices`: fails when one
/// of `inputs`, the saved inputs of a fuzz test whose first read is a
/// `smith.slice`, is not in that form, such as a plain file that would replay
/// without its first four bytes.
pub fn expectSavedSlices(inputs: []const []const u8) !void {
    for (inputs) |input| {
        if (startsWithLength(input)) continue;
        std.debug.print("a saved input has no length in front: \"{f}\"\n", .{preview(input)});
        return error.TestUnexpectedResult;
    }
}

/// The session manager's form of `fuzz_seed.expectSavedSlicesWithin`:
/// `expectSavedSlices` for a fuzz test whose first `smith.slice` reads into a
/// buffer of `max_len` bytes. Smith reads a longer length as an empty slice,
/// so an input whose length is past the buffer fails too.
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

/// The most bytes of a saved input that a failure shows, as in `fuzz_seed`.
const max_preview_bytes: usize = 80;

/// The first `max_preview_bytes` of `input`, escaped as `Preview` shows it, for a failure message.
fn preview(input: []const u8) Preview {
    return .{ .bytes = input[0..@min(input.len, max_preview_bytes)] };
}

/// As `fuzz_seed`'s preview: printable ASCII as it is, `\` and `"` after a
/// backslash, and every other byte as `\xNN`, so no byte of a saved input
/// reaches the terminal as a control code.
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
    const saved = [_][]const u8{ "\x03\x00\x00\x00one", "\x11\x00\x00\x00split every field" };
    try expectSavedSlices(&saved);
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlices(&.{ saved[0], saved[1], "\x1b[31mred\x1b[0m" }));
}

test "a saved input whose length is past the buffer it is read into is refused" {
    const saved = [_][]const u8{ "\x00\x00\x00\x00", "\x04\x00\x00\x00four" };
    try expectSavedSlicesWithin(&saved, 4);
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlicesWithin(&.{ saved[0], "\x05\x00\x00\x00five!" }, 4));
    try std.testing.expectError(error.TestUnexpectedResult, expectSavedSlicesWithin(&.{"plain text"}, 64));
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

test "a saved input needs a length in front that fits the bytes after it" {
    for ([_][]const u8{ "\x00\x00\x00\x00", "\x03\x00\x00\x00one", "\x11\x00\x00\x00split every field" }) |input| try std.testing.expect(startsWithLength(input));
    for ([_][]const u8{ "", "one", "Thu, 01 Jan 1970", "\x05\x00\x00\x00abcd", "\x00\x00\x00\x04abcd" }) |input| {
        try std.testing.expect(!startsWithLength(input));
    }
    try std.testing.expect(startsWithLength("\x02\x00\x00\x00abcd"));
}
