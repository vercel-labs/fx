//! Test-only: a stream of SIGUSR1 at one thread, as terminal resizes send
//! SIGWINCH, so a test can show that a wait keeps its deadline while signals
//! interrupt it. `std.posix.poll` restarts its full timeout after each
//! signal, so a wait built on it outlives the storm.

const std = @import("std");
const io_mod = @import("io.zig");

pub const interval_ms = 50;
pub const max_signals = 80;

pub const Storm = struct {
    old_action: std.posix.Sigaction = undefined,
    stop_flag: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    /// Installs a no-op SIGUSR1 handler without SA_RESTART and starts
    /// signalling the calling thread every `interval_ms`, at most
    /// `max_signals` times. It signals the thread, not the process, so the
    /// signal reaches the thread that waits. `storm` must not move until
    /// `stop`.
    pub fn start(storm: *Storm) !void {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = ignoreSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.USR1, &action, &storm.old_action);
        errdefer std.posix.sigaction(.USR1, &storm.old_action, null);
        storm.thread = try std.Thread.spawn(.{}, run, .{ storm, std.c.pthread_self() });
    }

    /// Ends the stream and joins its thread before the old handler comes
    /// back, so no signal meets the old handler.
    pub fn stop(storm: *Storm) void {
        storm.stop_flag.store(true, .seq_cst);
        storm.thread.join();
        std.posix.sigaction(.USR1, &storm.old_action, null);
    }

    fn run(storm: *Storm, target: std.c.pthread_t) void {
        for (0..max_signals) |_| {
            io_mod.sleep(interval_ms * std.time.ns_per_ms);
            if (storm.stop_flag.load(.seq_cst)) return;
            _ = std.c.pthread_kill(target, std.posix.SIG.USR1);
        }
    }
};

fn ignoreSignal(_: std.posix.SIG) callconv(.c) void {}
