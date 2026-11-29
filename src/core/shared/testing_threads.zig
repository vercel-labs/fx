//! Starting test threads, with a start that fails on purpose so a test proves
//! that a later failed start cannot hang it.

const std = @import("std");

/// Starts the threads a test owns. `fail_at` makes the start with that index
/// fail with `error.SystemResources`, after the earlier ones started.
pub const Starter = struct {
    fail_at: ?usize = null,
    started: usize = 0,

    pub fn spawn(
        self: *Starter,
        comptime function: anytype,
        args: anytype,
    ) std.Thread.SpawnError!std.Thread {
        if (self.fail_at == self.started) return error.SystemResources;
        const thread = try std.Thread.spawn(.{}, function, args);
        self.started += 1;
        return thread;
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
    try std.testing.expectEqual(@as(usize, 1), starter.started);
}
