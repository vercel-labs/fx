//! Saved-input checks for the session manager's fuzz targets. The session
//! manager imports nothing from fx, so it cannot use `fuzz_seed`.
const std = @import("std");

/// The session manager's form of `fuzz_seed.expectSavedSlices`: fails when one
/// of `inputs`, the saved inputs of a fuzz test whose first read is a
/// `smith.slice`, is not in that form, such as a plain file that would replay
/// without its first four bytes.
pub fn expectSavedSlices(inputs: []const []const u8) !void {
    for (inputs) |input| {
        if (input.len >= 4 and std.mem.readInt(u32, input[0..4], .little) <= input.len - 4) continue;
        std.debug.print("a saved input has no length in front: \"{f}\"\n", .{Preview{ .bytes = input[0..@min(input.len, max_preview_bytes)] }});
        return error.TestUnexpectedResult;
    }
}

/// The most bytes of a saved input that a failure shows, as in `fuzz_seed`.
const max_preview_bytes: usize = 80;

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
