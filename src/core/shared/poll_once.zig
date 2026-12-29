//! One `poll` call that hands a signal back to its caller.
//!
//! Zig's `std.posix.poll` calls `poll` again with the same full timeout after
//! each signal, so a stream of signals, such as SIGWINCH from terminal
//! resizes, can hold a wait far past the deadline its loop worked out. A loop
//! that waits against a deadline calls `pollOnce` instead and, on
//! `.interrupted`, works out the time left from its deadline again (RULES D10).

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const io_mod = @import("io.zig");
const signal_storm = @import("testing_signal_storm.zig");

pub const Outcome = enum { ready, timed_out, interrupted };

/// Android x86_64 supports ppoll, not the older poll syscall that musl
/// otherwise uses. Keep the raw result so connect can record the exact errno.
pub fn pollRaw(fds: [*]posix.pollfd, count: posix.nfds_t, timeout_ms: i32) @TypeOf(posix.system.poll(fds, count, timeout_ms)) {
    if (comptime builtin.target.os.tag == .linux and builtin.target.cpu.arch == .x86_64) {
        if (timeout_ms < 0) return posix.system.ppoll(fds, count, null, null);
        var timeout: posix.timespec = .{
            .sec = @divTrunc(timeout_ms, std.time.ms_per_s),
            .nsec = @rem(timeout_ms, std.time.ms_per_s) * std.time.ns_per_ms,
        };
        return posix.system.ppoll(fds, count, &timeout, null);
    }
    return posix.system.poll(fds, count, timeout_ms);
}

/// Waits at most `timeout_ms` for an event on `fds`, in one `poll` call, and
/// on macOS one `select` call for a descriptor that poll cannot watch. A
/// negative timeout waits not at all, never forever. Errors are the ones
/// `std.posix.poll` returns.
pub fn pollOnce(fds: []posix.pollfd, timeout_ms: i64) posix.PollError!Outcome {
    const fds_count = std.math.cast(posix.nfds_t, fds.len) orelse return error.SystemResources;
    const timeout: i32 = @intCast(std.math.clamp(timeout_ms, 0, std.math.maxInt(i32)));
    const rc = pollRaw(fds.ptr, fds_count, timeout);
    return switch (posix.errno(rc)) {
        .SUCCESS => if (rc == 0)
            .timed_out
        else if (comptime builtin.target.os.tag.isDarwin())
            selectUnwatchable(fds, timeout)
        else
            .ready,
        .INTR => .interrupted,
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}

/// XNU's poll answers POLLNVAL at once for an open descriptor that it cannot
/// watch, such as a terminal opened through /dev/tty (`fx ask > /dev/tty`),
/// and select watches it. So such a descriptor is asked of select instead: at
/// once when another descriptor is ready, else for the whole timeout. A
/// closed descriptor keeps its POLLNVAL.
fn selectUnwatchable(fds: []posix.pollfd, timeout_ms: i32) Outcome {
    var any_unwatchable = false;
    var other_ready = false;
    for (fds) |entry| {
        if (entry.revents == 0) continue;
        if (isUnwatchable(entry)) any_unwatchable = true else other_ready = true;
    }
    if (!any_unwatchable) return .ready;

    var read_set: DarwinFdSet = .{};
    var write_set: DarwinFdSet = .{};
    var highest_fd: posix.fd_t = -1;
    var skipped_watchable = false;
    for (fds) |entry| {
        if (!waitsInSelect(entry)) continue;
        if (entry.fd >= darwin_fd_setsize) {
            // select cannot hold an unwatchable descriptor at or above FD_SETSIZE,
            // so poll's POLLNVAL stands. Skip a watchable peer fd (such as a wake
            // pipe or doorbell) so it does not abort the /dev/tty fallback with a
            // spurious POLLNVAL exit or index DarwinFdSet out of bounds, and cap
            // the select wait below so callers re-poll it promptly.
            if (isUnwatchable(entry)) return .ready;
            skipped_watchable = true;
            continue;
        }
        if (entry.events & posix.POLL.IN != 0) read_set.add(entry.fd);
        if (entry.events & posix.POLL.OUT != 0) write_set.add(entry.fd);
        highest_fd = @max(highest_fd, entry.fd);
    }
    const wait_ms: i32 = if (other_ready)
        0
    else if (skipped_watchable)
        @min(timeout_ms, skipped_watchable_slice_ms)
    else
        timeout_ms;
    var wait: std.c.timeval = .{ .sec = @divTrunc(wait_ms, 1000), .usec = @rem(wait_ms, 1000) * 1000 };
    const rc = select(highest_fd + 1, &read_set, &write_set, null, &wait);
    if (rc < 0) {
        if (other_ready) {
            // The ready descriptors carry the answer; the unwatchable ones report nothing.
            for (fds) |*entry| {
                if (isUnwatchable(entry.*)) entry.revents = 0;
            }
            return .ready;
        }
        if (posix.errno(rc) == .INTR) return .interrupted;
        // A failed select leaves poll's answer, which the caller reads as gone.
        return .ready;
    }
    for (fds) |*entry| {
        if (!waitsInSelect(entry.*) or entry.fd >= darwin_fd_setsize) continue;
        var revents: @TypeOf(entry.revents) = 0;
        if (read_set.has(entry.fd)) revents |= posix.POLL.IN;
        if (write_set.has(entry.fd)) revents |= posix.POLL.OUT;
        entry.revents = revents;
    }
    if (other_ready or rc > 0) return .ready;
    return if (skipped_watchable and wait_ms < timeout_ms) .interrupted else .timed_out;
}

fn isUnwatchable(entry: posix.pollfd) bool {
    return entry.revents == posix.POLL.NVAL and posix.system.fcntl(entry.fd, posix.F.GETFD, @as(usize, 0)) != -1;
}

/// Whether select waits on `entry`: poll found nothing on it, or could not watch it.
fn waitsInSelect(entry: posix.pollfd) bool {
    return entry.fd >= 0 and (entry.revents == 0 or isUnwatchable(entry));
}

/// Darwin's `FD_SETSIZE`: select takes no descriptor at or above it.
const darwin_fd_setsize = 1024;
/// Maximum `select` slice when a watchable `fd >= darwin_fd_setsize` is skipped
/// so callers re-enter `pollRaw` instead of hanging indefinitely.
const skipped_watchable_slice_ms: i32 = 25;

/// Darwin's `fd_set`: one bit for each descriptor below `darwin_fd_setsize`.
const DarwinFdSet = extern struct {
    bits: [darwin_fd_setsize / 32]u32 = @splat(0),

    fn add(self: *DarwinFdSet, fd: posix.fd_t) void {
        const index: usize = @intCast(fd);
        self.bits[index / 32] |= @as(u32, 1) << @intCast(index % 32);
    }

    fn has(self: *const DarwinFdSet, fd: posix.fd_t) bool {
        const index: usize = @intCast(fd);
        return self.bits[index / 32] & (@as(u32, 1) << @intCast(index % 32)) != 0;
    }
};

extern "c" fn select(nfds: c_int, readfds: ?*DarwinFdSet, writefds: ?*DarwinFdSet, errorfds: ?*DarwinFdSet, timeout: ?*std.c.timeval) c_int;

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

test "Termux poll preserves the ready count and reports a closed descriptor" {
    if (comptime builtin.target.os.tag != .linux or builtin.target.cpu.arch != .x86_64) return error.SkipZigTest;
    var ends: [2]posix.fd_t = undefined;
    if (std.c.pipe(&ends) != 0) return error.PipeFailed;
    defer for (ends) |fd| {
        _ = std.c.close(fd);
    };
    var fds = [_]posix.pollfd{
        .{ .fd = ends[1], .events = posix.POLL.OUT, .revents = 0 },
        .{ .fd = std.math.maxInt(posix.fd_t), .events = posix.POLL.IN, .revents = 0 },
    };
    try std.testing.expectEqual(2, pollRaw(&fds, fds.len, 1_025));
    try std.testing.expect(fds[0].revents & posix.POLL.OUT != 0);
    try std.testing.expect(fds[1].revents & posix.POLL.NVAL != 0);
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

// macOS's poll answers POLLNVAL for an open /dev/null, as for a terminal
// opened through /dev/tty, so these tests stand in /dev/null for that terminal.
fn openDevNull() !std.Io.File {
    return std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .write_only });
}

test "pollOnce reports room on an open device that the system poll cannot watch" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var sink = try openDevNull();
    defer sink.close(io_mod.getIo());
    var fds = [_]posix.pollfd{.{ .fd = sink.handle, .events = posix.POLL.OUT, .revents = 0 }};
    try std.testing.expectEqual(Outcome.ready, try pollOnce(&fds, 1_000));
    try std.testing.expectEqual(@as(@TypeOf(fds[0].revents), posix.POLL.OUT), fds[0].revents);
}

test "pollOnce reports room on an unwatchable open device beside a ready pipe" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var ends: [2]posix.fd_t = undefined;
    if (std.c.pipe(&ends) != 0) return error.PipeFailed;
    defer for (ends) |fd| {
        _ = std.c.close(fd);
    };
    try std.testing.expectEqual(@as(isize, 1), std.c.write(ends[1], "x", 1));
    var sink = try openDevNull();
    defer sink.close(io_mod.getIo());
    var fds = [_]posix.pollfd{
        .{ .fd = ends[0], .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = sink.handle, .events = posix.POLL.OUT, .revents = 0 },
    };
    try std.testing.expectEqual(Outcome.ready, try pollOnce(&fds, 1_000));
    try std.testing.expect(fds[0].revents & posix.POLL.IN != 0);
    try std.testing.expectEqual(@as(@TypeOf(fds[1].revents), posix.POLL.OUT), fds[1].revents);
}

test "pollOnce keeps POLLNVAL for a closed descriptor" {
    if (comptime builtin.target.os.tag == .wasi) return;
    var sink = try openDevNull();
    const closed_fd = sink.handle;
    sink.close(io_mod.getIo());
    var fds = [_]posix.pollfd{.{ .fd = closed_fd, .events = posix.POLL.OUT, .revents = 0 }};
    try std.testing.expectEqual(Outcome.ready, try pollOnce(&fds, 1_000));
    try std.testing.expectEqual(@as(@TypeOf(fds[0].revents), posix.POLL.NVAL), fds[0].revents);
}

test "selectUnwatchable skips watchable fd at or above FD_SETSIZE without POLLNVAL or OOB" {
    if (comptime !builtin.target.os.tag.isDarwin()) return error.SkipZigTest;
    var sink = try openDevNull();
    defer sink.close(io_mod.getIo());
    var fds = [_]posix.pollfd{
        .{ .fd = sink.handle, .events = posix.POLL.OUT, .revents = posix.POLL.NVAL },
        .{ .fd = darwin_fd_setsize + 7, .events = posix.POLL.IN, .revents = 0 },
    };
    try std.testing.expectEqual(Outcome.ready, selectUnwatchable(&fds, 1_000));
    try std.testing.expectEqual(@as(@TypeOf(fds[0].revents), posix.POLL.OUT), fds[0].revents);
    try std.testing.expectEqual(@as(@TypeOf(fds[1].revents), 0), fds[1].revents);

    var fds_ready = [_]posix.pollfd{
        .{ .fd = sink.handle, .events = posix.POLL.OUT, .revents = posix.POLL.NVAL },
        .{ .fd = darwin_fd_setsize, .events = posix.POLL.IN, .revents = posix.POLL.IN },
    };
    try std.testing.expectEqual(Outcome.ready, selectUnwatchable(&fds_ready, 1_000));
    try std.testing.expectEqual(@as(@TypeOf(fds_ready[0].revents), posix.POLL.OUT), fds_ready[0].revents);
    try std.testing.expectEqual(@as(@TypeOf(fds_ready[1].revents), posix.POLL.IN), fds_ready[1].revents);

    var fds_wait = [_]posix.pollfd{
        .{ .fd = sink.handle, .events = 0, .revents = posix.POLL.NVAL },
        .{ .fd = darwin_fd_setsize + 7, .events = posix.POLL.IN, .revents = 0 },
    };
    const started_ms = io_mod.milliTimestamp();
    try std.testing.expectEqual(Outcome.interrupted, selectUnwatchable(&fds_wait, 10_000));
    try std.testing.expect(io_mod.milliTimestamp() - started_ms < 1_000);
    try std.testing.expectEqual(@as(@TypeOf(fds_wait[0].revents), 0), fds_wait[0].revents);
    try std.testing.expectEqual(@as(@TypeOf(fds_wait[1].revents), 0), fds_wait[1].revents);

    var fds_zero = [_]posix.pollfd{
        .{ .fd = sink.handle, .events = 0, .revents = posix.POLL.NVAL },
        .{ .fd = darwin_fd_setsize + 7, .events = posix.POLL.IN, .revents = 0 },
    };
    try std.testing.expectEqual(Outcome.timed_out, selectUnwatchable(&fds_zero, 0));
}
