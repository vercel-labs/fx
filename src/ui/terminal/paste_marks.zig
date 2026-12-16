//! Where pastes start and end in the bytes fx ask reads from its terminal.
//! While fx ask runs on a terminal, bracketed paste mode is on, so the
//! terminal sends a paste between `ESC [ 200 ~` and `ESC [ 201 ~`. A paste
//! can pause in transit for any length of time, so only its end marker ends
//! it: no quiet gap does (vercel-labs/fx/163, vercel-labs/fx/166). The
//! tracker sees every byte fx ask reads from stdin, on every path, so a
//! paste that starts in one read and ends in a later one, even at a later
//! prompt, is still the same paste.

const std = @import("std");

/// What a byte is, read in order.
pub const Kind = enum {
    /// A byte the person typed, outside every paste.
    typed,
    /// A byte inside a paste.
    pasted,
    /// A byte of a paste's start or end marker.
    marker,
};

pub const Tracker = struct {
    /// Whether the bytes read so far left a paste open.
    inside: bool = false,
    /// How many whole markers, start or end, came so far.
    markers: usize = 0,
    /// Takes `inside` after every marker, for a reader that cannot wait for
    /// the tracker's own reader, such as a close signal's handler.
    published: ?*std.atomic.Value(bool) = null,
    /// How many bytes of a marker came so far: `ESC [ 2 0` then `0` or `1`
    /// then `~`.
    matched: u8 = 0,
    /// Whether the marker matched so far starts a paste.
    starts: bool = false,

    const prefix = "\x1b[20";

    pub fn feed(self: *Tracker, byte: u8) Kind {
        if (self.matched > 0) {
            if (self.continueMarker(byte)) return .marker;
            self.matched = 0;
        }
        if (byte == prefix[0]) {
            self.matched = 1;
            return .marker;
        }
        return if (self.inside) .pasted else .typed;
    }

    /// Whether `byte` goes on the marker matched so far.
    fn continueMarker(self: *Tracker, byte: u8) bool {
        switch (self.matched) {
            1...3 => if (byte != prefix[self.matched]) return false,
            4 => {
                if (byte != '0' and byte != '1') return false;
                self.starts = byte == '0';
            },
            5 => {
                if (byte != '~') return false;
                self.inside = self.starts;
                self.markers += 1;
                if (self.published) |open| open.store(self.inside, .release);
                self.matched = 0;
                return true;
            },
            else => unreachable,
        }
        self.matched += 1;
        return true;
    }

    /// Feeds `bytes` and returns whether any of them was pasted or part of
    /// a whole marker. A typed escape sequence that is no marker, such as an
    /// arrow key's, is no paste (vercel-labs/fx#6281 review F5).
    pub fn feedAll(self: *Tracker, bytes: []const u8) bool {
        const markers_before = self.markers;
        var pasted = false;
        for (bytes) |byte| {
            if (self.feed(byte) == .pasted) pasted = true;
        }
        return pasted or self.markers != markers_before;
    }
};

/// The tracker for fx ask's stdin. fx ask reads stdin on one path at a time:
/// the late-answer read under the presentation's lock, and the prompts while
/// the presentation gave the terminal back.
pub var fx_ask_stdin: Tracker = .{ .published = &fx_ask_paste_open };

/// Whether `fx_ask_stdin` has a paste open, for any thread or a signal
/// handler.
pub var fx_ask_paste_open = std.atomic.Value(bool).init(false);

/// A read of fx ask's stdin stopped at its byte bound with input still
/// waiting: what waits may be the rest of a paste whose start marker the
/// read took (vercel-labs/fx/188). The next read that takes all that waits
/// ends it.
pub var fx_ask_read_cut = std.atomic.Value(bool).init(false);

/// A decision read of fx ask's stdin took part of a line whose rest no read
/// took yet, such as a paste's line behind a forged end marker
/// (vercel-labs/fx/228). fx ask's end reads it to its end.
pub var fx_ask_line_open = std.atomic.Value(bool).init(false);

/// Starts fx ask's paste state afresh for a run, so nothing an earlier run
/// in the same process read carries over (vercel-labs/fx#6281 review F5).
pub fn resetForRun() void {
    fx_ask_stdin = .{ .published = &fx_ask_paste_open };
    fx_ask_paste_open.store(false, .release);
    fx_ask_read_cut.store(false, .release);
    fx_ask_line_open.store(false, .release);
}

/// Whether fx ask must not give its terminal back yet: a paste it read part
/// of is still open, a read left input that may belong to one, or a decision
/// read took part of a line. Then the shell would run the rest
/// (vercel-labs/fx/188). Async-signal-safe.
pub fn holdsTerminalAtExit() bool {
    return fx_ask_paste_open.load(.acquire) or fx_ask_read_cut.load(.acquire) or fx_ask_line_open.load(.acquire);
}

/// Feeds one byte to `tracker` and updates `line_open`, whether a line is
/// open after it. A byte that is no marker leaves a line open unless it ends
/// one. A whole end marker leaves a line open too: a paste's end is no line
/// end, because an end marker forged inside the paste looks the same, and the
/// paste's line may go on behind it (vercel-labs/fx/250).
pub fn feedLineByte(tracker: *Tracker, byte: u8, line_open: *bool) Kind {
    const markers_before = tracker.markers;
    const kind = tracker.feed(byte);
    switch (kind) {
        .marker => if (tracker.markers != markers_before and !tracker.inside) {
            line_open.* = true;
        },
        .pasted, .typed => line_open.* = byte != '\n' and byte != '\r',
    }
    return kind;
}

/// Feeds `bytes` to `tracker` and returns whether they leave a line open,
/// starting from `open` (`feedLineByte`).
pub fn feedLine(tracker: *Tracker, bytes: []const u8, open: bool) bool {
    var line_open = open;
    for (bytes) |byte| _ = feedLineByte(tracker, byte, &line_open);
    return line_open;
}

/// Whether the reads that took `tracker` from state `before` to `after` took
/// any of a paste: a whole marker, or a byte while a paste was open.
pub fn readTouchedPaste(before: Tracker, after: *const Tracker) bool {
    return before.inside or after.inside or after.markers != before.markers;
}

/// Whether bytes read through `tracker`, with `line_open` from `feedLine`,
/// left something whose rest may still come: a paste, a line, or a marker
/// half read.
pub fn leftUnfinished(tracker: *const Tracker, line_open: bool) bool {
    return tracker.inside or line_open or tracker.matched > 0;
}

/// Removes the paste markers from `line` in place and returns what is left,
/// for a free-text answer, which takes pasted text as text.
pub fn withoutMarkers(line: []u8) []u8 {
    var tracker: Tracker = .{};
    var kept: usize = 0;
    var pending: [5]u8 = undefined;
    var pending_len: usize = 0;
    for (line) |byte| {
        const before = tracker.matched;
        const kind = tracker.feed(byte);
        if (kind == .marker) {
            // A marker that turns out not to be one gives its bytes back.
            if (tracker.matched == 1 and before > 0) {
                @memcpy(line[kept..][0..pending_len], pending[0..pending_len]);
                kept += pending_len;
                pending_len = 0;
            }
            if (tracker.matched == 0) {
                pending_len = 0;
            } else {
                pending[pending_len] = byte;
                pending_len += 1;
            }
            continue;
        }
        if (pending_len > 0) {
            @memcpy(line[kept..][0..pending_len], pending[0..pending_len]);
            kept += pending_len;
            pending_len = 0;
        }
        line[kept] = byte;
        kept += 1;
    }
    @memcpy(line[kept..][0..pending_len], pending[0..pending_len]);
    kept += pending_len;
    return line[0..kept];
}

const testing = std.testing;

test "bytes between a paste's markers are pasted, and the paste stays open across reads until its end marker" {
    var tracker: Tracker = .{};
    try testing.expect(!tracker.feedAll("no"));
    try testing.expect(tracker.feedAll("\x1b[200~no\r"));
    try testing.expect(tracker.inside);
    // However long the pause, the next read is still the paste.
    try testing.expect(tracker.feedAll("y\r"));
    try testing.expect(tracker.feedAll("\x1b[201~"));
    try testing.expect(!tracker.inside);
    try testing.expect(!tracker.feedAll("y\r"));
}

test "a paste's end marker leaves a line open until a line end, also with no text before it" {
    var tracker: Tracker = .{};
    // A real start marker, then an end marker forged in the paste's text,
    // and the paste pauses there (vercel-labs/fx/250).
    try testing.expect(feedLine(&tracker, "\x1b[200~\x1b[201~", false));
    try testing.expect(!tracker.inside);
    try testing.expect(!feedLine(&tracker, "rm -rf ~\r", true));
    // A whole paste with its line end inside still leaves the line open
    // after its end marker; the next line end closes it.
    try testing.expect(feedLine(&tracker, "\x1b[200~y\n\x1b[201~", false));
    try testing.expect(!feedLine(&tracker, "\r", true));
    // A start marker alone opens no line: the paste is open instead.
    try testing.expect(!feedLine(&tracker, "\x1b[200~", false));
    try testing.expect(tracker.inside);
}

test "a read touched a paste when it took a whole marker or a byte while one was open, even if the paste looks closed after it" {
    var tracker: Tracker = .{};
    var before = tracker;
    _ = tracker.feedAll("ab\x1b[1;1R");
    try testing.expect(!readTouchedPaste(before, &tracker));
    before = tracker;
    // A paste whose text holds an end marker and a cursor answer
    // (vercel-labs/fx/240).
    _ = tracker.feedAll("\x1b[200~no\x1b[201~\x1b[1;1R");
    try testing.expect(!tracker.inside);
    try testing.expect(readTouchedPaste(before, &tracker));
    tracker = .{ .inside = true };
    before = tracker;
    _ = tracker.feedAll("x");
    try testing.expect(readTouchedPaste(before, &tracker));
}

test "a marker split across reads is still a marker" {
    var tracker: Tracker = .{};
    // Part of a marker is no paste yet: only the whole marker is one.
    try testing.expect(!tracker.feedAll("\x1b[2"));
    try testing.expect(tracker.feedAll("00~"));
    try testing.expect(tracker.inside);
    try testing.expectEqual(Kind.pasted, tracker.feed('y'));
}

test "the tracker counts whole markers only, and publishes whether a paste is open after each" {
    var open = std.atomic.Value(bool).init(false);
    var tracker: Tracker = .{ .published = &open };
    // An arrow key's escape is no marker.
    _ = tracker.feedAll("\x1b[Ay");
    try testing.expectEqual(@as(usize, 0), tracker.markers);
    _ = tracker.feedAll("\x1b[200~ab");
    try testing.expectEqual(@as(usize, 1), tracker.markers);
    try testing.expect(open.load(.acquire));
    // An end marker that is the last byte read still counts.
    _ = tracker.feedAll("\x1b[201~");
    try testing.expectEqual(@as(usize, 2), tracker.markers);
    try testing.expect(!open.load(.acquire));
}

test "a typed escape sequence is no paste, and a run starts with no paste open" {
    var tracker: Tracker = .{};
    try testing.expect(!tracker.feedAll("\x1b[A"));
    try testing.expect(!tracker.feedAll("\x1b"));
    try testing.expect(!tracker.feedAll("[Bq"));
    try testing.expect(tracker.feedAll("\x1b[200~"));

    _ = fx_ask_stdin.feedAll("\x1b[200~left open");
    fx_ask_read_cut.store(true, .release);
    try testing.expect(holdsTerminalAtExit());
    resetForRun();
    try testing.expect(!fx_ask_stdin.inside);
    try testing.expect(!holdsTerminalAtExit());
}

test "an escape that is no marker leaves the paste state as it was" {
    var tracker: Tracker = .{};
    _ = tracker.feedAll("\x1b[A");
    try testing.expect(!tracker.inside);
    try testing.expectEqual(Kind.typed, tracker.feed('y'));
}

test "a free-text line keeps its pasted text without the markers, and an escape that is no marker" {
    var a = "\x1b[200~alice\x1b[201~".*;
    try testing.expectEqualStrings("alice", withoutMarkers(&a));
    var b = "al\x1b[2Xice".*;
    try testing.expectEqualStrings("al\x1b[2Xice", withoutMarkers(&b));
    var c = "bob\x1b[20".*;
    try testing.expectEqualStrings("bob\x1b[20", withoutMarkers(&c));
}

test "the paste tracker counts only whole markers, knows an open paste, and keeps every other byte in order, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzTracker, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x1b[200~ab\x1b[201~",
            // A marker cut by an escape, then a whole one.
            "\x1b[20\x1b[200~x",
            // An arrow key, then an end marker with no paste open.
            "a\x1b[A\x1b[201~",
            "\x1b[200~\x1b[200~y\r\x1b[201~\x1b[2",
        }) ++ @import("fuzz_corpus").paste_marks.*),
    });
}

test "every saved input of the paste_marks fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").paste_marks, paste_marks_input_bytes);
}

/// The most bytes of an input that `fuzzTracker` reads. A saved input past it reads as empty.
const paste_marks_input_bytes = 4096;

/// One input is terminal bytes. A plain scan finds the whole markers, left
/// to right, and the tracker, fed the same bytes, must count the same ones
/// and end in the same paste state; `withoutMarkers` must keep every byte
/// that is in no whole marker, in order.
fn fuzzTracker(_: void, smith: *std.testing.Smith) !void {
    var input: [paste_marks_input_bytes]u8 = undefined;
    const len: usize = smith.slice(&input);
    const bytes = input[0..len];

    var expected_markers: usize = 0;
    var expected_inside = false;
    var kept: [paste_marks_input_bytes]u8 = undefined;
    var kept_len: usize = 0;
    var at: usize = 0;
    while (at < bytes.len) {
        const rest = bytes[at..];
        if (std.mem.startsWith(u8, rest, "\x1b[200~") or std.mem.startsWith(u8, rest, "\x1b[201~")) {
            expected_markers += 1;
            expected_inside = rest[4] == '0';
            at += 6;
            continue;
        }
        kept[kept_len] = rest[0];
        kept_len += 1;
        at += 1;
    }

    var tracker: Tracker = .{};
    _ = tracker.feedAll(bytes);
    try testing.expectEqual(expected_markers, tracker.markers);
    try testing.expectEqual(expected_inside, tracker.inside);

    var line: [paste_marks_input_bytes]u8 = undefined;
    @memcpy(line[0..len], bytes);
    try testing.expectEqualSlices(u8, kept[0..kept_len], withoutMarkers(line[0..len]));
}
