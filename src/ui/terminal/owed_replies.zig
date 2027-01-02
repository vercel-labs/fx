//! The replies to fx's launch queries that the terminal still owes when a
//! launch read stopped because the launch hold could take no more while bytes
//! waited (`launch_cursor.zig`). They wait in the terminal behind the bytes
//! that filled the hold, so the input loop reads them in the delivery that
//! the hold left open, maybe right after a paste's end marker. The paste
//! guard drops every byte there, and `Owed` tells it
//! which of those bytes were a whole owed reply, so the guard says it ignored
//! input only when something else came after the paste. The match only
//! counts bytes: it never gives one back, ends a delivery, or lets the paste
//! go on, so a reply shaped like one of these in a clipboard changes nothing
//! but the notice.
//!
//! fx ask's probe owes the same replies when it gives up before the terminal
//! answers: the background reply and its fence, then the answer to its plain
//! cursor query, which it asks last. `ask_presentation.zig` reads them when
//! they come, so the pty never echoes them into fx's output and the shell
//! never reads them.

const std = @import("std");
const cursor_probe = @import("cursor_probe.zig");
const theme_protocol = @import("theme_protocol.zig");

/// Where a background reply starts, as the background probe finds it
/// (`theme_detection.backgroundReplySpan`).
const background_reply_prefix = "\x1b]11;";
/// The longest background reply or fence that a match keeps: the room the
/// background probe had for them before it read as much as the hold takes.
const max_sequence_bytes = 192;

pub const Owed = struct {
    /// The answer to the launch cursor query. The cursor wait stopped at a
    /// full hold before it came.
    answer: bool = false,
    /// The background reply. The background probe stopped at its full
    /// buffer before the reply and its fence came.
    background_reply: bool = false,
    /// The device attributes fence after the background query. It is the
    /// terminal's last reply to that query, so it ends the background reply
    /// too.
    fence: bool = false,
    /// The answer to fx ask's plain cursor query (`ESC [ 6 n`), one
    /// `ESC [ row ; col R`. fx ask asks it after every other query, so the
    /// terminal answers it last, and it ends every reply before it.
    plain_answer: bool = false,
    /// Matches the answer as the cursor wait matches it.
    answer_match: cursor_probe.Parser = .{},
    /// The bytes since the escape that may start a background reply or the
    /// fence.
    sequence: [max_sequence_bytes]u8 = undefined,
    sequence_len: u8 = 0,

    pub fn any(self: *const Owed) bool {
        return self.answer or self.background_reply or self.fence or self.plain_answer;
    }

    /// fx ask's cursor wait ended before the answer came, so it waits in the
    /// terminal behind any other reply still owed.
    pub fn owePlainAnswer(self: *Owed) void {
        self.plain_answer = true;
    }

    /// The cursor wait stopped at a full hold, so the answer waits in the
    /// terminal.
    pub fn oweAnswer(self: *Owed) void {
        self.answer = true;
        self.restartAnswerMatch();
    }

    /// The background probe stopped at its full buffer before its fence, so
    /// the fence waits in the terminal, and so does the background reply
    /// when `reply` is true.
    pub fn oweBackground(self: *Owed, reply: bool) void {
        self.fence = true;
        self.background_reply = reply;
    }

    /// The delivery that the hold left open is over, so no owed reply can
    /// follow a paste's end in it.
    pub fn end(self: *Owed) void {
        self.* = .{};
    }

    /// A paste's end marker came: the match starts over, so no reply is
    /// made of bytes from two pastes' suffixes.
    pub fn restart(self: *Owed) void {
        self.sequence_len = 0;
        if (self.answer) self.restartAnswerMatch();
    }

    /// One byte that came after a paste's end marker in the same delivery.
    /// Returns how many bytes, this one the last, were a whole owed reply,
    /// or 0. Each owed reply is matched once.
    pub fn take(self: *Owed, byte: u8) usize {
        if (self.answer) {
            const kept = @as(usize, self.answer_match.pending_response_len) + self.answer_match.candidate_len;
            if (self.answer_match.feed(byte) == .position) {
                self.answer = false;
                self.sequence_len = 0;
                return kept + 1;
            }
        }
        if (!self.background_reply and !self.fence and !self.plain_answer) return 0;
        return self.takeSequenceByte(byte);
    }

    fn restartAnswerMatch(self: *Owed) void {
        self.answer_match = .{};
        // A parser that has not begun can always begin, and nothing polls
        // this one, so it waits until the answer comes.
        self.answer_match.begin(.ansi_tagged, std.math.maxInt(i64)) catch unreachable;
    }

    fn takeSequenceByte(self: *Owed, byte: u8) usize {
        if (self.sequence_len == 0 and byte != 0x1b) return 0;
        // A sequence this long is no reply; a new one can start with this byte.
        if (self.sequence_len == self.sequence.len) {
            self.sequence_len = 0;
            if (byte != 0x1b) return 0;
        }
        self.sequence[self.sequence_len] = byte;
        self.sequence_len += 1;
        while (self.sequence_len > 0) {
            const sequence = self.sequence[0..self.sequence_len];
            switch (self.classify(sequence)) {
                .prefix => return 0,
                .background_reply => {
                    self.background_reply = false;
                    self.sequence_len = 0;
                    return sequence.len;
                },
                .fence => {
                    self.background_reply = false;
                    self.fence = false;
                    self.sequence_len = 0;
                    return sequence.len;
                },
                .plain_answer => {
                    // The last answer: no reply before it can still come.
                    self.background_reply = false;
                    self.fence = false;
                    self.plain_answer = false;
                    self.sequence_len = 0;
                    return sequence.len;
                },
                .other => self.dropToNextEscape(),
            }
        }
        return 0;
    }

    const Class = enum { prefix, background_reply, fence, plain_answer, other };

    fn classify(self: *const Owed, sequence: []const u8) Class {
        if (self.fence) switch (theme_protocol.classifyPrimaryDeviceAttributes(sequence)) {
            .complete => return .fence,
            .pending => return .prefix,
            .invalid => {},
        };
        if (self.plain_answer) switch (classifyPlainAnswer(sequence)) {
            .complete => return .plain_answer,
            .prefix => return .prefix,
            .invalid => {},
        };
        if (!self.background_reply) return .other;
        if (std.mem.startsWith(u8, background_reply_prefix, sequence)) return .prefix;
        if (!std.mem.startsWith(u8, sequence, background_reply_prefix)) return .other;
        // The reply ends at its BEL or its `ESC \`, and holds no other escape.
        const body = sequence[background_reply_prefix.len..];
        const last = body[body.len - 1];
        const escape = std.mem.findScalar(u8, body, 0x1b) orelse return if (last == 0x07) .background_reply else .prefix;
        if (escape + 1 == body.len) return .prefix;
        if (escape + 2 == body.len and last == '\\') return .background_reply;
        return .other;
    }

    /// Drops the sequence's bytes up to its next escape, which may start an
    /// owed reply.
    fn dropToNextEscape(self: *Owed) void {
        const next = std.mem.findScalar(u8, self.sequence[1..self.sequence_len], 0x1b) orelse {
            self.sequence_len = 0;
            return;
        };
        const start = next + 1;
        const rest_len = self.sequence_len - start;
        @memmove(self.sequence[0..rest_len], self.sequence[start..self.sequence_len]);
        self.sequence_len = @intCast(rest_len);
    }
};

/// Allocation-free filter for late terminal protocol replies arriving
/// mid-bracketed-paste while an exact query of that kind is still outstanding
/// and unexpired (`RULES.md` A4, RULES D9).
///
/// Only acts for reply kinds explicitly permitted in `AllowedReplies` (driven by
/// `theme_monitor`'s live outstanding query deadlines):
/// - OSC 11 background reply (`ESC ] 11 ; rgb: r/g/b (ST | BEL)`, never query `?`)
/// - DA1 primary device attributes reply (`ESC [ ? Ps ; ... c`)
/// - DEC mode 2031 color-scheme report (`ESC [ ? 997 ; 1 n` / `2 n`)
///
/// Cursor position replies (CPR) are never stripped here: in-flight launch and
/// native-clear CPR queries are owned directly by `terminal_launch_cursor` and
/// `terminal_cursor_probe` ahead of active paste transport.
///
/// When `allowed.any()` is false (settled session or expired deadlines), every
/// byte passes through untouched so pasted terminal logs and fixtures remain
/// byte-exact (`RULES.md` D9).
pub const PasteReplyFilter = struct {
    const osc11_rgb_prefix = "\x1b]11;rgb:";
    const dark_scheme_report = "\x1b[?997;1n";
    const light_scheme_report = "\x1b[?997;2n";
    const max_buf_bytes = 64;

    pub const AllowedReplies = struct {
        cpr_pair: bool = false,
        osc11_background: bool = false,
        da1: bool = false,
        color_scheme_report: bool = false,

        pub fn any(self: AllowedReplies) bool {
            return self.cpr_pair or self.osc11_background or self.da1 or self.color_scheme_report;
        }
    };

    const StrippedKind = enum {
        cpr_pair,
        osc11_background,
        da1,
        color_scheme_report,
    };

    const Consumed = struct {
        kind: StrippedKind,
        bytes: usize,
    };

    const max_cpr_half_bytes = 16;

    const ForwardBytes = struct {
        storage: [max_cpr_half_bytes + max_buf_bytes + 1]u8 = undefined,
        len: u8 = 0,

        pub fn slice(self: *const ForwardBytes) []const u8 {
            return self.storage[0..self.len];
        }

        fn appendSlice(self: *ForwardBytes, bytes: []const u8) void {
            std.debug.assert(@as(usize, self.len) + bytes.len <= self.storage.len);
            @memcpy(self.storage[self.len..][0..bytes.len], bytes);
            self.len += @intCast(bytes.len);
        }
    };

    const FeedResult = union(enum) {
        /// Fast path: ordinary non-ESC byte (or no queries outstanding) with no buffered candidate.
        pass,
        /// Byte held while classifying a candidate reply prefix for an outstanding query.
        pending,
        /// Complete expected terminal reply matched and stripped from paste text.
        consumed: Consumed,
        /// Non-reply bytes to deliver into the paste buffer in wire order.
        forward: ForwardBytes,
    };

    buf: [max_buf_bytes]u8 = undefined,
    len: u8 = 0,
    cpr_first: [max_cpr_half_bytes]u8 = undefined,
    cpr_first_len: u8 = 0,
    cpr_first_row: u16 = 0,

    fn hasPending(self: *const PasteReplyFilter) bool {
        return self.len > 0 or self.cpr_first_len > 0;
    }

    pub fn reset(self: *PasteReplyFilter) void {
        self.len = 0;
        self.cpr_first_len = 0;
        self.cpr_first_row = 0;
    }

    fn flush(self: *PasteReplyFilter) ForwardBytes {
        var out: ForwardBytes = .{};
        if (self.cpr_first_len > 0) {
            out.appendSlice(self.cpr_first[0..self.cpr_first_len]);
            self.cpr_first_len = 0;
            self.cpr_first_row = 0;
        }
        if (self.len > 0) {
            out.appendSlice(self.buf[0..self.len]);
            self.len = 0;
        }
        return out;
    }

    pub fn feed(self: *PasteReplyFilter, byte: u8, allowed: AllowedReplies) FeedResult {
        if (!allowed.any()) {
            if (!self.hasPending()) return .pass;
            var out = self.flush();
            out.appendSlice(&.{byte});
            return .{ .forward = out };
        }

        if (self.cpr_first_len > 0) {
            if (!allowed.cpr_pair) {
                var out = self.flush();
                out.appendSlice(&.{byte});
                return .{ .forward = out };
            }
            return self.feedAfterFirstCpr(byte, allowed);
        }

        if (self.len == 0) {
            if (byte != 0x1b) return .pass;
            self.buf[0] = 0x1b;
            self.len = 1;
            return .pending;
        }

        return self.feedCandidate(byte, allowed);
    }

    fn feedAfterFirstCpr(self: *PasteReplyFilter, byte: u8, allowed: AllowedReplies) FeedResult {
        if (self.len == 0) {
            if (byte == 0x1b) {
                self.buf[0] = 0x1b;
                self.len = 1;
                return .pending;
            }
            var out: ForwardBytes = .{};
            out.appendSlice(self.cpr_first[0..self.cpr_first_len]);
            out.appendSlice(&.{byte});
            self.cpr_first_len = 0;
            self.cpr_first_row = 0;
            return .{ .forward = out };
        }

        if (self.len < max_cpr_half_bytes) {
            self.buf[self.len] = byte;
            self.len += 1;
            switch (classifyTaggedCprHalf(self.buf[0..self.len], 2, self.cpr_first_row)) {
                .prefix => return .pending,
                .complete => {
                    const total = @as(usize, self.cpr_first_len) + self.len;
                    self.reset();
                    return .{ .consumed = .{ .kind = .cpr_pair, .bytes = total } };
                },
                .invalid => {},
            }
        } else {
            var out = self.flush();
            if (byte == 0x1b) {
                self.buf[0] = 0x1b;
                self.len = 1;
            } else {
                out.appendSlice(&.{byte});
            }
            return .{ .forward = out };
        }

        var out: ForwardBytes = .{};
        out.appendSlice(self.cpr_first[0..self.cpr_first_len]);
        self.cpr_first_len = 0;
        self.cpr_first_row = 0;

        var scratch: [max_buf_bytes]u8 = undefined;
        const scratch_len = self.len;
        @memcpy(scratch[0..scratch_len], self.buf[0..scratch_len]);
        self.len = 0;

        for (scratch[0..scratch_len]) |b| {
            switch (self.feed(b, allowed)) {
                .pass => out.appendSlice(&.{b}),
                .pending, .consumed => {},
                .forward => |more| out.appendSlice(more.slice()),
            }
        }
        return if (out.len > 0) .{ .forward = out } else .pending;
    }

    fn feedCandidate(self: *PasteReplyFilter, byte: u8, allowed: AllowedReplies) FeedResult {
        if (self.len == 1 and byte == 0x1b) {
            var out: ForwardBytes = .{};
            out.appendSlice(&.{0x1b});
            return .{ .forward = out };
        }
        if (self.len == max_buf_bytes) {
            var out = self.flush();
            if (byte == 0x1b) {
                self.buf[0] = 0x1b;
                self.len = 1;
            } else {
                out.appendSlice(&.{byte});
            }
            return .{ .forward = out };
        }

        self.buf[self.len] = byte;
        self.len += 1;
        const cand = self.buf[0..self.len];

        var osc11_prefix = false;
        if (allowed.osc11_background) {
            switch (classifyOsc11Background(cand)) {
                .complete => {
                    const total = self.len;
                    self.len = 0;
                    return .{ .consumed = .{ .kind = .osc11_background, .bytes = total } };
                },
                .prefix => osc11_prefix = true,
                .invalid => {},
            }
        }

        var scheme_prefix = false;
        if (allowed.color_scheme_report) {
            if (std.mem.eql(u8, cand, dark_scheme_report) or std.mem.eql(u8, cand, light_scheme_report)) {
                const total = self.len;
                self.len = 0;
                return .{ .consumed = .{ .kind = .color_scheme_report, .bytes = total } };
            }
            scheme_prefix = std.mem.startsWith(u8, dark_scheme_report, cand) or
                std.mem.startsWith(u8, light_scheme_report, cand);
        }

        var da1_prefix = false;
        if (allowed.da1) {
            switch (theme_protocol.classifyPrimaryDeviceAttributes(cand)) {
                .complete => {
                    const total = self.len;
                    self.len = 0;
                    return .{ .consumed = .{ .kind = .da1, .bytes = total } };
                },
                .pending => da1_prefix = true,
                .invalid => {},
            }
        }

        var cpr_prefix = false;
        if (allowed.cpr_pair) {
            switch (classifyTaggedCprHalf(cand, 1, null)) {
                .complete => |row| {
                    @memcpy(self.cpr_first[0..cand.len], cand);
                    self.cpr_first_len = @intCast(cand.len);
                    self.cpr_first_row = row;
                    self.len = 0;
                    return .pending;
                },
                .prefix => cpr_prefix = true,
                .invalid => {},
            }
        }

        if (osc11_prefix or scheme_prefix or da1_prefix or cpr_prefix) return .pending;

        var out: ForwardBytes = .{};
        if (byte == 0x1b and self.len > 1) {
            out.appendSlice(self.buf[0 .. self.len - 1]);
            self.buf[0] = 0x1b;
            self.len = 1;
        } else {
            out.appendSlice(cand);
            self.len = 0;
        }
        return .{ .forward = out };
    }

    const CprHalfStatus = union(enum) {
        invalid,
        prefix,
        complete: u16,
    };

    fn classifyTaggedCprHalf(bytes: []const u8, expected_col: u8, expected_row: ?u16) CprHalfStatus {
        if (bytes.len == 0 or bytes[0] != 0x1b) return .invalid;
        if (bytes.len == 1) return .prefix;
        if (bytes[1] != '[') return .invalid;
        var row: u32 = 0;
        var row_digits: usize = 0;
        var index: usize = 2;
        while (index < bytes.len and std.ascii.isDigit(bytes[index])) : (index += 1) {
            row_digits += 1;
            if (row_digits > 5) return .invalid;
            row = row * 10 + (bytes[index] - '0');
            if (row > std.math.maxInt(u16)) return .invalid;
        }
        if (index == bytes.len) return .prefix;
        if (row_digits == 0 or row == 0) return .invalid;
        if (expected_row) |want| {
            if (row != want) return .invalid;
        }
        if (bytes[index] != ';') return .invalid;
        index += 1;
        if (index == bytes.len) return .prefix;
        if (bytes[index] != '0' + expected_col) return .invalid;
        index += 1;
        if (index == bytes.len) return .prefix;
        if (bytes[index] != 'R') return .invalid;
        return if (index + 1 == bytes.len) .{ .complete = @intCast(row) } else .invalid;
    }

    const Osc11Status = enum { invalid, prefix, complete };

    fn classifyOsc11Background(bytes: []const u8) Osc11Status {
        if (std.mem.startsWith(u8, osc11_rgb_prefix, bytes)) return .prefix;
        if (!std.mem.startsWith(u8, bytes, osc11_rgb_prefix)) return .invalid;
        if (theme_protocol.parseOsc11Response(bytes) != null) return .complete;
        if (bytes.len >= 48) return .invalid;
        const body = bytes[osc11_rgb_prefix.len..];
        var slashes: u8 = 0;
        var component_digits: u8 = 0;
        var saw_esc = false;
        for (body) |b| {
            if (saw_esc) return .invalid;
            if (b == 0x1b) {
                if (slashes != 2 or component_digits == 0) return .invalid;
                saw_esc = true;
            } else if (b == '/') {
                if (slashes >= 2 or component_digits == 0) return .invalid;
                slashes += 1;
                component_digits = 0;
            } else if (std.ascii.isHex(b)) {
                if (component_digits >= 4) return .invalid;
                component_digits += 1;
            } else {
                return .invalid;
            }
        }
        return .prefix;
    }
};

const PlainAnswer = enum { prefix, complete, invalid };

/// Whether `sequence`, which starts at an escape, is the answer to a plain
/// cursor query, `ESC [ row ; col R`, or can still become one.
fn classifyPlainAnswer(sequence: []const u8) PlainAnswer {
    const max_digits = 5;
    if (sequence.len == 0 or sequence[0] != 0x1b) return .invalid;
    if (sequence.len == 1) return .prefix;
    if (sequence[1] != '[') return .invalid;
    var digits: usize = 0;
    var row_done = false;
    const body = sequence[2..];
    for (body, 0..) |byte, index| {
        switch (byte) {
            '0'...'9' => {
                digits += 1;
                if (digits > max_digits) return .invalid;
            },
            ';' => {
                if (row_done or digits == 0) return .invalid;
                row_done = true;
                digits = 0;
            },
            // The answer ends at its `R`: any byte after it makes the slice
            // no answer, for a caller that reads a whole slice.
            'R' => return if (row_done and digits > 0 and index + 1 == body.len) .complete else .invalid,
            else => return .invalid,
        }
    }
    return .prefix;
}

// --- tests ---

const testing = std.testing;
const answer_row_3 = "\x1b[3;1R\x1b[3;2R";

test "a plain cursor answer is complete only when it ends at its R" {
    try testing.expectEqual(PlainAnswer.complete, classifyPlainAnswer("\x1b[12;1R"));
    try testing.expectEqual(PlainAnswer.invalid, classifyPlainAnswer("\x1b[12;1Rx"));
    try testing.expectEqual(PlainAnswer.invalid, classifyPlainAnswer("\x1b[12;1R\x1b[3;1R"));
    try testing.expectEqual(PlainAnswer.prefix, classifyPlainAnswer("\x1b[12;1"));
}
const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const fence = "\x1b[?62;22c";

/// Feeds `bytes` as a paste's suffix and returns how many of them were owed replies.
fn takeAll(owed: *Owed, bytes: []const u8) usize {
    var taken: usize = 0;
    for (bytes) |byte| taken += owed.take(byte);
    return taken;
}

test "fx ask's owed plain cursor answer is matched whole, once, and ends the replies before it" {
    const plain = "\x1b[12;1R";
    var owed: Owed = .{};
    owed.oweBackground(true);
    owed.owePlainAnswer();
    try testing.expect(owed.any());
    // A key, the background reply, a key between the answers, the fence, then the cursor answer.
    try testing.expectEqual(light_reply.len + fence.len + plain.len, takeAll(&owed, "k" ++ light_reply ++ "x" ++ fence ++ plain));
    try testing.expect(!owed.any());
    // The terminal answers once, so a second answer is not owed.
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, plain));

    // A terminal that never answers the background query still answers the cursor last.
    var no_background: Owed = .{};
    no_background.oweBackground(true);
    no_background.owePlainAnswer();
    try testing.expectEqual(plain.len, takeAll(&no_background, plain));
    try testing.expect(!no_background.any());
}

test "bytes shaped only in part like a plain cursor answer are no answer" {
    var owed: Owed = .{};
    owed.owePlainAnswer();
    for ([_][]const u8{ "\x1b[12R", "\x1b[;1R", "\x1b[1;R", "\x1b[1;2;3R", "\x1b[123456;1R", "\x1b[?1;2c", "\x1b[1;2H" }) |bytes| {
        try testing.expectEqual(@as(usize, 0), takeAll(&owed, bytes));
        try testing.expect(owed.plain_answer);
    }
    // A cut answer then a whole one: only the whole one counts.
    try testing.expectEqual(@as(usize, 7), takeAll(&owed, "\x1b[3;" ++ "\x1b[12;1R"));
    try testing.expect(!owed.any());
}

test "nothing is owed until a launch read stops at a full hold" {
    var owed: Owed = .{};
    owed.restart();
    try testing.expect(!owed.any());
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, answer_row_3 ++ light_reply ++ fence));
}

test "an owed cursor answer is matched whole, once" {
    var owed: Owed = .{};
    owed.oweAnswer();
    owed.restart();
    try testing.expectEqual(answer_row_3.len, takeAll(&owed, answer_row_3));
    try testing.expect(!owed.any());
    // The terminal answers once, so a second answer is not owed.
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, answer_row_3));
}

test "the owed replies are matched around other bytes, which stay counted" {
    var owed: Owed = .{};
    owed.oweAnswer();
    owed.oweBackground(true);
    owed.restart();
    const bytes = "EVIL" ++ answer_row_3 ++ "\r" ++ light_reply ++ "x" ++ fence ++ "\x1b[201~";
    try testing.expectEqual(answer_row_3.len + light_reply.len + fence.len, takeAll(&owed, bytes));
    try testing.expect(!owed.any());
}

test "an owed background reply ends at its BEL or at its ESC backslash, and the fence ends what the probe is owed" {
    for ([_][]const u8{ "\x1b]11;rgb:0000/0000/0000\x07", light_reply }) |reply| {
        var owed: Owed = .{};
        owed.oweBackground(true);
        owed.restart();
        try testing.expectEqual(reply.len, takeAll(&owed, reply));
        try testing.expect(owed.fence and !owed.background_reply);
        try testing.expectEqual(fence.len, takeAll(&owed, fence));
        try testing.expect(!owed.any());
    }
    // The fence is the terminal's last reply to the background query, so a reply after it is not owed.
    var late: Owed = .{};
    late.oweBackground(true);
    late.restart();
    try testing.expectEqual(fence.len, takeAll(&late, fence ++ light_reply));
}

test "a background reply that came before the probe stopped is not owed again" {
    var owed: Owed = .{};
    owed.oweBackground(false);
    owed.restart();
    try testing.expectEqual(fence.len, takeAll(&owed, light_reply ++ fence));
}

test "bytes shaped only in part like an owed reply are no reply" {
    var owed: Owed = .{};
    owed.oweAnswer();
    owed.oweBackground(true);
    owed.restart();
    // One half of the answer, replies with an escape inside, a fence cut by a key, and a reply with no end.
    const bytes = "\x1b[3;1Rx" ++ "\x1b]11;rgb:ff\x1bXff\x07" ++ "\x1b]11;rgb:ff\x1b\x07" ++ "\x1b[?62;2x2c" ++ "\x1b]11;rgb:ffff";
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, bytes));
    try testing.expect(owed.answer and owed.background_reply and owed.fence);
}

test "a match starts over at each paste's end, so a reply is never made of two pastes' bytes" {
    var owed: Owed = .{};
    owed.oweAnswer();
    owed.oweBackground(true);
    owed.restart();
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, "\x1b[3;1R\x1b[3;" ++ "\x1b]11;rgb:ffff/ffff/ff"));
    owed.restart();
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, "2R" ++ "ff\x1b\\"));
    try testing.expectEqual(answer_row_3.len, takeAll(&owed, answer_row_3));
}

test "a sequence longer than any owed reply is dropped, and the escape after it can start one" {
    var owed: Owed = .{};
    owed.oweBackground(true);
    owed.restart();
    const long: [max_sequence_bytes + 10]u8 = @splat('f');
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, background_reply_prefix ++ long));
    try testing.expectEqual(light_reply.len, takeAll(&owed, light_reply));
}

test "the end of the delivery the hold left open ends every owed reply" {
    var owed: Owed = .{};
    owed.oweAnswer();
    owed.oweBackground(true);
    owed.end();
    owed.restart();
    try testing.expect(!owed.any());
    try testing.expectEqual(@as(usize, 0), takeAll(&owed, answer_row_3 ++ light_reply ++ fence));
}

test "the owed reply match counts each owed reply at most once and only whole, in one paste's suffix, and nothing after its end, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzOwedReplies, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x01" ++ answer_row_3,
            // The terminal answers once, so a second answer is input.
            "\x01" ++ answer_row_3 ++ answer_row_3,
            "\x07EVIL" ++ answer_row_3 ++ "\r" ++ light_reply ++ "x" ++ fence ++ "\x1b[201~",
            // A paste's end starts the match over, and the end of the delivery ends it.
            "\x07\x1b[3;1R\x1b[3;\x00\x002R" ++ answer_row_3 ++ "\x00\x01" ++ light_reply ++ fence,
            "\x06\x1b]11;rgb:ff\x1bXff\x07\x1b[?62;2x2c" ++ fence ++ light_reply,
            // A reply cut by a paste's end is two pastes' bytes, so no reply.
            "\x06\x1b]11;rgb:ff\x00\x00ff\x1b\\" ++ fence,
            "\x06\x9b3;1R\x9b3;2R\x1b]11;\x07\x1b[?1c",
            // fx ask's late answers: a key, the background reply, a key, the fence, the cursor answer, then keys.
            "\x0ek" ++ light_reply ++ "x" ++ fence ++ "\x1b[12;1Rzq",
            // Empty interior DA1 parameter stays invalid; single trailing empty parameter is a valid fence.
            "\x0f2c\x1b[?62;;22c",
            "\x0f\x1b[?62;c",
        }) ++ @import("fuzz_corpus").owed_replies.*),
    });
}

test "every saved input of the owed_replies fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").owed_replies, owed_replies_input_bytes);
}

/// The most bytes of an input that `fuzzOwedReplies` reads. A saved input past it reads as empty.
const owed_replies_input_bytes = 4096;

/// One input: its first byte says what the terminal owes, bit 0 the answer, bit 1 the fence, and bit 2 the
/// background reply too, and bit 3 fx ask's plain cursor answer in place of the answer, as fx ask asks no tagged
/// query. Each byte after it came after a paste's end marker, except a 0 byte, which makes the byte
/// after it a step: 0 another paste's end marker came (`restart`), 1 the delivery the hold left open is over
/// (`end`), and 2 a 0 byte the terminal sent.
fn fuzzOwedReplies(_: void, smith: *std.testing.Smith) !void {
    var input: [owed_replies_input_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    if (len == 0) return;
    var owed: Owed = .{};
    if (input[0] & 8 != 0) owed.owePlainAnswer() else if (input[0] & 1 != 0) owed.oweAnswer();
    if (input[0] & 2 != 0) owed.oweBackground(input[0] & 4 != 0);
    const owed_answer = owed.answer;
    const owed_plain_answer = owed.plain_answer;
    const owed_background_reply = owed.background_reply;
    const owed_fence = owed.fence;
    owed.restart();

    // The bytes of the current paste's suffix, where the last reply counted in it ends, and whether its replies
    // came with no other byte between them.
    var suffix: [owed_replies_input_bytes]u8 = undefined;
    var suffix_len: usize = 0;
    var counted_end: usize = 0;
    var counted: usize = 0;
    var gapless = true;
    var answers: usize = 0;
    var background_replies: usize = 0;
    var fences: usize = 0;
    var plain_answers: usize = 0;
    var ended = false;
    var at: usize = 1;
    while (at < len) {
        const byte = input[at];
        at += 1;
        if (byte == 0) {
            if (at == len) break;
            const step = input[at] % 3;
            at += 1;
            switch (step) {
                0 => {
                    try expectSuffixCounted(suffix_len, counted, gapless);
                    owed.restart();
                    suffix_len = 0;
                    counted_end = 0;
                    counted = 0;
                    gapless = true;
                    continue;
                },
                1 => {
                    owed.end();
                    ended = true;
                    continue;
                },
                else => {},
            }
        }
        suffix[suffix_len] = byte;
        suffix_len += 1;
        const taken = owed.take(byte);
        if (taken == 0) continue;
        // Nothing counts once the delivery the hold left open is over, or after the plain cursor answer, the
        // last one fx ask asks for.
        try testing.expect(!ended and plain_answers == 0);
        // A reply is made of bytes after the last one counted, in this suffix only, so no byte counts twice.
        try testing.expect(taken <= suffix_len - counted_end);
        const start = suffix_len - taken;
        if (start != counted_end) gapless = false;
        // Only a whole reply of a kind the terminal owed counts, and the fence ends the background reply.
        switch (replyKind(suffix[start..suffix_len]) orelse return error.TestUnexpectedResult) {
            .answer => {
                try testing.expect(owed_answer);
                answers += 1;
            },
            .background_reply => {
                try testing.expect(owed_background_reply and fences == 0);
                background_replies += 1;
            },
            .fence => {
                try testing.expect(owed_fence);
                fences += 1;
            },
            .plain_answer => {
                try testing.expect(owed_plain_answer);
                plain_answers += 1;
            },
        }
        counted_end = suffix_len;
        counted += taken;
    }
    try expectSuffixCounted(suffix_len, counted, gapless);
    // Each owed reply counts at most once.
    try testing.expect(answers <= 1 and background_replies <= 1 and fences <= 1 and plain_answers <= 1);
}

/// A suffix whose every byte counted is made only of owed replies, one after another.
fn expectSuffixCounted(suffix_len: usize, counted: usize, gapless: bool) !void {
    try testing.expect(counted <= suffix_len);
    if (counted == suffix_len) try testing.expect(gapless);
}

const ReplyKind = enum { answer, background_reply, fence, plain_answer };

/// Which owed reply `bytes` is whole, read on its own, not through `Owed`: the cursor answer at columns 1 and 2 of
/// one row, a background reply that ends at its first BEL or `ESC \`, or a device attributes fence. Null for any
/// other bytes.
fn replyKind(bytes: []const u8) ?ReplyKind {
    if (isCursorAnswer(bytes)) return .answer;
    if (classifyPlainAnswer(bytes) == .complete) return .plain_answer;
    if (std.mem.startsWith(u8, bytes, background_reply_prefix)) {
        const body = bytes[background_reply_prefix.len..];
        const terminator_len: usize = if (std.mem.endsWith(u8, body, "\x07")) 1 else if (std.mem.endsWith(u8, body, "\x1b\\")) 2 else return null;
        const text = body[0 .. body.len - terminator_len];
        if (std.mem.findScalar(u8, text, 0x07) != null or std.mem.findScalar(u8, text, 0x1b) != null) return null;
        return .background_reply;
    }
    if (std.mem.startsWith(u8, bytes, "\x1b[?") and bytes.len > 4 and bytes[bytes.len - 1] == 'c') {
        var params = std.mem.splitScalar(u8, bytes[3 .. bytes.len - 1 - @intFromBool(bytes[bytes.len - 2] == ';')], ';');
        while (params.next()) |param| {
            if (param.len == 0) return null;
            for (param) |digit| if (!std.ascii.isDigit(digit)) return null;
        }
        return .fence;
    }
    return null;
}

/// Two cursor position reports for one row, at columns 1 and 2, each `CSI row ; col R` with at most five digits.
fn isCursorAnswer(bytes: []const u8) bool {
    var rest = bytes;
    const first = takeCursorReport(&rest) orelse return false;
    const second = takeCursorReport(&rest) orelse return false;
    return rest.len == 0 and first.col == 1 and second.col == 2 and first.row == second.row;
}

fn takeCursorReport(rest: *[]const u8) ?cursor_probe.Position {
    var bytes = rest.*;
    if (std.mem.startsWith(u8, bytes, "\x1b[")) bytes = bytes[2..] else if (bytes.len > 0 and bytes[0] == 0x9b) bytes = bytes[1..] else return null;
    const row = takeNumber(&bytes, ';') orelse return null;
    const col = takeNumber(&bytes, 'R') orelse return null;
    rest.* = bytes;
    return .{ .row = row, .col = col };
}

/// A number of one to five digits that is not 0 and fits a u16, then `end`.
fn takeNumber(bytes: *[]const u8, end: u8) ?u16 {
    const at = std.mem.findScalar(u8, bytes.*, end) orelse return null;
    const digits = bytes.*[0..at];
    if (digits.len == 0 or digits.len > 5) return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    const value = std.fmt.parseUnsigned(u16, digits, 10) catch return null;
    if (value == 0) return null;
    bytes.* = bytes.*[at + 1 ..];
    return value;
}

test "PasteReplyFilter only strips allowed outstanding replies and leaves settled pastes byte-exact" {
    const alloc = testing.allocator;
    var filter: PasteReplyFilter = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);

    const feedAll = struct {
        fn run(
            f: *PasteReplyFilter,
            a: std.mem.Allocator,
            dst: *std.ArrayList(u8),
            input: []const u8,
            allowed: PasteReplyFilter.AllowedReplies,
        ) !usize {
            var stripped: usize = 0;
            for (input) |byte| {
                switch (f.feed(byte, allowed)) {
                    .pass => try dst.append(a, byte),
                    .pending => {},
                    .consumed => stripped += 1,
                    .forward => |batch| try dst.appendSlice(a, batch.slice()),
                }
            }
            return stripped;
        }
    }.run;

    const log_fixture = "A\x1b[12;1R\x1b[12;2RB\x1b]11;rgb:0000/0000/0000\x1b\\C\x1b]11;rgb:ffff/ffff/ffff\x07D\x1b[?62;22cE\x1b[?997;1nF\x1b[201~";

    // Settled session (`allowed == .{}`): every single byte passes through untouched.
    const stripped_none = try feedAll(&filter, alloc, &out, log_fixture, .{});
    try testing.expectEqual(@as(usize, 0), stripped_none);
    try testing.expect(!filter.hasPending());
    try testing.expectEqualStrings(log_fixture, out.items);

    // Only OSC 11 allowed: strips OSC 11 replies and preserves CPR pair, DA1, DEC-2031, and paste end.
    out.clearRetainingCapacity();
    filter.reset();
    const stripped_osc = try feedAll(&filter, alloc, &out, log_fixture, .{ .osc11_background = true });
    try testing.expectEqual(@as(usize, 2), stripped_osc);
    try testing.expect(!filter.hasPending());
    try testing.expectEqualStrings("A\x1b[12;1R\x1b[12;2RBCD\x1b[?62;22cE\x1b[?997;1nF\x1b[201~", out.items);

    // All three allowed: strips OSC 11, DA1, and DEC-2031; never strips CPR pairs, SGR, or OSC 11 queries.
    out.clearRetainingCapacity();
    filter.reset();
    const stripped_all = try feedAll(
        &filter,
        alloc,
        &out,
        log_fixture,
        .{ .osc11_background = true, .da1 = true, .color_scheme_report = true },
    );
    try testing.expectEqual(@as(usize, 4), stripped_all);
    try testing.expect(!filter.hasPending());
    try testing.expectEqualStrings("A\x1b[12;1R\x1b[12;2RBCDEF\x1b[201~", out.items);

    out.clearRetainingCapacity();
    filter.reset();
    const kept_input = "X\x1b[1;1R\x1b[1;1RY\x1b[?10;1R\x1b[?10;2RZ\x1b[31mRED\x1b[0m\x1b]11;?\x1b\\\x1b[201~";
    const stripped_literal = try feedAll(
        &filter,
        alloc,
        &out,
        kept_input,
        .{ .osc11_background = true, .da1 = true, .color_scheme_report = true },
    );
    try testing.expectEqual(@as(usize, 0), stripped_literal);
    try testing.expect(!filter.hasPending());
    try testing.expectEqualStrings(kept_input, out.items);
}

test "owed_replies: replyKind accepts single trailing empty DA1 parameter only" {
    try testing.expectEqual(@as(?ReplyKind, null), replyKind("\x1b[?c"));
    try testing.expectEqual(@as(?ReplyKind, null), replyKind("\x1b[?;c"));
    try testing.expectEqual(@as(?ReplyKind, .fence), replyKind("\x1b[?62;c"));
    try testing.expectEqual(@as(?ReplyKind, .fence), replyKind("\x1b[?62;52;c"));
    try testing.expectEqual(@as(?ReplyKind, null), replyKind("\x1b[?62;;22c"));
    try testing.expectEqual(@as(?ReplyKind, null), replyKind("\x1b[?62;;c"));
}
