//! How fx closes when SIGTERM, SIGHUP, or an outside SIGINT ends it: a
//! closed window, a logout, a reboot, or a supervisor's stop. Every host that
//! runs turns closes this way, the interactive app and `fx ask` alike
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
