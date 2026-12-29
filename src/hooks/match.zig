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

/// How a hook fits a tool call. A hook that fits with `.no_allow` runs and can deny, but its allow is no decision.
pub const Fit = enum { no, no_allow, yes };

/// `fits` for a tool that can have a second name. A hook fits by either name. For an MCP tool, an allow stands only
/// as `rules` says, because its second name can be several tools' name. A pattern that spells out a name an older fx
/// gave the tool still fits, so an update never takes away a hook that denies.
pub fn fitsTool(hook: types.Hook, tag: types.Tag, tool_name: []const u8, second_name: ?[]const u8, rules: ?types.McpNameRules) Fit {
    if (hook.event != tag) return .no;
    const patterns = hook.tool orelse return .yes;
    var best: Fit = .no;
    for (patterns) |pattern| {
        const on_name = nameFits(pattern, tool_name);
        const on_second = nameFits(pattern, second_name orelse tool_name);
        const mcp = rules orelse {
            if (on_name or on_second) return .yes;
            continue;
        };
        const exact = !std.mem.endsWith(u8, pattern, "*");
        if (on_name or on_second) {
            if (mcp.allow_stands(on_name, on_second, exact)) return .yes;
            best = .no_allow;
        } else if (exact and mcp.older_name(pattern, second_name orelse tool_name)) {
            best = .no_allow;
        }
    }
    return best;
}

fn nameFits(pattern: []const u8, tool_name: []const u8) bool {
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        return std.mem.startsWith(u8, tool_name, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, pattern, tool_name);
}

/// Whether a pattern can fit a tool as it is written: one name, with at most one `*`, at its end. No tool has a
/// `*` or a `|` in its name, so another pattern would never fit, and its hook would guard nothing.
pub fn validPattern(pattern: []const u8) bool {
    const stem = if (std.mem.endsWith(u8, pattern, "*")) pattern[0 .. pattern.len - 1] else pattern;
    return std.mem.findAny(u8, stem, "*| \t\r\n") == null;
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

test "an MCP hook fits by either name, and its allow stands only for the tool the pattern names" {
    const rules: types.McpNameRules = .{
        // `permissions.mcpAllowStands` and a stand-in for `tool_names.olderFxAliasOf`: this module imports only std.
        .older_name = struct {
            fn call(written: []const u8, permission_name: []const u8) bool {
                return written.len == permission_name.len + 2 and std.mem.startsWith(u8, written, permission_name) and std.mem.endsWith(u8, written, "_2");
            }
        }.call,
        .allow_stands = struct {
            fn call(on_alias: bool, on_permission: bool, exact: bool) bool {
                return on_alias and (exact or on_permission);
            }
        }.call,
    };
    const hashed = "mcp_files_read_page_1ab767d02ee36b6a";
    const plain = "mcp_files_read_page";
    const cut_alias = "mcp_long-server_039eb2aa06e6c0cf";
    const cut_permission = "mcp_long-server-two_send";
    const Case = struct { patterns: ?[]const []const u8, alias: []const u8, permission: ?[]const u8, rules: ?types.McpNameRules = rules, want: Fit };
    for ([_]Case{
        .{ .patterns = null, .alias = hashed, .permission = plain, .want = .yes },
        .{ .patterns = &.{plain}, .alias = plain, .permission = plain, .want = .yes },
        .{ .patterns = &.{plain}, .alias = plain, .permission = null, .want = .yes },
        .{ .patterns = &.{hashed}, .alias = hashed, .permission = plain, .want = .yes },
        // The permission name can be another tool's name too.
        .{ .patterns = &.{plain}, .alias = hashed, .permission = plain, .want = .no_allow },
        .{ .patterns = &.{"mcp_files_*"}, .alias = hashed, .permission = plain, .want = .yes },
        // A cut alias can start like another server's tools.
        .{ .patterns = &.{"mcp_long-server_*"}, .alias = cut_alias, .permission = cut_permission, .want = .no_allow },
        .{ .patterns = &.{ plain, hashed }, .alias = hashed, .permission = plain, .want = .yes },
        .{ .patterns = &.{plain ++ "_2"}, .alias = hashed, .permission = plain, .want = .no_allow },
        .{ .patterns = &.{plain ++ "_2"}, .alias = plain, .permission = null, .want = .no_allow },
        .{ .patterns = &.{plain ++ "_2*"}, .alias = hashed, .permission = plain, .want = .no },
        .{ .patterns = &.{"mcp_other_*"}, .alias = hashed, .permission = plain, .want = .no },
        // The second name of any other tool counts in full.
        .{ .patterns = &.{"toolbox"}, .alias = "skill", .permission = "toolbox", .rules = null, .want = .yes },
        .{ .patterns = &.{"shell"}, .alias = "skill", .permission = "toolbox", .rules = null, .want = .no },
    }, 0..) |case, index| {
        const hook: types.Hook = .{ .id = "h", .event = .pre_tool_use, .command = "c", .tool = case.patterns };
        errdefer std.debug.print("case {d}\n", .{index});
        try std.testing.expectEqual(case.want, fitsTool(hook, .pre_tool_use, case.alias, case.permission, case.rules));
        try std.testing.expectEqual(Fit.no, fitsTool(hook, .post_tool_use, case.alias, case.permission, case.rules));
    }
}

test "a pattern is one name with at most one star, at its end" {
    for ([_][]const u8{ "*", "shell", "shell*", "mcp_github_*", "mcp_my-server_a.b" }) |pattern| try std.testing.expect(validPattern(pattern));
    for ([_][]const u8{ "sh*ll", "*shell", "shell**", "shell|read_file", "mcp_x_*_y", "shell ", "shell, read_file" }) |pattern| {
        errdefer std.debug.print("pattern: {s}\n", .{pattern});
        try std.testing.expect(!validPattern(pattern));
    }
}
