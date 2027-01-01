//! Starting test threads, with a start that fails on purpose so a test proves
//! that a later failed start cannot hang it.

const std = @import("std");

/// Starts the threads a test owns. `fail_at` makes only the start with that
/// index fail with `error.SystemResources`; every other start runs.
pub const Starter = struct {
    fail_at: ?usize = null,
    /// How many starts were asked for, the failed ones included.
    attempts: usize = 0,

    pub fn spawn(
        self: *Starter,
        comptime function: anytype,
        args: anytype,
    ) std.Thread.SpawnError!std.Thread {
        const index = self.attempts;
        self.attempts += 1;
        if (self.fail_at == index) return error.SystemResources;
        return std.Thread.spawn(.{}, function, args);
    }
};

test "a starter fails only the start it is told to" {
    var starter: Starter = .{ .fail_at = 1 };
    const Idle = struct {
        fn run() void {}
    };
    const first = try starter.spawn(Idle.run, .{});
    defer first.join();
    try std.testing.expectError(error.SystemResources, starter.spawn(Idle.run, .{}));
    const third = try starter.spawn(Idle.run, .{});
    defer third.join();
    try std.testing.expectEqual(@as(usize, 3), starter.attempts);
}
