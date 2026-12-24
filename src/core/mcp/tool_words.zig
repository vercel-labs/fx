//! An MCP tool in the words every surface shows a person: its server once,
//! with its first letter in upper case, then what the tool does, as "Slack
//! to read thread" for slack's slack_read_thread and "Linear to get issue"
//! for linear's getIssue. Never the alias `mcp_<server>_<tool>` the model
//! calls it by. The words come from the server and tool names when a caller
//! knows them, else from a guess at the alias, else "an MCP tool".
//!
//! fx hides a name it made and keeps a name it does not know. A caller that
//! knows the call runs an MCP tool, because the call carries its names, the
//! catalog or the session's record names it, or it is a toolbox run or open
//! target, takes `words`, which is never empty. A caller with only a name
//! the model sent, which may be a tool fx never had, takes `guess`, and
//! shows the name as the model typed it when the guess is null.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const tool_names = @import("tool_names.zig");

const Allocator = std.mem.Allocator;

/// What a line says for a tool whose server or name it cannot be sure of.
pub const unnamed = "an MCP tool";

/// The words for a call fx knows runs MCP tool `alias`, never empty: from
/// `name`, its server and tool, when a caller knows them, else from the
/// alias (`guess`), else "an MCP tool", as for a unicode server's
/// "mcp___n___echo", whose alias spells no server. Terminal-safe; lives in
/// `scratch`.
pub fn words(scratch: Allocator, alias: []const u8, name: ?types.McpToolName, server_hint: []const u8) Allocator.Error![]const u8 {
    if (name) |known| if (try named(scratch, known)) |shown| return shown;
    return try guess(scratch, alias, server_hint) orelse unnamed;
}

/// What a person reads when fx has no MCP tool by `alias`, such as "fx
/// can't find Fixture to nosuch.", with `name` as `words` takes it, such as
/// the names a session recorded for a tool that went away. The caller owns
/// the result.
pub fn missingText(alloc: Allocator, alias: []const u8, name: ?types.McpToolName) Allocator.Error![]u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    return fmt_rt.allocPrint(alloc, "fx can't find {s}.", .{try words(scratch.allocator(), alias, name, "")});
}

/// The words from the names fx gave a tool's call: sure of the server and
/// whole, with no hashed alias, nor an older fx's alias cut short or `_2` it
/// took for a name another tool had. Null when the names leave no words.
/// Terminal-safe; lives in `scratch`.
fn named(scratch: Allocator, name: types.McpToolName) Allocator.Error!?[]const u8 {
    if (name.server.len == 0) return null;
    return phrase(scratch, name.server, withoutServerName(name.tool, name.server));
}

/// The words guessed from a name the model sent, which fx may not know,
/// such as "Fixture to nosuch" for mcp_fixture_nosuch, with `server_hint`
/// the server a call's result names or "" when none does. "an MCP tool" when
/// the alias could be another server's tool or lost the end of its name, so
/// a line never names the wrong one. Null when the name spells no server and
/// tool, as another program's "mcp__server__tool" does: the caller shows the
/// name as typed. Terminal-safe; lives in `scratch`.
pub fn guess(scratch: Allocator, alias: []const u8, server_hint: []const u8) Allocator.Error!?[]const u8 {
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

const Parts = struct { server: []const u8, tool: []const u8 };

// A server or tool name can itself contain " to ". Never guess the split.
fn partsOf(text: []const u8) ?Parts {
    const separator = " to ";
    const index = std.mem.find(u8, text, separator) orelse return null;
    const tool = text[index + separator.len ..];
    if (std.mem.find(u8, tool, separator) != null) return null;
    return .{ .server = text[0..index], .tool = tool };
}

/// A definition is not a call. Its name must not imply that anything ran.
pub fn definition(scratch: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const parts = partsOf(text) orelse return text;
    if (std.mem.eql(u8, parts.tool, "search messages")) return fmt_rt.allocPrint(scratch, "{s} message search", .{parts.server});
    return fmt_rt.allocPrint(scratch, "{s} {s} tool", .{ parts.server, parts.tool });
}

pub const Verb = struct { base: []const u8, active: []const u8, done: []const u8 };
const verbs = [_]Verb{
    .{ .base = "load", .active = "Loading", .done = "Loaded" },
    .{ .base = "reload", .active = "Reloading", .done = "Reloaded" },
    .{ .base = "search", .active = "Searching", .done = "Searched" },
    .{ .base = "list", .active = "Listing", .done = "Listed" },
    .{ .base = "read", .active = "Reading", .done = "Read" },
    .{ .base = "get", .active = "Getting", .done = "Got" },
    .{ .base = "send", .active = "Sending", .done = "Sent" },
    .{ .base = "create", .active = "Creating", .done = "Created" },
    .{ .base = "update", .active = "Updating", .done = "Updated" },
    .{ .base = "delete", .active = "Deleting", .done = "Deleted" },
};

pub const Action = struct { verb: Verb, target: []const u8 };

/// The action of a progress title generated by fx. The target borrows the title.
pub fn fromProgress(title: []const u8) ?Action {
    const end = std.mem.findScalar(u8, title, ' ') orelse return null;
    for (verbs) |verb| {
        if (std.mem.eql(u8, title[0..end], verb.active)) return .{ .verb = verb, .target = title[end + 1 ..] };
    }
    return null;
}

/// Keep the full tool name when its first word isn't a known action.
pub fn action(scratch: Allocator, text: []const u8) Allocator.Error!?Action {
    const parts = partsOf(text) orelse return null;
    const end = std.mem.findScalar(u8, parts.tool, ' ') orelse parts.tool.len;
    for (verbs) |verb| {
        if (!std.mem.eql(u8, parts.tool[0..end], verb.base)) continue;
        return .{ .verb = verb, .target = try std.mem.concat(scratch, u8, &.{ parts.server, parts.tool[end..] }) };
    }
    return null;
}

/// Editors can borrow a tool's own name when it has no action verb.
pub fn namedAction(scratch: Allocator, name: types.McpToolName) Allocator.Error!?Action {
    const tool = withoutServerName(name.tool, name.server);
    for (verbs) |verb| {
        if (!std.ascii.startsWithIgnoreCase(tool, verb.base)) continue;
        return action(scratch, try named(scratch, name) orelse return null);
    }
    return null;
}

/// Before the catalog arrives, only a unique configured prefix can split an alias.
pub fn serverHint(alias: []const u8, servers: []const []const u8) []const u8 {
    if (!types.isMcpToolName(alias) or tool_names.isHashedAlias(alias)) return "";
    var match: ?[]const u8 = null;
    for (servers) |server| {
        if (!tool_names.matchesServer(alias, server)) continue;
        if (match != null) return "";
        match = server;
    }
    return match orelse "";
}

test "server hints leave ambiguous tool aliases unnamed" {
    const alias = "mcp_team_notes_search";
    try std.testing.expectEqualStrings("team_notes", serverHint(alias, &.{"team_notes"}));
    try std.testing.expectEqualStrings("", serverHint(alias, &.{ "team", "team_notes" }));
    try std.testing.expectEqualStrings("", serverHint(alias, &.{"other"}));
    try std.testing.expectEqualStrings("", serverHint("mcp_team_notes_search_0123456789abcdef", &.{"team_notes"}));
}

const AliasParts = struct {
    server: []const u8,
    tool: []const u8,
    /// Whether the alias can only be this server's tool. Without a server
    /// hint, the alias shows where the server's name ends only when one "_"
    /// follows "mcp_": with more, the name may hold some, as "my_srv" and
    /// "Team notes" do (`buildBaseToolName` in tool_names.zig). A hashed
    /// alias (`tool_names.isHashedAlias`) ends in hex digits, not the tool's
    /// name, and an older fx's alias cut at `tool_names.max_alias_bytes` may
    /// have lost the end of the tool's name.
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
        .certain = (known or std.mem.count(u8, rest, "_") == 1) and alias.len < tool_names.max_alias_bytes and !tool_names.isHashedAlias(alias),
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
        // A hashed alias, and from an older fx, an alias cut at 64 bytes and
        // one with the "_2" of a name another tool had first.
        .{ .alias = "mcp_files_read_page_1ab767d02ee36b6a", .server = "files", .tool = "read_page", .words = "Files to read page" },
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
        try std.testing.expectEqualStrings(case.words, shown);
    }
    // Names that leave no words fall back to the alias.
    try std.testing.expectEqualStrings("Fixture to echo", try words(a, "mcp_fixture_echo", .{ .server = "", .tool = "echo" }, ""));
    try std.testing.expectEqualStrings("Fixture to echo", try words(a, "mcp_fixture_echo", .{ .server = "fixture", .tool = "_" }, ""));
}

test "with no names, the alias names a tool only when it can be no other" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { alias: []const u8, hint: []const u8 = "", words: []const u8 }{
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
        // An alias an older fx cut at its length limit may have lost the end
        // of the tool's name, even when the hint names the server, and a
        // hashed alias ends in hex digits, not the tool's name.
        .{ .alias = "mcp_slack_list_every_channel_message_in_the_workspace_since_last", .hint = "slack", .words = unnamed },
        .{ .alias = "mcp_files_read_page_1ab767d02ee36b6a", .hint = "files", .words = unnamed },
        // An alias that spells no server, as a unicode server's does, or no
        // tool still reads in words, never as the alias.
        .{ .alias = "mcp__filesystem__read_text_file", .words = unnamed },
        .{ .alias = "mcp___n___echo", .words = unnamed },
        .{ .alias = "mcp_fixture_", .words = unnamed },
        .{ .alias = "mcp_", .words = unnamed },
    };
    for (cases) |case| {
        errdefer std.debug.print("alias: {s}\n", .{case.alias});
        try std.testing.expectEqualStrings(case.words, try words(a, case.alias, null, case.hint));
    }
}

test "a name fx may not know is guessed only when it reads, and kept as typed otherwise" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("Fixture to nosuch", (try guess(a, "mcp_fixture_nosuch", "")).?);
    try std.testing.expectEqualStrings(unnamed, (try guess(a, "mcp_my_srv_echo", "")).?);
    // A name that spells no server and tool, as another program's does,
    // gives no guess, so its caller shows it as the model typed it. A
    // built-in tool's name is no alias at all and gives none either.
    for ([_][]const u8{ "mcp__filesystem__read_text_file", "mcp__x__y", "mcp_custom", "mcp___n___echo", "mcp_", "read_file" }) |name| {
        errdefer std.debug.print("name: {s}\n", .{name});
        try std.testing.expect(try guess(a, name, "") == null);
    }
}

test "an alias a model sent with a control byte shows it escaped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("S to \\x1b[31mboom", try words(a, "mcp_s_\x1b[31mboom", null, ""));
    try std.testing.expectEqualStrings("S to \\u{009b}31mboom", try words(a, "mcp_s_\xc2\x9b31mboom", null, ""));
}

test "a missing MCP tool reads in words, or as an MCP tool" {
    const alloc = std.testing.allocator;
    const named_text = try missingText(alloc, "mcp_fixture_nosuch", null);
    defer alloc.free(named_text);
    try std.testing.expectEqualStrings("fx can't find Fixture to nosuch.", named_text);
    const unsure = try missingText(alloc, "mcp_my_srv_echo", null);
    defer alloc.free(unsure);
    try std.testing.expectEqualStrings("fx can't find an MCP tool.", unsure);
    // Names a session recorded say which tool went away.
    const recorded = try missingText(alloc, "mcp_my_srv_echo", .{ .server = "my_srv", .tool = "echo" });
    defer alloc.free(recorded);
    try std.testing.expectEqualStrings("fx can't find My_srv to echo.", recorded);
}

/// The most bytes of an alias the `mcp_tool_words` fuzz target reads first.
const fuzz_alias_bytes = 512;

/// `words`, `guess`, and `missingText` on fuzzed bytes: an alias, then a
/// server hint, a server name, and a tool name. Every line is terminal-safe
/// text (R4.6). The words for a known MCP call are never empty and never hold
/// its alias, with or without a hint; with names a host gave they are never
/// empty either. A guess that reads holds no alias either, and with no names
/// the words are the guess, or "an MCP tool" when there is none.
fn fuzzWords(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var alias_buffer: [fuzz_alias_bytes]u8 = undefined;
    const alias = alias_buffer[0..smith.slice(&alias_buffer)];
    var hint_buffer: [64]u8 = undefined;
    const hint = hint_buffer[0..smith.slice(&hint_buffer)];
    var server_buffer: [64]u8 = undefined;
    const server = server_buffer[0..smith.slice(&server_buffer)];
    var tool_buffer: [128]u8 = undefined;
    const tool = tool_buffer[0..smith.slice(&tool_buffer)];

    const is_alias = types.isMcpToolName(alias);
    for ([_][]const u8{ "", hint }) |server_hint| {
        const known = try words(a, alias, null, server_hint);
        try expectShownWords(known, alias, is_alias);
        if (try guess(a, alias, server_hint)) |guessed| {
            try expectShownWords(guessed, alias, is_alias);
            try std.testing.expectEqualStrings(guessed, known);
        } else try std.testing.expectEqualStrings(unnamed, known);
    }
    try expectShownWords(try missingText(a, alias, null), alias, is_alias);
    try expectShownWords(try words(a, alias, .{ .server = server, .tool = tool }, hint), alias, false);
}

/// Fails unless `shown` is words a person can read: not empty, whole
/// characters with no control character among them, and, for an MCP
/// alias, without the alias itself.
fn expectShownWords(shown: []const u8, alias: []const u8, is_alias: bool) !void {
    try std.testing.expect(shown.len > 0);
    const view = try std.unicode.Utf8View.init(shown);
    var characters = view.iterator();
    while (characters.nextCodepoint()) |character| {
        try std.testing.expect(character >= 0x20 and !(character >= 0x7f and character <= 0x9f));
    }
    if (is_alias) try std.testing.expect(std.mem.find(u8, shown, alias) == null);
}

test "an MCP tool reads in terminal-safe words that never hold its alias, on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzWords, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "mcp_fixture_echo",
            "mcp_my_srv_echo",
            "mcp___n___echo",
            "mcp_s_\x1b[31mboom",
            "mcp_s_\xc2\x9b31mboom",
            "mcp_slack_list_every_channel_message_in_the_workspace_since_last",
            "mcp_",
            "read_file",
        }) ++ @import("fuzz_corpus").mcp_tool_words.*),
    });
}

test "every saved input of the mcp_tool_words fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").mcp_tool_words, fuzz_alias_bytes);
}
