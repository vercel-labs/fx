//! The replies to fx's launch queries that the terminal still owes when a
//! launch read stopped because the launch hold could take no more while bytes
//! waited (`launch_cursor.zig`). They wait in the terminal behind the bytes
//! that filled the hold, so the input loop reads them in the delivery that
//! the hold left open, maybe right after a paste's end marker. The paste
//! guard drops every byte there (vercel-labs/fx/28), and `Owed` tells it
//! which of those bytes were a whole owed reply, so the guard says it ignored
//! input only when something else came after the paste. The match only
//! counts bytes: it never gives one back, ends a delivery, or lets the paste
//! go on, so a reply shaped like one of these in a clipboard changes nothing
//! but the notice.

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
    /// Matches the answer as the cursor wait matches it.
    answer_match: cursor_probe.Parser = .{},
    /// The bytes since the escape that may start a background reply or the
    /// fence.
    sequence: [max_sequence_bytes]u8 = undefined,
    sequence_len: u8 = 0,

    pub fn any(self: *const Owed) bool {
        return self.answer or self.background_reply or self.fence;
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
        if (!self.background_reply and !self.fence) return 0;
        return self.takeBackgroundByte(byte);
    }

    fn restartAnswerMatch(self: *Owed) void {
        self.answer_match = .{};
        // A parser that has not begun can always begin, and nothing polls
        // this one, so it waits until the answer comes.
        self.answer_match.begin(.ansi_tagged, std.math.maxInt(i64)) catch unreachable;
    }

    fn takeBackgroundByte(self: *Owed, byte: u8) usize {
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
                .other => self.dropToNextEscape(),
            }
        }
        return 0;
    }

    const Class = enum { prefix, background_reply, fence, other };

    fn classify(self: *const Owed, sequence: []const u8) Class {
        if (self.fence) switch (theme_protocol.classifyPrimaryDeviceAttributes(sequence)) {
            .complete => return .fence,
            .pending => return .prefix,
            .invalid => {},
        };
        if (!self.background_reply) return .other;
        if (std.mem.startsWith(u8, background_reply_prefix, sequence)) return .prefix;
        if (!std.mem.startsWith(u8, sequence, background_reply_prefix)) return .other;
        // The reply ends at its BEL or its `ESC \`, and holds no other escape.
        const body = sequence[background_reply_prefix.len..];
        const last = body[body.len - 1];
        if (last == 0x07) return .background_reply;
        const escape = std.mem.findScalar(u8, body, 0x1b) orelse return .prefix;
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

// --- tests ---

const testing = std.testing;
const answer_row_3 = "\x1b[3;1R\x1b[3;2R";
const light_reply = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const fence = "\x1b[?62;22c";

/// Feeds `bytes` as a paste's suffix and returns how many of them were owed replies.
fn takeAll(owed: *Owed, bytes: []const u8) usize {
    var taken: usize = 0;
    for (bytes) |byte| taken += owed.take(byte);
    return taken;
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
    // One half of the answer, a reply with an escape inside, a fence cut by a key, and a reply with no end.
    const bytes = "\x1b[3;1Rx" ++ "\x1b]11;rgb:ff\x1bXff\x07" ++ "\x1b[?62;2x2c" ++ "\x1b]11;rgb:ffff";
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
