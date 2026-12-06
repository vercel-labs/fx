const std = @import("std");
const command_lex = @import("command_lex.zig");

const Allocator = std.mem.Allocator;

/// A compound command split into its list segments so each segment can carry
/// its own permission answer. `ls a && grep b` is two segments: `ls a` and
/// `grep b`. Redirections stay inside the segment they write to, so a
/// segment's text is exactly what a permission rule matches.
///
/// A command whose shape splitting cannot model (a loop, a subshell, a
/// `case`) comes back with `complete == false` and no segments; the caller
/// then resolves the whole command as one target, the way it does today.
pub const CompoundCommand = struct {
    /// The segment texts, in source order. Each is trimmed of surrounding
    /// whitespace; each still carries its own redirections and environment
    /// prefixes.
    segments: []const []const u8 = &.{},
    /// When true, `segments` covers the whole command. When false, the
    /// command has a shape segment splitting cannot model and `segments` is
    /// empty.
    complete: bool = false,

    /// The byte range each segment occupies in the command `split` was given,
    /// with surrounding whitespace left out. A renderer that styles one segment
    /// differently from the next uses these offsets; they line up with
    /// `segments` one for one.
    spans: []const ByteSpan = &.{},

    /// The caller owns `segments` through the arena that produced it; nothing
    /// here frees memory.
    pub fn isEmpty(self: CompoundCommand) bool {
        return self.segments.len == 0;
    }
};

/// A half-open byte range in a command, as the caller passed it to `split`.
pub const ByteSpan = struct {
    start: usize,
    end: usize,

    pub fn len(self: ByteSpan) usize {
        return self.end - self.start;
    }
};

/// One segment's permission answer for a compound command.
pub const SegmentDecision = struct {
    /// The segment text, as `CompoundCommand.segments` spells it.
    text: []const u8,
    /// How the segment resolved.
    resolution: Resolution,
    /// Whether the segment writes to disk (a `>`/`>>` redirection or a
    /// mutating command name). Presentation and review read this; it never
    /// widens a decision.
    mutates_disk: bool = false,
};

pub const Resolution = enum {
    /// A configured rule allowed it.
    rule_allow,
    /// A remembered session grant allowed it.
    session_grant,
    /// The configured reviewer allowed it.
    reviewer_allow,
    /// The person allowed it in a prompt.
    user_allow,
    /// A configured rule denied it, or the person denied it.
    denied,
    /// Nothing resolved it yet: prompt the person or send it to the reviewer.
    unresolved,
};

const Segment = struct {
    text: []const u8,
    /// The operator that follows this segment in the source, or null for the
    /// last segment. Kept so a later joiner can rebuild the command.
    operator: ?[]const u8 = null,
    /// The range this segment's text occupies in the source command.
    span: ByteSpan = .{ .start = 0, .end = 0 },
};

/// Split `command` into its top-level list segments. A command with no list
/// operator is one segment. The result is arena-allocated and owned by the
/// arena.
pub fn split(allocator: Allocator, command: []const u8) !CompoundCommand {
    var segments: std.ArrayList(Segment) = .empty;
    errdefer segments.deinit(allocator);

    var iter = TokenIterator{ .command = command };
    var current: std.ArrayList(u8) = .empty;
    defer current.deinit(allocator);
    var in_word = false;
    var operator: ?[]const u8 = null;
    var segment_start: ?usize = null;
    var segment_end: usize = 0;
    while (try iter.next()) |token| {
        switch (token.kind) {
            .word, .quote, .assignment, .substitution => {
                if (token.kind == .word and isReservedWord(token.text)) {
                    // A loop, `case`, or conditional is a shape splitting
                    // cannot model; hand the whole command back unsplittable.
                    segments.deinit(allocator);
                    return .{ .complete = false };
                }
                if (token.has_leading_space and current.items.len > 0 and current.items[current.items.len - 1] != ' ') {
                    try current.appendSlice(allocator, " ");
                }
                if (segment_start == null) segment_start = token.start;
                segment_end = token.start + token.text.len;
                try current.appendSlice(allocator, token.text);
            },
            .list_operator, .pipe_operator => {
                try flushSegment(
                    allocator,
                    &segments,
                    current.items,
                    operator,
                    command,
                    segment_start,
                    segment_end,
                );
                current.clearRetainingCapacity();
                in_word = false;
                operator = token.text;
                segment_start = null;
                segment_end = 0;
            },
            .redirection => {
                if (!in_word) {
                    in_word = true;
                    if (token.has_leading_space) try current.appendSlice(allocator, " ");
                }
                if (segment_start == null) segment_start = token.start;
                segment_end = token.start + token.text.len;
                try current.appendSlice(allocator, token.text);
            },
            .control_operator => {
                // A loop, subshell, or brace group is a shape splitting cannot
                // model; hand the whole command back unsplittable.
                segments.deinit(allocator);
                return .{ .complete = false };
            },
        }
    }
    try flushSegment(
        allocator,
        &segments,
        current.items,
        operator,
        command,
        segment_start,
        segment_end,
    );

    if (segments.items.len == 0) return .{ .complete = true };
    const texts = try allocator.alloc([]const u8, segments.items.len);
    const spans = try allocator.alloc(ByteSpan, segments.items.len);
    for (segments.items, texts, spans) |segment, *text_slot, *span_slot| {
        text_slot.* = segment.text;
        span_slot.* = segment.span;
    }
    return .{ .segments = texts, .spans = spans, .complete = true };
}

fn flushSegment(
    allocator: Allocator,
    segments: *std.ArrayList(Segment),
    text: []const u8,
    operator: ?[]const u8,
    command: []const u8,
    segment_start: ?usize,
    segment_end: usize,
) !void {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return;
    // Copy: the caller's buffer is reused for the next segment.
    try segments.append(allocator, .{
        .text = try allocator.dupe(u8, trimmed),
        .operator = operator,
        .span = segmentSpan(command, segment_start, segment_end, trimmed),
    });
}

/// The range in `command` where `trimmed` sits, so a renderer can style the
/// segment's own bytes. The rebuilt text usually matches the source range
/// exactly; when separators (tabs, newlines, runs of spaces) do not
/// round-trip, the text is located by search instead, and a span that cannot
/// be located comes back empty so the renderer leaves those bytes alone.
fn segmentSpan(
    command: []const u8,
    segment_start: ?usize,
    segment_end: usize,
    trimmed: []const u8,
) ByteSpan {
    const start = segment_start orelse return .{ .start = 0, .end = 0 };
    if (std.mem.eql(u8, command[start..segment_end], trimmed)) {
        return .{ .start = start, .end = segment_end };
    }
    if (std.mem.find(u8, command[start..], trimmed)) |offset| {
        return .{ .start = start + offset, .end = start + offset + trimmed.len };
    }
    return .{ .start = 0, .end = 0 };
}

pub const TokenType = enum {
    word,
    quote,
    assignment,
    substitution,
    list_operator,
    pipe_operator,
    redirection,
    control_operator,
};

pub const Token = struct {
    kind: TokenType,
    text: []const u8,
    has_leading_space: bool = false,
    /// The offset of `text` in the command the iterator walks.
    start: usize = 0,
};

/// A tiny tokenizer over one shell command. It never validates shell grammar;
/// it only finds where segments end and flags shapes splitting cannot model.
/// `command_lex` owns the real grammar for classification; this one exists so
/// segment splitting stays free of the classification pipeline.
const TokenIterator = struct {
    command: []const u8,
    index: usize = 0,

    fn next(self: *TokenIterator) !?Token {
        while (self.index < self.command.len and isSpace(self.command[self.index])) self.index += 1;
        if (self.index >= self.command.len) return null;
        const had_space = self.index > 0 and self.command[self.index - 1] == ' ';
        const start = self.index;
        const char = self.command[self.index];
        switch (char) {
            ';' => {
                self.index += 1;
                if (self.index < self.command.len and self.command[self.index] == ';') {
                    self.index += 1;
                    return .{ .kind = .list_operator, .text = ";;", .has_leading_space = had_space, .start = start };
                }
                return .{ .kind = .list_operator, .text = ";", .has_leading_space = had_space, .start = start };
            },
            '&' => {
                if (self.index + 1 < self.command.len and self.command[self.index + 1] == '&') {
                    self.index += 2;
                    return .{ .kind = .list_operator, .text = "&&", .has_leading_space = had_space, .start = start };
                }
                self.index += 1;
                return .{ .kind = .pipe_operator, .text = "&", .has_leading_space = had_space, .start = start };
            },
            '|' => {
                if (self.index + 1 < self.command.len and self.command[self.index + 1] == '|') {
                    self.index += 2;
                    return .{ .kind = .list_operator, .text = "||", .has_leading_space = had_space, .start = start };
                }
                self.index += 1;
                return .{ .kind = .pipe_operator, .text = "|", .has_leading_space = had_space, .start = start };
            },
            '>', '<' => {
                self.index += 1;
                if (self.index < self.command.len and
                    (self.command[self.index] == '>' or self.command[self.index] == '|'))
                {
                    self.index += 1;
                }
                return .{ .kind = .redirection, .text = self.command[start..self.index], .has_leading_space = had_space, .start = start };
            },
            '(', '{' => {
                self.index += 1;
                return .{ .kind = .control_operator, .text = self.command[start..self.index], .has_leading_space = had_space, .start = start };
            },
            else => {
                while (self.index < self.command.len and !isDelimiter(self.command[self.index])) : (self.index += 1) {}
                const text = self.command[start..self.index];
                return .{ .kind = wordKind(text), .text = text, .has_leading_space = had_space, .start = start };
            },
        }
    }
};

fn wordKind(text: []const u8) TokenType {
    if (text.len == 0) return .word;
    if (text[0] == '$' or text[0] == '`') return .substitution;
    // Only a word whose leading name is a valid identifier is an assignment;
    // `grep foo=bar` is a plain argument.
    if (isIdentifierPrefix(text)) return .assignment;
    return .word;
}

fn isIdentifierPrefix(text: []const u8) bool {
    const end = std.mem.findScalar(u8, text, '=') orelse return false;
    if (end == 0) return false;
    if (!std.ascii.isAlphabetic(text[0]) and text[0] != '_') return false;
    for (text[1..end]) |char| {
        if (!std.ascii.isAlphanumeric(char) and char != '_') return false;
    }
    return true;
}

fn isSpace(char: u8) bool {
    return char == ' ' or char == '\t' or char == '\n';
}

/// Whether `word` is a shell reserved word that opens a shape segment
/// splitting cannot model: a loop, `case`, or conditional. These words only
/// ever appear as the whole word at a command position, so matching the text
/// is enough; a quoted or suffixed word never reaches this check as `.word`.
fn isReservedWord(word: []const u8) bool {
    const reserved = [_][]const u8{
        "for",  "while",    "until", "case", "select", "if",
        "then", "elif",     "else",  "fi",   "do",     "done",
        "esac", "function",
    };
    for (reserved) |candidate| {
        if (std.mem.eql(u8, word, candidate)) return true;
    }
    return false;
}

fn isDelimiter(char: u8) bool {
    return isSpace(char) or char == ';' or char == '&' or char == '|' or
        char == '>' or char == '<' or char == '(' or char == ')' or char == '{' or char == '}';
}

/// The rule pattern for a segment: the segment text with its leading
/// environment assignments removed, matching how `command_environment`
/// presents a command for a rule.
pub fn rulePatternForSegment(allocator: Allocator, segment: []const u8) ![]const u8 {
    var iter = TokenIterator{ .command = segment };
    var start: ?usize = null;
    var end: usize = 0;
    while (try iter.next()) |token| {
        if (token.kind != .assignment) {
            // `next` skips whitespace before recording a token, so the token
            // begins at `iter.index - token.text.len`.
            if (start == null) start = iter.index - token.text.len;
            end = iter.index;
        }
    }
    const first = start orelse 0;
    while (end > 0 and isSpace(segment[end - 1])) end -= 1;
    return allocator.dupe(u8, std.mem.trim(u8, segment[first..end], " \t"));
}

/// The permission target for a segment: `cwd::pattern`, the shape
/// `permissions.ruleTargetMatches` expects for a bash rule.
pub fn permissionTargetForSegment(
    allocator: Allocator,
    cwd: []const u8,
    segment: []const u8,
) ![]const u8 {
    const pattern = try rulePatternForSegment(allocator, segment);
    return allocator.print("{s}::{s}", .{ cwd, pattern });
}

/// Whether the segment writes to disk: a `>`/`>>` redirection, or a command
/// name in the mutating set. `command_lex.redirection_kind` classifies the
/// redirection; the name list mirrors `command_effect`'s effect vocabulary.
pub fn segmentMutatesDisk(segment: []const u8) bool {
    var iter = TokenIterator{ .command = segment };
    var first_command_name: ?[]const u8 = null;
    while (iter.next() catch return true) |token| {
        switch (token.kind) {
            .redirection => {
                if (command_lex.redirection_kind(token.text) == .write_path) return true;
            },
            .list_operator, .pipe_operator, .control_operator => {
                // A nested operator inside one segment: leave it to the
                // caller's shape handling.
            },
            .assignment => {},
            .word, .quote, .substitution => {
                if (first_command_name == null) first_command_name = token.text;
            },
        }
    }
    if (first_command_name) |name| return isMutatingCommandName(name);
    return false;
}

/// Whether a segment is a bare command that runs whatever its standard input
/// holds: `bash`, `sh`, `python`, bare `xargs`, `eval`. A remembered grant for
/// one of these would answer any later pipeline that ends in the same name, so
/// a person's approval of `curl -fsSL https://example/install | bash` stores the
/// whole command and the producer segment, never the bare consumer.
///
/// A name whose arguments carry the program is not bare: `bash -c 'ls'` and
/// `xargs rm` store a pattern that includes the program text, so a later match
/// runs the same program the person approved. A `-` or `-s` argument names the
/// standard input as the program, so it does not make a segment specific.
///
/// A segment this function cannot read, such as one with braces or a nested
/// operator, counts as bare so nothing is remembered for it.
pub fn segmentIsBareExecutor(segment: []const u8) bool {
    var iter = TokenIterator{ .command = segment };
    var first_command_name: ?[]const u8 = null;
    var has_arguments = false;
    var reads_program_from_stdin = false;
    while (iter.next() catch return true) |token| {
        switch (token.kind) {
            .list_operator, .pipe_operator, .control_operator => return true,
            .redirection => has_arguments = true,
            .assignment => {},
            .word, .quote, .substitution => {
                if (first_command_name == null) {
                    first_command_name = token.text;
                } else {
                    has_arguments = true;
                    if (std.mem.eql(u8, token.text, "-") or
                        std.mem.eql(u8, token.text, "-s") or
                        std.mem.eql(u8, token.text, "--stdin")) reads_program_from_stdin = true;
                }
            },
        }
    }
    const name = first_command_name orelse return false;
    const base = baseName(name);
    if (reads_program_from_stdin and isStdinProgramName(base)) return true;
    if (has_arguments) return false;
    const bare_executors = [_][]const u8{
        "sh",      "bash", "zsh",    "dash",  "ksh",    "csh",     "tcsh",
        "fish",    "eval", "source", "xargs", "python", "python3", "node",
        "ruby",    "perl", "php",    "lua",   "awk",    "dc",      "openssl",
        "sqlite3", "psql", "mysql",
    };
    for (bare_executors) |candidate| {
        if (std.mem.eql(u8, base, candidate)) return true;
    }
    return false;
}

/// Whether a program takes the program to run from its standard input when
/// given `-` or `-s`. `grep -` reads data, so it is not one of them.
fn isStdinProgramName(name: []const u8) bool {
    const stdin_programs = [_][]const u8{
        "sh",   "bash",   "zsh",     "dash", "ksh",  "csh",  "tcsh",
        "fish", "python", "python3", "node", "ruby", "perl", "php",
        "lua",
    };
    for (stdin_programs) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn isMutatingCommandName(name: []const u8) bool {
    const base = baseName(name);
    const mutating = [_][]const u8{
        "tee",       "cp",       "mv",    "rm",      "rmdir",     "mkdir",
        "touch",     "chmod",    "chown", "chgrp",   "ln",        "dd",
        "truncate",  "install",  "sed",   "awk",     "perl",      "python",
        "python3",   "node",     "ruby",  "curl",    "wget",      "tar",
        "gzip",      "gunzip",   "zip",   "unzip",   "rsync",     "scp",
        "sftp",      "kill",     "pkill", "killall", "systemctl", "service",
        "launchctl", "defaults", "apt",   "apt-get", "yum",       "dnf",
        "pacman",    "brew",     "pip",   "pip3",    "npm",       "yarn",
        "pnpm",      "bun",      "cargo", "make",    "cmake",     "git",
    };
    for (mutating) |candidate| {
        if (std.mem.eql(u8, base, candidate)) return true;
    }
    return false;
}

fn baseName(name: []const u8) []const u8 {
    if (std.mem.findLast(u8, name, "/")) |position| return name[position + 1 ..];
    return name;
}

test "split separates list and pipe operators into segments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const and_result = try split(arena, "ls a && grep b");
    try std.testing.expect(and_result.complete);
    try std.testing.expectEqual(@as(usize, 2), and_result.segments.len);
    try std.testing.expectEqualStrings("ls a", and_result.segments[0]);
    try std.testing.expectEqualStrings("grep b", and_result.segments[1]);

    const pipe_result = try split(arena, "cat f | grep x | wc -l");
    try std.testing.expectEqual(@as(usize, 3), pipe_result.segments.len);
    try std.testing.expectEqualStrings("cat f", pipe_result.segments[0]);
    try std.testing.expectEqualStrings("grep x", pipe_result.segments[1]);
    try std.testing.expectEqualStrings("wc -l", pipe_result.segments[2]);

    const semicolon = try split(arena, "cd /tmp; ls; pwd");
    try std.testing.expectEqual(@as(usize, 3), semicolon.segments.len);

    const or_chain = try split(arena, "grep a || echo b");
    try std.testing.expectEqual(@as(usize, 2), or_chain.segments.len);
}

test "split keeps redirections inside their segment" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try split(arena, "echo hi > out.txt && cat out.txt");
    try std.testing.expectEqual(@as(usize, 2), result.segments.len);
    try std.testing.expectEqualStrings("echo hi > out.txt", result.segments[0]);
    try std.testing.expectEqualStrings("cat out.txt", result.segments[1]);
}

test "split hands loops and subshells back unsplittable" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expect(!(try split(arena, "for i in 1 2; do echo $i; done")).complete);
    try std.testing.expect(!(try split(arena, "(ls a; ls b)")).complete);
    try std.testing.expect((try split(arena, "ls a")).complete);
}

test "split reports each segment's source span" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const command = "ls a && grep b > out.txt";
    const result = try split(arena, command);
    try std.testing.expect(result.complete);
    try std.testing.expectEqual(result.segments.len, result.spans.len);
    for (result.segments, result.spans) |segment, span| {
        try std.testing.expectEqualStrings(segment, command[span.start..span.end]);
    }
    try std.testing.expectEqual(@as(usize, 0), result.spans[0].start);
    try std.testing.expectEqual(@as(usize, "ls a".len), result.spans[0].end);
    try std.testing.expectEqual(
        @as(usize, command.len - "grep b > out.txt".len),
        result.spans[1].start,
    );
    try std.testing.expectEqual(command.len, result.spans[1].end);

    // Tabs and newlines between segments do not round-trip through the
    // rebuilt text, so the span is located by search and still matches.
    const tabbed = "ls a\t&&\n grep b";
    const tabbed_result = try split(arena, tabbed);
    try std.testing.expect(tabbed_result.complete);
    for (tabbed_result.segments, tabbed_result.spans) |segment, span| {
        try std.testing.expectEqualStrings(segment, tabbed[span.start..span.end]);
    }
}

test "rulePatternForSegment strips leading assignments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("grep foo", try rulePatternForSegment(arena, "LC_ALL=C grep foo"));
    try std.testing.expectEqualStrings("ls -la", try rulePatternForSegment(arena, "ls -la"));
    try std.testing.expectEqualStrings("echo x", try rulePatternForSegment(arena, " echo x "));
}

test "segmentIsBareExecutor finds commands that run their own input" {
    try std.testing.expect(segmentIsBareExecutor("bash"));
    try std.testing.expect(segmentIsBareExecutor("sh"));
    try std.testing.expect(segmentIsBareExecutor("/bin/bash"));
    try std.testing.expect(segmentIsBareExecutor("xargs"));
    try std.testing.expect(segmentIsBareExecutor("python3"));
    // An argument naming a program or a file makes the stored pattern carry
    // that program, so a later match runs what the person approved.
    try std.testing.expect(!segmentIsBareExecutor("bash -c 'ls'"));
    try std.testing.expect(!segmentIsBareExecutor("xargs rm"));
    try std.testing.expect(!segmentIsBareExecutor("bash script.sh"));
    // A redirection counts as an argument, and it is the file that runs.
    try std.testing.expect(!segmentIsBareExecutor("bash < script.sh"));
    // An unterminated quote is an argument, not a lex error.
    try std.testing.expect(!segmentIsBareExecutor("bash 'unbalanced"));
    // Ordinary commands are not executors, even reading stdin.
    try std.testing.expect(!segmentIsBareExecutor("ls -la"));
    try std.testing.expect(!segmentIsBareExecutor("printf seg-one"));
    try std.testing.expect(!segmentIsBareExecutor("cat out.txt"));
    try std.testing.expect(!segmentIsBareExecutor("grep -"));
    try std.testing.expect(!segmentIsBareExecutor("cat -"));
}

test "segmentIsBareExecutor counts an argument that names stdin as the program" {
    // `python3 -` and `bash -s` run whatever the segment before them pipes in,
    // so an argument does not always make a segment specific.
    try std.testing.expect(segmentIsBareExecutor("python3 -"));
    try std.testing.expect(segmentIsBareExecutor("bash -s"));
    try std.testing.expect(segmentIsBareExecutor("node -"));
}

test "segmentIsBareExecutor fails closed on a shape it cannot read" {
    // The word lexer treats a brace, a parenthesis, and an interpolated quote
    // as operators, so these segments store nothing.
    try std.testing.expect(segmentIsBareExecutor("awk '{print $1}'"));
    try std.testing.expect(segmentIsBareExecutor("{ bash; }"));
    try std.testing.expect(segmentIsBareExecutor("bash (a)"));
}

test "segmentMutatesDisk sees redirections and mutating names" {
    try std.testing.expect(segmentMutatesDisk("echo hi > out.txt"));
    try std.testing.expect(segmentMutatesDisk("echo hi >> out.txt"));
    try std.testing.expect(!segmentMutatesDisk("cat out.txt"));
    try std.testing.expect(segmentMutatesDisk("rm -rf /tmp/x"));
    try std.testing.expect(!segmentMutatesDisk("ls -la"));
}
