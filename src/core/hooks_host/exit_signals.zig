//! Stops every hook process group when a CLI surface ends by a signal (R3.9).
//! The handler calls only async-signal-safe functions: `killLive` and
//! `killAll`, which load atomics and call `kill(2)`, then `sigaction(2)` and
//! `raise(3)`. It allocates nothing, takes no lock, and writes no trace.
//!
//! `installClosingExitSignals` adds the TUI's close (`src/core/app/app_lifecycle.zig`
//! `closerMain`): its handler only wakes a closer thread, which first saves each model
//! request in flight marked as a clean close, so the next launch resumes it without
//! counting a crash (`tests/tla/recovery/Resume.tla` NoFalseCrashQuestion).

const std = @import("std");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");
const request_recovery = @import("../../libfx/agent/agent.zig").runtime_request_recovery;
const debug_trace = @import("../shared/debug_trace.zig");

/// The signals a CLI surface that runs hooks handles: a terminal's Ctrl-C, a `kill`, and a hang-up. Callers
/// pass a subset of this list to `installExitSignals` and `restoreExitSignals`, so the list is defined once.
pub const surface_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

/// The one signal `fx ask` adds to its own interrupt handler, which covers INT and TERM and cancels the turn.
/// A hang-up must end the process at once, so it gets this handler instead.
pub const hangup_signals = [_]std.posix.SIG{.HUP};

/// What each signal in `surface_signals` had before `installExitSignals` replaced it. `null` means the
/// install left the signal alone, so the restore leaves it alone too.
var previous: [surface_signals.len]?std.posix.Sigaction = @splat(null);

/// The slot of `sig` in `previous`. Callers pass only signals from `surface_signals`, so any other signal
/// is a programmer error.
fn slotOf(sig: std.posix.SIG) usize {
    return std.mem.findScalar(std.posix.SIG, &surface_signals, sig) orelse @panic("exit signal is not in surface_signals");
}

/// Stops the groups of fx's runs in flight and the hook groups, then re-raises the signal with its default
/// action, so the process ends by that signal, as it would without this handler. A run passes a signal at
/// its default on to its group itself, but this handler replaces the default, so it stops those groups too,
/// as the TUI's abnormal-exit handler does.
fn handle(sig: std.posix.SIG) callconv(.c) void {
    process_group.killLive();
    live_groups.killAll();
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

/// Installs `handle` for each signal in `signals`, and keeps the previous dispositions. A signal that starts
/// ignored stays ignored: a parent can start fx with a signal ignored (`nohup` ignores SIGHUP, and a shell's
/// background job ignores SIGINT), and that parent expects fx not to take it, so the install leaves it alone.
/// Call it once, on the main thread, before the surface starts a hook. Pair it with `restoreExitSignals` on
/// the same list.
pub fn installExitSignals(signals: []const std.posix.SIG) void {
    installHandler(signals, handle);
}

/// Like `installExitSignals`, for a surface whose model requests resume on its next launch, as `fx acp`'s
/// do: a signal first saves each request in flight as closed, on the closer thread, then ends the process
/// as `handle` does. Without the closer thread, it installs `handle` alone.
pub fn installClosingExitSignals(signals: []const std.posix.SIG) void {
    installHandler(signals, if (startCloser()) closeSignalHandler else handle);
}

/// The closer's pipe and the first signal it got. The handler writes one byte, so the closer reads
/// the signal outside signal context.
var close_pipe: [2]std.posix.fd_t = .{ -1, -1 };
var close_signal: std.atomic.Value(i32) = .init(0);
var closer_started = false;

/// Must remain async-signal-safe: one atomic exchange and one `write(2)`. A second signal while the
/// closer works is dropped, and the closer ends the process by the first.
fn closeSignalHandler(sig: std.posix.SIG) callconv(.c) void {
    if (close_signal.cmpxchgStrong(0, @intCast(@backingInt(sig)), .seq_cst, .seq_cst) != null) return;
    const byte = [1]u8{1};
    _ = std.c.write(close_pipe[1], &byte, 1);
}

fn closerMain() void {
    var byte: [1]u8 = undefined;
    while (true) {
        const read = std.c.read(close_pipe[0], &byte, 1);
        if (read == 1) break;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        return;
    }
    const sig: std.posix.SIG = @fromBackingInt(@intCast(close_signal.load(.seq_cst)));
    const saved = request_recovery.RequestRecovery.closeActive();
    debug_trace.logf("recovery", "event=closing signal={d} records_saved={d}", .{ close_signal.load(.seq_cst), saved });
    handle(sig);
}

/// Starts the closer once per process. False when it cannot run.
fn startCloser() bool {
    if (closer_started) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    close_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    const thread = std.Thread.spawn(.{}, closerMain, .{}) catch |err| {
        debug_trace.logf("recovery", "closer unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(close_pipe[0]);
        _ = std.c.close(close_pipe[1]);
        close_pipe = .{ -1, -1 };
        return false;
    };
    thread.detach();
    closer_started = true;
    return true;
}

fn installHandler(signals: []const std.posix.SIG, handler: std.posix.Sigaction.handler_fn) void {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (signals) |sig| {
        const slot = slotOf(sig);
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        if (current.handler.handler == std.posix.SIG.IGN) {
            previous[slot] = null;
            continue;
        }
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &action, &old);
        previous[slot] = old;
    }
}

/// Gives back the dispositions that `installExitSignals` replaced, for the same list. A signal the install
/// left alone is left alone. Call it only after an install.
pub fn restoreExitSignals(signals: []const std.posix.SIG) void {
    for (signals) |sig| {
        const slot = slotOf(sig);
        const old = previous[slot] orelse continue;
        std.posix.sigaction(sig, &old, null);
        previous[slot] = null;
    }
}

test "installExitSignals leaves a signal that starts ignored, and restoreExitSignals keeps it ignored" {
    const ignore_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (surface_signals) |sig| {
        var saved: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &ignore_action, &saved);
        defer std.posix.sigaction(sig, &saved, null);
        installExitSignals(&.{sig});
        var during: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &during);
        restoreExitSignals(&.{sig});
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &after);
        try std.testing.expect(during.handler.handler == std.posix.SIG.IGN);
        try std.testing.expect(after.handler.handler == std.posix.SIG.IGN);
    }
}

test "installExitSignals replaces a default signal, and restoreExitSignals gives the default back" {
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var saved: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, &default_action, &saved);
    defer std.posix.sigaction(std.posix.SIG.HUP, &saved, null);
    installExitSignals(&.{std.posix.SIG.HUP});
    var during: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, null, &during);
    restoreExitSignals(&.{std.posix.SIG.HUP});
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.HUP, null, &after);
    // `handler` is an untagged C union, so compare the handler pointer, the field the install sets.
    try std.testing.expect(during.handler.handler != std.posix.SIG.DFL);
    try std.testing.expect(after.handler.handler == std.posix.SIG.DFL);
}
