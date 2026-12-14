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

    /// Feeds `bytes` and returns whether any of them was pasted or a marker.
    pub fn feedAll(self: *Tracker, bytes: []const u8) bool {
        var pasted = false;
        for (bytes) |byte| {
            if (self.feed(byte) != .typed) pasted = true;
        }
        return pasted;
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

/// Whether fx ask must not give its terminal back yet: a paste it read part
/// of is still open, or a read left input that may belong to one. Then the
/// shell would run the paste's lines (vercel-labs/fx/188). Async-signal-safe.
pub fn holdsTerminalAtExit() bool {
    return fx_ask_paste_open.load(.acquire) or fx_ask_read_cut.load(.acquire);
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

test "a marker split across reads is still a marker" {
    var tracker: Tracker = .{};
    try testing.expect(tracker.feedAll("\x1b[2"));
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
