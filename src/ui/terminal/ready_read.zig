//! One read of terminal input after a poll said it was ready. A terminal
//! that reads without waiting can still have nothing then, and its read
//! reports `error.WouldBlock`: the terminal is still there, so the reader
//! waits again (vercel-labs/fx#5870 review F3, vercel-labs/fx#6224 review).
//! Every probe read loop and the late-answer read take this one rule.

/// What one read after a ready poll gave.
pub const Step = union(enum) {
    /// The bytes read.
    bytes: usize,
    /// Nothing to read after all: poll again.
    again,
    /// The read found the end: the terminal hung up.
    ended,
    /// Any other read error, for the caller to handle as before.
    failed: anyerror,
};

/// Turns the result of one read after a ready poll into its `Step`.
pub fn afterReady(result: anyerror!usize) Step {
    const n = result catch |err| return if (err == error.WouldBlock) .again else .{ .failed = err };
    return if (n == 0) .ended else .{ .bytes = n };
}

const std = @import("std");
const testing = std.testing;

test "a read after a ready poll waits again when it would block, and ends or fails as it says" {
    try testing.expectEqual(Step.again, afterReady(error.WouldBlock));
    try testing.expectEqual(Step{ .bytes = 3 }, afterReady(@as(anyerror!usize, 3)));
    try testing.expectEqual(Step.ended, afterReady(@as(anyerror!usize, 0)));
    try testing.expectEqual(Step{ .failed = error.InputOutput }, afterReady(error.InputOutput));
}
