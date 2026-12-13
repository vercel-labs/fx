//! Keys typed before fx turns raw mode on wait in the tty as cooked input.
//! With ICRNL on, the kernel already turned their Enter into a line feed,
//! the byte fx reads as Ctrl+J, so a prompt or a command typed while fx
//! started would get a new line instead of being sent. In cooked input
//! Enter and Ctrl+J are the same byte, and Enter is the key a person types
//! there, so fx reads each line feed among those bytes as Enter. Bytes that
//! arrive after raw mode turned on are never changed
//! (`tests/e2e/tui-resume-open.test.ts` "a plain launch prompt waits,
//! unsent, in the composer of the session a /new before the first frame
//! opens (D112)").

const std = @import("std");

/// The tty settings fx found at startup that made queued bytes cooked.
pub const FoundMode = struct {
    canonical: bool,
    cr_to_nl: bool,
};

/// The type-ahead not yet read: the bytes that waited in the tty when raw
/// mode turned on, while the mode fx found turned Enter into a line feed.
pub const Typeahead = struct {
    left: usize = 0,

    /// `queued` is the count of bytes that waited in the tty right after
    /// raw mode turned on.
    pub fn start(found: FoundMode, queued: usize) Typeahead {
        return .{ .left = if (found.canonical and found.cr_to_nl) queued else 0 };
    }

    /// Turns each line feed among the type-ahead in `bytes`, the next bytes
    /// read from the tty, into the carriage return of the Enter the person
    /// typed. Returns how many it turned.
    pub fn convert(self: *Typeahead, bytes: []u8) usize {
        const count = @min(self.left, bytes.len);
        var turned: usize = 0;
        for (bytes[0..count]) |*byte| {
            if (byte.* != '\n') continue;
            byte.* = '\r';
            turned += 1;
        }
        self.left -= count;
        return turned;
    }
};

const cooked: FoundMode = .{ .canonical = true, .cr_to_nl = true };

test "a line feed typed before raw mode reads as Enter" {
    var typeahead = Typeahead.start(cooked, 5);
    var bytes = "/new\n".*;
    try std.testing.expectEqual(@as(usize, 1), typeahead.convert(&bytes));
    try std.testing.expectEqualStrings("/new\r", &bytes);
    try std.testing.expectEqual(@as(usize, 0), typeahead.left);
}

test "a line feed after the queued bytes stays Ctrl+J" {
    var typeahead = Typeahead.start(cooked, 3);
    var bytes = "ab\nc\n".*;
    try std.testing.expectEqual(@as(usize, 1), typeahead.convert(&bytes));
    try std.testing.expectEqualStrings("ab\rc\n", &bytes);

    var later = "\n".*;
    try std.testing.expectEqual(@as(usize, 0), typeahead.convert(&later));
    try std.testing.expectEqualStrings("\n", &later);
}

test "a tty without ICRNL or without canonical input keeps its line feeds" {
    for ([_]FoundMode{
        .{ .canonical = true, .cr_to_nl = false },
        .{ .canonical = false, .cr_to_nl = true },
        .{ .canonical = false, .cr_to_nl = false },
    }) |found| {
        var typeahead = Typeahead.start(found, 4);
        var bytes = "ab\n\n".*;
        try std.testing.expectEqual(@as(usize, 0), typeahead.convert(&bytes));
        try std.testing.expectEqualStrings("ab\n\n", &bytes);
    }
}

test "type-ahead of several lines reads as one Enter for each, in order" {
    var typeahead = Typeahead.start(cooked, 4);
    var bytes = "a\nb\n".*;
    try std.testing.expectEqual(@as(usize, 2), typeahead.convert(&bytes));
    try std.testing.expectEqualStrings("a\rb\r", &bytes);
}

test "type-ahead read in pieces turns every line feed in it and none after it" {
    var typeahead = Typeahead.start(cooked, 5);
    var first = "a\n".*;
    try std.testing.expectEqual(@as(usize, 1), typeahead.convert(&first));
    try std.testing.expectEqualStrings("a\r", &first);
    try std.testing.expectEqual(@as(usize, 3), typeahead.left);

    var second = "b\n\n\n".*;
    try std.testing.expectEqual(@as(usize, 2), typeahead.convert(&second));
    try std.testing.expectEqualStrings("b\r\r\n", &second);
    try std.testing.expectEqual(@as(usize, 0), typeahead.left);
}

test "a read that crosses the end of the type-ahead keeps every later byte as it came" {
    var typeahead = Typeahead.start(cooked, 2);
    const later = "\n\r\x1b[200~x\ny\x1b[201~\n";
    var bytes = ("a\n" ++ later).*;
    try std.testing.expectEqual(@as(usize, 1), typeahead.convert(&bytes));
    try std.testing.expectEqualStrings("a\r", bytes[0..2]);
    try std.testing.expectEqualSlices(u8, later, bytes[2..]);
}

test "a read of nothing leaves the type-ahead as it was" {
    var typeahead = Typeahead.start(cooked, 2);
    var empty: [0]u8 = .{};
    try std.testing.expectEqual(@as(usize, 0), typeahead.convert(&empty));
    try std.testing.expectEqual(@as(usize, 2), typeahead.left);
}
