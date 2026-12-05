//! The stop a close gives every command fx runs: a shell command in the
//! foreground or the background, and a runner launch. Each command counts
//! itself from before its spawn until its process is gone (`enter`,
//! `leave`), and the runner reads `requested` wherever it reads the
//! command's cancel. Once the close saved, the closer calls `stop`: every
//! command stops as a forced cancel stops it, through its own supervisor or
//! process group, and the closer waits for them (`waitGone`), within a
//! bound, before it ends fx (`tests/tla/recovery/HeadlessClose.tla` CloseStop).
//!
//! The closer does not kill the commands itself. A foreground supervisor is
//! a child subreaper, and on gVisor killing one that still has children ends
//! the whole sandbox; and only the supervisor knows a descendant that left
//! the command's process group.
//!
//! A command the close stopped returns nothing: its thread holds
//! (`holdIfStopped`) until the closer ends fx, so the log keeps the call
//! running, and the next launch tells the model the tool was running when fx
//! stopped and may have partly run (D28).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const close_latch = @import("../shared/close_latch.zig");

var stop_requested: std.atomic.Value(bool) = .init(false);
/// Commands from before their spawn until their process is gone.
var running: std.atomic.Value(u32) = .init(0);

const stop_poll_ms: u32 = 5;

/// Counts a command before it spawns. Once a close saved, the command never
/// starts: the thread holds until the closer ends fx. One that got past the
/// hold before the save is counted, so the close's stop reaches it; and
/// once the close stopped the commands it holds as `leave` does, and fails
/// only where nothing holds, as in a test.
pub fn enter() error{CancelledBeforeExecution}!void {
    close_latch.holdWhileClosing("command_start");
    _ = running.fetchAdd(1, .seq_cst);
    // After the count, so a `waitGone` either waits for this command or the
    // `stop` is seen here.
    if (stop_requested.load(.seq_cst)) {
        leave();
        return error.CancelledBeforeExecution;
    }
}

/// Ends the count once the command's process is gone, and holds the thread
/// when the close stopped the command, so its result is never saved.
pub fn leave() void {
    _ = running.fetchSub(1, .seq_cst);
    holdIfStopped();
}

/// Whether the close stopped the commands: a command reads it as a forced
/// cancel.
pub fn requested() bool {
    return stop_requested.load(.seq_cst);
}

/// For the closer, after its save: tells every command to stop, and no new
/// one starts. Returns at once; `waitGone` waits for them.
pub fn stop() void {
    stop_requested.store(true, .seq_cst);
}

/// Waits up to `wait_ms` for the commands that ran at the `stop` to be gone.
/// Returns how many still ran at the bound; the closer ends fx anyway, and
/// each one's supervisor stops it once fx is gone.
pub fn waitGone(wait_ms: u32) u32 {
    std.debug.assert(requested());
    var waited_ms: u32 = 0;
    while (running.load(.seq_cst) != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) {
        // Each command ends on its own thread and its last step holds, so
        // nothing signals its end; the closer looks at the count again
        // within its bound, as `process_group.stopAll` does.
        io_mod.sleep(@as(u64, stop_poll_ms) * std.time.ns_per_ms);
    }
    const left = running.load(.seq_cst);
    debug_trace.logf("app", "event=close_commands_stopped left={d} waited_ms={d}", .{ left, waited_ms });
    return left;
}

fn holdIfStopped() void {
    if (!stop_requested.load(.seq_cst)) return;
    close_latch.holdWhileClosing("command_stopped");
}

/// Test-only: lets commands start again after a test that stopped them.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    stop_requested.store(false, .seq_cst);
}

/// Test-only: how many commands are counted now.
pub fn runningForTest() u32 {
    if (comptime !builtin.is_test) @compileError("runningForTest is test-only");
    return running.load(.seq_cst);
}

test "no command starts once the close stopped the commands" {
    resetForTest();
    defer resetForTest();
    try enter();
    try std.testing.expect(!requested());
    leave();
    stop();
    try std.testing.expectEqual(@as(u32, 0), waitGone(0));
    try std.testing.expect(requested());
    try std.testing.expectError(error.CancelledBeforeExecution, enter());
    try std.testing.expectEqual(@as(u32, 0), runningForTest());
}

test "waitGone waits for a running command to be gone, within its bound" {
    resetForTest();
    defer resetForTest();
    try enter();
    // Nothing ends the command, so the wait takes its whole bound.
    stop();
    try std.testing.expectEqual(@as(u32, 1), waitGone(20));
    leave();
    try std.testing.expectEqual(@as(u32, 0), runningForTest());

    resetForTest();
    try enter();
    const Command = struct {
        fn run() void {
            // The command sees the stop and is gone. A failed yield only
            // makes this wait look again sooner.
            while (!requested()) std.Thread.yield() catch {};
            leave();
        }
    };
    const thread = try std.Thread.spawn(.{}, Command.run, .{});
    defer thread.join();
    stop();
    try std.testing.expectEqual(@as(u32, 0), waitGone(60_000));
}

test "a command the close stopped holds once its process is gone" {
    resetForTest();
    close_latch.resetForTest();
    defer resetForTest();
    defer close_latch.resetForTest();
    try enter();
    close_latch.close();
    const Command = struct {
        returned: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            // A failed yield only makes this wait look again sooner.
            while (!requested()) std.Thread.yield() catch {};
            leave();
            self.returned.store(true, .seq_cst);
        }
    };
    var command = Command{};
    const thread = try std.Thread.spawn(.{}, Command.run, .{&command});
    stop();
    try std.testing.expectEqual(@as(u32, 0), waitGone(60_000));
    // A failed yield only makes this wait look again sooner.
    while (close_latch.heldForTest() == 0) std.Thread.yield() catch {};
    const returned_while_closing = command.returned.load(.seq_cst);
    close_latch.resetForTest();
    thread.join();
    try std.testing.expect(!returned_while_closing);
}
