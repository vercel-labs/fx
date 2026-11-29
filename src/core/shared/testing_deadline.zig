//! Runs a call that may block, such as opening a named pipe, on its own thread
//! and waits for it with a deadline. A regression that blocks then fails the
//! test instead of hanging the whole test run.

const std = @import("std");
const io_mod = @import("io.zig");

/// How long `callWithin` waits before it reports the call as blocked.
pub const deadline_ms: i64 = 5_000;

const poll_ns: u64 = std.time.ns_per_ms;

/// Calls `func(args...)` on a thread. Returns its result, or null when it has
/// not returned within `deadline_ms`. A call that stays blocked cannot be
/// interrupted, so its thread is detached and its task is left allocated on
/// purpose: the call may still touch them.
pub fn callWithin(comptime Result: type, comptime func: anytype, args: anytype) !?Result {
    const Task = struct {
        args: @TypeOf(args),
        result: Result = undefined,
        done: std.atomic.Value(bool) = .init(false),

        fn run(task: *@This()) void {
            task.result = @call(.auto, func, task.args);
            task.done.store(true, .release);
        }
    };
    const task = try std.heap.page_allocator.create(Task);
    task.* = .{ .args = args };
    const thread = try std.Thread.spawn(.{}, Task.run, .{task});
    const give_up_at = io_mod.milliTimestamp() + deadline_ms;
    while (!task.done.load(.acquire)) {
        if (io_mod.milliTimestamp() >= give_up_at) {
            thread.detach();
            return null;
        }
        io_mod.sleep(poll_ns);
    }
    thread.join();
    const result = task.result;
    std.heap.page_allocator.destroy(task);
    return result;
}

test "callWithin returns the result of a call that finishes" {
    const add = struct {
        fn run(a: u32, b: u32) u32 {
            return a + b;
        }
    }.run;
    try std.testing.expectEqual(@as(?u32, 7), try callWithin(u32, add, .{ 3, 4 }));
}
