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
    /// How long to wait between signals. A wait whose slice is longer than
    /// this cannot finish a slice between two signals, so a storm faster than
    /// the slice shows a wait that restarts it.
    interval: u32 = interval_ms,
    /// How many signals to send. A wait that restarts its slice on each one is
    /// held until they stop, so a storm must outlast the wait's deadline.
    signals: u32 = max_signals,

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
        for (0..storm.signals) |_| {
            // Widened first: `u32 * comptime_int` is worked out in `u32`, which
            // overflows with an interval of 4 295 ms or more.
            io_mod.sleep(@as(u64, storm.interval) * std.time.ns_per_ms);
            if (storm.stop_flag.load(.seq_cst)) return;
            _ = std.c.pthread_kill(target, std.posix.SIG.USR1);
        }
    }
};

fn ignoreSignal(_: std.posix.SIG) callconv(.c) void {}

test "the wait between signals is worked out in u64, so a long interval does not overflow" {
    // `u32 * comptime_int` is worked out in `u32`: an interval of 4 295 ms is
    // past its largest value. The wait widens first.
    const narrow = @mulWithOverflow(@as(u32, 5_000), std.time.ns_per_ms);
    try std.testing.expect(narrow[1] != 0);
    try std.testing.expectEqual(@as(u64, 5_000_000_000), @as(u64, 5_000) * std.time.ns_per_ms);
    const widest = @as(u64, std.math.maxInt(u32)) * std.time.ns_per_ms;
    try std.testing.expect(widest > std.math.maxInt(u32));
}
