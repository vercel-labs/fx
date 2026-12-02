//! The fuzz test of `src/protocol/libfx/command_output_text.zig`. It stays
//! here because its corpus comes from the `fuzz_seed` and `fuzz_corpus` build
//! modules, and `src/protocol/libfx/` imports only `src/libfx/lib.zig` and
//! `src/protocol/` (`scripts/check-protocol-boundary.sh`).
const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const CommandOutputText = @import("../protocol/libfx/command_output_text.zig").CommandOutputText;

test "command output text is valid UTF-8 and matches the whole output however it is split" {
    try std.testing.fuzz({}, fuzzCommandOutputText, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "a\xd0\xafb",
            "\xf0\x9f\x98\x80\xe2\x82\xac",
            "\xe2\x82",
            "\xff\xd0",
            "\x80\x80\x80\xf0\x90\x80",
            "\xc0\xaf\xed\xa0\x80\xf4\x90\x80\x80",
        }) ++ @import("fuzz_corpus").acp_command_output_utf8.*),
    });
}

fn fuzzCommandOutputText(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [256]u8 = undefined;
    const raw = buffer[0..smith.slice(&buffer)];
    var output: CommandOutputText = .{};
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    var rest = raw;
    while (rest.len > 0) {
        const len = 1 + smith.index(rest.len);
        const text = try output.append(alloc, rest[0..len]);
        defer alloc.free(text);
        try std.testing.expect(std.unicode.utf8ValidateSlice(text));
        try joined.appendSlice(alloc, text);
        rest = rest[len..];
    }
    const tail = try output.finish(alloc);
    defer alloc.free(tail);
    try std.testing.expect(std.unicode.utf8ValidateSlice(tail));
    try joined.appendSlice(alloc, tail);
    const whole = try text_utils.dupeValidUtf8(alloc, raw);
    defer alloc.free(whole);
    try std.testing.expectEqualStrings(whole, joined.items);
}
