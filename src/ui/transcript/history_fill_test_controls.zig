//! A test control for holding resumed-history catch-up slices until an E2E
//! test writes a release file.
//!
//! With both `FX_TEST_GATEWAY_CHAT_URL` (an isolated test Gateway) and
//! `FX_TEST_HISTORY_FILL_RELEASE` (an absolute path) set, catch-up slices stay
//! paused while the release file is absent, for at most `max_hold_ms`, without
//! blocking the main loop or user input. Once the file exists, `release` is
//! called, or the deadline elapses, the hold disables itself permanently. Normal
//! runs perform no filesystem I/O. Unit-test builds and libfx leave it out.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("../../core/shared/io.zig");

const release_env_key = "FX_TEST_HISTORY_FILL_RELEASE";
const isolated_gateway_env_key = "FX_TEST_GATEWAY_CHAT_URL";
const max_hold_ms: i64 = 60_000;

pub const ReleaseReason = enum {
    release_file,
    timeout,
    exit,
};

/// Per-screen non-blocking gate for resumed-history catch-up slices.
pub const Hold = struct {
    state: State = .uninitialized,
    deadline_ms: i64 = 0,
    traced: bool = false,

    const State = enum {
        uninitialized,
        disabled,
        active,
    };

    /// Resolves env opt-in once at viewport init without filesystem I/O when
    /// unset.
    pub fn armFromEnv(self: *Hold) void {
        if (comptime build_options.libfx or builtin.is_test) {
            self.state = .disabled;
            return;
        }
        if (self.state != .uninitialized) return;
        _ = self.shouldHoldWith(
            io_mod.getenvAbsolutePath(release_env_key),
            hasIsolatedTestGateway(),
            io_mod.milliTimestamp(),
            pathExists,
        );
    }

    /// Pure read-only check for frame planning: true only while armed and
    /// unreleased.
    pub fn isHeld(self: *const Hold) bool {
        if (comptime build_options.libfx or builtin.is_test) return false;
        return self.state == .active;
    }

    /// Returns true once per active hold so callers trace entering the hold
    /// without emitting a duplicate trace line on every frame while held.
    pub fn claimHoldTrace(self: *Hold) bool {
        if (self.state != .active or self.traced) return false;
        self.traced = true;
        return true;
    }

    /// Checks whether an active hold has just been released (by the release
    /// file appearing or the deadline elapsing). Returns the release reason
    /// once on the `.active -> .disabled` transition so the caller can log it
    /// and request the next catch-up frame.
    pub fn pollReleased(self: *Hold) ?ReleaseReason {
        if (comptime build_options.libfx or builtin.is_test) return null;
        if (self.state == .uninitialized) self.armFromEnv();
        if (self.state != .active) return null;
        return self.pollReleasedWith(
            io_mod.getenvAbsolutePath(release_env_key),
            hasIsolatedTestGateway(),
            io_mod.milliTimestamp(),
            pathExists,
        );
    }

    /// Permanently disables this hold (for example, on interactive exit).
    /// Returns true once if an active hold was released.
    pub fn release(self: *Hold) bool {
        const was_active = self.state == .active;
        self.state = .disabled;
        return was_active;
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

    fn pollReleasedWith(
        self: *Hold,
        release_path: ?[]const u8,
        has_test_gateway: bool,
        now_ms: i64,
        existsFn: *const fn ([]const u8) bool,
    ) ?ReleaseReason {
        if (self.state != .active) return null;
        if (now_ms >= self.deadline_ms) {
            self.state = .disabled;
            return .timeout;
        }
        const path = if (has_test_gateway) release_path orelse {
            self.state = .disabled;
            return .release_file;
        } else {
            self.state = .disabled;
            return .release_file;
        };
        if (existsFn(path)) {
            self.state = .disabled;
            return .release_file;
        }
        return null;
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

test "a test build never reads environment or holds history fill" {
    var hold: Hold = .{};
    hold.armFromEnv();
    try std.testing.expect(!hold.isHeld());
    try std.testing.expectEqual(@as(?ReleaseReason, null), hold.pollReleased());
}

test "history fill hold disables without filesystem IO when env opt-in is absent" {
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
    try std.testing.expect(!no_path.claimHoldTrace());
    try std.testing.expectEqual(@as(usize, 0), Counter.calls);

    var no_gateway: Hold = .{};
    try std.testing.expect(!no_gateway.shouldHoldWith("/tmp/release", false, 1_000, Counter.exists));
    try std.testing.expect(!no_gateway.claimHoldTrace());
    try std.testing.expectEqual(@as(usize, 0), Counter.calls);
}

test "history fill hold stays active until release file appears and traces once" {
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

    var hold: Hold = .{};
    try std.testing.expect(!hold.claimHoldTrace());
    try std.testing.expect(hold.shouldHoldWith("/tmp/release", true, 1_000, Probe.exists));
    try std.testing.expect(hold.claimHoldTrace());
    try std.testing.expect(!hold.claimHoldTrace());
    try std.testing.expectEqual(@as(?ReleaseReason, null), hold.pollReleasedWith("/tmp/release", true, 1_100, Probe.exists));

    Probe.present = true;
    try std.testing.expectEqual(@as(?ReleaseReason, .release_file), hold.pollReleasedWith("/tmp/release", true, 1_200, Probe.exists));
    const calls_after = Probe.calls;

    // Subsequent polls report null with no further filesystem I/O.
    Probe.present = false;
    try std.testing.expectEqual(@as(?ReleaseReason, null), hold.pollReleasedWith("/tmp/release", true, 1_300, Probe.exists));
    try std.testing.expect(!hold.shouldHoldWith("/tmp/release", true, 1_400, Probe.exists));
    try std.testing.expect(!hold.release());
    try std.testing.expectEqual(calls_after, Probe.calls);
}

test "history fill hold releases permanently with timeout or exit reason" {
    const Never = struct {
        var calls: usize = 0;
        fn exists(_: []const u8) bool {
            calls += 1;
            return false;
        }
    };
    Never.calls = 0;

    var timed: Hold = .{};
    try std.testing.expect(timed.shouldHoldWith("/tmp/release", true, 10_000, Never.exists));
    try std.testing.expect(timed.shouldHoldWith("/tmp/release", true, 10_000 + max_hold_ms - 1, Never.exists));
    const before_expiry = Never.calls;
    try std.testing.expectEqual(@as(?ReleaseReason, .timeout), timed.pollReleasedWith("/tmp/release", true, 10_000 + max_hold_ms, Never.exists));
    try std.testing.expectEqual(before_expiry, Never.calls);
    try std.testing.expect(!timed.shouldHoldWith("/tmp/release", true, 10_000, Never.exists));

    var explicit: Hold = .{};
    try std.testing.expect(explicit.shouldHoldWith("/tmp/release", true, 1_000, Never.exists));
    try std.testing.expect(explicit.release());
    try std.testing.expect(!explicit.release());
    try std.testing.expect(!explicit.shouldHoldWith("/tmp/release", true, 1_001, Never.exists));
}
