const std = @import("std");
const display_width = @import("display_width.zig");
const text_utils = @import("text_utils.zig");

pub const max_query_bytes: usize = 4 * 1024;
// Distinct tokens require at least one byte each and a separator between them.
pub const max_query_tokens: usize = (max_query_bytes + 1) / 2;

pub const PrepareError = error{
    QueryTooLong,
};

pub const PreparedQuery = struct {
    const TokenRange = struct {
        start: u16,
        end: u16,
    };

    raw: []const u8,
    tokens: [max_query_tokens]TokenRange,
    token_count: usize,

    pub fn tokenAt(self: *const PreparedQuery, index: usize) []const u8 {
        std.debug.assert(index < self.token_count);
        const token = self.tokens[index];
        return self.raw[token.start..token.end];
    }
};

inline fn failPreparedQuery(err: anytype) @TypeOf(err)!PreparedQuery {
    return @errorCast(failPreparedQueryDynamic(err));
}

noinline fn failPreparedQueryDynamic(err: anyerror) anyerror!PreparedQuery {
    return err;
}

test "prepared query failures preserve exact error types and identities" {
    const too_long = failPreparedQuery(error.QueryTooLong);
    try std.testing.expect(@TypeOf(too_long) == error{QueryTooLong}!PreparedQuery);
    try std.testing.expectError(error.QueryTooLong, too_long);
}

pub fn prepare(query: []const u8) PrepareError!PreparedQuery {
    if (query.len > max_query_bytes) return failPreparedQuery(error.QueryTooLong);

    var prepared = PreparedQuery{
        .raw = query,
        .tokens = undefined,
        .token_count = 0,
    };
    var start: ?usize = null;
    var index: usize = 0;
    while (index < query.len) {
        const char = charAt(query, index);
        if (char.word) {
            if (start == null) start = index;
        } else if (start) |token_start| {
            appendToken(&prepared, token_start, index);
            start = null;
        }
        index += char.len;
    }
    if (start) |token_start| {
        appendToken(&prepared, token_start, query.len);
    }
    return prepared;
}

/// How many words `text` holds, by the rule `prepare` splits a query by.
pub fn wordCount(text: []const u8) usize {
    var count: usize = 0;
    var in_word = false;
    var index: usize = 0;
    while (index < text.len) {
        const char = charAt(text, index);
        if (char.word and !in_word) count += 1;
        in_word = char.word;
        index += char.len;
    }
    return count;
}

/// How many times `word`, a word of a prepared query, appears whole in
/// `text`, ignoring ASCII case. Only an ASCII letter or digit on each side of
/// an edge joins the two, so `log` is not in `changelog`. Scripts such as
/// Japanese write words with no space between them, so a word that starts
/// or ends with another character also counts inside a longer run.
pub fn wordFrequency(text: []const u8, word: []const u8) usize {
    if (word.len == 0 or word.len > text.len) return 0;
    var count: usize = 0;
    var start: usize = 0;
    while (start <= text.len - word.len) : (start += 1) {
        const end = start + word.len;
        if (!std.ascii.eqlIgnoreCase(text[start..end], word)) continue;
        if (start > 0 and joins(text[start - 1], word[0])) continue;
        if (end < text.len and joins(word[word.len - 1], text[end])) continue;
        count += 1;
        start = end - 1;
    }
    return count;
}

fn joins(left: u8, right: u8) bool {
    return std.ascii.isAlphanumeric(left) and std.ascii.isAlphanumeric(right);
}

/// A character of searched text: its length in bytes, and whether it is
/// part of a word.
const Char = struct {
    len: usize,
    word: bool,
};

/// The character at `text[index]`. ASCII letters and digits are part of a
/// word, and other ASCII is not. Of the other characters, the spaces and
/// punctuation `isSeparator` names separate words, and every other one, a
/// letter, ideograph, or mark of any script, is part of a word, so a word
/// in any script stays whole. A byte that does not start valid UTF-8 is a
/// one-byte part of a word.
fn charAt(text: []const u8, index: usize) Char {
    const byte = text[index];
    if (byte < 0x80) return .{ .len = 1, .word = std.ascii.isAlphanumeric(byte) };
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return .{ .len = 1, .word = true };
    if (len > text.len - index) return .{ .len = 1, .word = true };
    const codepoint = display_width.decodeUtf8Sequence(text[index..][0..len]) catch return .{ .len = 1, .word = true };
    return .{ .len = len, .word = !isSeparator(codepoint) };
}

/// The spaces and punctuation beyond ASCII that separate words: Latin-1's,
/// General Punctuation's, and those of the CJK and full-width blocks, such
/// as the ideographic space, 、 and 。.
fn isSeparator(codepoint: u21) bool {
    return switch (codepoint) {
        // Latin-1: controls, the no-break space, punctuation and signs, × and ÷.
        0x80...0xBF, 0xD7, 0xF7 => true,
        // General Punctuation: spaces, dashes, quotes, the ellipsis.
        0x2000...0x206F => true,
        // CJK Symbols and Punctuation: the ideographic space, 、 。 「 」.
        0x3000...0x303F => true,
        // Vertical, CJK compatibility, and small forms.
        0xFE10...0xFE1F, 0xFE30...0xFE6F => true,
        // Full-width and half-width punctuation.
        0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65 => true,
        else => false,
    };
}

fn appendToken(
    prepared: *PreparedQuery,
    start: usize,
    end: usize,
) void {
    const token = prepared.raw[start..end];
    for (0..prepared.token_count) |index| {
        const existing = prepared.tokenAt(index);
        if (std.ascii.eqlIgnoreCase(existing, token)) return;
    }
    std.debug.assert(prepared.token_count < max_query_tokens);
    prepared.tokens[prepared.token_count] = .{
        .start = @intCast(start),
        .end = @intCast(end),
    };
    prepared.token_count += 1;
}

pub fn containsCompleteIdentity(raw: []const u8, identities: []const []const u8) bool {
    for (raw, 0..) |_, start| {
        for (identities) |identity| {
            if (identity.len == 0 or identity.len > raw.len - start) continue;
            const end = start + identity.len;
            if (!std.ascii.eqlIgnoreCase(raw[start..end], identity)) continue;
            if (start > 0 and isIdentityByte(raw[start - 1])) continue;
            if (end < raw.len and isIdentityByte(raw[end])) continue;
            return true;
        }
    }
    return false;
}

fn isIdentityByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

test "prepared queries accept long requests within the byte bound" {
    const query = text_utils.repeat("workflow ", 100);
    const prepared = try prepare(query);
    try std.testing.expectEqualStrings(query, prepared.raw);
    try std.testing.expectEqual(@as(usize, 1), prepared.token_count);
}

test "prepared queries enforce bounds and deduplicate case-insensitively" {
    const prepared = try prepare("GitHub github GITHUB issue");
    try std.testing.expectEqual(@as(usize, 2), prepared.token_count);
    try std.testing.expectEqualStrings("GitHub", prepared.tokenAt(0));
    try std.testing.expectEqualStrings("issue", prepared.tokenAt(1));

    const maximum = try prepare(text_utils.repeat("a", max_query_bytes));
    try std.testing.expectEqualStrings(text_utils.repeat("a", max_query_bytes), maximum.tokenAt(0));
    try std.testing.expectError(error.QueryTooLong, prepare(text_utils.repeat("a", max_query_bytes + 1)));

    const max_tokens = text_utils.repeat("a ", max_query_tokens);
    _ = try prepare(max_tokens);
    try std.testing.expectError(error.QueryTooLong, prepare(max_tokens ++ "a"));
}

test "a word in any script stays whole, and spaces and punctuation of any script separate words" {
    const Case = struct { query: []const u8, words: []const []const u8 };
    const cases = [_]Case{
        .{ .query = "検索 注文 履歴", .words = &.{ "検索", "注文", "履歴" } },
        // The ideographic space, 、 and 。 separate Japanese words.
        .{ .query = "注文\u{3000}履歴、検索。", .words = &.{ "注文", "履歴", "検索" } },
        .{ .query = "réservation d'hôtel", .words = &.{ "réservation", "d", "hôtel" } },
        .{ .query = "заказ «счёт» — итог…", .words = &.{ "заказ", "счёт", "итог" } },
        .{ .query = "PDFを変換", .words = &.{"PDFを変換"} },
        // Bytes that are not UTF-8, or a sequence cut off at the end, stay
        // in a word.
        .{ .query = "\xff\xfe abc \xe6\x96", .words = &.{ "\xff\xfe", "abc", "\xe6\x96" } },
    };
    for (cases) |case| {
        const prepared = try prepare(case.query);
        try std.testing.expectEqual(case.words.len, prepared.token_count);
        for (case.words, 0..) |word, index| try std.testing.expectEqualStrings(word, prepared.tokenAt(index));
    }
}

test "search words on fuzzed bytes hold no separator and are found whole in the text they came from" {
    try std.testing.fuzz({}, fuzzSearchWords, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "GitHub github issue",
            "検索 注文 履歴",
            "注文\u{3000}履歴、検索。",
            "réservation d'hôtel",
            "\xff\xfe abc \xe6\x96",
        }) ++ @import("fuzz_corpus").search_words.*),
    });
}

test "every saved input of the search_words fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").search_words, search_words_buffer_bytes);
}

/// The most bytes of an input that `fuzzSearchWords` reads. Each word is
/// looked for in the whole text, so a longer input costs more than a round
/// can spend; "prepared queries enforce bounds and deduplicate
/// case-insensitively" covers a query past `max_query_bytes`.
const search_words_buffer_bytes = 512;

fn fuzzSearchWords(_: void, smith: *std.testing.Smith) !void {
    var input_buffer: [search_words_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&input_buffer));
    const text = input_buffer[0..len];
    const prepared = try prepare(text);
    try std.testing.expect(prepared.token_count <= wordCount(text));
    for (0..prepared.token_count) |index| {
        const word = prepared.tokenAt(index);
        try std.testing.expect(word.len > 0);
        var at: usize = 0;
        while (at < word.len) {
            const char = charAt(word, at);
            try std.testing.expect(char.word);
            at += char.len;
        }
        try std.testing.expect(wordFrequency(text, word) >= 1);
    }
}

test "a word counts whole between ASCII letters and digits, and inside a run of another script" {
    const Case = struct { text: []const u8, word: []const u8, count: usize };
    const cases = [_]Case{
        .{ .text = "Keep the changelog.", .word = "log", .count = 0 },
        .{ .text = "Keep the Changelog.", .word = "changelog", .count = 1 },
        .{ .text = "注文履歴を検索します。検索", .word = "検索", .count = 2 },
        .{ .text = "Faire une réservation d'hôtel.", .word = "réservation", .count = 1 },
        .{ .text = "PDFを変換", .word = "PDF", .count = 1 },
        .{ .text = "заказы", .word = "заказ", .count = 1 },
    };
    for (cases) |case| try std.testing.expectEqual(case.count, wordFrequency(case.text, case.word));
    try std.testing.expectEqual(@as(usize, 4), wordCount("注文履歴を検索、réservation d'hôtel"));
}

test "an identity counts only whole, with its punctuation" {
    const identities = [_][]const u8{"read/file"};
    try std.testing.expect(containsCompleteIdentity("please use read/file now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use read file now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use read/files now", &identities));
    try std.testing.expect(!containsCompleteIdentity("please use my_read/file now", &identities));
}
