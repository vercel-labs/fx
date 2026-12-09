//! The hidden prompt that reads a pasted API key: the terminal mode it reads
//! in, the signal handlers that put the person's own mode back, and the rule
//! for each byte of the paste.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const secret = @import("../auth/secret.zig");

const Allocator = std.mem.Allocator;

/// How long an Esc waits for the next byte of an escape sequence. A lone Esc
/// cancels once the wait ends with no byte.
pub const escape_sequence_wait_ms = 50;

/// The longest key the prompt reads.
pub const max_key_bytes = 8 * 1024;

/// What one byte, or the end of an escape wait, does to the key.
pub const Step = enum { none, append, erase, enter, cancel };

/// The rule for each byte of a paste. It holds no key bytes: the caller keeps
/// the key and does what each `Step` says.
pub const KeyBytes = struct {
    state: State = .text,
    /// A byte that no API key holds came in, such as a control byte, so the
    /// key is refused at Enter instead of saved short.
    refused: bool = false,

    const State = enum { text, escape, csi, ss3 };

    pub fn feed(self: *KeyBytes, byte: u8) Step {
        switch (self.state) {
            .text => return self.textByte(byte),
            .escape => switch (byte) {
                '[' => self.state = .csi,
                'O' => self.state = .ss3,
                0x1b => {},
                // Esc and a key, as Alt+key sends: a sequence, so dropped.
                0x20...0x4e, 0x50...0x5a, 0x5c...0x7e => self.state = .text,
                // Esc came alone: a control byte after it is not a sequence.
                else => return .cancel,
            },
            .csi => switch (byte) {
                0x20...0x3f => {},
                0x40...0x7e => self.state = .text,
                else => {
                    self.state = .text;
                    return self.textByte(byte);
                },
            },
            .ss3 => switch (byte) {
                0x20...0x7e => self.state = .text,
                else => {
                    self.state = .text;
                    return self.textByte(byte);
                },
            },
        }
        return .none;
    }

    /// No byte came for `escape_sequence_wait_ms` while `waitsForSequence`.
    pub fn quiet(self: *KeyBytes) Step {
        defer self.state = .text;
        return if (self.state == .escape) .cancel else .none;
    }

    /// Whether the next read waits at most `escape_sequence_wait_ms`.
    pub fn waitsForSequence(self: KeyBytes) bool {
        return self.state != .text;
    }

    fn textByte(self: *KeyBytes, byte: u8) Step {
        switch (byte) {
            '\r', '\n' => return .enter,
            3, 4 => return .cancel,
            0x1b => self.state = .escape,
            8, 127 => return .erase,
            0x20...0x7e => return .append,
            else => self.refused = true,
        }
        return .none;
    }
};

/// The terminal mode the key is read in: no echo, no signals from the
/// terminal's keys, and byte by byte, so Ctrl+C reaches fx as a byte. Entered
/// in one `tcsetattr` before the prompt shows, so nothing typed after the
/// prompt echoes. While it is on, SIGINT, SIGTERM, and SIGHUP put the mode fx
/// found back before fx ends by the signal (R2.5).
pub const Mode = struct {
    fd: std.posix.fd_t = std.posix.STDIN_FILENO,
    /// Null in a test fake, whose `leave` does nothing.
    found: ?std.posix.termios = null,
    old_actions: [restore_signals.len]std.posix.Sigaction = undefined,
    /// Set by `leave`, so a test fake can see that its caller left the mode.
    left: ?*bool = null,

    /// Input typed before this is dropped; input typed after it stays for the read.
    pub fn enter(in_fd: std.posix.fd_t, out_fd: std.posix.fd_t) !Mode {
        try terminal_hangup.requireTerminals(in_fd, out_fd);
        const found = io_mod.tcgetattr(in_fd) catch |err| {
            if (terminal_hangup.terminalInputGone(in_fd)) return error.TerminalHungUp;
            return err;
        };
        var self: Mode = .{ .fd = in_fd, .found = found };
        held_found = found;
        held_fd.store(in_fd, .seq_cst);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = restoreThenEnd },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        for (restore_signals, &self.old_actions) |sig, *old| std.posix.sigaction(sig, &action, old);
        terminal_hangup.tcsetattrOrHangUp(in_fd, readMode(found)) catch |err| {
            self.leave();
            return err;
        };
        return self;
    }

    /// Puts the mode fx found back, drops what was typed and not read, and
    /// gives the signals their old actions.
    pub fn leave(self: *const Mode) void {
        if (self.left) |left| left.* = true;
        const found = self.found orelse return;
        // A terminal that hung up has no mode left to restore.
        io_mod.setTerminalMode(self.fd, found) catch {};
        held_fd.store(-1, .seq_cst);
        for (restore_signals, &self.old_actions) |sig, *old| std.posix.sigaction(sig, old, null);
    }
};

const restore_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };

/// The mode a signal handler restores while `held_fd` is not -1.
var held_found: std.posix.termios = undefined;
var held_fd: std.atomic.Value(std.posix.fd_t) = .init(-1);

/// Restores the terminal, then ends fx by the same signal, so the shell sees
/// 130, 143, or 129 as before. It drops the unread input first, so the rest
/// of a paste never reaches the shell, and sets the mode at once: TCSAFLUSH
/// would wait for output a stalled terminal never reads, and fx would never
/// end (as `io_mod.setTerminalMode` says). Async-signal-safe: only the
/// `TCFLSH` ioctl or `tcflush(3)`, `tcsetattr(3)`, `sigaction(2)`, and
/// `raise(3)`, called directly.
fn restoreThenEnd(sig: std.posix.SIG) callconv(.c) void {
    const fd = held_fd.load(.seq_cst);
    if (fd >= 0) {
        dropUnreadInput(fd);
        _ = std.c.tcsetattr(fd, .NOW, &held_found);
    }
    const default_action: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &default_action, null);
    _ = std.c.raise(sig);
}

/// The queue selector of `tcflush(3)` that drops received input not read yet.
const tciflush: c_int = if (builtin.target.os.tag == .linux) 0 else 1;
extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;

/// A failure leaves the input queued; the mode is still set after it.
fn dropUnreadInput(fd: std.posix.fd_t) void {
    if (builtin.target.os.tag == .linux) {
        _ = std.os.linux.ioctl(fd, std.os.linux.T.CFLSH, @intCast(tciflush));
    } else {
        _ = tcflush(fd, tciflush);
    }
}

fn readMode(found: std.posix.termios) std.posix.termios {
    var mode = found;
    mode.iflag.BRKINT = false;
    mode.iflag.ICRNL = false;
    mode.iflag.INPCK = false;
    mode.iflag.ISTRIP = false;
    mode.iflag.IXON = false;
    mode.iflag.IXOFF = false;
    mode.cflag.CSIZE = .CS8;
    mode.lflag.ECHO = false;
    mode.lflag.ICANON = false;
    mode.lflag.IEXTEN = false;
    mode.lflag.ISIG = false;
    mode.cc[@backingInt(std.posix.V.MIN)] = 1;
    mode.cc[@backingInt(std.posix.V.TIME)] = 0;
    return mode;
}

pub const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;

/// Reads a key from `fd`, which must be in `Mode`, and writes one mask
/// character for each key byte. Caller owns the returned key and frees it with
/// `secret.zeroAndFree`.
pub fn readKey(alloc: Allocator, fd: std.posix.fd_t, write_mask: WriteFn, write_ctx: ?*anyopaque) ![]u8 {
    var input: std.ArrayList(u8) = .empty;
    defer if (input.capacity > 0) secret.zeroAndFree(alloc, input.allocatedSlice());
    var bytes: KeyBytes = .{};

    while (input.items.len < max_key_bytes) {
        var byte: u8 = 0;
        const step = if (bytes.waitsForSequence() and !try byteWithin(fd, escape_sequence_wait_ms))
            bytes.quiet()
        else step: {
            byte = try readByte(fd);
            break :step bytes.feed(byte);
        };
        switch (step) {
            .none => {},
            .append => {
                try input.append(alloc, byte);
                try write_mask(write_ctx, "•");
            },
            .erase => if (input.items.len > 0) {
                _ = input.pop();
                try write_mask(write_ctx, "\x08 \x08");
            },
            .enter => {
                if (bytes.refused) return error.SetupKeyRefused;
                if (input.items.len == 0) continue;
                // The list's own buffer may have moved as it grew; a copy of
                // the exact size is the one the caller frees.
                return try alloc.dupe(u8, input.items);
            },
            .cancel => return error.SetupCancelled,
        }
    }
    return error.SetupKeyTooLong;
}

fn readByte(fd: std.posix.fd_t) !u8 {
    var byte: [1]u8 = undefined;
    const n = std.posix.read(fd, &byte) catch |err| {
        if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
        return err;
    };
    if (n == 0) {
        if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
        return error.SetupCancelled;
    }
    return byte[0];
}

fn byteWithin(fd: std.posix.fd_t, wait_ms: i32) !bool {
    var ready = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&ready, wait_ms) == 1;
}

fn stepsFor(bytes: []const u8, out: []Step) []Step {
    var reader: KeyBytes = .{};
    for (bytes, out[0..bytes.len]) |byte, *step| step.* = reader.feed(byte);
    return out[0..bytes.len];
}

test "a lone Esc cancels once its wait ends, and Esc before a control byte cancels at once" {
    var reader: KeyBytes = .{};
    try std.testing.expectEqual(Step.none, reader.feed(0x1b));
    try std.testing.expect(reader.waitsForSequence());
    try std.testing.expectEqual(Step.cancel, reader.quiet());
    try std.testing.expect(!reader.waitsForSequence());

    var before_enter: KeyBytes = .{};
    _ = before_enter.feed(0x1b);
    try std.testing.expectEqual(Step.cancel, before_enter.feed('\r'));
}

test "arrow keys and other CSI and SS3 sequences, and Alt+key, add nothing to the key" {
    for ([_][]const u8{ "\x1b[A", "\x1b[1;5C", "\x1b[200~", "\x1bOA", "\x1bOP", "\x1bx", "\x1b\x1b[B" }) |sequence| {
        var out: [8]Step = undefined;
        for (stepsFor(sequence, &out)) |step| try std.testing.expectEqual(Step.none, step);
        var reader: KeyBytes = .{};
        for (sequence) |byte| _ = reader.feed(byte);
        try std.testing.expect(!reader.waitsForSequence());
        try std.testing.expect(!reader.refused);
    }
}

test "a sequence cut by a quiet wait or a control byte is dropped, and the byte after it counts" {
    var quiet_cut: KeyBytes = .{};
    _ = quiet_cut.feed(0x1b);
    _ = quiet_cut.feed('[');
    _ = quiet_cut.feed('1');
    try std.testing.expectEqual(Step.none, quiet_cut.quiet());
    try std.testing.expectEqual(Step.append, quiet_cut.feed('k'));

    var out: [4]Step = undefined;
    try std.testing.expectEqualSlices(Step, &.{ .none, .none, .none, .enter }, stepsFor("\x1b[1\r", &out));
}

test "a control byte or a byte outside ASCII refuses the key, and editing keys do not" {
    for ([_]u8{ 0x00, '\t', 0x1a, 0x1c, 0x80, 0xc3, 0xff }) |byte| {
        var reader: KeyBytes = .{};
        try std.testing.expectEqual(Step.none, reader.feed(byte));
        try std.testing.expect(reader.refused);
        try std.testing.expectEqual(Step.enter, reader.feed('\r'));
        try std.testing.expect(reader.refused);
    }
    var out: [6]Step = undefined;
    try std.testing.expectEqualSlices(Step, &.{ .append, .erase, .erase, .cancel, .cancel, .enter }, stepsFor("k\x08\x7f\x03\x04\n", &out));
}

/// The most bytes of an input that `fuzzKeyBytes` reads. A saved input past it
/// reads as empty.
const key_bytes_buffer_bytes = 512;

/// Every input: the key gets only printable ASCII, a refusal stays, and a
/// quiet wait always ends a sequence. An input with no Esc maps each byte on
/// its own.
fn fuzzKeyBytes(_: void, smith: *std.testing.Smith) !void {
    var buffer: [key_bytes_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    const has_escape = std.mem.findScalar(u8, input, 0x1b) != null;
    var reader: KeyBytes = .{};
    for (input) |byte| {
        const was_refused = reader.refused;
        const step = reader.feed(byte);
        if (step == .append) try std.testing.expect(byte >= 0x20 and byte <= 0x7e);
        if (was_refused) try std.testing.expect(reader.refused);
        if (!has_escape) try std.testing.expectEqual(expectedWithoutEscape(byte), step);
        if (reader.waitsForSequence()) {
            var cut = reader;
            const quiet_step = cut.quiet();
            try std.testing.expect(quiet_step == .none or quiet_step == .cancel);
            try std.testing.expect(!cut.waitsForSequence());
        }
    }
}

fn expectedWithoutEscape(byte: u8) Step {
    return switch (byte) {
        '\r', '\n' => .enter,
        3, 4 => .cancel,
        8, 127 => .erase,
        0x20...0x7e => .append,
        else => .none,
    };
}

test "the key byte rule holds on fuzzed pastes" {
    try std.testing.fuzz({}, fuzzKeyBytes, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "vck_plain_key\r",
            "\x1b[Avck_\x1bOBkey\r",
            "\x1b",
            "vck_\x1a_key\r",
            "\x1b[200~vck_pasted\x1b[201~\r",
            "",
        }) ++ @import("fuzz_corpus").key_bytes.*),
    });
}

test "the saved key byte inputs fit the fuzz buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").key_bytes, key_bytes_buffer_bytes);
}

test "leaving the key mode never waits for output a stalled terminal has not read" {
    const test_pty = @import("../shared/test_pty.zig");
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    const found = try io_mod.tcgetattr(pty.slave);
    const mode = try Mode.enter(pty.slave, pty.slave);
    // Nothing reads the master: write until the terminal takes no more, as a
    // stalled window does.
    const nonblocking = @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true }));
    const flags = std.c.fcntl(pty.slave, std.c.F.GETFL, @as(c_int, 0));
    try std.testing.expect(flags >= 0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.fcntl(pty.slave, std.c.F.SETFL, flags | nonblocking));
    const chunk: [512]u8 = @splat('x');
    var queued: usize = 0;
    while (std.c.write(pty.slave, &chunk, chunk.len) > 0) queued += chunk.len;
    try std.testing.expect(queued > 0);

    // TCSAFLUSH waited here until something read all of it.
    mode.leave();
    const after = try io_mod.tcgetattr(pty.slave);
    try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&found), std.mem.asBytes(&after)));
}
