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
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"(Edit|Write)$\",\"hooks\":[{\"type\":\"command\",\"id\":\"regex\",\"command\":\"/usr/bin/true\"}]}]}}",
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

/// fx wrote this file, so its only problems are notes on a tool name that can never fit, in a hook that still runs.
fn expectNoHookLost(problems: []const hooks.Problem) !void {
    for (problems) |problem| {
        try std.testing.expect(problem.hook_runs);
        try std.testing.expect(problem.wrong == .tool_name or problem.wrong == .bad_tool_pattern);
    }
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
            try expectNoHookLost(rewrote.problems);
            try expectSameHooks(rewrote.hooks, loaded.hooks);
        },
        .old_format => |old| {
            const again = try hooks.parseFile(arena, old.new_text);
            const loaded = switch (again) {
                .hooks => |value| value,
                .old_format, .refused => return error.TestUnexpectedResult,
            };
            try expectNoHookLost(loaded.problems);
            const text = try hooks.file.writeNewFile(arena, loaded.hooks);
            const third = try hooks.parseFile(arena, text);
            const rewrote = switch (third) {
                .hooks => |value| value,
                .old_format, .refused => return error.TestUnexpectedResult,
            };
            try expectNoHookLost(rewrote.problems);
            try expectSameHooks(rewrote.hooks, loaded.hooks);
        },
        .refused => {},
    }
}

const testing = std.testing;

test "a hook's exit code and output read as one answer or broken for fuzzed bytes" {
    const fuzz_seed = @import("fuzz_seed");
    const tails = comptime &[_][]const fuzz_seed.Read{
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(0, 0, 0, 0, 0, true, false) }, .{ .bytes = "/missing" } },
        &.{ .{ .bytes = "boom\nmore" }, .{ .int = answerReadConfig(2, 0, 1, 0, 0, true, false) }, .{ .bytes = "/missing" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(3, 2, 0, 0, 5, true, false) }, .{ .bytes = "" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(4, 4, 0, 0, 0, false, false) }, .{ .bytes = "/guard.sh" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(0, 0, 0, 0, 0, true, true) }, .{ .bytes = "" } },
        &.{ .{ .bytes = "" }, .{ .int = answerReadConfig(1, 1, 0, 9, 0, true, false) }, .{ .bytes = "" } },
    };
    const seeds = fuzz_seed.slicesThen(.{
        "",
        "{\"decision\":\"allow\"}",
        "{\"decision\":\"deny\",\"reason\":\"no\"}",
        "{\"additional_context\":\"ctx\"}",
        "hello",
        "{}",
        "{\"foo\":true}",
        "\xff\xfe",
    }, tails);
    try fuzz_seed.expectSeedsReadWhole({}, fuzzAnswerRead, &seeds);
    try testing.fuzz({}, fuzzAnswerRead, .{ .corpus = &(seeds ++ @import("fuzz_corpus").hook_answer_read.*) });
}

test "every saved input of the hook_answer_read fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").hook_answer_read, hook_answer_read_buffer_bytes);
}

/// The most bytes of an input that `fuzzAnswerRead` reads. A saved input past it
/// reads as empty.
const hook_answer_read_buffer_bytes = 4096;

fn answerReadConfig(tag_index: u64, kind: u64, code: u64, signal: u64, timeout: u64, missing: bool, over_limit: bool) u64 {
    return (tag_index & 7) |
        ((kind & 7) << 3) |
        ((code & 0xff) << 6) |
        ((signal & 0xff) << 14) |
        ((timeout & 0xff) << 22) |
        (@as(u64, @intFromBool(missing)) << 30) |
        (@as(u64, @intFromBool(over_limit)) << 31);
}

fn fuzzAnswerRead(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var stdout_buffer: [hook_answer_read_buffer_bytes]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    var path_buffer: [256]u8 = undefined;
    const stdout = stdout_buffer[0..@intCast(smith.slice(&stdout_buffer))];
    const stderr = stderr_buffer[0..@intCast(smith.slice(&stderr_buffer))];
    const answer_config = smith.value(u64);
    const path = path_buffer[0..@intCast(smith.slice(&path_buffer))];

    const tags = [_]hooks.Tag{ .pre_tool_use, .post_tool_use, .user_prompt_submit, .stop, .session_start, .notification };
    const tag = tags[@intCast((answer_config & 7) % tags.len)];
    const kind: u8 = @intCast((answer_config >> 3) & 7);
    const code: u8 = @intCast((answer_config >> 6) & 0xff);
    const signal: u8 = @intCast((answer_config >> 14) & 0xff);
    const timeout: u8 = @intCast((answer_config >> 22) & 0xff);
    const missing = ((answer_config >> 30) & 1) == 1;
    const over_limit = ((answer_config >> 31) & 1) == 1;
    const exit: hooks.Exit = switch (kind % 5) {
        0 => .{ .code = code },
        1 => .{ .signal = signal },
        2 => .{ .timeout = timeout },
        3 => .stopped,
        else => if (missing)
            .{ .not_started = .{ .missing_program = path } }
        else
            .{ .not_started = .{ .not_executable = path } },
    };
    const result = try hooks.readAnswer(arena, tag, exit, .{
        .stdout = stdout,
        .stderr = stderr,
        .stdout_over_limit = over_limit,
    });

    switch (exit) {
        .code => |exit_code| if (exit_code != 0) {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .exit_code => |info| try testing.expectEqual(exit_code, info.code),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .signal => |number| {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .signal => |value| try testing.expectEqual(number, value),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .timeout => |seconds| {
            switch (result) {
                .broken => |cause| switch (cause) {
                    .timeout => |value| try testing.expectEqual(@as(u32, seconds), value),
                    else => return error.TestUnexpectedResult,
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
        .stopped => {
            try testing.expect(result == .none);
            return;
        },
        .not_started => |started| {
            switch (result) {
                .broken => |cause| switch (started) {
                    .missing_program => |program| switch (cause) {
                        .missing_program => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .not_executable => |program| switch (cause) {
                        .not_executable => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .not_a_program => |program| switch (cause) {
                        .not_a_program => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .missing_interpreter => |program| switch (cause) {
                        .missing_interpreter => |got| try testing.expectEqualStrings(program, got),
                        else => return error.TestUnexpectedResult,
                    },
                    .other => |name| switch (cause) {
                        .other => |got| try testing.expectEqualStrings(name, got),
                        else => return error.TestUnexpectedResult,
                    },
                },
                else => return error.TestUnexpectedResult,
            }
            return;
        },
    }

    if (over_limit or stdout.len > hooks.limits.max_stdout_bytes) {
        switch (result) {
            .broken => |cause| try testing.expect(cause == .too_large),
            else => return error.TestUnexpectedResult,
        }
        return;
    }
    if (!std.unicode.utf8ValidateSlice(stdout)) {
        switch (result) {
            .broken => |cause| try testing.expect(cause == .not_utf8),
            else => return error.TestUnexpectedResult,
        }
        return;
    }
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (trimmed.len == 0) {
        try testing.expect(result == .none);
        return;
    }
    switch (result) {
        .none, .allow => {},
        .deny => |text| {
            try testing.expect(tag == .pre_tool_use or tag == .user_prompt_submit);
            try testing.expect(text.len <= stdout.len);
        },
        .context => |text| {
            try testing.expect(tag == .post_tool_use or tag == .session_start or tag == .user_prompt_submit);
            try testing.expect(text.len <= stdout.len);
        },
        .@"continue" => |text| {
            try testing.expect(tag == .stop);
            try testing.expect(text.len <= stdout.len);
        },
        .broken => |cause| switch (cause) {
            .exit_code, .signal, .timeout, .missing_program, .not_executable, .not_a_program, .missing_interpreter, .other, .not_utf8, .too_large => return error.TestUnexpectedResult,
            .unknown_key, .not_text, .duplicate_key, .wrong_decision => |text| try testing.expect(text.len <= stdout.len),
            .not_one_object, .empty_answer, .no_reason, .missing_decision => {},
        },
    }
}
