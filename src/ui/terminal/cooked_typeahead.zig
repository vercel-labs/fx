//! Keys typed, or text pasted, before fx turns raw mode on wait in the tty
//! as cooked input. With ICRNL on, the kernel already turned every carriage
//! return into a line feed, so fx cannot tell an Enter the person typed from
//! a line break in pasted text, and the terminal framed no paste yet. fx
//! hands those queued bytes on as one bracketed paste, so they land in the
//! composer and nothing is sent until the person presses Enter after startup
//! (vercel-labs/fx/153):
//!
//! - Line breaks inside the text stay text.
//! - The one line feed at the very end, the Enter that ended the typed line,
//!   is dropped, so the composer holds no empty last line and a command such
//!   as `/new` runs on the next Enter.
//! - Escape bytes are dropped, so the text cannot end the paste early and
//!   turn the rest into keys.
//! - Type-ahead that leaves nothing, such as a lone Enter, makes no paste,
//!   since an empty paste asks the clipboard for an image.
//!
//! Bytes that arrive after raw mode turned on are never changed
//! (`tests/e2e/tui-resume-open.test.ts` "a /new and Enter typed in the
//! cooked tty before fx sets raw mode wait unsent in the composer (D112)").

const std = @import("std");

/// The tty settings fx found at startup that made queued bytes cooked.
pub const FoundMode = struct {
    canonical: bool,
    cr_to_nl: bool,
};

const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
const escape = 0x1b;
/// The most type-ahead bytes read before the paste opens, enough to know
/// whether any text is left once the final line feed and escapes are gone.
const held_capacity = 64;

const Phase = enum {
    /// No type-ahead, or all of it handed on: bytes come as they came.
    done,
    /// Type-ahead waits in the tty, and no byte of text was found yet.
    unread,
    start_marker,
    held,
    /// The rest of the type-ahead waits in the tty, inside the paste.
    body,
    end_marker,
};

/// The type-ahead not yet handed on: the bytes that waited in the tty when
/// raw mode turned on, while the mode fx found was cooked with ICRNL.
pub const Typeahead = struct {
    phase: Phase = .done,
    /// Queued bytes not yet read from the tty.
    left: usize = 0,
    /// Bytes of the current marker or held run already handed on.
    sent: usize = 0,
    held: [held_capacity]u8 = undefined,
    held_len: usize = 0,
    /// Escape bytes dropped from the type-ahead so far.
    escapes_dropped: usize = 0,

    /// `queued` is the count of bytes that waited in the tty right after
    /// raw mode turned on.
    pub fn start(found: FoundMode, queued: usize) Typeahead {
        if (!found.canonical or !found.cr_to_nl or queued == 0) return .{};
        return .{ .phase = .unread, .left = queued };
    }

    /// Whether bytes wait in fx to be handed on without reading the tty.
    pub fn waiting(self: Typeahead) bool {
        return switch (self.phase) {
            .start_marker, .held, .end_marker => true,
            .done, .unread, .body => false,
        };
    }

    /// Whether the next tty read goes to `holdSpace` and then `took`.
    pub fn holding(self: Typeahead) bool {
        return self.phase == .unread;
    }

    /// Where the next tty read lands while no text was found yet.
    pub fn holdSpace(self: *Typeahead) []u8 {
        return self.held[0..@min(held_capacity, self.left)];
    }

    /// Takes `n` bytes read into `holdSpace`.
    pub fn took(self: *Typeahead, n: usize) void {
        self.held_len = self.keep(self.held[0..n]);
        if (self.held_len > 0) {
            self.phase = .start_marker;
            self.sent = 0;
        } else if (self.left == 0) {
            self.phase = .done;
        }
    }

    /// Copies waiting bytes into `out`, which is not empty, and returns how
    /// many.
    pub fn handOn(self: *Typeahead, out: []u8) usize {
        const run: []const u8 = switch (self.phase) {
            .start_marker => paste_start,
            .held => self.held[0..self.held_len],
            .end_marker => paste_end,
            .done, .unread, .body => unreachable,
        };
        const count = @min(out.len, run.len - self.sent);
        @memcpy(out[0..count], run[self.sent..][0..count]);
        self.sent += count;
        if (self.sent == run.len) {
            self.sent = 0;
            self.phase = switch (self.phase) {
                .start_marker => .held,
                .held => if (self.left == 0) .end_marker else .body,
                else => .done,
            };
        }
        return count;
    }

    /// The most bytes the next tty read into the caller's buffer may take,
    /// so that one read never holds both type-ahead and bytes after it.
    pub fn readLimit(self: Typeahead, out_len: usize) usize {
        return if (self.phase == .body) @min(out_len, self.left) else out_len;
    }

    /// Takes `bytes`, just read from the tty into the caller's buffer within
    /// `readLimit`, and returns how many of them to hand on. Bytes after the
    /// type-ahead are handed on as they came.
    pub fn take(self: *Typeahead, bytes: []u8) usize {
        if (self.phase != .body) return bytes.len;
        const kept = self.keep(bytes);
        if (self.left == 0) self.phase = .end_marker;
        return kept;
    }

    /// Counts `bytes` off the type-ahead and drops its escape bytes and its
    /// final line feed. Returns how many bytes are kept, at the front.
    fn keep(self: *Typeahead, bytes: []u8) usize {
        std.debug.assert(bytes.len <= self.left);
        self.left -= bytes.len;
        var kept: usize = 0;
        for (bytes) |byte| {
            if (byte == escape) {
                self.escapes_dropped += 1;
                continue;
            }
            bytes[kept] = byte;
            kept += 1;
        }
        if (self.left == 0 and kept > 0 and bytes[kept - 1] == '\n') kept -= 1;
        return kept;
    }
};

const cooked: FoundMode = .{ .canonical = true, .cr_to_nl = true };

/// Hands on everything `typeahead` makes of `tty`, the bytes the tty holds,
/// in reads of at most `read_size` bytes, as `TerminalState.read` does.
fn drain(typeahead: *Typeahead, tty: []const u8, read_size: usize, out: []u8) []const u8 {
    var tty_at: usize = 0;
    var len: usize = 0;
    var buf: [64]u8 = undefined;
    while (true) {
        const chunk = buf[0..read_size];
        if (typeahead.waiting()) {
            const n = typeahead.handOn(chunk);
            @memcpy(out[len..][0..n], chunk[0..n]);
            len += n;
            continue;
        }
        if (tty_at == tty.len) return out[0..len];
        if (typeahead.holding()) {
            const space = typeahead.holdSpace();
            const n = @min(space.len, tty.len - tty_at);
            @memcpy(space[0..n], tty[tty_at..][0..n]);
            tty_at += n;
            typeahead.took(n);
            continue;
        }
        const n = @min(typeahead.readLimit(chunk.len), tty.len - tty_at);
        @memcpy(chunk[0..n], tty[tty_at..][0..n]);
        tty_at += n;
        const kept = typeahead.take(chunk[0..n]);
        @memcpy(out[len..][0..kept], chunk[0..kept]);
        len += kept;
    }
}

test "cooked type-ahead reads as one paste that keeps its inner line breaks, and later bytes as they came" {
    for ([_]usize{ 1, 2, 7, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, 11);
        var out: [64]u8 = undefined;
        const got = drain(&typeahead, "hello\n/new\n\r\nx", read_size, &out);
        try std.testing.expectEqualStrings("\x1b[200~hello\n/new\x1b[201~\r\nx", got);
    }
}

test "one typed line reads as a paste without the Enter that ended it" {
    var typeahead = Typeahead.start(cooked, 2);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~x\x1b[201~", drain(&typeahead, "x\n", 64, &out));
}

test "type-ahead with no line feed at its end keeps all its text" {
    var typeahead = Typeahead.start(cooked, 3);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x1b[200~a\nb\x1b[201~\n", drain(&typeahead, "a\nb\n", 64, &out));
}

test "type-ahead longer than the hold reads as one paste" {
    const line = "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij";
    const text = line ++ "\n";
    var typeahead = Typeahead.start(cooked, text.len);
    var out: [256]u8 = undefined;
    const got = drain(&typeahead, text, 7, &out);
    try std.testing.expectEqualStrings("\x1b[200~" ++ line ++ "\x1b[201~", got);
}

test "bytes after type-ahead longer than the hold stay outside the paste, as they came" {
    const line = "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij" ++ "abcdefghij";
    const queued = line ++ "\nmore\n";
    const later = "\r\x1b[13uLATER\n";
    for ([_]usize{ 1, 7, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, queued.len);
        var out: [256]u8 = undefined;
        try std.testing.expectEqualStrings(
            "\x1b[200~" ++ line ++ "\nmore\x1b[201~" ++ later,
            drain(&typeahead, queued ++ later, read_size, &out),
        );
    }
}

test "type-ahead that leaves no text, such as a lone Enter, makes no paste" {
    inline for (.{ "\n", "\x1b", "\x1b\x1b\n" }) |queued| {
        for ([_]usize{ 1, 64 }) |read_size| {
            var typeahead = Typeahead.start(cooked, queued.len);
            var out: [64]u8 = undefined;
            try std.testing.expectEqualStrings("\r", drain(&typeahead, queued ++ "\r", read_size, &out));
        }
    }
}

test "a tty without ICRNL or without canonical input, or with nothing queued, hands its bytes on as they came" {
    for ([_]FoundMode{
        .{ .canonical = true, .cr_to_nl = false },
        .{ .canonical = false, .cr_to_nl = true },
        .{ .canonical = false, .cr_to_nl = false },
    }) |found| {
        var typeahead = Typeahead.start(found, 4);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings("ab\n\r", drain(&typeahead, "ab\n\r", 64, &out));
    }
    var empty = Typeahead.start(cooked, 0);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\n", drain(&empty, "\n", 64, &out));
}

test "type-ahead cannot end its paste early: its escape bytes are dropped" {
    const queued = "a\x1b[201~\x1b[13u\nb\n";
    for ([_]usize{ 1, 3, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, queued.len);
        var out: [64]u8 = undefined;
        try std.testing.expectEqualStrings(
            "\x1b[200~a[201~[13u\nb\x1b[201~\x1b[13u",
            drain(&typeahead, queued ++ "\x1b[13u", read_size, &out),
        );
        try std.testing.expectEqual(@as(usize, 2), typeahead.escapes_dropped);
    }
}
