//! Bounded, always-on breadcrumbs of the stop keys the person pressed in the
//! composer while fx worked, for the user-initiated /trace report: which key,
//! what it stopped, and whose turn. A turn a key stopped ends like any other
//! cancelled turn in the network and tool records, so these name the key.
//! Any other stop, such as a key on a prompt or a wait card, has no record
//! here. They hold no key bytes and no typed text.
const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const ring_capacity = 16;

/// The key that asked fx to stop its active work.
const Key = enum {
    ctrl_c,
    /// A second Esc inside the interrupt window after the first.
    esc_esc,
    /// One Esc while a request that failed waits for the person.
    esc,
};

/// What the key stopped: `nothing` when the work had already ended.
pub const Stopped = enum {
    nothing,
    turn,
    compaction,
    provider_preparation,
    hook,
    skills_install,
};

pub const Press = struct {
    key: Key,
    /// For `esc_esc`, the time from the first Esc to the second.
    esc_gap_ms: ?u32 = null,
};

pub const Stop = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    key: Key = .ctrl_c,
    esc_gap_ms: ?u32 = null,
    stopped: Stopped = .nothing,
    /// The turn the key stopped, or 0 when it stopped no turn.
    turn_id: u64 = 0,
    /// The subagent whose screen took the key, or 0 for an instance's own.
    subagent_id: u64 = 0,
    /// The chat whose screen took the key (`diagnostics.openChat`); 0 when
    /// the caller named none.
    chat: u64 = 0,
};

const Ring = struct {
    stops: [ring_capacity]Stop = std.mem.zeroes([ring_capacity]Stop),
    head: usize = 0,
    stored: usize = 0,
    total: u64 = 0,

    fn append(self: *Ring, stop: Stop) void {
        self.total +|= 1;
        self.stops[self.head] = stop;
        self.stops[self.head].sequence = self.total;
        self.head = (self.head + 1) % ring_capacity;
        self.stored = @min(self.stored + 1, ring_capacity);
    }

    fn snapshot(self: *const Ring, out: []Stop) usize {
        const count = @min(self.stored, out.len);
        for (out[0..count], 0..) |*stop, index| {
            stop.* = self.stops[(self.head + ring_capacity - count + index) % ring_capacity];
        }
        return count;
    }
};

var mutex: std.Io.Mutex = .init;
// Zero-initialized storage stays in .bss; unused slots are never read.
var ring: Ring = std.mem.zeroes(Ring);

/// Keeps `stop` with the time now; its `sequence` counts every stop key this
/// session.
pub fn record(stop: Stop) void {
    var kept = stop;
    kept.timestamp_ms = io_mod.milliTimestamp();
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.append(kept);
}

/// Copies the newest kept stops into `out`, oldest first.
pub fn snapshot(out: []Stop) usize {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.snapshot(out);
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring = .{};
}

test "stop keys keep the newest in order with what each stopped, and reset" {
    resetForTest();
    defer resetForTest();
    record(.{ .key = .esc_esc, .esc_gap_ms = 180, .stopped = .turn, .turn_id = 4, .chat = 1 });
    record(.{ .key = .ctrl_c, .stopped = .nothing, .subagent_id = 2, .chat = 1 });
    var stops: [ring_capacity]Stop = undefined;
    try std.testing.expectEqual(@as(usize, 2), snapshot(&stops));
    try std.testing.expectEqual(Key.esc_esc, stops[0].key);
    try std.testing.expectEqual(@as(?u32, 180), stops[0].esc_gap_ms);
    try std.testing.expectEqual(Stopped.turn, stops[0].stopped);
    try std.testing.expectEqual(@as(u64, 4), stops[0].turn_id);
    try std.testing.expectEqual(@as(u64, 1), stops[0].sequence);
    try std.testing.expect(stops[0].timestamp_ms > 0);
    try std.testing.expectEqual(Key.ctrl_c, stops[1].key);
    try std.testing.expectEqual(@as(?u32, null), stops[1].esc_gap_ms);
    try std.testing.expectEqual(@as(u64, 2), stops[1].subagent_id);

    for (0..ring_capacity) |index| record(.{ .key = .esc, .stopped = .turn, .turn_id = 10 + index });
    try std.testing.expectEqual(ring_capacity, snapshot(&stops));
    try std.testing.expectEqual(@as(u64, 3), stops[0].sequence);
    try std.testing.expectEqual(@as(u64, ring_capacity + 2), stops[ring_capacity - 1].sequence);

    resetForTest();
    try std.testing.expectEqual(@as(usize, 0), snapshot(&stops));
    record(.{ .key = .ctrl_c });
    try std.testing.expectEqual(@as(usize, 1), snapshot(&stops));
    try std.testing.expectEqual(@as(u64, 1), stops[0].sequence);
}
