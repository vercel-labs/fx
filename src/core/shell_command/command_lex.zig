const std = @import("std");

/// The shell's blanks and newline. A `\r` is part of a word, as the shell reads it.
pub const whitespace = " \t\n";

const LexError = error{
    EmbeddedNul,
    InvalidUtf8,
    MalformedEscape,
    UnbalancedQuote,
};

const PipeSegment = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

pub const ArgvToken = struct {
    raw: []const u8,
    value: []u8,
    start: usize,
    end: usize,
    quoted: bool = false,
};

const Argv = struct {
    tokens: []ArgvToken = &.{},

    pub fn deinit(self: *Argv, alloc: std.mem.Allocator) void {
        for (self.tokens) |token| alloc.free(token.value);
        alloc.free(self.tokens);
        self.* = .{};
    }
};

const RedirectionKind = enum {
    read_path,
    write_path,
    read_write_path,
    unsupported,
};

const ShellScan = struct {
    in_single: bool = false,
    in_double: bool = false,
    escaped: bool = false,

    fn unquoted(self: *ShellScan, input: []const u8, index: usize) LexError!?u8 {
        const ch = input[index];
        if (self.escaped) {
            self.escaped = false;
            return null;
        }
        if (ch == '\\' and !self.in_single) {
            if (index + 1 >= input.len) return error.MalformedEscape;
            self.escaped = true;
            return null;
        }
        if (ch == '\'' and !self.in_double) {
            self.in_single = !self.in_single;
            return null;
        }
        if (ch == '"' and !self.in_single) {
            self.in_double = !self.in_double;
            return null;
        }
        if (self.in_single or self.in_double) return null;
        return ch;
    }

    fn finish(self: ShellScan) LexError!void {
        if (self.escaped) return error.MalformedEscape;
        if (self.in_single or self.in_double) return error.UnbalancedQuote;
    }
};

/// The first index at or after `i` that is not in a line continuation: the
/// shell removes each `\` and newline before it reads words, so `|\<newline>|`
/// is `||` and `$\<newline>(` opens `$(`.
pub fn skipLineContinuations(input: []const u8, i: usize) usize {
    var at = i;
    while (at + 1 < input.len and input[at] == '\\' and input[at + 1] == '\n') at += 2;
    return at;
}

/// The byte at or after `i` once line continuations are skipped, or 0 at
/// the end. `i` must not follow an escaping `\`.
pub fn byteAfterContinuations(input: []const u8, i: usize) u8 {
    const at = skipLineContinuations(input, i);
    return if (at < input.len) input[at] else 0;
}

/// Where the byte before `i` is once line continuations are skipped, or null
/// at the start. A newline after an escaped `\`, as in `a\\` and a newline,
/// is no continuation, so the backslashes before it are counted.
fn indexBeforeContinuations(input: []const u8, i: usize) ?usize {
    var at = i;
    while (at >= 2 and input[at - 1] == '\n' and input[at - 2] == '\\') {
        if (escapedAt(input, at - 2)) break;
        at -= 2;
    }
    return if (at > 0) at - 1 else null;
}

/// Where the words before `i` end once the line continuations right before
/// `i` are skipped, as the shell reads `a=\<newline>(` as `a=(`. A `\` that
/// another `\` quotes joins no lines.
pub fn endBeforeContinuations(input: []const u8, i: usize) usize {
    return if (indexBeforeContinuations(input, i)) |at| at + 1 else 0;
}

/// Whether the byte at `i` follows an odd run of backslashes, so one of
/// them quotes it.
fn escapedAt(input: []const u8, i: usize) bool {
    var backslashes: usize = 0;
    while (backslashes < i and input[i - 1 - backslashes] == '\\') backslashes += 1;
    return backslashes % 2 == 1;
}

/// Whether the byte at `i` ends a word: a blank, a newline, or an operator
/// (`word_delimiters`) that no `\` quotes. A quoted one is a byte of the
/// word, as the space of `x\ #y` and the `;` of `x\;(#qN)`.
pub fn delimitsWordAt(input: []const u8, i: usize) bool {
    return std.mem.findScalar(u8, word_delimiters, input[i]) != null and !escapedAt(input, i);
}

/// Whether the byte before `i` is a ksh pattern's operator that no `\`
/// quotes, so a `(` at `i` opens a pattern even when only blanks or nothing
/// come before its `)`, as bash with extglob reads `@( )` and `*()`. bash
/// reads `f\@()` as a function's `()`.
pub fn followsPatternOperator(input: []const u8, i: usize) bool {
    return i > 0 and std.mem.findScalar(u8, ksh_pattern_operators, input[i - 1]) != null and !escapedAt(input, i - 1);
}

/// Whether a `(` follows a word with no space, as a zsh glob qualifier or
/// a ksh pattern does, and is no function's empty `()`. The words before
/// the `(` end at `before`, and `after` is the byte after it. A blank or an
/// operator that a `\` quotes is the word's last byte, as in `x\ (#qN)`.
pub fn qualifiesWordAt(command: []const u8, before: usize, after: usize) bool {
    if (before == 0) return false;
    if (delimitsWordAt(command, before - 1)) return false;
    return patternAfterWord(command, before, after);
}

/// Whether a `(` right after a word's last byte opens a pattern: it is no
/// function's empty `()`, which may hold blanks and line continuations, as
/// in `f( )`. After a ksh pattern's `@`, `?`, `*`, `+`, or `!` that no `\`
/// quotes, bash with extglob reads `( )` and `()` as a pattern too. The
/// word ends at `before`, and `after` is the byte after the `(`.
fn patternAfterWord(command: []const u8, before: usize, after: usize) bool {
    if (followsPatternOperator(command, before)) return true;
    var next = after;
    while (true) {
        var at = skipLineContinuations(command, next);
        while (at < command.len and (command[at] == ' ' or command[at] == '\t')) at += 1;
        if (at == next) break;
        next = at;
    }
    return next < command.len and command[next] != ')';
}

/// Whether the `(` at `open` opens a ksh pattern or a zsh glob qualifier,
/// as in `@(a|b)`, `*( )`, `test(N)`, or `'a'(N)`, whose `)` the word goes
/// on after, so a `#` in it or right after it starts no comment. The
/// caller's own scan knows that the byte before the `(`, past line
/// continuations, is a word's: a blank or an operator that a `\` quotes,
/// as in `/tmp\ (N)`, and the `)` of a `$( )` or of a pattern, as in
/// `$(echo /tmp)(N)` or `/tmp(N)(.)`, are. An array's `(`, as in `a=(`,
/// and a function's empty `()` open none. When a comment ends the line
/// before, `command` starts at that comment's newline: a `\` at the end of
/// a comment joins no line, so the look-back for an array's name stops there.
pub fn opensPatternAfterWordAt(command: []const u8, open: usize) bool {
    const before = endBeforeContinuations(command, open);
    return !opensArrayAt(command, before) and patternAfterWord(command, before, open + 1);
}

/// Whether the `|` or `&` at `i` joins the `>` before it, past line
/// continuations, into `>|` or `>&`. An escaped `\>` is a plain byte, so
/// the `|` after it is a pipe and the `&` a background job.
fn followsRedirect(input: []const u8, i: usize) bool {
    return followsAngle(input, i, ">");
}

pub fn pipe_segments(alloc: std.mem.Allocator, command: []const u8) ![]PipeSegment {
    try check_input(command);

    var segments: std.ArrayList(PipeSegment) = .empty;
    errdefer segments.deinit(alloc);

    var scan: ShellScan = .{};
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = try scan.unquoted(command, i) orelse continue;

        if (ch == '|') {
            if (followsRedirect(command, i)) continue;
            const next = skipLineContinuations(command, i + 1);
            if (next < command.len and command[next] == '|') {
                i = next;
                continue;
            }
            try segments.append(alloc, trim_segment(command, segment_start, i));
            segment_start = i + 1;
        }
    }

    try scan.finish();
    try segments.append(alloc, trim_segment(command, segment_start, command.len));
    return segments.toOwnedSlice(alloc);
}

/// `text` without the blanks, newlines, and line continuations at its ends,
/// which run no command, as trim_segment cuts a pipe segment.
pub fn trimCommand(text: []const u8) []const u8 {
    return trim_segment(text, 0, text.len).text;
}

/// The segment without the blanks, newlines, and line continuations at its
/// ends, which run no command. An escaped blank, as in `x\ `, is part of the
/// last word, and a `\` and newline go together, so the segment never ends
/// in a `\` that escapes nothing.
fn trim_segment(command: []const u8, raw_start: usize, raw_end: usize) PipeSegment {
    const segment = command[0..raw_end];
    var start = raw_start;
    while (start < raw_end) {
        const next = skipLineContinuations(segment, start);
        if (next != start) {
            start = next;
        } else if (is_whitespace(command[start])) {
            start += 1;
        } else break;
    }
    var end = raw_end;
    while (end > start) {
        const last = end - 1;
        if (!escapedAt(command, last)) {
            if (!is_whitespace(command[last])) break;
            end = last;
        } else if (command[last] == '\n' and last > start) {
            end = last - 1;
        } else break;
    }
    return .{ .text = command[start..end], .start = start, .end = end };
}

/// Returns the commands a line runs in sequence or side by side: the parts
/// between unquoted `;`, `&`, `&&`, `||`, `|`, and newlines, with grouping
/// `(`, `)`, `{`, and `}` trimmed from each part's edges. Quoted and escaped
/// operators stay inside their part, and redirections such as `2>&1` do not
/// split. A line the scanner cannot read, such as one with an unbalanced
/// quote, ends the walk after the parts already returned. Each part borrows
/// the line.
pub fn list_commands(command: []const u8) ListCommands {
    return .{ .command = command };
}

const ListCommands = struct {
    command: []const u8,
    start: usize = 0,
    index: usize = 0,
    scan: ShellScan = .{},
    done: bool = false,

    pub fn next(self: *ListCommands) ?[]const u8 {
        while (self.nextPart()) |part| {
            const trimmed = std.mem.trim(u8, part, whitespace ++ "(){}");
            if (trimmed.len != 0) return trimmed;
        }
        return null;
    }

    fn nextPart(self: *ListCommands) ?[]const u8 {
        if (self.done) return null;
        const command = self.command;
        while (self.index < command.len) {
            const i = self.index;
            self.index += 1;
            const ch = (self.scan.unquoted(command, i) catch {
                self.done = true;
                return null;
            }) orelse continue;
            switch (ch) {
                ';', '\n' => {},
                '&' => {
                    if (i + 1 < command.len and command[i + 1] == '>') continue;
                    if (i > 0 and command[i - 1] == '>') continue;
                    if (i + 1 < command.len and command[i + 1] == '&') self.index += 1;
                },
                '|' => {
                    if (i > 0 and command[i - 1] == '>') continue;
                    if (i + 1 < command.len and command[i + 1] == '|') self.index += 1;
                },
                else => continue,
            }
            const part = command[self.start..i];
            self.start = self.index;
            return part;
        }
        self.done = true;
        self.scan.finish() catch return null;
        return command[self.start..];
    }
};

/// Conservative shell-shape detector for syntax that needs a real shell parser.
/// It recognizes common unquoted compound/subshell ASCII metacharacters only;
/// it intentionally does not model every POSIX shell grammar production.
pub fn unsafe_compound_indicator(command: []const u8) bool {
    if (check_input(command)) |_| {} else |_| return true;

    var scan: ShellScan = .{};
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const maybe_ch = scan.unquoted(command, i) catch return true;
        const ch = maybe_ch orelse continue;

        if (ch == '$' and byteAfterContinuations(command, i + 1) == '(') return true;
        if (ch == '`') return true;
        if (ch == '(' or ch == ')' or ch == '{' or ch == '}') return true;
        if (ch == ';' or ch == '\n') return true;
        if (ch == '&') {
            if (byteAfterContinuations(command, i + 1) == '>') continue;
            if (followsRedirect(command, i)) continue;
            return true;
        }
        if (ch == '|' and byteAfterContinuations(command, i + 1) == '|') return true;
    }
    scan.finish() catch return true;
    return false;
}

pub fn tokenize_argv(alloc: std.mem.Allocator, command: []const u8) !Argv {
    try check_input(command);

    var tokens: std.ArrayList(ArgvToken) = .empty;
    errdefer {
        for (tokens.items) |token| alloc.free(token.value);
        tokens.deinit(alloc);
    }
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(alloc);

    var token_start: usize = 0;
    var token_active = false;
    var token_quoted = false;
    var in_single = false;
    var in_double = false;

    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];

        if (!in_single and !in_double) {
            if (is_whitespace(ch)) {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                token_active = false;
                token_quoted = false;
                i += 1;
                continue;
            }

            if (redirection_operator(command, i)) |op| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op.len, op.value);
                token_active = false;
                token_quoted = false;
                i += op.len;
                continue;
            }

            if (control_operator_len(command, i)) |op_len| {
                if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, i, token_quoted);
                try append_operator_token(alloc, &tokens, command, i, i + op_len, control_operator_value(command, i, op_len));
                token_active = false;
                token_quoted = false;
                i += op_len;
                continue;
            }
        }

        // A backslash before a newline, outside single quotes, continues the
        // line: the shell removes both before it splits words, so they start
        // no word and add nothing to one.
        if (ch == '\\' and !in_single and i + 1 < command.len and command[i + 1] == '\n') {
            i += 2;
            continue;
        }

        if (!token_active) {
            token_start = i;
            token_active = true;
        }

        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            token_quoted = true;
            i += 1;
            continue;
        }
        if (ch == '\\' and !in_single) {
            if (i + 1 >= command.len) return error.MalformedEscape;
            const next = command[i + 1];
            // Inside double quotes, a backslash quotes only `$`, `` ` ``, `"`,
            // and `\`; before a newline it continues the line, handled above.
            // Before any other character the shell keeps it.
            const keeps_backslash = in_double and switch (next) {
                '$', '`', '"', '\\' => false,
                else => true,
            };
            if (keeps_backslash) try value.append(alloc, ch);
            try value.append(alloc, next);
            i += 2;
            continue;
        }

        try value.append(alloc, ch);
        i += 1;
    }

    if (in_single or in_double) return error.UnbalancedQuote;
    if (token_active) try finish_token(alloc, &tokens, &value, command, token_start, command.len, token_quoted);
    return .{ .tokens = try tokens.toOwnedSlice(alloc) };
}

fn finish_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    value: *std.ArrayList(u8),
    command: []const u8,
    start: usize,
    end: usize,
    quoted: bool,
) !void {
    const owned = try alloc.dupe(u8, value.items);
    value.clearRetainingCapacity();
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
        .quoted = quoted,
    });
}

fn append_operator_token(
    alloc: std.mem.Allocator,
    tokens: *std.ArrayList(ArgvToken),
    command: []const u8,
    start: usize,
    end: usize,
    value: []const u8,
) !void {
    const owned = try alloc.dupe(u8, value);
    errdefer alloc.free(owned);
    try tokens.append(alloc, .{
        .raw = command[start..end],
        .value = owned,
        .start = start,
        .end = end,
    });
}

/// A redirection operator at `start`: how many bytes it spans, with the
/// line continuations between its bytes, and its value without them.
const RedirectionOperator = struct { len: usize, value: []const u8 };

/// The redirection operators, each before any that starts it.
pub const redirection_operators = [_][]const u8{ "&>>", "<<<", "&>", "<<", "<&", "<>", ">>", ">|", ">&", "<", ">" };

fn redirection_operator(input: []const u8, start: usize) ?RedirectionOperator {
    for (redirection_operators) |operator| {
        var at = start;
        for (operator, 0..) |byte, n| {
            // The shell removes each `\` and newline first, so `>\<newline>&` is `>&`.
            if (n > 0) at = skipLineContinuations(input, at);
            if (at >= input.len or input[at] != byte) break;
            at += 1;
        } else return .{ .len = at - start, .value = operator };
    }
    return null;
}

pub fn redirection_kind(value: []const u8) ?RedirectionKind {
    if (std.mem.eql(u8, value, "<")) return .read_path;
    if (std.mem.eql(u8, value, "<>")) return .read_write_path;
    if (std.mem.eql(u8, value, "<<") or std.mem.eql(u8, value, "<<<") or std.mem.eql(u8, value, "<&")) return .unsupported;

    if (std.mem.eql(u8, value, ">") or
        std.mem.eql(u8, value, ">>") or
        std.mem.eql(u8, value, ">|") or
        std.mem.eql(u8, value, "&>") or
        std.mem.eql(u8, value, "&>>") or
        std.mem.eql(u8, value, ">&"))
    {
        return .write_path;
    }
    return null;
}

/// The control operators that end a command in a list or a pipeline.
const list_operators = [_][]const u8{ ";", "|", "||", "&", "&&" };

/// The control operators that `tokenize_argv` gives as tokens of their own,
/// the ones control_operator_len reads: the list operators and the ones
/// that group commands.
pub const control_operators = list_operators ++ [_][]const u8{ "(", ")", "{", "}" };

/// Whether `value` is one of `list_operators`.
pub fn isListOperator(value: []const u8) bool {
    return isOneOf(&list_operators, value);
}

/// Whether `value` is one of `control_operators`.
pub fn isControlOperator(value: []const u8) bool {
    return isOneOf(&control_operators, value);
}

fn isOneOf(operators: []const []const u8, value: []const u8) bool {
    for (operators) |operator| {
        if (std.mem.eql(u8, operator, value)) return true;
    }
    return false;
}

/// The bytes that open a ksh pattern with the `(` right after them, as in
/// `@(a|b)`, `*( )`, or `!()`: bash with extglob reads such a `(` as a
/// pattern's even when only blanks or nothing come before its `)`.
const ksh_pattern_operators = "@?*+!";

/// The bytes after which a new word starts, so a `#` there starts a
/// comment: the shell's blanks and newline, and the bytes of its operators
/// and redirections.
pub const word_delimiters = whitespace ++ ";&|()<>";

/// Whether a `(` opens an array's words, as in `files=(a b)` or
/// `files+=(c)`. The words before the `(` end at `before_end`. A line
/// continuation may come before the `=` or the `+`, and in the name, as the
/// shell reads `files\<newline>+=(c)` as `files+=(c)`. A redirection's
/// target assigns nothing, so the `(` of `> a=(a|b)` or `>|a=(a|b)` opens no
/// array: zsh reads both as a file name pattern, as it reads `>a=(a|b)`.
pub fn opensArrayAt(command: []const u8, before_end: usize) bool {
    var start = endBeforeContinuations(command, before_end);
    if (start == 0 or command[start - 1] != '=') return false;
    start = endBeforeContinuations(command, start - 1);
    if (start > 0 and command[start - 1] == '+') start = endBeforeContinuations(command, start - 1);
    const name_end = start;
    // The name's first byte, which may be no digit: bash and zsh read
    // `1a=(x)` as no assignment.
    var first = start;
    while (start > 0 and (std.ascii.isAlphanumeric(command[start - 1]) or command[start - 1] == '_')) {
        first = start - 1;
        start = endBeforeContinuations(command, start - 1);
    }
    if (start == name_end or std.ascii.isDigit(command[first])) return false;
    if (start == 0) return true;
    // A blank or an operator that a `\` quotes is part of the word, as in
    // `x\ a=(`, so the name starts no word there.
    const delimiter = start - 1;
    if (std.mem.findScalar(u8, whitespace ++ ";&|(", command[delimiter]) == null or escapedAt(command, delimiter)) return false;
    return !startsRedirectionTarget(command, delimiter);
}

/// Whether the word after the byte at `i`, which no `\` quotes, is a
/// redirection's target: the byte is the last of the operator, as the `&`
/// of `>&` or the `|` of `>|`, or one of the blanks after it, as in `> a`.
fn startsRedirectionTarget(command: []const u8, i: usize) bool {
    var last = i;
    while (command[last] == ' ' or command[last] == '\t') {
        last = indexBeforeContinuations(command, last) orelse return false;
        // A quoted blank or operator is a byte of the word before.
        if (escapedAt(command, last)) return false;
    }
    return switch (command[last]) {
        '<', '>' => true,
        '&' => followsAngle(command, last, "<>"),
        '|' => followsAngle(command, last, ">"),
        // The `-` of `<<-`. After `<` or `<<<` the `-` is the target, so
        // `<<<- a=(1)` assigns an array, as bash and zsh read it.
        '-' => lessThansBefore(command, last) == 2,
        else => false,
    };
}

/// How many `<` that no `\` quotes come right before `i`, past line
/// continuations.
fn lessThansBefore(command: []const u8, i: usize) usize {
    var count: usize = 0;
    var at = i;
    while (indexBeforeContinuations(command, at)) |before| {
        if (command[before] != '<' or escapedAt(command, before)) break;
        count += 1;
        at = before;
    }
    return count;
}

/// Whether the byte before `i`, past line continuations, is one of
/// `angles` that no `\` quotes.
fn followsAngle(input: []const u8, i: usize, angles: []const u8) bool {
    const at = indexBeforeContinuations(input, i) orelse return false;
    return std.mem.findScalar(u8, angles, input[at]) != null and !escapedAt(input, at);
}

/// How many bytes the control operator at `start` spans: `||` and `&&` can
/// have line continuations between their two bytes. Null for other bytes.
fn control_operator_len(input: []const u8, start: usize) ?usize {
    return switch (input[start]) {
        ';', '(', ')', '{', '}' => 1,
        '|', '&' => blk: {
            const next = skipLineContinuations(input, start + 1);
            break :blk if (next < input.len and input[next] == input[start]) next + 1 - start else 1;
        },
        else => null,
    };
}

/// The value of the control operator at `start` that spans `len` bytes,
/// without the line continuations inside it.
fn control_operator_value(input: []const u8, start: usize, len: usize) []const u8 {
    if (len == 1) return input[start .. start + 1];
    return if (input[start] == '|') "||" else "&&";
}

pub fn is_safe_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_safe_env_name(token[0..eq]);
}

fn is_safe_env_name(name: []const u8) bool {
    return std.mem.eql(u8, name, "CI") or
        std.mem.eql(u8, name, "NODE_ENV") or
        std.mem.eql(u8, name, "BUN_ENV") or
        std.mem.eql(u8, name, "DENO_ENV") or
        std.mem.eql(u8, name, "PYTHONUNBUFFERED") or
        std.mem.eql(u8, name, "PYTHONWARNINGS") or
        std.mem.eql(u8, name, "RUST_LOG") or
        std.mem.eql(u8, name, "RUST_BACKTRACE") or
        std.mem.eql(u8, name, "TERM") or
        std.mem.eql(u8, name, "COLORTERM") or
        std.mem.eql(u8, name, "NO_COLOR") or
        std.mem.eql(u8, name, "FORCE_COLOR") or
        std.mem.eql(u8, name, "CLICOLOR") or
        std.mem.eql(u8, name, "CLICOLOR_FORCE") or
        std.mem.eql(u8, name, "LANG") or
        std.mem.eql(u8, name, "LC_ALL") or
        std.mem.eql(u8, name, "LC_CTYPE") or
        std.mem.eql(u8, name, "LC_MESSAGES") or
        std.mem.eql(u8, name, "TZ") or
        std.mem.eql(u8, name, "CC") or
        std.mem.eql(u8, name, "CXX") or
        std.mem.eql(u8, name, "AR") or
        std.mem.eql(u8, name, "AS") or
        std.mem.eql(u8, name, "LD") or
        std.mem.eql(u8, name, "CFLAGS") or
        std.mem.eql(u8, name, "CXXFLAGS") or
        std.mem.eql(u8, name, "CPPFLAGS") or
        std.mem.eql(u8, name, "LDFLAGS") or
        std.mem.eql(u8, name, "MAKEFLAGS") or
        std.mem.eql(u8, name, "CMAKE_BUILD_TYPE");
}

/// `word` as a POSIX shell reads it back as that one word: bare when it is
/// not empty and every byte is a letter, a digit, or one of `._/-`, and in
/// single quotes otherwise, with each `'` written as `'\''`. A word that
/// starts with `-` is still read as an option by the command it is passed
/// to. The caller owns the result.
pub fn quoteWord(alloc: std.mem.Allocator, word: []const u8) std.mem.Allocator.Error![]u8 {
    const bare = word.len > 0 and for (word) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "._/-", byte) == null) break false;
    } else true;
    if (bare) return alloc.dupe(u8, word);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (word) |byte| {
        if (byte == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, byte);
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

fn check_input(input: []const u8) LexError!void {
    if (std.mem.findScalar(u8, input, 0) != null) return error.EmbeddedNul;
    if (!std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
}

/// Whether `ch` is one of the shell's blanks or a newline, which end a word.
pub fn is_whitespace(ch: u8) bool {
    return std.mem.findScalar(u8, whitespace, ch) != null;
}

test "pipe_segments splits unquoted pipes" {
    const alloc = std.testing.allocator;
    const segments = try pipe_segments(alloc, "printf a | grep a | wc -l");
    defer alloc.free(segments);

    try std.testing.expectEqual(@as(usize, 3), segments.len);
    try std.testing.expectEqualStrings("printf a", segments[0].text);
    try std.testing.expectEqualStrings("grep a", segments[1].text);
    try std.testing.expectEqualStrings("wc -l", segments[2].text);
}

test "pipe_segments ignores quoted pipes" {
    const alloc = std.testing.allocator;
    const segments = try pipe_segments(alloc, "printf 'a|b' | grep \"c|d\"");
    defer alloc.free(segments);

    try std.testing.expectEqual(@as(usize, 2), segments.len);
    try std.testing.expectEqualStrings("printf 'a|b'", segments[0].text);
    try std.testing.expectEqualStrings("grep \"c|d\"", segments[1].text);
}

test "pipe_segments ignores escaped pipes" {
    const alloc = std.testing.allocator;
    const segments = try pipe_segments(alloc, "printf a\\|b | cat");
    defer alloc.free(segments);

    try std.testing.expectEqual(@as(usize, 2), segments.len);
    try std.testing.expectEqualStrings("printf a\\|b", segments[0].text);
}

test "pipe_segments does not split logical or" {
    const alloc = std.testing.allocator;
    const segments = try pipe_segments(alloc, "grep x file || true");
    defer alloc.free(segments);

    try std.testing.expectEqual(@as(usize, 1), segments.len);
    try std.testing.expectEqualStrings("grep x file || true", segments[0].text);
}

test "pipe_segments keeps overwrite pipe redirection within its segment" {
    const alloc = std.testing.allocator;
    const segments = try pipe_segments(alloc, "printf x >| out | cat");
    defer alloc.free(segments);

    try std.testing.expectEqual(@as(usize, 2), segments.len);
    try std.testing.expectEqualStrings("printf x >| out", segments[0].text);
    try std.testing.expectEqualStrings("cat", segments[1].text);
}

test "operators split by a line continuation read as the shell reads them" {
    // The shell removes each `\` and newline before it reads words, so
    // `|\<newline>|` is `||`, and `>\<newline>|` is still the `>|` redirection.
    const alloc = std.testing.allocator;
    const or_list = try pipe_segments(alloc, "false |\\\n| echo b");
    defer alloc.free(or_list);
    try std.testing.expectEqual(@as(usize, 1), or_list.len);
    const clobber = try pipe_segments(alloc, "printf x >\\\n| out | cat");
    defer alloc.free(clobber);
    try std.testing.expectEqual(@as(usize, 2), clobber.len);
    try std.testing.expectEqualStrings("cat", clobber[1].text);

    try std.testing.expect(unsafe_compound_indicator("false |\\\n| echo b"));
    try std.testing.expect(unsafe_compound_indicator("echo $\\\n(id)"));
    try std.testing.expect(!unsafe_compound_indicator("echo a >\\\n&2"));
    try std.testing.expect(!unsafe_compound_indicator("echo a &\\\n>out"));

    var argv = try tokenize_argv(alloc, "false |\\\n| echo b &\\\n& true");
    defer argv.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 6), argv.tokens.len);
    try std.testing.expectEqualStrings("||", argv.tokens[1].value);
    try std.testing.expectEqualStrings("|\\\n|", argv.tokens[1].raw);
    try std.testing.expectEqualStrings("&&", argv.tokens[4].value);
}

test "a redirection split by a line continuation is one operator token" {
    const alloc = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "echo a >\\\n&2", "echo a >& 2" },
        .{ "echo a >\\\n\\\n&2", "echo a >& 2" },
        .{ "printf x >\\\n| out", "printf x >| out" },
        .{ "echo a >\\\n>out", "echo a >> out" },
        .{ "echo a &\\\n>out", "echo a &> out" },
        .{ "echo a &\\\n>\\\n>out", "echo a &>> out" },
        .{ "cat <\\\n<EOF", "cat << EOF" },
        .{ "cat <\\\n<\\\n<hi", "cat <<< hi" },
        .{ "cat <\\\n&0", "cat <& 0" },
        .{ "cat <\\\n>f", "cat <> f" },
    }) |case| {
        var argv = try tokenize_argv(alloc, case[0]);
        defer argv.deinit(alloc);
        var values: std.ArrayList(u8) = .empty;
        defer values.deinit(alloc);
        for (argv.tokens, 0..) |token, n| {
            if (n > 0) try values.append(alloc, ' ');
            try values.appendSlice(alloc, token.value);
        }
        try std.testing.expectEqualStrings(case[1], values.items);
    }
    var argv = try tokenize_argv(alloc, "echo a >\\\n&2");
    defer argv.deinit(alloc);
    // The token's raw text keeps the bytes the shell read, continuation and all.
    try std.testing.expectEqualStrings(">\\\n&", argv.tokens[2].raw);

    // An escaped `\` before a newline is no continuation, so `>` stays alone.
    var plain = try tokenize_argv(alloc, "echo a >\\\\\n&2");
    defer plain.deinit(alloc);
    try std.testing.expectEqualStrings(">", plain.tokens[2].value);
    try std.testing.expectEqualStrings("\\", plain.tokens[3].value);
}

test "pipe_segments reports unbalanced quotes" {
    try std.testing.expectError(error.UnbalancedQuote, pipe_segments(std.testing.allocator, "printf 'x | cat"));
}

test "pipe_segments reports malformed trailing escapes" {
    try std.testing.expectError(error.MalformedEscape, pipe_segments(std.testing.allocator, "printf x\\"));
}

test "an escaped > before | or & is a plain byte, so | is a pipe and & a background job" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "ls \\>| grep", "printf x \\>\\\n| tr x y", "echo a\\\\\\>| cat" }) |command| {
        const segments = try pipe_segments(alloc, command);
        defer alloc.free(segments);
        try std.testing.expectEqual(@as(usize, 2), segments.len);
    }
    try std.testing.expect(unsafe_compound_indicator("ls \\>& foo"));
    try std.testing.expect(unsafe_compound_indicator("echo \\>\\\n& echo AFTER"));
    // After an escaped `\`, the `>` is an operator again.
    const clobber = try pipe_segments(alloc, "printf x \\\\>| out");
    defer alloc.free(clobber);
    try std.testing.expectEqual(@as(usize, 1), clobber.len);
    try std.testing.expect(!unsafe_compound_indicator("echo a \\\\>&2"));
}

test "a ksh pattern's operator that a \\ quotes is a plain byte" {
    for ([_]struct { before: []const u8, operator: bool }{
        .{ .before = "", .operator = false },
        .{ .before = "f", .operator = false },
        .{ .before = "echo @", .operator = true },
        .{ .before = "*", .operator = true },
        .{ .before = "x+", .operator = true },
        .{ .before = "x!", .operator = true },
        .{ .before = "x?", .operator = true },
        // bash reads `f\@()` as a function's `()`, and `f\\@()` as `f\`
        // and the pattern `@()`.
        .{ .before = "f\\@", .operator = false },
        .{ .before = "f\\*", .operator = false },
        .{ .before = "\\?", .operator = false },
        .{ .before = "f\\\\@", .operator = true },
        .{ .before = "f\\\\\\@", .operator = false },
    }) |case| {
        std.testing.expectEqual(case.operator, followsPatternOperator(case.before, case.before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{case.before});
            return err;
        };
    }
}

test "a ( right after a word opens a pattern, but an array's or a function's empty () opens none" {
    // Each `(` here follows a word's byte, as the caller's scan knows; the
    // last `(` of each command is the one asked about.
    for ([_]struct { command: []const u8, pattern: bool }{
        .{ .command = "echo @(a|b)", .pattern = true },
        .{ .command = "echo test(N)", .pattern = true },
        .{ .command = "echo 'a'(N)", .pattern = true },
        .{ .command = "echo @( )", .pattern = true },
        .{ .command = "echo *()", .pattern = true },
        .{ .command = "echo @\\\n(a|b)", .pattern = true },
        // zsh reads a glob qualifier after a quoted blank, after a `$( )`,
        // and after another qualifier.
        .{ .command = "echo /tmp\\ (N)", .pattern = true },
        .{ .command = "echo $(echo /tmp)(N)", .pattern = true },
        .{ .command = "echo /tmp(N)(.)", .pattern = true },
        .{ .command = "f()", .pattern = false },
        .{ .command = "f( )", .pattern = false },
        .{ .command = "f\\@()", .pattern = false },
        .{ .command = "a=(1 2)", .pattern = false },
        .{ .command = "a+=(1)", .pattern = false },
        .{ .command = "a\\\n=(1)", .pattern = false },
        // An array's name may start the slice, which starts at the newline
        // of the comment before.
        .{ .command = "\na=(1 # )", .pattern = false },
    }) |case| {
        const open = std.mem.findScalarLast(u8, case.command, '(').?;
        std.testing.expectEqual(case.pattern, opensPatternAfterWordAt(case.command, open)) catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
}

test "the look-back finds no word before a ( after a blank or an operator that no \\ quotes" {
    for ([_]struct { command: []const u8, follows: bool }{
        .{ .command = "(cd x)", .follows = false },
        .{ .command = "echo x;(cd x)", .follows = false },
        .{ .command = "echo x (cd x)", .follows = false },
        // A blank or an operator that a `\` quotes is the word's last byte,
        // so zsh reads `(#qN)` as its glob qualifier. After `\\` the blank
        // ends the word again.
        .{ .command = "echo x\\ (#qN)", .follows = true },
        .{ .command = "echo x\\;(#qN)", .follows = true },
        .{ .command = "echo x\\\\ (cd x)", .follows = false },
    }) |case| {
        const open = std.mem.findScalarLast(u8, case.command, '(').?;
        std.testing.expectEqual(case.follows, qualifiesWordAt(case.command, endBeforeContinuations(case.command, open), open + 1)) catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
}

test "pipe segments keep a line continuation and an escaped blank whole at their ends, so each one lexes" {
    const alloc = std.testing.allocator;
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "ls \\>| grep", &.{ "ls \\>", "grep" } },
        .{ "printf x \\>\\\n| tr x y", &.{ "printf x \\>", "tr x y" } },
        .{ "printf x \\>\\\n\\\n| tr x y", &.{ "printf x \\>", "tr x y" } },
        .{ "echo a\\\\\\>| cat", &.{ "echo a\\\\\\>", "cat" } },
        .{ "\\>| grep", &.{ "\\>", "grep" } },
        .{ "printf x\\ | cat", &.{ "printf x\\ ", "cat" } },
        .{ "ls |\\\n grep x", &.{ "ls", "grep x" } },
        .{ "printf x\\\t| cat", &.{ "printf x\\\t", "cat" } },
        .{ "printf x\\   | cat", &.{ "printf x\\ ", "cat" } },
        .{ "ls | \\  | cat", &.{ "ls", "\\ ", "cat" } },
        // An even run of backslashes quotes no newline or blank after it, and
        // an odd run quotes the last one.
        .{ "echo a\\\\\n| cat", &.{ "echo a\\\\", "cat" } },
        .{ "echo a\\\\\\\n| cat", &.{ "echo a\\\\", "cat" } },
        .{ "echo a\\\\ | cat", &.{ "echo a\\\\", "cat" } },
        .{ "echo a\\\\\\ | cat", &.{ "echo a\\\\\\ ", "cat" } },
        // A segment of only line continuations is empty.
        .{ "\\\n", &.{""} },
        .{ "ls | \\\n\\\n", &.{ "ls", "" } },
    }) |case| {
        const segments = try pipe_segments(alloc, case[0]);
        defer alloc.free(segments);
        try std.testing.expectEqual(case[1].len, segments.len);
        for (segments, case[1]) |segment, text| {
            try std.testing.expectEqualStrings(text, segment.text);
            var argv = try tokenize_argv(alloc, segment.text);
            argv.deinit(alloc);
        }
    }

    // The shell runs `printf x '>'` and `printf 'x '`.
    for ([_]struct { []const u8, []const u8 }{
        .{ "printf x \\>\\\n| tr x y", ">" },
        .{ "printf x\\ | cat", "x " },
    }) |case| {
        const segments = try pipe_segments(alloc, case[0]);
        defer alloc.free(segments);
        var argv = try tokenize_argv(alloc, segments[0].text);
        defer argv.deinit(alloc);
        try std.testing.expectEqualStrings(case[1], argv.tokens[argv.tokens.len - 1].value);
    }
}

test "pipe_segments rejects embedded nul and invalid utf8" {
    try std.testing.expectError(error.EmbeddedNul, pipe_segments(std.testing.allocator, "cat \x00 file"));
    try std.testing.expectError(error.InvalidUtf8, pipe_segments(std.testing.allocator, "cat \xff"));
}

test "quoteWord leaves plain words bare and reads back every hostile word as one" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "github", "my-server_2", "/tmp/a.b", "v1.2" }) |word| {
        const quoted = try quoteWord(alloc, word);
        defer alloc.free(quoted);
        try std.testing.expectEqualStrings(word, quoted);
    }
    const hostile = [_][]const u8{ "", "x; touch /tmp/p #", "$(id)", "`id`", "it's", "a\"b", "two words", "line\nbreak", "~/x", "a|b&c>d<e", "*?[x]", "\\", "car\rriage" };
    for (hostile) |word| {
        const quoted = try quoteWord(alloc, word);
        defer alloc.free(quoted);
        try std.testing.expect(quoted[0] == '\'');
        const command = try std.mem.concat(alloc, u8, &.{ "fx mcp approve ", quoted });
        defer alloc.free(command);
        var argv = try tokenize_argv(alloc, command);
        defer argv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), argv.tokens.len);
        try std.testing.expectEqualStrings(word, argv.tokens[3].value);
    }
}

test "tokenize_argv decodes single and double quoted tokens" {
    var argv = try tokenize_argv(std.testing.allocator, "grep 'hello world' \"file name.txt\"");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), argv.tokens.len);
    try std.testing.expectEqualStrings("hello world", argv.tokens[1].value);
    try std.testing.expectEqualStrings("file name.txt", argv.tokens[2].value);
    try std.testing.expect(argv.tokens[1].quoted);
}

test "tokenize_argv keeps a double-quoted backslash unless it quotes a special character" {
    var argv = try tokenize_argv(std.testing.allocator, "printf \"a\\&b\" \"\\$x \\` \\\" \\\\\" a\\&b");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), argv.tokens.len);
    try std.testing.expectEqualStrings("a\\&b", argv.tokens[1].value);
    try std.testing.expectEqualStrings("$x ` \" \\", argv.tokens[2].value);
    try std.testing.expectEqualStrings("a&b", argv.tokens[3].value);
}

test "tokenize_argv reads a backslash before a newline as a line continuation" {
    // The shell passes `ab`, `ab`, and `c`: the continuation between words
    // joins nothing and starts no empty word.
    var argv = try tokenize_argv(std.testing.allocator, "printf \"a\\\nb\" a\\\nb \\\n c");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), argv.tokens.len);
    try std.testing.expectEqualStrings("ab", argv.tokens[1].value);
    try std.testing.expectEqualStrings("ab", argv.tokens[2].value);
    try std.testing.expectEqualStrings("c", argv.tokens[3].value);
}

test "tokenize_argv preserves raw byte offsets" {
    var argv = try tokenize_argv(std.testing.allocator, "  cat 'a b'");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), argv.tokens[0].start);
    try std.testing.expectEqual(@as(usize, 5), argv.tokens[0].end);
    try std.testing.expectEqualStrings("'a b'", argv.tokens[1].raw);
}

test "tokenize_argv handles escaped spaces without splitting" {
    var argv = try tokenize_argv(std.testing.allocator, "cat file\\ name.txt");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), argv.tokens.len);
    try std.testing.expectEqualStrings("file name.txt", argv.tokens[1].value);
    try std.testing.expectEqualStrings("file\\ name.txt", argv.tokens[1].raw);
}

test "tokenize_argv keeps a carriage return inside a word" {
    // The shell's blanks are only space, tab, and newline.
    var argv = try tokenize_argv(std.testing.allocator, "ls alpha\rbeta \rgamma");
    defer argv.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), argv.tokens.len);
    try std.testing.expectEqualStrings("alpha\rbeta", argv.tokens[1].value);
    try std.testing.expectEqualStrings("\rgamma", argv.tokens[2].value);
}

test "tokenize_argv emits redirection operators as tokens" {
    var argv = try tokenize_argv(std.testing.allocator, "printf ok>out.txt &>> log.txt >&err.txt < in.txt <> state.txt << EOF <<< value <& 0");
    defer argv.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings(">", argv.tokens[2].value);
    try std.testing.expectEqualStrings("&>>", argv.tokens[4].value);
    try std.testing.expectEqualStrings(">&", argv.tokens[6].value);
    try std.testing.expectEqualStrings("err.txt", argv.tokens[7].value);
    try std.testing.expectEqualStrings("<", argv.tokens[8].value);
    try std.testing.expectEqualStrings("<>", argv.tokens[10].value);
    try std.testing.expectEqualStrings("<<", argv.tokens[12].value);
    try std.testing.expectEqualStrings("<<<", argv.tokens[14].value);
    try std.testing.expectEqualStrings("<&", argv.tokens[16].value);
}

test "the list operators are the control operators that end a command" {
    for (list_operators) |operator| {
        try std.testing.expect(isListOperator(operator));
        try std.testing.expect(isControlOperator(operator));
    }
    for ([_][]const u8{ "(", ")", "{", "}" }) |operator| {
        try std.testing.expect(!isListOperator(operator));
        try std.testing.expect(isControlOperator(operator));
    }
    for ([_][]const u8{ "", ">", "2>&1", ";;", "|&", "&>" }) |text| {
        try std.testing.expect(!isControlOperator(text));
    }
}

test "each control operator in the shared list is one token, and no other byte starts one" {
    const alloc = std.testing.allocator;
    for (control_operators) |operator| {
        const command = try std.mem.concat(alloc, u8, &.{ "a ", operator, " b" });
        defer alloc.free(command);
        var argv = try tokenize_argv(alloc, command);
        defer argv.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), argv.tokens.len);
        try std.testing.expectEqualStrings(operator, argv.tokens[1].value);
    }
    for (0..256) |byte| {
        const one = [_]u8{@intCast(byte)};
        const listed = for (control_operators) |operator| {
            if (operator[0] == byte) break true;
        } else false;
        try std.testing.expectEqual(listed, control_operator_len(&one, 0) != null);
    }
}

test "redirection_kind classifies shell redirects" {
    try std.testing.expectEqual(RedirectionKind.read_path, redirection_kind("<").?);
    try std.testing.expectEqual(RedirectionKind.read_write_path, redirection_kind("<>").?);
    try std.testing.expectEqual(RedirectionKind.write_path, redirection_kind(">").?);
    try std.testing.expectEqual(RedirectionKind.write_path, redirection_kind("&>>").?);
    try std.testing.expectEqual(RedirectionKind.unsupported, redirection_kind("<<").?);
    try std.testing.expectEqual(RedirectionKind.unsupported, redirection_kind("<<<").?);
    try std.testing.expectEqual(RedirectionKind.unsupported, redirection_kind("<&").?);
    try std.testing.expect(redirection_kind("|") == null);
}

test "tokenize_argv distinguishes empty argv from tokenization failure" {
    var argv = try tokenize_argv(std.testing.allocator, "   \t ");
    defer argv.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), argv.tokens.len);

    try std.testing.expectError(error.UnbalancedQuote, tokenize_argv(std.testing.allocator, "\"unterminated"));
}

test "tokenize_argv reports malformed trailing escapes" {
    try std.testing.expectError(error.MalformedEscape, tokenize_argv(std.testing.allocator, "printf x\\"));
}

test "tokenize_argv rejects embedded nul and invalid utf8" {
    try std.testing.expectError(error.EmbeddedNul, tokenize_argv(std.testing.allocator, "cat \x00 file"));
    try std.testing.expectError(error.InvalidUtf8, tokenize_argv(std.testing.allocator, "cat \xff"));
}

test "unsafe_compound_indicator detects subshells and groups" {
    try std.testing.expect(unsafe_compound_indicator("echo $(pwd)"));
    try std.testing.expect(unsafe_compound_indicator("(cd src; make)"));
    try std.testing.expect(unsafe_compound_indicator("{ echo hi; }"));
    try std.testing.expect(!unsafe_compound_indicator("grep '(' file"));
}

test "unsafe_compound_indicator detects logical control syntax" {
    try std.testing.expect(unsafe_compound_indicator("cd src && touch x"));
    try std.testing.expect(unsafe_compound_indicator("grep x file || true"));
    try std.testing.expect(unsafe_compound_indicator("sleep 1 &"));
    try std.testing.expect(!unsafe_compound_indicator("printf a | grep a"));
}

test "unsafe_compound_indicator ignores escaped and quoted compound characters" {
    try std.testing.expect(!unsafe_compound_indicator("printf \\& \\| \\;"));
    try std.testing.expect(!unsafe_compound_indicator("printf \"$(literal)\""));
}

test "an array's ( follows its name and = past line continuations" {
    const Case = struct { before: []const u8, array: bool };
    for ([_]Case{
        .{ .before = "a=", .array = true },
        .{ .before = "a+=", .array = true },
        .{ .before = "x; files=", .array = true },
        // bash and zsh take each `\` and newline out before they read words,
        // so each of these is `a=` or `a+=`.
        .{ .before = "a=\\\n", .array = true },
        .{ .before = "a\\\n=", .array = true },
        .{ .before = "a\\\n\\\n=", .array = true },
        .{ .before = "a+\\\n=", .array = true },
        .{ .before = "a\\\n+=", .array = true },
        .{ .before = "fi\\\nles=", .array = true },
        .{ .before = "\\\nfiles=", .array = true },
        .{ .before = "x;\\\nfiles=", .array = true },
        // `-files=` and `$files=` assign nothing, and a `\` that another `\`
        // quotes joins no lines, so its newline ends the command.
        .{ .before = "-fi\\\nles=", .array = false },
        .{ .before = "$fi\\\nles=", .array = false },
        .{ .before = "a\\\\\n=", .array = false },
        .{ .before = "a\\=", .array = false },
        .{ .before = "=", .array = false },
        .{ .before = "+=", .array = false },
        .{ .before = "\\\n=", .array = false },
        .{ .before = "a", .array = false },
        // A name starts with no digit, and a `\` before a blank or an
        // operator makes it part of the word before, so none of these
        // assigns: bash and zsh read `x\ a=(1)` as one word.
        .{ .before = "1a=", .array = false },
        .{ .before = "x 9_=", .array = false },
        .{ .before = "x\\ a=", .array = false },
        .{ .before = "x\\;a=", .array = false },
        .{ .before = "x\\(a+=", .array = false },
        // A `\` that another `\` quotes leaves the blank a blank.
        .{ .before = "x\\\\ a=", .array = true },
        .{ .before = "_a=", .array = true },
        .{ .before = "a1_=", .array = true },
    }) |case| {
        std.testing.expectEqual(case.array, opensArrayAt(case.before, case.before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{case.before});
            return err;
        };
    }
    try std.testing.expectEqual(@as(usize, 2), endBeforeContinuations("a=\\\n\\\n", 6));
    try std.testing.expectEqual(@as(usize, 5), endBeforeContinuations("a=\\\\\n", 5));
    try std.testing.expectEqual(@as(usize, 0), endBeforeContinuations("\\\n", 2));
}

test "a redirection's target opens no array, also after blanks" {
    // zsh reads each target as a file name pattern and runs the command, as
    // it does for `>a=(a|b)`; bash rejects them all.
    for ([_][]const u8{
        "> a=",      "x > a=", ">> a=", "2> a=",     ">| a=",  ">|a=",     ">& a=",     ">&a=",
        "<& a=",     "&> a=",  "< a=",  ">\t \ta+=", "<<- a=", ">\\\n a=", "> \\\n a=", ">|\\\n a=",
        "x\\\\> a=",
    }) |before| {
        std.testing.expect(!opensArrayAt(before, before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{before});
            return err;
        };
    }
    // After a control operator, a quoted `>`, or a target that a quoted blank
    // ends, the name starts a new command, so its `(` opens an array.
    for ([_][]const u8{ "x & a=", "x | a=", "x && a=", "x |& a=", "x; a=", "\\> a=", ">\\  a=" }) |before| {
        std.testing.expect(opensArrayAt(before, before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{before});
            return err;
        };
    }
}

test "the - after a here-string or a < is its target, so the name after it opens an array" {
    // bash and zsh read `<<<- a=(1)` as the here-string `-` and an array,
    // and `<- a=(1)` as the file `-` and an array.
    for ([_][]const u8{ "<<<- a=", "x <<<- a=", "<<<\\\n- a=", "<- a=" }) |before| {
        std.testing.expect(opensArrayAt(before, before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{before});
            return err;
        };
    }
    // Only `<<-` takes the `-` into its operator, also after a quoted `<`, a
    // descriptor, or a line continuation, so its delimiter is the word after.
    for ([_][]const u8{ "<<- a=", "2<<- a=", "<\\\n<- a=", "\\<<<- a=" }) |before| {
        std.testing.expect(!opensArrayAt(before, before.len)) catch |err| {
            std.debug.print("before: {s}\n", .{before});
            return err;
        };
    }
}

/// Pieces of generated commands, weighted toward the quoting, escapes, and
/// operators where two readings of a command can disagree.
const fuzz_fragments = [_][]const u8{
    " ",    "\t",   "a",    "-x", "=",   "'",    "\"",     "\\",
    "\\ ",  "''",   "\"\"", "|",  "||",  "&",    "&&",     ";",
    "(",    ")",    ">",    ">>", "<",   "2>&1", "&>",     "<<<",
    ">|",   "$",    "`",    "#",  "\n",  "\r",   "\u{e9}", "\x00",
    "\xff", "\\\n", "\\\t", "@(", "a=(",
};

fn writeFuzzCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
        if (smith.boolWeighted(3, 1)) {
            try out.writeAll(fuzz_fragments[smith.index(fuzz_fragments.len)]);
            continue;
        }
        var raw: [8]u8 = undefined;
        try out.writeAll(raw[0..smith.slice(&raw)]);
    }
}

fn fuzzTokenize(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFuzzCommand(smith, &writer) catch |err| switch (err) {
        // A full buffer ends the command early, which is still a command.
        error.WriteFailed => {},
    };
    const command = writer.buffered();

    // Each `(` is read inside the command. A `(` that the look-back finds
    // right after a word opens a pattern when no array's `(` is there, and an
    // array's `(` opens none.
    for (command, 0..) |byte, open| {
        if (byte != '(') continue;
        const before = endBeforeContinuations(command, open);
        const after_word = opensPatternAfterWordAt(command, open);
        if (opensArrayAt(command, before)) {
            try std.testing.expect(!after_word);
        } else if (qualifiesWordAt(command, before, open + 1)) {
            try std.testing.expect(after_word);
        }
    }

    var argv = tokenize_argv(alloc, command) catch |err| {
        // Both read quotes and escapes the same way, so both reject it.
        try std.testing.expectError(err, pipe_segments(alloc, command));
        return;
    };
    defer argv.deinit(alloc);

    // Each pipe segment is the command's bytes between its bounds, in order,
    // and lexes on its own: it never ends in a `\` that escapes nothing.
    const segments = try pipe_segments(alloc, command);
    defer alloc.free(segments);
    var segment_end: usize = 0;
    for (segments) |segment| {
        try std.testing.expect(segment_end <= segment.start and segment.start <= segment.end and segment.end <= command.len);
        try std.testing.expectEqualStrings(command[segment.start..segment.end], segment.text);
        var segment_argv = try tokenize_argv(alloc, segment.text);
        segment_argv.deinit(alloc);
        segment_end = segment.end;
    }

    var previous_end: usize = 0;
    for (argv.tokens) |token| {
        try std.testing.expect(previous_end <= token.start and token.start < token.end and token.end <= command.len);
        try std.testing.expectEqualStrings(command[token.start..token.end], token.raw);
        previous_end = token.end;
    }

    // Lexing the values again, each in single quotes, gives the same values.
    var requoted: std.ArrayList(u8) = .empty;
    defer requoted.deinit(alloc);
    for (argv.tokens, 0..) |token, index| {
        if (index > 0) try requoted.append(alloc, ' ');
        try requoted.append(alloc, '\'');
        for (token.value) |byte| {
            if (byte == '\'') try requoted.appendSlice(alloc, "'\\''") else try requoted.append(alloc, byte);
        }
        try requoted.append(alloc, '\'');
    }
    var again = try tokenize_argv(alloc, requoted.items);
    defer again.deinit(alloc);
    try std.testing.expectEqual(argv.tokens.len, again.tokens.len);
    for (argv.tokens, again.tokens) |original, round_trip| {
        try std.testing.expectEqualStrings(original.value, round_trip.value);
        try std.testing.expect(round_trip.quoted);
    }
}

test "lexing generated commands is consistent and round-trips through quoting" {
    try std.testing.fuzz({}, fuzzTokenize, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").command_lex.*),
    });
}
