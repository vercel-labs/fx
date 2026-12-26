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
const fmt_rt = @import("../shared/fmt_rt.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const wildcard = @import("../shared/wildcard.zig");
const cli_flags = @import("../cli/cli_flags.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_presentation = @import("tool_presentation.zig");
const tool_names = @import("../mcp/tool_names.zig");

/// The names fx no longer uses: what a toolbox search and a toolbox open of
/// an MCP server or tool were decided as.
const retired = [_][]const u8{ "capability_search", "mcp_select_tool" };

pub fn isRetired(name: []const u8) bool {
    for (retired) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

/// Where a name is written. A rule may name a tool or a permission name the
/// rules decide calls under; a profile names tools.
const Surface = enum { rule, profile };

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
fn namesNoTool(name: []const u8, surface: Surface, tools: tool_dispatch.Registry) bool {
    if (name.len == 0) return false;
    if (std.mem.findAny(u8, name, "*?") != null) return false;
    if (std.mem.startsWith(u8, name, "mcp_")) return false;
    if (isRetired(name)) return false;
    for (tools.tools) |tool| if (std.mem.eql(u8, tool.name, name)) return false;
    for (extraNames(surface)) |known| if (std.mem.eql(u8, known, name)) return false;
    return true;
}

/// The known name closest to `name` within two edits, if any.
fn closest(name: []const u8, surface: Surface, tools: tool_dispatch.Registry) ?[]const u8 {
    var nearest: cli_flags.Nearest = .{ .word = name };
    for (tools.tools) |tool| nearest.offer(tool.name);
    for (extraNames(surface)) |known| nearest.offer(known);
    return nearest.best;
}

/// What a rule warning checks a rule's name against.
pub const Known = struct {
    /// fx's tools. With none, only the warning that needs that list is left
    /// out: a rule that names none of fx's tools.
    tools: ?tool_dispatch.Registry = null,
    /// The configured MCP servers' names, so the advice for an open rule
    /// written for a server names the other servers its tool rule also covers.
    mcp_servers: []const []const u8 = &.{},
};

/// Writes what is wrong with configured rule `rule`, whose earlier rules are
/// `earlier`, as one sentence that starts with `article` ("the" or "The"),
/// and returns true; returns false and writes nothing when nothing is.
/// Terminal-safe.
pub fn writeRuleWarning(
    writer: *std.Io.Writer,
    article: []const u8,
    rule: types.PermissionRule,
    earlier: []const types.PermissionRule,
    known: Known,
) std.Io.Writer.Error!bool {
    if (std.mem.eql(u8, rule.permission, "capability_search")) {
        try writeSearchRule(writer, article, rule, earlier);
        return true;
    }
    if (std.mem.eql(u8, rule.permission, "mcp_select_tool")) {
        try writeOpenRule(writer, article, rule, earlier, known.mcp_servers);
        return true;
    }
    if (isProviderSearchName(rule.permission)) {
        try fmt_rt.print(writer, "{f} is a name a provider gives web search, and fx's rules decide web search as web_search, so the rule {s} {f} changes nothing. ", .{
            text_utils.terminalSafe(rule.permission),
            @tagName(rule.action),
            text_utils.terminalSafe(rule.permission),
        });
        if (rule.action == .allow) {
            try writer.writeAll("Remove the rule.");
        } else {
            try writer.print("Write {s} web_search instead.", .{@tagName(rule.action)});
        }
        return true;
    }
    const tools = known.tools orelse return false;
    if (namesNoTool(rule.permission, .rule, tools)) {
        try fmt_rt.print(writer, "fx has no tool named {f}, so the rule {s} {f} matches none of fx's tools.", .{
            text_utils.terminalSafe(rule.permission),
            @tagName(rule.action),
            text_utils.terminalSafe(rule.permission),
        });
        try writeDidYouMean(writer, "", closest(rule.permission, .rule, tools));
        return true;
    }
    return false;
}

/// The names a provider gives web search, which the model is offered in
/// place of `web_search` and fx's rules decide as `web_search`
/// (`tool_presentation.isWebSearchName`).
fn isProviderSearchName(name: []const u8) bool {
    return !std.mem.eql(u8, name, "web_search") and tool_presentation.isWebSearchName(name);
}

/// The one target every toolbox search is decided for (`toolbox.lookupOf`).
const search_target = "*";

/// What a retired rule decides: a search, whose one target is `*`, or an
/// open, whose targets are servers' and tools' names.
const Decides = enum { search, open };

/// Whether an earlier deny or ask could decide a search or an open that
/// `rule`, an allow, also matches, so the allow still undoes it there: the
/// earlier rule names the same permission and its pattern can match a target
/// the allow's pattern matches. A search has the one target `*`. An earlier
/// rule with an empty pattern matches no target, so the allow undoes nothing
/// of it.
fn undoesEarlier(rule: types.PermissionRule, earlier: []const types.PermissionRule, decides: Decides) bool {
    for (earlier) |prior| {
        if (prior.action == .allow or prior.pattern.len == 0 or !wildcard.match(prior.permission, rule.permission)) continue;
        const shared = if (decides == .search)
            wildcard.match(prior.pattern, search_target) and wildcard.match(rule.pattern, search_target)
        else
            patternsOverlap(prior.pattern, rule.pattern);
        if (shared) return true;
    }
    return false;
}

/// The longest patterns `patternsOverlap` and `canStartWith` compare; a
/// longer one is taken to overlap, which only keeps a warning cautious.
const max_compared_bytes = 127;

/// Whether some name matches both `a` and `b`, two rule patterns
/// (`wildcard.match`: `*` any run, `?` one byte).
fn patternsOverlap(a: []const u8, b: []const u8) bool {
    if (a.len > max_compared_bytes or b.len > max_compared_bytes) return true;
    const width = b.len + 1;
    var reached: std.bit_set.Static((max_compared_bytes + 1) * (max_compared_bytes + 1)) = .empty;
    reached.set(0);
    // Every step moves forward in `a` or `b`, so one pass in order reaches all.
    for (0..a.len + 1) |i| for (0..b.len + 1) |j| {
        if (!reached.isSet(i * width + j)) continue;
        const a_star = i < a.len and a[i] == '*';
        const b_star = j < b.len and b[j] == '*';
        if (a_star) {
            reached.set((i + 1) * width + j);
            if (j < b.len) reached.set(i * width + j + 1);
        }
        if (b_star) {
            reached.set(i * width + j + 1);
            if (i < a.len) reached.set((i + 1) * width + j);
        }
        if (!a_star and !b_star and i < a.len and j < b.len and (a[i] == '?' or b[j] == '?' or a[i] == b[j])) {
            reached.set((i + 1) * width + j + 1);
        }
    };
    return reached.isSet(a.len * width + b.len);
}

/// Whether `pattern` matches some name that starts with `prefix`.
fn canStartWith(pattern: []const u8, prefix: []const u8) bool {
    if (pattern.len > max_compared_bytes) return true;
    const Set = std.bit_set.Static(max_compared_bytes + 1);
    var at: Set = .empty;
    at.set(0);
    closeStars(pattern, &at);
    for (prefix) |byte| {
        var next: Set = .empty;
        for (0..pattern.len) |i| {
            if (!at.isSet(i)) continue;
            if (pattern[i] == '*') next.set(i) else if (pattern[i] == '?' or pattern[i] == byte) next.set(i + 1);
        }
        closeStars(pattern, &next);
        if (next.count() == 0) return false;
        at = next;
    }
    // What is left of the pattern matches some rest of a name.
    return true;
}

/// Adds to `at` each place a `*` there lets the pattern skip to.
fn closeStars(pattern: []const u8, at: *std.bit_set.Static(max_compared_bytes + 1)) void {
    for (0..pattern.len) |i| {
        if (at.isSet(i) and pattern[i] == '*') at.set(i + 1);
    }
}

fn hasWildcard(pattern: []const u8) bool {
    return std.mem.findAny(u8, pattern, "*?") != null;
}

/// How `writeServerToolsPattern` reads its server: as a rule pattern, whose
/// `*` and `?` stay, or as one server's own name.
const ServerText = enum { pattern, name };

/// Writes the rule pattern that matches the permission name of every tool of
/// each server `server` names: `mcp_`, the server written as its tools'
/// permission names write it (`tool_names.permissionNameOf`), then `_*`.
/// `server_text` says whether `server` is a pattern or a server's own name.
fn writeServerToolsPattern(writer: *std.Io.Writer, server: []const u8, server_text: ServerText) std.Io.Writer.Error!void {
    try writer.writeAll(types.mcp_tool_prefix);
    if (server.len == 0) try writer.writeAll("server");
    for (server) |byte| {
        const wild = server_text == .pattern and (byte == '*' or byte == '?');
        try writer.writeByte(if (wild) byte else tool_names.segmentByte(byte));
    }
    try writer.writeAll("_*");
}

/// A search is decided for the one target `*`, so a `capability_search` rule
/// acts on it only when its pattern matches `*`.
fn writeSearchRule(writer: *std.Io.Writer, article: []const u8, rule: types.PermissionRule, earlier: []const types.PermissionRule) std.Io.Writer.Error!void {
    const pattern = text_utils.terminalSafe(rule.pattern);
    try writer.print("{s} rule {s} capability_search", .{ article, @tagName(rule.action) });
    if (rule.pattern.len == 0) {
        try writer.writeAll(" with an empty pattern does nothing: a capability_search rule acts on a search only when its pattern matches *. Remove the rule.");
        return;
    }
    if (!std.mem.eql(u8, rule.pattern, search_target)) try fmt_rt.print(writer, " for {f}", .{pattern});
    if (!wildcard.match(rule.pattern, search_target)) {
        try fmt_rt.print(writer, " does nothing: a capability_search rule acts on a search only when its pattern matches *, and {f} doesn't. Remove the rule.", .{pattern});
        return;
    }
    switch (rule.action) {
        .allow => try writer.writeAll(if (undoesEarlier(rule, earlier, .search))
            " only undoes an earlier rule for searches of skills and tools: fx doesn't ask before the agent searches skills and tools, and no longer uses the name capability_search."
        else
            " does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule."),
        .deny => try writer.writeAll(" still stops the agent from searching skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule stops a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*."),
        .ask => try writer.writeAll(" still makes fx ask before the agent searches skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule asks before a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*."),
    }
}

/// An open rule's pattern decides an open of a server by the server's name
/// and an open of a tool by the tool's names. A deny's advice writes a tool
/// rule for each, so following it covers every tool the open rule covered.
/// No newer rule asks before an open, so an ask keeps working, and its advice
/// says the tool rule asks before a run instead.
fn writeOpenRule(
    writer: *std.Io.Writer,
    article: []const u8,
    rule: types.PermissionRule,
    earlier: []const types.PermissionRule,
    servers: []const []const u8,
) std.Io.Writer.Error!void {
    const every = std.mem.eql(u8, rule.pattern, "*");
    const target = text_utils.terminalSafe(rule.pattern);
    // An empty pattern matches no server's or tool's name.
    if (rule.pattern.len == 0) {
        try writer.print("{s} rule {s} mcp_select_tool with an empty pattern does nothing: it matches no server or tool. Remove the rule.", .{ article, @tagName(rule.action) });
        return;
    }
    if (rule.action == .allow) {
        try writer.print("{s} rule allow mcp_select_tool", .{article});
        if (!every) try fmt_rt.print(writer, " for {f}", .{target});
        if (undoesEarlier(rule, earlier, .open)) {
            try writer.writeAll(" only undoes an earlier rule for opening MCP servers and tools: fx doesn't ask before the agent opens an MCP server or tool, and no longer uses the name mcp_select_tool.");
        } else {
            try writer.writeAll(" does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule.");
        }
        return;
    }
    const deny = rule.action == .deny;
    const action = @tagName(rule.action);
    try writer.print("{s} rule {s} mcp_select_tool", .{ article, action });
    if (!every) try fmt_rt.print(writer, " for {f}", .{target});

    const wild = hasWildcard(rule.pattern);
    // Every tool's names start with mcp_; a server's name may too.
    const names_tools = !every and canStartWith(rule.pattern, types.mcp_tool_prefix);
    const names_servers = !every and (!std.mem.startsWith(u8, rule.pattern, types.mcp_tool_prefix) or namesAServer(rule.pattern, servers));
    const one_server = !wild and names_servers and !names_tools;
    const one_tool = !wild and names_tools and !names_servers;
    const what = if (names_servers and names_tools) "the MCP servers and tools it names" else if (names_servers) "the MCP servers it names" else "the MCP tools it names";

    if (deny) {
        if (every) {
            try writer.writeAll(" still stops the agent from opening MCP servers and tools");
        } else if (one_server) {
            try fmt_rt.print(writer, " still stops the agent from opening server {f}", .{target});
        } else if (one_tool) {
            try writer.writeAll(" still stops the agent from opening that tool");
        } else {
            try writer.print(" still stops the agent from opening {s}", .{what});
        }
        try writer.writeAll(", but fx no longer uses the name mcp_select_tool. ");
        if (every) {
            try writer.writeAll("To keep MCP tools from the agent, write deny mcp_*: that hides them from search and refuses to run them.");
            return;
        }
        if (one_server) {
            try fmt_rt.print(writer, "To keep server {f}'s tools from the agent, write deny ", .{target});
        } else if (one_tool) {
            try writer.writeAll("To keep that tool from the agent, write deny ");
        } else if (names_servers and names_tools) {
            try writer.print("To keep the {s} tools and the tools it names from the agent, write deny ", .{if (!wild) "server's" else "servers'"});
        } else if (names_servers) {
            try writer.writeAll("To keep the tools of the servers it names from the agent, write deny ");
        } else {
            try writer.writeAll("To keep the tools it names from the agent, write deny ");
        }
    } else {
        if (every) {
            try writer.writeAll(" still makes fx ask before the agent opens an MCP server or tool");
        } else if (one_server) {
            try fmt_rt.print(writer, " still makes fx ask before the agent opens server {f}", .{target});
        } else if (one_tool) {
            try writer.writeAll(" still makes fx ask before the agent opens that tool");
        } else {
            try writer.print(" still makes fx ask before the agent opens {s}", .{what});
        }
        try writer.writeAll(". fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask ");
        if (every) {
            try writer.writeAll("mcp_* makes fx ask before the agent runs an MCP tool instead.");
            return;
        }
    }
    if (names_servers) try writeServerToolsPattern(writer, rule.pattern, .pattern);
    if (names_servers and names_tools) try writer.print(" and {s} ", .{action});
    const mcp_only = if (names_tools) try writeToolsRule(writer, rule.pattern) else true;
    if (deny) {
        try writer.writeAll(if (one_server)
            ": that hides them from search and refuses to run them."
        else if (names_servers and names_tools)
            ": those hide them from search and refuse to run them."
        else if (one_tool)
            ": that hides it from search and refuses to run it."
        else
            ": that hides them from search and refuses to run them.");
        if (one_server) try fmt_rt.print(writer, " Or set enabled to false for {f} in mcp.json.", .{target});
    } else {
        try writer.writeAll(if (names_servers and names_tools) " make" else " makes");
        if (one_server) {
            try fmt_rt.print(writer, " fx ask before the agent runs server {f}'s tools instead.", .{target});
        } else if (one_tool) {
            try writer.writeAll(" fx ask before the agent runs that tool instead.");
        } else if (names_servers and names_tools) {
            try writer.print(" fx ask before the agent runs the {s} tools and the tools it names instead.", .{if (!wild) "server's" else "servers'"});
        } else if (names_servers) {
            try writer.writeAll(" fx ask before the agent runs the tools of the servers it names instead.");
        } else {
            try writer.writeAll(" fx ask before the agent runs the tools it names instead.");
        }
    }
    if (!mcp_only) try fmt_rt.print(writer, " {s} {f} may also match fx's own tools.", .{ action, target });
    if (names_servers) try writeAlsoCovers(writer, action, rule.pattern, servers);
}

/// Writes the tool rule for the MCP tools open rule pattern `pattern` names,
/// and returns whether it matches only MCP tools. A pattern that starts
/// with `*` and then a byte `mcp_` lacks gets `mcp_` in front: such a
/// pattern matches `mcp_<rest>` only where it matches `<rest>`, so the rule
/// keeps every MCP tool and leaves fx's own tools out. Any other pattern is
/// written as it is.
fn writeToolsRule(writer: *std.Io.Writer, pattern: []const u8) std.Io.Writer.Error!bool {
    const safe = text_utils.terminalSafe(pattern);
    if (std.mem.startsWith(u8, pattern, types.mcp_tool_prefix)) {
        try fmt_rt.print(writer, "{f}", .{safe});
        return true;
    }
    if (pattern.len > 0 and pattern[0] == '*') {
        const first = std.mem.findNone(u8, pattern, "*") orelse pattern.len;
        const lacks = first == pattern.len or (pattern[first] != '?' and std.mem.findScalar(u8, types.mcp_tool_prefix, pattern[first]) == null);
        if (lacks) {
            try fmt_rt.print(writer, "{s}{f}", .{ types.mcp_tool_prefix, safe });
            return true;
        }
    }
    try fmt_rt.print(writer, "{f}", .{safe});
    return false;
}

/// Whether `pattern` matches one of the configured servers' names.
fn namesAServer(pattern: []const u8, servers: []const []const u8) bool {
    for (servers) |server| if (wildcard.match(pattern, server)) return true;
    return false;
}

/// Names each configured server `pattern` does not name whose tools the
/// rule `writeServerToolsPattern` writes for it can match too, as `a` and
/// `a_b` share the start `mcp_a_`. That rule covers more than the open rule.
fn writeAlsoCovers(writer: *std.Io.Writer, action: []const u8, pattern: []const u8, servers: []const []const u8) std.Io.Writer.Error!void {
    var pattern_buffer: [max_compared_bytes + 1]u8 = undefined;
    var pattern_writer: std.Io.Writer = .fixed(&pattern_buffer);
    writeServerToolsPattern(&pattern_writer, pattern, .pattern) catch {
        if (servers.len > 0) try writer.writeAll(" It may also match tools of other servers whose names start the same way.");
        return;
    };
    const tools_pattern = pattern_writer.buffered();
    var count: usize = 0;
    for (servers) |server| {
        if (alsoCovers(tools_pattern, pattern, server)) count += 1;
    }
    if (count == 0) return;
    try writer.print(" {s} {s} may also match tools of {s} ", .{ action, tools_pattern, if (count == 1) "server" else "servers" });
    var written: usize = 0;
    for (servers) |server| {
        if (!alsoCovers(tools_pattern, pattern, server)) continue;
        if (written > 0) try writer.writeAll(if (written + 1 == count) " and " else ", ");
        try fmt_rt.print(writer, "{f}", .{text_utils.terminalSafe(server)});
        written += 1;
    }
    try writer.writeByte('.');
}

/// Whether `tools_pattern`, the tool rule written for open rule pattern
/// `pattern`, can match a tool of `server`, a server `pattern` does not name.
fn alsoCovers(tools_pattern: []const u8, pattern: []const u8, server: []const u8) bool {
    if (wildcard.match(pattern, server)) return false;
    var prefix_buffer: [max_compared_bytes + 1]u8 = undefined;
    var prefix_writer: std.Io.Writer = .fixed(&prefix_buffer);
    // A name too long to compare may match: saying so only keeps the advice cautious.
    writeServerToolsPattern(&prefix_writer, server, .name) catch return true;
    // `mcp_<server>_`, without the pattern's last `*`.
    const prefix = prefix_writer.buffered();
    return canStartWith(tools_pattern, prefix[0 .. prefix.len - 1]);
}

/// Writes what is wrong with entry `entry` of profile `profile`'s `tools`, as
/// one sentence, and returns true; returns false and writes nothing when
/// nothing is. With no list of fx's `tools`, an entry is not warned of for
/// naming no tool, which only that list shows. Terminal-safe.
pub fn writeProfileWarning(writer: *std.Io.Writer, profile: []const u8, entry: []const u8, tools: ?tool_dispatch.Registry) std.Io.Writer.Error!bool {
    // Advice for an entry that leaves a tool out keeps the `!`, so following
    // it never lets the agent use what the entry meant to keep from it.
    const left_out = entry.len > 1 and entry[0] == '!';
    const name = if (left_out) entry[1..] else entry;
    const bang: []const u8 = if (left_out) "!" else "";
    const shown_profile = text_utils.terminalSafe(profile);
    const shown_entry = text_utils.terminalSafe(entry);
    if (isRetired(name)) {
        try fmt_rt.print(writer, "Profile {f} lists {f}, a name fx no longer uses; fx reads it as before", .{ shown_profile, shown_entry });
        if (!left_out) {
            try writer.writeAll(". Write toolbox to let the agent search skills and tools, open them, and run them, and !skill to keep it from reading skills.");
        } else if (std.mem.eql(u8, name, "capability_search")) {
            // `!toolbox` keeps a subagent from searching and opening, but its run of an
            // MCP tool is decided by the servers its profile allows, not by `tools`.
            try writer.writeAll(", so the agent still can't search skills and tools. No other entry keeps only searches from the agent. To keep MCP tools out of search, leave their servers out of mcp_servers. To keep the agent from searching and opening skills and tools, write !toolbox: that also keeps the main agent from running tools that way, but a subagent can still run the MCP tools of the servers its profile allows.");
        } else {
            try writer.writeAll(", so the agent still can't open MCP servers or tools. To keep the agent from MCP tools, leave their servers out of mcp_servers.");
        }
        return true;
    }
    if (isProviderSearchName(name)) {
        try fmt_rt.print(writer, "Profile {f} lists {f}, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write {s}web_search instead.", .{ shown_profile, shown_entry, bang });
        return true;
    }
    // `profiles.allowsTool` reads only fx's own tools from `tools`; MCP tools
    // follow `mcp_servers`.
    if (std.mem.startsWith(u8, name, types.mcp_tool_prefix)) {
        try fmt_rt.print(writer, "Profile {f} lists {f}, but a profile's tools never decide MCP tools, so fx ignores it", .{ shown_profile, shown_entry });
        try writer.writeAll(if (left_out)
            " and leaves no MCP tool out. To keep a server's tools from the agent, leave the server out of mcp_servers."
        else
            ". MCP tools follow mcp_servers: list a server there to let the agent use its tools.");
        return true;
    }
    // `profiles.listAllows` compares whole names and reads only a lone `*`.
    if (std.mem.eql(u8, name, "*")) {
        if (!left_out) return false;
        try fmt_rt.print(writer, "Profile {f} lists !*, which leaves out nothing, so fx ignores it: a profile reads * only on its own, to keep every tool. To give the agent none of fx's own tools, write tools as an empty list.", .{shown_profile});
        return true;
    }
    if (hasWildcard(name)) {
        try fmt_rt.print(writer, "Profile {f} lists {f}, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it", .{ shown_profile, shown_entry });
        try writer.writeAll(if (left_out) " and leaves no tool out. Write ! and each tool's name" else ". List each tool by its name");
        const listed: @FieldType(tool_dispatch.Registry, "tools") = if (tools) |list| list.tools else &.{};
        for (listed) |tool| {
            if (!wildcard.match(name, tool.name)) continue;
            try writer.print(", such as {s}{s}", .{ bang, tool.name });
            break;
        }
        try writer.writeByte('.');
        return true;
    }
    const list = tools orelse return false;
    if (!namesNoTool(name, .profile, list)) return false;
    try fmt_rt.print(writer, "Profile {f} lists {f}, which is not a tool fx has, so fx ignores it.", .{ shown_profile, shown_entry });
    try writeDidYouMean(writer, bang, closest(name, .profile, list));
    return true;
}

/// Writes what hook `hook` matching `name`, a retired name, misses. Terminal-safe.
pub fn writeHookMatcherWarning(writer: *std.Io.Writer, hook: []const u8, name: []const u8) std.Io.Writer.Error!void {
    try fmt_rt.print(writer, "Hook {f} matches {f}, which is never a tool's name, so that name never makes it run. Match toolbox, which hooks match for every search and open.", .{ text_utils.terminalSafe(hook), text_utils.terminalSafe(name) });
}

fn writeDidYouMean(writer: *std.Io.Writer, bang: []const u8, suggestion: ?[]const u8) std.Io.Writer.Error!void {
    const name = suggestion orelse return;
    try writer.print(" Did you mean {s}{s}?", .{ bang, name });
}

fn ruleText(alloc: std.mem.Allocator, rule: types.PermissionRule, earlier: []const types.PermissionRule, known: Known) !?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (!try writeRuleWarning(&out.writer, "The", rule, earlier, known)) {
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
    const Case = struct { rule: types.PermissionRule, earlier: []const types.PermissionRule = &.{}, servers: []const []const u8 = &.{}, text: ?[]const u8 };
    const cases = [_]Case{
        .{ .rule = testRule("capability_search", "*", .allow), .text = "The rule allow capability_search does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule." },
        .{ .rule = testRule("capability_search", "*", .allow), .earlier = &.{testRule("*", "*", .ask)}, .text = "The rule allow capability_search only undoes an earlier rule for searches of skills and tools: fx doesn't ask before the agent searches skills and tools, and no longer uses the name capability_search." },
        .{ .rule = testRule("capability_search", "*", .deny), .text = "The rule deny capability_search still stops the agent from searching skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule stops a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*." },
        .{ .rule = testRule("capability_search", "*", .ask), .text = "The rule ask capability_search still makes fx ask before the agent searches skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule asks before a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*." },
        // A search is decided for `*` alone, so a pattern that can't match it does nothing.
        .{ .rule = testRule("capability_search", "docs", .deny), .text = "The rule deny capability_search for docs does nothing: a capability_search rule acts on a search only when its pattern matches *, and docs doesn't. Remove the rule." },
        .{ .rule = testRule("capability_search", "x*", .ask), .text = "The rule ask capability_search for x* does nothing: a capability_search rule acts on a search only when its pattern matches *, and x* doesn't. Remove the rule." },
        .{ .rule = testRule("capability_search", "docs", .allow), .text = "The rule allow capability_search for docs does nothing: a capability_search rule acts on a search only when its pattern matches *, and docs doesn't. Remove the rule." },
        .{ .rule = testRule("capability_search", "?", .deny), .text = "The rule deny capability_search for ? still stops the agent from searching skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule stops a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*." },
        .{ .rule = testRule("mcp_select_tool", "mcp_files_read_page", .deny), .text = "The rule deny mcp_select_tool for mcp_files_read_page still stops the agent from opening that tool, but fx no longer uses the name mcp_select_tool. To keep that tool from the agent, write deny mcp_files_read_page: that hides it from search and refuses to run it." },
        .{ .rule = testRule("mcp_select_tool", "mcp_files_read_page", .ask), .text = "The rule ask mcp_select_tool for mcp_files_read_page still makes fx ask before the agent opens that tool. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_files_read_page makes fx ask before the agent runs that tool instead." },
        .{ .rule = testRule("mcp_select_tool", "*", .ask), .text = "The rule ask mcp_select_tool still makes fx ask before the agent opens an MCP server or tool. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_* makes fx ask before the agent runs an MCP tool instead." },
        .{ .rule = testRule("mcp_select_tool", "linear", .deny), .text = "The rule deny mcp_select_tool for linear still stops the agent from opening server linear, but fx no longer uses the name mcp_select_tool. To keep server linear's tools from the agent, write deny mcp_linear_*: that hides them from search and refuses to run them. Or set enabled to false for linear in mcp.json." },
        // A server's tools' permission names write each byte that is not a letter, a digit, `-`, or `_` as `_`.
        .{ .rule = testRule("mcp_select_tool", "my.fixture", .deny), .text = "The rule deny mcp_select_tool for my.fixture still stops the agent from opening server my.fixture, but fx no longer uses the name mcp_select_tool. To keep server my.fixture's tools from the agent, write deny mcp_my_fixture_*: that hides them from search and refuses to run them. Or set enabled to false for my.fixture in mcp.json." },
        .{ .rule = testRule("mcp_select_tool", "my.fixture", .ask), .text = "The rule ask mcp_select_tool for my.fixture still makes fx ask before the agent opens server my.fixture. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_my_fixture_* makes fx ask before the agent runs server my.fixture's tools instead." },
        // The tool rule for a server also covers a server whose name starts the same way.
        .{ .rule = testRule("mcp_select_tool", "a", .deny), .servers = &.{ "a", "a_b", "b" }, .text = "The rule deny mcp_select_tool for a still stops the agent from opening server a, but fx no longer uses the name mcp_select_tool. To keep server a's tools from the agent, write deny mcp_a_*: that hides them from search and refuses to run them. Or set enabled to false for a in mcp.json. deny mcp_a_* may also match tools of server a_b." },
        .{ .rule = testRule("mcp_select_tool", "a_b", .ask), .servers = &.{ "a", "a_b", "a.b" }, .text = "The rule ask mcp_select_tool for a_b still makes fx ask before the agent opens server a_b. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_a_b_* makes fx ask before the agent runs server a_b's tools instead. ask mcp_a_b_* may also match tools of servers a and a.b." },
        // A pattern names servers by their names and tools by theirs.
        .{ .rule = testRule("mcp_select_tool", "lin*", .deny), .servers = &.{ "linear", "linear_dev", "other" }, .text = "The rule deny mcp_select_tool for lin* still stops the agent from opening the MCP servers it names, but fx no longer uses the name mcp_select_tool. To keep the tools of the servers it names from the agent, write deny mcp_lin*_*: that hides them from search and refuses to run them." },
        .{ .rule = testRule("mcp_select_tool", "*echo*", .deny), .servers = &.{"fixture"}, .text = "The rule deny mcp_select_tool for *echo* still stops the agent from opening the MCP servers and tools it names, but fx no longer uses the name mcp_select_tool. To keep the servers' tools and the tools it names from the agent, write deny mcp_*echo*_* and deny mcp_*echo*: those hide them from search and refuse to run them. deny mcp_*echo*_* may also match tools of server fixture." },
        // A pattern whose start could fall inside mcp_ is written as it is, and may match fx's own tools.
        .{ .rule = testRule("mcp_select_tool", "*_x", .deny), .text = "The rule deny mcp_select_tool for *_x still stops the agent from opening the MCP servers and tools it names, but fx no longer uses the name mcp_select_tool. To keep the servers' tools and the tools it names from the agent, write deny mcp_*_x_* and deny *_x: those hide them from search and refuse to run them. deny *_x may also match fx's own tools." },
        .{ .rule = testRule("mcp_select_tool", "*read*", .ask), .text = "The rule ask mcp_select_tool for *read* still makes fx ask before the agent opens the MCP servers and tools it names. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_*read*_* and ask mcp_*read* make fx ask before the agent runs the servers' tools and the tools it names instead." },
        .{ .rule = testRule("mcp_select_tool", "mcp_fs_*", .deny), .text = "The rule deny mcp_select_tool for mcp_fs_* still stops the agent from opening the MCP tools it names, but fx no longer uses the name mcp_select_tool. To keep the tools it names from the agent, write deny mcp_fs_*: that hides them from search and refuses to run them." },
        .{ .rule = testRule("mcp_select_tool", "mcp_fs_*", .ask), .text = "The rule ask mcp_select_tool for mcp_fs_* still makes fx ask before the agent opens the MCP tools it names. fx no longer uses the name mcp_select_tool, but the rule keeps working, since no newer rule asks before an open. Writing ask mcp_fs_* makes fx ask before the agent runs the tools it names instead." },
        .{ .rule = testRule("mcp_select_tool", "mcp_x", .deny), .servers = &.{"mcp_x"}, .text = "The rule deny mcp_select_tool for mcp_x still stops the agent from opening the MCP servers and tools it names, but fx no longer uses the name mcp_select_tool. To keep the server's tools and the tools it names from the agent, write deny mcp_mcp_x_* and deny mcp_x: those hide them from search and refuse to run them." },
        // An allow undoes only an earlier rule that can match one of its opens.
        .{ .rule = testRule("mcp_select_tool", "other", .allow), .earlier = &.{testRule("mcp_select_tool", "fixture", .deny)}, .text = "The rule allow mcp_select_tool for other does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule." },
        .{ .rule = testRule("mcp_select_tool", "fixture", .allow), .earlier = &.{testRule("mcp_select_tool", "fix*", .deny)}, .text = "The rule allow mcp_select_tool for fixture only undoes an earlier rule for opening MCP servers and tools: fx doesn't ask before the agent opens an MCP server or tool, and no longer uses the name mcp_select_tool." },
        .{ .rule = testRule("capability_search", "*", .allow), .earlier = &.{testRule("capability_search", "docs", .deny)}, .text = "The rule allow capability_search does nothing now: fx doesn't ask before the agent searches skills and tools. Remove the rule." },
        // A provider's name for web search is a tool the model is offered, decided as web_search.
        .{ .rule = testRule("exa_search", "*", .deny), .text = "exa_search is a name a provider gives web search, and fx's rules decide web search as web_search, so the rule deny exa_search changes nothing. Write deny web_search instead." },
        .{ .rule = testRule("perplexity_search", "*", .ask), .text = "perplexity_search is a name a provider gives web search, and fx's rules decide web search as web_search, so the rule ask perplexity_search changes nothing. Write ask web_search instead." },
        .{ .rule = testRule("google_search", "*", .allow), .text = "google_search is a name a provider gives web search, and fx's rules decide web search as web_search, so the rule allow google_search changes nothing. Remove the rule." },
        .{ .rule = testRule("web_search", "*", .deny), .text = null },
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
        const text = try ruleText(alloc, case.rule, case.earlier, .{ .tools = tools, .mcp_servers = case.servers }) orelse continue;
        defer alloc.free(text);
        try std.testing.expect(std.ascii.findIgnoreCase(text, "toolbox") == null);
    }
    // With no list of fx's tools, only a name that is none of them is not found.
    try std.testing.expect(try ruleText(alloc, testRule("read_fil", "*", .deny), &.{}, .{}) == null);
    const retired_text = (try ruleText(alloc, testRule("capability_search", "*", .deny), &.{}, .{})).?;
    alloc.free(retired_text);
    const provider_search_text = (try ruleText(alloc, testRule("exa_search", "*", .deny), &.{}, .{})).?;
    alloc.free(provider_search_text);
    for (cases) |case| {
        const text = try ruleText(alloc, case.rule, case.earlier, .{ .tools = tools, .mcp_servers = case.servers });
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
    try std.testing.expectEqualStrings("Profile worker lists !capability_search, a name fx no longer uses; fx reads it as before, so the agent still can't search skills and tools. No other entry keeps only searches from the agent. To keep MCP tools out of search, leave their servers out of mcp_servers. To keep the agent from searching and opening skills and tools, write !toolbox: that also keeps the main agent from running tools that way, but a subagent can still run the MCP tools of the servers its profile allows.", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "!mcp_select_tool", tools));
    try std.testing.expectEqualStrings("Profile worker lists !mcp_select_tool, a name fx no longer uses; fx reads it as before, so the agent still can't open MCP servers or tools. To keep the agent from MCP tools, leave their servers out of mcp_servers.", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "exa_search", tools));
    try std.testing.expectEqualStrings("Profile worker lists exa_search, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write web_search instead.", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try writeProfileWarning(&out.writer, "worker", "toolbx", tools));
    try std.testing.expectEqualStrings("Profile worker lists toolbx, which is not a tool fx has, so fx ignores it. Did you mean toolbox?", out.written());
    out.clearRetainingCapacity();
    for ([_][]const u8{ "toolbox", "!skill", "*", "read_file", "!shell", "subagent" }) |entry| {
        try std.testing.expect(!try writeProfileWarning(&out.writer, "worker", entry, tools));
    }
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "profile warnings keep a left-out name left out, and name every entry fx ignores" {
    const tools = testRegistry();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const cases = [_]struct { entry: []const u8, text: []const u8 }{
        // Advice for an entry written with ! keeps the !.
        .{ .entry = "!exa_search", .text = "Profile worker lists !exa_search, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write !web_search instead." },
        .{ .entry = "!toolbx", .text = "Profile worker lists !toolbx, which is not a tool fx has, so fx ignores it. Did you mean !toolbox?" },
        // A profile matches whole names, and * only on its own.
        .{ .entry = "!*", .text = "Profile worker lists !*, which leaves out nothing, so fx ignores it: a profile reads * only on its own, to keep every tool. To give the agent none of fx's own tools, write tools as an empty list." },
        .{ .entry = "read_*", .text = "Profile worker lists read_*, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it. List each tool by its name, such as read_file." },
        .{ .entry = "!shell*", .text = "Profile worker lists !shell*, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it and leaves no tool out. Write ! and each tool's name, such as !shell." },
        .{ .entry = "zz?", .text = "Profile worker lists zz?, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it. List each tool by its name." },
        // A profile's tools never decide MCP tools: its mcp_servers does.
        .{ .entry = "mcp_linear_list", .text = "Profile worker lists mcp_linear_list, but a profile's tools never decide MCP tools, so fx ignores it. MCP tools follow mcp_servers: list a server there to let the agent use its tools." },
        .{ .entry = "!mcp_linear_delete", .text = "Profile worker lists !mcp_linear_delete, but a profile's tools never decide MCP tools, so fx ignores it and leaves no MCP tool out. To keep a server's tools from the agent, leave the server out of mcp_servers." },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try std.testing.expect(try writeProfileWarning(&out.writer, "worker", case.entry, tools));
        try std.testing.expectEqualStrings(case.text, out.written());
    }
}

test "profile warnings that need no list of fx's tools still show without one" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const cases = [_]struct { entry: []const u8, text: []const u8 }{
        .{ .entry = "!capability_search", .text = "Profile worker lists !capability_search, a name fx no longer uses; fx reads it as before, so the agent still can't search skills and tools. No other entry keeps only searches from the agent. To keep MCP tools out of search, leave their servers out of mcp_servers. To keep the agent from searching and opening skills and tools, write !toolbox: that also keeps the main agent from running tools that way, but a subagent can still run the MCP tools of the servers its profile allows." },
        .{ .entry = "!exa_search", .text = "Profile worker lists !exa_search, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write !web_search instead." },
        .{ .entry = "!*", .text = "Profile worker lists !*, which leaves out nothing, so fx ignores it: a profile reads * only on its own, to keep every tool. To give the agent none of fx's own tools, write tools as an empty list." },
        .{ .entry = "read_*", .text = "Profile worker lists read_*, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it. List each tool by its name." },
        .{ .entry = "mcp_linear_list", .text = "Profile worker lists mcp_linear_list, but a profile's tools never decide MCP tools, so fx ignores it. MCP tools follow mcp_servers: list a server there to let the agent use its tools." },
    };
    for (cases) |case| {
        out.clearRetainingCapacity();
        try std.testing.expect(try writeProfileWarning(&out.writer, "worker", case.entry, null));
        try std.testing.expectEqualStrings(case.text, out.written());
    }
    // Only the list of fx's tools shows that a name is none of them.
    for ([_][]const u8{ "toolbx", "!toolbx", "read_file", "*" }) |entry| {
        out.clearRetainingCapacity();
        try std.testing.expect(!try writeProfileWarning(&out.writer, "worker", entry, null));
        try std.testing.expectEqualStrings("", out.written());
    }
}

test "an mcp_select_tool or capability_search rule with an empty pattern does nothing" {
    const alloc = std.testing.allocator;
    for ([_]types.PermissionAction{ .deny, .ask, .allow }) |action| {
        const open_text = (try ruleText(alloc, testRule("mcp_select_tool", "", action), &.{}, .{})).?;
        defer alloc.free(open_text);
        const expected_open = try alloc.print("The rule {s} mcp_select_tool with an empty pattern does nothing: it matches no server or tool. Remove the rule.", .{@tagName(action)});
        defer alloc.free(expected_open);
        try std.testing.expectEqualStrings(expected_open, open_text);

        const search_text = (try ruleText(alloc, testRule("capability_search", "", action), &.{}, .{})).?;
        defer alloc.free(search_text);
        const expected_search = try alloc.print("The rule {s} capability_search with an empty pattern does nothing: a capability_search rule acts on a search only when its pattern matches *. Remove the rule.", .{@tagName(action)});
        defer alloc.free(expected_search);
        try std.testing.expectEqualStrings(expected_search, search_text);
    }
}

test "an earlier mcp_select_tool rule with an empty pattern is not undone by a later allow" {
    const alloc = std.testing.allocator;
    // The empty deny matches no server or tool, so the allow for every one undoes nothing.
    const text = (try ruleText(alloc, testRule("mcp_select_tool", "*", .allow), &.{testRule("mcp_select_tool", "", .deny)}, .{})).?;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("The rule allow mcp_select_tool does nothing now: fx doesn't ask before the agent opens an MCP server or tool. Remove the rule.", text);
    // A deny beside it whose pattern can match still counts.
    const undone = (try ruleText(alloc, testRule("mcp_select_tool", "*", .allow), &.{ testRule("mcp_select_tool", "", .deny), testRule("mcp_select_tool", "fix*", .ask) }, .{})).?;
    defer alloc.free(undone);
    try std.testing.expect(std.mem.find(u8, undone, " only undoes an earlier rule for opening MCP servers and tools") != null);
}

test "a pattern too long to compare is taken to overlap, so the advice stays cautious" {
    const long = text_utils.repeat("x", max_compared_bytes + 1);
    try std.testing.expect(patternsOverlap(long, "y"));
    try std.testing.expect(canStartWith(long, "mcp_"));
    const alloc = std.testing.allocator;
    const text = (try ruleText(alloc, testRule("mcp_select_tool", long, .deny), &.{}, .{ .mcp_servers = &.{"other"} })).?;
    defer alloc.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text, " It may also match tools of other servers whose names start the same way."));
}

test "two rule patterns overlap when one name can match both" {
    for ([_]struct { a: []const u8, b: []const u8, overlap: bool }{
        .{ .a = "fixture", .b = "fixture", .overlap = true },
        .{ .a = "fixture", .b = "other", .overlap = false },
        .{ .a = "fix*", .b = "fixture", .overlap = true },
        .{ .a = "*", .b = "", .overlap = true },
        .{ .a = "a*", .b = "*b", .overlap = true },
        .{ .a = "a*", .b = "b*", .overlap = false },
        .{ .a = "a?c", .b = "abc", .overlap = true },
        .{ .a = "a?c", .b = "ac", .overlap = false },
        .{ .a = "*x*", .b = "*y*", .overlap = true },
        .{ .a = "mcp_a_*", .b = "mcp_b_*", .overlap = false },
    }) |case| {
        try std.testing.expectEqual(case.overlap, patternsOverlap(case.a, case.b));
        try std.testing.expectEqual(case.overlap, patternsOverlap(case.b, case.a));
    }
}

test "a pattern can match a name that starts with a prefix" {
    try std.testing.expect(canStartWith("mcp_a_*", "mcp_a_"));
    try std.testing.expect(canStartWith("mcp_a_*", "mcp_a_b_"));
    try std.testing.expect(canStartWith("mcp_a_b_*", "mcp_a_"));
    try std.testing.expect(!canStartWith("mcp_a_*", "mcp_ab_"));
    try std.testing.expect(!canStartWith("mcp_lin*_*", "mcp_other_"));
    try std.testing.expect(canStartWith("*echo*", "mcp_"));
    try std.testing.expect(!canStartWith("lin*", "mcp_"));
    try std.testing.expect(canStartWith("m?p_*", "mcp_"));
}
