//! Test-only: the process id a test's child reported, read before the test signals it. `kill(0, sig)` signals the
//! test's own process group, `kill(-1, sig)` every process of the user, and `-pid` overflows for `minInt(pid_t)`, so
//! a report that does not name one process fails the test before any signal is sent.

const std = @import("std");

/// The process id in `text`, without the whitespace around it, when it names one process.
pub fn parse(text: []const u8) error{NotOneProcess}!std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \t\r\n"), 10) catch return error.NotOneProcess;
    if (pid <= 0) return error.NotOneProcess;
    return pid;
}

test "a reported pid counts only when it names one process" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse("4242"));
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse(" 4242\r\n"));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, max), try parse(std.fmt.comptimePrint("{d}", .{max})));
    const min = std.fmt.comptimePrint("{d}", .{std.math.minInt(std.posix.pid_t)});
    for ([_][]const u8{ "0", "-0", "-1", "-4242", min, "", " ", "pid", "12 34", "2147483648" }) |text| {
        try std.testing.expectError(error.NotOneProcess, parse(text));
    }
}
