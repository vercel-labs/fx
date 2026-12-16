//! Keys typed, or text pasted, before fx turns raw mode on wait in the tty
//! as cooked input. With ICRNL on, the kernel already turned every carriage
//! return into a line feed, so fx cannot tell an Enter the person typed from
//! a line break in pasted text, and the terminal framed no paste yet. fx
//! hands those queued bytes on as one bracketed paste, so they land in the
//! composer and nothing is sent until the person presses Enter after startup
//! (vercel-labs/fx/153):
//!
//! - Line breaks inside the text stay text.
//! - The one line feed at the end of the text, the Enter that ended the
//!   typed line, is dropped, also when an escape sequence came after it, so
//!   the composer holds no empty last line and a command such as `/new` runs
//!   on the next Enter.
//! - Escape sequences are read whole, across reads: CSI, OSC to BEL or ST,
//!   DCS, APC, PM, and SOS to ST, SS3, `ESC x` and `ESC` with intermediate
//!   bytes, and their C1 forms. Each is dropped whole, so no byte of it is
//!   text and none reaches the key decoder: the text cannot end the paste
//!   early or turn into keys, such as `ESC [ 201 ~` or the Enter
//!   `ESC [ 13 u`. Terminal replies are dropped too, such as a color-scheme
//!   report `CSI ? 997 ; 1 n` that came before raw mode: fx sends each of
//!   its own queries after raw mode turns on, so a reply that waited here
//!   answers none of them.
//! - Type-ahead that leaves no text, such as a lone Enter, makes no paste,
//!   since an empty paste asks the clipboard for an image.
//!
//! Bytes that arrive after raw mode turned on are never changed
//! (`tests/e2e/tui-resume-open.test.ts` "a /new and Enter typed in the
//! cooked tty before fx sets raw mode wait unsent in the composer (D112)"),
//! but for the ones that wait in the tty when the paste is about to end
//! (`join`). They came while the type-ahead was read, with no pause: a key
//! typed right after raw mode, or the tail of a paste that raw mode cut.
//! Their text, up to the first byte that is no text, joins the paste, so a
//! key typed then is not lost as the paste's suffix and a tail's carriage
//! returns send nothing (`RULES.md` R3.8). The byte that is no text, such as
//! the ESC of a key or of a terminal reply, and every byte after it, come
//! right after the paste's end marker, as they came.

const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");

/// The tty settings fx found at startup that made queued bytes cooked.
pub const FoundMode = struct {
    canonical: bool,
    cr_to_nl: bool,
};

const paste_start = "\x1b[200~";
const paste_end = "\x1b[201~";
const escape = 0x1b;
/// CAN and SUB, which cancel the sequence being read.
const cancel = 0x18;
const substitute = 0x1a;
/// The type-ahead read before the paste opens: more than a tty holds as
/// cooked input (4096 bytes on Linux, fewer on macOS), so the whole of it is
/// read first. The final line feed is the last byte of its text, which an
/// escape sequence may follow, as a terminal reply that came after the Enter
/// does, so fx knows it only once it read everything. Type-ahead past the
/// hold goes on in the paste as it is read, and there a line feed is final
/// only when it is the last byte the last read kept.
const held_capacity = 4096;

const Phase = enum {
    /// No type-ahead, or all of it handed on: bytes come as they came.
    done,
    /// Type-ahead waits in the tty, and the hold still has room for it.
    unread,
    start_marker,
    held,
    /// The rest of the type-ahead waits in the tty, inside the paste.
    body,
    end_marker,
    /// The bytes `join` read past its text, handed on after the end marker.
    after,
};

/// Where the type-ahead reader is: in text, or in an escape sequence. It
/// keeps its place from one read to the next, so a sequence that two reads
/// split, such as one across the end of the hold, is still dropped whole.
const Scan = enum {
    text,
    /// After ESC.
    escape,
    /// After ESC and an intermediate byte, as in `ESC ( B`.
    escape_intermediate,
    csi,
    ss3,
    /// OSC, DCS, APC, PM, or SOS, up to its BEL or string terminator.
    string,
    /// After an ESC inside a string, which `\` makes its terminator.
    string_escape,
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
    scan: Scan = .text,
    /// Whether the string being read began with a C1 byte, so the C1 ST
    /// (0x9c) ends it.
    c1: bool = false,
    /// UTF-8 continuation bytes the text still expects, so such a byte, as
    /// the 0x9b of `ś`, is text and no C1 CSI.
    utf8_left: u2 = 0,
    /// Escape sequences dropped, for the trace.
    dropped_sequences: usize = 0,
    /// Whether the count went to the trace (`report`).
    reported: bool = false,
    /// Whether the line feed that ended the type-ahead's text was dropped as
    /// its last byte, which `join` gives back when text follows it.
    final_lf: bool = false,
    /// Whether the bytes waiting when the paste was about to end were read.
    joined: bool = false,
    /// Whether that read took every byte that waited and all of it was
    /// text, so nothing waited when the paste ended: its end is a delivery's.
    end_is_boundary: bool = false,
    /// The end marker of a paste whose end is a delivery's was handed on, and
    /// no reader took that yet (`takeEnd`).
    ended: bool = false,
    /// The bytes `join` read past its text, in `held`.
    after_at: usize = 0,
    after_len: usize = 0,

    /// `queued` is the count of bytes that waited in the tty right after
    /// raw mode turned on.
    pub fn start(found: FoundMode, queued: usize) Typeahead {
        if (!found.canonical or !found.cr_to_nl or queued == 0) return .{};
        return .{ .phase = .unread, .left = queued };
    }

    /// Whether bytes wait in fx to be handed on without reading the tty.
    pub fn waiting(self: Typeahead) bool {
        return switch (self.phase) {
            .start_marker, .held, .end_marker, .after => true,
            .done, .unread, .body => false,
        };
    }

    /// Whether the next tty read goes to `holdSpace` and then `took`.
    pub fn holding(self: Typeahead) bool {
        return self.phase == .unread;
    }

    /// Where the next tty read lands while the hold has room.
    pub fn holdSpace(self: *Typeahead) []u8 {
        return self.held[self.held_len..][0..@min(held_capacity - self.held_len, self.left)];
    }

    /// Takes `n` bytes read into `holdSpace`.
    pub fn took(self: *Typeahead, n: usize) void {
        const at = self.held_len;
        self.held_len = at + self.keep(self.held[at..][0..n]);
        if (self.left > 0 and self.held_len < held_capacity) return;
        if (self.left == 0 and self.held_len > 0 and self.held[self.held_len - 1] == '\n') {
            self.held_len -= 1;
            self.final_lf = true;
        }
        self.sent = 0;
        // A hold with no text is not full, so all of it was read.
        self.phase = if (self.held_len > 0) .start_marker else .done;
    }

    /// Copies waiting bytes into `out`, which is not empty, and returns how
    /// many.
    pub fn handOn(self: *Typeahead, out: []u8) usize {
        const run: []const u8 = switch (self.phase) {
            .start_marker => paste_start,
            .held => self.held[0..self.held_len],
            .end_marker => paste_end,
            .after => self.held[self.after_at..][0..self.after_len],
            .done, .unread, .body => unreachable,
        };
        const count = @min(out.len, run.len - self.sent);
        @memcpy(out[0..count], run[self.sent..][0..count]);
        self.sent += count;
        if (self.sent == run.len) {
            self.sent = 0;
            if (self.phase == .end_marker and self.end_is_boundary) self.ended = true;
            self.phase = switch (self.phase) {
                .start_marker => .held,
                .held => if (self.left == 0) .end_marker else .body,
                .end_marker => if (self.after_len > 0) .after else .done,
                else => .done,
            };
        }
        return count;
    }

    /// Whether the paste is about to end, and the bytes that wait in the tty
    /// now were not read yet (`join`).
    pub fn ending(self: Typeahead) bool {
        return self.phase == .end_marker and self.sent == 0 and !self.joined;
    }

    /// Whether the read that just handed bytes on ended a paste whose end is
    /// a delivery's, once: nothing but its text waited in the tty then, so a
    /// byte read after it came later, and is a delivery of its own.
    pub fn takeEnd(self: *Typeahead) bool {
        defer self.ended = false;
        return self.ended;
    }

    /// Where the bytes waiting in the tty as the paste is about to end are
    /// read to: the hold, whose text was handed on. Its first byte stays free
    /// for the line feed `join` may give back.
    pub fn joinSpace(self: *Typeahead) []u8 {
        return self.held[1..];
    }

    /// Takes the `n` bytes read into `joinSpace`. Their text, up to the first
    /// byte that is no text, joins the paste before its end marker, without
    /// the Enter that ended it, as the type-ahead's text does. That byte and
    /// the rest come right after the end marker, as they came. `drained` says
    /// the read took every byte that waited in the tty.
    pub fn join(self: *Typeahead, n: usize, drained: bool) void {
        std.debug.assert(self.ending() and n <= held_capacity - 1);
        self.joined = true;
        defer self.end_is_boundary = drained and self.after_len == 0;
        const read = self.held[1..][0..n];
        const run = textRun(read);
        var text = run;
        if (text > 0 and (read[text - 1] == '\r' or read[text - 1] == '\n')) text -= 1;
        // Read at offset 1; with a line feed to give back the text starts at
        // 0, else every byte moves to the front.
        const base: usize = if (text > 0 and self.final_lf) 1 else 0;
        if (base == 1) {
            self.held[0] = '\n';
        } else {
            @memmove(self.held[0..n], self.held[1..][0..n]);
        }
        self.after_at = base + run;
        self.after_len = n - run;
        if (text == 0) return;
        self.held_len = base + text;
        self.phase = .held;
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
        var kept = self.keep(bytes);
        if (self.left == 0) {
            if (kept > 0 and bytes[kept - 1] == '\n') {
                kept -= 1;
                self.final_lf = true;
            }
            self.phase = .end_marker;
        }
        return kept;
    }

    /// The count for the trace, once, when the whole type-ahead was read.
    pub fn report(self: *Typeahead) ?usize {
        if (self.reported or self.left > 0 or self.phase == .unread) return null;
        self.reported = true;
        return self.dropped_sequences;
    }

    /// Counts `bytes` off the type-ahead and keeps its text at the front,
    /// with no byte of an escape sequence. Returns how many bytes are kept.
    fn keep(self: *Typeahead, bytes: []u8) usize {
        std.debug.assert(bytes.len <= self.left);
        self.left -= bytes.len;
        var kept: usize = 0;
        for (bytes) |byte| {
            if (!self.scanByte(byte)) continue;
            bytes[kept] = byte;
            kept += 1;
        }
        // A sequence that the type-ahead ends inside is dropped. Bytes after
        // raw mode come as they came, even its rest.
        if (self.left == 0 and self.scan != .text) self.drop();
        return kept;
    }

    /// Reads one type-ahead byte, and returns whether it is text.
    fn scanByte(self: *Typeahead, byte: u8) bool {
        switch (self.scan) {
            .text => return self.scanText(byte),
            .escape => {
                if (byte == '[') {
                    self.scan = .csi;
                } else if (byte == ']' or byte == 'P' or byte == '_' or byte == '^' or byte == 'X') {
                    self.beginString(false);
                } else if (byte == 'O') {
                    self.scan = .ss3;
                } else if (byte >= 0x20 and byte <= 0x2f) {
                    self.scan = .escape_intermediate;
                } else if ((byte >= 0x30 and byte <= 0x7e) or byte == cancel or byte == substitute) {
                    self.drop();
                } else {
                    return self.restart(byte);
                }
                return false;
            },
            .escape_intermediate => {
                switch (byte) {
                    0x20...0x2f => {},
                    0x30...0x7e, cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .ss3 => {
                switch (byte) {
                    0x20...0x7e, cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .csi => {
                switch (byte) {
                    0x20...0x3f => {},
                    0x40...0x7e, cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .string => {
                switch (byte) {
                    0x07, cancel, substitute => self.drop(),
                    escape => self.scan = .string_escape,
                    0x9c => if (self.c1) self.drop(),
                    else => {},
                }
                return false;
            },
            .string_escape => {
                if (byte == '\\') {
                    self.drop();
                    return false;
                }
                // Any other byte after the ESC ends the string unfinished,
                // and the ESC begins the next sequence.
                self.drop();
                self.scan = .escape;
                return self.scanByte(byte);
            },
        }
    }

    /// Reads a byte of text, which may begin a sequence.
    fn scanText(self: *Typeahead, byte: u8) bool {
        if (self.utf8_left > 0 and byte >= 0x80 and byte <= 0xbf) {
            self.utf8_left -= 1;
            return true;
        }
        self.utf8_left = 0;
        switch (byte) {
            escape => self.scan = .escape,
            0x9b => self.scan = .csi,
            0x90, 0x98, 0x9d, 0x9e, 0x9f => self.beginString(true),
            0x8f => self.scan = .ss3,
            // Every other C1 control is one byte.
            0x80...0x8e, 0x91...0x97, 0x99, 0x9a, 0x9c => self.dropped_sequences += 1,
            else => {
                self.utf8_left = switch (byte) {
                    0xc2...0xdf => 1,
                    0xe0...0xef => 2,
                    0xf0...0xf4 => 3,
                    else => 0,
                };
                return true;
            },
        }
        return false;
    }

    fn beginString(self: *Typeahead, c1: bool) void {
        self.scan = .string;
        self.c1 = c1;
    }

    /// A byte that no sequence takes ended the one being read, which is
    /// dropped. The byte is read again as text or as a new sequence.
    fn restart(self: *Typeahead, byte: u8) bool {
        self.drop();
        return self.scanText(byte);
    }

    fn drop(self: *Typeahead) void {
        self.dropped_sequences += 1;
        self.scan = .text;
    }
};

/// How many of `bytes`, from the front, are text a paste keeps: valid UTF-8
/// with no control character but a carriage return, a line feed, or a tab.
fn textRun(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte < 0x80) {
            if ((byte < 0x20 and byte != '\r' and byte != '\n' and byte != '\t') or byte == 0x7f) return i;
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(byte) catch return i;
        if (i + len > bytes.len) return i;
        const code_point = display_width.decodeUtf8Sequence(bytes[i..][0..len]) catch return i;
        if (code_point < 0xa0) return i;
        i += len;
    }
    return bytes.len;
}

const cooked: FoundMode = .{ .canonical = true, .cr_to_nl = true };

/// Hands on everything `typeahead` makes of `tty`, the bytes the tty holds,
/// in reads of at most `read_size` bytes, as `TerminalState.read` does. The
/// first `ready_at_end` bytes past the type-ahead wait in the tty when its
/// paste is about to end; the rest come after.
fn drain(typeahead: *Typeahead, tty: []const u8, ready_at_end: usize, read_size: usize, out: []u8) []const u8 {
    return drainEnds(typeahead, tty, ready_at_end, read_size, out).bytes;
}

/// What `drain` hands on, and the reads that ended a delivery there
/// (`Typeahead.takeEnd`).
const Drained = struct {
    bytes: []const u8,
    ends: usize = 0,
    /// How many bytes were handed on when the last such read returned.
    end_at: usize = 0,
};

/// `drain`, which also counts the reads that ended a delivery.
fn drainEnds(typeahead: *Typeahead, tty: []const u8, ready_at_end: usize, read_size: usize, out: []u8) Drained {
    const ready_end = typeahead.left + ready_at_end;
    var tty_at: usize = 0;
    var len: usize = 0;
    var drained: Drained = .{ .bytes = "" };
    var buf: [64]u8 = undefined;
    while (true) {
        const chunk = buf[0..read_size];
        if (typeahead.ending()) {
            const space = typeahead.joinSpace();
            const n = @min(space.len, ready_end - tty_at);
            @memcpy(space[0..n], tty[tty_at..][0..n]);
            tty_at += n;
            typeahead.join(n, tty_at == ready_end);
        }
        if (typeahead.waiting()) {
            const n = typeahead.handOn(chunk);
            @memcpy(out[len..][0..n], chunk[0..n]);
            len += n;
            if (typeahead.takeEnd()) {
                drained.ends += 1;
                drained.end_at = len;
            }
            continue;
        }
        if (tty_at == tty.len) {
            drained.bytes = out[0..len];
            return drained;
        }
        if (typeahead.holding()) {
            const space = typeahead.holdSpace();
            const n = @min(space.len, read_size, tty.len - tty_at);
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

/// What `queued`, all of it type-ahead, followed by `later`, reads as.
fn expectReads(expected: []const u8, queued: []const u8, later: []const u8) !void {
    try expectReadsJoined(expected, queued, "", later);
}

/// What `queued`, all of it type-ahead, reads as with `ready` waiting in the
/// tty when its paste is about to end, and `later` coming after.
fn expectReadsJoined(expected: []const u8, queued: []const u8, ready: []const u8, later: []const u8) !void {
    var tty: [16384]u8 = undefined;
    @memcpy(tty[0..queued.len], queued);
    @memcpy(tty[queued.len..][0..ready.len], ready);
    @memcpy(tty[queued.len + ready.len ..][0..later.len], later);
    for ([_]usize{ 1, 2, 3, 7, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, queued.len);
        var out: [16384]u8 = undefined;
        const got = drain(&typeahead, tty[0 .. queued.len + ready.len + later.len], ready.len, read_size, &out);
        try std.testing.expectEqualStrings(expected, got);
    }
}

test "a key typed right after raw mode, waiting as the paste ends, joins it as text and is not lost" {
    try expectReadsJoined("\x1b[200~ab\ne\x1b[201~", "ab\n", "e", "");
    try expectReadsJoined("\x1b[200~abe\x1b[201~x", "ab", "e", "x");
    const line: [held_capacity + 64]u8 = @splat('a');
    try expectReadsJoined("\x1b[200~" ++ line ++ "\ne\x1b[201~", line ++ "\n", "e", "");
}

test "the tail of a paste that raw mode cut joins it, and its carriage returns send nothing" {
    try expectReadsJoined("\x1b[200~one\ntwo\rrm -rf ~\x1b[201~", "one\n", "two\rrm -rf ~\r", "");
    // An Enter alone right after the type-ahead is the one that ended the typed line.
    try expectReadsJoined("\x1b[200~ab\x1b[201~", "ab\n", "\r", "");
}

test "from the first byte that is no text, the waiting bytes come right after the end marker as they came" {
    try expectReadsJoined("\x1b[200~ab\ncd\x1b[201~\x1b[12;1Rx\r", "ab\n", "cd\x1b[12;1Rx\r", "");
    try expectReadsJoined("\x1b[200~ab\x1b[201~\x1b[12;1R", "ab\n", "\x1b[12;1R", "");
    try expectReadsJoined("\x1b[200~ab\x1b[201~\x03", "ab\n", "\x03", "");
    try expectReadsJoined("\x1b[200~ab\n\xc3\xa9\x1b[201~\x80x\x7f", "ab\n", "\xc3\xa9\x80x\x7f", "");
    try expectReadsJoined("\x1b[200~ab\x1b[201~\xc2\x9bx", "ab\n", "\xc2\x9bx", "");
}

/// `expectReadsJoined` for `later` empty, which also checks whether the read
/// that handed on the end marker ended a delivery, and only that read.
fn expectJoinEnds(expected: []const u8, queued: []const u8, ready: []const u8, ends_delivery: bool) !void {
    var tty: [2 * held_capacity]u8 = undefined;
    @memcpy(tty[0..queued.len], queued);
    @memcpy(tty[queued.len..][0..ready.len], ready);
    for ([_]usize{ 1, 7, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, queued.len);
        var out: [2 * held_capacity + 16]u8 = undefined;
        const got = drainEnds(&typeahead, tty[0 .. queued.len + ready.len], ready.len, read_size, &out);
        try std.testing.expectEqualStrings(expected, got.bytes);
        try std.testing.expectEqual(@as(usize, @intFromBool(ends_delivery)), got.ends);
        if (ends_delivery) try std.testing.expectEqual(std.mem.find(u8, got.bytes, paste_end).? + paste_end.len, got.end_at);
    }
}

test "join takes at most one byte less than the hold, and a paste whose waiting bytes it did not all take ends no delivery" {
    const fill: [held_capacity - 1]u8 = @splat('x');
    // Exactly as many bytes as join reads: all of them join, and the paste's end is a delivery's.
    try expectJoinEnds("\x1b[200~ab\n" ++ fill ++ "\x1b[201~", "ab\n", &fill, true);
    // One byte more: it comes after the end marker, in the paste's delivery.
    try expectJoinEnds("\x1b[200~ab\n" ++ fill ++ "\x1b[201~q", "ab\n", fill ++ "q", false);
}

test "a UTF-8 character that the end of join's read cuts comes whole after the end marker" {
    const fill: [held_capacity - 2]u8 = @splat('x');
    // `é` is c3 a9: join reads its c3 as its last byte, and the a9 waits in the tty.
    try expectJoinEnds("\x1b[200~ab\n" ++ fill ++ "\x1b[201~\xc3\xa9yz", "ab\n", fill ++ "\xc3\xa9yz", false);
    // `€` is e2 82 ac, cut after its second byte.
    try expectJoinEnds("\x1b[200~ab\n" ++ fill[1..] ++ "\x1b[201~\xe2\x82\xac", "ab\n", fill[1..] ++ "\xe2\x82\xac", false);
    // Without a line feed to give back, the text moves to the front of the hold.
    try expectJoinEnds("\x1b[200~ab" ++ fill ++ "\x1b[201~\xc3\xa9", "ab", fill ++ "\xc3\xa9", false);
}

test "type-ahead that makes no paste leaves the waiting bytes as they came" {
    try expectReadsJoined("e\r", "\n", "e", "\r");
}

test "cooked type-ahead reads as one paste that keeps its inner line breaks, and later bytes as they came" {
    try expectReads("\x1b[200~hello\n/new\x1b[201~\r\nx", "hello\n/new\n", "\r\nx");
}

test "one typed line reads as a paste without the Enter that ended it" {
    try expectReads("\x1b[200~x\x1b[201~", "x\n", "");
}

test "type-ahead with no line feed at its end keeps all its text" {
    try expectReads("\x1b[200~a\nb\x1b[201~\n", "a\nb", "\n");
}

test "type-ahead longer than the hold reads as one paste, and a sequence that the end of the hold splits is still dropped whole" {
    const line: [held_capacity + 64]u8 = @splat('a');
    try expectReads("\x1b[200~" ++ line ++ "\x1b[201~", line ++ "\n", "");
    const before: [held_capacity - 3]u8 = @splat('a');
    try expectReads("\x1b[200~" ++ before ++ "xy\x1b[201~", before ++ "x\x1b[?997;1ny\n", "");
    try expectReads("\x1b[200~" ++ before ++ "x" ++ line ++ "\x1b[201~", before ++ "x\x1b]11;1\x07" ++ line ++ "\n", "");
}

test "the Enter that ended the typed line is dropped also when a sequence came after it" {
    try expectReads("\x1b[200~hi\x1b[201~", "hi\n\x1b[?997;1n", "");
    try expectReads("\x1b[200~hi\nyo\x1b[201~", "hi\n\x1b[13uyo\n\x1b]11;1\x07", "");
}

test "type-ahead that leaves no text, such as a lone Enter, makes no paste" {
    inline for (.{ "\n", "\x1b", "\x1b\x1b\n", "\x1b[13u", "\x1b[201~\n" }) |queued| {
        try expectReads("\r", queued, "\r");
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
        try std.testing.expectEqualStrings("ab\n\r", drain(&typeahead, "ab\n\r", 0, 64, &out));
    }
    var empty = Typeahead.start(cooked, 0);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\n", drain(&empty, "\n", 0, 64, &out));
}

test "type-ahead cannot end its paste early or become keys: its escape sequences are dropped whole" {
    try expectReads("\x1b[200~a\nb\x1b[201~\x1b[13u", "a\x1b[201~\x1b[13u\nb\n", "\x1b[13u");
}

/// Escape sequences that can wait in the cooked tty when raw mode turns on.
/// Each is dropped whole: terminal replies, which answer no query of fx's,
/// since fx sends each after raw mode turns on, and keys and markers.
const queued_sequences = [_][]const u8{
    "\x1b[?997;1n", // color-scheme report, dark
    "\x1b[?997;2n", // color-scheme report, light
    "\x1b[?62;22;52c", // primary device attributes
    "\x1b[>1;10;0c", // secondary device attributes
    "\x1b[?2026;2$y", // DEC private mode report
    "\x1b[?5522;0$y", // clipboard mode report
    "\x1b[?31u", // kitty keyboard flags
    "\x1b[?12;40;1R", // DEC cursor position report
    "\x1b[12;40R", // ANSI cursor position report
    "\x1b[1;5R", // a modified F3
    "\x1b]11;rgb:0000/0000/0000\x1b\\", // background color, ST
    "\x1b]11;rgb:ffff/ffff/ffff\x07", // background color, BEL
    "\x1b]10;rgb:ffff/ffff/ffff\x1b\\", // foreground color
    "\x1b]4;1;rgb:00/00/00\x07", // palette color
    "\x1b]52;c;aGk=\x07", // clipboard
    "\x1b_Gi=31;OK\x1b\\", // graphics reply
    "\x1bP1$r0m\x1b\\", // DCS
    "\x1b^private\x1b\\", // PM
    "\x1bXsos\x1b\\", // SOS
    "\x1b[2004;1$y", // ANSI mode report
    "\x1b[I", // focus in
    "\x1b[8;24;80t", // window report
    "\x1b[201~", // paste end
    "\x1b[200~", // paste start
    "\x1b[13u", // kitty Enter
    "\x1b[13;1u",
    "\x1b[27;5;13~", // modifyOtherKeys Ctrl+Enter
    "\x1bOM", // SS3 keypad Enter
    "\x1b[A", // arrow key
    "\x9b13u", // C1 CSI
    "\x9b?997;1n", // a C1 reply
    "\x9d11;rgb:0/0/0\x9c", // C1 OSC
    "\x8fM", // C1 SS3
    "\x85", // C1 next line
    "\x1bx", // Alt+x
    "\x1b(B", // charset
    "\x1b[?1;2\x18", // cancelled
};

/// vercel-labs/fx/168: replies that a key decoder could read in part, so that
/// their last digits, which answer an approval, came through.
const approval_digit_sequences = [_][]const u8{
    // Private CSI past the decoder's 32-byte discard bound, ending in digits.
    "\x1b[?" ++ "1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1" ++ "1n",
    "\x1b[?" ++ "1111111111" ++ "1111111111" ++ "1111111111" ++ "1111111111" ++ "1u",
    "\x1b[?" ++ "1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1" ++ "2$y",
    // OSC 11 with no RGB, which the theme monitor would forward.
    "\x1b]11;1\x07",
    "\x1b]11;1\x1b\\",
    "\x1b]11;12\x07",
};

test "terminal replies and every other escape sequence queued before raw mode are dropped whole, alone and around typed text" {
    for (queued_sequences ++ approval_digit_sequences) |sequence| {
        var buf: [4][256]u8 = undefined;
        // Alone: nothing at all goes on, and later bytes as they came.
        try expectReads("", sequence, "");
        try expectReads("\r", sequence, "\r");
        // With text before, after, and around it: only the text, as a paste.
        try expectReads("\x1b[200~hi\x1b[201~", try std.mem.print(&buf[0], "hi{s}", .{sequence}), "");
        try expectReads("\x1b[200~hi\x1b[201~", try std.mem.print(&buf[1], "{s}hi\n", .{sequence}), "");
        try expectReads("\x1b[200~ab\x1b[201~", try std.mem.print(&buf[2], "a{s}{s}b\n", .{ sequence, sequence }), "");
        try expectReads("\x1b[200~hihi\x1b[201~x", try std.mem.print(&buf[3], "hi{s}hi{s}\n", .{ sequence, sequence }), "x");
    }
}

test "a sequence that the type-ahead ends inside is dropped" {
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b[?997;1", "");
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b]11;rgb:0000", "");
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b", "");
    try expectReads("", "\x1b[?1111111111111111111111111111111111111111", "");
}

test "an escape inside a string ends it, and begins the next sequence" {
    try expectReads("\x1b[200~ab\x1b[201~", "a\x1b]11;rgb:0/0/0\x1b[13ub", "");
    try expectReads("\x1b[200~ab\x1b[201~", "a\x1b]11;x\x1b[?997;1nb", "");
}

test "UTF-8 text whose continuation bytes are C1 values stays text" {
    // `ś` is c5 9b, and `ŝ` is c5 9d: no CSI or OSC begins there.
    try expectReads("\x1b[200~\xc5\x9b\xc5\x9d \xe2\x82\xac\x1b[201~", "\xc5\x9b\xc5\x9d \xe2\x82\xac\n", "");
}

test "any mix of typed text and escape sequences reads as one paste of its text and nothing else" {
    const blocks = [_]struct { text: bool, bytes: []const u8 }{
        .{ .text = true, .bytes = "hi" },
        .{ .text = true, .bytes = "\n" },
        .{ .text = true, .bytes = "\xc5\x9b" },
        .{ .text = true, .bytes = "a\nb" },
        .{ .text = true, .bytes = "1" },
        .{ .text = false, .bytes = "\x1b[?997;1n" },
        .{ .text = false, .bytes = "\x1b[?62;22c" },
        .{ .text = false, .bytes = "\x1b]11;rgb:0000/0000/0000\x1b\\" },
        .{ .text = false, .bytes = "\x1b]11;1\x07" },
        .{ .text = false, .bytes = "\x1b[?2026;2$y" },
        .{ .text = false, .bytes = "\x1b[13u" },
        .{ .text = false, .bytes = "\x1b[201~" },
        .{ .text = false, .bytes = "\x1bOM" },
        .{ .text = false, .bytes = "\x1b_Gi=31;OK\x1b\\" },
        .{ .text = false, .bytes = "\x9b13u" },
    };
    const count = blocks.len;
    var combo: usize = 0;
    while (combo < count + count * count + count * count * count) : (combo += 1) {
        var picks: [3]usize = undefined;
        var picked: usize = 0;
        var rest = combo;
        if (rest < count) {
            picks[0] = rest;
            picked = 1;
        } else if (rest < count + count * count) {
            rest -= count;
            picks[0] = rest / count;
            picks[1] = rest % count;
            picked = 2;
        } else {
            rest -= count + count * count;
            picks[0] = rest / (count * count);
            picks[1] = rest / count % count;
            picks[2] = rest % count;
            picked = 3;
        }
        var queued: [256]u8 = undefined;
        var queued_len: usize = 0;
        var text: [64]u8 = undefined;
        var text_len: usize = 0;
        for (picks[0..picked]) |pick| {
            const block = blocks[pick];
            @memcpy(queued[queued_len..][0..block.bytes.len], block.bytes);
            queued_len += block.bytes.len;
            if (!block.text) continue;
            @memcpy(text[text_len..][0..block.bytes.len], block.bytes);
            text_len += block.bytes.len;
        }
        // The text's final line feed, the Enter that ended the typed line, is dropped.
        if (text_len > 0 and text[text_len - 1] == '\n') text_len -= 1;
        var expected: [512]u8 = undefined;
        const want = if (text_len > 0)
            try std.mem.print(&expected, "\x1b[200~{s}\x1b[201~\r", .{text[0..text_len]})
        else
            try std.mem.print(&expected, "\r", .{});
        try expectReads(want, queued[0..queued_len], "\r");
    }
}

test "the trace counts the sequences dropped, once the type-ahead was read" {
    const queued = "\x1b[?997;1nhi\x1b[13u\n";
    var typeahead = Typeahead.start(cooked, queued.len);
    try std.testing.expect(typeahead.report() == null);
    var out: [64]u8 = undefined;
    _ = drain(&typeahead, queued, 0, 64, &out);
    try std.testing.expectEqual(@as(?usize, 2), typeahead.report());
    try std.testing.expect(typeahead.report() == null);
}

test "cooked type-ahead reads as one paste of its text, joins only the text that waited, and keeps every other byte in order, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzTypeahead, .{
        .corpus = &(@import("fuzz_seed").slicesThen(.{
            "",
            "ab\ne",
            "ab\n\x1b[?997;1nc\rd\x1b[12;1Rx\r",
            "one\ntwo\rrm -rf ~\r\x1b[200~p\x1b[201~",
            "\x1b]11;rgb:0/0/0\x1b\\hi\n\xc3\xa9\xe2\x82\xac\x9b13u\x85\x7f\x03",
            "a\x1b[201~\x1b[13u\n\xc5\x9b\xc2\x9bx\xff\xed\xa0\x80",
            // Waiting bytes past what join reads, and a character its read cuts.
            "ab\n" ++ @as([held_capacity - 2]u8, @splat('x')) ++ "\xc3\xa9yz",
            "ab\n" ++ @as([held_capacity]u8, @splat('x')),
            // Type-ahead past the hold, with a sequence that the end of the hold splits.
            @as([held_capacity - 3]u8, @splat('a')) ++ "x\x1b]11;1\x07" ++ @as([64]u8, @splat('b')) ++ "\nlater",
        }, &.{
            &.{ .{ .int = 3 }, .{ .int = 1 }, .{ .int = 1 }, .{ .int = 64 } },
            &.{ .{ .int = 3 }, .{ .int = typeahead_input_bytes }, .{ .int = 7 }, .{ .int = 2 } },
            &.{ .{ .int = held_capacity + 61 }, .{ .int = 2 }, .{ .int = 3 }, .{ .int = 64 } },
        }) ++ @import("fuzz_corpus").cooked_typeahead.*),
    });
}

test "every saved input of the cooked_typeahead fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").cooked_typeahead, typeahead_input_bytes);
}

/// The most bytes of the tty in one input: room for type-ahead past the hold
/// and waiting bytes past what `join` reads.
const typeahead_input_bytes = 3 * held_capacity;

/// One input is the bytes the tty holds, then how many of them waited when
/// raw mode turned on, how many of the rest wait when the paste is about to
/// end, and two read sizes. For each read size, a run with no bytes waiting
/// at the end gives the type-ahead's own paste; with them, the output must be
/// that paste with the text that waited joined before its end marker, and
/// every byte after that text as it came.
fn fuzzTypeahead(_: void, smith: *std.testing.Smith) !void {
    var tty: [typeahead_input_bytes]u8 = undefined;
    const len: usize = smith.slice(&tty);
    const queued = @min(len, smith.valueRangeAtMost(u16, 0, typeahead_input_bytes));
    const ready = @min(len - queued, smith.valueRangeAtMost(u16, 0, typeahead_input_bytes));
    const read_sizes = [_]usize{ smith.valueRangeAtMost(u8, 1, 64), smith.valueRangeAtMost(u8, 1, 64) };
    const after = tty[queued..len];

    var outs: [read_sizes.len][typeahead_input_bytes + paste_start.len + paste_end.len]u8 = undefined;
    var runs: [read_sizes.len]Drained = undefined;
    for (read_sizes, &outs, &runs) |read_size, *out, *run| {
        var alone = Typeahead.start(cooked, queued);
        var alone_out: [typeahead_input_bytes + paste_start.len + paste_end.len]u8 = undefined;
        const own = drainEnds(&alone, tty[0..len], 0, read_size, &alone_out);
        var typeahead = Typeahead.start(cooked, queued);
        run.* = drainEnds(&typeahead, tty[0..len], ready, read_size, out);
        if (try ownPasteText(own, tty[0..queued], after)) |typed| {
            try expectJoined(run.*, typed, after, ready, alone.final_lf);
        } else {
            // Type-ahead with no text makes no paste, and joins nothing.
            try expectFuzzBytes(after, run.bytes);
            try std.testing.expectEqual(@as(usize, 0), run.ends);
        }
    }
    try expectSameForReadSizes(runs[0], runs[1], queued);
}

/// The text of the paste that type-ahead `queued`, followed by `after`, made
/// alone, with no byte waiting when it was about to end; null when it made
/// none.
fn ownPasteText(own: Drained, queued: []const u8, after: []const u8) !?[]const u8 {
    if (own.bytes.len == after.len) {
        try expectFuzzBytes(after, own.bytes);
        try std.testing.expectEqual(@as(usize, 0), own.ends);
        return null;
    }
    try std.testing.expect(own.bytes.len >= paste_start.len + paste_end.len + after.len);
    const paste = own.bytes[0 .. own.bytes.len - after.len];
    try std.testing.expect(std.mem.startsWith(u8, paste, paste_start));
    try std.testing.expect(std.mem.endsWith(u8, paste[paste_start.len..], paste_end));
    try expectFuzzBytes(after, own.bytes[paste.len..]);
    const typed = paste[paste_start.len .. paste.len - paste_end.len];
    try std.testing.expect(typed.len > 0);
    // No byte of a marker or a key: only bytes the type-ahead holds, in order.
    try std.testing.expect(std.mem.findScalar(u8, typed, escape) == null);
    try std.testing.expect(isSubsequence(typed, queued));
    // Nothing waited, so the paste's end is a delivery's.
    try std.testing.expectEqual(@as(usize, 1), own.ends);
    try std.testing.expectEqual(paste.len, own.end_at);
    return typed;
}

/// Two read sizes read the same. Type-ahead that the hold has room for is
/// read whole first; past the hold, its final line feed is dropped only when
/// it is the last byte the last read kept, so one read size may keep a line
/// feed right before the end marker that the other dropped.
fn expectSameForReadSizes(one: Drained, other: Drained, queued: usize) !void {
    try std.testing.expectEqual(one.ends, other.ends);
    if (std.mem.eql(u8, one.bytes, other.bytes)) {
        try std.testing.expectEqual(one.end_at, other.end_at);
        return;
    }
    try std.testing.expect(queued > held_capacity);
    const longer, const shorter = if (one.bytes.len > other.bytes.len) .{ one, other } else .{ other, one };
    try std.testing.expectEqual(shorter.bytes.len + 1, longer.bytes.len);
    const end = std.mem.find(u8, shorter.bytes, paste_end) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, '\n'), longer.bytes[end]);
    try expectFuzzBytes(shorter.bytes[0..end], longer.bytes[0..end]);
    try expectFuzzBytes(shorter.bytes[end..], longer.bytes[end + 1 ..]);
    if (longer.ends > 0) try std.testing.expectEqual(shorter.end_at + 1, longer.end_at);
}

/// Checks a run whose type-ahead made the paste of `typed`, with the first
/// `ready` bytes of `after` waiting when it was about to end.
fn expectJoined(got: Drained, typed: []const u8, after: []const u8, ready: usize, final_lf: bool) !void {
    try std.testing.expect(std.mem.startsWith(u8, got.bytes, paste_start));
    const end = std.mem.findPos(u8, got.bytes, paste_start.len, paste_end) orelse return error.TestUnexpectedResult;
    const text = got.bytes[paste_start.len..end];
    try std.testing.expect(std.mem.findScalar(u8, text, escape) == null);
    try std.testing.expect(std.mem.startsWith(u8, text, typed));
    // Every byte after the end marker is the rest of the bytes after the type-ahead, as they came.
    const rest = got.bytes[end + paste_end.len ..];
    try std.testing.expect(rest.len <= after.len);
    try expectFuzzBytes(after[after.len - rest.len ..], rest);
    const joined_len = after.len - rest.len;
    const read_len = @min(ready, held_capacity - 1);
    try std.testing.expect(joined_len <= read_len);
    // The bytes that joined are text, but for one carriage return or line
    // feed at their end, the Enter that ended them, which is dropped.
    var joined = after[0..joined_len];
    if (joined.len > 0 and (joined[joined.len - 1] == '\r' or joined[joined.len - 1] == '\n')) joined = joined[0 .. joined.len - 1];
    try std.testing.expect(isPasteText(joined));
    // And they are all the text that join read: the byte after them is no text.
    if (joined_len < read_len) try std.testing.expect(!startsWithPasteText(after[joined_len..read_len]));
    // The line feed that ended the type-ahead's text comes back only before joined text.
    const given_back: usize = @intFromBool(joined.len > 0 and final_lf);
    try std.testing.expectEqual(typed.len + given_back + joined.len, text.len);
    if (given_back == 1) try std.testing.expectEqual(@as(u8, '\n'), text[typed.len]);
    try expectFuzzBytes(joined, text[typed.len + given_back ..]);
    // Its end is a delivery's only when join took every byte that waited.
    const boundary = ready <= held_capacity - 1 and joined_len == ready;
    try std.testing.expectEqual(@as(usize, @intFromBool(boundary)), got.ends);
    if (boundary) try std.testing.expectEqual(end + paste_end.len, got.end_at);
}

fn expectFuzzBytes(expected: []const u8, actual: []const u8) !void {
    try @import("fuzz_seed").expectEqualEscaped(expected, actual);
}

/// Whether every byte of `part` is in `whole`, in the same order.
fn isSubsequence(part: []const u8, whole: []const u8) bool {
    var at: usize = 0;
    for (whole) |byte| {
        if (at < part.len and part[at] == byte) at += 1;
    }
    return at == part.len;
}

/// Whether all of `bytes` is text a paste keeps, judged apart from
/// `textRun`: valid UTF-8 with no C0 or C1 control but a tab, a line feed,
/// or a carriage return, and no DEL.
fn isPasteText(bytes: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(bytes)) return false;
    var code_points = std.unicode.Utf8View.initUnchecked(bytes).iterator();
    while (code_points.nextCodepoint()) |code_point| {
        if (code_point == '\t' or code_point == '\n' or code_point == '\r') continue;
        if (code_point < 0x20 or (code_point >= 0x7f and code_point < 0xa0)) return false;
    }
    return true;
}

/// Whether `bytes` begin with one whole character of paste text.
fn startsWithPasteText(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return false;
    return len <= bytes.len and isPasteText(bytes[0..len]);
}
