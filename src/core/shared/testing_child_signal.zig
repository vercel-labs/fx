//! Test-only: SIGCHLD ignored, as a parent that ignores it leaves fx.

const std = @import("std");

/// Ignores SIGCHLD until `restore`. The kernel may then collect each child
/// that exits from here on itself: Linux does, and macOS does only for an
/// ignore set in fx, not one fx inherited across exec.
pub const IgnoredChildSignal = struct {
    previous: std.posix.Sigaction,

    pub fn begin() IgnoredChildSignal {
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.CHLD, &ignore, &previous);
        return .{ .previous = previous };
    }

    pub fn restore(self: *const IgnoredChildSignal) void {
        std.posix.sigaction(std.posix.SIG.CHLD, &self.previous, null);
    }
};
