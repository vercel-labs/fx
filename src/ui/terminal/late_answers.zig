//! The answers fx ask's terminal probe gave up on. The probe asks
//! the terminal questions, so fx owns the answers until they come: the
//! terminal answers every question, in order, also after the probe's
//! deadline. While answers are owed, fx ask holds the terminal's own mode
//! with echo and line editing off, so the pty never echoes an answer into
//! fx's output, and before an outside prompt and at its end it reads the
//! answers and puts the terminal's own mode back, so the shell never reads
//! them.
//!
//! The read takes the input one delivery at a time, as one read(2) returns
//! it, and takes a delivery as answers only when every byte of it is a whole
//! owed reply. Any other delivery, such as a paste, keys typed, or a reply
//! split across two reads, it drops whole, and no reply in it counts: a
//! delivery is never split into an answer and a rest, so a reply shaped
//! like an owed one inside pasted text can never end the read and leave the
//! paste's tail for a prompt. This is the TUI's rule
//! for the same replies, where `owed_replies.zig` only counts and the paste
//! guard drops the whole delivery. The read stops after the delivery with
//! the last owed answer, so later deliveries stay for the shell or the
//! prompt.

const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const owed_replies = @import("owed_replies.zig");
const paste_marks = @import("paste_marks.zig");
const ready_read = @import("ready_read.zig");
const poll_once = @import("../../core/shared/poll_once.zig");

/// How long fx ask waits for answers still owed before an outside prompt and
/// at its end. The terminal answers in order, so once it took fx's output,
/// which came after the questions, the answers have come: the wait is only
/// for a terminal that has not read that far, or never answers.
pub const wait_ms: i64 = 250;
/// The longest one poll of the read waits, so a stop request ends it soon.
const poll_slice_ms: i64 = 25;
/// The most bytes one read takes as a delivery. The owed replies fit many
/// times; a longer paste comes as more deliveries, each dropped whole.
const delivery_bytes = 4096;
/// The most bytes one read of the late answers takes in all, a second bound
/// beside `wait_ms` for input that never stops.
const max_read_bytes = 4 * delivery_bytes;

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
    /// Bytes of the deliveries that were not only owed replies, such as a
    /// paste, keys typed, or the part of an answer cut by the probe's own
    /// read. They are dropped, each delivery whole.
    dropped_bytes: usize = 0,
    /// The read stopped at `max_read_bytes`: input may still wait, and it
    /// may be the rest of a paste whose start marker this read took.
    cut: bool = false,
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

    /// Reads from `fd` until a delivery with the last owed answer came, the
    /// wait passes at `deadline_ms`, `stop` is set, or the terminal hangs up.
    /// It never reads past the delivery with the last owed answer, and feeds
    /// every byte it reads to `marks`, so a paste that starts here and ends at
    /// a prompt is still one paste.
    ///
    /// The read is bounded by its deadline, checked on every pass, and by
    /// `max_read_bytes`, also while input keeps coming. What it leaves
    /// unread can never decide: a prompt drops
    /// the input that waits when it shows, and a line from a paste never
    /// answers it.
    pub fn readMarked(
        self: *LateAnswers,
        fd: std.posix.fd_t,
        deadline_ms: i64,
        stop: *const std.atomic.Value(bool),
        marks: *paste_marks.Tracker,
    ) Read {
        var read_bytes: usize = 0;
        var answer_bytes: usize = 0;
        const outcome = self.readUntilLast(fd, deadline_ms, stop, marks, &read_bytes, &answer_bytes);
        return .{
            .outcome = outcome,
            .answer_bytes = answer_bytes,
            .dropped_bytes = read_bytes - answer_bytes,
            .cut = outcome == .timed_out and read_bytes >= max_read_bytes,
        };
    }

    fn readUntilLast(
        self: *LateAnswers,
        fd: std.posix.fd_t,
        deadline_ms: i64,
        stop: *const std.atomic.Value(bool),
        marks: *paste_marks.Tracker,
        read_bytes: *usize,
        answer_bytes: *usize,
    ) Outcome {
        // Once a delivery was dropped, the deliveries after it in this read
        // may be the rest of the same paste, so none of them counts either.
        var tainted = false;
        // Past the deadline, what already waits is read once more, then the
        // read ends.
        var read_past_deadline = false;
        while (self.owed.plain_answer) {
            if (stop.load(.acquire)) return .stopped;
            if (read_bytes.* >= max_read_bytes) return .timed_out;
            const remaining_ms: i64 = @max(0, deadline_ms - io_mod.milliTimestamp());
            if (remaining_ms == 0) {
                if (read_past_deadline) return .timed_out;
                read_past_deadline = true;
            }
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            const polled = poll_once.pollOnce(&fds, @min(remaining_ms, poll_slice_ms)) catch return .hung_up;
            const ready = polled == .ready;
            if (!ready or fds[0].revents & std.posix.POLL.IN == 0) {
                if (ready and fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) return .hung_up;
                if (remaining_ms == 0 and polled != .interrupted) return .timed_out;
                continue;
            }
            var delivery: [delivery_bytes]u8 = undefined;
            const n = switch (readDelivery(fd, &delivery)) {
                .bytes => |count| count,
                .again => continue,
                .hung_up => return .hung_up,
            };
            read_bytes.* += n;
            _ = marks.feedAll(delivery[0..n]);
            if (tainted) {
                // Never its bytes: they may be a secret someone pasted.
                debug_trace.logf("ask", "late probe answers: delivery dropped bytes={d} reason=after a dropped delivery", .{n});
                continue;
            }
            const taken = self.takeDelivery(delivery[0..n]);
            answer_bytes.* += taken;
            if (taken == 0) tainted = true;
        }
        return .taken;
    }

    /// Takes `delivery` as owed answers when every byte of it is a whole
    /// owed reply, and returns its length; else drops it whole, puts the
    /// match back as it was before it, and returns 0.
    fn takeDelivery(self: *LateAnswers, delivery: []const u8) usize {
        const before = self.owed;
        var replies: usize = 0;
        for (delivery) |byte| replies += self.owed.take(byte);
        if (replies == delivery.len) return replies;
        self.owed = before;
        // Never its bytes: they may be a secret someone pasted.
        debug_trace.logf("ask", "late probe answers: delivery dropped bytes={d} reason=not only owed replies", .{delivery.len});
        return 0;
    }

    const DeliveryRead = union(enum) { bytes: usize, again, hung_up };

    /// One read(2) of `fd` after a ready poll (`ready_read.afterReady`).
    fn readDelivery(fd: std.posix.fd_t, delivery: []u8) DeliveryRead {
        return switch (ready_read.afterReady(std.posix.read(fd, delivery))) {
            .bytes => |n| .{ .bytes = n },
            .again => .again,
            .ended, .failed => .hung_up,
        };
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

/// Puts `quiet` on the terminal `fd` at once, without dropping unread input:
/// an answer that came after the probe's deadline may already wait, and it
/// is one of the answers now owed, which the read takes.
pub fn holdQuietMode(fd: std.posix.fd_t, quiet: std.posix.termios) !void {
    try io_mod.tcsetattr(fd, .NOW, quiet);
}

/// Traces how a read of the owed answers ended, at `at`, and what it dropped.
pub fn trace(at: []const u8, result: Read) void {
    switch (result.outcome) {
        .taken => debug_trace.logf("ask", "late probe answers read at={s} answer_bytes={d}", .{ at, result.answer_bytes }),
        .timed_out => debug_trace.logf("ask", "late probe answers not all came within {d} ms at={s} answer_bytes={d}: the terminal's mode goes back, and an answer may still arrive", .{ wait_ms, at, result.answer_bytes }),
        .stopped => debug_trace.logf("ask", "late probe answers not read at={s}: a cancel stopped the read", .{at}),
        .hung_up => debug_trace.logf("ask", "late probe answers not read at={s}: the terminal hung up", .{at}),
    }
    if (result.dropped_bytes > 0) {
        debug_trace.logf("ask", "late probe answers read dropped bytes={d} at={s} reason=deliveries that were not only owed replies", .{ result.dropped_bytes, at });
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

test "late answers that come as their own delivery are taken, and a later delivery stays for the next reader" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, true);
    try writeAll(fds[1], light_reply ++ fence ++ cursor_answer);
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 1000, &stop, &marks);
    try testing.expectEqual(Outcome.taken, result.outcome);
    try testing.expectEqual(light_reply.len + fence.len + cursor_answer.len, result.answer_bytes);
    try testing.expectEqual(@as(usize, 0), result.dropped_bytes);
    try writeAll(fds[1], "zq");
    var rest: [8]u8 = undefined;
    const n = try std.posix.read(fds[0], &rest);
    try testing.expectEqualStrings("zq", rest[0..n]);
}

test "a delivery with keys before or between the owed answers is dropped whole, and its answers count for nothing" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, true);
    const delivery = "k" ++ light_reply ++ "x" ++ fence ++ cursor_answer;
    try writeAll(fds[1], delivery);
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 60, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expectEqual(@as(usize, 0), result.answer_bytes);
    try testing.expectEqual(delivery.len, result.dropped_bytes);
    try testing.expect(answers.owed.plain_answer);
}

/// Reads the late answers from a pipe that got `delivery` in one write, and
/// checks that no byte of it was taken as an answer and none stays unread.
fn expectDroppedWhole(delivery: []const u8) !void {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    try writeAll(fds[1], delivery);
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 60, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expectEqual(@as(usize, 0), result.answer_bytes);
    try testing.expectEqual(delivery.len, result.dropped_bytes);
    try testing.expect(answers.owed.plain_answer);
    var fds_poll = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds_poll, 0));
}

test "a cursor report forged inside pasted text is no answer: the paste is dropped whole and no byte of it stays" {
    try expectDroppedWhole("no thanks" ++ "\x1b[1;1R" ++ "y\r");
}

test "a cursor report forged inside a bracketed paste is no answer: the paste is dropped whole and no byte of it stays" {
    try expectDroppedWhole("\x1b[200~" ++ "no thanks" ++ "\x1b[1;1R" ++ "y\r" ++ "\x1b[201~");
}

/// Whether bytes wait unread in the pipe `fd`.
fn hasUnread(fd: std.posix.fd_t) bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return false;
    return ready > 0 and fds[0].revents & std.posix.POLL.IN != 0;
}

test "an answer split across two deliveries is not taken, and the read gives up at its deadline" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    const Split = struct {
        // The rest comes only once the read took the first part, so the two
        // parts are two deliveries.
        fn rest(read_fd: std.posix.fd_t, write_fd: std.posix.fd_t) void {
            // A failed yield only spins once more.
            while (hasUnread(read_fd)) std.Thread.yield() catch {};
            // A failed write leaves the answer cut, which the test's checks
            // still hold for: no answer is taken.
            writeAll(write_fd, cursor_answer[4..]) catch {};
        }
    };
    try writeAll(fds[1], cursor_answer[0..4]);
    var rest = try std.Io.concurrent(io_mod.getIo(), Split.rest, .{ fds[0], fds[1] });
    defer rest.await(io_mod.getIo());
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 300, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expectEqual(@as(usize, 0), result.answer_bytes);
    try testing.expectEqual(cursor_answer.len, result.dropped_bytes);
    try testing.expect(answers.owed.plain_answer);
}

test "after a dropped delivery, owed replies in a later delivery of the same read are not taken either" {
    const fds = try testPipe();
    defer closePipe(fds);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    const Later = struct {
        // The answer comes only once the read took the key, so it is a
        // delivery of its own.
        fn answer(read_fd: std.posix.fd_t, write_fd: std.posix.fd_t) void {
            // A failed yield only spins once more.
            while (hasUnread(read_fd)) std.Thread.yield() catch {};
            // A failed write leaves no answer, which the checks still hold for.
            writeAll(write_fd, cursor_answer) catch {};
        }
    };
    try writeAll(fds[1], "k");
    var later = try std.Io.concurrent(io_mod.getIo(), Later.answer, .{ fds[0], fds[1] });
    defer later.await(io_mod.getIo());
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 300, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expectEqual(@as(usize, 0), result.answer_bytes);
    try testing.expectEqual(1 + cursor_answer.len, result.dropped_bytes);
    try testing.expect(answers.owed.plain_answer);
}

test "a terminal that never answers ends the read at its deadline, and a stop request ends it at once" {
    const fds = try testPipe();
    defer closePipe(fds);
    var stop = std.atomic.Value(bool).init(false);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    const started = io_mod.milliTimestamp();
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], started + 60, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(io_mod.milliTimestamp() - started >= 60);
    try testing.expect(answers.owed.plain_answer);

    stop.store(true, .release);
    marks = .{};
    const stopped = answers.readMarked(fds[0], io_mod.milliTimestamp() + 10_000, &stop, &marks);
    try testing.expectEqual(Outcome.stopped, stopped.outcome);
}

test "a terminal that hangs up ends the read" {
    const fds = try testPipe();
    defer _ = std.c.close(fds[0]);
    _ = std.c.close(fds[1]);
    var stop = std.atomic.Value(bool).init(false);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    var marks: paste_marks.Tracker = .{};
    try testing.expectEqual(Outcome.hung_up, answers.readMarked(fds[0], io_mod.milliTimestamp() + 10_000, &stop, &marks).outcome);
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

const test_pty = @import("../../core/shared/test_pty.zig");

test "an answer that already waits when the quiet mode starts stays for the late-answer read" {
    if (!test_pty.supports_test_pty) return error.SkipZigTest;
    const pty = try test_pty.TestPty.open();
    defer pty.close();
    // The probe's raw mode: the answer waits as bytes, with no line to end.
    const own = try io_mod.tcgetattr(pty.slave);
    var raw = own;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    try io_mod.tcsetattr(pty.slave, .NOW, raw);
    try writeAll(pty.master, cursor_answer);
    var fds = [_]std.posix.pollfd{.{ .fd = pty.slave, .events = std.posix.POLL.IN, .revents = 0 }};
    try testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 1000));

    try holdQuietMode(pty.slave, quietMode(own));
    var answers: LateAnswers = .{};
    answers.note(own, true);
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(pty.slave, io_mod.milliTimestamp() + 1000, &stop, &marks);
    try testing.expectEqual(Outcome.taken, result.outcome);
    try testing.expectEqual(cursor_answer.len, result.answer_bytes);
    try testing.expectEqual(@as(usize, 0), result.dropped_bytes);
}

test "a read that finds nothing on a terminal that reads without waiting waits again" {
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = std.c.close(fds[0]);
    var write_open = true;
    defer if (write_open) {
        _ = std.c.close(fds[1]);
    };
    var delivery: [delivery_bytes]u8 = undefined;
    try testing.expectEqual(LateAnswers.DeliveryRead.again, LateAnswers.readDelivery(fds[0], &delivery));
    try writeAll(fds[1], "k");
    try testing.expectEqual(LateAnswers.DeliveryRead{ .bytes = 1 }, LateAnswers.readDelivery(fds[0], &delivery));
    _ = std.c.close(fds[1]);
    write_open = false;
    // With no writer left, the read finds the end: the terminal hung up.
    try testing.expectEqual(LateAnswers.DeliveryRead.hung_up, LateAnswers.readDelivery(fds[0], &delivery));
}

test "input that never stops ends the read soon after its deadline, and within a byte bound" {
    const fds = try testPipe();
    defer closePipe(fds);
    const Stream = struct {
        /// Writes keys, never a reply, until the read ended or 3 s passed.
        fn keys(write_fd: std.posix.fd_t, done: *const std.atomic.Value(bool)) void {
            const chunk: [256]u8 = @splat('k');
            const started = io_mod.awakeMilliTimestamp();
            while (!done.load(.acquire) and io_mod.awakeMilliTimestamp() - started < 3_000) {
                var out = [_]std.posix.pollfd{.{ .fd = write_fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                // A failed poll only tries once more.
                const ready = std.posix.poll(&out, 10) catch 0;
                if (ready == 0) continue;
                if (std.c.write(write_fd, &chunk, chunk.len) <= 0) return;
            }
        }
    };
    var done = std.atomic.Value(bool).init(false);
    var stream = try std.Io.concurrent(io_mod.getIo(), Stream.keys, .{ fds[1], &done });
    defer stream.await(io_mod.getIo());
    defer done.store(true, .release);
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    var stop = std.atomic.Value(bool).init(false);
    const started = io_mod.milliTimestamp();
    // An unbounded read ran 1.5 s and 1.5 MB past a 250 ms bound.
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], started + wait_ms, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(io_mod.milliTimestamp() - started < 1_000);
    try testing.expect(result.dropped_bytes <= 128 * 1024);
}

test "a read that stops at its byte bound says it cut the input, and the tracker keeps the paste it started open" {
    const fds = try testPipe();
    defer closePipe(fds);
    const start = "\x1b[200~";
    const line: [64]u8 = @splat('p');
    // More than the bound and one more delivery, so input always waits after it.
    const lines = (max_read_bytes + 2 * delivery_bytes) / line.len;
    const total = start.len + lines * line.len;
    const Paste = struct {
        /// A paste's start marker and more than the read takes, no end.
        fn write(write_fd: std.posix.fd_t, count: usize) void {
            writeAll(write_fd, start) catch return;
            const chunk: [64]u8 = @splat('p');
            for (0..count) |_| writeAll(write_fd, &chunk) catch return;
        }
    };
    var writer = try std.Io.concurrent(io_mod.getIo(), Paste.write, .{ fds[1], lines });
    defer writer.await(io_mod.getIo());
    var answers: LateAnswers = .{};
    noteOwed(&answers, false);
    var stop = std.atomic.Value(bool).init(false);
    var marks: paste_marks.Tracker = .{};
    const result = answers.readMarked(fds[0], io_mod.milliTimestamp() + 2_000, &stop, &marks);
    try testing.expectEqual(Outcome.timed_out, result.outcome);
    try testing.expect(result.cut);
    try testing.expect(marks.inside);
    // The rest of the paste waits for its reader.
    const taken = result.answer_bytes + result.dropped_bytes;
    try testing.expect(taken < total);
    var left = total - taken;
    var rest: [4096]u8 = undefined;
    while (left > 0) {
        const n = std.c.read(fds[0], &rest, @min(rest.len, left));
        if (n <= 0) return error.TestRestMissing;
        left -= @intCast(n);
    }
}
