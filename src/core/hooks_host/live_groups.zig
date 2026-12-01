//! The hook process groups fx has started and not yet reaped, each with the runtime that started it. A signal
//! handler reads the slots to stop them, so the slots are atomics, and nothing here allocates, locks, or traces.

const std = @import("std");

/// The most hook process groups alive at once in this process. The size is a bound, not a measured
/// peak: a turn runs its hooks one at a time, and detached runs stop at 8 (`max_detached_runs`). A
/// fixed size lets a signal handler read the registry without allocating. Past it, a hook does not start.
pub const max_live_groups = 64;

/// The runtime that started a group. `newOwner` gives each runtime its own, and 0 belongs to none.
pub const Owner = u32;

/// A registered group: the slot it sits in, and the value it holds. The value packs the group's owner and its
/// group id, which is its leader's pid. `remove` frees the slot only while it still holds this value.
pub const Slot = struct {
    index: usize,
    value: u64,
};

/// 0 means free. A slot holds an owner and a group id from `add` until `remove`. Both share one word, so a
/// signal handler never reads the pid of one group with the owner of another.
var slots: [max_live_groups]std.atomic.Value(u64) = @splat(.init(0));

/// The counter `newOwner` takes from. It starts at 1, so no runtime gets 0.
var owner_counter: std.atomic.Value(u32) = .init(1);

/// Gives a runtime an owner that no other runtime in this process has. Never 0.
pub fn newOwner() Owner {
    const first = owner_counter.fetchAdd(1, .monotonic);
    if (first != 0) return first;
    return owner_counter.fetchAdd(1, .monotonic);
}

/// The owner in the high 32 bits and the group id in the low 32. A group id is always positive, so a packed
/// value is never 0, whatever the owner.
fn pack(owner: Owner, pid: std.posix.pid_t) u64 {
    return (@as(u64, owner) << 32) | @as(u32, @bitCast(pid));
}

fn ownerOf(value: u64) Owner {
    return @intCast(value >> 32);
}

fn pidOf(value: u64) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

/// Records a started group in a free slot, under `owner`. Fails when every slot is in use; the caller then does
/// not run the hook.
pub fn add(pid: std.posix.pid_t, owner: Owner) error{TooManyGroups}!Slot {
    std.debug.assert(pid > 0);
    const value = pack(owner, pid);
    for (&slots, 0..) |*slot, index| {
        if (slot.cmpxchgStrong(0, value, .acq_rel, .acquire) == null) return .{ .index = index, .value = value };
    }
    return error.TooManyGroups;
}

/// Whether any slot is free. A hint only: `add` makes the decision.
pub fn hasRoom() bool {
    for (&slots) |*slot| {
        if (slot.load(.acquire) == 0) return true;
    }
    return false;
}

/// Frees a slot. A slot that is already free stays free, so a second call does nothing.
pub fn remove(slot: Slot) void {
    _ = slots[slot.index].cmpxchgStrong(slot.value, 0, .acq_rel, .acquire);
}

/// Sends SIGKILL to every registered group, whatever its owner. It only loads atomics and calls `kill(2)`, the one
/// thing a signal handler may do: no allocation, no lock, and no trace. A group that has already ended is skipped
/// by the kernel.
pub fn killAll() void {
    for (&slots) |*slot| killSlot(slot.load(.acquire));
}

/// Sends SIGKILL to the groups that `owner` started, and to no other group. It has the same signal-safe
/// constraints as `killAll`.
pub fn killOwned(owner: Owner) void {
    for (&slots) |*slot| {
        const value = slot.load(.acquire);
        if (value != 0 and ownerOf(value) == owner) killSlot(value);
    }
}

fn killSlot(value: u64) void {
    if (value == 0) return;
    _ = std.c.kill(-pidOf(value), std.c.SIG.KILL);
}

/// How many slots hold a group. For tests.
pub fn liveCount() usize {
    var count: usize = 0;
    for (&slots) |*slot| {
        if (slot.load(.acquire) != 0) count += 1;
    }
    return count;
}

/// A pid no process has. Tests that fill the registry use it, and no test signals it.
const fake_pid: std.posix.pid_t = 0x7ffffff0;

test "add takes a free slot, remove gives it back, and a second remove does nothing" {
    const before = liveCount();
    const slot = try add(fake_pid, newOwner());
    try std.testing.expectEqual(before + 1, liveCount());
    remove(slot);
    try std.testing.expectEqual(before, liveCount());
    remove(slot);
    try std.testing.expectEqual(before, liveCount());
}

test "a full registry refuses another group, and the test frees the slots it took" {
    const before = liveCount();
    var taken: [max_live_groups]Slot = undefined;
    var count: usize = 0;
    defer for (taken[0..count]) |slot| remove(slot);
    while (count < max_live_groups - before) : (count += 1) {
        taken[count] = try add(fake_pid, newOwner());
    }
    try std.testing.expect(!hasRoom());
    try std.testing.expectError(error.TooManyGroups, add(fake_pid, newOwner()));
    try std.testing.expectEqual(max_live_groups, liveCount());
}

test "killAll ends the group of a sleeping child, which then reports a signal" {
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const slot = try add(child.id.?, newOwner());
    defer remove(slot);
    killAll();
    const term = try child.wait(io);
    switch (term) {
        .signal => |signal| try std.testing.expectEqual(std.posix.SIG.KILL, signal),
        else => return error.ChildNotSignaled,
    }
}

fn spawnSleeper(io: std.Io) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 30" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
}

fn expectEndedBy(io: std.Io, child: *std.process.Child, expected: std.posix.SIG) !void {
    switch (try child.wait(io)) {
        .signal => |signal| try std.testing.expectEqual(expected, signal),
        else => return error.ChildNotSignaled,
    }
}

test "killOwned ends only the groups of its owner" {
    const io = std.testing.io;
    const owner_a = newOwner();
    const owner_b = newOwner();
    var child_a = try spawnSleeper(io);
    const slot_a = try add(child_a.id.?, owner_a);
    defer remove(slot_a);
    var child_b = try spawnSleeper(io);
    const slot_b = try add(child_b.id.?, owner_b);
    defer remove(slot_b);

    killOwned(owner_a);
    try expectEndedBy(io, &child_a, .KILL);
    // kill(2) sends SIGKILL before it returns, so had killOwned reached b, b would end by SIGKILL, not by
    // the SIGTERM sent now. The exit signal proves it without a wait on the clock.
    _ = std.c.kill(-child_b.id.?, std.c.SIG.TERM);
    try expectEndedBy(io, &child_b, .TERM);
}
