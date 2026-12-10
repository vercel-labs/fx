//! Whether the kernel will likely discard the stop that Ctrl+Z raises, read
//! before the raise from facts fx holds, and the one trace line that says
//! so (R3.8). The TUI's suspend (`app_lifecycle.stopForJobControl`) and fx
//! ask's presentation (`ask_presentation`) both raise SIGTSTP and both ask
//! here; the kernel decides.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");

/// Why the kernel will likely discard the SIGTSTP that Ctrl+Z raises.
pub const StopDiscard = enum { ignored, process_group_leads_session };

/// A forecast that the kernel will discard the stop; the kernel decides. It
/// discards a stop when SIGTSTP is ignored, which is certain, and when fx's
/// process group is orphaned. A group that leads its session is orphaned in
/// every common case, since a session leader's parent is always outside the
/// session, as when fx leads a session of its own; a member of that group
/// whose parent is in another group of the session keeps it from being
/// orphaned, and then the kernel stops fx after the forecast. An orphan this
/// cannot see, such as a group whose parent shell exited, gets null.
pub fn likelyDiscarded(stop_ignored: bool, group: std.c.pid_t, session: std.c.pid_t) ?StopDiscard {
    if (stop_ignored) return .ignored;
    if (group == session) return .process_group_leads_session;
    return null;
}

extern "c" fn getpgrp() std.c.pid_t;
extern "c" fn getsid(pid: std.c.pid_t) std.c.pid_t;

/// The forecast for a stop raised now, with SIGTSTP's disposition as it is
/// now. Async-signal-safe: sigaction(2), getpgrp(2), and getsid(2).
pub fn forecast() ?StopDiscard {
    var stop_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TSTP, null, &stop_action);
    return likelyDiscarded(stop_action.handler.handler == std.posix.SIG.IGN, getpgrp(), getsid(0));
}

/// The forecast for a stop raised with SIGTSTP at its default, as fx ask's
/// suspend handler puts it before it raises, so only fx's process group
/// decides it.
pub fn forecastAtDefaultStop() ?StopDiscard {
    return likelyDiscarded(false, getpgrp(), getsid(0));
}

/// The trace line for a forecast discard, in the caller's trace scope.
pub fn trace(comptime scope: []const u8, reason: StopDiscard) void {
    debug_trace.logf(scope, "event=suspend_stop_likely_discarded dropped=ctrl_z_stop reason={s}", .{@tagName(reason)});
}

test "a stop is forecast discarded only when SIGTSTP is ignored or fx's group leads its session" {
    try std.testing.expectEqual(@as(?StopDiscard, .ignored), likelyDiscarded(true, 41, 7));
    try std.testing.expectEqual(@as(?StopDiscard, .ignored), likelyDiscarded(true, 7, 7));
    try std.testing.expectEqual(@as(?StopDiscard, .process_group_leads_session), likelyDiscarded(false, 7, 7));
    try std.testing.expectEqual(@as(?StopDiscard, null), likelyDiscarded(false, 41, 7));
}

test "a stop is forecast discarded for a process that leads its session, and the kernel does discard it" {
    if (comptime !forked_stop_tests_run) return error.SkipZigTest;
    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        // A session of its own orphans the child's process group, as when
        // fx leads its session.
        _ = std.c.setsid();
        const default_stop: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.TSTP, &default_stop, null);
        const named = likelyDiscarded(false, getpgrp(), getsid(0));
        // Raised anyway: the kernel must discard it, or the parent sees a stop.
        _ = std.c.raise(std.posix.SIG.TSTP);
        std.c._exit(if (named == .process_group_leads_session) 0 else 1);
    }
    var status: c_int = undefined;
    while (true) {
        const waited = std.c.waitpid(pid, &status, std.c.W.UNTRACED);
        if (waited != -1) break;
        if (std.posix.errno(waited) != .INTR) return error.WaitFailed;
    }
    if (std.c.W.IFSTOPPED(@bitCast(status))) {
        _ = std.c.kill(pid, std.posix.SIG.KILL);
        _ = std.c.waitpid(pid, &status, 0);
        return error.TestChildStopped;
    }
    try std.testing.expect(std.c.W.IFEXITED(@bitCast(status)));
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(@bitCast(status)));
}

var spin_until_exit = std.atomic.Value(bool).init(true);

fn spinUntilExit() void {
    while (spin_until_exit.load(.monotonic)) std.atomic.spinLoopHint();
}

test "a process group under a parent in its session gets no forecast, and each stop stops it" {
    if (comptime !forked_stop_tests_run) return error.SkipZigTest;
    const stops = 20;
    const pid = std.c.fork();
    if (pid < 0) return error.Unexpected;
    if (pid == 0) {
        // A process group of its own, under this test's process in the same
        // session, is not orphaned, so each raise stops the child.
        _ = std.c.setpgid(0, 0);
        const default_stop: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.DFL },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.TSTP, &default_stop, null);
        // A running thread, as fx has while it stops.
        _ = std.Thread.spawn(.{}, spinUntilExit, .{}) catch std.c._exit(100);
        var named_discarded: u8 = 0;
        for (0..stops) |_| {
            if (likelyDiscarded(false, getpgrp(), getsid(0)) != null) named_discarded += 1;
            _ = std.c.raise(std.posix.SIG.TSTP);
        }
        std.c._exit(named_discarded);
    }
    var continued: usize = 0;
    while (true) {
        var status: c_int = undefined;
        const waited = std.c.waitpid(pid, &status, std.c.W.UNTRACED);
        if (waited == -1) {
            if (std.posix.errno(waited) == .INTR) continue;
            return error.WaitFailed;
        }
        const raw: u32 = @bitCast(status);
        if (std.c.W.IFSTOPPED(raw)) {
            continued += 1;
            _ = std.c.kill(pid, std.posix.SIG.CONT);
            continue;
        }
        try std.testing.expect(std.c.W.IFEXITED(raw));
        try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(raw));
        try std.testing.expectEqual(@as(usize, stops), continued);
        return;
    }
}

/// The forked tests stop real processes; they run where CI runs them.
const forked_stop_tests_run = builtin.target.os.tag == .linux or builtin.target.os.tag == .macos;
