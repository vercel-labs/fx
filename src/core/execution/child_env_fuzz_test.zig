const std = @import("std");
const child_env = @import("../child_env/child_env.zig");
const fuzz_corpus = @import("fuzz_corpus");
const fuzz_seed = @import("fuzz_seed");

const buffer_bytes: usize = 512;

fn fuzzMergeAutoGitConfigParameters(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [buffer_bytes]u8 = undefined;
    const bytes = buffer[0..smith.slice(&buffer)];
    if (try child_env.mergeAutoGitConfigParameters(std.testing.allocator, bytes)) |out| {
        defer std.testing.allocator.free(out);
        const suffix = child_env.auto_git_config_parameters;
        try std.testing.expect(out.len > suffix.len);
        try std.testing.expect(out.len <= bytes.len + 1 + suffix.len);
        try std.testing.expectEqual(@as(u8, '\''), out[0]);
        try std.testing.expect(std.mem.endsWith(u8, out, suffix));
        try std.testing.expect(std.mem.findScalar(u8, out, 0) == null);
    }
}

test "mergeAutoGitConfigParameters stays bounded and produces valid git config syntax" {
    try std.testing.fuzz({}, fuzzMergeAutoGitConfigParameters, .{
        .corpus = &(fuzz_seed.slices(.{
            "",
            "   \t\r\n\x0b\x0c",
            "'user.name=Alice'",
            "'user.name=O'\\''Brien'",
            "'user.name=Hi'\\!'there'",
            "'a.b=1'\t'c.d=2'\n",
            "'a.b=1'\x0b'c.d=2'",
            "'a.b=1'\x0c'c.d=2'",
            "'user.name=unclosed",
            "''",
            "'a''b'",
            "'a\x00b'",
        }) ++ fuzz_corpus.merge_auto_git_config_parameters.*),
    });
}

test "every saved input of the merge_auto_git_config_parameters fuzz target starts with the length of the bytes it holds, within its buffer" {
    try fuzz_seed.expectSavedSlicesWithin(fuzz_corpus.merge_auto_git_config_parameters, buffer_bytes);
}
