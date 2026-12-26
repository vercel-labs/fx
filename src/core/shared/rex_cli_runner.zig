//! Runs one bounded `rex` child call with a deadline, a cancel flag, and
//! process-group cleanup. Shared by `core/rex_rename/rex_cli.zig` and
//! `core/rex_rule/rex_cli.zig`.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const process_group = @import("process_group.zig");
const debug_trace = @import("debug_trace.zig");
const process_tree = @import("../execution/process_tree.zig");

const poll_step_ms: u64 = 20;
const leader_exit_grace_ms: i64 = 200;

pub const Scope = enum { rex_rename, rex_rule };

/// What `test_signal_sent` reports.
pub const Sent = enum {
    /// SIGKILL to the child's process group.
    group,
    /// std's `Child.kill`, which sends SIGTERM to the child's pid.
    leader,
};

/// Test builds only: a test sets it to see each signal a call sends, with the
/// child's pid.
pub var test_signal_sent: if (builtin.is_test) ?*const fn (Sent, std.process.Child.Id) void else void =
    if (builtin.is_test) null else {};

/// Test builds only: a test sets it to make the call's watch fail to start.
pub var test_watch_start_fails: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

pub const Call = struct {
    scope: Scope,
    wait_step: []const u8,
    check_cancel_before_spawn: bool = true,
    log_non_zero_exit: bool = true,
    deadline_ms: u64,
    cancel: *const std.atomic.Value(bool),
};

fn logf(scope: Scope, comptime fmt: []const u8, args: anytype) void {
    switch (scope) {
        .rex_rename => debug_trace.logf("rex_rename", fmt, args),
        .rex_rule => debug_trace.logf("rex_rule", fmt, args),
    }
}

/// Runs `argv` with stdout piped, and returns stdout when the exit code is 0
/// and stdout fits in `out`. Otherwise returns null. Every path kills the
/// child's process group and reaps the child before returning.
pub noinline fn capture(call: Call, argv: []const []const u8, out: []u8) ?[]const u8 {
    if (call.check_cancel_before_spawn and call.cancel.load(.acquire)) return null;
    const io = io_mod.getIo();
    const spawned = process_group.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .pgid = 0,
    }, .{}) catch |err| {
        traceFailure(call.scope, "spawn", err);
        return null;
    };
    var child = spawned.child;
    defer reap(call.scope, io, &child, spawned.slot);

    const pid = child.id orelse return null;
    const stdout = child.stdout orelse return null;
    const budget_ms: i64 = std.math.cast(i64, call.deadline_ms) orelse std.math.maxInt(i64);
    const deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms;
    var watch: Watch = .{
        .scope = call.scope,
        .pid = pid,
        .deadline_at_ms = deadline_at_ms,
        .cancel = call.cancel,
    };
    var watcher = startWatch(io, &watch) catch |err| {
        traceFailure(call.scope, "watch task", err);
        return null;
    };
    const bytes = readBounded(call.scope, stdout, out, deadline_at_ms, call.cancel);
    if (bytes == null) killGroup(call.scope, pid);
    waitForExit(call.scope, call.wait_step, pid, deadline_at_ms, call.cancel);
    watch.done.store(true, .release);
    watcher.await(io);

    killGroup(call.scope, pid);
    const captured = bytes orelse return null;
    if (process_tree.kernelCollectsExitedChildren()) {
        logf(call.scope, "rex call failed step=exit reason=kernel_collects_children", .{});
        return null;
    }
    const term = child.wait(io) catch |err| {
        traceFailure(call.scope, "wait", err);
        return null;
    };
    return switch (term) {
        .exited => |code| if (code == 0) captured else blk: {
            if (call.log_non_zero_exit) logf(call.scope, "rex call failed step=exit code={d}", .{code});
            break :blk null;
        },
        .signal, .stopped, .unknown => blk: {
            if (call.log_non_zero_exit) logf(call.scope, "rex call failed step=exit reason=signal", .{});
            break :blk null;
        },
    };
}

const Watch = struct {
    scope: Scope,
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            if (self.cancel.load(.acquire) or io_mod.awakeMilliTimestamp() >= self.deadline_at_ms) {
                killGroup(self.scope, self.pid);
                return;
            }
            io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
        }
    }
};

fn startWatch(io: std.Io, watch: *Watch) std.Io.ConcurrentError!std.Io.Future(void) {
    if (builtin.is_test and test_watch_start_fails) return error.ConcurrencyUnavailable;
    return io.concurrent(Watch.run, .{watch});
}

fn waitForExit(
    scope: Scope,
    wait_step: []const u8,
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
) void {
    if (process_tree.kernelCollectsExitedChildren()) {
        return waitWhileRunning(scope, wait_step, pid, deadline_at_ms, cancel);
    }
    _ = process_tree.waitUntilExitedUncollected(pid) catch |err| {
        traceFailure(scope, wait_step, err);
        killGroup(scope, pid);
    };
}

const WaitEnd = enum { exited, deadline, cancel };

fn waitWhileRunning(
    scope: Scope,
    wait_step: []const u8,
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
) void {
    const end = stepWhileRunning(pid, deadline_at_ms, cancel);
    if (end == .exited) return;
    logf(scope, "rex call failed step={s} reason={s}", .{ wait_step, @tagName(end) });
    killGroup(scope, pid);
    _ = stepWhileRunning(pid, io_mod.awakeMilliTimestamp() +| leader_exit_grace_ms, null);
}

fn stepWhileRunning(pid: std.process.Child.Id, until_ms: i64, cancel: ?*const std.atomic.Value(bool)) WaitEnd {
    while (process_tree.childIsRunning(pid)) {
        if (cancel) |flag| if (flag.load(.acquire)) return .cancel;
        if (io_mod.awakeMilliTimestamp() >= until_ms) return .deadline;
        io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
    }
    return .exited;
}

fn killGroup(scope: Scope, pid: std.process.Child.Id) void {
    if (!process_tree.childHeldUntilCollected(pid) and !process_tree.childIsRunning(pid)) {
        logf(scope, "rex group kill skipped pid={d} reason=leader_not_held", .{pid});
        return;
    }
    if (builtin.is_test) if (test_signal_sent) |hook| hook(.group, pid);
    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        error.ProcessNotFound, error.PermissionDenied => {},
        else => traceFailure(scope, "kill group", err),
    };
}

fn reap(scope: Scope, io: std.Io, child: *std.process.Child, slot: process_group.Slot) void {
    const pid = child.id orelse {
        process_group.release(slot);
        return;
    };
    killGroup(scope, pid);
    process_group.release(slot);
    if (process_tree.kernelCollectsExitedChildren()) return forget(scope, io, child);
    if (builtin.is_test) if (test_signal_sent) |hook| hook(.leader, pid);
    child.kill(io);
}

fn forget(scope: Scope, io: std.Io, child: *std.process.Child) void {
    logf(scope, "rex child given up pid={d} reason=kernel_collects_children", .{child.id.?});
    if (child.stdin) |file| file.close(io);
    if (child.stdout) |file| file.close(io);
    if (child.stderr) |file| file.close(io);
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    child.id = null;
}

fn readBounded(
    scope: Scope,
    file: std.Io.File,
    out: []u8,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
) ?[]const u8 {
    var got: usize = 0;
    var spare: [1]u8 = undefined;
    while (true) {
        if (cancel.load(.acquire)) {
            logf(scope, "rex call failed step=read reason=cancel", .{});
            return null;
        }
        const left_ms = deadline_at_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) {
            logf(scope, "rex call failed step=read reason=deadline", .{});
            return null;
        }
        var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const step_ms: i32 = @intCast(@min(left_ms, @as(i64, poll_step_ms)));
        const ready = std.posix.poll(&fds, step_ms) catch |err| {
            traceFailure(scope, "read", err);
            return null;
        };
        if (ready == 0) continue;
        const room = if (got < out.len) out[got..] else spare[0..];
        const count = std.posix.read(file.handle, room) catch |err| {
            traceFailure(scope, "read", err);
            return null;
        };
        if (count == 0) return out[0..got];
        if (got == out.len) {
            logf(scope, "rex output over the cap bytes={d}", .{out.len});
            return null;
        }
        got += count;
    }
}

fn traceFailure(scope: Scope, step: []const u8, err: anyerror) void {
    logf(scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
}
