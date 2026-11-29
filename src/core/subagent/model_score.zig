const std = @import("std");

test "model_score fuzzyModelScore returns high score for exact substring" {
    const score = fuzzyModelScore("anthropic/claude-sonnet-4-20250514", "claude-sonnet");
    try std.testing.expect(score >= 100);
}

test "model_score fuzzyModelScore returns higher score for prefix match" {
    const prefix = fuzzyModelScore("openai/gpt-4o", "openai/gpt-4o");
    const substr = fuzzyModelScore("openai/gpt-4o-mini", "gpt-4o");
    try std.testing.expect(prefix > substr);
}

test "model_score fuzzyModelScore returns positive for multi-token match" {
    const score = fuzzyModelScore("anthropic/claude-sonnet-4-20250514", "claude sonnet");
    try std.testing.expect(score >= 80);
}

test "model_score fuzzyModelScore returns positive for subsequence match" {
    const score = fuzzyModelScore("anthropic/claude-sonnet-4-20250514", "anth son");
    try std.testing.expect(score > 0);
}

test "model_score fuzzyModelScore returns zero for no match" {
    const score = fuzzyModelScore("openai/gpt-4o", "zzzzz");
    try std.testing.expectEqual(@as(i32, 0), score);
}

test "model_score fuzzyModelScore returns zero for empty query" {
    try std.testing.expectEqual(@as(i32, 0), fuzzyModelScore("openai/gpt-4o", ""));
}

test "model_score splitQueryTokens splits on separators" {
    var buf: [16][]const u8 = undefined;
    const count = splitQueryTokens("claude-sonnet/fast", &buf);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("claude", buf[0]);
    try std.testing.expectEqualStrings("sonnet", buf[1]);
    try std.testing.expectEqualStrings("fast", buf[2]);
}

test "model_score isSplitter recognizes separator characters" {
    try std.testing.expect(isSplitter(' '));
    try std.testing.expect(isSplitter('-'));
    try std.testing.expect(isSplitter('/'));
    try std.testing.expect(isSplitter('_'));
    try std.testing.expect(!isSplitter('a'));
    try std.testing.expect(!isSplitter('0'));
}
