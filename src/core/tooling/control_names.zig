//! The names a person writes to control tools: the tool of a permission rule,
//! an entry of an agent profile's `tools`, and a name a hook matcher lists.
//! Says which of them fx no longer uses, which name no tool has, and what to
//! write instead, in the words `fx permissions`, `/permissions`, `fx doctor`,
//! a profile's start, and `fx hook list` show.
//!
//! `capability_search` and `mcp_select_tool` named a toolbox search and a
//! toolbox open of an MCP server or tool, which now need no rule. A deny or
//! ask written with them still holds, with no end date, so no policy turns
//! looser (`toolbox.lookupOf` keeps naming the search and the open that way);
//! an allow written with them gives nothing that is not already free.

const std = @import("std");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const wildcard = @import("../shared/wildcard.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const tool_dispatch = @import("tool_dispatch.zig");

/// The names fx no longer uses: what a toolbox search and a toolbox open of
/// an MCP server or tool were decided as.
pub const retired = [_][]const u8{ "capability_search", "mcp_select_tool" };

pub fn isRetired(name: []const u8) bool {
    for (retired) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

/// Where a name is written. A rule may name a tool or a permission name the
/// rules decide calls under; a profile names tools.
pub const Surface = enum { rule, profile };

/// Names a rule may take besides a tool's own name: the permission names fx
/// decides calls under (`tool_admission.permissionNameForTool`,
/// `permissions.permissionNameForTool`).
const rule_names = [_][]const u8{ "read", "edit", "glob", "grep", "bash", "run_command", "terminal", "monitor", "web_fetch", "web_search", "skill", "toolbox", "subagent" };

/// Names a profile may list besides a tool's own name.
const profile_names = [_][]const u8{ "skill", "toolbox", "subagent" };

fn extraNames(surface: Surface) []const []const u8 {
    return switch (surface) {
        .rule => &rule_names,
        .profile => &profile_names,
    };
}

/// Whether `name`, written on `surface`, names no tool fx has: not a pattern,
/// not an MCP tool's name (fx can't know every one), not a retired name, and
/// neither one of `tools` nor a name the surface takes besides them.
pub fn namesNoTool(name: []const u8, surface: Surface, tools: tool_dispatch.Registry) bool {
    if (name.len == 0) return false;
    if (std.mem.findAny(u8, name, "*?") != null) return false;
    if (std.mem.startsWith(u8, name, "mcp_")) return false;
    if (isRetired(name)) return false;
    for (tools.tools) |tool| if (std.mem.eql(u8, tool.name, name)) return false;
    for (extraNames(surface)) |known| if (std.mem.eql(u8, known, name)) return false;
    return true;
}

/// The known name closest to `name` within two edits, if any.
pub fn closest(name: []const u8, surface: Surface, tools: tool_dispatch.Registry) ?[]const u8 {
    var nearest: cli_flags.Nearest = .{ .word = name };
    for (tools.tools) |tool| nearest.offer(tool.name);
    for (extraNames(surface)) |known| nearest.offer(known);
    return nearest.best;
}

/// Writes what is wrong with configured rule `rule`, whose earlier rules are
/// `earlier`, as one sentence that starts with `article` ("the" or "The"),
/// and returns true; returns false and writes nothing when nothing is. A rule
/// that names no tool is found only against `tools`, fx's tools; with none,
/// only a retired name is. Terminal-safe.
pub fn writeRuleWarning(
    writer: *std.Io.Writer,
    article: []const u8,
    rule: types.PermissionRule,
    earlier: []const types.PermissionRule,
    tools: ?tool_dispatch.Registry,
) std.Io.Writer.Error!bool {
    if (std.mem.eql(u8, rule.permission, "capability_search")) {
        try writeSearchRule(writer, article, rule, earlier);
        return true;
    }
    if (std.mem.eql(u8, rule.permission, "mcp_select_tool")) {
        try writeOpenRule(writer, article, rule, earlier);
        return true;
    }
    const known = tools orelse return false;
    if (namesNoTool(rule.permission, .rule, known)) {
        try writer.print("fx has no tool named {f}, so the rule {s} {f} matches none of fx's tools.", .{
            text_utils.terminalSafe(rule.permission),
            @tagName(rule.action),
            text_utils.terminalSafe(rule.permission),
        });
        try writeDidYouMean(writer, closest(rule.permission, .rule, known));
        return true;
    }
    return false;
}

/// Whether an earlier deny or ask names `permission`, so an allow after it
/// still undoes that rule for the same search or open.
fn undoesEarlier(permission: []const u8, earlier: []const types.PermissionRule) bool {
    for (earlier) |rule| {
        if (rule.action != .allow and wildcard.match(rule.permission, permission)) return true;
    }
    return false;
}

fn writeSearchRule(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule, earlier: []const types.PermissionRule) std.Io.Writer.Error!void {
    switch (rule.action) {
        .allow => if (undoesEarlier(rule.permission, earlier))
            try writer.print("{s} rule allow capability_search only undoes an earlier rule for searches of skills and tools: fx doesn't ask before the agent searches skills and tools, and no longer uses the name capability_search.", .{article})
        else
            try writer.print("{s} rule allow capability_search does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule.", .{article}),
        .deny => try writer.print("{s} rule deny capability_search still stops the agent from searching skills and tools, but fx no longer uses the name capability_search. To keep an MCP tool out of search, deny it by its name, such as mcp_files_*.", .{article}),
        .ask => try writer.print("{s} rule ask capability_search still makes fx ask before the agent searches skills and tools, but fx no longer uses the name capability_search. To keep an MCP tool out of search, deny it by its name, such as mcp_files_*.", .{article}),
    }
}

fn writeOpenRule(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule, earlier: []const types.PermissionRule) std.Io.Writer.Error!void {
    const every = std.mem.eql(u8, rule.pattern, "*");
    const target = text_utils.terminalSafe(rule.pattern);
    if (rule.action == .allow) {
        try writer.print("{s} rule allow mcp_select_tool", .{article});
        if (!every) try writer.print(" for {f}", .{target});
        if (undoesEarlier(rule.permission, earlier)) {
            try writer.writeAll(" only undoes an earlier rule for opening MCP servers and tools: fx doesn't ask before the agent opens an MCP server or tool, and no longer uses the name mcp_select_tool.");
        } else {
            try writer.writeAll(" does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule.");
        }
        return;
    }
    const deny = rule.action == .deny;
    try writer.print("{s} rule {s} mcp_select_tool", .{ article, @tagName(rule.action) });
    const server = !every and !std.mem.startsWith(u8, rule.pattern, "mcp_") and std.mem.findAny(u8, rule.pattern, "*?") == null;
    if (every) {
        try writer.writeAll(if (deny) " still stops the agent from opening MCP servers and tools" else " still makes fx ask before the agent opens an MCP server or tool");
    } else if (server) {
        try writer.print(" for {f}", .{target});
        if (deny) {
            try writer.print(" still stops the agent from opening server {f}", .{target});
        } else {
            try writer.print(" still makes fx ask before the agent opens server {f}", .{target});
        }
    } else if (std.mem.startsWith(u8, rule.pattern, "mcp_")) {
        try writer.print(" for {f}", .{target});
        try writer.writeAll(if (deny) " still stops the agent from opening that tool" else " still makes fx ask before the agent opens that tool");
    } else {
        try writer.print(" for {f}", .{target});
        try writer.writeAll(if (deny) " still stops the agent from opening the MCP servers and tools it names" else " still makes fx ask before the agent opens the MCP servers and tools it names");
    }
    try writer.writeAll(", but fx no longer uses the name mcp_select_tool. ");
    if (every) {
        try writer.writeAll(if (deny)
            "To keep MCP tools from the agent, write deny mcp_*: that hides them from search and refuses to run them."
        else
            "To have fx ask before it runs an MCP tool, write ask mcp_*.");
    } else if (std.mem.startsWith(u8, rule.pattern, "mcp_")) {
        if (deny) {
            try writer.print("To keep that tool from the agent, write deny {f}: that hides it from search and refuses to run it.", .{target});
        } else {
            try writer.print("To have fx ask before it runs that tool, write ask {f}.", .{target});
        }
    } else if (server) {
        if (deny) {
            try writer.print("To keep server {f}'s tools from the agent, write deny mcp_{f}_*, or set enabled to false for {f} in mcp.json.", .{ target, target, target });
        } else {
            try writer.print("To have fx ask before it runs server {f}'s tools, write ask mcp_{f}_*.", .{ target, target });
        }
    } else {
        try writer.writeAll(if (deny)
            "To keep MCP tools from the agent, deny them by their names, such as mcp_files_*."
        else
            "To have fx ask before it runs MCP tools, ask for them by their names, such as mcp_files_*.");
    }
}

/// Writes what is wrong with entry `entry` of profile `profile`'s `tools`, as
/// one sentence, and returns true; returns false and writes nothing when
/// nothing is. Terminal-safe.
pub fn writeProfileWarning(writer: *std.Io.Writer, profile: []const u8, entry: []const u8, tools: tool_dispatch.Registry) std.Io.Writer.Error!bool {
    const name = if (entry.len > 1 and entry[0] == '!') entry[1..] else entry;
    if (isRetired(name)) {
        try writer.print("Profile {f} lists {f}, a name fx no longer uses; fx reads it as before. ", .{ text_utils.terminalSafe(profile), text_utils.terminalSafe(entry) });
        try writer.writeAll(if (entry[0] == '!')
            "To keep the agent from MCP tools, leave their servers out of mcp_servers."
        else
            "Write toolbox to let the agent search skills and tools, open them, and run them, and !skill to keep it from reading skills.");
        return true;
    }
    if (std.mem.eql(u8, name, "*") or !namesNoTool(name, .profile, tools)) return false;
    try writer.print("Profile {f} lists {f}, which is not a tool fx has, so fx ignores it.", .{ text_utils.terminalSafe(profile), text_utils.terminalSafe(entry) });
    try writeDidYouMean(writer, closest(name, .profile, tools));
    return true;
}

/// Writes what hook `hook` matching `name`, a retired name, misses. Terminal-safe.
pub fn writeHookMatcherWarning(writer: *std.Io.Writer, hook: []const u8, name: []const u8) std.Io.Writer.Error!void {
    try writer.print("Hook {f} matches {f}, which is never a tool's name, so that name never makes it run. Match toolbox, which hooks match for every search and open.", .{ text_utils.terminalSafe(hook), text_utils.terminalSafe(name) });
}

fn writeDidYouMean(writer: *std.Io.Writer, suggestion: ?[]const u8) std.Io.Writer.Error!void {
    const name = suggestion orelse return;
    try writer.print(" Did you mean {s}?", .{name});
}

fn ruleText(alloc: std.mem.Allocator, rule: types.PermissionRule, earlier: []const types.PermissionRule, tools: ?tool_dispatch.Registry) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (!try writeRuleWarning(&out.writer, "The", rule, earlier, tools)) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}

fn testRegistry() tool_dispatch.Registry {
    const S = struct {
        var tools = [_]tool_dispatch.Tool{ undefined, undefined };
    };
    S.tools[0].name = "read_file";
    S.tools[1].name = "shell";
    return .{ .tools = &S.tools };
}

fn testRule(permission: []const u8, pattern: []const u8, action: types.PermissionAction) types.PermissionRule {
    return .{ .permission = @constCast(permission), .pattern = @constCast(pattern), .action = action };
}

test "a rule's tool is known by a tool's name, a permission name, an MCP name, or a pattern" {
    const tools = testRegistry();
    for ([_][]const u8{ "read_file", "shell", "bash", "terminal", "run_command", "web_fetch", "skill", "toolbox", "mcp_files_read", "mcp_*", "*", "read_*", "capability_search", "mcp_select_tool" }) |name| {
        try std.testing.expect(!namesNoTool(name, .rule, tools));
    }
    try std.testing.expect(namesNoTool("read_fil", .rule, tools));
    try std.testing.expectEqualStrings("read_file", closest("read_fil", .rule, tools).?);
    try std.testing.expect(closest("zzzzzzzz", .rule, tools) == null);
    // A profile lists tools, not permission names.
    try std.testing.expect(namesNoTool("bash", .profile, tools));
    try std.testing.expect(!namesNoTool("toolbox", .profile, tools));
}

test "rule warnings say what each rule does now and what to write instead" {
    const alloc = std.testing.allocator;
    const tools = testRegistry();
    const Case = struct { rule: types.PermissionRule, earlier: []const types.PermissionRule = &.{}, text: ?[]const u8 };
    const cases = [_]Case{
        .{ .rule = testRule("capability_search", "*", .allow), .text = "The rule allow capability_search does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule." },
        .{ .rule = testRule("capability_search", "*", .allow), .earlier = &.{testRule("*", "*", .ask)}, .text = "The rule allow capability_search only undoes an earlier rule for searches of skills and tools: fx doesn't ask before the agent searches skills and tools, and no longer uses the name capability_search." },
        .{ .rule = testRule("capability_search", "*", .deny), .text = "The rule deny capability_search still stops the agent from searching skills and tools, but fx no longer uses the name capability_search. To keep an MCP tool out of search, deny it by its name, such as mcp_files_*." },
        .{ .rule = testRule("mcp_select_tool", "mcp_files_read_page", .deny), .text = "The rule deny mcp_select_tool for mcp_files_read_page still stops the agent from opening that tool, but fx no longer uses the name mcp_select_tool. To keep that tool from the agent, write deny mcp_files_read_page: that hides it from search and refuses to run it." },
        .{ .rule = testRule("mcp_select_tool", "mcp_files_read_page", .ask), .text = "The rule ask mcp_select_tool for mcp_files_read_page still makes fx ask before the agent opens that tool, but fx no longer uses the name mcp_select_tool. To have fx ask before it runs that tool, write ask mcp_files_read_page." },
        .{ .rule = testRule("mcp_select_tool", "linear", .deny), .text = "The rule deny mcp_select_tool for linear still stops the agent from opening server linear, but fx no longer uses the name mcp_select_tool. To keep server linear's tools from the agent, write deny mcp_linear_*, or set enabled to false for linear in mcp.json." },
        .{ .rule = testRule("mcp_select_tool", "*", .deny), .text = "The rule deny mcp_select_tool still stops the agent from opening MCP servers and tools, but fx no longer uses the name mcp_select_tool. To keep MCP tools from the agent, write deny mcp_*: that hides them from search and refuses to run them." },
        .{ .rule = testRule("mcp_select_tool", "mcp_fixture_echo", .allow), .text = "The rule allow mcp_select_tool for mcp_fixture_echo does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule." },
        .{ .rule = testRule("mcp_select_tool", "mcp_fixture_echo", .allow), .earlier = &.{testRule("mcp_select_tool", "*", .deny)}, .text = "The rule allow mcp_select_tool for mcp_fixture_echo only undoes an earlier rule for opening MCP servers and tools: fx doesn't ask before the agent opens an MCP server or tool, and no longer uses the name mcp_select_tool." },
        .{ .rule = testRule("read_fil", "*", .deny), .text = "fx has no tool named read_fil, so the rule deny read_fil matches none of fx's tools. Did you mean read_file?" },
        .{ .rule = testRule("mcp_selct_tool", "*", .deny), .text = null },
        .{ .rule = testRule("read_file", "*", .allow), .text = null },
        .{ .rule = testRule("toolbox", "*", .deny), .text = null },
        .{ .rule = testRule("skill", "demo", .deny), .text = null },
    };
    // "toolbox" shows only as a name to write, never as a word for what the agent does.
    for (cases) |case| {
        const text = try ruleText(alloc, case.rule, case.earlier, tools) orelse continue;
        defer alloc.free(text);
        try std.testing.expect(std.ascii.findIgnoreCase(text, "toolbox") == null);
    }
    // With no list of fx's tools, only a retired name is found.
    try std.testing.expect(try ruleText(alloc, testRule("read_fil", "*", .deny), &.{}, null) == null);
    const retired_text = (try ruleText(alloc, testRule("capability_search", "*", .deny), &.{}, null)).?;
    alloc.free(retired_text);
    for (cases) |case| {
        const text = try ruleText(alloc, case.rule, case.earlier, tools);
        defer if (text) |value| alloc.free(value);
        if (case.text) |expected| {
            try std.testing.expectEqualStrings(expected, text orelse return error.TestExpectedWarning);
        } else try std.testing.expect(text == null);
    }
}

test "profile warnings name a retired or unknown tool and what to write" {
    const tools = testRegistry();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "mcp_select_tool", tools));
    try std.testing.expectEqualStrings("Profile worker lists mcp_select_tool, a name fx no longer uses; fx reads it as before. Write toolbox to let the agent search skills and tools, open them, and run them, and !skill to keep it from reading skills.", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "!capability_search", tools));
    try std.testing.expectEqualStrings("Profile worker lists !capability_search, a name fx no longer uses; fx reads it as before. To keep the agent from MCP tools, leave their servers out of mcp_servers.", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "toolbx", tools));
    try std.testing.expectEqualStrings("Profile worker lists toolbx, which is not a tool fx has, so fx ignores it. Did you mean toolbox?", out.written());
    out.clearRetainingCapacity();
    for ([_][]const u8{ "toolbox", "!skill", "*", "read_file", "!shell", "subagent" }) |entry| {
        try std.testing.expect(!try writeProfileWarning(&out.writer, "worker", entry, tools));
    }
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}
