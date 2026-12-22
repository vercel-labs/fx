const std = @import("std");
const cursor_probe = @import("../terminal/cursor_probe.zig");

const Allocator = std.mem.Allocator;

/// Bounded FIFO of outstanding non-blocking external-clear cursor probes,
/// sharing its cap with `cursor_probe.Parser` (`RULES.md` R1.8, R2.1, R3.7).
const max_outstanding_probes: usize = cursor_probe.max_outstanding_probes;

pub const Runtime = struct {
    expected_rows: [max_outstanding_probes]u16 = @splat(0),
    head: u8 = 0,
    len: u8 = 0,
    probed_before_frame: bool = false,
    is_disabled: bool = false,
    late_response_pending: bool = false,

    pub fn deinit(_: *Runtime, _: Allocator) void {}

    pub fn active(self: Runtime) bool {
        return self.len > 0;
    }

    pub fn disabled(self: Runtime) bool {
        return self.is_disabled;
    }

    pub fn pendingCount(self: Runtime) usize {
        return self.len;
    }

    /// Whether a new probe can be written ahead of the next frame: disabled
    /// terminals stop asking, multiple bytes before one frame coalesce into
    /// one pre-frame probe, and pipelined probes stay bounded.
    pub fn canQueue(self: Runtime) bool {
        return !self.is_disabled and !self.probed_before_frame and self.len < max_outstanding_probes;
    }

    pub fn begin(self: *Runtime, expected_row: u16) void {
        std.debug.assert(self.len < max_outstanding_probes);
        std.debug.assert(expected_row > 0);
        const tail = (@as(usize, self.head) + self.len) % max_outstanding_probes;
        self.expected_rows[tail] = expected_row;
        self.len += 1;
        self.probed_before_frame = true;
        self.late_response_pending = false;
    }

    pub fn takeExpectedRow(self: *Runtime) u16 {
        std.debug.assert(self.len > 0);
        const row = self.expected_rows[self.head];
        self.head = @intCast((@as(usize, self.head) + 1) % max_outstanding_probes);
        self.len -= 1;
        if (self.len == 0) self.probed_before_frame = false;
        return row;
    }

    pub fn noteFrameCommitted(self: *Runtime) void {
        self.probed_before_frame = false;
    }

    pub fn settle(self: *Runtime) void {
        self.head = 0;
        self.len = 0;
        self.probed_before_frame = false;
    }

    pub fn disable(self: *Runtime, await_late_response: bool) void {
        self.head = 0;
        self.len = 0;
        self.probed_before_frame = false;
        self.is_disabled = true;
        self.late_response_pending = await_late_response;
    }

    pub fn awaitingLateResponse(self: Runtime) bool {
        return self.late_response_pending;
    }

    pub fn finishLateResponse(self: *Runtime) void {
        self.late_response_pending = false;
    }
};

test "native clear probe queues expected rows in FIFO order and coalesces before a frame" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    try std.testing.expect(runtime.canQueue());
    runtime.begin(17);
    try std.testing.expect(runtime.active());
    // Additional bytes in the same burst before the frame commits coalesce.
    try std.testing.expect(!runtime.canQueue());

    // Once the frame commits, the next key may queue a second pre-frame probe.
    runtime.noteFrameCommitted();
    try std.testing.expect(runtime.canQueue());
    runtime.begin(21);
    try std.testing.expectEqual(@as(usize, 2), runtime.pendingCount());

    try std.testing.expectEqual(@as(u16, 17), runtime.takeExpectedRow());
    try std.testing.expect(runtime.active());
    try std.testing.expectEqual(@as(u16, 21), runtime.takeExpectedRow());
    try std.testing.expect(!runtime.active());
    try std.testing.expect(runtime.canQueue());
}

test "native clear probe bounds pipelined probes" {
    var runtime = Runtime{};
    for (0..max_outstanding_probes) |i| {
        try std.testing.expect(runtime.canQueue());
        runtime.begin(@intCast(10 + i));
        runtime.noteFrameCommitted();
    }
    try std.testing.expect(!runtime.canQueue());
    try std.testing.expectEqual(max_outstanding_probes, runtime.pendingCount());

    for (0..max_outstanding_probes) |i| {
        try std.testing.expectEqual(@as(u16, @intCast(10 + i)), runtime.takeExpectedRow());
    }
    try std.testing.expect(!runtime.active());
    try std.testing.expect(runtime.canQueue());
}

test "native clear probe records disabled late-response window" {
    var runtime = Runtime{};

    try std.testing.expect(!runtime.disabled());
    try std.testing.expect(!runtime.awaitingLateResponse());

    runtime.begin(17);
    runtime.disable(true);
    try std.testing.expect(!runtime.active());
    try std.testing.expect(!runtime.canQueue());
    try std.testing.expect(runtime.disabled());
    try std.testing.expect(runtime.awaitingLateResponse());

    runtime.finishLateResponse();
    try std.testing.expect(!runtime.awaitingLateResponse());
}
