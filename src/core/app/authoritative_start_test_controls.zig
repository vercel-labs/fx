//! A test control for holding delivery of a tool call's `authoritative_started`
//! lifecycle event on the main TUI loop until a test writes a release file.
//!
//! With both `FX_TEST_GATEWAY_CHAT_URL` (an isolated test Gateway) and
//! `FX_TEST_AUTHORITATIVE_START_RELEASE` (an absolute path) set, the first
//! `authoritative_started` event stays retained in the worker queue while the
//! release file is absent, for at most `max_hold_ms`, without blocking the main
//! loop. Once the file exists or the deadline elapses, the hold disables itself
//! permanently for that `Hold` instance. Normal runs never perform filesystem
//! I/O. Only tests set the control, so test builds and libfx artifacts leave it
//! out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../shared/io.zig");

const release_env_key = "FX_TEST_AUTHORITATIVE_START_RELEASE";
const isolated_gateway_env_key = "FX_TEST_GATEWAY_CHAT_URL";
const max_hold_ms: i64 = 60_000;

/// Per-instance non-blocking gate for `.authoritative_started` event delivery.
pub const Hold = struct {
    state: State = .uninitialized,
    deadline_ms: i64 = 0,
    traced: bool = false,

    const State = enum {
        uninitialized,
        disabled,
        active,
    };

    /// Returns whether the main loop should retain `.authoritative_started` for
    /// a later tick. Resolves environment opt-in lazily once, performs no
    /// filesystem I/O unless enabled against an isolated test Gateway, and
    /// disables itself permanently once released or expired.
    pub fn shouldHold(self: *Hold) bool {
        if (comptime build_options.libfx or builtin.is_test) return false;
        if (self.state == .disabled) return false;
        return self.shouldHoldWith(
            io_mod.getenvAbsolutePath(release_env_key),
            hasIsolatedTestGateway(),
            io_mod.milliTimestamp(),
            pathExists,
        );
    }

    /// Returns true once per active hold so callers trace entering the hold
    /// without emitting a duplicate trace line on every poll while held.
    pub fn claimHoldTrace(self: *Hold) bool {
        if (self.state != .active or self.traced) return false;
        self.traced = true;
        return true;
    }

    fn shouldHoldWith(
        self: *Hold,
        release_path: ?[]const u8,
        has_test_gateway: bool,
        now_ms: i64,
        existsFn: *const fn ([]const u8) bool,
    ) bool {
        if (self.state == .disabled) return false;
        const path = if (has_test_gateway) release_path orelse {
            self.state = .disabled;
            return false;
        } else {
            self.state = .disabled;
            return false;
        };
        if (self.state == .uninitialized) {
            self.state = .active;
            self.deadline_ms = now_ms + max_hold_ms;
        }
        if (now_ms >= self.deadline_ms or existsFn(path)) {
            self.state = .disabled;
            return false;
        }
        return true;
    }
};

fn hasIsolatedTestGateway() bool {
    const url = io_mod.getenv(isolated_gateway_env_key) orelse return false;
    return url.len > 0;
}

fn pathExists(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

test "a test build never reads environment or holds authoritative start" {
    var hold: Hold = .{};
    try std.testing.expect(!hold.shouldHold());
}

test "hold disables without filesystem IO when release path or isolated gateway is absent" {
    const Counter = struct {
        var calls: usize = 0;
        fn exists(_: []const u8) bool {
            calls += 1;
            return false;
        }
    };
    Counter.calls = 0;

    var no_path: Hold = .{};
    try std.testing.expect(!no_path.shouldHoldWith(null, true, 1_000, Counter.exists));
    try std.testing.expectEqual(@as(usize, 0), Counter.calls);

    var no_gateway: Hold = .{};
    try std.testing.expect(!no_gateway.shouldHoldWith("/tmp/release", false, 1_000, Counter.exists));
    try std.testing.expectEqual(@as(usize, 0), Counter.calls);
}

test "hold retains until release file appears and stays disabled afterward" {
    const Probe = struct {
        var present: bool = false;
        var calls: usize = 0;
        fn exists(_: []const u8) bool {
            calls += 1;
            return present;
        }
    };
    Probe.present = false;
    Probe.calls = 0;

    var first: Hold = .{};
    var second: Hold = .{};
    try std.testing.expect(first.shouldHoldWith("/tmp/release", true, 1_000, Probe.exists));
    try std.testing.expect(second.shouldHoldWith("/tmp/release", true, 1_000, Probe.exists));

    Probe.present = true;
    try std.testing.expect(!first.shouldHoldWith("/tmp/release", true, 1_500, Probe.exists));
    const calls_after_release = Probe.calls;

    // Once released, the first instance stays disabled without further I/O,
    // while a separate instance still evaluates its own state independently.
    Probe.present = false;
    try std.testing.expect(!first.shouldHoldWith("/tmp/release", true, 2_000, Probe.exists));
    try std.testing.expectEqual(calls_after_release, Probe.calls);
    try std.testing.expect(second.shouldHoldWith("/tmp/release", true, 2_000, Probe.exists));
}

test "hold releases permanently once its deadline expires" {
    const Never = struct {
        var calls: usize = 0;
        fn exists(_: []const u8) bool {
            calls += 1;
            return false;
        }
    };
    Never.calls = 0;

    var hold: Hold = .{};
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 10_000, Never.exists));
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 10_000 + max_hold_ms - 1, Never.exists));
    const calls_before_expiry = Never.calls;
    try std.testing.expect(!hold.shouldHoldWith("/tmp/release", true, 10_000 + max_hold_ms, Never.exists));
    try std.testing.expectEqual(calls_before_expiry, Never.calls);
    try std.testing.expect(!hold.shouldHoldWith("/tmp/release", true, 10_000, Never.exists));
    try std.testing.expectEqual(calls_before_expiry, Never.calls);
}

test "claimHoldTrace returns true only once across repeated polls while held" {
    const Never = struct {
        fn exists(_: []const u8) bool {
            return false;
        }
    };

    var hold: Hold = .{};
    try std.testing.expect(!hold.claimHoldTrace());
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 1_000, Never.exists));
    try std.testing.expect(hold.claimHoldTrace());
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 1_010, Never.exists));
    try std.testing.expect(!hold.claimHoldTrace());
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 1_020, Never.exists));
    try std.testing.expect(!hold.claimHoldTrace());
    try std.testing.expect(!hold.shouldHoldWith("/tmp/release", true, 1_000 + max_hold_ms, Never.exists));
    try std.testing.expect(!hold.claimHoldTrace());
}
