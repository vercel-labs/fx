//! A pseudo-terminal for tests that need a real terminal descriptor, such as
//! hang-up, raw mode, and prompt tests in the terminal app, the CLI, and
//! sign-in.

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("io.zig");

pub const supports_test_pty = switch (builtin.target.os.tag) {
    .linux,
    .macos,
    .freebsd,
    .netbsd,
    .openbsd,
    => true,
    else => false,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;

pub const TestPty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,

    pub fn open() !TestPty {
        const flags = std.posix.O{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        };
        const flags_int: c_int = @bitCast(flags);
        const master_fd = posix_openpt(flags_int);
        if (master_fd < 0) return error.PtyUnavailable;
        errdefer closeTestFd(master_fd);

        if (grantpt(master_fd) != 0) return error.PtyUnavailable;
        if (unlockpt(master_fd) != 0) return error.PtyUnavailable;
        const slave_name = ptsname(master_fd) orelse return error.PtyUnavailable;
        const slave_fd = try std.posix.openatZ(std.posix.AT.FDCWD, slave_name, flags, 0);
        errdefer closeTestFd(slave_fd);

        return .{
            .master = master_fd,
            .slave = slave_fd,
        };
    }

    pub fn close(self: TestPty) void {
        closeTestFd(self.master);
        closeTestFd(self.slave);
    }

    /// Gives the terminal `rows` by `cols`, as a terminal emulator does.
    pub fn setSize(self: TestPty, rows: u16, cols: u16) !void {
        var size: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        if (std.c.ioctl(self.slave, set_window_size, &size) != 0) return error.PtyUnavailable;
    }
};

/// TIOCSWINSZ. Zig's `std.c.T` has no such member on macOS, so it is
/// spelled out there and on the BSDs, as `ioctl_set_window_size` in
/// `src/core/terminal/native_session.zig` does.
const set_window_size: c_int = switch (builtin.target.os.tag) {
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => @bitCast(@as(u32, 0x80087467)),
};

pub fn closeTestFd(fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(io_mod.getIo());
}

/// The size the terminal on `fd` has, read with TIOCGWINSZ.
fn windowSize(fd: std.posix.fd_t) !std.posix.winsize {
    var size: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const get_window_size: c_int = @intCast(std.c.T.IOCGWINSZ);
    if (std.c.ioctl(fd, get_window_size, &size) != 0) return error.PtyUnavailable;
    return size;
}

test "setSize gives the terminal each size it is asked for, again and at the bounds" {
    if (comptime !supports_test_pty) return error.SkipZigTest;
    const pty = TestPty.open() catch |err| switch (err) {
        error.PtyUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer pty.close();
    const sizes = [_][2]u16{ .{ 12, 80 }, .{ 12, 100 }, .{ 12, 80 }, .{ 1, 1 }, .{ 0, 0 }, .{ 65535, 65535 } };
    for (sizes) |want| {
        try pty.setSize(want[0], want[1]);
        const got = try windowSize(pty.slave);
        try std.testing.expectEqual(want[0], got.row);
        try std.testing.expectEqual(want[1], got.col);
    }
}

test "setSize on a descriptor that is no terminal fails with PtyUnavailable" {
    if (comptime !supports_test_pty) return error.SkipZigTest;
    const none: TestPty = .{ .master = -1, .slave = -1 };
    try std.testing.expectError(error.PtyUnavailable, none.setSize(12, 80));
}
