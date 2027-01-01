//! ASCII case-insensitive search. It imports only `std`, so modules that
//! must stay free of fx's I/O, such as the fuzzy matcher, can share it with
//! `text_utils.zig`.

const std = @import("std");

/// Whether `haystack` contains `needle`, ignoring ASCII case. Linear on
/// purpose: `std.ascii.findIgnoreCase` fills a 2 KiB skip table on every
/// call, which costs more than the short fields menus search take to scan.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    const first = std.ascii.toLower(needle[0]);
    const rest = needle[1..];
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.toLower(haystack[start]) != first) continue;
        if (std.ascii.eqlIgnoreCase(haystack[start + 1 ..][0..rest.len], rest)) return true;
    }
    return false;
}

/// Whether `word` is in `text`, any case, with no letter or digit right
/// before or after it: `pro` in `gpt-5.5-pro`, not in `prover`. Linear, as
/// `containsIgnoreCase` is: the catalog sort calls it for every comparison.
pub fn hasWordIgnoreCase(text: []const u8, word: []const u8) bool {
    std.debug.assert(word.len > 0);
    if (word.len > text.len) return false;
    const first = std.ascii.toLower(word[0]);
    const rest = word[1..];
    for (0..text.len - word.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const end = at + word.len;
        const starts_word = at == 0 or !std.ascii.isAlphanumeric(text[at - 1]);
        const ends_word = end == text.len or !std.ascii.isAlphanumeric(text[end]);
        if (starts_word and ends_word) return true;
    }
    return false;
}

test "hasWordIgnoreCase finds a word anywhere, in any case, and only as a word" {
    for ([_][]const u8{ "mini", "openai/GPT-5.4-MINI", "acme/minimal-test-mini", "openai/o4-mini" }) |text| {
        try std.testing.expect(hasWordIgnoreCase(text, "mini"));
    }
    for ([_][]const u8{ "", "minimax/minimax-m3", "acme/test-5mini", "google/gemma-4-31b-it" }) |text| {
        try std.testing.expect(!hasWordIgnoreCase(text, "mini"));
    }
}

/// Whether `text` holds `family`, ignoring case, followed by a version whose
/// major number is `min_major` or more, such as `openai/gpt-6.1-sol` for
/// `gpt-` at 5. A model check written this way keeps matching each new major
/// release. `family` must not be empty.
pub fn hasMajorVersionAtLeast(text: []const u8, family: []const u8, min_major: u32) bool {
    std.debug.assert(family.len > 0);
    if (family.len > text.len) return false;
    // Linear, as `containsIgnoreCase` is: the catalog sort calls it for
    // every comparison.
    const first = std.ascii.toLower(family[0]);
    const rest = family[1..];
    for (0..text.len - family.len + 1) |at| {
        if (std.ascii.toLower(text[at]) != first) continue;
        if (!std.ascii.eqlIgnoreCase(text[at + 1 ..][0..rest.len], rest)) continue;
        const start = at + family.len;
        var end = start;
        while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
        const major = std.fmt.parseUnsigned(u32, text[start..end], 10) catch continue;
        if (major >= min_major) return true;
    }
    return false;
}

test "hasMajorVersionAtLeast reads the major version after the family" {
    // GPT-4000000000 is a test name, not a model: a major with more than one
    // digit, whose first digit alone is below the minimum.
    for ([_][]const u8{ "openai/gpt-5", "openai/gpt-5.4-mini", "openai/gpt-6.1-sol", "openai/GPT-4000000000" }) |text| {
        try std.testing.expect(hasMajorVersionAtLeast(text, "gpt-", 5));
    }
    for ([_][]const u8{ "openai/gpt-4.1", "openai/gpt-4o", "openai/gpt-oss-120b", "openai/gpt-", "openai/o3" }) |text| {
        try std.testing.expect(!hasMajorVersionAtLeast(text, "gpt-", 5));
    }
    try std.testing.expect(hasMajorVersionAtLeast("xai/grok-4.20-reasoning", "grok-", 4));
    try std.testing.expect(!hasMajorVersionAtLeast("xai/grok-code-fast-1", "grok-", 4));
}

test "hasMajorVersionAtLeast handles short text and reads past a match that does not qualify" {
    // Text no longer than the family.
    for ([_][]const u8{ "", "gpt", "gpt-" }) |text| {
        try std.testing.expect(!hasMajorVersionAtLeast(text, "gpt-", 5));
    }
    // A major too large for u32 is not a version.
    try std.testing.expect(!hasMajorVersionAtLeast("openai/gpt-4294967296", "gpt-", 5));
    // Test names, not models: a first match that is not a number, is below the
    // minimum, or is too large for u32, then a second match that qualifies.
    for ([_][]const u8{ "openai/gpt-oss-gpt-5", "openai/gpt-4-gpt-5", "openai/gpt-4294967296-gpt-5" }) |text| {
        try std.testing.expect(hasMajorVersionAtLeast(text, "gpt-", 5));
    }
}

test "containsIgnoreCase finds a needle anywhere, ignoring ASCII case" {
    try std.testing.expect(containsIgnoreCase("Session/Model-Picker", "model"));
    try std.testing.expect(containsIgnoreCase("fx-commit", "FX-C"));
    try std.testing.expect(containsIgnoreCase("abc", "abc"));
    try std.testing.expect(containsIgnoreCase("abc", ""));
    try std.testing.expect(containsIgnoreCase("", ""));
    try std.testing.expect(!containsIgnoreCase("ab", "abc"));
    try std.testing.expect(!containsIgnoreCase("aab", "abb"));
    try std.testing.expect(!containsIgnoreCase("", "a"));
}
