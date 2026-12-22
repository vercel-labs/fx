const std = @import("std");

const Allocator = std.mem.Allocator;

/// While the person is actively typing after a matching cursor check, fx does
/// not re-ask on every keystroke (`RULES.md` R2.1). An idle pause this long,
/// or any transcript/surface change, re-arms one non-blocking check on the
/// next printable key so an external clear (such as Cmd+K) is still caught.
const verified_idle_timeout_ms: i64 = 2_000;

pub const Runtime = struct {
    expected_terminal_row: u16 = 0,
    verified_at_ms: ?i64 = null,
    is_active: bool = false,
    is_disabled: bool = false,
    late_response_pending: bool = false,

    pub fn deinit(_: *Runtime, _: Allocator) void {}

    pub fn active(self: Runtime) bool {
        return self.is_active;
    }

    pub fn disabled(self: Runtime) bool {
        return self.is_disabled;
    }

    pub fn expectedRow(self: Runtime) u16 {
        std.debug.assert(self.is_active);
        return self.expected_terminal_row;
    }

    pub fn isVerified(self: Runtime, now_ms: i64) bool {
        const verified_ms = self.verified_at_ms orelse return false;
        return now_ms >= verified_ms and (now_ms - verified_ms) < verified_idle_timeout_ms;
    }

    pub fn markVerified(self: *Runtime, now_ms: i64) void {
        self.verified_at_ms = now_ms;
    }

    pub fn noteVerifiedActivity(self: *Runtime, now_ms: i64) void {
        if (self.isVerified(now_ms)) self.verified_at_ms = now_ms;
    }

    pub fn invalidateVerification(self: *Runtime) void {
        self.verified_at_ms = null;
    }

    pub fn begin(self: *Runtime, expected_row: u16) void {
        std.debug.assert(!self.is_active);
        std.debug.assert(expected_row > 0);
        self.expected_terminal_row = expected_row;
        self.is_active = true;
        self.late_response_pending = false;
    }

    pub fn settle(self: *Runtime) void {
        std.debug.assert(self.is_active);
        self.is_active = false;
        self.expected_terminal_row = 0;
    }

    pub fn disable(self: *Runtime, await_late_response: bool) void {
        self.is_active = false;
        self.expected_terminal_row = 0;
        self.verified_at_ms = null;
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

test "native clear probe tracks active expected row and settles without holding input" {
    var runtime = Runtime{};
    defer runtime.deinit(std.testing.allocator);

    runtime.begin(17);
    try std.testing.expect(runtime.active());
    try std.testing.expectEqual(@as(u16, 17), runtime.expectedRow());

    runtime.settle();
    try std.testing.expect(!runtime.active());
}

test "native clear probe remembers a matching row during active typing and re-arms after idle or invalidation" {
    var runtime = Runtime{};

    try std.testing.expect(!runtime.isVerified(100));
    runtime.markVerified(100);
    try std.testing.expect(runtime.isVerified(100));
    try std.testing.expect(runtime.isVerified(100 + verified_idle_timeout_ms - 1));

    // Continuous typing refreshes the window without re-asking.
    runtime.noteVerifiedActivity(100 + verified_idle_timeout_ms - 10);
    try std.testing.expect(runtime.isVerified(100 + verified_idle_timeout_ms + 500));

    // Idle past the window re-arms the check.
    try std.testing.expect(!runtime.isVerified(100 + verified_idle_timeout_ms * 2));

    // Explicit invalidation (turn output, reset, alt-screen) re-arms immediately.
    runtime.markVerified(5_000);
    try std.testing.expect(runtime.isVerified(5_010));
    runtime.invalidateVerification();
    try std.testing.expect(!runtime.isVerified(5_010));
}

test "native clear probe records disabled late-response window" {
    var runtime = Runtime{};

    try std.testing.expect(!runtime.disabled());
    try std.testing.expect(!runtime.awaitingLateResponse());

    runtime.begin(17);
    runtime.disable(true);
    try std.testing.expect(!runtime.active());
    try std.testing.expect(runtime.disabled());
    try std.testing.expect(runtime.awaitingLateResponse());

    runtime.finishLateResponse();
    try std.testing.expect(!runtime.awaitingLateResponse());
}
