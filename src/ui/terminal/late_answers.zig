//! The answers fx ask's terminal probe gave up on (FXC-4035). The probe asks
//! the terminal questions, so fx owns the answers until they come: the
//! terminal answers every question, in order, also after the probe's
//! deadline. While answers are owed, fx ask holds the terminal's own mode
//! with echo and line editing off, so the pty never echoes an answer into
//! fx's output, and before an outside prompt and at its end it reads the
//! answers and puts the terminal's own mode back, so the shell never reads
//! them. The read stops at the last owed answer, so keys typed after it stay
//! for the shell or the prompt.

const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const owed_replies = @import("owed_replies.zig");
const poll_once = @import("../../core/shared/poll_once.zig");

/// How long fx ask waits for answers still owed before an outside prompt and
/// at its end. The terminal answers in order, so once it took fx's output,
/// which came after the questions, the answers have come: the wait is only
/// for a terminal that has not read that far, or never answers.
pub const wait_ms: i64 = 250;
/// The longest one poll of the read waits, so a stop request ends it soon.
const poll_slice_ms: i64 = 25;

/// The mode fx ask holds while answers are owed: the terminal's own, with
/// echo and line editing off, so an answer is neither echoed nor kept as a
/// line. Signals stay on, so Ctrl+C and Ctrl+Z still work.
pub fn quietMode(own: std.posix.termios) std.posix.termios {
    var quiet = own;
    quiet.lflag.ECHO = false;
    quiet.lflag.ICANON = false;
    quiet.cc[@backingInt(std.posix.V.MIN)] = 1;
    quiet.cc[@backingInt(std.posix.V.TIME)] = 0;
    return quiet;
}

/// How a read of the owed answers ended.
pub const Outcome = enum {
    /// The last owed answer came; nothing more was read.
    taken,
    /// The wait passed with an answer still owed.
    timed_out,
    /// A stop request, such as a Ctrl+C, ended the read.
    stopped,
    /// The terminal hung up or went bad.
    hung_up,
};

pub const Read = struct {
    outcome: Outcome,
    /// Bytes that were whole owed answers.
    answer_bytes: usize = 0,
    /// Bytes read that were no owed answer: keys typed before or between the
    /// answers, or the part of an answer cut by the probe's own read. They
    /// are dropped.
    dropped_bytes: usize = 0,
};

pub const LateAnswers = struct {
    owed: owed_replies.Owed = .{},
    /// The terminal's own mode, found by the probe; null while no answer is
    /// owed.
    own_mode: ?std.posix.termios = null,

    pub fn owes(self: *const LateAnswers) bool {
        return self.own_mode != null;
    }

    /// The probe gave up before the answer to its cursor query, the last
    /// question, came; the background reply and its fence may wait in front
    /// of it when the probe asked them. `own` is the mode the probe found.
    pub fn note(self: *LateAnswers, own: std.posix.termios, asked_background: bool) void {
        self.owed = .{};
        if (asked_background) self.owed.oweBackground(true);
        self.owed.owePlainAnswer();
        self.own_mode = own;
    }

    /// Reads from `fd` until the last owed answer came, the wait passes at
    /// `deadline_ms`, `stop` is set, or the terminal hangs up. It never reads
    /// past the last owed answer.
    pub fn read(self: *LateAnswers, fd: std.posix.fd_t, deadline_ms: i64, stop: *const std.atomic.Value(bool)) Read {
        var read_bytes: usize = 0;
        var answer_bytes: usize = 0;
        const outcome = self.readUntilLast(fd, deadline_ms, stop, &read_bytes, &answer_bytes);
        return .{ .outcome = outcome, .answer_bytes = answer_bytes, .dropped_bytes = read_bytes - answer_bytes };
    }

    fn readUntilLast(
        self: *LateAnswers,
        fd: std.posix.fd_t,
        deadline_ms: i64,
        stop: *const std.atomic.Value(bool),
        read_bytes: *usize,
        answer_bytes: *usize,
    ) Outcome {
        while (self.owed.plain_answer) {
            if (stop.load(.acquire)) return .stopped;
            // Past the deadline, bytes that already wait are still read.
            const remaining_ms: i64 = @max(0, deadline_ms - io_mod.milliTimestamp());
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const polled = poll_once.pollOnce(&fds, @min(remaining_ms, poll_slice_ms)) catch return .hung_up;
            const ready = polled == .ready;
            if (!ready or fds[0].revents & std.posix.POLL.IN == 0) {
                if (ready and fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) return .hung_up;
                if (remaining_ms == 0 and polled != .interrupted) return .timed_out;
                continue;
            }
            var byte: [1]u8 = undefined;
            const n = std.posix.read(fd, &byte) catch return .hung_up;
            if (n == 0) return .hung_up;
            read_bytes.* += 1;
            answer_bytes.* += self.owed.take(byte[0]);
        }
        return .taken;
    }

    /// Nothing more is owed, or fx gives up on it: forgets the answers and
    /// returns the mode to put back. The caller puts it back without
    /// dropping unread input, which holds keys typed after the answers.
    pub fn end(self: *LateAnswers) ?std.posix.termios {
        const own = self.own_mode;
        self.* = .{};
        return own;
    }
};

/// Traces how a read of the owed answers ended, at `at`, and what it dropped.
pub fn trace(at: []const u8, result: Read) void {
    switch (result.outcome) {
        .taken => debug_trace.logf("ask", "late probe answers read at={s} answer_bytes={d}", .{ at, result.answer_bytes }),
        .timed_out => debug_trace.logf("ask", "late probe answers not all came within {d} ms at={s} answer_bytes={d}: the terminal's mode goes back, and an answer may still arrive", .{ wait_ms, at, result.answer_bytes }),
        .stopped => debug_trace.logf("ask", "late probe answers not read at={s}: a cancel stopped the read", .{at}),
        .hung_up => debug_trace.logf("ask", "late probe answers not read at={s}: the terminal hung up", .{at}),
    }
    if (result.dropped_bytes > 0) {
        debug_trace.logf("ask", "late probe answers read dropped bytes={d} at={s} reason=input before the last owed answer is no answer", .{ result.dropped_bytes, at });
    }
}

// --- tests ---

const testing = std.testing;
const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const fence = "\x1b[?62;22c";
const cursor_answer = "\x1b[12;1R";

fn testPipe() ![2]std.posix.fd_t {
    return std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
}

fn closePipe(fds: [2]std.posix.fd_t) void {
    _ = std.c.close(fds[0]);
    _ = std.c.close(fds[1]);
}

fn writeAll(fd: std.posix.fd_t, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const n = std.c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (n <= 0) return error.WriteFailed;
        done += @intCast(n);
    }
}

fn noteOwed(answers: *LateAnswers, asked_background: bool) void {
    answers.note(std.mem.zeroes(std.posix.termios), asked_background);
}

test "the read stops at the last owed answer, so keys typed after it stay for the next reader" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, true);
    try writeAll(fds[1], light_reply ++ fence ++ cursor_answer ++ "zq");
    var stop = std.atomic.Value(bool).init(false);
    const result = answers.read(fds[0], io_mod.milliTimestamp() + 1000, &stop);
    try testing.expectEqual(Outcome.taken, result.outcome);
    try testing.expectEqual(light_reply.len + fence.len + cursor_answer.len, result.answer_bytes);
    try testing.expectEqual(@as(usize, 0), result.dropped_bytes);
    var rest: [8]u8 = undefined;
    const n = try std.posix.read(fds[0], &rest);
    try testing.expectEqualStrings("zq", rest[0..n]);
}

test "a key typed before or between the owed answers is read and dropped, and counted" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, true);
    try writeAll(fds[1], "k" ++ light_reply ++ "x" ++ fence ++ cursor_answer);
    var stop = std.atomic.Value(bool).init(false);
    const result = answers.read(fds[0], io_mod.milliTimestamp() + 1000, &stop);
    try testing.expectEqual(Outcome.taken, result.outcome);
    try testing.expectEqual(@as(usize, 2), result.dropped_bytes);
}

test "a terminal that never answers ends the read at its deadline, and a stop request ends it at once" {
    const fds = try testPipe();
    defer closePipe(fds);
    var stop = std.atomic.Value(bool).init(false);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    const started = io_mod.milliTimestamp();
    const result = answers.read(fds[0], started + 60, &stop);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(io_mod.milliTimestamp() - started >= 60);
    try testing.expect(answers.owed.plain_answer);

    stop.store(true, .release);
    const stopped = answers.read(fds[0], io_mod.milliTimestamp() + 10_000, &stop);
    try testing.expectEqual(Outcome.stopped, stopped.outcome);
}

test "a terminal that hangs up ends the read" {
    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    _ = std.c.close(fds[1]);
    var stop = std.atomic.Value(bool).init(false);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    try testing.expectEqual(Outcome.hung_up, answers.read(fds[0], io_mod.milliTimestamp() + 10_000, &stop).outcome);
}

test "the quiet mode turns echo and line editing off and keeps signals and the rest of the terminal's own mode" {
    var own = std.mem.zeroes(std.posix.termios);
    own.lflag.ECHO = true;
    own.lflag.ICANON = true;
    own.lflag.ISIG = true;
    own.lflag.IEXTEN = true;
    own.iflag.ICRNL = true;
    own.oflag.OPOST = true;
    const quiet = quietMode(own);
    try testing.expect(!quiet.lflag.ECHO and !quiet.lflag.ICANON);
    try testing.expect(quiet.lflag.ISIG and quiet.lflag.IEXTEN and quiet.iflag.ICRNL and quiet.oflag.OPOST);
    try testing.expectEqual(@as(u8, 1), quiet.cc[@backingInt(std.posix.V.MIN)]);
    try testing.expectEqual(@as(u8, 0), quiet.cc[@backingInt(std.posix.V.TIME)]);
}

test "ending forgets the answers and gives back the terminal's own mode once" {
    var answers: LateAnswers = .{};
    try testing.expect(answers.end() == null);
    var own = std.mem.zeroes(std.posix.termios);
    own.lflag.ECHO = true;
    answers.note(own, false);
    try testing.expect(answers.owes());
    const back = answers.end() orelse return error.TestExpectedMode;
    try testing.expect(back.lflag.ECHO);
    try testing.expect(!answers.owes() and !answers.owed.any());
    try testing.expect(answers.end() == null);
}
