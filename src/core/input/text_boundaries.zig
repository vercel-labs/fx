const std = @import("std");
const builtin = @import("builtin");
const display_width = @import("../shared/display_width.zig");
const unicode_classes = @import("../shared/unicode_classes.zig");
const text_utils = @import("../shared/text_utils.zig");

/// How many characters tests have stepped over, so a test can pin how much
/// work a scan does without reading a clock (`RULES.md` R7.3).
threadlocal var test_character_steps: usize = 0;

pub fn characterStepsForTest() usize {
    comptime std.debug.assert(builtin.is_test);
    return test_character_steps;
}

pub fn nextCharacterEnd(text: []const u8, start: usize) usize {
    if (builtin.is_test) test_character_steps += 1;
    var end = @min(start, text.len);
    if (end == text.len) return end;

    const first = display_width.displayUnitAt(text, end);
    end += @max(first.byte_len, 1);
    if (isStandaloneCharacter(text, start)) return @min(end, text.len);
    while (end < text.len) {
        const continuation = display_width.displayUnitAt(text, end);
        if (continuation.cell_width != 0 or isStandaloneCharacter(text, end)) break;
        end += @max(continuation.byte_len, 1);
    }
    return @min(end, text.len);
}

pub fn previousCharacterStart(text: []const u8, end: usize) usize {
    const target = @min(end, text.len);
    if (target == 0) return 0;

    var current = characterScanStart(text, target);
    var previous = current;
    while (current < target) {
        previous = current;
        const next = nextCharacterEnd(text, current);
        if (next >= target) return previous;
        current = next;
    }
    return previous;
}

/// True when a character starts at `index` in a scan from the text start.
pub fn isCharacterStart(text: []const u8, index: usize) bool {
    if (index == 0 or index >= text.len) return true;
    return nextCharacterEnd(text, previousCharacterStart(text, index)) == index;
}

/// Where a forward scan to the character before `end` can start: the
/// nearest place before it that starts a whole character, or the text start.
/// The tests "a character scan from the nearest whole character agrees with
/// a full scan on mixed text" and the one before it pin this.
fn characterScanStart(text: []const u8, end: usize) usize {
    var index = @min(end, text.len);
    while (index > 0) {
        index -= 1;
        if (startsWholeCharacter(text, index)) return index;
    }
    return 0;
}

/// True when a scan from the text start always begins a character at `index`.
/// An ASCII byte does, since none is a zero width continuation and only a
/// keycap, which an ASCII byte begins, groups one with others. So does a
/// standalone character, which nothing before it joins. Another codepoint
/// does when it has width and no emoji sequence from before can cover it,
/// since a character takes in only zero width units and the rest of its
/// sequence. A `false` here only means unknown, and the scan starts earlier.
fn startsWholeCharacter(text: []const u8, index: usize) bool {
    const byte = text[index];
    if (byte < 0x80) return true;
    if (byte & 0xC0 == 0x80) return false;
    if (isStandaloneCharacter(text, index)) return true;
    if (display_width.displayUnitAt(text, index).cell_width == 0) return false;
    return !display_width.mayBeInsideEmojiSequence(text, index);
}

pub fn previousWordStart(text: []const u8, cursor: usize) usize {
    return previousRunStart(text, cursor, 0, .word);
}

/// The characters a backward run scan keeps together: word characters, or
/// every character but a space.
pub const Run = enum { word, non_whitespace };

/// Where a backward scan from `cursor` stops that skips the characters
/// outside `run`, then the characters in it, and goes no lower than
/// `lower_bound`, which starts a character.
///
/// It reads each part of the text from the nearest whole character before
/// it forward, once, and keeps only what the backward scan needs: so a long
/// run whose characters only a scan from its start can tell apart, such as
/// overlapping flags, costs one pass, not one pass for each character.
pub fn previousRunStart(text: []const u8, cursor: usize, lower_bound: usize, run: Run) usize {
    var end = @min(cursor, text.len);
    const lower = @min(lower_bound, end);
    var inside_run = false;
    while (end > lower) {
        const part_start = @max(characterScanStart(text, end), lower);
        const part = scanRunPart(text, part_start, end, run);
        if (inside_run) {
            if (part.last_out_end) |stop| return stop;
        } else if (part.last_in_end != null) {
            if (part.last_out_end_before_last_in) |stop| return stop;
            inside_run = true;
        }
        end = part_start;
    }
    return lower;
}

const RunPart = struct {
    last_in_end: ?usize = null,
    last_out_end: ?usize = null,
    last_out_end_before_last_in: ?usize = null,
};

fn scanRunPart(text: []const u8, start: usize, end: usize, run: Run) RunPart {
    var part: RunPart = .{};
    var character_start = start;
    while (character_start < end) {
        const character_end = @min(nextCharacterEnd(text, character_start), end);
        if (isInRun(text, character_start, run)) {
            part.last_in_end = character_end;
            part.last_out_end_before_last_in = part.last_out_end;
        } else {
            part.last_out_end = character_end;
        }
        character_start = character_end;
    }
    return part;
}

fn isInRun(text: []const u8, start: usize, run: Run) bool {
    return switch (run) {
        .word => isWordCharacterAt(text, start),
        .non_whitespace => !isWhitespaceCharacter(text, start),
    };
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
/// between two of them, as in `don't`, stays inside the word. `start` is the
/// start of a whole terminal character, and only its base codepoint counts.
pub fn isWordCharacterAt(text: []const u8, start: usize) bool {
    const codepoint = display_width.decodeNextRune(text, start).codepoint;
    if (codepoint == '\'' or codepoint == right_single_quote) {
        return isBetweenWordCharacters(text, start);
    }
    return isWordCharacter(codepoint);
}

const right_single_quote: u21 = 0x2019;
const zero_width_space: u21 = 0x200B;
const line_separator: u21 = 0x2028;
const paragraph_separator: u21 = 0x2029;
const byte_order_mark: u21 = 0xFEFF;

/// Punctuation, symbols, spaces, and controls end a word, by their Unicode
/// general category. Every other codepoint is a letter, mark, or digit.
pub fn isWordCharacter(codepoint: u21) bool {
    if (codepoint < 0x80) {
        return codepoint == '_' or std.ascii.isAlphanumeric(@intCast(codepoint));
    }
    if (codepoint < 0xA0) return false;
    switch (codepoint) {
        zero_width_space, line_separator, paragraph_separator, byte_order_mark => return false,
        else => {},
    }
    return !unicode_classes.isPunctuationOrSymbol(codepoint) and
        !unicode_classes.isWhitespace(codepoint);
}

fn isBetweenWordCharacters(text: []const u8, start: usize) bool {
    if (start == 0) return false;
    const next = nextCharacterEnd(text, start);
    if (next >= text.len) return false;
    const previous = previousCharacterStart(text, start);
    return isWordCharacter(display_width.decodeNextRune(text, previous).codepoint) and
        isWordCharacter(display_width.decodeNextRune(text, next).codepoint);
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
    return previousRunStart(text, cursor, lower_bound, .non_whitespace);
}

/// A C0 or C1 control, DEL, a zero width space, or a byte order mark is a
/// character of its own: nothing joins it, and it joins nothing before it.
fn isStandaloneCharacter(text: []const u8, start: usize) bool {
    const codepoint = display_width.decodeNextRune(text, start).codepoint;
    return codepoint < 0x20 or (codepoint >= 0x7F and codepoint < 0xA0) or
        codepoint == zero_width_space or codepoint == byte_order_mark;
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

test "an apostrophe after an emoji or a marked symbol opens a quote" {
    const cases = [_][]const u8{ "❤️'hi'", "⚠️'warn'", "✔️'ok'", "#️⃣'a", "!\u{301}'a", "a ✅'ok'" };
    for (cases) |text| {
        const quote = std.mem.findScalar(u8, text, '\'').?;
        try std.testing.expect(!isWordCharacterAt(text, quote));
        try std.testing.expectEqual(quote + 1, previousWordStart(text, quote + 3));
    }
    try std.testing.expect(isWordCharacterAt("e\u{301}'s", "e\u{301}".len));
    try std.testing.expect(!isWordCharacterAt("a'\u{301}", 1));
}

test "word characters follow the Unicode general categories" {
    const words = [_][]const u8{ "µ", "ª", "²", "½", "\u{2460}", "ー", "々", "\u{e000}" };
    for (words) |text| try std.testing.expect(isWordCharacterAt(text, 0));

    const edges = [_][]const u8{ "™", "・", "℃", "\u{85}", "\u{2028}", "\u{2029}", "\u{fffd}", "🫠" };
    for (edges) |text| try std.testing.expect(!isWordCharacterAt(text, 0));

    try std.testing.expectEqual(@as(usize, "foo".len), nextWordEnd("foo™bar", 0));
    try std.testing.expectEqual(@as(usize, "foo".len), nextWordEnd("foo・bar", 0));
}

test "a zero width space or a byte order mark ends a word" {
    for ([_][]const u8{ "\u{200b}'hi'", "\u{feff}'hi'" }) |text| {
        try std.testing.expect(!isWordCharacterAt(text, 0));
        const line = try std.mem.concat(std.testing.allocator, u8, &.{ "x\n", text });
        defer std.testing.allocator.free(line);
        const quote = std.mem.findScalar(u8, line, '\'').?;
        try std.testing.expectEqual(quote + 1, previousWordStart(line, quote + 3));
    }
}

test "the character scan starts at the nearest whole character before the cursor" {
    const wide = text_utils.repeat("é", 400);
    try std.testing.expectEqual(@as(usize, wide.len + 2), characterScanStart(wide ++ "a'b", wide.len + 3));
    try std.testing.expectEqual(@as(usize, 2), characterScanStart("abc\u{301}\u{302}", "abc\u{301}\u{302}".len));
    try std.testing.expectEqual(@as(usize, wide.len - "é".len), characterScanStart(wide, wide.len));
    try std.testing.expectEqual(@as(usize, "日本".len), characterScanStart("日本語", "日本語".len));
    try std.testing.expectEqual(@as(usize, "’’".len), characterScanStart("’’’", "’’’".len));
    try std.testing.expectEqual(@as(usize, "👨\u{200d}".len), characterScanStart("👨\u{200d}👩", "👨\u{200d}👩".len));
    try std.testing.expectEqual(@as(usize, 0), characterScanStart("👨\u{200d}👩\u{200d}👧", "👨\u{200d}👩\u{200d}👧".len));
    try std.testing.expectEqual(@as(usize, 0), previousCharacterStart("👨\u{200d}👩\u{200d}👧", "👨\u{200d}👩\u{200d}👧".len));
    try std.testing.expectEqual(@as(usize, 0), characterScanStart("👍🏽", "👍🏽".len));
    try std.testing.expectEqual(@as(usize, "é".len), characterScanStart("éé\u{301}\u{302}", "éé\u{301}\u{302}".len));
    try std.testing.expectEqual(@as(usize, 0), characterScanStart("", 0));
}

fn previousCharacterStartFromTextStart(text: []const u8, end: usize) usize {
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

test "the character scan starts at a standalone character" {
    for ([_][]const u8{ "\u{85}", "\u{9f}", "\u{200b}", "\u{feff}" }) |mark| {
        const run = try std.mem.concat(std.testing.allocator, u8, &.{ "foo", mark, mark, mark });
        defer std.testing.allocator.free(run);
        try std.testing.expectEqual(run.len - mark.len, characterScanStart(run, run.len));
        try std.testing.expectEqual(run.len - mark.len, previousCharacterStart(run, run.len));
    }
}

test "the character scan starts at the character before the cursor in runs that do not join" {
    const runs = [_][]const u8{
        "か\u{309b}\u{309b}\u{309b}\u{309b}",
        "가\u{3131}\u{3131}\u{3131}\u{3131}",
        "🇺🇸🇺🇸🇺🇸🇺🇸",
        "日\u{200d}日\u{200d}日\u{200d}日",
    };
    for (runs) |run| {
        const previous = previousCharacterStartFromTextStart(run, run.len);
        try std.testing.expect(previous > 0);
        try std.testing.expectEqual(previous, characterScanStart(run, run.len));
    }
    // Combining kana voicing marks and Hangul Jamo V/T join their base into
    // one character, matching their zero display width.
    for ([_][]const u8{
        "か\u{3099}",
        "は\u{309a}",
        "\u{1100}\u{1161}",
        "\u{1100}\u{1161}\u{11a8}",
        "\u{1100}\u{d7b0}\u{d7cb}",
        "\u{a960}\u{d7b0}\u{d7cb}",
        "\u{ac00}\u{d7cb}",
        "か\u{3099}\u{3099}",
    }) |joined| {
        try std.testing.expectEqual(@as(usize, 0), previousCharacterStart(joined, joined.len));
        try std.testing.expectEqual(joined.len, nextCharacterEnd(joined, 0));
    }
    // Standalone skin-tone modifier after ASCII is its own 2-cell character.
    try std.testing.expectEqual(@as(usize, 1), nextCharacterEnd("a\u{1f3fb}", 0));
    try std.testing.expectEqual(@as(usize, 1), previousCharacterStart("a\u{1f3fb}", "a\u{1f3fb}".len));
}

test "a character scan from the nearest whole character finds what a scan from the text start finds" {
    const cases = [_][]const u8{
        "",                          "ascii only",               "e\u{301}\u{302}'s",
        "❤️'hi'",
        "#️⃣'a 1️⃣2",
        "A🇺🇸B🇺🇸",
        "👨‍👩‍👧‍👦'x👍🏽",
        "🏴󠁧󠁢󠁥󠁮󠁧󠁿'hi",
        "a\x1b[31mb\x07c\n\u{301}d", "\x80\xbf'\xe2\x80x\xff'y",
        "日本語'の文\u{200b}'x\u{feff}",
        "\u{301}\u{302}x",
    };
    for (cases) |text| {
        for (0..text.len + 2) |end| {
            try std.testing.expectEqual(previousCharacterStartFromTextStart(text, end), previousCharacterStart(text, end));
        }
    }
}

test "a character scan from the nearest whole character agrees with a full scan on mixed text" {
    const pieces = [_][]const u8{
        "a",         "'",         " ",        "\n",       "\x1b",
        "é",
        "e",         "\u{301}",   "\u{302}",  "\u{200d}", "\u{200b}",
        "\u{feff}",  "\u{fe0f}",  "\u{20e3}", "#",        "1",
        "🇺",
        "🇸",
        "👍",
        "🏽",
        "👨",
        "👩",
        "❤",
        "🏴",
        "\u{e0067}", "\u{e007f}",
        "日",
        "’",
        "ア",
        "\u{3099}",
        "ᄀ",
        "\u{1161}",  "\u{d7b0}",  "\u{d7cb}", "\u{0600}", "\u{06dd}",
        "\u{180e}",  "\u{05b0}",  "\u{0e31}",
        "か",
        "가",
        "\u{309a}",
        "👨\u{200d}👩\u{200d}👧\u{200d}👦",
        "🏳\u{fe0f}\u{200d}🌈",
        "\u{85}",    "\u{9f}",    "\x80",     "\xe2\x80", "\xf0\x9f",
        "\xff",
    };
    var prng = std.Random.DefaultPrng.init(0x5216);
    const random = prng.random();
    var buffer: [96]u8 = undefined;
    for (0..4000) |_| {
        var len: usize = 0;
        const count = random.intRangeAtMost(usize, 1, 14);
        for (0..count) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (len + piece.len > buffer.len) break;
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        const text = buffer[0..len];
        for (0..text.len + 1) |end| {
            try std.testing.expectEqual(previousCharacterStartFromTextStart(text, end), previousCharacterStart(text, end));
        }
    }
}

test "a C1 control inside a word ends it" {
    for ([_][]const u8{ "\u{80}", "\u{85}", "\u{9f}" }) |control| {
        const split = try std.mem.concat(std.testing.allocator, u8, &.{ "foo", control, "bar" });
        defer std.testing.allocator.free(split);
        try std.testing.expectEqual(@as(usize, "foo".len), nextCharacterEnd(split, "fo".len));
        try std.testing.expectEqual(@as(usize, "foo".len + control.len), previousWordStart(split, split.len));
        try std.testing.expectEqual(@as(usize, "foo".len), nextWordEnd(split, 0));
    }
}

test "a zero width space or a byte order mark inside a word ends it" {
    for ([_][]const u8{ "\u{200b}", "\u{feff}" }) |mark| {
        const split = try std.mem.concat(std.testing.allocator, u8, &.{ "foo", mark, "bar" });
        defer std.testing.allocator.free(split);
        try std.testing.expectEqual(@as(usize, "foo".len), nextCharacterEnd(split, "fo".len));
        try std.testing.expectEqual(@as(usize, "foo".len + mark.len), previousWordStart(split, split.len));
        try std.testing.expectEqual(@as(usize, "foo".len), nextWordEnd(split, 0));

        const quoted = try std.mem.concat(std.testing.allocator, u8, &.{ "a", mark, "'hi" });
        defer std.testing.allocator.free(quoted);
        try std.testing.expectEqual(quoted.len - "hi".len, previousWordStart(quoted, quoted.len));
    }
}

fn previousWordStartStepByStep(text: []const u8, cursor: usize) usize {
    var pos = @min(cursor, text.len);
    while (pos > 0) {
        const previous = previousCharacterStartFromTextStart(text, pos);
        if (isWordCharacterAt(text, previous)) break;
        pos = previous;
    }
    while (pos > 0) {
        const previous = previousCharacterStartFromTextStart(text, pos);
        if (!isWordCharacterAt(text, previous)) break;
        pos = previous;
    }
    return pos;
}

fn previousTokenStartStepByStep(text: []const u8, cursor: usize, lower_bound: usize) usize {
    var pos = @min(cursor, text.len);
    const lower = @min(lower_bound, pos);
    while (pos > lower) {
        const previous = previousCharacterStartFromTextStart(text, pos);
        if (!isWhitespaceCharacter(text, previous)) break;
        pos = previous;
    }
    while (pos > lower) {
        const previous = previousCharacterStartFromTextStart(text, pos);
        if (isWhitespaceCharacter(text, previous)) break;
        pos = previous;
    }
    return pos;
}

test "backward word and token scans stop where a step by step scan stops" {
    const pieces = [_][]const u8{
        "a",        "'",        " ",        "\n",       "\t",
        "é",
        "\u{301}",  "\u{200d}", "\u{200b}", "\u{85}",   "\u{fe0f}",
        "#",
        "🇪",
        "🇸",
        "🇺",
        "👨",
        "❤",
        "\u{2695}",
        "日",
        "’",
        "\u{3099}", "\u{1161}", "\xff",     "\xe2\x80",
    };
    var prng = std.Random.DefaultPrng.init(0x5301);
    const random = prng.random();
    var buffer: [96]u8 = undefined;
    for (0..3000) |_| {
        var len: usize = 0;
        for (0..random.intRangeAtMost(usize, 1, 16)) |_| {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (len + piece.len > buffer.len) break;
            @memcpy(buffer[len..][0..piece.len], piece);
            len += piece.len;
        }
        const text = buffer[0..len];
        const line_start = logicalLineStart(text, text.len);
        for (0..text.len + 1) |cursor| {
            try std.testing.expectEqual(previousWordStartStepByStep(text, cursor), previousWordStart(text, cursor));
            const lower = @min(line_start, cursor);
            try std.testing.expectEqual(previousTokenStartStepByStep(text, cursor, lower), previousWhitespaceDelimitedTokenStart(text, cursor, lower));
        }
    }
}

test "backward word and token scans read a run of overlapping flags about once" {
    const run = "a " ++ text_utils.repeat("🇪", 4000);
    const run_characters = 4000 / 2 + 2;
    const steps_before = characterStepsForTest();
    try std.testing.expectEqual(@as(usize, 0), previousWordStart(run, run.len));
    try std.testing.expectEqual(@as(usize, 2), previousWhitespaceDelimitedTokenStart(run, run.len, 0));
    try std.testing.expect(characterStepsForTest() - steps_before < 20 * run_characters);

    const chain = "a " ++ text_utils.repeat("👨\u{200d}\u{2764}\u{fe0f}\u{200d}", 500) ++ "👨";
    const chain_steps_before = characterStepsForTest();
    try std.testing.expectEqual(@as(usize, 0), previousWordStart(chain, chain.len));
    try std.testing.expect(characterStepsForTest() - chain_steps_before < 20 * 2000);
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
