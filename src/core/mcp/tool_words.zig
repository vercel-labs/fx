//! An MCP tool in the words every surface shows a person: its server once,
//! with its first letter in upper case, then what the tool does, as "Slack
//! to read thread" for slack's slack_read_thread and "Linear to get issue"
//! for linear's getIssue. Never the alias `mcp_<server>_<tool>` the model
//! calls it by. The words come from the server and tool names when a caller
//! knows them, else from a guess at the alias, else "an MCP tool".

const std = @import("std");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const tool_names = @import("tool_names.zig");

const Allocator = std.mem.Allocator;

/// What a line says for a tool whose server or name it cannot be sure of.
pub const unnamed = "an MCP tool";

/// The words for a call of MCP tool `alias`: from `name`, its server and
/// tool, when a caller knows them, else from the alias, with `server_hint`
/// the server a call's result names or "" when none does. "an MCP tool" when
/// the alias could be another server's tool or lost the end of its name, so
/// a line never names the wrong one. Null for a name that is no alias fx
/// gives, such as another program's "mcp__server__tool", with no names.
/// Terminal-safe; lives in `scratch`.
pub fn words(scratch: Allocator, alias: []const u8, name: ?types.McpToolName, server_hint: []const u8) Allocator.Error!?[]const u8 {
    if (name) |known| if (try named(scratch, known)) |shown| return shown;
    return fromAlias(scratch, alias, server_hint);
}

/// What a person reads when fx has no MCP tool by `alias`, such as "fx
/// can't find Fixture to nosuch." The caller owns the result.
pub fn missingText(alloc: Allocator, alias: []const u8) Allocator.Error![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const shown = try words(scratch.allocator(), alias, null, "") orelse unnamed;
    return alloc.print("fx can't find {s}.", .{shown});
}

/// The words from the names fx gave a tool's call: sure of the server and
/// whole, with no alias cut short or `_2` it took for a name another tool
/// had. Null when the names leave no words. Terminal-safe; lives in `scratch`.
pub fn named(scratch: Allocator, name: types.McpToolName) Allocator.Error!?[]const u8 {
    if (name.server.len == 0) return null;
    return phrase(scratch, name.server, withoutServerName(name.tool, name.server));
}

/// The words guessed from an alias `mcp_<server>_<tool>`, with `server_hint`
/// as `words` takes it: `unnamed` when the guess is unsure, null for a name
/// that is no alias. Terminal-safe; lives in `scratch`.
pub fn fromAlias(scratch: Allocator, alias: []const u8, server_hint: []const u8) Allocator.Error!?[]const u8 {
    const parts = try aliasParts(scratch, alias, server_hint) orelse return null;
    if (!parts.certain) return unnamed;
    return phrase(scratch, parts.server, parts.tool);
}

/// "<Server> to <tool words>", or null when the tool leaves no words.
fn phrase(scratch: Allocator, server: []const u8, tool: []const u8) Allocator.Error!?[]const u8 {
    const tool_words = try toolNameWords(scratch, tool);
    if (tool_words.len == 0) return null;
    const shown_server = try scratch.dupe(u8, server);
    shown_server[0] = std.ascii.toUpper(shown_server[0]);
    return try scratch.print("{f} to {f}", .{ text_utils.terminalSafe(shown_server), text_utils.terminalSafe(tool_words) });
}

const AliasParts = struct {
    server: []const u8,
    tool: []const u8,
    /// Whether the alias can only be this server's tool. Without a server
    /// hint, the alias shows where the server's name ends only when one "_"
    /// follows "mcp_": with more, the name may hold some, as "my_srv" and
    /// "Team notes" do (`buildBaseToolName` in tool_names.zig). An alias cut
    /// at `tool_names.max_alias_bytes` may also have lost the end of the
    /// tool's name.
    certain: bool,
};

/// An MCP tool's server and the tool's own name, from its alias: "slack" and
/// "read_thread" for slack's slack_read_thread. A tool name that repeats its
/// server's name, as many do, leaves it out. With no `server_hint`, the
/// alias up to its first "_" names the server.
fn aliasParts(scratch: Allocator, alias: []const u8, server_hint: []const u8) Allocator.Error!?AliasParts {
    if (!types.isMcpToolName(alias)) return null;
    const rest = alias[types.mcp_tool_prefix.len..];
    const hinted = try aliasSegment(scratch, server_hint);
    const known = startsWithSegment(rest, hinted);
    const server_segment = if (known) hinted else rest[0 .. std.mem.findScalar(u8, rest, '_') orelse return null];
    if (server_segment.len == 0) return null;
    var tool = rest[server_segment.len + 1 ..];
    if (startsWithSegment(tool, server_segment)) tool = tool[server_segment.len + 1 ..];
    if (tool.len == 0) return null;
    return .{
        .server = if (known) server_hint else server_segment,
        .tool = tool,
        .certain = (known or std.mem.count(u8, rest, "_") == 1) and alias.len < tool_names.max_alias_bytes,
    };
}

/// Whether `text` starts with `segment`, then "_" and more.
fn startsWithSegment(text: []const u8, segment: []const u8) bool {
    return segment.len > 0 and text.len > segment.len + 1 and std.mem.startsWith(u8, text, segment) and text[segment.len] == '_';
}

/// `server` as an alias spells it (`buildBaseToolName` in tool_names.zig).
fn aliasSegment(scratch: Allocator, server: []const u8) Allocator.Error![]const u8 {
    const segment = try scratch.dupe(u8, server);
    for (segment) |*byte| byte.* = aliasByte(byte.*);
    return segment;
}

/// `tool` without its repeat of `server`'s name, as slack's slack_read_thread
/// reads as read_thread: the bytes the alias would spell alike, with case
/// ignored, then "_" and more.
fn withoutServerName(tool: []const u8, server: []const u8) []const u8 {
    if (tool.len <= server.len + 1 or tool[server.len] != '_') return tool;
    for (server, tool[0..server.len]) |a, b| {
        if (std.ascii.toLower(aliasByte(a)) != std.ascii.toLower(aliasByte(b))) return tool;
    }
    return tool[server.len + 1 ..];
}

fn aliasByte(byte: u8) u8 {
    return if (tool_names.isIdentifierByte(byte)) byte else '_';
}

/// A tool's name as lower-case words: "read thread" for read_thread, and
/// "get issue" for getIssue. Aliases hold only letters, digits, "_", and "-"
/// (`isIdentifierByte` in tool_names.zig), but a name a model sent or a
/// session saved may hold any byte, so the caller makes the words
/// terminal-safe.
fn toolNameWords(scratch: Allocator, name: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |byte, index| {
        const starts_word = std.ascii.isUpper(byte) and index > 0 and
            (std.ascii.isLower(name[index - 1]) or std.ascii.isDigit(name[index - 1]) or
                (std.ascii.isUpper(name[index - 1]) and index + 1 < name.len and std.ascii.isLower(name[index + 1])));
        if (byte == '_' or starts_word) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(scratch, ' ');
            if (byte == '_') continue;
        }
        try out.append(scratch, std.ascii.toLower(byte));
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

test "a tool's name reads as lower-case words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { name: []const u8, words: []const u8 }{
        .{ .name = "read_thread", .words = "read thread" },
        .{ .name = "getIssue", .words = "get issue" },
        .{ .name = "getHTTPStatus", .words = "get http status" },
        .{ .name = "list__v2_items_", .words = "list v2 items" },
        .{ .name = "take-screenshot", .words = "take-screenshot" },
        .{ .name = "search", .words = "search" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case.words, try toolNameWords(a, case.name));
}

test "known names win over the alias, whatever the alias spells" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const E = "\x1b";
    const cases = [_]struct { alias: []const u8, server: []const u8, tool: []const u8, words: []const u8 }{
        .{ .alias = "mcp_fixture_echo", .server = "fixture", .tool = "echo", .words = "Fixture to echo" },
        // A server whose name has a "_" or a space.
        .{ .alias = "mcp_my_srv_echo", .server = "my_srv", .tool = "echo", .words = "My_srv to echo" },
        .{ .alias = "mcp_Team_notes_echo", .server = "Team notes", .tool = "echo", .words = "Team notes to echo" },
        // A unicode server's alias is all "_" where it spells the server.
        .{ .alias = "mcp___n___echo", .server = "ünï", .tool = "echo", .words = "ünï to echo" },
        .{ .alias = "mcp_fixture_caf___list", .server = "fixture", .tool = "café_list", .words = "Fixture to café list" },
        // An alias cut at 64 bytes, and one with the "_2" of a name another
        // tool had first.
        .{ .alias = "mcp_fixture_a_very_long_tool_name_that_goes_well_beyond_the_sixt", .server = "fixture", .tool = "a_very_long_tool_name_that_goes_well_beyond_the_sixty_four_byte_alias_limit", .words = "Fixture to a very long tool name that goes well beyond the sixty four byte alias limit" },
        .{ .alias = "mcp_a_b_c_2", .server = "a", .tool = "b_c", .words = "A to b c" },
        // A name the terminal would act on shows escaped.
        .{ .alias = "mcp_bad__0_PWN_srv_echo", .server = "bad" ++ E ++ "]0;PWN\x07srv", .tool = "echo", .words = "Bad\\x1b]0;PWN\\x07srv to echo" },
        .{ .alias = "mcp_fixture_echo", .server = "fixture", .tool = "ec\x07ho", .words = "Fixture to ec\\x07ho" },
        // The tool repeats its server's name, as the alias spells it.
        .{ .alias = "mcp_fixture_fixture_list_items", .server = "fixture", .tool = "fixture_list_items", .words = "Fixture to list items" },
        .{ .alias = "mcp_Team_notes_team_notes_search", .server = "Team notes", .tool = "team_notes_search", .words = "Team notes to search" },
        .{ .alias = "mcp_fixture_fixture", .server = "fixture", .tool = "fixture", .words = "Fixture to fixture" },
        .{ .alias = "mcp_1password_item2Get_v3", .server = "1password", .tool = "item2Get_v3", .words = "1password to item2 get v3" },
    };
    for (cases) |case| {
        errdefer std.debug.print("alias: {s}\n", .{case.alias});
        const shown = try words(a, case.alias, .{ .server = case.server, .tool = case.tool }, "");
        try std.testing.expectEqualStrings(case.words, shown.?);
    }
    // Names that leave no words fall back to the alias.
    try std.testing.expectEqualStrings("Fixture to echo", (try words(a, "mcp_fixture_echo", .{ .server = "", .tool = "echo" }, "")).?);
    try std.testing.expectEqualStrings("Fixture to echo", (try words(a, "mcp_fixture_echo", .{ .server = "fixture", .tool = "_" }, "")).?);
}

test "with no names, the alias names a tool only when it can be no other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { alias: []const u8, hint: []const u8 = "", words: ?[]const u8 }{
        .{ .alias = "mcp_linear_getIssue", .words = "Linear to get issue" },
        .{ .alias = "mcp_slack_slack_read_thread", .hint = "slack", .words = "Slack to read thread" },
        .{ .alias = "mcp_chrome-devtools_take_screenshot", .hint = "chrome-devtools", .words = "Chrome-devtools to take screenshot" },
        // A server whose name has a "_" or a space: only the hint says where
        // its name ends.
        .{ .alias = "mcp_team_notes_search", .hint = "team notes", .words = "Team notes to search" },
        .{ .alias = "mcp_my_srv_echo", .hint = "my_srv", .words = "My_srv to echo" },
        .{ .alias = "mcp_my_srv_echo", .words = unnamed },
        .{ .alias = "mcp_bloop_get_account", .words = unnamed },
        .{ .alias = "mcp_bad_name_search", .hint = "bad\x1bname", .words = "Bad\\x1bname to search" },
        // An alias cut at its length limit may have lost the end of the
        // tool's name, even when the hint names the server.
        .{ .alias = "mcp_slack_list_every_channel_message_in_the_workspace_since_last", .hint = "slack", .words = unnamed },
        // A name whose server part is empty, as another program's
        // "mcp__server__tool" and a unicode server's alias are, says
        // nothing of its server.
        .{ .alias = "mcp__filesystem__read_text_file", .words = null },
        .{ .alias = "mcp___n___echo", .words = null },
        .{ .alias = "read_file", .words = null },
        .{ .alias = "mcp_fixture_", .words = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("alias: {s}\n", .{case.alias});
        const shown = try words(a, case.alias, null, case.hint);
        if (case.words) |expected| {
            try std.testing.expectEqualStrings(expected, shown.?);
        } else try std.testing.expect(shown == null);
    }
}

test "an alias a model sent with a control byte shows it escaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("S to \\x1b[31mboom", (try fromAlias(a, "mcp_s_\x1b[31mboom", "")).?);
    try std.testing.expectEqualStrings("S to \\u{009b}31mboom", (try fromAlias(a, "mcp_s_\xc2\x9b31mboom", "")).?);
}

test "a missing MCP tool reads in words, or as an MCP tool" {
    const alloc = std.testing.allocator;
    const named_text = try missingText(alloc, "mcp_fixture_nosuch");
    defer alloc.free(named_text);
    try std.testing.expectEqualStrings("fx can't find Fixture to nosuch.", named_text);
    const unsure = try missingText(alloc, "mcp_my_srv_echo");
    defer alloc.free(unsure);
    try std.testing.expectEqualStrings("fx can't find an MCP tool.", unsure);
}
