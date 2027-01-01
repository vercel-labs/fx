//! Fuzz target `regex_compile` (`tests/fuzz/targets.json`). Lives beside
//! `regex.zig` so `regex.zig` itself imports only `std`.

const std = @import("std");
const regex = @import("regex.zig");
const testing = std.testing;

/// The most bytes of a pattern that `fuzzCompile` reads. A saved input past it
/// reads as empty. Larger than `regex.max_pattern_bytes` so fuzzing exercises
/// `error.PatternTooLong`.
const regex_compile_buffer_bytes: usize = 1536;

test "a regex compiles or is refused, and a compiled regex answers any text for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const tails: []const []const fuzz_seed.Read = &.{
        &.{},
        &.{.{ .bytes = "ready on port 8080" }},
        &.{.{ .bytes = "café 日本語 \xff" }},
    };
    const seeds = fuzz_seed.slicesThen(.{ "", "a|b", "^(?:[a-z]+|\\d+)$", "café?", "(a*)*b" }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzCompile, &seeds);
    try testing.fuzz({}, fuzzCompile, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").regex_compile.*),
    });
}

test "every saved input of the regex_compile fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").regex_compile, regex_compile_buffer_bytes);
}

fn fuzzCompile(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var pattern_buffer: [regex_compile_buffer_bytes]u8 = undefined;
    var text_buffer: [256]u8 = undefined;
    const pattern = pattern_buffer[0..@intCast(smith.slice(&pattern_buffer))];
    const text = text_buffer[0..@intCast(smith.slice(&text_buffer))];

    const diag = regex.diagnose(pattern);

    var compiled = regex.compile(alloc, pattern) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidPattern => {
            try testing.expect(pattern.len <= regex.max_pattern_bytes);
            try testing.expect(diag != null);
            const problem = diag.?;
            try testing.expect(problem.offset <= pattern.len);
            try testing.expect(problem.offset + problem.len <= pattern.len);
            return;
        },
        error.PatternTooLong => return,
    };
    defer compiled.deinit(alloc);

    try testing.expect(pattern.len <= regex.max_pattern_bytes);
    try testing.expect(diag == null);

    const first = compiled.matches(text);
    const second = compiled.matches(text);
    try testing.expectEqual(first, second);
    var stream: regex.Stream = .{ .re = compiled };
    stream.reset();
    for (text) |byte| stream.feedByte(byte);
    try testing.expectEqual(first, stream.finish());

    if (pattern.len == 0) {
        try testing.expect(first);
    } else if (isLiteralOnly(pattern)) {
        try testing.expectEqual(std.mem.find(u8, text, pattern) != null, first);
    } else if (pattern.len >= 2 and pattern[0] == '^' and pattern[pattern.len - 1] == '$' and isLiteralOnly(pattern[1 .. pattern.len - 1])) {
        try testing.expectEqual(std.mem.eql(u8, text, pattern[1 .. pattern.len - 1]), first);
    }
}

fn isLiteralOnly(pattern: []const u8) bool {
    for (pattern) |c| {
        switch (c) {
            '.', '^', '$', '(', ')', '[', ']', '\\', '*', '+', '?', '|', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}
