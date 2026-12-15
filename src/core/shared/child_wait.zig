const std = @import("std");

/// Waits without a bound until `pid` is reaped, and asks again while the
/// wait is interrupted. Only for a child that is sure to end, such as one
/// sent SIGKILL.
pub fn reapBlocking(pid: std.posix.pid_t) void {
    var system: BlockingWaitpid = .{};
    reapBlockingWith(pid, &system);
}

/// `waiter.waitpid(pid, status)` makes one blocking call. Tests pass a fake
/// waiter.
fn reapBlockingWith(pid: std.posix.pid_t, waiter: anytype) void {
    while (true) {
        var status: c_int = undefined;
        const reply = waiter.waitpid(pid, &status);
        if (reply.waited == -1 and reply.err == .INTR) continue;
        return;
    }
}

const BlockingWaitpid = struct {
    fn waitpid(_: *BlockingWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        const waited = std.c.waitpid(pid, status, 0);
        return .{ .waited = waited, .err = std.posix.errno(waited) };
    }
};

const WaitStep = enum { retry, still_running, exited, failed };

/// Decides what one non-blocking waitpid call means. `waited` is its return
/// value and `err` its errno, which is SUCCESS unless `waited` is -1.
fn classifyWaitpid(pid: std.posix.pid_t, waited: std.posix.pid_t, err: std.posix.E) WaitStep {
    if (waited == pid) return .exited;
    if (waited == 0) return .still_running;
    if (waited == -1 and err == .INTR) return .retry;
    return .failed;
}

/// One waitpid call and the errno it set. `err` is read right after the call.
pub const WaitpidResult = struct {
    waited: std.posix.pid_t,
    err: std.posix.E,
};

/// The waiter that makes the real non-blocking waitpid call.
pub const SystemWaitpid = struct {
    pub fn waitpid(_: *SystemWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        const waited = std.c.waitpid(pid, status, std.c.W.NOHANG);
        return .{ .waited = waited, .err = std.posix.errno(waited) };
    }
};

/// Reaps `child` without blocking when it has exited, and clears its id then.
/// Null while it runs. Only `process_group.reapIfExited` calls it, once the
/// child's listing ended.
pub fn reapExited(child: *std.process.Child) !?std.process.Child.Term {
    var system: SystemWaitpid = .{};
    return reapExitedWith(child, &system);
}

pub const PollResult = enum { still_running, exited, failed };

/// Asks without blocking whether `pid` has exited, and asks again while the
/// call is interrupted. On `.exited` the child is reaped and `status` holds
/// how it ended. `waiter.waitpid(pid, status)` makes one call; tests pass a
/// fake waiter.
pub fn pollExit(pid: std.posix.pid_t, status: *c_int, waiter: anytype) PollResult {
    while (true) {
        const reply = waiter.waitpid(pid, status);
        switch (classifyWaitpid(pid, reply.waited, reply.err)) {
            .retry => continue,
            .still_running => return .still_running,
            .exited => return .exited,
            .failed => return .failed,
        }
    }
}

fn reapExitedWith(child: *std.process.Child, waiter: anytype) !?std.process.Child.Term {
    const pid = child.id orelse return error.WaitFailed;
    var status: c_int = undefined;
    switch (pollExit(pid, &status, waiter)) {
        .still_running => return null,
        .failed => return error.WaitFailed,
        .exited => {
            child.id = null;
            return termFromStatus(status);
        },
    }
}

fn termFromStatus(status: c_int) std.process.Child.Term {
    const raw_status: u32 = @bitCast(status);
    return if (std.c.W.IFEXITED(raw_status))
        .{ .exited = std.c.W.EXITSTATUS(raw_status) }
    else if (std.c.W.IFSIGNALED(raw_status))
        .{ .signal = std.c.W.TERMSIG(raw_status) }
    else if (std.c.W.IFSTOPPED(raw_status))
        .{ .stopped = std.c.W.STOPSIG(raw_status) }
    else
        .{ .unknown = raw_status };
}

test "a waitpid poll classifies an interrupted waitpid as a retry" {
    try std.testing.expectEqual(WaitStep.retry, classifyWaitpid(7, -1, .INTR));
}

test "a waitpid poll classifies a waitpid with no exited child as still running" {
    try std.testing.expectEqual(WaitStep.still_running, classifyWaitpid(7, 0, .SUCCESS));
}

test "a waitpid poll classifies the waited pid as exited" {
    try std.testing.expectEqual(WaitStep.exited, classifyWaitpid(7, 7, .SUCCESS));
}

test "a waitpid poll classifies other waitpid errors and other pids as failed" {
    try std.testing.expectEqual(WaitStep.failed, classifyWaitpid(7, -1, .CHILD));
    try std.testing.expectEqual(WaitStep.failed, classifyWaitpid(7, 3, .SUCCESS));
}

/// Replays a fixed list of waitpid replies. Past the end it reports ECHILD,
/// which reapExitedWith treats as a failure, so a loop that asks too often fails.
const FakeWaitpid = struct {
    replies: []const WaitpidResult,
    exit_status: c_int = 0,
    calls: usize = 0,

    fn waitpid(self: *FakeWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        _ = pid;
        self.calls += 1;
        if (self.calls > self.replies.len) return .{ .waited = -1, .err = .CHILD };
        status.* = self.exit_status;
        return self.replies[self.calls - 1];
    }
};

fn testChild(pid: std.posix.pid_t) std.process.Child {
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = null,
        .stdout = null,
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}

test "reapExited retries an EINTR waitpid, then returns the exit status" {
    var child = testChild(7);
    var fake = FakeWaitpid{
        .replies = &.{
            .{ .waited = -1, .err = .INTR },
            .{ .waited = 7, .err = .SUCCESS },
        },
        .exit_status = 3 << 8,
    };
    const maybe_term = try reapExitedWith(&child, &fake);
    const term = maybe_term orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    switch (term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 3), code),
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expect(child.id == null);
}

test "reapExited keeps a child that is still running after an EINTR" {
    var child = testChild(7);
    var fake = FakeWaitpid{
        .replies = &.{
            .{ .waited = -1, .err = .INTR },
            .{ .waited = 0, .err = .SUCCESS },
        },
    };
    try std.testing.expect((try reapExitedWith(&child, &fake)) == null);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
    try std.testing.expect(child.id != null);
}

test "reapExited fails on a waitpid error that is not EINTR" {
    var child = testChild(7);
    var fake = FakeWaitpid{
        .replies = &.{.{ .waited = -1, .err = .CHILD }},
    };
    try std.testing.expectError(error.WaitFailed, reapExitedWith(&child, &fake));
    try std.testing.expectEqual(@as(usize, 1), fake.calls);
}

test "a blocking reap that a signal interrupted waits again until the child is reaped" {
    var fake = FakeWaitpid{ .replies = &.{
        .{ .waited = -1, .err = .INTR },
        .{ .waited = 7, .err = .SUCCESS },
    } };
    reapBlockingWith(7, &fake);
    try std.testing.expectEqual(@as(usize, 2), fake.calls);
}
