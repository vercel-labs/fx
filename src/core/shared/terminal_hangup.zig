//! Whether a terminal hung up: a read or write error, end of input, or a
//! poll that shows the terminal closed, was revoked, or lost fx's process
//! group from the foreground (`tests/tla/terminal_hangup/TerminalHangup.tla`
//! and `tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`). The terminal app,
//! the CLI commands, sign-in, and MCP prompts ask it, so it imports nothing
//! from the screen.

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("io.zig");

/// Bounded re-poll delay when `EIO` surfaces before `POLLHUP`/`POLLNVAL`.
pub const hangup_sign_wait_ms: i32 = 5;

extern "c" fn tcgetpgrp(fd: std.posix.fd_t) std.posix.pid_t;
extern "c" fn getpgrp() std.posix.pid_t;

var null_device_mutex: std.Io.Mutex = .init;
var null_device_read = false;
var null_device: ?u64 = null;

/// The device number of /dev/null, read once and kept. Null when it cannot be read.
fn nullDevice() ?u64 {
    const zio = io_mod.getIo();
    null_device_mutex.lockUncancelable(zio);
    defer null_device_mutex.unlock(zio);
    if (!null_device_read) {
        null_device_read = true;
        null_device = pathDeviceNumber("/dev/null");
    }
    return null_device;
}

/// /dev/null is an open character device that macOS poll reports as POLLNVAL,
/// and it never hangs up. Its device number tells it apart from a terminal: an
/// inode number repeats across file systems, so a pty can share /dev/null's.
pub fn isNullDevice(fd: std.posix.fd_t) bool {
    const null_number = nullDevice() orelse return false;
    const fd_number = fdDeviceNumber(fd) orelse return false;
    return fd_number == null_number;
}

/// The device number of an open descriptor. Zig's std has no libc stat
/// structure on Linux, so Linux asks statx for the device numbers.
fn fdDeviceNumber(fd: std.posix.fd_t) ?u64 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        const flags = std.os.linux.AT.EMPTY_PATH;
        if (std.os.linux.errno(std.os.linux.statx(fd, "", flags, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return linuxDeviceNumber(buf.rdev_major, buf.rdev_minor);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.fstat(fd, &st) != 0) return null;
    return @as(u32, @bitCast(st.rdev));
}

/// The device number of a path, followed through symbolic links.
fn pathDeviceNumber(path: [*:0]const u8) ?u64 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        if (std.os.linux.errno(std.os.linux.statx(std.os.linux.AT.FDCWD, path, 0, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return linuxDeviceNumber(buf.rdev_major, buf.rdev_minor);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.stat(path, &st) != 0) return null;
    return @as(u32, @bitCast(st.rdev));
}

fn linuxDeviceNumber(major: u32, minor: u32) u64 {
    return (@as(u64, major) << 32) | minor;
}

/// The file mode (`st_mode`) of an open descriptor, from a raw stat. Zig's
/// `File.stat` panics on a revoked descriptor's EBADF in Debug, so this reports
/// a failed stat as null instead.
fn fdMode(fd: std.posix.fd_t) ?u32 {
    if (comptime builtin.target.os.tag == .linux) {
        var buf = std.mem.zeroes(std.os.linux.Statx);
        const flags = std.os.linux.AT.EMPTY_PATH;
        if (std.os.linux.errno(std.os.linux.statx(fd, "", flags, std.os.linux.STATX.BASIC_STATS, &buf)) != .SUCCESS) return null;
        return @as(u32, buf.mode);
    }
    var st = std.mem.zeroes(std.c.Stat);
    if (std.c.fstat(fd, &st) != 0) return null;
    return @as(u32, st.mode);
}

const file_type_mask: u32 = 0o170000;
const character_device_type: u32 = 0o020000;

/// Whether a file mode (`st_mode`) is a character device, the file type that
/// terminals and /dev/null share.
fn isCharacterDeviceMode(mode: u32) bool {
    return mode & file_type_mask == character_device_type;
}

/// Whether `fd` is a terminal now. A descriptor that stopped being one fails isatty.
fn fdIsTerminal(fd: std.posix.fd_t) bool {
    return std.c.isatty(fd) != 0;
}

/// Whether `err` on terminal `fd` happened because the terminal hung up, was
/// revoked, or no longer has fx's process group in the foreground
/// (`tests/tla/terminal_hangup/TerminalHangup.tla` `GoneIsQuiet`).
pub fn terminalGone(fd: std.posix.fd_t, err: anyerror) bool {
    if (err != error.InputOutput) return false;
    return goneCheck(fd, true);
}

/// Whether `fd` hung up, as `terminalGone` decides, for input that ended or
/// polled a hang-up with no read error. Such input is not an EIO, so a
/// descriptor that is not a terminal is not gone from it alone.
fn goneCheck(fd: std.posix.fd_t, eio_failure: bool) bool {
    if (comptime builtin.target.os.tag == .wasi) return false;
    // A descriptor that cannot be stat'ed is closed or revoked, so no terminal is left to hang up.
    const mode = fdMode(fd) orelse return true;
    var seen: Gathered = .{ .character_device = isCharacterDeviceMode(mode), .eio_failure = eio_failure };
    while (true) {
        switch (goneStep(seen)) {
            .gone => return true,
            .not_gone => return false,
            .need_null_device => seen.null_device = isNullDevice(fd),
            .need_first_poll => seen.hangup_at_first_poll = pollGoneFlags(fd) catch return false,
            .need_foreground => seen.foreign_foreground = foreignForeground(fd),
            .need_still_terminal => seen.still_terminal = fdIsTerminal(fd),
            .check_again => {
                // Error path only: teardown can raise EIO before POLLHUP/POLLNVAL appears (`tests/tla/terminal_hangup/TerminalHangup.tla` `GoneIsQuiet`).
                io_mod.sleep(@as(u64, @intCast(hangup_sign_wait_ms)) * std.time.ns_per_ms);
                seen.hangup_at_second_poll = pollGoneFlags(fd) catch return false;
            },
        }
    }
}

/// The poll flags that mean the terminal hung up, was revoked, or was invalidated.
const gone_poll_flags = std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;

/// Whether a `POLL.OUT` poll of `fd` shows a hang-up, an error, or an invalid descriptor.
/// macOS XNU poll with events=0 reports no flags on a closed pty; POLL.OUT surfaces POLLHUP and POLLNVAL.
fn pollGoneFlags(fd: std.posix.fd_t) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
    _ = try std.posix.poll(&fds, 0);
    return (fds[0].revents & gone_poll_flags) != 0;
}

/// Whether another process group holds the terminal's foreground.
fn foreignForeground(fd: std.posix.fd_t) bool {
    const fg_pgid = tcgetpgrp(fd);
    return fg_pgid > 0 and fg_pgid != getpgrp();
}

/// Whether terminal `fd` hung up when a read hit EOF (`0`) or `poll` reported
/// `POLLHUP`/`POLLERR`/`POLLNVAL` (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
pub fn terminalInputGone(fd: std.posix.fd_t) bool {
    return goneCheck(fd, false);
}

/// Fails with `NotATerminal` when `in_fd` or `out_fd` is not a terminal, so
/// the caller can fall back, or with `TerminalHungUp` when either was one
/// that hung up, so the run ends quietly (`tests/tla/cli_hangup/CliHangup.tla`
/// `GoneIsQuiet`). A hang-up on either descriptor wins. Linux reports a pty
/// whose other side closed as not a terminal, so Linux probes the side that is
/// not one. Other systems, such as macOS, still call that pty a terminal, and
/// their poll reports devices such as `/dev/zero` gone, so they poll only the
/// side that is still a terminal, once and without a wait. A live terminal
/// answers that poll at once, and two live terminals are never probed.
pub fn requireTerminals(in_fd: std.posix.fd_t, out_fd: std.posix.fd_t) error{ NotATerminal, TerminalHungUp }!void {
    const in_is_terminal = fdIsTerminal(in_fd);
    const out_is_terminal = fdIsTerminal(out_fd);
    if (in_is_terminal and out_is_terminal) return;
    if (comptime builtin.target.os.tag == .linux) {
        if (!in_is_terminal and terminalHungUp(in_fd)) return error.TerminalHungUp;
        if (!out_is_terminal and terminalHungUp(out_fd)) return error.TerminalHungUp;
    } else if (comptime builtin.target.os.tag != .wasi) {
        if (in_is_terminal and (pollGoneFlags(in_fd) catch false)) return error.TerminalHungUp;
        if (out_is_terminal and (pollGoneFlags(out_fd) catch false)) return error.TerminalHungUp;
    }
    return error.NotATerminal;
}

/// A pipe, regular file, or /dev/null needs no terminal watcher. Keep watching
/// on a failed stat: a revoked terminal can already have lost its mode.
pub fn canHangUp(fd: std.posix.fd_t) bool {
    const mode = fdMode(fd) orelse return true;
    return isCharacterDeviceMode(mode) and !isNullDevice(fd);
}

/// Whether `fd` is a terminal that hung up, checked at once and without a wait
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`). Linux reports such a pty
/// as not a terminal, so Linux polls only a character device that is not one and
/// is not /dev/null. A closed descriptor is never a hang-up. Other systems still
/// call such a pty a terminal, so they poll only one that is.
pub fn terminalHungUp(fd: std.posix.fd_t) bool {
    const is_terminal = fdIsTerminal(fd);
    if (comptime builtin.target.os.tag == .linux) {
        if (is_terminal) return false;
        const mode = fdMode(fd) orelse return false;
        return isCharacterDeviceMode(mode) and !isNullDevice(fd) and (pollGoneFlags(fd) catch false);
    }
    if (comptime builtin.target.os.tag == .wasi) return false;
    return is_terminal and (pollGoneFlags(fd) catch false);
}

/// Sets the mode of terminal `fd` (`io_mod.setTerminalMode`), and reports a
/// terminal that hung up between reading and setting it as `TerminalHungUp`
/// instead of the errno's own error (`tests/tla/cli_hangup/CliHangup.tla`
/// `GoneIsQuiet`).
pub fn tcsetattrOrHangUp(fd: std.posix.fd_t, term: std.posix.termios) !void {
    io_mod.setTerminalMode(fd, term) catch |err| {
        if (terminalInputGone(fd)) return error.TerminalHungUp;
        return err;
    };
}

/// Whether a line read on `fd` failed because the terminal hung up. A
/// `std.Io.Reader` reports a failed read as `ReadFailed` and keeps the real
/// error in the file reader's `err`, so that stored error is the one to check.
pub fn lineReadGone(fd: std.posix.fd_t, interface_err: anyerror, reader_err: ?anyerror) bool {
    return terminalGone(fd, reader_err orelse interface_err);
}

test "a line read that failed with EIO in the file reader is gone when its descriptor is closed" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(lineReadGone(pipe[0], error.ReadFailed, error.InputOutput));
}

test "a line read that failed with another error in the file reader is not gone" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(!lineReadGone(pipe[0], error.ReadFailed, error.StreamTooLong));
    try std.testing.expect(!lineReadGone(pipe[0], error.ReadFailed, null));
}

/// The observations `terminalGone` has gathered so far. A null field is not gathered yet.
const Gathered = struct {
    character_device: bool,
    /// Whether the failure was a read or write that returned EIO. Only then does the
    /// terminal check decide, since a descriptor that never was a terminal does not fail that way.
    eio_failure: bool = true,
    null_device: ?bool = null,
    hangup_at_first_poll: ?bool = null,
    foreign_foreground: ?bool = null,
    still_terminal: ?bool = null,
    hangup_at_second_poll: ?bool = null,
};

/// What `terminalGone` does next: a verdict, the wait before the second poll, or one observation to gather.
const GoneStep = enum {
    gone,
    not_gone,
    check_again,
    need_null_device,
    need_first_poll,
    need_foreground,
    need_still_terminal,
};

/// Decides as far as the gathered observations allow, in the order `terminalGone` checks them.
/// A rule that decides returns before any later observation is needed.
fn goneStep(seen: Gathered) GoneStep {
    if (!seen.character_device) return .not_gone;
    const is_null_device = seen.null_device orelse return .need_null_device;
    if (is_null_device) return .not_gone;
    const hangup_first = seen.hangup_at_first_poll orelse return .need_first_poll;
    if (hangup_first) return .gone;
    const foreign = seen.foreign_foreground orelse return .need_foreground;
    if (foreign) return .gone;
    if (seen.eio_failure) {
        // macOS 15 polls a revoked terminal as readable only, so the poll flags miss it; a descriptor that is no longer a terminal is gone.
        const still = seen.still_terminal orelse return .need_still_terminal;
        if (!still) return .gone;
    }
    const hangup_second = seen.hangup_at_second_poll orelse return .check_again;
    return if (hangup_second) .gone else .not_gone;
}

test "input that ends on a character device that is not a terminal skips the terminal check" {
    try std.testing.expectEqual(GoneStep.check_again, goneStep(.{
        .character_device = true,
        .eio_failure = false,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
    }));
}

test "input that ends on a character device that is not a terminal and polls no hang-up is not gone" {
    try std.testing.expectEqual(GoneStep.not_gone, goneStep(.{
        .character_device = true,
        .eio_failure = false,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .hangup_at_second_poll = false,
    }));
}

test "input that ends on a terminal that hangs up at the second poll is gone" {
    try std.testing.expectEqual(GoneStep.gone, goneStep(.{
        .character_device = true,
        .eio_failure = false,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .hangup_at_second_poll = true,
    }));
}

test "only the character device file type counts as a character device" {
    try std.testing.expect(isCharacterDeviceMode(0o020666));
    try std.testing.expect(!isCharacterDeviceMode(0o100644));
    try std.testing.expect(!isCharacterDeviceMode(0o040755));
    try std.testing.expect(!isCharacterDeviceMode(0o010600));
}

test "a file, pipe, or other non-device is not gone, without any poll" {
    try std.testing.expectEqual(GoneStep.not_gone, goneStep(.{ .character_device = false }));
}

test "a failed read on /dev/null is not gone, without any poll" {
    try std.testing.expectEqual(GoneStep.not_gone, goneStep(.{ .character_device = true, .null_device = true }));
}

test "a character device that is not /dev/null asks for its first poll next" {
    try std.testing.expectEqual(GoneStep.need_first_poll, goneStep(.{ .character_device = true, .null_device = false }));
}

test "a hang-up at the first poll is gone, without the foreground, terminal, or second check" {
    try std.testing.expectEqual(GoneStep.gone, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = true,
    }));
}

test "no hang-up at the first poll asks for the foreground group next" {
    try std.testing.expectEqual(GoneStep.need_foreground, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
    }));
}

test "a foreign foreground group is gone, without the terminal or second check" {
    try std.testing.expectEqual(GoneStep.gone, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = true,
    }));
}

test "our own foreground group asks whether the descriptor is still a terminal" {
    try std.testing.expectEqual(GoneStep.need_still_terminal, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
    }));
}

test "EIO, poll shows only readable, the fd is no longer a terminal: gone, without the second check" {
    try std.testing.expectEqual(GoneStep.gone, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .still_terminal = false,
    }));
}

test "EIO, still a terminal, no flags: wait and poll again" {
    try std.testing.expectEqual(GoneStep.check_again, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .still_terminal = true,
    }));
}

test "EIO, still a terminal, the second poll shows a hang-up: gone" {
    try std.testing.expectEqual(GoneStep.gone, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .still_terminal = true,
        .hangup_at_second_poll = true,
    }));
}

test "EIO, still a terminal, the second poll shows only readable: not gone" {
    try std.testing.expectEqual(GoneStep.not_gone, goneStep(.{
        .character_device = true,
        .null_device = false,
        .hangup_at_first_poll = false,
        .foreign_foreground = false,
        .still_terminal = true,
        .hangup_at_second_poll = false,
    }));
}
