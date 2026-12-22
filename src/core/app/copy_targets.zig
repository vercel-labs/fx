const std = @import("std");
const block = @import("../agent/presentation/block_parse.zig");
const text_util = @import("../agent/presentation/text_util.zig");
const ansi = @import("../agent/presentation/ansi.zig");
const collections = @import("../shared/collections.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const command_lex = @import("../shell_command/command_lex.zig");

pub const Target = struct {
    name: []const u8,
    text: []const u8,
    preview: []const u8 = "",
};

const max_name_len = 48;
// Reserve one extra byte for a trailing underscore removed after truncation.
const suffix_group_len = max_name_len - 1 - 20 - 1;

const Kind = enum { all, code, cmd, paragraph, table, quote, list, heading, footnote, definition, thematic_break };

const Names = struct {
    used: collections.StringArrayMap(void) = .empty,
    next_suffix: collections.StringArrayMap(usize) = .empty,
    /// The most targets to keep; `collect` sets `max_targets`.
    limit: usize = std.math.maxInt(usize),
    picker_paragraph_count: ?usize = null,
};

/// The caller owns the returned slice, names, and text until `free`.
/// Replies are supplied newest first; the caller selects at most three.
/// Candidate names are ASCII, at most 48 bytes, and unique within this result.
/// At most `max_targets` targets come back, the newest reply's first.
/// Unclosed fences run to the end of their container. Tables require pipe rows.
pub fn collect(alloc: std.mem.Allocator, replies: []const []const u8) ![]Target {
    return collectWith(alloc, replies, .{ .limit = max_targets });
}

/// Display rows share the legacy parser and row order but do not retain clipboard bytes.
pub fn collectPickerRows(alloc: std.mem.Allocator, reply: []const u8) ![]Target {
    return collectWith(alloc, &.{reply}, .{ .limit = max_targets, .picker_paragraph_count = 0 });
}

fn collectWith(alloc: std.mem.Allocator, replies: []const []const u8, options: Names) ![]Target {
    var targets: std.ArrayList(Target) = .empty;
    errdefer {
        for (targets.items) |target| {
            alloc.free(target.name);
            alloc.free(target.text);
            alloc.free(target.preview);
        }
        targets.deinit(alloc);
    }
    var names = options;
    defer names.used.deinit(alloc);
    defer names.next_suffix.deinit(alloc);
    try add(alloc, &targets, &names, .all, "", if (replies.len == 0) "" else replies[0]);

    for (replies) |reply| try scan(alloc, &targets, &names, reply, 0);
    if (targets.items.len == max_targets) debug_trace.logf("input", "copy targets reached cap={d}; later blocks are not offered", .{max_targets});
    return targets.toOwnedSlice(alloc);
}

const max_nesting = 16;
/// The most targets `/copy` offers from its replies, so the picker's lists have a cap (RULES.md R3.7).
const max_targets = 1000;

fn scan(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, reply: []const u8, depth: usize) anyerror!void {
    var pos: usize = 0;
    var previous_blank = true;
    while (pos < reply.len and targets.items.len < names.limit) {
        const start = pos;
        const line = nextLine(reply, &pos);
        const was_blank = previous_blank;
        previous_blank = text_util.isBlankMarkdownLine(line);
        if (previous_blank) continue;

        // Match the renderer's treatment of indented code after a blank line.
        const list_item = listContent(line);
        if (was_blank and block.hasIndentedCodePrefix(line) and
            (list_item == null or std.mem.startsWith(u8, text_util.leftTrim(line), "+ ")))
        {
            // Blank lines join the block only when more code follows them.
            var label = firstContent(line);
            var code_end = pos;
            while (pos < reply.len) {
                var next = pos;
                const code_line = nextLine(reply, &next);
                const blank = text_util.isBlankMarkdownLine(code_line);
                if (!blank and !block.hasIndentedCodePrefix(code_line)) break;
                pos = next;
                if (blank) continue;
                if (label.len == 0) label = firstContent(code_line);
                code_end = pos;
            }
            pos = code_end;
            const code = try deindent(alloc, reply[start..code_end], 0, true);
            defer alloc.free(code);
            try add(alloc, targets, names, .code, label, code);
            continue;
        }
        if (block.parseFootnoteDefinition(line)) |footnote| {
            while (pos < reply.len) {
                var next = pos;
                if (block.footnoteContinuationBody(nextLine(reply, &next)) == null) break;
                pos = next;
            }
            if (depth == 0) try add(alloc, targets, names, .footnote, footnote.label, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapFootnote(alloc, reply[start..pos]);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.parseCodeFence(line)) |fence| {
            const content_start = pos;
            var content_end = reply.len;
            while (pos < reply.len) {
                const closing_start = pos;
                if (block.closesCodeFence(nextLine(reply, &pos), fence)) {
                    content_end = closing_start;
                    break;
                }
            }
            const code = try deindent(alloc, reply[content_start..content_end], fence.indent, false);
            defer alloc.free(code);
            try addCode(alloc, targets, names, block.codeFenceLanguage(line), code);
            previous_blank = false;
            continue;
        }
        if (block.parseBlockquote(line)) |quote| {
            var label = firstContent(quote.content);
            var state: QuoteState = .{};
            state.advance(quote.content);
            while (pos < reply.len) {
                var next = pos;
                const quote_line = nextLine(reply, &next);
                if (block.parseBlockquote(quote_line)) |parsed| {
                    if (label.len == 0) label = firstContent(parsed.content);
                    state.advance(parsed.content);
                } else if (!state.lazy or !block.isLazyBlockquoteContinuation(quote_line)) {
                    break;
                } else if (label.len == 0) {
                    label = firstContent(quote_line);
                }
                pos = next;
            }
            if (depth == 0) try add(alloc, targets, names, .quote, label, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapQuote(alloc, reply[start..pos]);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.isPipeLine(line) and !listOwnsPipe(line, reply, pos)) {
            const pipe = pipeBlock(reply, line, pos);
            pos = pipe.end;
            if (pipe.is_table or depth == 0) try add(alloc, targets, names, if (pipe.is_table) .table else .paragraph, line, reply[start..pos]);
            continue;
        }
        if (block.isHorizontalRule(line)) {
            if (depth == 0) try add(alloc, targets, names, .thematic_break, "", reply[start..pos]);
            continue;
        }
        if (list_item) |content| {
            const Level = struct { indent: usize, column: usize };
            const base_indent = indentation(line);
            var levels: std.ArrayList(Level) = .empty;
            defer levels.deinit(alloc);
            try levels.append(alloc, .{ .indent = base_indent, .column = listContentColumn(line).? });
            var fence: ?block.CodeFence = block.parseCodeFence(content);
            while (pos < reply.len) {
                var next = pos;
                var item_start = pos;
                var item_line = nextLine(reply, &next);
                var had_blank = false;
                while (text_util.isBlankMarkdownLine(item_line) and next < reply.len) {
                    had_blank = true;
                    item_start = next;
                    item_line = nextLine(reply, &next);
                }
                if (text_util.isBlankMarkdownLine(item_line)) {
                    if (fence != null) pos = next;
                    break;
                }
                const indent = indentation(item_line);
                if (fence) |open| {
                    if (indent < levels.items[levels.items.len - 1].column) {
                        pos = item_start;
                        break;
                    }
                    if (block.closesCodeFence(item_line, open)) fence = null;
                } else if (listContentColumn(item_line)) |column| {
                    if (indent < base_indent) break;
                    while (levels.items.len > 0 and levels.items[levels.items.len - 1].indent >= indent) {
                        _ = levels.pop();
                    }
                    try levels.append(alloc, .{ .indent = indent, .column = column });
                    const item_content = listContent(item_line).?;
                    fence = block.parseCodeFence(item_content);
                } else {
                    while (levels.items.len > 1 and indent < levels.items[levels.items.len - 1].column and
                        indent >= levels.items[levels.items.len - 2].column)
                    {
                        _ = levels.pop();
                    }
                    if (indent >= levels.items[levels.items.len - 1].column) {
                        fence = block.parseCodeFence(item_line);
                    } else if (had_blank or startsBlock(item_line, reply, next)) {
                        break;
                    }
                }
                pos = next;
            }
            try add(alloc, targets, names, .list, content, reply[start..pos]);
            if (depth < max_nesting) {
                const inner = try unwrapList(alloc, reply[start..pos], base_indent);
                defer alloc.free(inner);
                try scan(alloc, targets, names, inner, depth + 1);
            }
            continue;
        }
        if (block.parseHeader(line)) |header| {
            try add(alloc, targets, names, .heading, header.content, reply[start..pos]);
            continue;
        }
        if (pos < reply.len and block.isSetextCandidate(line)) {
            var after_next = pos;
            const next_line = nextLine(reply, &after_next);
            if (block.parseSetextUnderline(next_line) != null) {
                pos = after_next;
                try add(alloc, targets, names, .heading, line, reply[start..pos]);
                continue;
            }
            if (block.definitionMarkerBody(next_line) != null) {
                pos = after_next;
                while (pos < reply.len) {
                    var next = pos;
                    const definition = nextLine(reply, &next);
                    if (block.isPipeLine(definition) or block.definitionMarkerBody(definition) == null) break;
                    pos = next;
                }
                if (depth == 0) try add(alloc, targets, names, .definition, line, reply[start..pos]);
                continue;
            }
        }
        while (pos < reply.len) {
            var next = pos;
            const paragraph_line = nextLine(reply, &next);
            if (text_util.isBlankMarkdownLine(paragraph_line) or startsBlock(paragraph_line, reply, next)) break;
            pos = next;
        }
        if (depth == 0) try add(alloc, targets, names, .paragraph, line, reply[start..pos]);
    }
}

pub fn free(alloc: std.mem.Allocator, targets: []Target) void {
    for (targets) |target| {
        alloc.free(target.name);
        alloc.free(target.text);
        alloc.free(target.preview);
    }
    alloc.free(targets);
}

/// Returns a borrowed payload for a typed name or an unambiguous legacy prefix.
pub fn findNamed(targets: []const Target, name: []const u8) ?[]const u8 {
    var prefix: ?[]const u8 = null;
    var ambiguous = false;
    for (targets) |target| {
        if (std.ascii.eqlIgnoreCase(target.name, name)) return target.text;
        if (std.mem.eql(u8, target.name, "all") or !std.ascii.startsWithIgnoreCase(target.name, name)) continue;
        ambiguous = ambiguous or prefix != null;
        prefix = target.text;
    }
    return if (ambiguous) null else prefix;
}

test "copy target names prefer exact matches to unique legacy prefixes" {
    const targets: []const Target = &.{
        .{ .name = "all", .text = "reply" },
        .{ .name = "cmd_g_don_t", .text = "command" },
        .{ .name = "code_another", .text = "another" },
        .{ .name = "code_a", .text = "exact" },
    };
    try std.testing.expectEqualStrings("command", findNamed(targets, "cmd_g").?);
    try std.testing.expectEqualStrings("exact", findNamed(targets, "CODE_A").?);
    try std.testing.expectEqual(@as(?[]const u8, null), findNamed(targets, "code_"));
    try std.testing.expectEqual(@as(?[]const u8, null), findNamed(targets, "a"));
}

const QuoteState = struct {
    fence: ?block.CodeFence = null,
    pipe: bool = false,
    lazy: bool = false,

    fn advance(self: *QuoteState, line: []const u8) void {
        if (self.fence) |fence| {
            if (block.closesCodeFence(line, fence)) self.fence = null;
            self.lazy = false;
            return;
        }
        if (self.pipe and block.isPipeLine(line)) {
            self.lazy = false;
            return;
        }
        self.pipe = false;
        var content = line;
        while (listContent(content)) |item| content = item;
        if (block.parseCodeFence(content)) |fence| {
            self.fence = fence;
            self.lazy = false;
        } else if (block.isPipeLine(line)) {
            self.pipe = true;
            self.lazy = false;
        } else {
            self.lazy = block.isBlockquoteParagraph(line);
        }
    }
};

fn listContent(line: []const u8) ?[]const u8 {
    const content = if (block.parseUnorderedList(line)) |item| item.content else if (block.parseOrderedList(line)) |item| item.content else return null;
    return if (block.parseTaskListItem(content)) |task| task.content else content;
}

fn listOwnsPipe(line: []const u8, reply: []const u8, after_line: usize) bool {
    const content = listContent(line) orelse return false;
    if (std.mem.startsWith(u8, text_util.leftTrim(content), "|") or
        block.parseBlockquote(content) != null or block.parseCodeFence(content) != null or
        listContent(content) != null) return true;
    if (after_line == reply.len) return false;
    var next = after_line;
    const separator = nextLine(reply, &next);
    return indentation(separator) >= listContentColumn(line).? and
        block.isPipeLine(separator) and block.isSeparatorLine(separator);
}

fn indentation(line: []const u8) usize {
    return line.len - text_util.leftTrim(line).len;
}

fn listContentColumn(line: []const u8) ?usize {
    const content = if (block.parseUnorderedList(line)) |item| item.content else if (block.parseOrderedList(line)) |item| item.content else return null;
    return @intFromPtr(content.ptr) - @intFromPtr(line.ptr);
}

fn startsBlock(line: []const u8, reply: []const u8, after_line: usize) bool {
    if (block.parseFootnoteDefinition(line) != null or block.parseCodeFence(line) != null or
        block.parseBlockquote(line) != null or block.parseHeader(line) != null or
        block.isHorizontalRule(line) or listContent(line) != null) return true;
    if (after_line == reply.len) return false;
    var next = after_line;
    const following = nextLine(reply, &next);
    if (block.isSetextCandidate(line) and
        (block.parseSetextUnderline(following) != null or block.definitionMarkerBody(following) != null)) return true;
    return block.isPipeLine(line);
}

/// The bytes around a line's content that do not count as content.
const line_space = " \t\r";

fn firstContent(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, line_space);
}

fn isShellLanguage(language: []const u8) bool {
    for ([_][]const u8{ "sh", "shell", "bash", "zsh", "fish" }) |name| {
        if (std.ascii.eqlIgnoreCase(language, name)) return true;
    }
    return false;
}

/// The first line of `content` with code in it, as written: not blank, and in
/// a shell block not a `#` comment.
fn firstCodeLine(content: []const u8, shell: bool) []const u8 {
    var pos: usize = 0;
    while (pos < content.len) {
        const line = nextLine(content, &pos);
        const code = firstContent(line);
        if (code.len == 0 or (shell and code[0] == '#')) continue;
        return line;
    }
    return "";
}

fn addCode(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, language: []const u8, content: []const u8) !void {
    if (names.picker_paragraph_count != null) {
        return addPickerRow(alloc, targets, names, .code, firstCodeLine(content, false), content, language);
    }
    const shell = isShellLanguage(language);
    const first_line = firstCodeLine(content, shell);
    // A block is a prompted transcript only when its first command shows the
    // prompt, so a later `$ ` line, such as one inside a heredoc, is just text.
    const prompted = promptCommand(first_line) != null;
    if (!shell and !(prompted and language.len == 0)) {
        try add(alloc, targets, names, .code, if (first_line.len == 0) language else first_line, content);
        return;
    }
    if (!prompted) {
        try add(alloc, targets, names, .cmd, if (first_line.len == 0) language else first_line, content);
        return;
    }
    const commands = try promptedCommands(alloc, content);
    defer alloc.free(commands);
    const label = firstCodeLine(commands, true);
    try add(alloc, targets, names, .cmd, if (label.len == 0) language else label, commands);
}

/// The text after a `$ ` prompt, or null when the line has no prompt. Both the
/// block's kind and its copied text read each line through this one function.
fn promptCommand(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, line_space);
    return if (std.mem.startsWith(u8, trimmed, "$ ")) trimmed[2..] else null;
}

/// What a person pastes into a shell from a prompted transcript: each
/// prompted command without its prompt, and each line a continued command
/// goes on to, as written. The other lines are the commands' output. The
/// caller owns the result.
fn promptedCommands(alloc: std.mem.Allocator, content: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    // The command being read while it goes on past its line.
    var command: ?ShellCommand = null;
    while (pos < content.len) {
        const start = pos;
        const line = nextLine(content, &pos);
        const kept = if (command != null) line else blk: {
            const prompted = promptCommand(line) orelse continue;
            command = .{};
            break :blk prompted;
        };
        try out.appendSlice(alloc, kept);
        try out.appendSlice(alloc, content[start + line.len .. pos]);
        if (!command.?.continuesAfter(kept)) command = null;
    }
    return out.toOwnedSlice(alloc);
}

/// One command as a POSIX shell reads it, line by line (Shell Command
/// Language 2.2, 2.3, and 2.6): the quotes and substitutions still open,
/// innermost last, and whether the next byte starts a word, since only a `#`
/// that starts a word starts a comment. Quotes nest inside `$(...)`, `${...}`,
/// and backquotes, so a `"` there does not close the `"` around them. It reads
/// no grammar: a `case` pattern without its optional `(`, such as `foo)`,
/// closes a `$(...)` early.
const ShellCommand = struct {
    const Context = enum {
        single,
        double,
        /// `$'...'`, where a backslash quotes the next byte.
        ansi_c,
        /// `` `...` ``, which ends at the next backquote a backslash does not quote.
        backquote,
        /// `$(...)`, `<(...)`, or `>(...)`: a command of its own, after which
        /// the word goes on, so a `#` right after its `)` starts no comment.
        command,
        /// A `(` inside a command: a subshell, after whose `)` a new word
        /// starts, so a `#` there starts a comment.
        subshell,
        /// A ksh pattern or a zsh glob qualifier, as in `@(a|b)` or
        /// `test(N)`: part of the word before its `(`, so a `#` in it or
        /// right after its `)` starts no comment, and a newline in it is
        /// part of the word.
        pattern,
        /// `${...}`.
        parameter,
    };
    /// Deeper than anyone writes. A deeper command ends at its line, so a
    /// hostile reply cannot make the reader keep more state.
    const max_depth = 16;
    /// Far more than the name and `=` or `+=` before an array's `(` need.
    const joined_capacity = 256;

    open: [max_depth]Context = undefined,
    depth: usize = 0,
    word_start: bool = true,
    /// Set when a line ends in `$` and a line continuation, so the first byte
    /// of the next line is the one after the `$`, as in `$\<newline>(`. Its
    /// value says whether `$'` quotes there.
    pending_dollar: ?bool = null,
    /// Set when a line ends in an unquoted `<` or `>` and a line
    /// continuation, so a `(` that starts the next line opens a process
    /// substitution, as bash reads `<\<newline>(`.
    pending_angle: bool = false,
    /// The end of the command's text as the shell reads it: the bytes read
    /// so far, without line continuations, and a newline where a line ends.
    /// The rules in `command_lex` that look back from a `(` read it, so a
    /// line continuation between `a=` or `@` and its `(` changes nothing. A
    /// NUL stands for older text that no longer fits, and no rule reads it
    /// as part of a word.
    joined: [joined_capacity]u8 = undefined,
    joined_len: usize = 0,
    /// Set while the innermost part is a `(` after a word that has read
    /// only blanks and line continuations, as in `f( `. When its `)` comes
    /// next, it is a function's empty `()`, not a pattern, so a new word
    /// starts after it. After a ksh pattern's operator, as in `@( )`, it is
    /// a pattern still.
    empty_parens: bool = false,

    /// What one byte does in the innermost open context.
    const Step = union(enum) {
        /// Part of a word, or text inside quotes.
        word,
        /// Ends a word, so a `#` after it starts a comment.
        separator,
        /// Opens a context. After `$`, the next byte is part of the opener.
        opens: Context,
        closes,
        comment,
    };

    /// Reads `line`, without its line ending, and says whether the command
    /// goes on to the next line: through a backslash right before the newline,
    /// outside single quotes and comments, or through a quote or substitution
    /// still open.
    fn continuesAfter(self: *ShellCommand, line: []const u8) bool {
        // Whether the byte before is a `<` or `>` that a command reads, so a
        // `(` right after it opens a process substitution. A line
        // continuation carries it to the next line.
        var after_angle = self.pending_angle;
        self.pending_angle = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const byte = line[i];
            const follows_angle = after_angle;
            after_angle = false;
            const innermost: ?Context = if (self.depth == 0) null else self.open[self.depth - 1];
            if (byte == '\\' and innermost != .single) {
                // The removed newline joins the next line to this word.
                if (i + 1 == line.len) {
                    self.pending_angle = follows_angle;
                    return true;
                }
                // An escaped byte after a `$`, as in `$\<newline>\(`, opens nothing.
                self.pending_dollar = null;
                self.join(line[i .. i + 2]);
                i += 1;
                self.word_start = false;
                self.empty_parens = false;
                continue;
            }
            const next: u8 = if (i + 1 < line.len) line[i + 1] else '\n';
            // The byte after a `$` that ended the line before, past its line continuation.
            const after_dollar: ?Step = if (self.pending_dollar) |ansi_c| blk: {
                self.pending_dollar = null;
                const opened = expansion(byte, ansi_c);
                break :blk if (opened == .opens) opened else null;
            } else null;
            if (byte == '$' and next == '\\' and i + 2 == line.len) self.pending_dollar = dollarQuotes(self, innermost);
            const step: Step = if (after_dollar) |opened| opened else if (innermost) |context| switch (context) {
                .single, .ansi_c => if (byte == '\'') .closes else .word,
                .backquote => if (byte == '`') .closes else .word,
                .double => switch (byte) {
                    '"' => .closes,
                    '`' => .{ .opens = .backquote },
                    '$' => expansion(next, false),
                    else => .word,
                },
                .parameter => switch (byte) {
                    '}' => .closes,
                    '"' => .{ .opens = .double },
                    '\'' => if (self.inDoubleQuotes()) .word else .{ .opens = .single },
                    '`' => .{ .opens = .backquote },
                    '$' => expansion(next, !self.inDoubleQuotes()),
                    else => .word,
                },
                .command, .subshell => switch (byte) {
                    '(' => .{ .opens = if (follows_angle) .command else if (self.opensPattern()) .pattern else .subshell },
                    ')' => .closes,
                    else => self.commandStep(byte, next),
                },
                .pattern => switch (byte) {
                    '(' => .{ .opens = if (follows_angle) .command else .pattern },
                    ')' => .closes,
                    '#' => .word,
                    else => self.commandStep(byte, next),
                },
            } else switch (byte) {
                '(' => if (follows_angle) .{ .opens = .command } else if (self.opensPattern()) .{ .opens = .pattern } else .separator,
                ')' => .separator,
                else => self.commandStep(byte, next),
            };
            // A byte other than a blank in a `( )` makes it a pattern's.
            if (byte != ' ' and byte != '\t' and step != .closes) self.empty_parens = false;
            const from = i;
            switch (step) {
                .word => self.word_start = false,
                .separator => {
                    self.word_start = true;
                    after_angle = byte == '<' or byte == '>';
                },
                .opens => |context| {
                    if (self.depth == max_depth) return false;
                    // A pattern opened here may be a function's `()`, unless
                    // a ksh pattern's operator comes before it. One opened
                    // in a pattern is a part of it.
                    self.empty_parens = context == .pattern and innermost != .pattern and !self.followsPatternOperator();
                    self.open[self.depth] = context;
                    self.depth += 1;
                    if (byte == '$') i += 1;
                    self.word_start = context == .command or context == .subshell;
                },
                .closes => {
                    self.depth -= 1;
                    // The word goes on after quotes or a part that closes in
                    // it, and a new one starts after a subshell or a
                    // function's empty `()`.
                    const closed = self.open[self.depth];
                    self.word_start = closed == .subshell or (closed == .pattern and self.empty_parens);
                    self.empty_parens = false;
                },
                // A comment ends the line. Inside `$(...)` the command goes on.
                .comment => {
                    self.join("\n");
                    return self.depth > 0;
                },
            }
            self.join(line[from .. i + 1]);
        }
        // A real newline ends the line, so a `$` that a line continuation
        // carried onto this empty line is followed by the newline and opens
        // nothing: in `$\<newline><newline>(`, the `(` is plain. A newline in
        // a `( )` makes it a pattern's.
        self.pending_dollar = null;
        self.empty_parens = false;
        self.join("\n");
        // Inside `$(...)` or a subshell in it, the newline ends the word, so a
        // `#` that starts the next line starts a comment. Inside quotes it is
        // part of the word.
        if (self.depth > 0) switch (self.open[self.depth - 1]) {
            .command, .subshell => self.word_start = true,
            else => {},
        };
        return self.depth > 0;
    }

    /// A byte where a command's words are read: at the top or inside `$(...)`.
    fn commandStep(self: *const ShellCommand, byte: u8, next: u8) Step {
        return switch (byte) {
            '\'' => .{ .opens = .single },
            '"' => .{ .opens = .double },
            '`' => .{ .opens = .backquote },
            '$' => expansion(next, true),
            '#' => if (self.word_start) .comment else .word,
            ' ', '\t', ';', '&', '|', '<', '>' => .separator,
            else => .word,
        };
    }

    /// Whether a `$` in `innermost` can open anything, and if so whether `$'`
    /// quotes there, as `expansion` reads it. Null where `$` is plain text.
    fn dollarQuotes(self: *const ShellCommand, innermost: ?Context) ?bool {
        const context = innermost orelse return true;
        return switch (context) {
            .single, .ansi_c, .backquote => null,
            .double => false,
            .parameter => !self.inDoubleQuotes(),
            .command, .subshell, .pattern => true,
        };
    }

    /// Whether a `(` read next opens a pattern: it follows a word with no
    /// blank, as in `@(a|b)`, `test(N)`, or zsh's `'a'(N)`, and opens no
    /// array, as `files=(a b)` does. A line continuation may come before
    /// it. A function's empty `()`, as in `f( )`, opens one too, and its `)`
    /// tells the two apart (`empty_parens`).
    fn opensPattern(self: *const ShellCommand) bool {
        return !self.word_start and !command_lex.opensArrayAt(self.joined[0..self.joined_len], self.joined_len);
    }

    /// Whether the byte read last is a ksh pattern's operator that no `\`
    /// quotes, so a `(` next opens a pattern even when only blanks or
    /// nothing come before its `)`, as bash with extglob reads `@( )` and
    /// `*()`. `joined` keeps each `\` and the byte it quotes.
    fn followsPatternOperator(self: *const ShellCommand) bool {
        return command_lex.followsPatternOperator(self.joined[0..self.joined_len], self.joined_len);
    }

    /// Adds `bytes` to the end of `joined`. When it is full, the older half
    /// goes, and a NUL takes its place.
    fn join(self: *ShellCommand, bytes: []const u8) void {
        for (bytes) |byte| {
            if (self.joined_len == joined_capacity) {
                // A run of `\` that the cut splits keeps its parity: when an
                // odd number of them would go, one more stays, so the byte
                // after the run reads as quoted or not as before, as
                // `followsPatternOperator` reads it.
                var start: usize = joined_capacity - joined_capacity / 2;
                var backslashes: usize = 0;
                while (backslashes < start and self.joined[start - 1 - backslashes] == '\\') backslashes += 1;
                if (backslashes % 2 == 1) start -= 1;
                const keep = joined_capacity - start;
                @memmove(self.joined[1 .. keep + 1], self.joined[start..]);
                self.joined[0] = 0;
                self.joined_len = keep + 1;
            }
            self.joined[self.joined_len] = byte;
            self.joined_len += 1;
        }
    }

    /// What `$` opens with the byte after it. `$'` quotes only outside
    /// double quotes.
    fn expansion(next: u8, ansi_c: bool) Step {
        return switch (next) {
            '(' => .{ .opens = .command },
            '{' => .{ .opens = .parameter },
            '\'' => if (ansi_c) .{ .opens = .ansi_c } else .word,
            else => .word,
        };
    }

    /// Whether the innermost `${...}` sits inside double quotes, where a `'`
    /// is plain text. A `$(...)` starts its own quoting.
    fn inDoubleQuotes(self: *const ShellCommand) bool {
        var i = self.depth - 1;
        while (i > 0) {
            i -= 1;
            switch (self.open[i]) {
                .double => return true,
                .command, .subshell => return false,
                else => {},
            }
        }
        return false;
    }
};

const max_preview_bytes = 256;

fn previewPrefix(text: []const u8, limit: usize) []const u8 {
    var end = @min(text.len, limit);
    while (end > 0 and end < text.len and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

fn appendPreview(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeAll(previewPrefix(text, out.buffer.len - out.end));
}

fn appendTableCells(out: *std.Io.Writer, line: []const u8) !void {
    const text = firstContent(line);
    var start: usize = 0;
    var seen = false;
    for (text, 0..) |byte, i| {
        if (out.end == out.buffer.len) return;
        if (byte != '|' or text_util.isEscapedPunctuationAt(text, i)) continue;
        if (i > 0) {
            if (seen) try appendPreview(out, ", ");
            try appendPreview(out, firstContent(text[start..i]));
            seen = true;
        }
        start = i + 1;
    }
    if (start < text.len) {
        if (seen) try appendPreview(out, ", ");
        try appendPreview(out, firstContent(text[start..]));
    }
}

fn addPickerRow(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, kind: Kind, content: []const u8, text: []const u8, language: []const u8) !void {
    if (targets.items.len >= names.limit) return;
    var number_buf: [32]u8 = undefined;
    const label = switch (kind) {
        .all => "Entire reply",
        .code, .cmd => "Code block",
        .paragraph => label: {
            names.picker_paragraph_count.? += 1;
            break :label try std.fmt.bufPrint(&number_buf, "Paragraph {d}", .{names.picker_paragraph_count.?});
        },
        .table => "Table",
        .quote => "Quote",
        .list => "List",
        .heading => "Heading",
        .footnote => "Footnote",
        .definition => "Definition",
        .thematic_break => "Thematic break",
    };

    var buf: [max_preview_bytes]u8 = undefined;
    var preview = std.Io.Writer.fixed(&buf);
    if (kind == .table) {
        var pos: usize = 0;
        try appendTableCells(&preview, nextLine(text, &pos));
        _ = nextLine(text, &pos);
        if (pos < text.len) {
            try appendPreview(&preview, " / ");
            try appendTableCells(&preview, nextLine(text, &pos));
        }
    } else {
        if (language.len > 0) {
            try appendPreview(&preview, previewPrefix(language, 32));
            if (content.len > 0) try appendPreview(&preview, ": ");
        }
        try appendPreview(&preview, firstContent(content));
    }
    const owned_label = try alloc.dupe(u8, label);
    errdefer alloc.free(owned_label);
    const owned_preview = try alloc.dupe(u8, preview.buffered());
    errdefer alloc.free(owned_preview);
    try targets.append(alloc, .{ .name = owned_label, .text = "", .preview = owned_preview });
}

// Only ASCII letters and digits enter labels; source control bytes cannot reach the terminal.
fn add(alloc: std.mem.Allocator, targets: *std.ArrayList(Target), names: *Names, kind: Kind, content: []const u8, text: []const u8) !void {
    if (names.picker_paragraph_count != null) return addPickerRow(alloc, targets, names, kind, content, text, "");
    if (targets.items.len >= names.limit) return;
    var buf: [max_name_len]u8 = undefined;
    const kind_name = @tagName(kind);
    @memcpy(buf[0..kind_name.len], kind_name);
    var len = kind_name.len;
    var words: usize = 0;
    var in_word = false;
    for (content) |byte| {
        if (!std.ascii.isAlphanumeric(byte)) {
            in_word = false;
            continue;
        }
        if (!in_word) {
            if (words == 4 or len + 2 > buf.len) break;
            buf[len] = '_';
            len += 1;
            words += 1;
            in_word = true;
        }
        if (len == buf.len) break;
        buf[len] = std.ascii.toLower(byte);
        len += 1;
    }
    const base = buf[0..len];
    var candidate: []const u8 = base;
    var suffixed: [max_name_len]u8 = undefined;
    if (names.used.getEntry(base)) |entry| {
        // Every truncated suffix collision shares this prefix, even as digit counts grow.
        const stored = entry.key_ptr.*;
        const group = stored[0..@min(stored.len, suffix_group_len)];
        const next = try names.next_suffix.getOrPut(alloc, group);
        if (!next.found_existing) next.value_ptr.* = 2;
        while (true) {
            const number = next.value_ptr.*;
            next.value_ptr.* += 1;
            var digits: [20]u8 = undefined;
            var writer = std.Io.Writer.fixed(&digits);
            try writer.print("{d}", .{number});
            const suffix = writer.buffered();
            const base_len = @min(base.len, max_name_len - suffix.len - 1);
            const prefix = std.mem.trimEnd(u8, base[0..base_len], "_");
            @memcpy(suffixed[0..prefix.len], prefix);
            suffixed[prefix.len] = '_';
            @memcpy(suffixed[prefix.len + 1 ..][0..suffix.len], suffix);
            candidate = suffixed[0 .. prefix.len + 1 + suffix.len];
            if (!names.used.contains(candidate)) break;
        }
    }
    const owned_name = try alloc.dupe(u8, candidate);
    errdefer alloc.free(owned_name);
    const owned_text = try alloc.dupe(u8, text);
    errdefer alloc.free(owned_text);
    try names.used.put(alloc, owned_name, {});
    errdefer _ = names.used.remove(owned_name);
    try targets.append(alloc, .{ .name = owned_name, .text = owned_text });
}

// Strip one container layer at a time. The depth cap bounds repeated scanning.
fn unwrapQuote(alloc: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        var body = line;
        if (block.parseBlockquote(line) != null) {
            var prefix = indentation(line) + 1;
            if (prefix < line.len and line[prefix] == ' ') prefix += 1;
            body = line[prefix..];
        }
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

fn unwrapFootnote(alloc: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    var first = true;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const body = if (first)
            block.parseFootnoteDefinition(line).?.body
        else
            block.footnoteContinuationBody(line).?;
        first = false;
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

fn unwrapList(alloc: std.mem.Allocator, source: []const u8, base_indent: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    var column: usize = 0;
    // An item's block starts after its task box, as `scan` reads it, and a
    // fence that opens there strips each body line to the column that
    // `fenceBodyColumn` picks, until it closes.
    var item_fence: ?block.CodeFence = null;
    var fence_body_column: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const item_column = if (indentation(line) == base_indent) listContentColumn(line) else null;
        var body: []const u8 = undefined;
        if (item_fence) |open| {
            body = block.stripFenceIndent(line, fence_body_column);
            if (block.closesCodeFence(line, open)) item_fence = null;
        } else if (item_column) |next_column| {
            column = next_column;
            body = listContent(line).?;
            item_fence = block.parseCodeFence(body);
            if (item_fence) |open| {
                var fence_column = @intFromPtr(body.ptr) - @intFromPtr(line.ptr);
                // After a task box, the spaces before the fence count in its
                // column and leave its line, so the inner scan does not strip
                // them from the body a second time.
                if (fence_column > column) {
                    fence_column += open.indent;
                    body = body[open.indent..];
                }
                fence_body_column = fenceBodyColumn(source[pos..], open, column, fence_column);
            }
        } else {
            body = block.stripFenceIndent(line, column);
        }
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

// A fence after a task box sits right of the item's column. Its body can sit
// at the fence or nearer the item, so strip the least indentation of its
// nonblank lines, kept between the two columns, to keep the code's own.
fn fenceBodyColumn(rest: []const u8, open: block.CodeFence, item_column: usize, fence_column: usize) usize {
    var least = fence_column;
    var pos: usize = 0;
    while (pos < rest.len) {
        const line = nextLine(rest, &pos);
        if (block.closesCodeFence(line, open)) break;
        if (!text_util.isBlankMarkdownLine(line)) least = @min(least, indentation(line));
    }
    return @max(least, item_column);
}

// Remove only Markdown indentation; preserve each original line ending.
fn deindent(alloc: std.mem.Allocator, source: []const u8, indent: usize, indented: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var pos: usize = 0;
    while (pos < source.len) {
        const start = pos;
        const line = nextLine(source, &pos);
        const body = if (indented and block.hasIndentedCodePrefix(line) and !text_util.isBlankMarkdownLine(line))
            block.deindentCodeLine(line)
        else if (!indented)
            block.stripFenceIndent(line, indent)
        else
            line;
        try out.appendSlice(alloc, body);
        try out.appendSlice(alloc, source[start + line.len .. pos]);
    }
    return out.toOwnedSlice(alloc);
}

// Return the line without its LF or CRLF, while retaining offsets into source.
fn nextLine(source: []const u8, pos: *usize) []const u8 {
    const start = pos.*;
    const end = std.mem.findScalarPos(u8, source, start, '\n') orelse source.len;
    pos.* = if (end < source.len) end + 1 else end;
    const content_end = if (end < source.len and end > start and source[end - 1] == '\r') end - 1 else end;
    return source[start..content_end];
}

// The renderer buffers consecutive pipe lines before validating the second line.
fn pipeBlock(reply: []const u8, first: []const u8, after_first: usize) struct { end: usize, is_table: bool } {
    var pos = after_first;
    var bytes = first.len + 1;
    var is_table = false;
    var second = true;
    while (pos < reply.len) {
        var next = pos;
        const line = nextLine(reply, &next);
        if (!block.isPipeLine(line) or bytes > ansi.max_pipe_buffer_bytes or
            line.len + 1 > ansi.max_pipe_buffer_bytes - bytes) break;
        if (second) is_table = block.isSeparatorLine(line);
        second = false;
        bytes += line.len + 1;
        pos = next;
    }
    return .{ .end = pos, .is_table = is_table };
}

test "empty replies and newest reply own names and text" {
    const alloc = std.testing.allocator;
    const empty = try collect(alloc, &.{});
    defer free(alloc, empty);
    try std.testing.expectEqual(@as(usize, 1), empty.len);
    try std.testing.expectEqualStrings("all", empty[0].name);
    try std.testing.expectEqualStrings("", empty[0].text);

    const replies = [_][]const u8{ "newest", "older" };
    const targets = try collect(alloc, &replies);
    defer free(alloc, targets);
    try std.testing.expectEqualStrings("newest", targets[0].text);
    try std.testing.expect(replies[0].ptr != targets[0].text.ptr);
}

test "candidates preserve source and order across replies" {
    const replies = [_][]const u8{
        "intro\r\n| A | B |\r\n| :--- | ---: |\r\n| x | y |\r\n\r\n" ++
            "~~~~ zig\r\n| not | a table |\r\n| --- | --- |\r\n```\r\n~~~~\r\n" ++
            "```\nsecond\n```\n",
        "```\nolder\n```\n| C |\n| - |\n| z |",
    };
    const targets = try collect(std.testing.allocator, &replies);
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = replies[0] },
        .{ .name = "paragraph_intro", .text = "intro\r\n" },
        .{ .name = "table_a_b", .text = "| A | B |\r\n| :--- | ---: |\r\n| x | y |\r\n" },
        .{ .name = "code_not_a_table", .text = "| not | a table |\r\n| --- | --- |\r\n```\r\n" },
        .{ .name = "code_second", .text = "second\n" },
        .{ .name = "code_older", .text = "older\n" },
        .{ .name = "table_c", .text = "| C |\n| - |\n| z |" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "incomplete and empty fences retain exact contents" {
    const replies = [_][]const u8{ "```\n```\n~~~\nlast\r\nline", "```" };
    const targets = try collect(std.testing.allocator, &replies);
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 4), targets.len);
    try std.testing.expectEqualStrings("", targets[1].text);
    try std.testing.expectEqualStrings("last\r\nline", targets[2].text);
    try std.testing.expectEqualStrings("", targets[3].text);
}

test "fence closing requires the same marker and a sufficient run" {
    const reply = "  ````lang\n  keep\n```\n~~~~\n````extra\n  `````\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("keep\n```\n~~~~\n````extra\n", targets[1].text);
}

test "table separators and escaped pipes" {
    const reply = "a | b\n--- | :---:\nx\\|y | z\n\n" ++
        "a | b\n--- | nope\n\n" ++
        "a | b\n--- | --- | ---\n\n" ++
        "a\\|b | c\n--- | ---\nrow | x\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("a | b\n--- | :---:\nx\\|y | z\n", targets[1].text);
    try std.testing.expectEqualStrings("paragraph_a_b", targets[2].name);
    try std.testing.expectEqualStrings("table_a_b_2", targets[3].name);
    try std.testing.expectEqualStrings("a\\|b | c\n--- | ---\nrow | x\n", targets[4].text);
}

test "table recognition takes precedence over list or heading markers" {
    const reply = "- A | B\n--- | ---\nrow | value\n\n# C | D\n--- | ---\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 3), targets.len);
    try std.testing.expectEqualStrings("table_a_b", targets[1].name);
    try std.testing.expectEqualStrings("- A | B\n--- | ---\nrow | value\n", targets[1].text);
    try std.testing.expectEqualStrings("table_c_d", targets[2].name);
}

test "pipe blocks follow renderer separator and row rules" {
    const reply = "| A | B |\r\n| --- |\r\n``` | row |\r\n| x | y |\r\n\r\n" ++
        "A\n| - |\n| value |\n\n" ++
        "| first |\n| not separator |\n| later |\n| --- |\n";
    try std.testing.expect(block.isValidTable("| A | B |\n| --- |\n"));
    try std.testing.expect(!block.isPipeLine("A"));
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("table_a_b", targets[1].name);
    try std.testing.expectEqualStrings("| A | B |\r\n| --- |\r\n``` | row |\r\n| x | y |\r\n", targets[1].text);
    try std.testing.expectEqualStrings("paragraph_a", targets[2].name);
    try std.testing.expectEqualStrings("paragraph", targets[3].name);
    try std.testing.expectEqualStrings("paragraph_first", targets[4].name);
    try std.testing.expectEqualStrings("| first |\n| not separator |\n| later |\n| --- |\n", targets[4].text);
}

test "pipe candidates match renderer completion" {
    const presentation = @import("../agent/assistant_presentation.zig");
    const Capture = struct {
        count: usize = 0,
        fn deliver(ctx: *anyopaque, table: presentation.TablePayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            var owned = table;
            owned.deinit(std.testing.allocator);
        }
    };
    const cases = [_][]const u8{
        "| A | B |\n| --- |\n| x | y |\n",
        "A\n| - |\n| value |\n",
        "| A | B |\r\n| --- |\r\n``` | row |\r\n| x | y |\r\n",
        "| first |\n| not separator |\n| later |\n| --- |\n",
    };
    for (cases) |reply| {
        var processor: presentation.MarkdownProcessor = .{};
        defer processor.deinit(std.testing.allocator);
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        var capture: Capture = .{};
        const completion: presentation.TableCompletion = .{ .ctx = &capture, .deliver = Capture.deliver };
        try processor.pushWithTableCompletion(std.testing.allocator, reply, &output, &completion);
        try processor.flushWithTableCompletion(std.testing.allocator, &output, &completion);
        const targets = try collect(std.testing.allocator, &.{reply});
        defer free(std.testing.allocator, targets);
        var found: usize = 0;
        for (targets) |target| {
            if (std.mem.eql(u8, target.name, "table") or std.mem.startsWith(u8, target.name, "table_")) found += 1;
        }
        try std.testing.expectEqual(capture.count, found);
    }
}

test "pipe block respects the renderer buffer limit" {
    const alloc = std.testing.allocator;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    try reply.append(alloc, '|');
    try reply.appendNTimes(alloc, 'x', ansi.max_pipe_buffer_bytes - 9);
    try reply.appendSlice(alloc, "|\n| - |\n| row |\n");
    const targets = try collect(alloc, &.{reply.items});
    defer free(alloc, targets);
    try std.testing.expectEqual(@as(usize, 3), targets.len);
    try std.testing.expect(std.mem.startsWith(u8, targets[1].name, "table_"));
    try std.testing.expectEqual(ansi.max_pipe_buffer_bytes, targets[1].text.len);
    try std.testing.expectEqualStrings("| row |\n", targets[2].text);
}

test "nested fences emit owned targets including unclosed and inline openings" {
    const reply = "- ```sh\r\n  echo one\r\n  ```\r\n- next\r\n  ~~~zig\r\n  const x = 1;\r\n\r\nend";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("list_sh", targets[1].name);
    try std.testing.expectEqualStrings("cmd_echo_one", targets[2].name);
    try std.testing.expectEqualStrings("echo one\r\n", targets[2].text);
    try std.testing.expectEqualStrings("code_const_x_1", targets[3].name);
    try std.testing.expectEqualStrings("const x = 1;\r\n\r\n", targets[3].text);
    try std.testing.expectEqualStrings("paragraph_end", targets[4].name);
}

test "fences with pipes keep their contents instead of starting pipe blocks" {
    const reply = "~~~foo | bar\nsecret\n~~~\nafter\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 3), targets.len);
    try std.testing.expectEqualStrings(reply, targets[0].text);
    try std.testing.expectEqualStrings("code_secret", targets[1].name);
    try std.testing.expectEqualStrings("secret\n", targets[1].text);
    try std.testing.expectEqualStrings("paragraph_after", targets[2].name);
}

test "malformed fence and CR-only behavior is explicit against renderer" {
    const presentation = @import("../agent/assistant_presentation.zig");
    const Capture = struct {
        count: usize = 0,
        code: std.ArrayList(u8) = .empty,
        fn deliver(ctx: *anyopaque, payload: presentation.CodeBlockPayload, _: *std.ArrayList(u8)) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.code.appendSlice(std.testing.allocator, payload.code);
            self.count += 1;
            var owned = payload;
            owned.deinit(std.testing.allocator);
        }
    };
    const cases = [_]struct { reply: []const u8, rendered: []const u8, copied: []const u8 }{
        .{ .reply = "```js`bad\nprint(1)\n```\n", .rendered = "print(1)\n", .copied = "print(1)\n" },
        .{ .reply = "~~~\rsecret\r~~~\rafter", .rendered = "", .copied = "" },
        // The renderer gives pipe blocks priority; copying instead honors the opening fence.
        .{ .reply = "~~~foo | bar\nsecret\n~~~\nafter\n", .rendered = "after\n", .copied = "secret\n" },
    };
    for (cases) |case| {
        var processor: presentation.MarkdownProcessor = .{};
        defer processor.deinit(std.testing.allocator);
        var output: std.ArrayList(u8) = .empty;
        defer output.deinit(std.testing.allocator);
        var capture: Capture = .{};
        defer capture.code.deinit(std.testing.allocator);
        const completion: presentation.CodeBlockCompletion = .{ .ctx = &capture, .deliver = Capture.deliver };
        try processor.pushWithCompletions(std.testing.allocator, case.reply, &output, .{ .code = &completion });
        try processor.flushWithCompletions(std.testing.allocator, &output, .{ .code = &completion });
        try std.testing.expectEqual(@as(usize, 1), capture.count);
        try std.testing.expectEqualStrings(case.rendered, capture.code.items);
        const targets = try collect(std.testing.allocator, &.{case.reply});
        defer free(std.testing.allocator, targets);
        try std.testing.expectEqualStrings(case.reply, targets[0].text);
        try std.testing.expectEqualStrings(case.copied, targets[1].text);
    }
}

test "targets remain valid after reply storage changes" {
    var reply = "```python\nprint(1)\n```\n".*;
    const targets = try collect(std.testing.allocator, &.{&reply});
    defer free(std.testing.allocator, targets);
    @memset(&reply, 'x');
    try std.testing.expectEqualStrings("```python\nprint(1)\n```\n", targets[0].text);
    try std.testing.expectEqualStrings("print(1)\n", targets[1].text);
}

test "quoted and listed containers expose tables and usable python" {
    const reply = "> > | A | B |\r\n> > | - | - |\r\n> > | x | y |\r\n> >\r\n" ++
        "> > ```python\r\n> > if True:\r\n> >     print(1)\r\n> > ```\r\n\r\n" ++
        "- Parent\n  | H | V |\n  | - | - |\n  | x | y |\n\n" ++
        "  - nested\n    > ```python\n    > if True:\n    >     print(2)\n    > ```\n\n" ++
        "        if True:\n            print(3)\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = reply },
        .{ .name = "quote_a_b", .text = "> > | A | B |\r\n> > | - | - |\r\n> > | x | y |\r\n> >\r\n> > ```python\r\n> > if True:\r\n> >     print(1)\r\n> > ```\r\n" },
        .{ .name = "table_a_b", .text = "| A | B |\r\n| - | - |\r\n| x | y |\r\n" },
        .{ .name = "code_if_true", .text = "if True:\r\n    print(1)\r\n" },
        .{ .name = "list_parent", .text = "- Parent\n  | H | V |\n  | - | - |\n  | x | y |\n\n  - nested\n    > ```python\n    > if True:\n    >     print(2)\n    > ```\n\n        if True:\n            print(3)\n" },
        .{ .name = "table_h_v", .text = "| H | V |\n| - | - |\n| x | y |\n" },
        .{ .name = "list_nested", .text = "- nested\n  > ```python\n  > if True:\n  >     print(2)\n  > ```\n\n      if True:\n          print(3)\n" },
        .{ .name = "code_if_true_2", .text = "if True:\n    print(2)\n" },
        .{ .name = "code_if_true_3", .text = "if True:\n    print(3)\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "inline list tables and quotes nested in lists are separate targets" {
    const reply = "- | Name | Value |\n  | --- | --- |\n  | x | y |\n\n" ++
        "- > ~~~python | info\n  > if True:\n  >     print(1)\n  > ~~~\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqualStrings(reply, targets[0].text);
    try std.testing.expectEqual(@as(usize, 4), targets.len);
    try std.testing.expectEqualStrings("table_name_value", targets[2].name);
    try std.testing.expectEqualStrings("| Name | Value |\n| --- | --- |\n| x | y |\n", targets[2].text);
    try std.testing.expectEqualStrings("code_if_true", targets[3].name);
    try std.testing.expectEqualStrings("if True:\n    print(1)\n", targets[3].text);
}

test "list-first borderless tables and quoted pipe fences are nested blocks" {
    const replies = [_][]const u8{
        "- A | B\n  --- | ---\n  x | y\n",
        "- > ~~~python | info\n  > print(1)\n  > ~~~\n",
    };
    const targets = try collect(std.testing.allocator, &replies);
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("list_a_b", targets[1].name);
    try std.testing.expectEqualStrings("table_a_b", targets[2].name);
    try std.testing.expectEqualStrings("A | B\n--- | ---\nx | y\n", targets[2].text);
    try std.testing.expectEqualStrings("code_print_1", targets[4].name);
    try std.testing.expectEqualStrings("print(1)\n", targets[4].text);
}

test "indented code removes markdown indentation but keeps python nesting" {
    const reply = "    if True:\r\n        print(1)\r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqualStrings(reply, targets[0].text);
    try std.testing.expectEqualStrings("if True:\r\n    print(1)\r\n", targets[1].text);
}

test "indented code copies its lines without the blank lines after it" {
    const reply = "Intro\n\n    first line\n\n    after a gap\n\n\nNext paragraph\n\n    last block\r\n\r\n  \r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("code_first_line", targets[2].name);
    try std.testing.expectEqualStrings("first line\n\nafter a gap\n", targets[2].text);
    try std.testing.expectEqualStrings("paragraph_next_paragraph", targets[3].name);
    try std.testing.expectEqualStrings("code_last_block", targets[4].name);
    try std.testing.expectEqualStrings("last block\r\n", targets[4].text);
}

fn findTarget(targets: []const Target, name: []const u8) ?Target {
    for (targets) |target| {
        if (std.mem.eql(u8, target.name, name)) return target;
    }
    return null;
}

test "task list items open fences and headings like other list items" {
    const reply = "Task list test:\n- [x] ```sh\n      echo task_secret_cmd\n      ```\n- [ ] # Task Heading\n\n" ++
        "- [X] ```\n  two space body\n  ```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqualStrings("echo task_secret_cmd\n", findTarget(targets, "cmd_echo_task_secret_cmd").?.text);
    try std.testing.expectEqualStrings("# Task Heading\n", findTarget(targets, "heading_task_heading").?.text);
    try std.testing.expectEqualStrings("two space body\n", findTarget(targets, "code_two_space_body").?.text);
    for (targets) |target| try std.testing.expect(!std.mem.startsWith(u8, target.name, "code_task"));
}

test "a task list fence keeps the indentation inside its body" {
    const reply = "- [X] ```python\n  def f():\n\n      return 1\n  ```\n" ++
        "- [ ] ```\n    four\n      six\n    ```\n" ++
        "- [x] ```\n      flush\n        nested\n      ```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqualStrings("def f():\n\n    return 1\n", findTarget(targets, "code_def_f").?.text);
    try std.testing.expectEqualStrings("four\n  six\n", findTarget(targets, "code_four").?.text);
    try std.testing.expectEqualStrings("flush\n  nested\n", findTarget(targets, "code_flush").?.text);
}

test "spaces between a task box and its fence are stripped once" {
    const reply = "- [X]   ```python\n  def extra_sp():\n      return 2\n  ```\n" ++
        "- [ ]     ```\n          deep\n            nested\n          ```\n" ++
        "-   ```\n  def g():\n      return 3\n  ```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqualStrings("def extra_sp():\n    return 2\n", findTarget(targets, "code_def_extra_sp").?.text);
    try std.testing.expectEqualStrings("deep\n  nested\n", findTarget(targets, "code_deep").?.text);
    // Without a task box the fence strips its own indent from the item's
    // content, as CommonMark reads it.
    try std.testing.expectEqualStrings("def g():\n  return 3\n", findTarget(targets, "code_def_g").?.text);
}

test "collect keeps at most max_targets targets" {
    const alloc = std.testing.allocator;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..max_targets + 50) |i| try reply.print(alloc, "# heading {d}\n", .{i});
    const targets = try collect(alloc, &.{ reply.items, "# older\n" });
    defer free(alloc, targets);
    try std.testing.expectEqual(@as(usize, max_targets), targets.len);
    try std.testing.expectEqualStrings("all", targets[0].name);
    try std.testing.expectEqualStrings("heading_heading_0", targets[1].name);
    try std.testing.expect(findTarget(targets, "heading_older") == null);
}

test "nested quote depth is bounded" {
    const alloc = std.testing.allocator;
    for ([_]usize{ max_nesting, max_nesting + 1, 200 }) |depth| {
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(alloc);
        for ([_][]const u8{ "```\n", "hello\n", "```\n" }) |line| {
            for (0..depth) |_| try reply.appendSlice(alloc, "> ");
            try reply.appendSlice(alloc, line);
        }
        const targets = try collect(alloc, &.{reply.items});
        defer free(alloc, targets);
        try std.testing.expectEqualStrings(reply.items, targets[0].text);
        try std.testing.expectEqual(@as(usize, if (depth <= max_nesting) 3 else 2), targets.len);
        if (depth <= max_nesting) try std.testing.expectEqualStrings("hello\n", targets[2].text);
    }
}

test "unquoted prose cannot continue an open quoted fence" {
    const reply = "> ```sh\n> echo quoted\noutside paragraph\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 4), targets.len);
    try std.testing.expectEqualStrings("> ```sh\n> echo quoted\n", targets[1].text);
    try std.testing.expectEqualStrings("cmd_echo_quoted", targets[2].name);
    try std.testing.expectEqualStrings("echo quoted\n", targets[2].text);
    try std.testing.expectEqualStrings("paragraph_outside_paragraph", targets[3].name);
    try std.testing.expectEqualStrings("outside paragraph\n", targets[3].text);
}

test "quoted fences stop lazy prose without breaking pipe rows or quoted paragraphs" {
    const reply = "> before\nlazy prose\n\n" ++
        "> ```sh\n> echo a\n> ```\n> after\nlazy after\n\n" ++
        "> | h |\n> | - |\n> ``` | row |\n> | end |\noutside\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 7), targets.len);
    try std.testing.expectEqualStrings("> before\nlazy prose\n", targets[1].text);
    try std.testing.expectEqualStrings("> ```sh\n> echo a\n> ```\n> after\nlazy after\n", targets[2].text);
    try std.testing.expectEqualStrings("cmd_echo_a", targets[3].name);
    try std.testing.expectEqualStrings("table_h", targets[5].name);
    try std.testing.expectEqualStrings("| h |\n| - |\n``` | row |\n| end |\n", targets[5].text);
    try std.testing.expectEqualStrings("paragraph_outside", targets[6].name);
}

test "a shorter quoted fence does not close the open fence" {
    const reply = "> ~~~~sh\r\n> echo yes\r\n> ~~~\r\noutside\r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 4), targets.len);
    try std.testing.expectEqualStrings("cmd_echo_yes", targets[2].name);
    try std.testing.expectEqualStrings("echo yes\r\n~~~\r\n", targets[2].text);
    try std.testing.expectEqualStrings("paragraph_outside", targets[3].name);
}

test "a quoted list fence cannot consume unquoted prose" {
    const reply = "> - ```sh\n>   echo quoted\noutside\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 5), targets.len);
    try std.testing.expectEqualStrings("list_sh", targets[2].name);
    try std.testing.expectEqualStrings("cmd_echo_quoted", targets[3].name);
    try std.testing.expectEqualStrings("echo quoted\n", targets[3].text);
    try std.testing.expectEqualStrings("paragraph_outside", targets[4].name);
}

test "nested headings and lists receive distinct targets" {
    const reply = "> # Project\n> - Parent\n>   - Child\n>\n> Nested title\n> ===\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = reply },
        .{ .name = "quote_project", .text = reply },
        .{ .name = "heading_project", .text = "# Project\n" },
        .{ .name = "list_parent", .text = "- Parent\n  - Child\n" },
        .{ .name = "list_child", .text = "- Child\n" },
        .{ .name = "heading_nested_title", .text = "Nested title\n===\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "footnote definitions expose nested fences" {
    const reply = "[^note]: explanation\r\n  ```python\r\n  if True:\r\n      print(1)\r\n  ```\r\noutside\r\n" ++
        "\r\n[^cmd]: ```sh\n  echo yes\n  ```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = reply },
        .{ .name = "footnote_note", .text = "[^note]: explanation\r\n  ```python\r\n  if True:\r\n      print(1)\r\n  ```\r\n" },
        .{ .name = "code_if_true", .text = "if True:\r\n    print(1)\r\n" },
        .{ .name = "paragraph_outside", .text = "outside\r\n" },
        .{ .name = "footnote_cmd", .text = "[^cmd]: ```sh\n  echo yes\n  ```\n" },
        .{ .name = "cmd_echo_yes", .text = "echo yes\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "footnote bodies expose nested headings and lists" {
    const reply = "[^n]: # Note\n  - one\n  - two\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 4), targets.len);
    try std.testing.expectEqualStrings("footnote_n", targets[1].name);
    try std.testing.expectEqualStrings("heading_note", targets[2].name);
    try std.testing.expectEqualStrings("# Note\n", targets[2].text);
    try std.testing.expectEqualStrings("list_one", targets[3].name);
    try std.testing.expectEqualStrings("- one\n- two\n", targets[3].text);
}

test "footnotes nested in quotes expose fences" {
    const reply = "> [^nested]: Example\n>   ```zig\n>   const x = 1;\n>   ```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 3), targets.len);
    try std.testing.expectEqualStrings("code_const_x_1", targets[2].name);
    try std.testing.expectEqualStrings("const x = 1;\n", targets[2].text);
}

test "allocation failures release names and the target slice" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const targets = try collect(alloc, &.{"```\ncode\n```\n```\ncode\n```\n| a |\n| - |\n> quote\n\n- list\n  > ```\n  > nested\n  > ```\n\n  | h |\n  | - |\n\n[^note]: example\n  ```\n  code\n  ```\n"});
            defer free(alloc, targets);
        }
    };
    try std.testing.checkAllAllocationFailures(@import("../shared/testing_allocator.zig").no_resize, Case.run, .{});
}

test "no alphabetic limit and tables inside fences stay hidden" {
    const alloc = std.testing.allocator;
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(alloc);
    for (0..30) |_| try reply.appendSlice(alloc, "```\n| hidden |\n| --- |\n```\n");
    for (0..30) |_| try reply.appendSlice(alloc, "| h |\n| - |\n\n");
    const targets = try collect(alloc, &.{reply.items});
    defer free(alloc, targets);
    try std.testing.expectEqual(@as(usize, 61), targets.len);
    try std.testing.expectEqualStrings("code_hidden_30", targets[30].name);
    try std.testing.expectEqualStrings("table_h", targets[31].name);
    try std.testing.expectEqualStrings("table_h_30", targets[60].name);
}

test "commands require a shell language or an unlabelled prompt" {
    const reply = "```bash\n# comment\nfind . -name '*.zig'\n```\n" ++
        "```\n$ find . -name '*.zig'\n```\n" ++
        "```python\nfind . -name '*.zig'\n```\n" ++
        "```\nfind . -name '*.zig'\n```\n" ++
        "```python\n$ echo hi\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 6), targets.len);
    try std.testing.expectEqualStrings("cmd_find_name_zig", targets[1].name);
    try std.testing.expectEqualStrings("cmd_find_name_zig_2", targets[2].name);
    try std.testing.expectEqualStrings("code_find_name_zig", targets[3].name);
    try std.testing.expectEqualStrings("code_find_name_zig_2", targets[4].name);
    try std.testing.expectEqualStrings("code_echo_hi", targets[5].name);
}

test "command targets copy only the prompted commands" {
    const reply = "```bash\n# comment\n$ npm test -- --watch\n```\n" ++
        "```\r\n$ git status\r\nOn branch main\r\n  $ docker run \\\r\n    -it ubuntu\r\nexited\r\n```\r\n" ++
        "```sh\n# setup\necho plain\n```\n" ++
        "```python\n$ echo hi\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = reply },
        .{ .name = "cmd_npm_test_watch", .text = "npm test -- --watch\n" },
        .{ .name = "cmd_git_status", .text = "git status\r\ndocker run \\\r\n    -it ubuntu\r\n" },
        .{ .name = "cmd_echo_plain", .text = "# setup\necho plain\n" },
        .{ .name = "code_echo_hi", .text = "$ echo hi\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "a shell block whose first command has no prompt copies as it is" {
    const reply = "```bash\ncat <<'EOF' > docs.md\n$ rm -rf build\nEOF\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("cmd_cat_eof_docs_md", targets[1].name);
    try std.testing.expectEqualStrings("cat <<'EOF' > docs.md\n$ rm -rf build\nEOF\n", targets[1].text);
}

test "an even run of trailing backslashes ends the command" {
    const reply = "```bash\n$ echo foo\\\\\nfoo\\\n$ echo done\ndone\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("cmd_echo_foo", targets[1].name);
    try std.testing.expectEqualStrings("echo foo\\\\\necho done\n", targets[1].text);
}

test "a continued line stays as written even when it starts with a prompt" {
    const reply = "```bash\r\n$ printf '%s\\n' \\\r\n  $ HOME \\\r\n\\\r\n  last\r\nprinted\r\n$ echo done\r\n```\r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("cmd_printf_s_n", targets[1].name);
    try std.testing.expectEqualStrings("printf '%s\\n' \\\r\n  $ HOME \\\r\n\\\r\n  last\r\necho done\r\n", targets[1].text);
}

test "a prompt after a bare carriage return is read the same way for the kind and the text" {
    const reply = "```bash\n\r$ echo bare_cr\noutput\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("cmd_echo_bare_cr", targets[1].name);
    try std.testing.expectEqualStrings("echo bare_cr\n", targets[1].text);
}

test "a backslash in a shell comment does not continue the command" {
    const reply = "```bash\n$ echo hi # note \\\nhi\n$ echo a;# also a comment \\\na\n$ echo done\ndone\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("echo hi # note \\\necho a;# also a comment \\\necho done\n", targets[1].text);
}

test "a prompted command goes on while a quote is open, and quoted or mid-word # starts no comment" {
    const reply = "```bash\r\n" ++
        "$ echo \"first\r\n" ++
        "second\" 'x # \\' \\\r\n" ++
        "  third\r\n" ++
        "out\r\n" ++
        "$ echo a#b \\\r\n" ++
        "  more\r\n" ++
        "$ echo '#' # tail \\\r\n" ++
        "gone\r\n" ++
        "```\r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("cmd_echo_first", targets[1].name);
    try std.testing.expectEqualStrings("echo \"first\r\nsecond\" 'x # \\' \\\r\n  third\r\n" ++
        "echo a#b \\\r\n  more\r\n" ++
        "echo '#' # tail \\\r\n", targets[1].text);
}

fn expectPromptedCommands(block_body: []const u8, expected: []const u8) !void {
    const reply = try std.mem.concat(std.testing.allocator, u8, &.{ "```bash\n", block_body, "```\n" });
    defer std.testing.allocator.free(reply);
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings(expected, targets[1].text);
}

test "quotes and # inside $(...) and ${...} in double quotes do not end the outer quote" {
    try expectPromptedCommands(
        "$ name=\"$(awk -F'\"' '{print $2}' config.json)\"\n" ++
            "$ echo \"$name\"\n" ++
            "fx\n" ++
            "$ echo \"msg: $(echo \"don't\")\"\n" ++
            "msg: don't\n" ++
            "$ echo \"$(echo \"a # b\")\" \\\n" ++
            "  next\n" ++
            "a # b next\n" ++
            "$ echo \"${msg:-\"don't\"}\"\n" ++
            "don't\n" ++
            "$ echo ${x:-'a }'} $((16#ff)) $( (cd /; pwd) )\n" ++
            "a } 255 /\n",
        "name=\"$(awk -F'\"' '{print $2}' config.json)\"\n" ++
            "echo \"$name\"\n" ++
            "echo \"msg: $(echo \"don't\")\"\n" ++
            "echo \"$(echo \"a # b\")\" \\\n  next\n" ++
            "echo \"${msg:-\"don't\"}\"\n" ++
            "echo ${x:-'a }'} $((16#ff)) $( (cd /; pwd) )\n",
    );
}

test "a # inside backquotes ends at the closing backquote" {
    try expectPromptedCommands(
        "$ echo `echo hi # note` \\\n" ++
            "  more\n" ++
            "hi more\n" ++
            "$ echo done\n" ++
            "done\n",
        "echo `echo hi # note` \\\n  more\necho done\n",
    );
}

test "an escaped quote inside $'...' does not close it, and $' in double quotes is plain text" {
    try expectPromptedCommands(
        "$ echo $'it\\'s fine'\n" ++
            "it's fine\n" ++
            "$ echo \"cost: $'5\"\n" ++
            "cost: $'5\n" ++
            "$ echo after_ansic\n" ++
            "after_ansic\n",
        "echo $'it\\'s fine'\necho \"cost: $'5\"\necho after_ansic\n",
    );
}

test "prompted command edges: escaped quotes, joined lines, comments in substitutions, open quotes at the end" {
    // `\"` keeps the quote open and `\\"` closes it.
    try expectPromptedCommands(
        "$ echo \"a \\\" b\"\n" ++
            "a \" b\n" ++
            "$ echo \"a\\\\\"\n" ++
            "a\\\n" ++
            "$ echo ok\n" ++
            "ok\n",
        "echo \"a \\\" b\"\necho \"a\\\\\"\necho ok\n",
    );
    // A joined line keeps the word state: after a space `#` starts a comment,
    // right after a word it does not.
    try expectPromptedCommands(
        "$ echo a \\\n" ++
            "# comment \\\n" ++
            "out\n" ++
            "$ echo a\\\n" ++
            "#notcomment\n" ++
            "a#notcomment\n",
        "echo a \\\n# comment \\\necho a\\\n#notcomment\n",
    );
    // A comment inside $(...) runs to the end of its line, and the
    // substitution goes on.
    try expectPromptedCommands(
        "$ x=$(echo a # (not closed)\n" ++
            "echo b)\n" ++
            "$ echo next\n" ++
            "next\n",
        "x=$(echo a # (not closed)\necho b)\necho next\n",
    );
    // A quote still open where the block ends keeps every line.
    try expectPromptedCommands(
        "$ echo \"open\n" ++
            "still quoted\n",
        "echo \"open\nstill quoted\n",
    );
}

test "a $ before a line continuation opens the substitution on the next line" {
    // sh, dash, bash, and zsh read `$\<newline>(` as `$(`, so the command goes
    // on until its `)`, and the line after it is output.
    const reply = "```bash\n$ echo $\\\n(echo a;\necho b)\na b\n$ echo done\ndone\n```\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 2), targets.len);
    try std.testing.expectEqualStrings("echo $\\\n(echo a;\necho b)\necho done\n", targets[1].text);
    // An escaped byte after the continuation opens nothing, so the command
    // ends at its line.
    const escaped = "```bash\n$ echo $\\\n\\(echo a;\necho b)\n$ echo done\ndone\n```\n";
    const plain = try collect(std.testing.allocator, &.{escaped});
    defer free(std.testing.allocator, plain);
    try std.testing.expectEqualStrings("echo $\\\n\\(echo a;\necho done\n", plain[1].text);
}

test "a $ that a line continuation carries onto an empty line opens nothing" {
    // sh, dash, bash, and zsh read `$\<newline><newline>(` as a `$` and a
    // newline, so the `$` is plain, the `(` opens nothing, and the command
    // ends at its closing quote. The lines after it are output.
    const Case = struct { reply: []const u8, name: []const u8, commands: []const u8 };
    for ([_]Case{
        .{
            .reply = "```bash\n$ echo \"$\\\n\n(hello\"\n$\n(hello\n$ echo done\ndone\n```\n",
            .name = "cmd_echo",
            .commands = "echo \"$\\\n\n(hello\"\necho done\n",
        },
        .{
            .reply = "```bash\n$ printf \"${x:-$\\\n\n(hello}\"\n$\n(hello\n$ echo done\ndone\n```\n",
            .name = "cmd_printf_x",
            .commands = "printf \"${x:-$\\\n\n(hello}\"\necho done\n",
        },
    }) |case| {
        const targets = try collect(std.testing.allocator, &.{case.reply});
        defer free(std.testing.allocator, targets);
        errdefer std.debug.print("reply: {s}\n", .{case.reply});
        try std.testing.expectEqualStrings(case.commands, (findTarget(targets, case.name) orelse return error.TestExpectedEqual).text);
    }
}

test "a $ before line continuations opens what the next line starts" {
    // sh, dash, and bash read `$\<newline>\<newline>(` as `$(`,
    // `$\<newline>{` as `${`, and `$\<newline>'` as `$'`, so each command
    // goes on to its closing byte.
    const Case = struct { reply: []const u8, name: []const u8, commands: []const u8 };
    for ([_]Case{
        .{
            .reply = "```bash\n$ echo $\\\n\\\n(echo a;\necho b)\na b\n$ echo done\ndone\n```\n",
            .name = "cmd_echo",
            .commands = "echo $\\\n\\\n(echo a;\necho b)\necho done\n",
        },
        .{
            .reply = "```bash\n$ echo $\\\n{x:-a\nb}\na\nb\n$ echo done\ndone\n```\n",
            .name = "cmd_echo",
            .commands = "echo $\\\n{x:-a\nb}\necho done\n",
        },
        .{
            .reply = "```bash\n$ echo $\\\n'a\nb'\na\nb\n$ echo done\ndone\n```\n",
            .name = "cmd_echo",
            .commands = "echo $\\\n'a\nb'\necho done\n",
        },
    }) |case| {
        const targets = try collect(std.testing.allocator, &.{case.reply});
        defer free(std.testing.allocator, targets);
        errdefer std.debug.print("reply: {s}\n", .{case.reply});
        try std.testing.expectEqualStrings(case.commands, (findTarget(targets, case.name) orelse return error.TestExpectedEqual).text);
    }
}

test "a # that starts a line inside $(...) starts a comment" {
    try expectPromptedCommands(
        "$ x=$(echo a\n" ++
            "# 1) step\n" ++
            "echo b)\n" ++
            "$ echo next\n" ++
            "next\n" ++
            "$ y=$(echo a\n" ++
            "# don't print\n" ++
            "echo b)\n" ++
            "$ echo after\n" ++
            "after\n" ++
            // A newline inside quotes stays in the word, so `#c` is no comment.
            "$ z=$(echo \"a\n" ++
            "b\"#c)\n" ++
            "$ echo end\n" ++
            "end\n",
        "x=$(echo a\n# 1) step\necho b)\necho next\n" ++
            "y=$(echo a\n# don't print\necho b)\necho after\n" ++
            "z=$(echo \"a\nb\"#c)\necho end\n",
    );
}

test "a # after a subshell's ) starts a comment, and after a process substitution's ) it does not" {
    // dash, bash, and zsh read `# don't` after the subshell's `)` as a
    // comment, so its `'` opens nothing, and the command ends at the `)` of
    // its `$(...)`.
    try expectPromptedCommands(
        "$ echo $( (echo 2)# don't\n" ++
            ")\n" ++
            "2\n" ++
            "$ echo next\n" ++
            "next\n",
        "echo $( (echo 2)# don't\n)\necho next\n",
    );
    // bash and zsh read `<(echo 1)#2`, `2>(cat)#x`, and `$(( 1 + 1 ))#2` as
    // one word each, also inside `$(...)`, so the `'` after each opens a quote
    // that goes on to the next line, and a `)` after one closes its `$(...)`.
    try expectPromptedCommands(
        "$ echo <(echo 1)#2 'a\n" ++
            "b'\n" ++
            "/dev/fd/63#2 a\n" ++
            "b\n" ++
            "$ echo 2>(cat)#x 'a\n" ++
            "b'\n" ++
            "2/dev/fd/63#x a\n" ++
            "b\n" ++
            "$ echo $(printf %s <(echo 1)#2)\n" ++
            "/dev/fd/63#2\n" ++
            "$ echo $(( 1 + 1 ))#2 'a\n" ++
            "b'\n" ++
            "2#2 a\n" ++
            "b\n" ++
            "$ echo next\n" ++
            "next\n",
        "echo <(echo 1)#2 'a\nb'\n" ++
            "echo 2>(cat)#x 'a\nb'\n" ++
            "echo $(printf %s <(echo 1)#2)\n" ++
            "echo $(( 1 + 1 ))#2 'a\nb'\n" ++
            "echo next\n",
    );
}

test "a line continuation between a < or > and its ( keeps the process substitution" {
    // bash reads `<\<newline>(` and `>\<newline>(` as `<(` and `>(`, also
    // after two line continuations and inside `$(...)`, so the `#` after
    // the `)` is part of the word: each `'a` opens a quote that the next
    // line closes, and the `)` after `#2` closes its `$(...)`.
    try expectPromptedCommands(
        "$ echo b1 <\\\n(echo 1)#2 'a\nb'\n/dev/fd/63#2 a\nb\n" ++
            "$ echo b2 >\\\n(cat >/dev/null)#2 'a\nb'\n/dev/fd/63#2 a\nb\n" ++
            "$ echo b3 $(printf %s <\\\n(echo 1)#2)\n/dev/fd/63#2\n" ++
            "$ echo b4 <\\\n\\\n(echo 1)#2 'a\nb'\n/dev/fd/63#2 a\nb\n" ++
            "$ echo next\nnext\n",
        "echo b1 <\\\n(echo 1)#2 'a\nb'\n" ++
            "echo b2 >\\\n(cat >/dev/null)#2 'a\nb'\n" ++
            "echo b3 $(printf %s <\\\n(echo 1)#2)\n" ++
            "echo b4 <\\\n\\\n(echo 1)#2 'a\nb'\n" ++
            "echo next\n",
    );
}

test "an escaped byte, an empty line, or a real newline after a < or > opens no process substitution" {
    // bash reads no process substitution in `<\<newline>\(`, where the `(`
    // is quoted, nor in `<\<newline><newline>(` or `<<newline>(`, where a
    // newline comes first (it stops at a syntax error in each). So the `(`
    // opens a subshell or nothing, a `#` after its `)` starts a comment, and
    // the `'a` in it opens no quote: c1 ends at its line, and c2 and c3 at
    // the `)` of their `$(...)`. In c4 the line after the one that the
    // continuation joins starts with no `<` before it, so its `(` opens a
    // subshell, and bash prints `c4 /dev/fd/63#22`.
    try expectPromptedCommands(
        "$ echo c1 <\\\n\\(echo 1)#2 'a\nb'\n" ++
            "$ echo c2 $(printf %s <\\\n\n(echo 1)#2 'a\n)\n" ++
            "$ echo c3 $(printf %s <\n(echo 1)#2 'a\n)\n" ++
            "$ echo c4 $(printf %s <\\\n(echo 1)#2\n(echo 2)# don't\n)\nc4 /dev/fd/63#22\n" ++
            "$ echo next\nnext\n",
        "echo c1 <\\\n\\(echo 1)#2 'a\n" ++
            "echo c2 $(printf %s <\\\n\n(echo 1)#2 'a\n)\n" ++
            "echo c3 $(printf %s <\n(echo 1)#2 'a\n)\n" ++
            "echo c4 $(printf %s <\\\n(echo 1)#2\n(echo 2)# don't\n)\n" ++
            "echo next\n",
    );
}

test "a # in a pattern or right after its ) starts no comment, and a newline in it goes on" {
    // bash with extglob and zsh read `@(a|b)#'multi<newline>line'` as one
    // word, and zsh reads `test(N)` and `'a'(N)` the same way: the `'`
    // after each `#` opens a quote that the next line closes. A `#` in a
    // pattern starts no comment, a newline in one is part of the word, a
    // line continuation may come before the `(`, and in `$(...)` the `)`
    // after `#2 | wc -c` closes the substitution. bash with extglob reads
    // `@( )` and `*()` as patterns too. The other lines are output.
    try expectPromptedCommands(
        "$ echo @( )#'q\nr'\n@( )#q\nr\n" ++
            "$ echo *()#'q\nr'\n*()#q\nr\n" ++
            "$ echo @(a|b)#'multi\nline'\n@(a|b)#multi\nline\n" ++
            "$ echo test(N)#'multi\nline'\ntest(N)#multi\nline\n" ++
            "$ echo $(printf %s @(a|b)#2 | wc -c)\n8\n" ++
            "$ echo @(a|\nb)#2\n@(a|\nb)#2\n" ++
            "$ echo @(#a|b)#2 'x\ny'\n@(#a|b)#2 x\ny\n" ++
            "$ echo 'a'(N)#'q\nr'\na(N)#q\nr\n" ++
            "$ echo @\\\n(a|b)#'q\nr'\n@(a|b)#q\nr\n" ++
            "$ echo next\nnext\n",
        "echo @( )#'q\nr'\n" ++
            "echo *()#'q\nr'\n" ++
            "echo @(a|b)#'multi\nline'\n" ++
            "echo test(N)#'multi\nline'\n" ++
            "echo $(printf %s @(a|b)#2 | wc -c)\n" ++
            "echo @(a|\nb)#2\n" ++
            "echo @(#a|b)#2 'x\ny'\n" ++
            "echo 'a'(N)#'q\nr'\n" ++
            "echo @\\\n(a|b)#'q\nr'\n" ++
            "echo next\n",
    );
    // An array's `(` and a function's empty `()` open no pattern, so a `#`
    // after their `)` starts a comment and its `'` opens no quote. bash and
    // zsh read `a=(1 2) #x 'q` and `f()# don't` so, bash reads `f( )# don't`
    // so, and zsh reads `a=(1 2)#x 'q` and `a+=(3)#x 'q` as an array and a
    // comment, as the tool rows do. Each command ends at its line.
    try expectPromptedCommands(
        "$ a=(1 2) #x 'q\nout\n" ++
            "$ a=(1 2)#x 'q\nout\n" ++
            "$ a+=(3)#x 'q\nout\n" ++
            "$ f()# don't\nout\n" ++
            "$ f( )# don't\nout\n" ++
            "$ echo next\nnext\n",
        "a=(1 2) #x 'q\n" ++
            "a=(1 2)#x 'q\n" ++
            "a+=(3)#x 'q\n" ++
            "f()# don't\n" ++
            "f( )# don't\n" ++
            "echo next\n",
    );
}

test "a redirection's target name=( ) is a pattern, also after a blank, so a # after its ) starts no comment" {
    // zsh reads `> a=(x)#'q<newline>r'` as it reads `>a=(x)#'q<newline>r'`:
    // the `#` is part of the target, and its `'` opens a quote that the next
    // line closes.
    try expectPromptedCommands(
        "$ echo hi > a=(x)#'q\nr'\nout\n" ++
            "$ echo hi >| a=(x)#'q\nr'\nout\n" ++
            "$ echo next\nnext\n",
        "echo hi > a=(x)#'q\nr'\n" ++
            "echo hi >| a=(x)#'q\nr'\n" ++
            "echo next\n",
    );
}

test "an array after a here-string's - keeps its comment rule, so its ' opens no quote" {
    // zsh reads `<<<- a=(1 2)#x 'q` as the here-string `-`, an array, and a
    // comment, as it reads `a=(1 2)#x 'q`, so the command ends at its line.
    try expectPromptedCommands(
        "$ <<<- a=(1 2)#x 'q\nout\n" ++
            "$ echo next\nnext\n",
        "<<<- a=(1 2)#x 'q\n" ++
            "echo next\n",
    );
}

test "a \\ before a ksh pattern's operator makes its ( a function's (), so the # after its ) starts a comment" {
    // bash reads `f\@()`, `f\@( )`, and `f\*()` as a function's empty `()`,
    // also past a line continuation, so the `#` after the `)` starts a
    // comment and its `'` opens no quote. zsh reads `f\@()` so too. After
    // `\\`, the `@` is an operator again: bash with extglob reads
    // `f\\@()#'q` as a pattern, whose `'` opens a quote that the next line
    // closes. The other lines are output.
    try expectPromptedCommands(
        "$ f\\@()# don't\nout\n" ++
            "$ f\\@( )# don't\nout\n" ++
            "$ f\\*()# don't\nout\n" ++
            "$ f\\@\\\n()# don't\nout\n" ++
            "$ echo f\\\\@()#'q\nr'\nf\\@()#q\nr\n" ++
            "$ echo next\nnext\n",
        "f\\@()# don't\n" ++
            "f\\@( )# don't\n" ++
            "f\\*()# don't\n" ++
            "f\\@\\\n()# don't\n" ++
            "echo f\\\\@()#'q\nr'\n" ++
            "echo next\n",
    );
    // The same holds for `?`, `+`, and `!`.
    try expectPromptedCommands(
        "$ f\\?()# don't\nout\n" ++
            "$ f\\+( )# don't\nout\n" ++
            "$ f\\!()# don't\nout\n" ++
            "$ echo f\\\\+()#'q\nr'\nf\\+()#q\nr\n" ++
            "$ echo next\nnext\n",
        "f\\?()# don't\n" ++
            "f\\+( )# don't\n" ++
            "f\\!()# don't\n" ++
            "echo f\\\\+()#'q\nr'\n" ++
            "echo next\n",
    );
}

test "a blank or an operator that a \\ quotes is part of the word before a # or a (" {
    // bash and zsh read `x\ #'q` and `x\;#'q` as one word each, whose `'`
    // opens a quote that the next line closes, and zsh with extendedglob
    // reads `(#qN)` right after `x\ ` as the word's glob qualifier. After
    // `\\` the blank ends the word, so `# don't` is a comment. The other
    // lines are output.
    try expectPromptedCommands(
        "$ echo x\\ #'q\nr'\nx #q\nr\n" ++
            "$ echo x\\;#'q\nr'\nx;#q\nr\n" ++
            "$ echo x\\ (#qN)#'q\nr'\nout\n" ++
            "$ echo x\\\\ # don't\nx\\\n" ++
            "$ echo next\nnext\n",
        "echo x\\ #'q\nr'\n" ++
            "echo x\\;#'q\nr'\n" ++
            "echo x\\ (#qN)#'q\nr'\n" ++
            "echo x\\\\ # don't\n" ++
            "echo next\n",
    );
}

test "a line continuation in a pattern's, an array's, or a function's ( changes nothing" {
    // bash takes each `\` and newline out before it reads words, so each
    // command reads as it does on one line. bash with extglob reads `@( )`,
    // `@()`, and `*()` as patterns, so the `'` after each `#` opens a quote
    // that the next line closes, and in `$(...)` the `)` after `#2 | wc -c`
    // closes the substitution. zsh reads `test(\<newline>N)` as `test(N)`.
    try expectPromptedCommands(
        "$ echo a1 @\\\n( )#'q\nr'\na1 @( )#q\nr\n" ++
            "$ echo a2 *\\\n()#'q\nr'\na2 *()#q\nr\n" ++
            "$ echo a3 @\\\n\\\n()#'q\nr'\na3 @()#q\nr\n" ++
            "$ echo a4 $(printf %s @\\\n( )#2 | wc -c)\na4 6\n" ++
            "$ echo a5 test(\\\nN)#'q\nr'\na5 test(N)#q\nr\n" ++
            "$ echo next\nnext\n",
        "echo a1 @\\\n( )#'q\nr'\n" ++
            "echo a2 *\\\n()#'q\nr'\n" ++
            "echo a3 @\\\n\\\n()#'q\nr'\n" ++
            "echo a4 $(printf %s @\\\n( )#2 | wc -c)\n" ++
            "echo a5 test(\\\nN)#'q\nr'\n" ++
            "echo next\n",
    );
    // An array's `(` opens no pattern, also when a line continuation splits
    // its name, `+`, `=`, and `(`, so a `#` that starts a word in it starts
    // a comment, and its `'` opens no quote: bash prints 2 for each. bash
    // reads a function's empty `()` with a line continuation among its
    // blanks so too, so the `#` after its `)` starts a comment. Each command
    // ends at its `)` or its line.
    try expectPromptedCommands(
        "$ echo b1 $(a=\\\n(1 # 'q\n2); echo \"${#a[@]}\")\nb1 2\n" ++
            "$ echo b2 $(a\\\n=(1 # 'q\n2); echo \"${#a[@]}\")\nb2 2\n" ++
            "$ echo b3 $(a+\\\n=(1 # 'q\n2); echo \"${#a[@]}\")\nb3 2\n" ++
            "$ echo b4 $(fi\\\nles=(1 # 'q\n2); echo \"${#files[@]}\")\nb4 2\n" ++
            "$ f(\\\n)# don't\nout\n" ++
            "$ f( \\\n )# don't\nout\n" ++
            "$ f(\t\\\n\\\n)# don't\nout\n" ++
            "$ echo next\nnext\n",
        "echo b1 $(a=\\\n(1 # 'q\n2); echo \"${#a[@]}\")\n" ++
            "echo b2 $(a\\\n=(1 # 'q\n2); echo \"${#a[@]}\")\n" ++
            "echo b3 $(a+\\\n=(1 # 'q\n2); echo \"${#a[@]}\")\n" ++
            "echo b4 $(fi\\\nles=(1 # 'q\n2); echo \"${#files[@]}\")\n" ++
            "f(\\\n)# don't\n" ++
            "f( \\\n )# don't\n" ++
            "f(\t\\\n\\\n)# don't\n" ++
            "echo next\n",
    );
    // `/copy` also joins a line that ends in `\` and a CRLF line ending.
    try expectPromptedCommands(
        "$ echo c1 @\\\r\n( )#'q\r\nr'\r\nc1 @( )#q\r\nr\r\n" ++
            "$ echo c2 $(a=\\\r\n(1 # 'q\r\n2); echo \"${#a[@]}\")\r\nc2 2\r\n" ++
            "$ f(\\\r\n)# don't\r\nout\r\n" ++
            "$ echo next\r\nnext\r\n",
        "echo c1 @\\\r\n( )#'q\r\nr'\r\n" ++
            "echo c2 $(a=\\\r\n(1 # 'q\r\n2); echo \"${#a[@]}\")\r\n" ++
            "f(\\\r\n)# don't\r\n" ++
            "echo next\r\n",
    );
}

test "a long command keeps the end of its joined text, so an array after it opens no pattern" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    // A command far longer than the joined text it keeps: after the older
    // text goes, the arrays at its end, one with a 100-byte name, still open
    // no pattern, so the `#` in each starts a comment and its `'` opens no
    // quote, and the `)` on the last line closes the `$(...)`.
    var words: std.ArrayList(u8) = .empty;
    defer words.deinit(alloc);
    for (0..100) |_| try words.appendSlice(alloc, "word \\\n");
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(alloc);
    try name.appendNTimes(alloc, 'n', 100);
    const command = "echo $(echo {s}; a=\\\n(1 # 'q\n2); {s}\\\n=(1 # 'q\n2); echo 2)\n";
    try body.print(alloc, "$ " ++ command ++ "out\n$ echo next\nnext\n", .{ words.items, name.items });
    try expected.print(alloc, command ++ "echo next\n", .{ words.items, name.items });
    try expectPromptedCommands(body.items, expected.items);
}

test "a run of \\ that the joined text's cut splits keeps its parity, so a ksh operator after it reads as bash reads it" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(alloc);
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(alloc);
    // The joined text keeps its newer half past 256 bytes, so with these
    // lengths the cut falls in the run of `\` or right after it. bash with
    // extglob reads an odd run before `@` as escaped `\` and an escaped `@`,
    // so `@()` is a function's `()` and the `#` after it starts a comment.
    // It reads an even run as escaped `\` only, so `@()` is a pattern, and
    // the `'` after its `#` opens a quote that the next line closes.
    for ([_]usize{ 0, 1, 64, 100, 122, 126, 127, 128, 129, 200 }) |lead| {
        for ([_]usize{ 127, 128, 129, 130, 131, 255, 256 }) |count| {
            body.clearRetainingCapacity();
            expected.clearRetainingCapacity();
            command.clearRetainingCapacity();
            const odd = count % 2 == 1;
            if (!odd) try command.appendSlice(alloc, "echo ");
            try command.appendNTimes(alloc, 'a', lead);
            try command.appendNTimes(alloc, '\\', count);
            try command.appendSlice(alloc, if (odd) "@()# don't\n" else "@()#'q\nr'\n");
            try body.print(alloc, "$ {s}out\nr\n$ echo next\nnext\n", .{command.items});
            try expected.print(alloc, "{s}echo next\n", .{command.items});
            expectPromptedCommands(body.items, expected.items) catch |err| {
                std.debug.print("lead: {d}, backslashes: {d}\n", .{ lead, count });
                return err;
            };
        }
    }
}

test "nesting deeper than ShellCommand.max_depth ends the command at its line" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, "$ echo ");
    for (0..ShellCommand.max_depth + 1) |_| try body.appendSlice(alloc, "\"$(");
    const first_line_end = body.items.len;
    try body.appendSlice(alloc, "\noutput\n$ echo after\n");
    const expected = try std.mem.concat(alloc, u8, &.{ body.items[2..first_line_end], "\necho after\n" });
    defer alloc.free(expected);
    try expectPromptedCommands(body.items, expected);
}

test "allocation failures in command targets release everything" {
    const Case = struct {
        fn run(alloc: std.mem.Allocator) !void {
            const targets = try collect(alloc, &.{"```sh\necho plain\n```\n" ++
                "```bash\n# setup\n$ npm test \\\n  --watch\nok\n```\n" ++
                "```\n$ make\nbuilt\n```\n" ++
                "```python\n$ echo hi\n```\n\n" ++
                "    indented\n\n\n"});
            defer free(alloc, targets);
        }
    };
    try std.testing.checkAllAllocationFailures(@import("../shared/testing_allocator.zig").no_resize, Case.run, .{});
}

test "three replies extract owned targets in appearance order" {
    const replies = [_][]const u8{
        "> Once upon a time...\r\n> the end\r\n\r\n| A | B | C |\r\n| - | - | - |\r\n| 1 | 2 | 3 |\r\n",
        "# Second heading\n\n- [x] One item\n- Two items\n\n    indented code\n    more code\n",
        "Older heading\n---\n\n> Old quote\ncontinued lazily\n\n```sh\nfind . -name ...\n```",
    };
    const targets = try collect(std.testing.allocator, &replies);
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = replies[0] },
        .{ .name = "quote_once_upon_a_time", .text = "> Once upon a time...\r\n> the end\r\n" },
        .{ .name = "table_a_b_c", .text = "| A | B | C |\r\n| - | - | - |\r\n| 1 | 2 | 3 |\r\n" },
        .{ .name = "heading_second_heading", .text = "# Second heading\n" },
        .{ .name = "list_one_item", .text = "- [x] One item\n- Two items\n\n    indented code\n    more code\n" },
        .{ .name = "heading_older_heading", .text = "Older heading\n---\n" },
        .{ .name = "quote_old_quote", .text = "> Old quote\ncontinued lazily\n" },
        .{ .name = "cmd_find_name", .text = "find . -name ...\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "paragraphs definitions footnotes and thematic breaks use block boundaries" {
    const reply = "First paragraph\r\ncontinues here\r\nTerm\r\n: first\r\n: second\r\n" ++
        "```\r\ncode\r\n```\r\n: orphan\r\n\r\n" ++
        "[^id]: footnote body\r\n  continuation\r\n\tlast\r\n" ++
        "After footnote\r\n\r\n***\r\n\r\n***\r\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    const expected = [_]Target{
        .{ .name = "all", .text = reply },
        .{ .name = "paragraph_first_paragraph", .text = "First paragraph\r\ncontinues here\r\n" },
        .{ .name = "definition_term", .text = "Term\r\n: first\r\n: second\r\n" },
        .{ .name = "code_code", .text = "code\r\n" },
        .{ .name = "paragraph_orphan", .text = ": orphan\r\n" },
        .{ .name = "footnote_id", .text = "[^id]: footnote body\r\n  continuation\r\n\tlast\r\n" },
        .{ .name = "paragraph_after_footnote", .text = "After footnote\r\n" },
        .{ .name = "thematic_break", .text = "***\r\n" },
        .{ .name = "thematic_break_2", .text = "***\r\n" },
    };
    try std.testing.expectEqual(expected.len, targets.len);
    for (expected, targets) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.text, got.text);
    }
}

test "list retains nested items continuation blanks and nested fences" {
    const list = "1. Start\n   continuation\n   - nested\n     nested text\n\n" ++
        "     ```sh\n     echo hello\n     ```\n   ```sh\n   echo parent\n   ```\n\n2. Next\nlazy continuation\n";
    const reply = list ++ "\nOutside paragraph\n\n    standalone code\n    second line\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    try std.testing.expectEqual(@as(usize, 7), targets.len);
    try std.testing.expectEqualStrings("list_start", targets[1].name);
    try std.testing.expectEqualStrings(list, targets[1].text);
    try std.testing.expectEqualStrings("list_nested", targets[2].name);
    try std.testing.expectEqualStrings("- nested\n  nested text\n\n  ```sh\n  echo hello\n  ```\n", targets[2].text);
    try std.testing.expectEqualStrings("cmd_echo_hello", targets[3].name);
    try std.testing.expectEqualStrings("echo hello\n", targets[3].text);
    try std.testing.expectEqualStrings("cmd_echo_parent", targets[4].name);
    try std.testing.expectEqualStrings("echo parent\n", targets[4].text);
    try std.testing.expectEqualStrings("paragraph_outside_paragraph", targets[5].name);
    try std.testing.expectEqualStrings("code_standalone_code", targets[6].name);
    try std.testing.expectEqualStrings("standalone code\nsecond line\n", targets[6].text);
}

test "truncated names share a collision counter" {
    const alloc = std.testing.allocator;
    var targets: std.ArrayList(Target) = .empty;
    var names: Names = .{};
    defer {
        names.next_suffix.deinit(alloc);
        names.used.deinit(alloc);
        for (targets.items) |target| {
            alloc.free(target.name);
            alloc.free(target.text);
        }
        targets.deinit(alloc);
    }
    const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
    var content: [42]u8 = undefined;
    @memset(content[0..40], 'a');
    for (0..1000) |i| {
        content[40] = digits[i / digits.len];
        content[41] = digits[i % digits.len];
        try add(alloc, &targets, &names, .quote, &content, "");
        try add(alloc, &targets, &names, .quote, &content, "");
    }
    try std.testing.expectEqual(@as(usize, 2000), targets.items.len);
    const group = targets.items[0].name[0..suffix_group_len];
    try std.testing.expectEqual(@as(?usize, 1002), names.next_suffix.get(group));
    try std.testing.expect(std.mem.endsWith(u8, targets.items[1999].name, "_1001"));
}

test "names are bounded safe and collision suffixes do not shadow content" {
    const reply = "> \x1b]0;danger\x07 Once\n\n> \xe2\x98\x83\n\n> \xe2\x98\x83\n\n" ++
        "> abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz\n\n" ++
        "> abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz\n\n" ++
        "> a\n\n> a 2\n\n> a\n";
    const targets = try collect(std.testing.allocator, &.{reply});
    defer free(std.testing.allocator, targets);
    for (targets) |target| {
        try std.testing.expect(target.name.len <= max_name_len);
        for (target.name) |byte| try std.testing.expect(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_');
    }
    try std.testing.expectEqualStrings("quote", targets[2].name);
    try std.testing.expectEqualStrings("quote_2", targets[3].name);
    try std.testing.expectEqual(@as(usize, max_name_len), targets[4].name.len);
    try std.testing.expectEqual(@as(usize, max_name_len), targets[5].name.len);
    try std.testing.expectEqualStrings("quote_a", targets[6].name);
    try std.testing.expectEqualStrings("quote_a_2", targets[7].name);
    try std.testing.expectEqualStrings("quote_a_3", targets[8].name);
}

const max_fuzz_bytes = 4096;

test "copy picker previews describe blocks without keeping their payloads" {
    const alloc = std.testing.allocator;
    const reply = "First paragraph.\nMore text.\n\nSecond paragraph.\n\n" ++
        "```sh\n$ echo hello\nhello\n```\n\n" ++
        "| A | B |\n| - | - |\n| 1 | 2 |\n| 3 | 4 |\n";
    const rows = try collectPickerRows(alloc, reply);
    defer free(alloc, rows);
    const labels = [_][]const u8{ "Entire reply", "Paragraph 1", "Paragraph 2", "Code block", "Table" };
    const previews = [_][]const u8{ "", "First paragraph.", "Second paragraph.", "sh: $ echo hello", "A, B / 1, 2" };
    try std.testing.expectEqual(labels.len, rows.len);
    for (rows, labels, previews) |row, label, preview| {
        try std.testing.expectEqualStrings(label, row.name);
        try std.testing.expectEqualStrings(preview, row.preview);
        try std.testing.expectEqualStrings("", row.text);
    }
    const targets = try collect(alloc, &.{reply});
    defer free(alloc, targets);
    try std.testing.expectEqualStrings(reply, targets[0].text);
    try std.testing.expectEqualStrings("echo hello\n", targets[3].text);
    try std.testing.expectEqualStrings("| A | B |\n| - | - |\n| 1 | 2 |\n| 3 | 4 |\n", targets[4].text);
}

test "copy targets keep safe unique names and bounded text for fuzzed replies" {
    try std.testing.fuzz({}, fuzzCollect, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "```sh\n$ x=$(echo a\n# 1) don't\necho \"b\nc\"#d)\n$ y\nout\n```\n",
            "# Title\n\nIntro text.\n\n```bash\n# note\n$ npm test \\\n  --watch\nok\n```\n",
            "> quote\n> - item\n>   ```sh\n>   $ echo hi\n>   ```\n\x00| a | b |\n| - | - |\n| 1 | 2 |\n",
            "- one\n  - two\n    - three\n\n    indented\n\n\n[^1]: note\n  more\x00Term\n: definition\n\n---\n\n\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\n\x00older",
            "~~~~\n```\nunclosed\r\n",
            "```bash\n\r$ echo \"a # b\n c\" # d \\\nout\n$ x '\\\n' \\\\\n```\n",
            "```sh\n$ echo \"$(printf \"%s\" \"${x:-'y'}\" `a # b` $'c\\'d') # e\" \\\n$((1#2)) (f)\nout\n$ x=$(y # )\nz)\n```\n",
            "```sh\n$ echo @(a|@(#b|\nc))#'x\ny' $(ls test(#qN)#2 | wc -l) \\\n(d)#e\n$ a=(1 2)#z f( )# don't\nout\n```\n",
            "- [X]   ```python\n  def f():\n      return 1\n  ```\n- [ ]     ~~~\n          x\n  ~~~\n-   ```\n  y\n",
        }) ++ @import("fuzz_corpus").copy_targets.*),
    });
}

test "every saved input of the copy_targets fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").copy_targets, max_fuzz_bytes);
}

/// Splits the input at NUL bytes into at most three replies, newest first.
fn fuzzCollect(_: void, smith: *std.testing.Smith) !void {
    var input: [max_fuzz_bytes]u8 = undefined;
    const len = smith.slice(&input);
    var replies: [3][]const u8 = undefined;
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, input[0..len], 0);
    while (count < replies.len) : (count += 1) replies[count] = parts.next() orelse break;
    const alloc = std.testing.allocator;
    try expectTargetProperties(alloc, replies[0..count]);
    if (count > 0) {
        const rows = try collectPickerRows(alloc, replies[0]);
        defer free(alloc, rows);
        const targets = try collect(alloc, replies[0..1]);
        defer free(alloc, targets);
        try std.testing.expectEqual(targets.len, rows.len);
        for (rows) |row| try std.testing.expect(row.preview.len <= max_preview_bytes);
    }
}

/// `all` comes first with the newest reply's bytes. Every name is 1 to 48
/// bytes of lowercase ASCII letters, digits, and `_`, starts with a letter,
/// and is unique, so `/copy <name>` picks one target and draws safely. No
/// target is longer than the longest reply, and all targets together hold at
/// most one copy of each reply byte per nesting level plus `all`.
fn expectTargetProperties(alloc: std.mem.Allocator, replies: []const []const u8) !void {
    const targets = try collect(alloc, replies);
    defer free(alloc, targets);
    try std.testing.expectEqualStrings("all", targets[0].name);
    try std.testing.expectEqualStrings(if (replies.len == 0) "" else replies[0], targets[0].text);

    var longest: usize = 0;
    var total: usize = 0;
    for (replies) |reply| {
        longest = @max(longest, reply.len);
        total += reply.len;
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);
    var copied: usize = 0;
    for (targets) |target| {
        try std.testing.expect(target.name.len > 0 and target.name.len <= max_name_len);
        try std.testing.expect(std.ascii.isLower(target.name[0]));
        for (target.name) |byte| try std.testing.expect(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '_');
        try std.testing.expect(try seen.fetchPut(alloc, target.name, {}) == null);
        try std.testing.expect(target.text.len <= longest);
        copied += target.text.len;
    }
    try std.testing.expect(targets.len <= max_targets);
    try std.testing.expect(copied <= (max_nesting + 2) * total);
}
