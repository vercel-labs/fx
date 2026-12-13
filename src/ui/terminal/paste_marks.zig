//! Where pastes start and end in what a terminal sends while bracketed paste
//! mode is on: a paste comes between `ESC [ 200 ~` and `ESC [ 201 ~`. fx
//! ask's decision prompts turn the mode on while they wait for a line, and
//! read every byte they take or drop through one `PasteMarks`, so a line
//! that was pasted, in part or whole, is never taken as a person's answer
//! (vercel-labs/fx/141). A marker can be cut between two reads; the match
//! goes on in the next.

const std = @import("std");

const start_or_end = "\x1b[20";

pub const PasteMarks = struct {
    /// Between a paste's start and its end.
    inside: bool = false,
    /// How many bytes of `ESC [ 20` matched, then 4 once they all did.
    matched: u8 = 0,
    /// After `ESC [ 20`, the `0` of a start or the `1` of an end, until `~`.
    kind: u8 = 0,

    /// Reads `bytes` and returns whether any of them was inside a paste or
    /// part of a paste marker.
    pub fn feed(self: *PasteMarks, bytes: []const u8) bool {
        var pasted = false;
        for (bytes) |byte| {
            const was_inside = self.inside;
            const marker = self.step(byte);
            if (was_inside or self.inside or marker) pasted = true;
        }
        return pasted;
    }

    /// Returns true when `byte` ends a marker.
    fn step(self: *PasteMarks, byte: u8) bool {
        if (self.matched < start_or_end.len) {
            if (byte == start_or_end[self.matched]) {
                self.matched += 1;
            } else {
                self.matched = if (byte == start_or_end[0]) 1 else 0;
            }
            return false;
        }
        if (self.kind == 0) {
            if (byte == '0' or byte == '1') {
                self.kind = byte;
            } else {
                self.matched = if (byte == start_or_end[0]) 1 else 0;
            }
            return false;
        }
        const kind = self.kind;
        self.kind = 0;
        self.matched = if (byte == start_or_end[0]) 1 else 0;
        if (byte != '~') return false;
        self.matched = 0;
        self.inside = kind == '0';
        return true;
    }
};

const testing = std.testing;

test "a line typed outside a paste is no paste, and every byte from a paste's start to its end is" {
    var marks: PasteMarks = .{};
    try testing.expect(!marks.feed("y"));
    try testing.expect(marks.feed("\x1b[200~no"));
    try testing.expect(marks.inside);
    try testing.expect(marks.feed("y"));
    try testing.expect(marks.feed("\x1b[201~"));
    try testing.expect(!marks.inside);
    try testing.expect(!marks.feed("y"));
}

test "a marker cut between two reads still counts" {
    var marks: PasteMarks = .{};
    try testing.expect(!marks.feed("abc\x1b[2"));
    try testing.expect(marks.feed("00~x"));
    try testing.expect(marks.inside);
    try testing.expect(marks.feed("\x1b[20"));
    try testing.expect(marks.feed("1~"));
    try testing.expect(!marks.inside);
}

test "other escape sequences are no markers" {
    var marks: PasteMarks = .{};
    try testing.expect(!marks.feed("\x1b[1;1R\x1b[202~\x1b[20x\x1b[2\x1b[200"));
    try testing.expect(!marks.inside);
    // The escape that broke a match starts the next one.
    try testing.expect(marks.feed("~"));
    try testing.expect(marks.inside);
}

test "the paste state follows the last whole marker, whatever bytes come around them" {
    var prng = std.Random.DefaultPrng.init(0x141);
    const random = prng.random();
    const pieces = [_][]const u8{ "\x1b[200~", "\x1b[201~", "y", "\r", "\x1b", "[", "20", "0", "1", "~", "\x1b[1;1R" };
    for (0..2000) |_| {
        var text: [64]u8 = undefined;
        var len: usize = 0;
        while (len < 40) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            @memcpy(text[len..][0..piece.len], piece);
            len += piece.len;
        }
        const bytes = text[0..len];
        // Read in one piece and cut at a random place: the same state.
        var whole: PasteMarks = .{};
        _ = whole.feed(bytes);
        var cut: PasteMarks = .{};
        const at = random.uintLessThan(usize, len + 1);
        _ = cut.feed(bytes[0..at]);
        _ = cut.feed(bytes[at..]);
        try testing.expectEqual(whole.inside, cut.inside);
        // The state is the kind of the last whole marker.
        const last_start = std.mem.findLast(u8, bytes, "\x1b[200~");
        const last_end = std.mem.findLast(u8, bytes, "\x1b[201~");
        const expected = if (last_start) |s| (if (last_end) |e| s > e else true) else false;
        try testing.expectEqual(expected, whole.inside);
    }
}
