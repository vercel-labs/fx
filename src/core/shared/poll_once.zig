//! One `poll` call that hands a signal back to its caller.
//!
//! Zig's `std.posix.poll` calls `poll` again with the same full timeout after
//! each signal, so a stream of signals, such as SIGWINCH from terminal
//! resizes, can hold a wait far past the deadline its loop worked out. A loop
//! that waits against a deadline calls `pollOnce` instead and, on
//! `.interrupted`, works out the time left from its deadline again (R2.3).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const io_mod = @import("io.zig");
const signal_storm = @import("testing_signal_storm.zig");

pub const Outcome = enum { ready, timed_out, interrupted };

/// Waits at most `timeout_ms` for an event on `fds`, in one `poll` call. A
/// negative timeout waits not at all, never forever. Errors are the ones
/// `std.posix.poll` returns.
pub fn pollOnce(fds: []posix.pollfd, timeout_ms: i64) posix.PollError!Outcome {
    const fds_count = std.math.cast(posix.nfds_t, fds.len) orelse return error.SystemResources;
    const timeout: i32 = @intCast(std.math.clamp(timeout_ms, 0, std.math.maxInt(i32)));
    const rc = posix.system.poll(fds.ptr, fds_count, timeout);
    return switch (posix.errno(rc)) {
        .SUCCESS => if (rc == 0) .timed_out else .ready,
        .INTR => .interrupted,
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}

test "pollOnce reports a ready descriptor and a timeout" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var ends: [2]posix.fd_t = undefined;
    if (std.c.pipe(&ends) != 0) return error.PipeFailed;
    defer for (ends) |fd| {
        _ = std.c.close(fd);
    };
    var fds = [_]posix.pollfd{.{ .fd = ends[0], .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(Outcome.timed_out, try pollOnce(&fds, 0));
    try std.testing.expectEqual(Outcome.timed_out, try pollOnce(&fds, -5));
    try std.testing.expectEqual(@as(isize, 1), std.c.write(ends[1], "x", 1));
    try std.testing.expectEqual(Outcome.ready, try pollOnce(&fds, 1_000));
}

test "pollOnce hands a signal back instead of restarting its timeout" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var ends: [2]posix.fd_t = undefined;
    if (std.c.pipe(&ends) != 0) return error.PipeFailed;
    defer for (ends) |fd| {
        _ = std.c.close(fd);
    };
    var fds = [_]posix.pollfd{.{ .fd = ends[0], .events = posix.POLL.IN, .revents = 0 }};

    var storm: signal_storm.Storm = .{};
    try storm.start();
    defer storm.stop();
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectEqual(Outcome.interrupted, try pollOnce(&fds, 10_000));
    const elapsed_ms = io_mod.milliTimestamp() - started_ms;
    std.testing.expect(elapsed_ms < 1_000) catch |err| {
        std.debug.print("one poll took {d} ms with a signal every {d} ms\n", .{ elapsed_ms, signal_storm.interval_ms });
        return err;
    };
}
