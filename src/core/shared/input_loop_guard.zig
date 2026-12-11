//! Marks the thread that runs the TUI input loop. Work on that thread that
//! waits on something outside it, a network request, a child process, or
//! another thread, freezes typing and drawing until that answers (RULES.md
//! R2.1), so the doors such work goes through report it: the request door,
//! the process door, every await and cancel of a `std.Io` task or group
//! (`wrap`, on the `std.Io` that `io.zig` hands out), the joins of raw threads
//! that the input loop reaches, the MCP host's waits for its owner thread, and
//! the condition waits. With `FX_TEST_INPUT_LOOP_NETWORK_GUARD=1`, which the
//! terminal tests set, the report is a panic, so any test that reaches such
//! work fails.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const io_mod = @import("io.zig");

const strict_env = "FX_TEST_INPUT_LOOP_NETWORK_GUARD";

threadlocal var on_input_loop: bool = false;
threadlocal var finished_waits: u32 = 0;
threadlocal var reports_for_test: u32 = 0;

/// Marks the calling thread as the input loop until `leave`.
pub fn enter() void {
    on_input_loop = true;
}

pub fn leave() void {
    on_input_loop = false;
}

/// Reports work that is about to wait on something outside the calling
/// thread, such as a server, a child process, or another thread. `kind` names
/// the door it goes through. Work on any other thread passes silently, and so
/// does a wait inside `beginFinishedWait`.
pub fn noteBlockingWork(kind: []const u8) void {
    if (!on_input_loop or finished_waits > 0) return;
    if (comptime builtin.is_test) reports_for_test += 1;
    debug_trace.logf("input_loop", "blocking work on input loop kind={s}", .{kind});
    if (strict()) std.debug.panic("blocking work on the input loop: {s}", .{kind});
}

/// Starts a wait on work that the caller saw finish, such as a task whose
/// done flag it read. Such a wait returns at once, so it is not reported.
/// Call `end` right after that one wait.
pub fn beginFinishedWait() FinishedWait {
    finished_waits += 1;
    return .{};
}

pub const FinishedWait = struct {
    pub fn end(_: FinishedWait) void {
        finished_waits -= 1;
    }
};

fn strict() bool {
    const value = io_mod.getenv(strict_env) orelse return false;
    return std.mem.eql(u8, value, "1");
}

// Installed before threads start, like `net_connect.wrap`.
var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

/// `inner` with every await and cancel of a task or a group reported first:
/// each waits until that work ends on another thread. The vtable is process
/// storage, so every call must pass the same `inner` vtable.
pub fn wrap(inner: std.Io) std.Io {
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.await = awaitTask;
        wrapped_vtable.cancel = cancelTask;
        wrapped_vtable.groupAwait = awaitGroup;
        wrapped_vtable.groupCancel = cancelGroup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn awaitTask(userdata: ?*anyopaque, future: *std.Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    noteBlockingWork("task_await");
    wrapped_inner.?.await(userdata, future, result, alignment);
}

fn cancelTask(userdata: ?*anyopaque, future: *std.Io.AnyFuture, result: []u8, alignment: std.mem.Alignment) void {
    noteBlockingWork("task_cancel");
    wrapped_inner.?.cancel(userdata, future, result, alignment);
}

fn awaitGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) std.Io.Cancelable!void {
    noteBlockingWork("group_await");
    return wrapped_inner.?.groupAwait(userdata, group, token);
}

fn cancelGroup(userdata: ?*anyopaque, group: *std.Io.Group, token: *anyopaque) void {
    noteBlockingWork("group_cancel");
    wrapped_inner.?.groupCancel(userdata, group, token);
}

test "input loop guard marks only the thread that entered" {
    try std.testing.expect(!on_input_loop);
    enter();
    defer leave();
    try std.testing.expect(on_input_loop);

    const Probe = struct {
        fn run(seen: *bool) void {
            seen.* = on_input_loop;
        }
    };
    var worker_seen = true;
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&worker_seen});
    thread.join();
    try std.testing.expect(!worker_seen);
}

test "input loop guard passes work done off the input loop" {
    try std.testing.expect(!on_input_loop);
    const before = reports_for_test;
    noteBlockingWork("test");
    try std.testing.expectEqual(before, reports_for_test);
}

test "input loop guard reports each task and group wait on the input loop, but not one on finished work" {
    const io = io_mod.getIo();
    const Work = struct {
        fn run() void {}
    };
    enter();
    defer leave();
    const before = reports_for_test;

    var awaited = try io.concurrent(Work.run, .{});
    awaited.await(io);
    try std.testing.expectEqual(before + 1, reports_for_test);

    var cancelled = try io.concurrent(Work.run, .{});
    cancelled.cancel(io);
    try std.testing.expectEqual(before + 2, reports_for_test);

    var group: std.Io.Group = .init;
    try group.concurrent(io, Work.run, .{});
    try group.await(io);
    try std.testing.expectEqual(before + 3, reports_for_test);
    try group.concurrent(io, Work.run, .{});
    group.cancel(io);
    try std.testing.expectEqual(before + 4, reports_for_test);

    var finished = try io.concurrent(Work.run, .{});
    {
        const wait = beginFinishedWait();
        defer wait.end();
        finished.await(io);
    }
    try std.testing.expectEqual(before + 4, reports_for_test);
}

test "input loop guard passes task waits off the input loop" {
    const io = io_mod.getIo();
    const Work = struct {
        fn run() void {}
    };
    const before = reports_for_test;
    var future = try io.concurrent(Work.run, .{});
    future.await(io);
    try std.testing.expectEqual(before, reports_for_test);
}
