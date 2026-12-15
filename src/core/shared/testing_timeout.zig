//! Tests that let a command's timeout stop it. The timeout counts from the
//! call that starts the command, so a loaded runner can stop the command
//! before it gets as far as the test checks, and that run checks nothing.
//! Such a test runs again with twice the timeout (#5960, FXC-4274).

const std = @import("std");

/// Runs `attempt(context, timeout_ms)` with `first_ms`, then with twice
/// that, and so on, until `attempt` says that its command got as far as the
/// test checks, and returns that timeout. The timeout stays within
/// `limit_ms`, which a caller keeps below its command's own sleep, so the
/// timeout still stops the command, and within the time the test waits for
/// a marker. Fails when the next timeout would pass `limit_ms`.
pub fn doubleUntilStarted(
    first_ms: usize,
    limit_ms: usize,
    context: anytype,
    comptime attempt: fn (@TypeOf(context), usize) anyerror!bool,
) !usize {
    std.debug.assert(first_ms > 0 and first_ms <= limit_ms);
    var timeout_ms = first_ms;
    while (true) : (timeout_ms *= 2) {
        if (try attempt(context, timeout_ms)) return timeout_ms;
        if (timeout_ms > limit_ms / 2) {
            std.debug.print("the command did not get as far as the test checks within a {d} ms timeout\n", .{timeout_ms});
            return error.TestUnexpectedResult;
        }
    }
}

test "doubleUntilStarted doubles the timeout until a run gets far enough, within its limit" {
    const Runs = struct {
        timeouts: [8]usize = undefined,
        count: usize = 0,
        started_at_ms: usize,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            self.timeouts[self.count] = timeout_ms;
            self.count += 1;
            return timeout_ms >= self.started_at_ms;
        }
    };
    var runs: Runs = .{ .started_at_ms = 1000 };
    try std.testing.expectEqual(@as(usize, 1200), try doubleUntilStarted(300, 2400, &runs, Runs.attempt));
    try std.testing.expectEqualSlices(usize, &.{ 300, 600, 1200 }, runs.timeouts[0..runs.count]);

    var late: Runs = .{ .started_at_ms = 5000 };
    try std.testing.expectError(error.TestUnexpectedResult, doubleUntilStarted(300, 2400, &late, Runs.attempt));
    try std.testing.expectEqualSlices(usize, &.{ 300, 600, 1200, 2400 }, late.timeouts[0..late.count]);
}

// FXC-4325: the limit check doubled the timeout first, which overflows for a
// timeout above half of the largest `usize`.
test "doubleUntilStarted stops at a limit near the largest usize without overflow" {
    const NeverStarts = struct {
        timeouts: [4]usize = undefined,
        runs: usize = 0,

        fn attempt(self: *@This(), timeout_ms: usize) !bool {
            self.timeouts[self.runs] = timeout_ms;
            self.runs += 1;
            return false;
        }
    };
    const max = std.math.maxInt(usize);
    var never: NeverStarts = .{};
    try std.testing.expectError(error.TestUnexpectedResult, doubleUntilStarted(max / 2 + 1, max, &never, NeverStarts.attempt));
    try std.testing.expectEqualSlices(usize, &.{max / 2 + 1}, never.timeouts[0..never.runs]);

    // Half the limit doubles once, to one below it, and then stops.
    var half: NeverStarts = .{};
    try std.testing.expectError(error.TestUnexpectedResult, doubleUntilStarted(max / 2, max, &half, NeverStarts.attempt));
    try std.testing.expectEqualSlices(usize, &.{ max / 2, max - 1 }, half.timeouts[0..half.runs]);
}
