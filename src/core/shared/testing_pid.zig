//! Test-only: the process id a test's child reported, read before the test signals it. `kill(0, sig)` signals the
//! test's own process group, `kill(-1, sig)` every process of the user, and `-pid` overflows for `minInt(pid_t)`, so
//! a report that does not name one process fails the test before any signal is sent. No test starts pid 1, the
//! system's first process, and a child in a pid namespace of its own reports itself as 1, so 1 fails too: negated
//! for its group, it would be `kill(-1, sig)`.

const std = @import("std");

/// The process id in `text`, without the whitespace around it, when it names one process.
pub fn parse(text: []const u8) error{NotOneProcess}!std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \t\r\n"), 10) catch return error.NotOneProcess;
    return check(pid);
}

/// `pid` itself, when it names one process: above 1. Zero and negative numbers name groups, and 1 is the system's
/// first process.
pub fn check(pid: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    if (pid <= 1) return error.NotOneProcess;
    return pid;
}

/// The `kill` target for the process group that `leader` leads: `-leader`, when that names one group.
pub fn group(leader: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    _ = try check(leader);
    return -leader;
}

test "a reported pid counts only when it names one process" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 2), try parse("2"));
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse("4242"));
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parse(" 4242\r\n"));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, max), try parse(std.fmt.comptimePrint("{d}", .{max})));
    const min = std.fmt.comptimePrint("{d}", .{std.math.minInt(std.posix.pid_t)});
    for ([_][]const u8{ "1", " 1\n", "0", "-0", "-1", "-4242", min, "", " ", "pid", "12 34", "2147483648" }) |text| {
        try std.testing.expectError(error.NotOneProcess, parse(text));
    }
}

test "a group target is the negated leader, only for a leader that names one group" {
    try std.testing.expectEqual(@as(std.posix.pid_t, -2), try group(2));
    try std.testing.expectEqual(@as(std.posix.pid_t, -4242), try group(4242));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, -max), try group(max));
    for ([_]std.posix.pid_t{ 1, 0, -1, -4242, std.math.minInt(std.posix.pid_t) }) |leader| {
        try std.testing.expectError(error.NotOneProcess, group(leader));
    }
}

test "check passes a pid only when it is above 1" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 2), try check(2));
    const max = std.math.maxInt(std.posix.pid_t);
    try std.testing.expectEqual(@as(std.posix.pid_t, max), try check(max));
    for ([_]std.posix.pid_t{ 1, 0, -1, std.math.minInt(std.posix.pid_t) }) |pid| {
        try std.testing.expectError(error.NotOneProcess, check(pid));
    }
}
