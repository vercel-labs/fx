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
};

pub fn closeTestFd(fd: std.posix.fd_t) void {
    (std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }).close(io_mod.getIo());
}

/// Whether the kernel sets PENDIN on its own. The BSD tty code, XNU's
/// included, sets PENDIN when a mode change turns ICANON on, so the input
/// already typed is retyped into the line, and clears it at the next read
/// (`ttsetattr` in `bsd/kern/tty.c`). A mode read back after such a change can
/// carry that bit though the caller never set it. Linux never sets PENDIN so.
const kernel_sets_pendin = builtin.target.os.tag.isBSD();

/// Fails unless `after` is the terminal mode `before` was, field by field.
/// The failure shows every field that differs, before and after. Only
/// PENDIN, which the kernel owns where `kernel_sets_pendin`, is left out;
/// every other bit must match.
pub fn expectSameMode(before: std.posix.termios, after: std.posix.termios) !void {
    var expected = before;
    var actual = after;
    if (kernel_sets_pendin) {
        expected.lflag.PENDIN = false;
        actual.lflag.PENDIN = false;
    }
    var buffer: [4096]u8 = undefined;
    var differences: std.Io.Writer = .fixed(&buffer);
    const mode_info = @typeInfo(std.posix.termios).@"struct";
    inline for (mode_info.field_names, mode_info.field_types) |name, Field| {
        const was = @field(expected, name);
        const now = @field(actual, name);
        switch (@typeInfo(Field)) {
            .array => for (was, now, 0..) |was_slot, now_slot, slot| {
                if (was_slot == now_slot) continue;
                noteDifference(&differences, "{s}[{d}]: before {d}, after {d}\n", .{ name, slot, was_slot, now_slot });
            },
            .@"struct" => |flags_info| inline for (flags_info.field_names) |flag| {
                const was_flag = @field(was, flag);
                const now_flag = @field(now, flag);
                if (!std.meta.eql(was_flag, now_flag)) {
                    noteDifference(&differences, "{s}.{s}: before {any}, after {any}\n", .{ name, flag, was_flag, now_flag });
                }
            },
            else => if (!std.meta.eql(was, now)) {
                noteDifference(&differences, "{s}: before {any}, after {any}\n", .{ name, was, now });
            },
        }
    }
    try std.testing.expectEqualStrings("", differences.buffered());
}

fn noteDifference(differences: *std.Io.Writer, comptime format: []const u8, args: anytype) void {
    // A full buffer cuts the list short; what it already holds still fails the compare.
    differences.print(format, args) catch {};
}

test "the mode compare names each field that differs and leaves out only the kernel's PENDIN" {
    if (!supports_test_pty) return error.SkipZigTest;
    const pty = try TestPty.open();
    defer pty.close();
    const found = try io_mod.tcgetattr(pty.slave);
    try expectSameMode(found, found);

    var pending = found;
    pending.lflag.PENDIN = !found.lflag.PENDIN;
    if (kernel_sets_pendin) {
        try expectSameMode(found, pending);
    } else {
        try std.testing.expectError(error.TestExpectedEqual, expectSameMode(found, pending));
    }

    var echo_off = found;
    echo_off.lflag.ECHO = !found.lflag.ECHO;
    try std.testing.expectError(error.TestExpectedEqual, expectSameMode(found, echo_off));
    var other_slot = found;
    other_slot.cc[0] +%= 1;
    try std.testing.expectError(error.TestExpectedEqual, expectSameMode(found, other_slot));
}
