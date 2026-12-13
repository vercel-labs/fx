//! Keys typed, or text pasted, before fx turns raw mode on wait in the tty
//! as cooked input. With ICRNL on, the kernel already turned every carriage
//! return into a line feed, so fx cannot tell an Enter the person typed from
//! a line break in pasted text, and the terminal framed no paste yet. fx
//! hands those queued bytes on as one bracketed paste, so they land in the
//! composer and nothing is sent until the person presses Enter after startup
//! (vercel-labs/fx/153):
//!
//! - Line breaks inside the text stay text.
//! - The one line feed at the very end of the text, the Enter that ended the
//!   typed line, is dropped, so the composer holds no empty last line and a
//!   command such as `/new` runs on the next Enter.
//! - Escape sequences are read whole, as CSI, OSC, DCS, APC, PM, SOS, SS3,
//!   two-byte `ESC x`, and their C1 forms, and no byte of one is text. A
//!   terminal's reply waits there too when it came before raw mode, such as
//!   the color-scheme report `CSI ? 997 ; 1 n`. The replies that a reply
//!   owner takes whole, or the key decoder drops whole, are handed on as they
//!   came, before the paste (`routedReply`), so theme detection still reads
//!   them. Every other sequence is dropped, so the text cannot end the paste
//!   early or turn into keys, such as `ESC [ 201 ~` or the Enter `ESC [ 13 u`.
//! - Type-ahead that leaves no text, such as a lone Enter, makes no paste,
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
/// CAN and SUB, which cancel the sequence being read.
const cancel = 0x18;
const substitute = 0x1a;
/// The type-ahead read before anything is handed on: more than a tty holds
/// as cooked input (4096 bytes on Linux, fewer on macOS), so the replies in
/// it go on before the paste opens. Type-ahead past it goes on in the paste
/// as it is read, and the replies there are dropped.
const held_capacity = 4096;
/// The replies held to hand on before the paste.
const replies_capacity = 512;
/// The longest sequence that can be a reply fx hands on. A longer one is
/// still read whole, and dropped.
const max_reply_bytes = 128;

const Phase = enum {
    /// No type-ahead, or all of it handed on: bytes come as they came.
    done,
    /// Type-ahead waits in the tty, and the hold still has room for it.
    unread,
    /// The replies found in the held type-ahead.
    replies,
    start_marker,
    held,
    /// The rest of the type-ahead waits in the tty, inside the paste.
    body,
    end_marker,
};

/// Where the type-ahead reader is: in text, or in an escape sequence.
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
    /// Bytes of the current marker, replies, or held run already handed on.
    sent: usize = 0,
    held: [held_capacity]u8 = undefined,
    held_len: usize = 0,
    replies: [replies_capacity]u8 = undefined,
    replies_len: usize = 0,
    scan: Scan = .text,
    /// Whether the sequence being read began with a C1 byte. fx's input
    /// reads replies only in their 7-bit form, so it never hands one on.
    c1: bool = false,
    /// UTF-8 continuation bytes the text still expects, so such a byte, as
    /// the 0x9b of `ś`, is text and no C1 CSI.
    utf8_left: u2 = 0,
    /// The bytes of the sequence being read, while it can still be a reply.
    sequence: [max_reply_bytes]u8 = undefined,
    sequence_len: usize = 0,
    sequence_long: bool = false,
    /// Replies handed on, and sequences dropped, for the trace.
    routed_replies: usize = 0,
    dropped_sequences: usize = 0,
    /// Whether the counts above went to the trace (`report`).
    reported: bool = false,

    /// `queued` is the count of bytes that waited in the tty right after
    /// raw mode turned on.
    pub fn start(found: FoundMode, queued: usize) Typeahead {
        if (!found.canonical or !found.cr_to_nl or queued == 0) return .{};
        return .{ .phase = .unread, .left = queued };
    }

    /// Whether bytes wait in fx to be handed on without reading the tty.
    pub fn waiting(self: Typeahead) bool {
        return switch (self.phase) {
            .replies, .start_marker, .held, .end_marker => true,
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
        self.held_len = at + self.keep(self.held[at..][0..n], true);
        if (self.left > 0 and self.held_len < held_capacity) return;
        if (self.left == 0 and self.held_len > 0 and self.held[self.held_len - 1] == '\n') self.held_len -= 1;
        self.sent = 0;
        self.phase = if (self.replies_len > 0) .replies else self.afterReplies();
    }

    /// What follows the replies: the paste of the held text, or nothing
    /// when the type-ahead held no text, which fills no hold.
    fn afterReplies(self: Typeahead) Phase {
        return if (self.held_len > 0) .start_marker else .done;
    }

    /// Copies waiting bytes into `out`, which is not empty, and returns how
    /// many.
    pub fn handOn(self: *Typeahead, out: []u8) usize {
        const run: []const u8 = switch (self.phase) {
            .replies => self.replies[0..self.replies_len],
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
                .replies => self.afterReplies(),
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
        var kept = self.keep(bytes, false);
        if (self.left == 0) {
            if (kept > 0 and bytes[kept - 1] == '\n') kept -= 1;
            self.phase = .end_marker;
        }
        return kept;
    }

    /// The counts for the trace, once, when the whole type-ahead was read.
    pub fn report(self: *Typeahead) ?struct { replies: usize, dropped: usize } {
        if (self.reported or self.left > 0 or self.phase == .unread) return null;
        self.reported = true;
        return .{ .replies = self.routed_replies, .dropped = self.dropped_sequences };
    }

    /// Counts `bytes` off the type-ahead and keeps its text at the front,
    /// with no byte of an escape sequence. A reply is held to hand on when
    /// `route` is true and dropped otherwise. Returns how many bytes are
    /// kept.
    fn keep(self: *Typeahead, bytes: []u8, route: bool) usize {
        std.debug.assert(bytes.len <= self.left);
        self.left -= bytes.len;
        var kept: usize = 0;
        for (bytes) |byte| {
            if (!self.scanByte(byte, route)) continue;
            bytes[kept] = byte;
            kept += 1;
        }
        // A sequence that the type-ahead ends inside is dropped: its rest,
        // after raw mode, comes as it came.
        if (self.left == 0 and self.scan != .text) self.drop();
        return kept;
    }

    /// Reads one type-ahead byte, and returns whether it is text.
    fn scanByte(self: *Typeahead, byte: u8, route: bool) bool {
        switch (self.scan) {
            .text => return self.scanText(byte),
            .escape => {
                self.push(byte);
                if (byte == '[') {
                    self.scan = .csi;
                } else if (byte == ']' or byte == 'P' or byte == '_' or byte == '^' or byte == 'X') {
                    self.scan = .string;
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
                self.push(byte);
                switch (byte) {
                    0x20...0x2f => {},
                    0x30...0x7e, cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .ss3 => {
                self.push(byte);
                switch (byte) {
                    0x20...0x7e, cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .csi => {
                self.push(byte);
                switch (byte) {
                    0x20...0x3f => {},
                    0x40...0x7e => self.finish(route),
                    cancel, substitute => self.drop(),
                    else => return self.restart(byte),
                }
                return false;
            },
            .string => {
                self.push(byte);
                switch (byte) {
                    0x07 => self.finish(route),
                    escape => self.scan = .string_escape,
                    cancel, substitute => self.drop(),
                    0x9c => if (self.c1) self.drop(),
                    else => {},
                }
                return false;
            },
            .string_escape => {
                if (byte == '\\') {
                    self.push(byte);
                    self.finish(route);
                    return false;
                }
                // Any other byte after the ESC ends the string unfinished,
                // and the ESC begins the next sequence.
                self.drop();
                self.begin(.escape, false, escape);
                return self.scanByte(byte, route);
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
            escape => self.begin(.escape, false, byte),
            0x9b => self.begin(.csi, true, byte),
            0x90, 0x98, 0x9d, 0x9e, 0x9f => self.begin(.string, true, byte),
            0x8f => self.begin(.ss3, true, byte),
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

    /// A byte that no sequence takes ended the one being read, which is
    /// dropped. The byte is read again as text or as a new sequence.
    fn restart(self: *Typeahead, byte: u8) bool {
        self.drop();
        return self.scanText(byte);
    }

    fn begin(self: *Typeahead, scan: Scan, c1: bool, byte: u8) void {
        self.scan = scan;
        self.c1 = c1;
        self.sequence_len = 0;
        self.sequence_long = false;
        self.push(byte);
    }

    fn push(self: *Typeahead, byte: u8) void {
        if (self.sequence_len == max_reply_bytes) {
            self.sequence_long = true;
            return;
        }
        self.sequence[self.sequence_len] = byte;
        self.sequence_len += 1;
    }

    /// The sequence being read ended whole.
    fn finish(self: *Typeahead, route: bool) void {
        const reply = self.sequence[0..self.sequence_len];
        if (route and !self.c1 and !self.sequence_long and routedReply(reply) and
            self.replies_len + reply.len <= replies_capacity)
        {
            @memcpy(self.replies[self.replies_len..][0..reply.len], reply);
            self.replies_len += reply.len;
            self.routed_replies += 1;
            self.scan = .text;
            return;
        }
        self.drop();
    }

    fn drop(self: *Typeahead) void {
        self.dropped_sequences += 1;
        self.scan = .text;
    }
};

/// Whether `sequence`, a whole 7-bit escape sequence, is a terminal reply
/// that fx hands on as it came. Each is one that a reply owner takes whole
/// or that the key decoder drops whole before it makes a key or a shortcut
/// of any byte (`src/ui/input/escape_parser.zig`: a CSI whose first
/// parameter byte is `?` or `>` is discarded), so none can type text,
/// submit, or approve:
///
/// - `CSI ? … n`: a status report, such as the color scheme's `?997;1n`,
///   which the theme monitor takes.
/// - `CSI ? … c` and `CSI > … c`: primary and secondary device attributes.
/// - `CSI ? … $ y`: a DEC private mode report (DECRPM).
/// - `CSI ? … u`: the kitty keyboard flags.
/// - `CSI ? … R`: a DEC cursor position report.
/// - `OSC 11 ; … BEL` or `… ESC \`: the background color, which the theme
///   monitor takes.
///
/// An ANSI cursor report, `CSI row ; column R`, has the shape of a modified
/// F3 key, and fx asks for none before raw mode, so it is dropped. So are
/// OSC 10 and OSC 4, after whose `ESC ]` the decoder would type the rest,
/// and a graphics reply (`ESC _ G`), which the theme monitor takes only
/// while its own query waits.
fn routedReply(sequence: []const u8) bool {
    if (std.mem.startsWith(u8, sequence, "\x1b]11;")) {
        const body = if (std.mem.endsWith(u8, sequence, "\x07"))
            sequence[5 .. sequence.len - 1]
        else if (std.mem.endsWith(u8, sequence, "\x1b\\"))
            sequence[5 .. sequence.len - 2]
        else
            return false;
        for (body) |byte| if (byte < 0x20 or byte > 0x7e) return false;
        return true;
    }
    if (sequence.len < 4 or sequence[0] != escape or sequence[1] != '[') return false;
    const prefix = sequence[2];
    const final = sequence[sequence.len - 1];
    var params = sequence[3 .. sequence.len - 1];
    switch (final) {
        'n', 'u', 'R' => if (prefix != '?') return false,
        'c' => if (prefix != '?' and prefix != '>') return false,
        'y' => {
            if (prefix != '?' or params.len == 0 or params[params.len - 1] != '$') return false;
            params = params[0 .. params.len - 1];
        },
        else => return false,
    }
    for (params) |byte| switch (byte) {
        '0'...'9', ';', ':' => {},
        else => return false,
    };
    return true;
}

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
    var tty: [8192]u8 = undefined;
    @memcpy(tty[0..queued.len], queued);
    @memcpy(tty[queued.len..][0..later.len], later);
    for ([_]usize{ 1, 2, 3, 7, 64 }) |read_size| {
        var typeahead = Typeahead.start(cooked, queued.len);
        var out: [8192]u8 = undefined;
        const got = drain(&typeahead, tty[0 .. queued.len + later.len], read_size, &out);
        std.testing.expectEqualStrings(expected, got) catch |err| {
            std.debug.print("read size {d}, queued {any}\n", .{ read_size, queued });
            return err;
        };
    }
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

test "type-ahead longer than the hold reads as one paste, and its replies past the hold are dropped" {
    // Past the hold: more than a tty holds as cooked input.
    const line: [held_capacity + 64]u8 = @splat('a');
    try expectReads("\x1b[200~" ++ line ++ "x\x1b[201~", line ++ "\x1b[?997;1nx\n", "");
    try expectReads("\x1b[200~" ++ line ++ "\x1b[201~", line ++ "\n", "");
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
        try std.testing.expectEqualStrings("ab\n\r", drain(&typeahead, "ab\n\r", 64, &out));
    }
    var empty = Typeahead.start(cooked, 0);
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\n", drain(&empty, "\n", 64, &out));
}

test "type-ahead cannot end its paste early or become keys: its escape sequences are dropped whole" {
    try expectReads("\x1b[200~a\nb\x1b[201~\x1b[13u", "a\x1b[201~\x1b[13u\nb\n", "\x1b[13u");
}

/// The replies fx hands on before the paste (`routedReply`).
const handed_replies = [_][]const u8{
    "\x1b[?997;1n", // color scheme, dark
    "\x1b[?997;2n", // color scheme, light
    "\x1b[?62;22;52c", // primary device attributes
    "\x1b[>1;10;0c", // secondary device attributes
    "\x1b]11;rgb:0000/0000/0000\x1b\\", // background color, ST
    "\x1b]11;rgb:ffff/ffff/ffff\x07", // background color, BEL
    "\x1b[?2026;2$y", // DEC private mode report
    "\x1b[?5522;0$y", // clipboard mode report
    "\x1b[?31u", // kitty keyboard flags
    "\x1b[?12;40;1R", // DEC cursor position report
};

test "a terminal reply queued before raw mode goes on before the paste, and the typed text still reads as a paste" {
    for (handed_replies) |reply| {
        var buf: [4][256]u8 = undefined;
        // Alone: no paste, and later bytes as they came.
        try expectReads(reply, reply, "");
        try expectReads(try std.mem.print(&buf[0], "{s}\r", .{reply}), reply, "\r");
        // With text before, after, and around it.
        try expectReads(try std.mem.print(&buf[1], "{s}\x1b[200~hi\x1b[201~", .{reply}), try std.mem.print(&buf[2], "hi{s}", .{reply}), "");
        try expectReads(try std.mem.print(&buf[1], "{s}\x1b[200~hi\x1b[201~", .{reply}), try std.mem.print(&buf[2], "{s}hi\n", .{reply}), "");
        try expectReads(try std.mem.print(&buf[1], "{s}\x1b[200~hi\x1b[201~", .{reply}), try std.mem.print(&buf[2], "hi\n{s}", .{reply}), "");
        try expectReads(try std.mem.print(&buf[1], "{s}{s}\x1b[200~hihi\x1b[201~x", .{ reply, reply }), try std.mem.print(&buf[3], "hi{s}hi{s}\n", .{ reply, reply }), "x");
    }
}

/// Sequences that are no reply fx hands on: each is dropped whole.
const dropped_sequences = [_][]const u8{
    "\x1b[201~", // paste end
    "\x1b[200~", // paste start
    "\x1b[13u", // kitty Enter
    "\x1b[13;1u",
    "\x1b[27;5;13~", // modifyOtherKeys Ctrl+Enter
    "\x1bOM", // SS3 keypad Enter
    "\x1b[A", // arrow key
    "\x1b[1;5R", // ANSI cursor report, the shape of a modified F3
    "\x1b[12;40R",
    "\x1b[2004;1$y", // ANSI mode report
    "\x1b[I", // focus in
    "\x1b[8;24;80t", // window report
    "\x1b]10;rgb:ffff/ffff/ffff\x1b\\", // foreground color
    "\x1b]4;1;rgb:00/00/00\x07", // palette color
    "\x1b]11;a\nb\x07", // background color with a control byte
    "\x1b]52;c;aGk=\x07", // clipboard
    "\x1b_Gi=31;OK\x1b\\", // graphics reply
    "\x1bP1$r0m\x1b\\", // DCS
    "\x1b^private\x1b\\", // PM
    "\x1bXsos\x1b\\", // SOS
    "\x9b13u", // C1 CSI
    "\x9d11;rgb:0/0/0\x9c", // C1 OSC
    "\x9b?997;1n", // a C1 reply
    "\x8fM", // C1 SS3
    "\x85", // C1 next line
    "\x1bx", // Alt+x
    "\x1b(B", // charset
    "\x1b[?1;2\x18", // cancelled
};

test "every other escape sequence queued before raw mode is dropped whole, with no byte left as text" {
    for (dropped_sequences) |sequence| {
        var buf: [2][256]u8 = undefined;
        try expectReads("\r", sequence, "\r");
        try expectReads("\x1b[200~ab\x1b[201~", try std.mem.print(&buf[0], "a{s}b\n", .{sequence}), "");
        try expectReads("\x1b[200~ab\x1b[201~", try std.mem.print(&buf[1], "a{s}{s}b", .{ sequence, sequence }), "");
    }
}

test "a sequence that the type-ahead ends inside is dropped" {
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b[?997;1", "");
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b]11;rgb:0000", "");
    try expectReads("\x1b[200~hi\x1b[201~", "hi\x1b", "");
}

test "an escape inside a string ends it, and begins the next sequence" {
    try expectReads("\x1b[200~ab\x1b[201~", "a\x1b]11;rgb:0/0/0\x1b[13ub", "");
    try expectReads("\x1b[?997;1n\x1b[200~ab\x1b[201~", "a\x1b]11;x\x1b[?997;1nb", "");
}

test "UTF-8 text whose continuation bytes are C1 values stays text" {
    // `ś` is c5 9b, and `ŝ` is c5 9d: no CSI or OSC begins there.
    try expectReads("\x1b[200~\xc5\x9b\xc5\x9d \xe2\x82\xac\x1b[201~", "\xc5\x9b\xc5\x9d \xe2\x82\xac\n", "");
}

test "any mix of typed text, replies, and other sequences reads as its replies, then one paste of its text" {
    const Kind = enum { text, reply, dropped };
    const Block = struct { kind: Kind, bytes: []const u8 };
    const blocks = [_]Block{
        .{ .kind = .text, .bytes = "hi" },
        .{ .kind = .text, .bytes = "\n" },
        .{ .kind = .text, .bytes = "\xc5\x9b" },
        .{ .kind = .text, .bytes = "a\nb" },
        .{ .kind = .reply, .bytes = "\x1b[?997;1n" },
        .{ .kind = .reply, .bytes = "\x1b[?62;22c" },
        .{ .kind = .reply, .bytes = "\x1b]11;rgb:0000/0000/0000\x1b\\" },
        .{ .kind = .reply, .bytes = "\x1b[?2026;2$y" },
        .{ .kind = .reply, .bytes = "\x1b[?31u" },
        .{ .kind = .dropped, .bytes = "\x1b[13u" },
        .{ .kind = .dropped, .bytes = "\x1b[201~" },
        .{ .kind = .dropped, .bytes = "\x1bOM" },
        .{ .kind = .dropped, .bytes = "\x1b[1;5R" },
        .{ .kind = .dropped, .bytes = "\x1b_Gi=31;OK\x1b\\" },
        .{ .kind = .dropped, .bytes = "\x9b13u" },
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
        var replies: [256]u8 = undefined;
        var replies_len: usize = 0;
        var text: [64]u8 = undefined;
        var text_len: usize = 0;
        for (picks[0..picked]) |pick| {
            const block = blocks[pick];
            @memcpy(queued[queued_len..][0..block.bytes.len], block.bytes);
            queued_len += block.bytes.len;
            switch (block.kind) {
                .text => {
                    @memcpy(text[text_len..][0..block.bytes.len], block.bytes);
                    text_len += block.bytes.len;
                },
                .reply => {
                    @memcpy(replies[replies_len..][0..block.bytes.len], block.bytes);
                    replies_len += block.bytes.len;
                },
                .dropped => {},
            }
        }
        if (text_len > 0 and text[text_len - 1] == '\n') text_len -= 1;
        var expected: [512]u8 = undefined;
        const want = if (text_len > 0)
            try std.mem.print(&expected, "{s}\x1b[200~{s}\x1b[201~\r", .{ replies[0..replies_len], text[0..text_len] })
        else
            try std.mem.print(&expected, "{s}\r", .{replies[0..replies_len]});
        try expectReads(want, queued[0..queued_len], "\r");
    }
}

test "the trace counts the replies handed on and the sequences dropped, once the type-ahead was read" {
    const queued = "\x1b[?997;1nhi\x1b[13u\n";
    var typeahead = Typeahead.start(cooked, queued.len);
    try std.testing.expect(typeahead.report() == null);
    var out: [64]u8 = undefined;
    _ = drain(&typeahead, queued, 64, &out);
    const counts = typeahead.report().?;
    try std.testing.expectEqual(@as(usize, 1), counts.replies);
    try std.testing.expectEqual(@as(usize, 1), counts.dropped);
    try std.testing.expect(typeahead.report() == null);
}
