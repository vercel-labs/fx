//! The hook process groups fx has started and not yet reaped. They are in the
//! one list of the children fx started (`process_group`), each with the
//! runtime that started it, so a runtime's end stops only its own hooks and a
//! cancel stops the hooks of every runtime, never a child of fx's own.
//! Nothing here allocates, locks, or traces.

const std = @import("std");
const process_group = @import("../shared/process_group.zig");

/// The runtime that started a group. `newOwner` gives each runtime its own, and 0 belongs to none.
pub const Owner = process_group.Owner;

const owner_limit = process_group.owner_limit;

/// The counter `newOwner` takes from. It starts at 1, so no runtime gets 0.
var owner_counter: std.atomic.Value(u32) = .init(1);

/// Gives a runtime an owner that no other runtime in this process has. Never 0.
pub fn newOwner() Owner {
    while (true) {
        const owner = owner_counter.fetchAdd(1, .monotonic) % owner_limit;
        if (owner != 0) return owner;
    }
}

/// Stops every hook group, whatever runtime started it, and no child of fx's
/// own: for `fx ask`'s Ctrl+C, a cancel (`tests/tla/recovery/HeadlessClose.tla`
/// CancelScope). Signal-safe: it only loads atomics and calls `kill(2)`.
pub fn killAll() void {
    process_group.killTurnChildren();
}

/// Stops the hook groups that `owner` started, and no other child. It has
/// the same signal-safe constraints as `killAll`.
pub fn killOwned(owner: Owner) void {
    process_group.killOwned(owner);
}

fn spawnSleeper(io: std.Io, owner: Owner) !process_group.Spawned {
    return process_group.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }, .{ .owner = owner });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "killAll ends the group of a sleeping hook, which then reports a signal" {
    const io = std.testing.io;
    var spawned = try spawnSleeper(io, newOwner());
    defer process_group.release(spawned.slot);
    killAll();
    try expectEndedBy(io, &spawned.child, .KILL);
}

test "killOwned ends only the groups of its owner" {
    const io = std.testing.io;
    const owner_a = newOwner();
    const owner_b = newOwner();
    var a = try spawnSleeper(io, owner_a);
    defer process_group.release(a.slot);
    var b = try spawnSleeper(io, owner_b);
    defer process_group.release(b.slot);

    killOwned(owner_a);
    try expectEndedBy(io, &a.child, .KILL);
    // kill(2) sends SIGKILL before it returns, so had killOwned reached b, b would end by SIGKILL, not by
    // the SIGTERM sent now. The exit signal proves it without a wait on the clock.
    _ = std.c.kill(-b.child.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &b.child, .TERM);
}
