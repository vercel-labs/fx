//! Where a flag goes on the command line. As in git (`git -C dir log
//! --oneline`), launch-wide flags such as `--add-dir` come before the
//! command, and the flags that shape an agent run come after it.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");

/// After `unknown flag --add-dir`, explains that a launch-wide flag goes
/// before `command`: `; it goes before the command: fx --add-dir <path> ask`.
/// Writes nothing for any other flag.
pub fn writeLaunchFlagHint(writer: *std.Io.Writer, command: []const u8, failure: cli_flags.Failure) std.Io.Writer.Error!void {
    const unknown = switch (failure) {
        .unknown => |unknown| unknown,
        else => return,
    };
    const name = unknown.flag[0 .. std.mem.findScalar(u8, unknown.flag, '=') orelse unknown.flag.len];
    for (0..builtin_commands.launch_wide_options.len()) |index| {
        const flag = builtin_commands.launch_wide_options.flag(index);
        if (!std.mem.eql(u8, cli_flags.flagName(flag), name)) continue;
        try fmt_rt.print(writer, "; it goes before the command: fx {s} {s}", .{ flag, command });
        return;
    }
}

test "a launch-wide flag after the command says where it goes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeLaunchFlagHint(&out.writer, "ask", .{ .unknown = .{ .flag = "--add-dir=/tmp", .suggestion = null } });
    try std.testing.expectEqualStrings("; it goes before the command: fx --add-dir <path> ask", out.written());

    out.clearRetainingCapacity();
    try writeLaunchFlagHint(&out.writer, "ask", .{ .unknown = .{ .flag = "--verbose", .suggestion = null } });
    try writeLaunchFlagHint(&out.writer, "ask", .{ .missing_value = "--model" });
    try std.testing.expectEqualStrings("", out.written());
}
