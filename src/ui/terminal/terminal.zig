const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("../../core/shared/io.zig");
const child_wait = @import("../../core/shared/child_wait.zig");
const types = @import("../../core/shared/types.zig");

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
fn isNullDevice(fd: std.posix.fd_t) bool {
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

/// Sets the attributes of terminal `fd`, and reports a terminal that hung up
/// between reading and setting them as `TerminalHungUp` instead of the errno's
/// own error (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
pub fn tcsetattrOrHangUp(fd: std.posix.fd_t, action: std.posix.TCSA, term: std.posix.termios) !void {
    io_mod.tcsetattr(fd, action, term) catch |err| {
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

pub const interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?5522h\x1b[?7l";
pub const interactive_mode_enable_without_paste_events_sequence = "\x1b[>4;2m\x1b[>1u\x1b[?2004h\x1b[?7l";
const tmux_interactive_mode_enable_sequence = "\x1b[>4;2m\x1b[?2004h\x1b[?7l";
pub const bracketed_paste_enable_sequence = "\x1b[?2004h";
pub const paste_events_disable_sequence = "\x1b[?5522l";
const bracketed_and_paste_events_enable_sequence = "\x1b[?2004h\x1b[?5522h";
pub const theme_notification_enable_sequence = "\x1b[?2031h";
pub const theme_notification_disable_sequence = "\x1b[?2031l";
pub const theme_color_scheme_query = "\x1b[?996n";
pub const theme_background_query = "\x1b]11;?\x1b\\";
pub const theme_response_fence_query = "\x1b[c";
pub const theme_background_query_with_fence = theme_background_query ++ theme_response_fence_query;
pub const alternate_screen_leave_sequence = "\x1b[?1049l";
pub const alternate_mouse_tracking_leave_sequence = "\x1b[?1000l\x1b[?1006l";

pub fn alternateScreenLeaveSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence
    else
        alternate_screen_leave_sequence;
}

pub fn alternateScreenFrameRestoreSequence(mouse_tracking_active: bool) []const u8 {
    return if (mouse_tracking_active)
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l"
    else
        alternate_screen_leave_sequence ++ "\x1b[?25l";
}

pub fn interactiveModeEnableSequence(tmux: ?[]const u8) []const u8 {
    return interactiveModeEnableSequenceWithPasteEvents(tmux, true);
}

pub fn interactiveModeEnableSequenceWithPasteEvents(tmux: ?[]const u8, paste_events_enabled: bool) []const u8 {
    if (tmux != null) return tmux_interactive_mode_enable_sequence;
    return if (paste_events_enabled)
        interactive_mode_enable_sequence
    else
        interactive_mode_enable_without_paste_events_sequence;
}

pub fn bracketedPasteRearmSequence(tmux: ?[]const u8, paste_events_enabled: bool) []const u8 {
    if (tmux == null and paste_events_enabled) return bracketed_and_paste_events_enable_sequence;
    return bracketed_paste_enable_sequence;
}

pub fn queryLayout(fd: std.posix.fd_t, footer_rows: u16) !types.Layout {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };

    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.row == 0 or ws.col == 0) {
        if (terminalHungUp(fd)) return error.TerminalHungUp;
        return error.UnableToReadTerminalSize;
    }
    return layoutFromSize(ws.row, ws.col, footer_rows);
}

pub fn layoutFromSize(rows: u16, cols: u16, footer_rows: u16) !types.Layout {
    if (rows <= footer_rows) return error.TerminalTooSmall;

    return .{
        .rows = rows,
        .cols = cols,
        .content_bottom = rows - footer_rows,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    };
}

pub fn isInvalidLayoutError(err: anyerror) bool {
    return err == error.UnableToReadTerminalSize or err == error.TerminalTooSmall;
}

pub fn moveCursorSequence(buf: []u8, row: u16, col: u16) ![]const u8 {
    return std.mem.print(buf, "\x1b[{d};{d}H", .{ row, col });
}

test "moveCursorSequence formats correctly" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 10, 5);
    try std.testing.expectEqualStrings("\x1b[10;5H", seq);
}

test "moveCursorSequence row 1 col 1" {
    var buf: [32]u8 = undefined;
    const seq = try moveCursorSequence(&buf, 1, 1);
    try std.testing.expectEqualStrings("\x1b[1;1H", seq);
}

test "layoutFromSize derives shared native and WASM terminal geometry" {
    const layout = try layoutFromSize(24, 80, 4);
    try std.testing.expectEqual(@as(u16, 24), layout.rows);
    try std.testing.expectEqual(@as(u16, 80), layout.cols);
    try std.testing.expectEqual(@as(u16, 20), layout.content_bottom);
    try std.testing.expectEqual(@as(u16, 21), layout.divider_top_row);
    try std.testing.expectEqual(@as(u16, 22), layout.input_row);
    try std.testing.expectEqual(@as(u16, 23), layout.divider_bottom_row);
    try std.testing.expectEqual(@as(u16, 24), layout.hint_row);
    try std.testing.expectError(error.TerminalTooSmall, layoutFromSize(4, 80, 4));
}

test "alternate screen leave sequence includes active mouse modes exactly once" {
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence,
        alternateScreenLeaveSequence(true),
    );
}

test "alternate screen frame restore leaves the cursor hidden for repaint" {
    try std.testing.expectEqualStrings(
        alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(false),
    );
    try std.testing.expectEqualStrings(
        alternate_mouse_tracking_leave_sequence ++ alternate_screen_leave_sequence ++ "\x1b[?25l",
        alternateScreenFrameRestoreSequence(true),
    );
}

test "interactive mode preserves direct terminal keyboard protocols" {
    try std.testing.expectEqualStrings(
        interactive_mode_enable_sequence,
        interactiveModeEnableSequence(null),
    );
    try std.testing.expect(std.mem.find(u8, interactiveModeEnableSequence(null), "\x1b[?5522h") != null);
    try std.testing.expect(
        std.mem.find(u8, interactiveModeEnableSequenceWithPasteEvents(null, false), "\x1b[?5522h") == null,
    );
}

test "interactive mode leaves kitty keyboard negotiation to tmux" {
    const sequence = interactiveModeEnableSequence("");

    try std.testing.expectEqualStrings(
        "\x1b[>4;2m\x1b[?2004h\x1b[?7l",
        sequence,
    );
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>1u") == null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?5522h") == null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[>4;2m") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?2004h") != null);
    try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?7l") != null);
}

test "bracketed paste re-arm includes paste events only outside tmux when enabled" {
    try std.testing.expectEqualStrings("\x1b[?2004h\x1b[?5522h", bracketedPasteRearmSequence(null, true));
    try std.testing.expectEqualStrings("\x1b[?2004h", bracketedPasteRearmSequence(null, false));
    try std.testing.expectEqualStrings("\x1b[?2004h", bracketedPasteRearmSequence("", true));
}

test "interactive mode leaves native terminal scrollback enabled" {
    for ([_]?[]const u8{ null, "" }) |tmux| {
        const sequence = interactiveModeEnableSequence(tmux);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1000h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1002h") == null);
        try std.testing.expect(std.mem.find(u8, sequence, "\x1b[?1006h") == null);
    }
}

test "terminalGone returns true for InputOutput on a closed TestPty" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(terminalGone(slave.handle, error.InputOutput));
}

test "terminalGone returns false for InputOutput on an open TestPty" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    try std.testing.expect(!terminalGone(slave.handle, error.InputOutput));
}

test "terminalGone returns false for non-InputOutput errors" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(!terminalGone(slave.handle, error.BrokenPipe));
}

test "terminalInputGone returns true on a closed TestPty and false on an open TestPty or file" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    var master: ?std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer if (master) |file| file.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    try std.testing.expect(!terminalInputGone(slave.handle));
    master.?.close(io_mod.getIo());
    master = null;
    try std.testing.expect(terminalInputGone(slave.handle));
    try std.testing.expect(terminalGone(slave.handle, error.InputOutput));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "regular.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminalInputGone(file.handle));
}

test "terminalGone and terminalInputGone are false for a pipe whose writer closed" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(!terminalGone(pipe[0], error.InputOutput));
    try std.testing.expect(!terminalInputGone(pipe[0]));
}

test "terminalGone and terminalInputGone are false for a regular file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain.txt", .{ .read = true });
    defer file.close(io_mod.getIo());

    try std.testing.expect(!terminalGone(file.handle, error.InputOutput));
    try std.testing.expect(!terminalInputGone(file.handle));
}

test "a descriptor that was closed is gone, without a crash" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expect(terminalGone(pipe[0], error.InputOutput));
}

test "terminalInputGone is false for /dev/zero, a character device that is not a terminal" {
    // macOS poll reports POLLNVAL for /dev/zero, so it reads as a hang-up there, as it did before #2605.
    if (comptime builtin.target.os.tag != .linux) return error.SkipZigTest;
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{});
    defer zero_file.close(io_mod.getIo());

    try std.testing.expect(!terminalInputGone(zero_file.handle));
}

test "requireTerminals calls pipes and character devices that are not terminals not a terminal" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    defer _ = std.c.close(pipe[1]);
    try std.testing.expectError(error.NotATerminal, requireTerminals(pipe[0], pipe[1]));

    const zero = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero.close(io_mod.getIo());
    try std.testing.expectError(error.NotATerminal, requireTerminals(zero.handle, zero.handle));
}

test "requireTerminals calls a hung-up pty on either side a hang-up, never not a terminal" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());
    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try requireTerminals(pty.slave, pty.slave);
    // While the master is open, a live terminal beside a non-terminal is never a hang-up.
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    try std.testing.expectError(error.NotATerminal, requireTerminals(null_file.handle, pty.slave));
    try std.testing.expectError(error.NotATerminal, requireTerminals(pty.slave, null_file.handle));
    try std.testing.expectError(error.NotATerminal, requireTerminals(zero_file.handle, pty.slave));
    try std.testing.expectError(error.NotATerminal, requireTerminals(pty.slave, zero_file.handle));
    _ = std.c.close(pty.master);
    // Linux no longer counts the slave as a terminal once the master closes;
    // macOS still does. Either way a pair with the hung-up slave on one side
    // must read as a hang-up, not as "not a terminal", which would let a
    // command start work on a terminal that is gone, even when the other side
    // is /dev/null.
    try std.testing.expectError(error.TerminalHungUp, requireTerminals(null_file.handle, pty.slave));
    try std.testing.expectError(error.TerminalHungUp, requireTerminals(pty.slave, null_file.handle));
    // Both sides hung up: Linux sees no terminal and probes; macOS still sees
    // two terminals, and the caller's own read or write then finds the hang-up.
    if (comptime builtin.target.os.tag == .linux) {
        try std.testing.expectError(error.TerminalHungUp, requireTerminals(pty.slave, pty.slave));
    } else {
        requireTerminals(pty.slave, pty.slave) catch |err| try std.testing.expectEqual(error.TerminalHungUp, err);
    }
}

test "requireTerminals reads /dev/zero beside a live terminal at once, as not a terminal" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());

    const zio = io_mod.getIo();
    const started = std.Io.Clock.awake.now(zio).toNanoseconds();
    const in_result = requireTerminals(zero_file.handle, pty.slave);
    const out_result = requireTerminals(pty.slave, zero_file.handle);
    const elapsed_ns = std.Io.Clock.awake.now(zio).toNanoseconds() - started;
    try std.testing.expectError(error.NotATerminal, in_result);
    try std.testing.expectError(error.NotATerminal, out_result);
    try std.testing.expect(elapsed_ns < @as(@TypeOf(elapsed_ns), hangup_sign_wait_ms) * std.time.ns_per_ms);
}

test "requireTerminals beside a closed descriptor and a live terminal is not a terminal, not a hang-up" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.master);
    defer _ = std.c.close(pty.slave);
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);

    try std.testing.expectError(error.NotATerminal, requireTerminals(pipe[0], pty.slave));
    try std.testing.expectError(error.NotATerminal, requireTerminals(pty.slave, pipe[1]));
}

test "terminalHungUp is true only for a pty whose master closed" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try std.testing.expect(!terminalHungUp(pty.slave));
    _ = std.c.close(pty.master);
    try std.testing.expect(terminalHungUp(pty.slave));

    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expect(!terminalHungUp(pipe[0]));

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{ .mode = .read_write });
    defer null_file.close(io_mod.getIo());
    try std.testing.expect(!terminalHungUp(null_file.handle));

    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    try std.testing.expect(!terminalHungUp(zero_file.handle));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "plain.txt", .{ .read = true });
    defer file.close(io_mod.getIo());
    try std.testing.expect(!terminalHungUp(file.handle));
}

test "terminalHungUp is false for a closed descriptor, and returns at once for /dev/zero" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expect(!terminalHungUp(pipe[0]));

    const zero_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/zero", .{ .mode = .read_write });
    defer zero_file.close(io_mod.getIo());
    const zio = io_mod.getIo();
    const started = std.Io.Clock.awake.now(zio).toNanoseconds();
    const hung = terminalHungUp(zero_file.handle);
    const elapsed_ns = std.Io.Clock.awake.now(zio).toNanoseconds() - started;
    try std.testing.expect(!hung);
    try std.testing.expect(elapsed_ns < @as(@TypeOf(elapsed_ns), hangup_sign_wait_ms) * std.time.ns_per_ms);
}

test "queryLayout on a closed descriptor reports an unreadable size, not a hang-up" {
    const pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    _ = std.c.close(pipe[0]);
    _ = std.c.close(pipe[1]);
    try std.testing.expectError(error.UnableToReadTerminalSize, queryLayout(pipe[0], 0));
}

test "queryLayout reports a 0x0 pty that hung up as a hang-up, and an open 0x0 pty as an unreadable size" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.slave);
    try std.testing.expectError(error.UnableToReadTerminalSize, queryLayout(pty.slave, 0));
    _ = std.c.close(pty.master);
    try std.testing.expectError(error.TerminalHungUp, queryLayout(pty.slave, 0));
}

test "tcsetattrOrHangUp reports a pty that hung up after its attributes were read as a hang-up" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const pty = try shell_runtime.TestPty.open();
    defer _ = std.c.close(pty.slave);
    const original = try io_mod.tcgetattr(pty.slave);
    _ = std.c.close(pty.master);
    tcsetattrOrHangUp(pty.slave, .FLUSH, original) catch |err| try std.testing.expectEqual(error.TerminalHungUp, err);
}

test "terminalInputGone is false for /dev/null, which macOS poll reports as POLLNVAL" {
    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{});
    defer null_file.close(io_mod.getIo());

    try std.testing.expect(!terminalGone(null_file.handle, error.InputOutput));
    try std.testing.expect(!terminalInputGone(null_file.handle));
}

test "isNullDevice matches /dev/null by device number, so no pty counts as /dev/null" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;

    const null_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), "/dev/null", .{});
    defer null_file.close(io_mod.getIo());
    try std.testing.expect(isNullDevice(null_file.handle));

    // Three ptys stay open, so one may share /dev/null's inode number on Linux: only the device number may tell them apart.
    const first = try shell_runtime.TestPty.open();
    defer {
        _ = std.c.close(first.master);
        _ = std.c.close(first.slave);
    }
    const second = try shell_runtime.TestPty.open();
    defer {
        _ = std.c.close(second.master);
        _ = std.c.close(second.slave);
    }
    const third = try shell_runtime.TestPty.open();
    defer {
        _ = std.c.close(third.master);
        _ = std.c.close(third.slave);
    }
    try std.testing.expect(!isNullDevice(first.slave));
    try std.testing.expect(!isNullDevice(second.slave));
    try std.testing.expect(!isNullDevice(third.slave));
}

test "terminalGone returns true when a foreign foreground group owns the terminal" {
    const shell_runtime = @import("../shell_runtime.zig");
    if (!shell_runtime.supports_test_pty) return error.SkipZigTest;
    if (comptime builtin.target.os.tag != .linux and builtin.target.os.tag != .macos) return error.SkipZigTest;

    const ioctl_sctty: c_int = switch (builtin.target.os.tag) {
        .macos => 0x20007461,
        .linux => @intCast(std.os.linux.T.IOCSCTTY),
        else => unreachable,
    };
    const pty = try shell_runtime.TestPty.open();
    const master: std.Io.File = .{ .handle = pty.master, .flags = .{ .nonblocking = false } };
    defer master.close(io_mod.getIo());
    const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
    defer slave.close(io_mod.getIo());

    const res_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    errdefer {
        _ = std.c.close(res_pipe[0]);
        _ = std.c.close(res_pipe[1]);
    }
    const done_pipe = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    errdefer {
        _ = std.c.close(done_pipe[0]);
        _ = std.c.close(done_pipe[1]);
    }

    const p1 = std.c.fork();
    if (p1 < 0) return error.Unexpected;
    if (p1 == 0) {
        _ = std.c.close(pty.master);
        _ = std.c.close(res_pipe[0]);
        _ = std.c.close(done_pipe[1]);
        _ = std.c.setsid();
        _ = std.c.ioctl(pty.slave, ioctl_sctty, @as(c_int, 0));

        const p2 = std.c.fork();
        if (p2 < 0) std.c._exit(2);
        if (p2 == 0) {
            _ = std.c.setpgid(0, 0);
            const msg: []const u8 = if (terminalGone(pty.slave, error.InputOutput)) "OK" else "FAIL";
            _ = std.c.write(res_pipe[1], msg.ptr, msg.len);
            std.c._exit(0);
        }
        _ = std.c.close(res_pipe[1]);
        child_wait.reapBlocking(p2);
        var wait_done: [1]u8 = undefined;
        while (true) {
            const r = std.c.read(done_pipe[0], &wait_done, 1);
            if (r == 0) break;
            if (r < 0 and std.posix.errno(r) == .INTR) continue;
            break;
        }
        _ = std.c.close(done_pipe[0]);
        std.c._exit(0);
    }

    _ = std.c.close(res_pipe[1]);
    _ = std.c.close(done_pipe[0]);

    var msg_buf: [16]u8 = undefined;
    var msg_len: usize = 0;
    while (msg_len < msg_buf.len) {
        const n = std.c.read(res_pipe[0], msg_buf[msg_len..].ptr, msg_buf.len - msg_len);
        if (n == 0) break;
        if (n < 0) {
            if (std.posix.errno(n) == .INTR) continue;
            break;
        }
        msg_len += @intCast(n);
    }
    _ = std.c.close(res_pipe[0]);
    _ = std.c.close(done_pipe[1]);
    child_wait.reapBlocking(p1);

    try std.testing.expectEqualStrings("OK", msg_buf[0..msg_len]);
}
