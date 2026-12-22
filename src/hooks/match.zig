//! Compiles hook matchers and tests values against them. A matcher is a name
//! list such as `Edit|Write`, a regular expression, or `*` for every value.

const std = @import("std");
const limits = @import("limits.zig");
const regex = @import("../core/regex/regex.zig");

/// Errors from compiling a matcher.
const CompileError = std.mem.Allocator.Error || error{ InvalidMatcher, MatcherTooLong };

/// A compiled matcher. Owns its memory; free it with deinit.
pub const Matcher = struct {
    kind: Kind,
    /// Owned copies of the names the matcher spells out whole
    /// (`spelledNames`).
    names: [][]u8 = &.{},
    /// Compiled regular expression when `kind == .regex`.
    compiled: ?regex.Regex = null,

    const Kind = enum { all, names, regex };

    pub fn deinit(self: *Matcher, alloc: std.mem.Allocator) void {
        for (self.names) |name| alloc.free(name);
        if (self.names.len > 0) alloc.free(self.names);
        if (self.compiled) |*re| re.deinit(alloc);
        self.* = undefined;
    }

    /// Whether the matcher names its values one by one, a list such as `Edit|Write`, so it matches only names it
    /// spells out in full; false for `*` and a regular expression.
    pub fn isExact(self: *const Matcher) bool {
        return self.kind == .names;
    }

    /// The names the matcher spells out whole: each name of a list, or each
    /// alternative at the top of a regular expression that is a plain name,
    /// such as `my-tool` in `mcp_.*|my-tool`. Empty for `*`.
    pub fn spelledNames(self: *const Matcher) []const []const u8 {
        return self.names;
    }

    /// Whether this matcher spells `value` out whole: as a member of a name list
    /// (`isExact`), or as a plain top-level alternative (`spelledNames`). Anchored
    /// regular expressions such as `^mcp_my-srv_tool$` yield no spelled names and
    /// return false.
    pub fn spellsExact(self: *const Matcher, value: []const u8) bool {
        for (self.spelledNames()) |name| {
            if (std.mem.eql(u8, name, value)) return true;
        }
        return false;
    }

    /// Whether `value` matches. Allocates nothing; safe to call from many threads at once.
    pub fn matches(self: *const Matcher, value: []const u8) bool {
        return switch (self.kind) {
            .all => true,
            .names => blk: {
                for (self.names) |name| {
                    if (std.mem.eql(u8, name, value)) break :blk true;
                }
                break :blk false;
            },
            .regex => self.compiled.?.matches(value),
        };
    }

    /// For tool events: whether the fx tool name, or one of its Claude Code names, matches.
    pub fn matchesTool(self: *const Matcher, fx_name: []const u8) bool {
        if (self.matches(fx_name)) return true;
        for (claudeNames(fx_name)) |name| {
            if (self.matches(name)) return true;
        }
        return false;
    }
};

/// Compiles `pattern`. The caller owns the result.
pub fn compile(alloc: std.mem.Allocator, pattern: []const u8) CompileError!Matcher {
    if (pattern.len > limits.matcher_bytes) return error.MatcherTooLong;
    if (std.mem.findScalar(u8, pattern, 0) != null) return error.InvalidMatcher;
    if (pattern.len == 0 or std.mem.eql(u8, pattern, "*")) return .{ .kind = .all };
    if (isNameList(pattern)) return compileNames(alloc, pattern);
    return compileRegex(alloc, pattern);
}

/// Whether every byte of the pattern belongs to a name list.
fn isNameList(pattern: []const u8) bool {
    for (pattern) |c| {
        switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '|' => {},
            else => return false,
        }
    }
    return true;
}

/// Compiles a pattern of names separated by `|`, rejecting empty parts.
fn compileNames(alloc: std.mem.Allocator, pattern: []const u8) CompileError!Matcher {
    var parts: std.ArrayList([]u8) = .empty;
    errdefer {
        for (parts.items) |part| alloc.free(part);
        parts.deinit(alloc);
    }

    var it = std.mem.splitScalar(u8, pattern, '|');
    while (it.next()) |part| {
        if (part.len == 0) return error.InvalidMatcher;
        const copy = try alloc.dupe(u8, part);
        errdefer alloc.free(copy);
        try parts.append(alloc, copy);
    }
    if (parts.items.len == 0) return error.InvalidMatcher;

    return .{ .kind = .names, .names = try parts.toOwnedSlice(alloc) };
}

fn compileRegex(alloc: std.mem.Allocator, pattern: []const u8) CompileError!Matcher {
    var compiled = regex.compile(alloc, pattern) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPattern => return error.InvalidMatcher,
        error.PatternTooLong => return error.MatcherTooLong,
    };
    errdefer compiled.deinit(alloc);
    if (hasEmptyAlternation(pattern)) return error.InvalidMatcher;
    return .{ .kind = .regex, .compiled = compiled, .names = try plainAlternatives(alloc, pattern) };
}

/// Whether a compiled regular expression contains an empty alternation branch
/// (such as `|a`, `a|`, `a||b`, `(|a)`, `(a|)`, `(?:|a)`, or `(?:a|)`) or an
/// empty group (such as `()`, `(?:)`, `()|a`, `(?:)|a`, or `a|()`) outside
/// character classes and escapes.
fn hasEmptyAlternation(pattern: []const u8) bool {
    const Prev = enum { start_or_open, pipe, other };
    var prev: Prev = .start_or_open;
    var in_class = false;
    var at: usize = 0;
    while (at < pattern.len) : (at += 1) {
        const byte = pattern[at];
        if (byte == '\\') {
            at += 1;
            if (!in_class) prev = .other;
        } else if (in_class) {
            if (byte == ']') {
                in_class = false;
                prev = .other;
            }
        } else switch (byte) {
            '[' => {
                in_class = true;
                // A `]` first in a class, after any `^`, is a literal byte.
                if (at + 1 < pattern.len and pattern[at + 1] == '^') at += 1;
                if (at + 1 < pattern.len and pattern[at + 1] == ']') at += 1;
            },
            '(' => {
                if (at + 2 < pattern.len and pattern[at + 1] == '?' and pattern[at + 2] == ':') {
                    at += 2;
                }
                prev = .start_or_open;
            },
            ')' => {
                if (prev != .other) return true;
                prev = .other;
            },
            '|' => {
                if (prev != .other) return true;
                prev = .pipe;
            },
            else => prev = .other,
        }
    }
    return prev == .pipe;
}

/// Owned copies of the alternatives at the top of `pattern`, a regular
/// expression that compiled, that are plain names: letters, digits, `_`, and
/// `-`, with no syntax. A `|` inside a group or a class, or escaped, does not
/// split the pattern.
fn plainAlternatives(alloc: std.mem.Allocator, pattern: []const u8) std.mem.Allocator.Error![][]u8 {
    var parts: std.ArrayList([]u8) = .empty;
    errdefer {
        for (parts.items) |part| alloc.free(part);
        parts.deinit(alloc);
    }
    var depth: usize = 0;
    var in_class = false;
    var start: usize = 0;
    var at: usize = 0;
    while (at < pattern.len) : (at += 1) {
        const byte = pattern[at];
        if (byte == '\\') {
            at += 1;
        } else if (in_class) {
            in_class = byte != ']';
        } else switch (byte) {
            '[' => {
                in_class = true;
                // A `]` first in a class, after any `^`, is a literal byte.
                if (at + 1 < pattern.len and pattern[at + 1] == '^') at += 1;
                if (at + 1 < pattern.len and pattern[at + 1] == ']') at += 1;
            },
            '(' => depth += 1,
            ')' => depth -|= 1,
            '|' => if (depth == 0) {
                try appendPlain(alloc, &parts, pattern[start..at]);
                start = at + 1;
            },
            else => {},
        }
    }
    try appendPlain(alloc, &parts, pattern[start..]);
    return parts.toOwnedSlice(alloc);
}

fn appendPlain(alloc: std.mem.Allocator, parts: *std.ArrayList([]u8), part: []const u8) std.mem.Allocator.Error!void {
    if (part.len == 0) return;
    for (part) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
        else => return,
    };
    const copy = try alloc.dupe(u8, part);
    errdefer alloc.free(copy);
    try parts.append(alloc, copy);
}

/// The Claude Code names of an fx tool, or an empty slice.
fn claudeNames(fx_name: []const u8) []const []const u8 {
    const table = [_]struct { fx: []const u8, names: []const []const u8 }{
        .{ .fx = "shell", .names = &.{"Bash"} },
        .{ .fx = "read_file", .names = &.{"Read"} },
        .{ .fx = "write_file", .names = &.{"Write"} },
        .{ .fx = "edit_file", .names = &.{ "Edit", "MultiEdit" } },
        .{ .fx = "glob_files", .names = &.{"Glob"} },
        .{ .fx = "grep_files", .names = &.{"Grep"} },
        .{ .fx = "web_fetch", .names = &.{"WebFetch"} },
        .{ .fx = "web_search", .names = &.{"WebSearch"} },
        .{ .fx = "subagent", .names = &.{ "Task", "Agent" } },
        .{ .fx = "ask_user_question", .names = &.{"AskUserQuestion"} },
        .{ .fx = "skill", .names = &.{"Skill"} },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry.fx, fx_name)) return entry.names;
    }
    return &.{};
}

fn expectMatches(alloc: std.mem.Allocator, pattern: []const u8, value: []const u8, want: bool) !void {
    var matcher = try compile(alloc, pattern);
    defer matcher.deinit(alloc);
    try std.testing.expectEqual(want, matcher.matches(value));
}

fn expectTool(alloc: std.mem.Allocator, pattern: []const u8, fx_name: []const u8, want: bool) !void {
    var matcher = try compile(alloc, pattern);
    defer matcher.deinit(alloc);
    try std.testing.expectEqual(want, matcher.matchesTool(fx_name));
}

fn expectInvalid(alloc: std.mem.Allocator, pattern: []const u8) !void {
    if (compile(alloc, pattern)) |value| {
        var matcher = value;
        matcher.deinit(alloc);
        return error.ExpectedInvalidMatcher;
    } else |err| {
        try std.testing.expect(err == error.InvalidMatcher);
    }
}

test "an empty pattern and a star match every value" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "", "Bash", true);
    try expectMatches(alloc, "", "", true);
    try expectMatches(alloc, "*", "anything", true);
    try expectMatches(alloc, "*", "", true);
}

test "a name list matches whole names" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "Bash", "Bash", true);
    try expectMatches(alloc, "Bash", "BashOutput", false);
    try expectMatches(alloc, "Bash", "bash", false);
    try expectMatches(alloc, "Bash", "", false);
    try expectMatches(alloc, "Edit|Write", "Edit", true);
    try expectMatches(alloc, "Edit|Write", "Write", true);
    try expectMatches(alloc, "Edit|Write", "Read", false);
    try expectInvalid(alloc, "Edit||Write");
    try expectInvalid(alloc, "Edit|");
    try expectInvalid(alloc, "|Write");
    try expectInvalid(alloc, "|");
    try expectInvalid(alloc, "||");
}

fn expectSpelled(alloc: std.mem.Allocator, pattern: []const u8, want: []const []const u8) !void {
    var matcher = try compile(alloc, pattern);
    defer matcher.deinit(alloc);
    const got = matcher.spelledNames();
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |expected, name| {
        try std.testing.expectEqualStrings(expected, name);
        // A name the matcher spells out, it matches.
        try std.testing.expect(matcher.matches(name));
    }
}

test "a matcher spells out the names of a list, and the plain names at the top of a regular expression" {
    const alloc = std.testing.allocator;
    try expectSpelled(alloc, "*", &.{});
    try expectSpelled(alloc, "Edit|Write", &.{ "Edit", "Write" });
    // Hyphenated names stay in a plain name list; mixed with regex syntax, plain alternatives are still spelled out.
    try expectSpelled(alloc, "mcp_my-fixture_get_item_2", &.{"mcp_my-fixture_get_item_2"});
    try expectSpelled(alloc, "Read|mcp_my-fixture_get_item_2", &.{ "Read", "mcp_my-fixture_get_item_2" });
    try expectSpelled(alloc, "mcp_.*|my-tool", &.{"my-tool"});
    // A name inside a group, a class, or after an escaped `|`, or with any syntax, is not spelled out whole.
    try expectSpelled(alloc, "(Read|my-tool)x", &.{});
    try expectSpelled(alloc, "[a|b-c|d]", &.{});
    try expectSpelled(alloc, "[]|]|my-tool", &.{"my-tool"});
    try expectSpelled(alloc, "[^]|]a|my-tool", &.{"my-tool"});
    try expectSpelled(alloc, "a\\|my-tool", &.{});
    try expectSpelled(alloc, "^my-tool$|my-tool.x", &.{});
    // `-` belongs to a plain name list, so it matches only whole names.
    try expectMatches(alloc, "my-tool", "xmy-toolx", false);
}

test "hyphenated names compile as exact name lists and do not substring-match" {
    const alloc = std.testing.allocator;
    var page = try compile(alloc, "mcp_my-files_read_page");
    defer page.deinit(alloc);
    try std.testing.expect(page.isExact());
    try std.testing.expect(page.matches("mcp_my-files_read_page"));
    try std.testing.expect(!page.matches("mcp_my-files_read_page_99b1cfd160d690f1"));
    try std.testing.expect(!page.matches("mcp_my-files_read-page"));
    try std.testing.expect(!page.matches("xmcp_my-files_read_pagex"));

    try expectMatches(alloc, "mcp_my-files_read", "mcp_my-files_read", true);
    try expectMatches(alloc, "mcp_my-files_read", "mcp_my-files_read_page", false);
    try expectMatches(alloc, "my-tool|other-tool", "other-tool", true);
    try expectMatches(alloc, "my-tool|other-tool", "xmy-toolx", false);
    try expectInvalid(alloc, "my-tool|");
    try expectInvalid(alloc, "my-tool||other-tool");

    var re = try compile(alloc, "mcp_my-files_.*");
    defer re.deinit(alloc);
    try std.testing.expect(!re.isExact());
    try std.testing.expect(re.matches("mcp_my-files_read_page"));
}

test "a regex can match a prefix" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "mcp__github__.*", "mcp__github__create_issue", true);
    try expectMatches(alloc, "mcp__github__.*", "mcp__gitlab__list", false);
}

test "a regex is searched anywhere in the value" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "a.c", "xxabcxx", true);
    try expectMatches(alloc, "^mcp__", "mcp__a__b", true);
    try expectMatches(alloc, "^mcp__", "x_mcp__a", false);
    try expectMatches(alloc, "_file$", "edit_file", true);
    try expectMatches(alloc, "_file$", "edit_file2", false);
}

test "quantifiers repeat the atom before them" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "colou?r", "color", true);
    try expectMatches(alloc, "colou?r", "colour", true);
    try expectMatches(alloc, "ab+c", "abbc", true);
    try expectMatches(alloc, "ab+c", "ac", false);
    try expectMatches(alloc, "ab*c", "ac", true);
    try expectMatches(alloc, "a*?b", "aab", true);
}

test "groups and alternation" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "(Edit|Write)$", "MultiEdit", true);
    try expectMatches(alloc, "(Edit|Write)$", "Editor", false);
    try expectMatches(alloc, "(?:Read|Grep)", "Grep", true);
    try expectMatches(alloc, "x(a|b)*y", "xababy", true);
    try expectMatches(alloc, "x(a|b)*y", "xy", true);
    try expectMatches(alloc, "x(a|b)*y", "xcy", false);
}

test "classes and escapes" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "[a-c]x", "bx", true);
    try expectMatches(alloc, "[a-c]x", "dx", false);
    try expectMatches(alloc, "[^a]b", "cb", true);
    try expectMatches(alloc, "[^a]b", "ab", false);
    try expectMatches(alloc, "[]a]", "]", true);
    try expectMatches(alloc, "[a-]", "-", true);
    try expectMatches(alloc, "\\d+", "abc123", true);
    try expectMatches(alloc, "\\d+", "abc", false);
    try expectMatches(alloc, "\\w\\s\\W", "a !", true);
    try expectMatches(alloc, "a\\.b", "a.b", true);
    try expectMatches(alloc, "a\\.b", "axb", false);
    try expectMatches(alloc, "a\\{2\\}", "a{2}", true);
}

test "escaped punctuation is literal, and a letter, digit, or brace that is not escaped as a class is invalid" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "a\\|b", "a|b", true);
    try expectMatches(alloc, "a\\(b\\)", "a(b)", true);
    try expectMatches(alloc, "a\\\\b", "a\\b", true);
    try expectMatches(alloc, "a\\/b", "a/b", true);
    try expectMatches(alloc, "a\\-b", "a-b", true);
    try expectMatches(alloc, "\\d+", "x42", true);
    try expectInvalid(alloc, "\\b");
    try expectInvalid(alloc, "\\B");
    try expectInvalid(alloc, "\\n");
    try expectInvalid(alloc, "\\t");
    try expectInvalid(alloc, "\\1");
    try expectInvalid(alloc, "a{2}");
    try expectInvalid(alloc, "a{");
    try expectInvalid(alloc, "}");
    try expectInvalid(alloc, "[\\b]");
}

test "an invalid pattern is rejected" {
    const alloc = std.testing.allocator;
    try expectInvalid(alloc, "(");
    try expectInvalid(alloc, ")");
    try expectInvalid(alloc, "(a");
    try expectInvalid(alloc, "[a");
    try expectInvalid(alloc, "*a");
    try expectInvalid(alloc, "a|*");
    try expectInvalid(alloc, "a**");
    try expectInvalid(alloc, "a+*");
    try expectInvalid(alloc, "\\");
    try expectInvalid(alloc, "[z-a]");
    try expectInvalid(alloc, "(?=a)");
}

test "group nesting is capped" {
    const alloc = std.testing.allocator;

    var deep: [67]u8 = undefined;
    @memset(deep[0..33], '(');
    deep[33] = 'a';
    @memset(deep[34..], ')');
    try expectInvalid(alloc, &deep);

    var allowed: [65]u8 = undefined;
    @memset(allowed[0..32], '(');
    allowed[32] = 'a';
    @memset(allowed[33..], ')');
    var matcher = try compile(alloc, &allowed);
    defer matcher.deinit(alloc);
    try std.testing.expect(matcher.matches("a"));
}

test "a pattern longer than the matcher limit is rejected" {
    const alloc = std.testing.allocator;
    const long = try alloc.alloc(u8, limits.matcher_bytes + 1);
    defer alloc.free(long);
    @memset(long, 'a');

    if (compile(alloc, long)) |value| {
        var matcher = value;
        matcher.deinit(alloc);
        return error.ExpectedMatcherTooLong;
    } else |err| {
        try std.testing.expect(err == error.MatcherTooLong);
    }
}

test "a star of a star does not blow up" {
    const alloc = std.testing.allocator;
    const value = try alloc.alloc(u8, 4000);
    defer alloc.free(value);
    @memset(value, 'a');

    var matcher = try compile(alloc, "(a*)*b");
    defer matcher.deinit(alloc);
    try std.testing.expect(!matcher.matches(value));
}

test "tool names match through their Claude Code names" {
    const alloc = std.testing.allocator;
    try expectTool(alloc, "Bash", "shell", true);
    try expectTool(alloc, "Edit|Write", "edit_file", true);
    try expectTool(alloc, "Edit|Write", "write_file", true);
    try expectTool(alloc, "MultiEdit", "edit_file", true);
    try expectTool(alloc, "shell", "shell", true);
    try expectTool(alloc, "mcp__.*", "mcp__server__tool", true);
    try expectTool(alloc, "Task", "subagent", true);
    try expectTool(alloc, "Agent", "subagent", true);
    try expectTool(alloc, "Bash", "read_file", false);
}

test "the Claude Code names of a tool" {
    try std.testing.expectEqual(@as(usize, 0), claudeNames("unknown").len);
    try std.testing.expectEqual(@as(usize, 2), claudeNames("edit_file").len);
}

test "a name list stays whole-name in hooks while the shared regex engine searches substrings" {
    const alloc = std.testing.allocator;
    try expectMatches(alloc, "a|b", "a", true);
    try expectMatches(alloc, "a|b", "b", true);
    try expectMatches(alloc, "a|b", "xax", false);
    try expectMatches(alloc, "a|b", "ab", false);

    var re = try regex.compile(alloc, "a|b");
    defer re.deinit(alloc);
    try std.testing.expect(re.matches("a"));
    try std.testing.expect(re.matches("b"));
    try std.testing.expect(re.matches("xax"));
    try std.testing.expect(re.matches("ab"));
    try std.testing.expect(!re.matches("xyz"));
}

test "NUL bytes and empty regex alternation branches are rejected" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "\x00",
        "Edit\x00Write",
        "my-tool\x00",
        "a\x00|b",
        "my-tool|",
        "|my-tool",
        "Edit||my-tool",
        "(a|)",
        "(|a)",
        "(?:|a)",
        "(?:a|)",
        "(a||b)",
        "(|)",
        "((a|)|b)",
        "()",
        "(?:)",
        "()|a",
        "(?:)|a",
        "a|()",
        "a|(?:)|b",
        "((()))|a",
        "a\\\\|",
    }) |pattern| {
        try expectInvalid(alloc, pattern);
    }

    // Escaped pipes and pipes inside character classes remain valid.
    try expectMatches(alloc, "a\\|", "a|", true);
    try expectMatches(alloc, "\\|a", "|a", true);
    try expectMatches(alloc, "[|]", "|", true);
    try expectMatches(alloc, "[a|]", "|", true);
    try expectMatches(alloc, "[\\]|]|a", "]", true);
    try expectMatches(alloc, "[\\]|]|a", "a", true);
    try expectMatches(alloc, "(?:a|b)", "b", true);
}

test "spellsExact accepts name lists and byte-equal plain alternatives, not anchored regexes" {
    const alloc = std.testing.allocator;
    const Case = struct { pattern: []const u8, value: []const u8, want: bool };
    for ([_]Case{
        .{ .pattern = "", .value = "Edit", .want = false },
        .{ .pattern = "*", .value = "Edit", .want = false },
        .{ .pattern = "Edit|Write", .value = "Edit", .want = true },
        .{ .pattern = "mcp_my-srv_tool_0123456789abcdef", .value = "mcp_my-srv_tool_0123456789abcdef", .want = true },
        .{ .pattern = "mcp_my-srv_tool_0123456789abcdef", .value = "xmcp_my-srv_tool_0123456789abcdefx", .want = false },
        .{ .pattern = "Read|mcp_my-srv_tool", .value = "mcp_my-srv_tool", .want = true },
        .{ .pattern = "mcp_.*|my-tool", .value = "my-tool", .want = true },
        .{ .pattern = "mcp_.*|my-tool", .value = "mcp_other", .want = false },
        .{ .pattern = "^mcp_my-srv_tool$", .value = "mcp_my-srv_tool", .want = false },
        .{ .pattern = "(my-tool)", .value = "my-tool", .want = false },
    }) |case| {
        var matcher = try compile(alloc, case.pattern);
        defer matcher.deinit(alloc);
        try std.testing.expectEqual(case.want, matcher.spellsExact(case.value));
    }
}
