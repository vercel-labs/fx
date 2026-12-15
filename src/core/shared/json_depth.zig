//! A nesting limit for JSON that a provider sends, and for an MCP config file
//! that `fx mcp add` and `remove` rewrite, checked on the raw text before fx
//! stringifies or walks the parsed value. std.json parses any depth, but
//! std.json.Stringify stops past 256 levels in safe builds, and a recursive
//! walk can run out of stack, so
//! text deeper than this must never reach either one.
const std = @import("std");
const text_utils = @import("text_utils.zig");

/// Deep enough for any real tool input or provider metadata, and far enough
/// under Stringify's 256 levels that fx can wrap a value when it saves it.
pub const max_depth = 64;

/// The most arrays and objects one value may nest and still be stringified:
/// std.json.Stringify aborts past this depth in safe builds.
pub const stringify_max_depth = 256;

/// Whether `text` nests objects and arrays deeper than `max_depth`. Brackets
/// inside strings do not count, and a stray closer never drops below zero.
pub fn exceeds(text: []const u8) bool {
    return exceedsDepth(text, max_depth);
}

/// The same for any limit: whether `text` nests deeper than `max` levels.
pub fn exceedsDepth(text: []const u8, max: usize) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '"' => i = stringEnd(text, i + 1),
            '{', '[' => {
                if (depth == max) return true;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

/// The index of the quote that ends a string whose text starts at `start`, or
/// `text.len` when the string never ends. A quote ends the string unless an odd
/// number of backslashes come right before it. Saved tool arguments are mostly
/// long strings, so this search for the next quote, not a loop over each byte,
/// keeps the check cheap when fx loads a session.
fn stringEnd(text: []const u8, start: usize) usize {
    var from = start;
    while (std.mem.findScalarPos(u8, text, from, '"')) |quote| {
        var backslashes: usize = 0;
        while (quote - backslashes > start and text[quote - backslashes - 1] == '\\') backslashes += 1;
        if (backslashes % 2 == 0) return quote;
        from = quote + 1;
    }
    return text.len;
}

test "json depth allows the limit and rejects one level past it" {
    const at_limit = text_utils.repeat("[", max_depth) ++ text_utils.repeat("]", max_depth);
    const past_limit = text_utils.repeat("[", max_depth + 1) ++ text_utils.repeat("]", max_depth + 1);
    try std.testing.expect(!exceeds(at_limit));
    try std.testing.expect(exceeds(past_limit));
    try std.testing.expect(exceeds("{\"a\":" ++ text_utils.repeat("{\"a\":", max_depth) ++ "0" ++ text_utils.repeat("}", max_depth + 1)));
}

test "json depth ignores brackets in strings and stray closers" {
    const quoted = "{\"text\":\"" ++ text_utils.repeat("[{", 200) ++ "\\\"\"}";
    try std.testing.expect(!exceeds(quoted));
    try std.testing.expect(!exceeds(text_utils.repeat("]}", 200) ++ "[]"));
    // Sequential objects never nest, however many there are.
    try std.testing.expect(!exceeds(text_utils.repeat("{}", 10_000)));
}

test "json depth takes any limit, and the default is max_depth" {
    const nested_128 = text_utils.repeat("[", 128) ++ text_utils.repeat("]", 128);
    const nested_129 = text_utils.repeat("[", 129) ++ text_utils.repeat("]", 129);
    try std.testing.expect(!exceedsDepth(nested_128, 128));
    try std.testing.expect(exceedsDepth(nested_129, 128));
    try std.testing.expect(exceedsDepth(nested_128, 127));
    try std.testing.expect(!exceedsDepth("[]", 1));
    try std.testing.expect(exceedsDepth("[[]]", 1));
    // Zero levels allowed: any container is too deep, a scalar and a string with brackets are not.
    try std.testing.expect(exceedsDepth("{}", 0));
    try std.testing.expect(!exceedsDepth("\"[{\"", 0));
    for ([_][]const u8{ nested_128, nested_129, "[[[]]]", "{\"a\":[1]}" }) |text| {
        try std.testing.expectEqual(exceedsDepth(text, max_depth), exceeds(text));
    }
}

/// The check before strings were searched for their end: one step for each byte.
fn exceedsDepthByteByByte(text: []const u8, max: usize) bool {
    var depth: usize = 0;
    var quoted = false;
    var escaped = false;
    for (text) |byte| {
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') quoted = false;
        } else switch (byte) {
            '"' => quoted = true,
            '{', '[' => {
                if (depth == max) return true;
                depth += 1;
            },
            '}', ']' => if (depth > 0) {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

test "json depth gives the same answer as a check of each byte" {
    const cases = [_][]const u8{
        "",                      "\"",                      "\"\\",         "\"\\\"",
        "\"\\\\\"[[",            "\"\\\"[[\"[[",            "[\"]\\\\\"[[", "[\"\\\\\\\"]\"[[",
        "\"abc\\\\\\\\\"[[[",    "{\"a\":\"\\\"{\\\"\"}[[", "[[\"\"]]",     "\"\\\\\\\\",
        "[\"x\\\"\",[[\"y\"]]]", "\\\"[[",                  "]]\"[\"[[[",   "\"unterminated [[[[",
    };
    for (cases) |text| {
        for (0..4) |max| {
            try std.testing.expectEqual(exceedsDepthByteByByte(text, max), exceedsDepth(text, max));
        }
    }

    // Random text from the bytes that matter, with a fixed seed so a failure repeats.
    var prng = std.Random.DefaultPrng.init(0x3098);
    const random = prng.random();
    const alphabet = "[]{}\"\\ax";
    var buffer: [64]u8 = undefined;
    for (0..20_000) |_| {
        const len = random.uintLessThan(usize, buffer.len + 1);
        for (buffer[0..len]) |*byte| byte.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        const text = buffer[0..len];
        for (0..5) |max| {
            try std.testing.expectEqual(exceedsDepthByteByByte(text, max), exceedsDepth(text, max));
        }
    }
}
