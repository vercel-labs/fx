//! Fuzz target for the hooks file decoder. The decoder lives in the
//! `libfx_hooks` module, which fx's fuzz binary reaches through its front door.

const std = @import("std");
const hooks = @import("libfx_hooks");

const hook_file_parse_v2_buffer_bytes: usize = 8192;

test "a version 2 hook file parses into hooks, problems, old format, or a refusal for fuzzed bytes" {
    const seeds = @import("fuzz_seed").slices(.{
        "",
        "{}",
        "{\"hook\":{}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"Bash\",\"command\":\"true\"}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"guard\",\"tool\":\"shell\",\"command\":\"./guard.sh\",\"args\":[\"--check\"],\"timeout\":10,\"if_broken\":\"continue\"}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"shell\",\"hooks\":[{\"type\":\"command\",\"id\":\"keep\",\"command\":\"./keep.sh\",\"on_failure\":\"continue\"}]}],\"PreCompact\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"a\",\"id\":\"b\",\"command\":\"x\"}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"a\",\"command\":\"x\\u0000\"},{\"id\":\"a\",\"command\":\"x\"}]}}",
        "{\"hooks\":\"nope\"}",
        "{\"hooks\":{\"PreToolUse\":[{\"id\":\"a\",\"command\":\"x\",\"tool\":[\"Edit\",\"mcp_demo_*\"]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"(Edit|Write)$\",\"hooks\":[{\"type\":\"command\",\"id\":\"regex\",\"command\":\"/bin/true\"}]}]}}",
    });
    try std.testing.fuzz({}, fuzzHookFileParseV2, .{
        .corpus = &(seeds ++ @import("fuzz_corpus").hook_file_parse_v2.*),
    });
}

test "every saved input of the hook_file_parse_v2 fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_file_parse_v2, hook_file_parse_v2_buffer_bytes);
}

fn validId(id: []const u8) bool {
    if (id.len == 0) return false;
    for (id) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

fn expectSameHooks(actual: []const hooks.Hook, expected: []const hooks.Hook) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |got, want| {
        try std.testing.expectEqual(want.event, got.event);
        try std.testing.expectEqualStrings(want.id, got.id);
        try expectSameTool(want.tool, got.tool);
        try std.testing.expectEqualStrings(want.command, got.command);
        try std.testing.expectEqual(want.args.len, got.args.len);
        for (want.args, got.args) |expected_arg, actual_arg| {
            try std.testing.expectEqualStrings(expected_arg, actual_arg);
        }
        try std.testing.expectEqual(want.timeout, got.timeout);
        try std.testing.expectEqual(want.if_broken, got.if_broken);
    }
}

fn expectSameTool(expected: ?[]const []const u8, actual: ?[]const []const u8) !void {
    if (expected == null or actual == null) {
        try std.testing.expect(expected == null and actual == null);
        return;
    }
    try std.testing.expectEqual(expected.?.len, actual.?.len);
    for (expected.?, actual.?) |want, got| try std.testing.expectEqualStrings(want, got);
}

fn fuzzHookFileParseV2(_: void, smith: *std.testing.Smith) !void {
    var buffer: [hook_file_parse_v2_buffer_bytes]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = try hooks.parseFile(arena, bytes);
    switch (parsed) {
        .hooks => |loaded| {
            try std.testing.expect(loaded.hooks.len <= hooks.limits.max_hooks_per_file);
            for (loaded.hooks) |hook| {
                try std.testing.expect(validId(hook.id));
                try std.testing.expect(hook.command.len > 0);
                try std.testing.expect(hook.timeout >= hooks.limits.min_timeout_seconds and hook.timeout <= hooks.limits.max_timeout_seconds);
            }
            const text = try hooks.file.writeNewFile(arena, loaded.hooks);
            const again = try hooks.parseFile(arena, text);
            const rewrote = switch (again) {
                .hooks => |value| value,
                .old_format, .refused => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, 0), rewrote.problems.len);
            try expectSameHooks(rewrote.hooks, loaded.hooks);
        },
        .old_format => |old| {
            const again = try hooks.parseFile(arena, old.new_text);
            const loaded = switch (again) {
                .hooks => |value| value,
                .old_format, .refused => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, 0), loaded.problems.len);
            const text = try hooks.file.writeNewFile(arena, loaded.hooks);
            const third = try hooks.parseFile(arena, text);
            const rewrote = switch (third) {
                .hooks => |value| value,
                .old_format, .refused => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqual(@as(usize, 0), rewrote.problems.len);
            try expectSameHooks(rewrote.hooks, loaded.hooks);
        },
        .refused => {},
    }
}
