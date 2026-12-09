const std = @import("std");
const display_width = @import("../shared/display_width.zig");

pub fn nextCharacterEnd(text: []const u8, start: usize) usize {
    var end = @min(start, text.len);
    if (end == text.len) return end;

    const first = display_width.displayUnitAt(text, end);
    end += @max(first.byte_len, 1);
    if (isControlBoundary(text, start)) return @min(end, text.len);
    while (end < text.len) {
        const continuation = display_width.displayUnitAt(text, end);
        if (continuation.cell_width != 0 or isControlBoundary(text, end)) break;
        end += @max(continuation.byte_len, 1);
    }
    return @min(end, text.len);
}

pub fn previousCharacterStart(text: []const u8, end: usize) usize {
    const target = @min(end, text.len);
    if (target == 0) return 0;

    var current: usize = 0;
    var previous: usize = 0;
    while (current < target) {
        previous = current;
        const next = nextCharacterEnd(text, current);
        if (next >= target) return previous;
        current = next;
    }
    return previous;
}

pub fn previousWordStart(text: []const u8, cursor: usize) usize {
    var pos = @min(cursor, text.len);
    while (pos > 0) {
        const previous = previousCharacterStart(text, pos);
        if (isWordCharacterAt(text, previous)) break;
        pos = previous;
    }
    while (pos > 0) {
        const previous = previousCharacterStart(text, pos);
        if (!isWordCharacterAt(text, previous)) break;
        pos = previous;
    }
    return pos;
}

pub fn nextWordEnd(text: []const u8, cursor: usize) usize {
    var pos = @min(cursor, text.len);
    while (pos < text.len and !isWordCharacterAt(text, pos)) {
        pos = nextCharacterEnd(text, pos);
    }
    while (pos < text.len and isWordCharacterAt(text, pos)) {
        pos = nextCharacterEnd(text, pos);
    }
    return pos;
}

/// Word motion and word deletion stop where this changes, as macOS text
/// editing does: a word is letters, marks, digits, and `_`, and an apostrophe
/// between two of them, as in `don't`, stays inside the word.
pub fn isWordCharacterAt(text: []const u8, start: usize) bool {
    const rune = display_width.decodeNextRune(text, start);
    if (rune.codepoint == '\'' or rune.codepoint == right_single_quote) {
        return isBetweenWordCharacters(text, start, start + rune.len);
    }
    return isWordCharacter(rune.codepoint);
}

const right_single_quote: u21 = 0x2019;
const max_utf8_continuation_bytes = 3;

const CodepointRange = struct { first: u21, last: u21 };

/// Spaces, punctuation, symbols, and emoji above ASCII. Every other
/// codepoint above ASCII counts as a letter, mark, or digit.
const non_word_ranges = [_]CodepointRange{
    .{ .first = 0x0080, .last = 0x00BF }, // Latin-1 controls, spaces, punctuation, and symbols
    .{ .first = 0x00D7, .last = 0x00D7 }, // multiplication sign
    .{ .first = 0x00F7, .last = 0x00F7 }, // division sign
    .{ .first = 0x1680, .last = 0x1680 }, // Ogham space
    .{ .first = 0x2000, .last = 0x200B }, // spaces
    .{ .first = 0x200E, .last = 0x206F }, // dashes, quotes, bullets, and other general punctuation
    .{ .first = 0x20A0, .last = 0x20CF }, // currency signs
    .{ .first = 0x2190, .last = 0x2BFF }, // arrows, math, box drawing, shapes, dingbats, and symbols
    .{ .first = 0x2E00, .last = 0x2E7F }, // supplemental punctuation
    .{ .first = 0x3000, .last = 0x3004 }, // CJK space and punctuation
    .{ .first = 0x3008, .last = 0x3020 }, // CJK brackets and marks
    .{ .first = 0x3030, .last = 0x3030 }, // wavy dash
    .{ .first = 0x3036, .last = 0x3037 },
    .{ .first = 0x303D, .last = 0x303F },
    .{ .first = 0xFE10, .last = 0xFE1F }, // vertical forms
    .{ .first = 0xFE30, .last = 0xFE6F }, // CJK compatibility and small forms
    .{ .first = 0xFEFF, .last = 0xFEFF }, // zero width no-break space
    .{ .first = 0xFF01, .last = 0xFF0F }, // fullwidth punctuation
    .{ .first = 0xFF1A, .last = 0xFF20 },
    .{ .first = 0xFF3B, .last = 0xFF3E },
    .{ .first = 0xFF40, .last = 0xFF40 },
    .{ .first = 0xFF5B, .last = 0xFF65 },
    .{ .first = 0xFFE0, .last = 0xFFFF }, // fullwidth symbols and specials
    .{ .first = 0x1F000, .last = 0x1FBFF }, // emoji, pictographs, and other symbols
};

fn isWordCharacter(codepoint: u21) bool {
    if (codepoint < 0x80) {
        return codepoint == '_' or std.ascii.isAlphanumeric(@intCast(codepoint));
    }
    for (non_word_ranges) |range| {
        if (codepoint >= range.first and codepoint <= range.last) return false;
    }
    return true;
}

fn isBetweenWordCharacters(text: []const u8, start: usize, end: usize) bool {
    if (start == 0 or end >= text.len) return false;
    return isWordCharacter(codepointBefore(text, start)) and
        isWordCharacter(display_width.decodeNextRune(text, end).codepoint);
}

fn codepointBefore(text: []const u8, end: usize) u21 {
    var start = end - 1;
    var continuation_bytes: usize = 0;
    while (start > 0 and continuation_bytes < max_utf8_continuation_bytes and
        (text[start] & 0xC0) == 0x80)
    {
        start -= 1;
        continuation_bytes += 1;
    }
    return display_width.decodeNextRune(text, start).codepoint;
}

pub fn logicalLineStart(text: []const u8, cursor: usize) usize {
    var start = @min(cursor, text.len);
    while (start > 0 and text[start - 1] != '\n') start -= 1;
    return start;
}

pub fn logicalLineEnd(text: []const u8, cursor: usize) usize {
    var end = @min(cursor, text.len);
    while (end < text.len and text[end] != '\n') end += 1;
    return end;
}

fn lineIsBlank(text: []const u8, start: usize, end: usize) bool {
    for (text[start..end]) |byte| switch (byte) {
        ' ', '\t', '\r' => {},
        else => return false,
    };
    return true;
}

fn previousLineStart(text: []const u8, line_start: usize) ?usize {
    if (line_start == 0) return null;
    return logicalLineStart(text, line_start - 1);
}

pub fn previousParagraphStart(text: []const u8, cursor: usize) usize {
    var line_start = logicalLineStart(text, cursor);
    var line_end = logicalLineEnd(text, line_start);

    while (lineIsBlank(text, line_start, line_end)) {
        line_start = previousLineStart(text, line_start) orelse return 0;
        line_end = logicalLineEnd(text, line_start);
    }

    var paragraph_start = line_start;
    while (previousLineStart(text, paragraph_start)) |candidate| {
        if (lineIsBlank(text, candidate, logicalLineEnd(text, candidate))) break;
        paragraph_start = candidate;
    }
    if (cursor > paragraph_start) return paragraph_start;

    var previous = previousLineStart(text, paragraph_start) orelse return 0;
    while (lineIsBlank(text, previous, logicalLineEnd(text, previous))) {
        previous = previousLineStart(text, previous) orelse return 0;
    }
    var previous_start = previous;
    while (previousLineStart(text, previous_start)) |candidate| {
        if (lineIsBlank(text, candidate, logicalLineEnd(text, candidate))) break;
        previous_start = candidate;
    }
    return previous_start;
}

pub fn nextParagraphStart(text: []const u8, cursor: usize) usize {
    var line_start = logicalLineStart(text, cursor);
    var line_end = logicalLineEnd(text, line_start);

    while (!lineIsBlank(text, line_start, line_end)) {
        if (line_end == text.len) return text.len;
        line_start = line_end + 1;
        line_end = logicalLineEnd(text, line_start);
    }
    while (lineIsBlank(text, line_start, line_end)) {
        if (line_end == text.len) return text.len;
        line_start = line_end + 1;
        line_end = logicalLineEnd(text, line_start);
    }
    return line_start;
}

pub fn previousWhitespaceDelimitedTokenStart(
    text: []const u8,
    cursor: usize,
    lower_bound: usize,
) usize {
    var pos = @min(cursor, text.len);
    const lower = @min(lower_bound, pos);
    while (pos > lower) {
        const previous = previousCharacterStart(text, pos);
        if (!isWhitespaceCharacter(text, previous)) break;
        pos = previous;
    }
    while (pos > lower) {
        const previous = previousCharacterStart(text, pos);
        if (isWhitespaceCharacter(text, previous)) break;
        pos = previous;
    }
    return pos;
}

fn isControlBoundary(text: []const u8, start: usize) bool {
    const codepoint = display_width.decodeNextRune(text, start).codepoint;
    return codepoint < 0x20 or codepoint == 0x7F;
}

fn isWhitespaceCharacter(text: []const u8, start: usize) bool {
    const codepoint = display_width.decodeNextRune(text, start).codepoint;
    return codepoint <= 0x7F and std.ascii.isWhitespace(@intCast(codepoint));
}

test "character boundaries group terminal character continuations" {
    const decomposed = "Ae\u{301}B";
    try std.testing.expectEqual(@as(usize, 4), nextCharacterEnd(decomposed, 1));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(decomposed, 4));

    const flag = "A🇺🇸B";
    try std.testing.expectEqual(@as(usize, 1 + "🇺🇸".len), nextCharacterEnd(flag, 1));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(flag, 1 + "🇺🇸".len));

    const modifier = "A👍🏽B";
    try std.testing.expectEqual(@as(usize, 1 + "👍🏽".len), nextCharacterEnd(modifier, 1));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(modifier, 1 + "👍🏽".len));

    const family = "A👨‍👩‍👧‍👦B";
    try std.testing.expectEqual(@as(usize, 1 + "👨‍👩‍👧‍👦".len), nextCharacterEnd(family, 1));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(family, 1 + "👨‍👩‍👧‍👦".len));
}

test "character boundaries preserve ascii and precomposed utf8" {
    const text = "AéB";
    try std.testing.expectEqual(@as(usize, 1), nextCharacterEnd(text, 0));
    try std.testing.expectEqual(@as(usize, 3), nextCharacterEnd(text, 1));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(text, 3));
    try std.testing.expectEqual(@as(usize, 3), previousCharacterStart(text, text.len));
    try std.testing.expectEqual(@as(usize, 0), previousCharacterStart(text, 0));
    try std.testing.expectEqual(text.len, nextCharacterEnd(text, text.len + 10));
}

test "control bytes remain independent character boundaries" {
    const text = "A\n\u{301}\tB";
    try std.testing.expectEqual(@as(usize, 1), nextCharacterEnd(text, 0));
    try std.testing.expectEqual(@as(usize, 2), nextCharacterEnd(text, 1));
    try std.testing.expectEqual(@as(usize, 4), nextCharacterEnd(text, 2));
    try std.testing.expectEqual(@as(usize, 5), nextCharacterEnd(text, 4));
    try std.testing.expectEqual(@as(usize, 4), previousCharacterStart(text, 5));
    try std.testing.expectEqual(@as(usize, 2), previousCharacterStart(text, 4));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart(text, 2));
}

test "word boundaries use whole terminal characters" {
    const text = "alpha beta gamma";
    try std.testing.expectEqual(@as(usize, 11), previousWordStart(text, text.len));
    try std.testing.expectEqual(@as(usize, 6), previousWordStart(text, 11));
    try std.testing.expectEqual(@as(usize, 5), nextWordEnd(text, 0));
    try std.testing.expectEqual(@as(usize, 10), nextWordEnd(text, 5));
    try std.testing.expectEqual(text.len, nextWordEnd(text, 11));

    const unicode = "one e\u{301}lan 🇺🇸 flag";
    const flag_start = std.mem.find(u8, unicode, "🇺🇸").?;
    try std.testing.expectEqual(unicode.len, nextWordEnd(unicode, "one e\u{301}lan".len));
    try std.testing.expectEqual(@as(usize, 4), previousWordStart(unicode, flag_start));
}

test "word characters are letters marks and digits, as on macOS" {
    const words = [_][]const u8{ "a", "Z", "7", "_", "é", "e\u{301}", "ж", "日", "ｱ", "Ａ" };
    for (words) |text| try std.testing.expect(isWordCharacterAt(text, 0));

    const edges = [_][]const u8{
        " ",        "-", "'", ".", "\u{a0}",
        "×",
        "÷",
        "–",
        "—",
        "‘",
        "’",
        "“",
        "”",
        "…",
        "•",
        "€",
        "→",
        "≠",
        "│",
        "★",
        "✅",
        "、",
        "。",
        "「",
        "！",
        "（",
        "\u{3000}",
        "🙂",
        "🇺🇸",
        "👍🏽",
    };
    for (edges) |text| try std.testing.expect(!isWordCharacterAt(text, 0));
}

test "an apostrophe between two word characters stays inside the word" {
    for ([_][]const u8{ "don't stop", "don’t stop" }) |text| {
        const word_end = std.mem.findScalar(u8, text, ' ').?;
        try std.testing.expectEqual(word_end, nextWordEnd(text, 0));
        try std.testing.expectEqual(@as(usize, 0), previousWordStart(text, word_end));
    }

    const quoted = "say 'hi' 'x";
    try std.testing.expectEqual(@as(usize, "say 'hi".len), nextWordEnd(quoted, "say".len));
    try std.testing.expectEqual(@as(usize, "say '".len), previousWordStart(quoted, "say 'hi'".len));
    try std.testing.expectEqual(@as(usize, "say 'hi' '".len), previousWordStart(quoted, quoted.len));
    try std.testing.expectEqual(@as(usize, "rock".len), nextWordEnd("rock''n", 0));
    try std.testing.expectEqual(@as(usize, "dogs".len), nextWordEnd("dogs'", 0));
}

test "dashes quotes and emoji end a word" {
    const text = "foo—bar “baz” 🙂qux";
    try std.testing.expectEqual(@as(usize, "foo".len), nextWordEnd(text, 0));
    try std.testing.expectEqual(@as(usize, "foo—bar".len), nextWordEnd(text, "foo".len));
    try std.testing.expectEqual(@as(usize, "foo—bar “baz".len), nextWordEnd(text, "foo—bar".len));
    try std.testing.expectEqual(@as(usize, "foo—bar “baz” 🙂".len), previousWordStart(text, text.len));
    try std.testing.expectEqual(@as(usize, "foo—bar “".len), previousWordStart(text, "foo—bar “baz” 🙂".len));
    try std.testing.expectEqual(@as(usize, "foo—".len), previousWordStart(text, "foo—bar".len));
}

test "word boundaries stay in bounds and move one way on broken utf8" {
    const cases = [_][]const u8{
        "",                 "'",                                 "a'",            "'a",         "\x80'a",
        "a'\x80",           "\xe2\x80",                          "a\xe2\x80\x99", "\xff\xfe'x", "x'\xbf\xbf\xbf\xbfy",
        "don\xe2\x80\x99t", "\xf0\x9f\x99\x82'\xf0\x9f\x99\x82",
    };
    for (cases) |text| {
        for (0..text.len + 2) |cursor| {
            const end = nextWordEnd(text, cursor);
            try std.testing.expect(end >= @min(cursor, text.len) and end <= text.len);
            try std.testing.expect(previousWordStart(text, cursor) <= @min(cursor, text.len));
            if (cursor < text.len) _ = isWordCharacterAt(text, cursor);
        }
    }
}

test "logical line boundaries clamp to the current line" {
    const text = "alpha\nbeta\ngamma";
    try std.testing.expectEqual(@as(usize, 0), logicalLineStart(text, 5));
    try std.testing.expectEqual(@as(usize, 6), logicalLineStart(text, 8));
    try std.testing.expectEqual(@as(usize, 10), logicalLineEnd(text, 6));
    try std.testing.expectEqual(text.len, logicalLineEnd(text, text.len + 10));
}

test "paragraph boundaries move across blank-line-delimited blocks" {
    const text = "alpha\nbeta\n \t\ngamma\ndelta\n\nlast";
    const gamma = std.mem.find(u8, text, "gamma").?;
    const last = std.mem.find(u8, text, "last").?;

    try std.testing.expectEqual(@as(usize, 0), previousParagraphStart(text, "alpha\nbeta".len));
    try std.testing.expectEqual(@as(usize, 0), previousParagraphStart(text, gamma));
    try std.testing.expectEqual(gamma, nextParagraphStart(text, 0));
    try std.testing.expectEqual(last, nextParagraphStart(text, gamma));
    try std.testing.expectEqual(text.len, nextParagraphStart(text, last));
}

test "whitespace delimited token boundary stays within its logical line" {
    const text = "alpha\n  beta gamma";
    const line_start = logicalLineStart(text, text.len);
    try std.testing.expectEqual(@as(usize, 13), previousWhitespaceDelimitedTokenStart(text, text.len, line_start));
    try std.testing.expectEqual(@as(usize, 8), previousWhitespaceDelimitedTokenStart(text, 13, line_start));
    try std.testing.expectEqual(line_start, previousWhitespaceDelimitedTokenStart(text, 8, line_start));

    const unicode = "one\te\u{301}lan";
    try std.testing.expectEqual(@as(usize, 4), previousWhitespaceDelimitedTokenStart(unicode, unicode.len, 0));
}

test "character boundary offsets stay ordered and in bounds" {
    const cases = [_][]const u8{
        "",
        "ascii",
        "e\u{301}",
        "🇺🇸",
        "👍🏽",
        "👨‍👩‍👧‍👦",
        "\u{301}\u{302}x",
    };

    for (cases) |text| {
        var cursor: usize = 0;
        while (cursor < text.len) {
            const next = nextCharacterEnd(text, cursor);
            try std.testing.expect(next > cursor);
            try std.testing.expect(next <= text.len);
            try std.testing.expectEqual(cursor, previousCharacterStart(text, next));
            cursor = next;
        }
        try std.testing.expectEqual(text.len, cursor);
    }
}
