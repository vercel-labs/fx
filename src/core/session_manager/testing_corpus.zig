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
        std.debug.print("a saved input has no length in front: \"{f}\"\n", .{std.zig.fmtString(input[0..@min(input.len, 80)])});
        return error.TestUnexpectedResult;
    }
}
