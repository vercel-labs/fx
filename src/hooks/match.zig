//! Chooses the hooks that fit one event.

const std = @import("std");
const types = @import("types.zig");

/// True when `hook` listens for `tag` and, for a tool event, `tool_name` fits
/// its tool names: none fits all, a name ending in `*` fits a name with that
/// start, another name fits only itself. Other events ignore tool names.
/// `hook` and `tool_name` are borrowed.
pub fn fits(hook: types.Hook, tag: types.Tag, tool_name: ?[]const u8) bool {
    if (hook.event != tag) return false;
    switch (tag) {
        .pre_tool_use, .post_tool_use => {
            const patterns = hook.tool orelse return true;
            const name = tool_name orelse return false;
            for (patterns) |pattern| {
                if (nameFits(pattern, name)) return true;
            }
            return false;
        },
        .user_prompt_submit, .stop, .session_start, .notification => return true,
    }
}

fn nameFits(pattern: []const u8, tool_name: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, tool_name, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, pattern, tool_name);
}

/// Names another agent uses for a tool fx has, and the fx tool name for each.
const other_agent_names = [_]struct { other: []const u8, fx: []const u8 }{
    .{ .other = "Bash", .fx = "shell" },
    .{ .other = "Read", .fx = "read_file" },
    .{ .other = "Write", .fx = "write_file" },
    .{ .other = "Edit", .fx = "edit_file" },
    .{ .other = "MultiEdit", .fx = "edit_file" },
    .{ .other = "Glob", .fx = "glob_files" },
    .{ .other = "Grep", .fx = "grep_files" },
    .{ .other = "WebFetch", .fx = "web_fetch" },
    .{ .other = "WebSearch", .fx = "web_search" },
    .{ .other = "Task", .fx = "subagent" },
    .{ .other = "Agent", .fx = "subagent" },
    .{ .other = "AskUserQuestion", .fx = "ask_user_question" },
    .{ .other = "Skill", .fx = "toolbox" },
};

/// The fx tool name for a tool name another agent uses, or null.
pub fn fxNameFor(tool: []const u8) ?[]const u8 {
    for (other_agent_names) |entry| {
        if (std.mem.eql(u8, entry.other, tool)) return entry.fx;
    }
    return null;
}

test "other agent tool names map to their fx tool names" {
    try std.testing.expectEqualStrings("shell", fxNameFor("Bash").?);
    try std.testing.expectEqualStrings("edit_file", fxNameFor("Edit").?);
    try std.testing.expectEqualStrings("edit_file", fxNameFor("MultiEdit").?);
    try std.testing.expectEqualStrings("read_file", fxNameFor("Read").?);
    try std.testing.expectEqualStrings("write_file", fxNameFor("Write").?);
    try std.testing.expectEqualStrings("glob_files", fxNameFor("Glob").?);
    try std.testing.expectEqualStrings("grep_files", fxNameFor("Grep").?);
    try std.testing.expectEqualStrings("web_fetch", fxNameFor("WebFetch").?);
    try std.testing.expectEqualStrings("web_search", fxNameFor("WebSearch").?);
    try std.testing.expectEqualStrings("subagent", fxNameFor("Task").?);
    try std.testing.expectEqualStrings("subagent", fxNameFor("Agent").?);
    try std.testing.expectEqualStrings("ask_user_question", fxNameFor("AskUserQuestion").?);
    try std.testing.expectEqualStrings("toolbox", fxNameFor("Skill").?);
    try std.testing.expect(fxNameFor("shell") == null);
    try std.testing.expect(fxNameFor("Bash*") == null);
}

test "L16: a name without * fits exactly that tool, and a name with * at the end fits every tool that starts with the text before it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const edge_patterns = [_][]const u8{ "", "*", "a*b", "shell", "mcp_demo_*", "shell*" };
    const edge_names = [_][]const u8{ "", "*", "a*b", "shell", "shell2", "mcp_demo_get", "mcp_other" };
    for (edge_patterns) |pattern| {
        const names = try arena.alloc([]const u8, 1);
        names[0] = pattern;
        const hook: types.Hook = .{ .event = .pre_tool_use, .id = "h", .command = "c", .tool = names };
        for (edge_names) |tool_name| {
            const expected = if (std.mem.endsWith(u8, pattern, "*"))
                std.mem.startsWith(u8, tool_name, pattern[0 .. pattern.len - 1])
            else
                std.mem.eql(u8, pattern, tool_name);
            try std.testing.expectEqual(expected, fits(hook, .pre_tool_use, tool_name));
        }
    }

    var prng = std.Random.DefaultPrng.init(0x16_1601);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 4000) : (iterations += 1) {
        const pattern = try randomPattern(random, arena);
        const tool_name = try randomName(random, arena, 0, 6);
        const names = try arena.alloc([]const u8, 1);
        names[0] = pattern;
        const hook: types.Hook = .{ .event = .pre_tool_use, .id = "h", .command = "c", .tool = names };
        try std.testing.expectEqual(expectedNameFits(pattern, tool_name), fits(hook, .pre_tool_use, tool_name));
        var post_hook = hook;
        post_hook.event = .post_tool_use;
        try std.testing.expectEqual(expectedNameFits(pattern, tool_name), fits(post_hook, .post_tool_use, tool_name));
        try std.testing.expect(!fits(hook, .stop, tool_name));
    }
}

test "L17: a list fits a tool if one of its names fits" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const no_tool: types.Hook = .{ .event = .pre_tool_use, .id = "h", .command = "c", .tool = null };
    try std.testing.expect(fits(no_tool, .pre_tool_use, "anything"));
    try std.testing.expect(fits(no_tool, .pre_tool_use, null));
    const stop_no_tool: types.Hook = .{ .event = .stop, .id = "h", .command = "c", .tool = null };
    try std.testing.expect(fits(stop_no_tool, .stop, null));

    const names_one = [_][]const u8{"shell"};
    const tool_hook: types.Hook = .{ .event = .stop, .id = "h", .command = "c", .tool = &names_one };
    try std.testing.expect(fits(tool_hook, .stop, "shell"));
    try std.testing.expect(!fits(tool_hook, .pre_tool_use, null));
    const prompt_hook: types.Hook = .{ .event = .user_prompt_submit, .id = "h", .command = "c", .tool = &names_one };
    try std.testing.expect(fits(prompt_hook, .user_prompt_submit, null));

    var prng = std.Random.DefaultPrng.init(0x17_1701);
    const random = prng.random();
    var iterations: usize = 0;
    while (iterations < 4000) : (iterations += 1) {
        const count = random.uintLessThan(usize, 5);
        const names = try arena.alloc([]const u8, count);
        for (names) |*slot| slot.* = try randomPattern(random, arena);
        const tool_name = try randomName(random, arena, 0, 6);
        const hook: types.Hook = .{ .event = .pre_tool_use, .id = "h", .command = "c", .tool = names };
        var expected = false;
        for (names) |pattern| {
            if (expectedNameFits(pattern, tool_name)) expected = true;
        }
        try std.testing.expectEqual(expected, fits(hook, .pre_tool_use, tool_name));
        var post_hook = hook;
        post_hook.event = .post_tool_use;
        try std.testing.expectEqual(expected, fits(post_hook, .post_tool_use, tool_name));
        var notification_hook = hook;
        notification_hook.event = .notification;
        try std.testing.expect(fits(notification_hook, .notification, null));
    }
}

const name_chars = "abcXYZ0123_-";

fn randomName(random: std.Random, arena: std.mem.Allocator, min_len: usize, max_len: usize) std.mem.Allocator.Error![]u8 {
    const len = if (max_len <= min_len) min_len else random.intRangeAtMost(usize, min_len, max_len);
    const name = try arena.alloc(u8, len);
    for (name) |*byte| byte.* = name_chars[random.uintLessThan(usize, name_chars.len)];
    return name;
}

fn randomPattern(random: std.Random, arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    const base = try randomName(random, arena, 0, 5);
    if (random.boolean()) return std.mem.concat(arena, u8, &.{ base, "*" });
    return base;
}

fn expectedNameFits(pattern: []const u8, tool_name: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, tool_name, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, pattern, tool_name);
}
