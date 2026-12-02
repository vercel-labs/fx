//! How fx closes when SIGTERM, SIGHUP, or an outside SIGINT ends it: a
//! closed window, a logout, a reboot, or a supervisor's stop. Every host that
//! runs turns closes this way: the interactive app, `fx ask`, and `fx acp`
//! (`tests/tla/recovery/HeadlessClose.tla`, `tests/tla/recovery/Resume.tla`
//! Close).
//!
//! The signal handler only wakes the closer thread. Outside signal context,
//! that thread saves every request in flight marked clean
//! (`RequestRecovery.closeActive`) and marks every open session turn as
//! closed (`session_adapter.closeOpenTurns`), so the next launch resumes each
//! without counting a crash, and from then on every turn holds before its
//! next send or tool start. It then stops fx's process groups and calls the host's
//! `Finish`, which ends fx by the signal.

const std = @import("std");
const request_recovery = @import("request_recovery.zig");
const session_adapter = @import("../../session/session_adapter.zig");
const process_group = @import("../../shared/process_group.zig");
const debug_trace = @import("../../shared/debug_trace.zig");

/// The host's last step: it ends fx by `sig`, as a death by that signal
/// would, and does not return. It runs on the closer thread, after the save,
/// and is a signal handler too, so a host whose closer cannot start installs
/// it directly.
pub const Finish = std.posix.Sigaction.handler_fn;

var wake_pipe: [2]std.posix.fd_t = .{ -1, -1 };
var close_signal: std.atomic.Value(i32) = .init(0);
var finish: ?Finish = null;

/// The handler to install for each close signal, once `start` returned
/// true. Must remain async-signal-safe: one atomic exchange and one
/// `write(2)`.
pub fn handler(sig: std.posix.SIG) callconv(.c) void {
    if (close_signal.cmpxchgStrong(0, @intCast(@backingInt(sig)), .seq_cst, .seq_cst) != null) return;
    const byte = [1]u8{1};
    _ = std.c.write(wake_pipe[1], &byte, 1);
}

/// Holds the calling thread once a close began, so only the closer ends fx,
/// by its signal: a host's run that ends during the close does not exit
/// first with a status of its own.
pub const holdWhileClosing = request_recovery.RequestRecovery.holdWhileClosing;

/// Saves every request in flight marked clean and marks every open session
/// turn as closed, so a close during a tool is not read as a crash
/// (`tests/tla/recovery/Resume.tla` NoFalseCrash), then stops fx's process
/// groups. Returns how many records it saved. A terminal that hangs up
/// closes through this on the main thread.
pub fn saveAndStop() usize {
    const saved = request_recovery.RequestRecovery.closeActive();
    const marked = session_adapter.closeOpenTurns();
    debug_trace.logf("app", "event=closing_turns_marked turns_marked={d}", .{marked});
    // After the save, so a helper killed here cannot change the saved
    // request (`tests/tla/process_group/ProcessGroup.tla` `OwnerStop`).
    process_group.stopAll();
    return saved;
}

/// Starts the closer thread once per process, with the first host's
/// `Finish`. Returns false when the thread cannot run; the host then ends
/// by the signal without the save.
pub fn start(host_finish: Finish) bool {
    if (finish != null) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    wake_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    const thread = std.Thread.spawn(.{}, closerMain, .{}) catch |err| {
        debug_trace.logf("app", "closer unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(wake_pipe[0]);
        _ = std.c.close(wake_pipe[1]);
        wake_pipe = .{ -1, -1 };
        return false;
    };
    thread.detach();
    finish = host_finish;
    return true;
}

/// The signals that close a process with no terminal of its own, where an
/// outside SIGINT is a close too (`fx acp`).
const all_close_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

/// What each signal had before `installAll` took it, so `restore` puts it
/// back. Null for a signal the install left alone.
pub const Installed = struct {
    old: [all_close_signals.len]?std.posix.Sigaction = @splat(null),

    pub fn restore(self: *Installed) void {
        for (all_close_signals, &self.old) |sig, *old| {
            const action = old.* orelse continue;
            std.posix.sigaction(sig, &action, null);
            old.* = null;
        }
    }
};

/// Starts the closer with `host_finish` and hands it SIGTERM, SIGHUP, and
/// SIGINT. A signal that starts ignored stays ignored: a parent that starts
/// fx with it ignored, as `nohup` does SIGHUP, expects fx not to take it.
/// Without the closer, `host_finish` takes the signals itself.
pub fn installAll(host_finish: Finish) Installed {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = if (start(host_finish)) handler else host_finish },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var installed: Installed = .{};
    for (all_close_signals, &installed.old) |sig, *old| {
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        if (current.handler.handler == std.posix.SIG.IGN) continue;
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &action, &previous);
        old.* = previous;
    }
    return installed;
}

fn closerMain() void {
    var byte: [1]u8 = undefined;
    while (true) {
        const read = std.c.read(wake_pipe[0], &byte, 1);
        if (read == 1) break;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        return;
    }
    const sig: std.posix.SIG = @fromBackingInt(@intCast(close_signal.load(.seq_cst)));
    const saved = saveAndStop();
    debug_trace.logf("app", "event=closing signal={d} records_saved={d}", .{ close_signal.load(.seq_cst), saved });
    finish.?(sig);
}

fn testFinish(_: std.posix.SIG) callconv(.c) void {}

test "installAll hands the closer each close signal, leaves one that starts ignored, and restore gives each back" {
    const at_default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    const ignored: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    // SIGHUP starts ignored, as `nohup` leaves it.
    const starts = [_]std.posix.Sigaction{ at_default, ignored, at_default };
    var saved: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, starts, &saved) |sig, start_action, *old| std.posix.sigaction(sig, &start_action, old);
    defer for (all_close_signals, &saved) |sig, *old| std.posix.sigaction(sig, old, null);

    var installed = installAll(testFinish);
    var during: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &during) |sig, *now| std.posix.sigaction(sig, null, now);
    installed.restore();
    var after: [all_close_signals.len]std.posix.Sigaction = undefined;
    for (all_close_signals, &after) |sig, *now| std.posix.sigaction(sig, null, now);

    // `handler` is an untagged C union, so compare the handler pointer, the
    // field the install sets.
    try std.testing.expect(during[0].handler.handler == handler);
    try std.testing.expect(during[1].handler.handler == std.posix.SIG.IGN);
    try std.testing.expect(during[2].handler.handler == handler);
    for (after, starts) |now, start_action| try std.testing.expect(now.handler.handler == start_action.handler.handler);
}
