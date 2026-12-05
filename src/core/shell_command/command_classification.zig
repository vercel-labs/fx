const std = @import("std");
const lex = @import("command_lex.zig");

/// The shell's blanks and newline, from the lexer, so both read words alike.
const whitespace = lex.whitespace;
const is_whitespace = lex.is_whitespace;

/// The operators that end a top-level word and the command in it. A
/// redirection, `<` or `>`, also ends a word, but it does not change which
/// command runs, so `word_end` keeps it in the word: `CI=a>out rm` still names `rm`.
const control_operators = ";&|()";

/// What the bytes read so far leave of a redirection operator: none, or one
/// that waits for its target word. Only bytes read on their own count; a
/// quote, an escape, or a substitution starts the target.
const Redirection = enum {
    none,
    /// A `<` that can still join `<`, `&`, or `>`, as in `<<EOF`, `<&0`, or `<>f`.
    lt,
    /// `<<`, which can still join `<` or `-`, as in `<<<word` or `<<-EOF`.
    lt_lt,
    /// A `>` that can still join `>`, `&`, or `|`, as in `>>f`, `>&2`, or `>|f`.
    gt,
    /// The `&` of `&>`.
    amp,
    /// `&>`, which can still join `>`, as in `&>>f`.
    amp_gt,
    /// A whole operator that joins no more bytes, such as `>>`, `>&`, or `<<<`.
    operator,

    /// Whether the `&` or `|` at `i` is part of a redirection, and so ends no
    /// command: the second byte of `>&`, `<&`, or `>|`, or the first of `&>`.
    /// An operator that already has its two bytes joins nothing, so the
    /// second `&` of `>&&>out` ends the command.
    fn joins(self: Redirection, input: []const u8, i: usize) bool {
        return switch (input[i]) {
            '|' => self == .gt,
            '&' => self == .gt or self == .lt or (self == .none and lex.byteAfterContinuations(input, i + 1) == '>'),
            else => false,
        };
    }

    /// The state after the `&` or `|` at which `joins` is true.
    fn afterJoin(self: Redirection) Redirection {
        return if (self == .none) .amp else .operator;
    }

    /// Whether the byte `ch` is the `>` of `&>`, `&>>`, or `<>`, so a `(`
    /// right after it opens no `>( )`: sh, bash, and zsh reject `&>(cat)`,
    /// `&>>(cat)`, and `<>(cat)`. zsh reads `>>(cat)` and `<<(cat)` as a
    /// `>` or `<` and a process substitution, so those stay one.
    fn takesGreaterThan(self: Redirection, ch: u8) bool {
        return ch == '>' and (self == .amp or self == .amp_gt or self == .lt);
    }

    /// The state after the byte `ch`, read on its own and joining no
    /// redirection as `&` or `|`. Null when `ch` is a `<` or `>` that no
    /// operator takes, as in `>&>`, `>>>`, or `><`, which the shell rejects.
    fn after(self: Redirection, ch: u8) ?Redirection {
        return switch (ch) {
            '<' => switch (self) {
                .none => .lt,
                .lt => .lt_lt,
                .lt_lt => .operator,
                else => null,
            },
            '>' => switch (self) {
                .none => .gt,
                .amp => .amp_gt,
                .lt, .gt, .amp_gt => .operator,
                else => null,
            },
            // `<<-` strips leading tabs from its here-document, so the `-` is
            // part of the operator and the word after it is the delimiter.
            '-' => if (self == .lt_lt) .operator else .none,
            // A blank ends the operator, as in `> >out`, which joins nothing,
            // and the operator still waits for its target word after it.
            ' ', '\t' => if (self == .none) .none else .operator,
            else => .none,
        };
    }
};

/// Whether the backslash at `i` is followed by a newline: the shell removes
/// both before it reads words, so they join two lines into one.
fn joinsLines(input: []const u8, i: usize) bool {
    return i + 1 < input.len and input[i] == '\\' and input[i + 1] == '\n';
}

pub const Token = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

fn command_hides_base_token(token: []const u8) bool {
    return is_shell_command(token) or
        is_delegating_command(token) or
        is_privilege_prefix(token);
}

fn is_shell_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "sh") or
        std.mem.eql(u8, token, "bash") or
        std.mem.eql(u8, token, "zsh") or
        std.mem.eql(u8, token, "dash") or
        std.mem.eql(u8, token, "ksh") or
        std.mem.eql(u8, token, "csh") or
        std.mem.eql(u8, token, "tcsh") or
        std.mem.eql(u8, token, "fish") or
        std.mem.eql(u8, token, "cmd") or
        std.mem.eql(u8, token, "powershell") or
        std.mem.eql(u8, token, "pwsh");
}

fn is_delegating_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env") or
        std.mem.eql(u8, token, "xargs") or
        std.mem.eql(u8, token, "nice") or
        std.mem.eql(u8, token, "stdbuf") or
        std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "timeout") or
        std.mem.eql(u8, token, "time");
}

fn is_privilege_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "sudo") or
        std.mem.eql(u8, token, "doas") or
        std.mem.eql(u8, token, "su");
}

fn is_safe_env_command(token: []const u8) bool {
    return std.mem.eql(u8, token, "env");
}

fn is_safe_priority_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "nice");
}

fn is_safe_stdio_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "stdbuf");
}

fn is_safe_passthrough_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "unbuffer") or
        std.mem.eql(u8, token, "nohup") or
        std.mem.eql(u8, token, "time");
}

fn is_safe_timeout_prefix(token: []const u8) bool {
    return std.mem.eql(u8, token, "timeout");
}

/// Returns the first non-env command token when it is safe to identify.
/// Each word is read as the shell reads it, past the redirections before it
/// and without the ones in it, so `>/dev/null grep foo`,
/// `CI=1 >/dev/null grep foo`, and `CI=1 grep>/dev/null foo` run `grep`.
pub fn base_command_token(command: []const u8) ?[]const u8 {
    if (std.mem.findScalar(u8, command, '\n') != null) return null;

    var cursor: usize = 0;
    while (true) {
        const token = nextArgument(command, cursor, .word) orelse return null;
        if (token.text.len == 0) return null;
        if (is_env_assignment(token.text)) {
            if (!is_safe_env_assignment(token.text)) return null;
            cursor = token.end;
            continue;
        }

        if (command_hides_base_token(token.text)) return null;
        if (!is_accepted_command_identifier(token.text)) return null;
        return token.text;
    }
}

/// How a shell reads two or more digits right before `<` or `>`, as the `10`
/// of `10>out`: dash, `/bin/sh` on Linux, and zsh read a word, and bash reads
/// the file descriptor that the redirection opens.
pub const RedirectDigits = enum { word, descriptor };

/// Returns the command tail after peeling only safe analysis prefixes, as
/// dash and zsh read them.
pub fn analysis_command_tail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .word);
}

/// Returns the command tail after peeling only safe analysis prefixes, as
/// bash reads them: `nice -n 5 10>/dev/null rm` runs `rm` in bash, and
/// `nice -n 10>/dev/null rm` runs it in dash and zsh.
pub fn bashAnalysisCommandTail(command: []const u8) []const u8 {
    return analysisCommandTailAs(command, .descriptor);
}

fn analysisCommandTailAs(command: []const u8, digits: RedirectDigits) []const u8 {
    // What the tail is when the loop refuses a word: the command as written,
    // or, past a line whose prefixes the loop peeled, the lines after it.
    var original = command;
    var cursor = skip_whitespace(command, 0);
    var peeled = false;

    // A skipped word that ends at a control operator, as in
    // `CI=a;rm -rf /tmp/x`, leaves the cursor on it, so the tail starts
    // there, `;rm -rf /tmp/x`, and the analysis splits it at its operators.
    // Each word is read as the shell reads it, past the redirections before
    // it, so `>/dev/null nohup rm` and `nohup>/dev/null rm` run `rm`.
    while (true) {
        // A word that never closes, or one that opens a here-document, as
        // `CI=1<<EOF` does, whose body is no command, keeps the command.
        const token = nextArgument(command, cursor, digits) orelse return original;
        // The end, a control operator, or a comment ends the command's words.
        if (token.text.len == 0) {
            if (token.start >= command.len) break;
            // A newline ends the command, also after a comment, so the next
            // line starts a command of its own: the loop reads its prefixes
            // from the start, and a word there that it refuses gives that
            // line and the ones after it. A line with no program, as
            // `>/dev/null` or `CI=1 # quiet`, runs none, so it is no part of
            // the tail.
            if (nextLineStart(command, token.start)) |line| {
                original = command[line..];
                cursor = skip_whitespace(command, line);
                peeled = false;
                continue;
            }
            return command[token.start..];
        }
        // A prefix's name may hold a line continuation, as the shell reads
        // `no\<newline>hup` as `nohup`.
        var name_buffer: [16]u8 = undefined;
        const name = joinedWord(token.text, &name_buffer);
        // A line continuation may split the name, as the shell reads
        // `NODE\<newline>_ENV=test` as `NODE_ENV=test`, also where a `$`
        // keeps the policy from joining the lines first. The redirections
        // after the assignment go with it, as in `CI=1 > out rm`.
        if (startsAssignment(command[token.start..])) {
            const assignment = command[token.start..token.end];
            if (!isSafeEnvArgument(assignment)) return original;
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        // A newline ends env's arguments, as it ends the command, and a word
        // that holds a here-document is refused. The redirections after the
        // assignment go with it, as in `env CI=1 > out rm`.
        if (is_safe_env_command(name)) {
            const env_arg = nextArgument(command, token.end, digits) orelse return original;
            if (!isSafeEnvArgument(env_arg.text)) return original;
            cursor = programStart(command, env_arg.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        if (is_safe_priority_prefix(name)) {
            cursor = skip_nice_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        if (is_safe_stdio_prefix(name)) {
            cursor = skip_stdbuf_args(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        // The redirections after the prefix go with it, as in
        // `nohup >/dev/null rm`.
        if (is_safe_passthrough_prefix(name)) {
            cursor = programStart(command, token.end, digits) orelse return original;
            peeled = true;
            continue;
        }
        // A newline ends timeout's arguments too: `timeout` on a line of its
        // own runs no command, and `5 rm` on the next line runs `5`. The
        // redirections after the duration go with it, as in
        // `timeout 5 > out rm`.
        if (is_safe_timeout_prefix(name)) {
            const duration = nextArgument(command, token.end, digits) orelse return original;
            if (!is_timeout_duration(duration.text)) return original;
            cursor = programStart(command, duration.end, digits) orelse return original;
            peeled = true;
            continue;
        }

        return command[token.start..];
    }

    return if (peeled) command[cursor..] else original;
}

/// Where the next line starts when a command's words end at `at`, at a
/// newline or at a comment that runs to one. Null when the command ends
/// another way, at a control operator or at the end of the text.
fn nextLineStart(command: []const u8, at: usize) ?usize {
    const newline = switch (command[at]) {
        '\n' => at,
        '#' => std.mem.findScalarPos(u8, command, at, '\n') orelse return null,
        else => return null,
    };
    return newline + 1;
}

/// Returns the deterministic final command segment for default sh list
/// semantics. Quotes, substitutions, `#` comments, and line continuations are
/// read as the shell reads them, as in `word_end`, so an operator inside one
/// ends no segment. The `&` or `|` of a redirection, as in `2>&1` or `>|out`,
/// ends no segment either. Returns null when a quote or substitution is never
/// closed, or when a redirection still waits for its target at an operator,
/// as in `>; grep` or `>&| grep`, which the shell rejects. Null too when the
/// command opens a here-document: the segments are read line by line, but a
/// body is no command, as in `cat <<grep`, `hello`, `grep`.
pub fn terminal_exit_segment(command: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, command, whitespace);
    if (trimmed.len == 0) return null;
    if (opensHereDocument(command)) return null;

    var segment_start: usize = 0;
    // Where a comment cuts the current segment short.
    var comment_start: ?usize = null;
    // The last command that a `;` or a newline ended, for a command whose last
    // lines are blank or only comments. A pipe clears it: it needs a command after it.
    var last_segment: ?[]const u8 = null;
    // Whether the next byte starts a word: only a `#` there starts a comment.
    var word_start = true;
    // Where a comment ended the line before: its `\` joins no line, so a
    // look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var redirection: Redirection = .none;
    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];
        // After a redirection operator, as in `<<-#note`, a new word starts.
        if (ch == '#' and (word_start or redirection != .none)) {
            // A redirection's target cannot be a comment, as in `>#note`.
            if (redirection != .none) return null;
            // The comment runs to the end of its line, and that newline ends the segment.
            comment_start = i;
            i = std.mem.findScalarPos(u8, command, i, '\n') orelse break;
            line_start = i;
            continue;
        }
        // A pattern's `(`, as in `@(a|b)` or `test(N)`, is read to its `)`
        // as one piece: a `|` or `;` in it ends no command, a `#` in it or
        // right after it starts no comment, and the word goes on after it.
        if (ch == '(' and !word_start and lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            if (redirection != .none) return null;
            i = shellTextEnd(command, i + 1, .pattern, 0) orelse return null;
            word_start = false;
            continue;
        }
        // A line continuation keeps the state.
        if (!joinsLines(command, i)) word_start = std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        // The `&` or `|` of a redirection, as in `2>&1` or `>|out`, ends no command.
        const joined = (ch == '&' or ch == '|') and redirection.joins(command, i);
        if (!joined) switch (ch) {
            '&' => return null,
            '|' => {
                // The shell joins `|`, a line continuation, and `|` into `||`.
                if (lex.byteAfterContinuations(command, i + 1) == '|') return null;
                if (redirection != .none) return null;
                last_segment = null;
                segment_start = i + 1;
            },
            ';', '\n' => {
                if (redirection != .none) return null;
                const ended = lex.trimCommand(command[segment_start .. comment_start orelse i]);
                if (ended.len > 0) last_segment = ended;
                comment_start = null;
                segment_start = i + 1;
            },
            '(', ')' => if (redirection != .none) return null,
            else => {},
        };
        if (ch == '\\') {
            if (i + 1 >= command.len) return null;
            if (!joinsLines(command, i)) redirection = .none;
            i += 2;
            continue;
        }
        const end = pieceEnd(command, i, .word, 0) orelse return null;
        redirection = if (end != i + 1)
            .none
        else if (joined)
            redirection.afterJoin()
        else
            (redirection.after(ch) orelse return null);
        i = end;
    }
    // A redirection at the very end has no target, as in `grep foo >`.
    if (redirection != .none) return null;

    const segment = lex.trimCommand(command[segment_start .. comment_start orelse command.len]);
    return if (segment.len > 0) segment else last_segment;
}

fn skip_whitespace(input: []const u8, start: usize) usize {
    var cursor = start;
    while (cursor < input.len and is_whitespace(input[cursor])) : (cursor += 1) {}
    return cursor;
}

/// Where the shell word that starts at `start` ends, reading quotes,
/// backslash escapes, and `$(...)`, `${...}`, and backquoted substitutions
/// as the shell does, or null when one is never closed or the input ends in
/// a backslash. The word ends at a blank or at an unquoted control operator
/// (`control_operators`), but not at the `&` or `|` of a redirection such as
/// `>&2` or `>|out` (`Redirection`), and not at the blanks after a
/// redirection that waits for its target: the target is part of the word, so
/// the word of `CI=a> out rm` is `CI=a> out`. It is also null when a
/// redirection still waits for its target at a control operator, a comment,
/// or the end, as in `>;`, `>&;`, `<(`, `> #`, or `> `.
fn word_end(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .word, 0);
}

/// Where the word of a command that starts at `start` ends, read as
/// `word_end` reads it, with two more pieces that bash and zsh read: a
/// `<( )` or `>( )` anywhere in it, also as a redirection's target, as in
/// `--prompt=<(pwd)` or `> >(cat)`, and a `\` at the very end of the input,
/// which the shell keeps as a byte of the word, also as a redirection's
/// target. Null when a piece never closes or a redirection never gets its
/// target, as the `>` of `&>`, `&>>`, or `<>` before a `(`.
pub fn commandWordEnd(input: []const u8, start: usize) ?usize {
    return shellTextEnd(input, start, .command_word, 0);
}

/// What ends the text `shellTextEnd` reads. A `command_word` is a `word`
/// with the pieces that `commandWordEnd` adds. A `pattern` is the text of a
/// ksh pattern or a zsh glob qualifier after its `(`, as in `@(a|b)` or
/// `test(N)`, which its `)` ends.
const ShellText = enum { word, command_word, double_quote, command, parameter, backquote, pattern };

/// How deeply quotes and substitutions may nest before `word_end` gives up.
const max_shell_nesting = 32;

/// Reads shell text from `start` until what ends `text`: whitespace for a
/// word, or the character that closes a quote or substitution, which it
/// reads past. Returns null when the text is never closed.
fn shellTextEnd(input: []const u8, start: usize, text: ShellText, depth: usize) ?usize {
    if (depth > max_shell_nesting) return null;
    // Parentheses inside `$(...)`, as in `$((1 + 2))` or a subshell.
    var parens: usize = 0;
    // Inside `$(...)`, whether the next byte starts a word: only a `#` there
    // starts a comment, which runs to the end of its line and can hide a `)`.
    var word_start = true;
    // Inside `$(...)`, where a comment ended the line before: its `\` joins
    // no line, so a look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var redirection: Redirection = .none;
    var i = start;
    while (i < input.len) {
        const ch = input[i];
        // Whether the byte before is a word's, so a `(` here can open a pattern.
        var follows_word = false;
        if (text == .command) {
            if (ch == '#' and word_start) {
                i = std.mem.findScalarPos(u8, input, i, '\n') orelse return null;
                line_start = i;
                continue;
            }
            follows_word = !word_start;
            // A line continuation keeps the state. Only the shell's blanks and
            // operators end a word: `\r` is part of one, so `a\r#` starts no comment.
            if (!joinsLines(input, i)) word_start = std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        }
        // Whether this `&` or `|` is part of a redirection, in a word.
        var joined = false;
        switch (text) {
            .word, .command_word => {
                if (text == .command_word and !redirection.takesGreaterThan(ch)) {
                    if (processSubstitutionOpen(input, i)) |open| {
                        // The substitution is a piece of the word, and it is
                        // the target of a redirection before it.
                        i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                        redirection = .none;
                        continue;
                    }
                }
                // A redirection still waiting for its target: the shell
                // rejects `>;`, `>&;`, and `>` before a newline, and bash reads
                // `<(` as a process substitution, which this reader does not follow.
                if (ch == '\n') return if (redirection == .none) i else null;
                // A `#` there starts a comment, as in `>#note`, so the target is missing too.
                if (ch == '#' and redirection != .none) return null;
                // Blanks between a redirection and its target, as in
                // `CI=a> out rm`, stay in the word, so `rm` is the program.
                if (is_whitespace(ch) and redirection == .none) return i;
                // A pattern's `(` right after the word's own bytes, as in
                // `CI=@(a|b)` or `test(N)`, is read to its `)`, and the word
                // goes on after it. A `(` that starts the word, an array's,
                // a function's empty `()`, and one that a redirection waits
                // at end the word, as before.
                if (ch == '(' and redirection == .none and lex.endBeforeContinuations(input, i) > start and
                    lex.opensPatternAfterWordAt(input[start..], i - start))
                {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    continue;
                }
                if (std.mem.findScalar(u8, control_operators, ch) != null) {
                    joined = redirection.joins(input, i);
                    if (!joined) return if (redirection == .none) i else null;
                }
            },
            .double_quote => if (ch == '"') return i + 1,
            .parameter => if (ch == '}') return i + 1,
            .backquote => if (ch == '`') return i + 1,
            // A `(` in a pattern opens a part of it, as in `@(a|*(b))`.
            .pattern => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                parens += 1;
            },
            .command => if (ch == ')') {
                if (parens == 0) return i + 1;
                parens -= 1;
            } else if (ch == '(') {
                // A pattern's `(`, as in `@(a|b)` or `test(N)`, is read to
                // its `)`: a `#` in it or right after it starts no comment,
                // and the word goes on after it.
                if (follows_word and lex.opensPatternAfterWordAt(input[line_start..], i - line_start)) {
                    i = shellTextEnd(input, i + 1, .pattern, depth + 1) orelse return null;
                    word_start = false;
                    continue;
                }
                parens += 1;
            } else if (processSubstitutionOpen(input, i)) |open| {
                // A `<( )` or `>( )` runs a command, read as a `$( )` is,
                // and the word goes on after it, so `<(echo 1)#2` is one word.
                i = shellTextEnd(input, open + 1, .command, depth + 1) orelse return null;
                word_start = false;
                continue;
            },
        }
        if (ch == '\\') {
            // sh, dash, and bash keep a `\` at the very end as a byte of the
            // word, also as a redirection's target, as in `> \`.
            if (i + 1 >= input.len) return if (text == .command_word) i + 1 else null;
            if (!joinsLines(input, i)) redirection = .none;
            i += 2;
            continue;
        }
        // A backquoted command is read as literal text up to its end.
        if (text == .backquote) {
            i += 1;
            continue;
        }
        const end = pieceEnd(input, i, text, depth) orelse return null;
        // Only a word's own bytes form a redirection; inside quotes or a
        // substitution they are text.
        if (text == .word or text == .command_word) redirection = if (end != i + 1)
            .none
        else if (joined)
            redirection.afterJoin()
        else
            (redirection.after(ch) orelse return null);
        i = end;
    }
    // A redirection at the very end has no target, as in `CI=a>`.
    return if ((text == .word or text == .command_word) and redirection == .none) i else null;
}

/// Where the `(` of the process substitution that starts at `i`, `<(` or
/// `>(`, is, or null when none starts there. A line continuation may come
/// between its bytes, as bash reads `<\<newline>(`.
fn processSubstitutionOpen(input: []const u8, i: usize) ?usize {
    if (i >= input.len or (input[i] != '<' and input[i] != '>')) return null;
    const open = lex.skipLineContinuations(input, i + 1);
    return if (open < input.len and input[open] == '(') open else null;
}

/// Where the piece of shell text at `i` ends: a quote or a substitution
/// that starts there, read past its close, or else the one byte at `i`.
/// Returns null when the piece is never closed.
fn pieceEnd(input: []const u8, i: usize, text: ShellText, depth: usize) ?usize {
    const ch = input[i];
    if (ch == '\'' and text != .double_quote) {
        return (std.mem.findScalarPos(u8, input, i + 1, '\'') orelse return null) + 1;
    } else if (ch == '$') {
        // Line continuations go before words are read, so `$\<newline>(` still opens `$(`.
        const opener = lex.skipLineContinuations(input, i + 1);
        const next: u8 = if (opener < input.len) input[opener] else 0;
        if (next == '\'' and text != .double_quote) return ansiCQuoteEnd(input, opener + 1);
        if (next == '(') return shellTextEnd(input, opener + 1, .command, depth + 1);
        if (next == '{') return shellTextEnd(input, opener + 1, .parameter, depth + 1);
        return i + 1;
    } else if (ch == '`') {
        return shellTextEnd(input, i + 1, .backquote, depth + 1);
    } else if (ch == '"') {
        return shellTextEnd(input, i + 1, .double_quote, depth + 1);
    }
    return i + 1;
}

/// Where a `$'...'` quote whose text starts at `start` ends. A backslash
/// escapes the next character, so `\'` does not end it.
fn ansiCQuoteEnd(input: []const u8, start: usize) ?usize {
    var i = start;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\') {
            i += 1;
        } else if (input[i] == '\'') {
            return i + 1;
        }
    }
    return null;
}

fn is_env_assignment(token: []const u8) bool {
    const eq = std.mem.findScalar(u8, token, '=') orelse return false;
    if (eq == 0) return false;
    return is_env_name(token[0..eq]);
}

fn is_env_name(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!is_ascii_upper(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!is_ascii_upper(ch) and !is_ascii_digit(ch) and ch != '_') return false;
    }
    return true;
}

fn is_safe_env_assignment(token: []const u8) bool {
    return lex.is_safe_env_assignment(token);
}

fn is_accepted_command_identifier(token: []const u8) bool {
    if (std.mem.eql(u8, token, "[")) return true;
    if (token.len == 0) return false;

    var saw_letter = false;
    var prev_hyphen = false;
    for (token, 0..) |ch, i| {
        if (is_ascii_lower(ch)) {
            saw_letter = true;
            prev_hyphen = false;
            continue;
        }
        if (is_ascii_digit(ch)) {
            prev_hyphen = false;
            continue;
        }
        if (ch == '-') {
            if (i == 0 or i + 1 == token.len or prev_hyphen) return false;
            prev_hyphen = true;
            continue;
        }
        return false;
    }
    return saw_letter and !prev_hyphen;
}

/// The next argument a program gets after `start`, past blanks, line
/// continuations, and the redirections before it, and where its word starts
/// and ends. A word such as `-o> out` is the argument `-o` and a redirection,
/// and `> out` and `2>&1` are only redirections, so the program never gets
/// them. The text is empty at the end, at a newline, at a comment, or at a
/// control operator, where the command's arguments end. Null when a word is
/// never closed, or when a word it reads holds a here-document, whose body on
/// the lines after it is no command.
fn nextArgument(command: []const u8, start: usize, digits: RedirectDigits) ?struct { text: []const u8, start: usize, end: usize } {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return .{ .text = "", .start = at, .end = at };
        const end = word_end(command, at) orelse return null;
        if (end == at) return .{ .text = "", .start = at, .end = at };
        const word = command[at..end];
        if (opensHereDocument(word)) return null;
        const text = argumentPart(word, digits, .word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

/// The next argument the program of a command gets after `start`, with its
/// words read as `commandWordEnd` reads them, so a quote or a `<( )` stays in
/// its word, as in `--prompt=<(echo hi)`. A word that is only a redirection,
/// as `&>/dev/null`, `> out`, or `2>&1`, is no argument, and the reader goes
/// past it. Two or more digits before a `<` or `>` are read as `digits`
/// says. Null at the end, at a newline, at a comment, at a control operator,
/// or at a word that never closes.
pub fn nextCommandArgument(command: []const u8, start: usize, digits: RedirectDigits) ?Token {
    var cursor = start;
    while (true) {
        const at = skipArgumentBlanks(command, cursor);
        if (at >= command.len or command[at] == '\n' or command[at] == '#') return null;
        const end = commandWordEnd(command, at) orelse return null;
        if (end == at) return null;
        const text = argumentPart(command[at..end], digits, .command_word);
        if (text.len > 0) return .{ .text = text, .start = at, .end = end };
        cursor = end;
    }
}

/// Past the blanks and line continuations at `start`, but not past a newline,
/// which ends a command.
fn skipArgumentBlanks(command: []const u8, start: usize) usize {
    var at = start;
    while (at < command.len) {
        if (command[at] == ' ' or command[at] == '\t') {
            at += 1;
            continue;
        }
        const next = lex.skipLineContinuations(command, at);
        if (next == at) break;
        at = next;
    }
    return at;
}

/// The part of a shell word before its first redirection, which is all the
/// program gets of it: `-o` of `-o> out`, and nothing of `> out`, `&> out`,
/// or `2>&1`, whose digit names a file descriptor. Two or more digits, as the
/// `10` of `10>out`, are read as `digits` says: dash, `/bin/sh` on Linux, and
/// zsh read the word, so `nice -n 10>out rm -rf x` runs `rm` there, and bash
/// reads a file descriptor. A `<` or `>` after a `\` or in a quote or substitution,
/// read as `word_end` reads them, is part of the argument, and a line
/// continuation is no byte of it, as in `2\<newline>> out`. In a word that
/// `commandWordEnd` read, `text` is `command_word`, and a `<( )` or `>( )` is
/// part of the argument too, as in `a<(pwd)`. A pattern's `(`, read as
/// `word_end` reads it, holds its `<`, `>`, and `&>`, as bash with extglob
/// passes `@(a|b>out)` as one argument.
fn argumentPart(word: []const u8, digits: RedirectDigits, text: ShellText) []const u8 {
    var i: usize = 0;
    while (i < word.len) {
        switch (word[i]) {
            '\\' => {
                i += 2;
                continue;
            },
            '(' => if (lex.endBeforeContinuations(word, i) > 0 and lex.opensPatternAfterWordAt(word, i)) {
                i = shellTextEnd(word, i + 1, .pattern, 1) orelse return word;
                continue;
            },
            '<', '>' => {
                if (text == .command_word) {
                    if (processSubstitutionOpen(word, i)) |open| {
                        i = shellTextEnd(word, open + 1, .command, 1) orelse return word;
                        continue;
                    }
                }
                return if (isRedirectionPrefix(word[0..i], digits)) "" else word[0..i];
            },
            '&' => if (lex.byteAfterContinuations(word, i + 1) == '>') return word[0..i],
            else => {},
        }
        i = pieceEnd(word, i, .word, 0) orelse return word;
    }
    return word;
}

/// Whether `command` opens a here-document outside quotes, substitutions,
/// and comments, with an unquoted `<<` or `<<-`. A here-string, `<<<`, opens
/// none. Quotes, `$'...'`, and substitutions are read as `word_end` reads
/// them, so a `<<` after a quote that one holds, as in `"$(echo '"')"<<EOF`,
/// is found where it is. A `#` that starts a word starts a comment that
/// runs to its newline, so `grep foo # <<bar` opens none, and the `'` of
/// `# don't` hides no `<<` on the next line. It reads one word, such as
/// `CI=1<<EOF`, as well as a whole command.
pub fn opensHereDocument(command: []const u8) bool {
    var word_start = true;
    // Where a comment ended the line before: its `\` joins no line, so a
    // look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) {
        const ch = command[i];
        if (ch == '\\') {
            // A line continuation joins the word around it.
            if (!joinsLines(command, i)) word_start = false;
            i += 2;
            continue;
        }
        if (ch == '#' and word_start) {
            i = std.mem.findScalarPos(u8, command, i, '\n') orelse return false;
            line_start = i;
            continue;
        }
        if (ch == '<') {
            const second = lex.skipLineContinuations(command, i + 1);
            if (second < command.len and command[second] == '<') {
                const third = lex.skipLineContinuations(command, second + 1);
                if (third >= command.len or command[third] != '<') return true;
                i = third + 1;
                word_start = true;
                continue;
            }
        }
        // A `<( )` or `>( )` is read as a `$( )` is, and the word goes on
        // after it, so the `#` of `<(echo 1)#2` starts no comment.
        if (processSubstitutionOpen(command, i)) |open| {
            i = shellTextEnd(command, open + 1, .command, 0) orelse return false;
            word_start = false;
            continue;
        }
        // A pattern's `(`, as in `@(a|b)`, is read to its `)`, and the word
        // goes on after it, so the `#` of `@(a|b)#2 <<EOF` hides no `<<`.
        if (ch == '(' and !word_start and lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            i = shellTextEnd(command, i + 1, .pattern, 0) orelse return false;
            word_start = false;
            continue;
        }
        const end = pieceEnd(command, i, .word, 0) orelse return false;
        word_start = end == i + 1 and std.mem.findScalar(u8, lex.word_delimiters, ch) != null;
        i = end;
    }
    return false;
}

/// Whether `text`, with its line continuations taken out, names no argument
/// before a `<` or `>`: it is empty, or one digit, which every shell reads as
/// a file descriptor, or more digits, which bash reads as one too, but dash
/// and zsh read as a word.
fn isRedirectionPrefix(text: []const u8, digits: RedirectDigits) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return true;
    if (!is_ascii_digit(first)) return false;
    return switch (digits) {
        .word => bytes.next() == null,
        .descriptor => while (bytes.next()) |byte| {
            if (!is_ascii_digit(byte)) break false;
        } else true,
    };
}

/// The bytes of `text` with its line continuations taken out, as the shell
/// reads a word.
const JoinedBytes = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *JoinedBytes) ?u8 {
        self.at = lex.skipLineContinuations(self.text, self.at);
        if (self.at >= self.text.len) return null;
        self.at += 1;
        return self.text[self.at - 1];
    }

    /// Whether no byte is left, past the line continuations at the end.
    fn atEnd(self: *const JoinedBytes) bool {
        return lex.skipLineContinuations(self.text, self.at) >= self.text.len;
    }
};

/// `text` with its line continuations taken out, in `buffer`, as the shell
/// reads the `no\<newline>hup` of a prefix as `nohup` and the
/// `-\<newline>-hard` of an option as `--hard`. `text` itself when it holds
/// none or is longer than `buffer`, so a caller gives a buffer longer than
/// every name it compares the word with.
pub fn joinedWord(text: []const u8, buffer: []u8) []const u8 {
    if (std.mem.findScalar(u8, text, '\\') == null) return text;
    var bytes: JoinedBytes = .{ .text = text };
    var len: usize = 0;
    while (bytes.next()) |byte| {
        if (len == buffer.len) return text;
        buffer[len] = byte;
        len += 1;
    }
    return buffer[0..len];
}

/// Whether `text`, with its line continuations taken out, is `want`.
fn joinedEql(text: []const u8, want: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    for (want) |byte| {
        if ((bytes.next() orelse return false) != byte) return false;
    }
    return bytes.next() == null;
}

/// Where `nice`'s own arguments, `-n N` or `-N`, end after `start`. They are
/// read as the arguments nice gets, so a quoted space stays in one, a word
/// ends at a control operator or a newline, and a redirection is none: in
/// `nice -n > out rm`, `rm` is the value of `-n`. When `-n` has no value
/// before an operator, a newline, or a comment, nice fails there and the
/// command after it runs, so the arguments end there. The redirections after
/// the arguments go with them, as in `nice -n 5 > out; rm`, up to the
/// program or to what ends the command. Null when a word is never closed or
/// holds a here-document.
fn skip_nice_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    const first = nextArgument(command, start, digits) orelse return null;
    if (joinedEql(first.text, "-n")) {
        const value = nextArgument(command, first.end, digits) orelse return null;
        if (value.text.len == 0) return if (value.end >= command.len) start else value.end;
        cursor = value.end;
    } else {
        var bytes: JoinedBytes = .{ .text = first.text };
        if (bytes.next() == '-') {
            if (bytes.next()) |second| {
                if (is_ascii_digit(second)) cursor = first.end;
            }
        }
    }
    return programStart(command, cursor, digits);
}

/// Where the program starts after a wrapper's own arguments end at `cursor`:
/// past the redirections after them, or where an operator, a newline, or a
/// comment ends the command. Null when a word is never closed or holds a
/// here-document.
fn programStart(command: []const u8, cursor: usize, digits: RedirectDigits) ?usize {
    const program = nextArgument(command, cursor, digits) orelse return null;
    return if (program.text.len == 0 and program.start >= command.len) cursor else program.start;
}

/// Whether env's argument `text`, with its line continuations taken out, as
/// the shell reads the `C\<newline>I=1` of `env C\<newline>I=1`, sets a
/// variable that is safe to set: its name, up to the first `=`, passes
/// `is_env_assignment` and `is_safe_env_assignment`. A name too long for
/// the buffer is none of the safe ones.
fn isSafeEnvArgument(text: []const u8) bool {
    var assignment: [64]u8 = undefined;
    var len: usize = 0;
    var bytes: JoinedBytes = .{ .text = text };
    while (bytes.next()) |byte| {
        if (len == assignment.len) return false;
        assignment[len] = byte;
        len += 1;
        if (byte == '=') return is_env_assignment(assignment[0..len]) and is_safe_env_assignment(assignment[0..len]);
    }
    return false;
}

/// Whether `text` starts with a variable's name and `=`, with its line
/// continuations taken out, as the shell reads `NODE\<newline>_ENV=test`.
/// The name is read as `is_env_name` reads one: an uppercase letter or `_`,
/// then uppercase letters, digits, and `_`.
pub fn startsAssignment(text: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = text };
    const first = bytes.next() orelse return false;
    if (!is_ascii_upper(first) and first != '_') return false;
    while (bytes.next()) |byte| {
        if (byte == '=') return true;
        if (!is_ascii_upper(byte) and !is_ascii_digit(byte) and byte != '_') return false;
    }
    return false;
}

/// Where `stdbuf`'s own arguments, the ones that start with `-`, end after
/// `start`. `-i`, `-o`, and `-e` without a mode of their own take the next
/// argument as it, so in `stdbuf -o> out rm`, `rm` is the mode. The
/// redirections after the last option go with it, up to the program or to
/// the operator, newline, or comment that ends the command. Null when a word
/// is never closed or holds a here-document.
fn skip_stdbuf_args(command: []const u8, start: usize, digits: RedirectDigits) ?usize {
    var cursor = start;
    while (true) {
        const option = nextArgument(command, cursor, digits) orelse return null;
        if (option.text.len == 0) return if (option.start >= command.len) cursor else option.start;
        // The program starts here, after any redirections before it.
        var bytes: JoinedBytes = .{ .text = option.text };
        if (bytes.next() != '-') return option.start;
        cursor = option.end;
        if (stdbufOptionTakesMode(option.text)) cursor = (nextArgument(command, cursor, digits) orelse return null).end;
    }
}

/// Whether a `stdbuf` option names no mode itself, so the next argument is it.
fn stdbufOptionTakesMode(option: []const u8) bool {
    for ([_][]const u8{ "-i", "-o", "-e", "--input", "--output", "--error" }) |name| {
        if (joinedEql(option, name)) return true;
    }
    return false;
}

/// Whether `token`, with its line continuations taken out, as the shell reads
/// the `1\<newline>0` of `timeout 1\<newline>0`, is a duration: digits, one
/// `.` before the last byte, and a unit of `s`, `m`, `h`, or `d` at the end.
fn is_timeout_duration(token: []const u8) bool {
    var bytes: JoinedBytes = .{ .text = token };
    const first = bytes.next() orelse return false;
    if (!is_ascii_digit(first)) return false;
    var saw_dot = false;
    while (bytes.next()) |ch| {
        if (is_ascii_digit(ch)) continue;
        const last = bytes.atEnd();
        if (ch == '.' and !saw_dot and !last) {
            saw_dot = true;
            continue;
        }
        return last and (ch == 's' or ch == 'm' or ch == 'h' or ch == 'd');
    }
    return true;
}

fn is_ascii_lower(ch: u8) bool {
    return ch >= 'a' and ch <= 'z';
}

fn is_ascii_upper(ch: u8) bool {
    return ch >= 'A' and ch <= 'Z';
}

fn is_ascii_digit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

test "shell, delegating, and privilege commands hide the base command" {
    try std.testing.expect(command_hides_base_token("bash"));
    try std.testing.expect(command_hides_base_token("cmd"));
    try std.testing.expect(command_hides_base_token("env"));
    try std.testing.expect(command_hides_base_token("nice"));
    try std.testing.expect(command_hides_base_token("sudo"));
    try std.testing.expect(command_hides_base_token("doas"));
    try std.testing.expect(command_hides_base_token("su"));
    try std.testing.expect(!command_hides_base_token("grep"));
}

test "analysis command tail leaves bare command unchanged" {
    try std.testing.expectEqualStrings("grep foo bar.txt", analysis_command_tail("grep foo bar.txt"));
}

test "analysis command tail starts at first plain command token" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("nice grep foo"));
}

test "known env prefix is transparent to command analysis" {
    try std.testing.expectEqualStrings("grep", base_command_token("NODE_ENV=prod grep foo").?);
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("NODE_ENV=prod grep foo"));
}

test "unknown env prefix fails closed" {
    try std.testing.expect(base_command_token("MY_SECRET=x grep foo") == null);
    try std.testing.expectEqualStrings("MY_SECRET=x grep foo", analysis_command_tail("MY_SECRET=x grep foo"));
}

test "shell first word is not analyzed as base command" {
    try std.testing.expect(base_command_token("bash -c 'echo hi'") == null);
    try std.testing.expectEqualStrings("bash -c 'echo hi'", analysis_command_tail("bash -c 'echo hi'"));
}

test "priority adjustment prefix is transparent to policy analysis" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("nice grep foo"));
}

test "timeout prefix advances past its duration argument" {
    try std.testing.expectEqualStrings("grep foo bar", analysis_command_tail("timeout 5 grep foo bar"));
}

test "env command is transparent only with a known assignment" {
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail("env NODE_ENV=prod grep foo"));
}

test "env command with flag fails closed" {
    try std.testing.expectEqualStrings("env -i grep foo", analysis_command_tail("env -i grep foo"));
}

test "env command with unknown assignment fails closed" {
    try std.testing.expectEqualStrings("env MY_SECRET=x grep foo", analysis_command_tail("env MY_SECRET=x grep foo"));
}

test "env command with bare command fails closed" {
    try std.testing.expectEqualStrings("env grep foo", analysis_command_tail("env grep foo"));
}

test "xargs remains the analysis command because stdin supplies arguments" {
    try std.testing.expectEqualStrings("xargs grep foo", analysis_command_tail("xargs grep foo"));
}

test "privilege prefixes remain anchored during generic analysis" {
    try std.testing.expectEqualStrings("sudo rm -rf /", analysis_command_tail("sudo rm -rf /"));
    try std.testing.expectEqualStrings("doas rm -rf /", analysis_command_tail("doas rm -rf /"));
    try std.testing.expectEqualStrings("su -c 'rm -rf /'", analysis_command_tail("su -c 'rm -rf /'"));
}

test "base command token returns normal command identifiers" {
    try std.testing.expectEqualStrings("python3", base_command_token("python3 file.py").?);
}

test "base command token rejects unknown env prefix" {
    try std.testing.expect(base_command_token("MY_SECRET=x grep foo") == null);
}

test "base command token rejects unsafe token shapes" {
    try std.testing.expect(base_command_token("-rf /tmp") == null);
    try std.testing.expect(base_command_token("./script") == null);
    try std.testing.expect(base_command_token("123") == null);
    try std.testing.expect(base_command_token("foo.bar") == null);
}

test "base command token accepts bracket alias only as symbolic token" {
    try std.testing.expectEqualStrings("[", base_command_token("[ -f foo ]").?);
    try std.testing.expect(base_command_token("] -f foo") == null);
}

test "empty input returns null or original slice" {
    try std.testing.expect(base_command_token(" \t ") == null);
    try std.testing.expectEqualStrings(" \t ", analysis_command_tail(" \t "));
}

test "multiline first word fails closed while analysis stays anchored" {
    try std.testing.expect(base_command_token("grep foo\nrm bar") == null);
    try std.testing.expectEqualStrings("grep foo\nrm bar", analysis_command_tail("grep foo\nrm bar"));
}

test "terminal segment returns command without operators" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("grep foo bar.txt").?);
}

test "terminal segment returns last pipe segment" {
    try std.testing.expectEqualStrings("grep changed", terminal_exit_segment("diff a b | grep changed").?);
}

test "terminal segment returns last sequence segment" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("ls -la; grep foo bar.txt").?);
}

test "terminal segment returns last newline segment" {
    try std.testing.expectEqualStrings("grep foo bar.txt", terminal_exit_segment("ls -la\ngrep foo bar.txt").?);
}

test "terminal segment handles mixed pipes and sequences" {
    try std.testing.expectEqualStrings("grep c", terminal_exit_segment("printf a | grep b; grep c").?);
}

test "terminal segment declines short circuit and background operators" {
    try std.testing.expect(terminal_exit_segment("grep foo bar && echo done") == null);
    try std.testing.expect(terminal_exit_segment("true & grep foo bar") == null);
}

test "terminal segment ignores quoted pipe and rejects unbalanced quote" {
    try std.testing.expectEqualStrings("grep 'foo|bar' baz", terminal_exit_segment("grep 'foo|bar' baz").?);
    try std.testing.expect(terminal_exit_segment("grep 'foo bar") == null);
}

test "terminal segment skips comments as the shell does" {
    // A `#` that starts a word comments out the rest of its line, so an
    // operator in the comment ends no segment.
    try std.testing.expectEqualStrings("ls", terminal_exit_segment("ls # ; grep foo").?);
    try std.testing.expectEqualStrings("diff a b", terminal_exit_segment("diff a b # | grep x").?);
    try std.testing.expect(terminal_exit_segment("# grep foo") == null);
    // The comment ends at its line.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("ls # ; x\ngrep foo").?);
    // Inside a word, escaped, or after a `\r`, `#` starts no comment.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a#b; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo \\#; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a\r#b; grep foo").?);
}

test "terminal segment reads substitutions and ANSI-C quotes as one word" {
    for ([_][]const u8{
        "grep $(echo a; echo b) file",
        "grep \"$(echo a; echo b)\" file",
        "grep `echo a; echo b` file",
        "grep ${X:-a;b} file",
        "grep $'it\\'s;x' file",
    }) |command| {
        try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    }
    // One that never closes names no segment.
    try std.testing.expect(terminal_exit_segment("grep $(echo a; b") == null);
}

test "a pattern's or glob qualifier's ( reads to its ), so a # in it or right after it starts no comment" {
    // bash with extglob reads `@(a|b)#2` and `@(#a|b)` as one word, also in
    // `$( )`, and zsh reads `test(N)#2` so: the `|` and `#` in them end no
    // command and start no comment, so the command after the `;` or the
    // newline is the last one.
    for ([_][]const u8{
        "echo @(a|b)#2; grep foo",
        "echo @(#a|b); grep foo",
        "echo test(N)#2; grep foo",
        "echo @( )#2; grep foo",
        "echo @(a|*(b))#2; grep foo",
        "echo @\\\n(a|b)#2; grep foo",
        "echo $(printf %s @(a|b)#2 | wc -c)\ngrep foo",
        "echo $(printf %s @(#a|b) | wc -c)\ngrep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // An array's `(` and a function's empty `()` open no pattern, so a `#`
    // after their `)` starts a comment, as bash and zsh read it.
    try std.testing.expectEqualStrings("a=(1 2)", terminal_exit_segment("a=(1 2) #; grep foo").?);
    try std.testing.expectEqualStrings("f()", terminal_exit_segment("f()# ; grep foo").?);
    // A pattern that never closes names no segment.
    try std.testing.expect(terminal_exit_segment("echo @(a|b; grep foo") == null);
    // A word with such a pattern in `$( )` ends where the shell ends it, and
    // a `<<` after the pattern's `#` opens a here-document.
    const command = "CI=$(printf %s @(a|b)#2 | wc -c) rm";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, command, " rm")), word_end(command, 0));
    try std.testing.expect(opensHereDocument("echo @(a|b)#2 <<EOF\nrm -rf /tmp/x\nEOF"));
    try std.testing.expect(opensHereDocument("echo test(N)#2 <<EOF\nhi\nEOF"));
}

test "a ( on the line after a comment that ends in \\ opens a subshell or an array, as before" {
    // A `\` at the end of a comment joins no line, so bash and zsh read the
    // `(` on the next line as a subshell's or, after `a=`, an array's, and a
    // `#` in it or after its `)` starts a comment.
    try std.testing.expectEqualStrings("(echo hi)", terminal_exit_segment("# note\\\n(echo hi)# ; grep foo").?);
    try std.testing.expect(opensHereDocument("# note\\\n(cat <<EOF\nhello\nEOF\n)"));
    try std.testing.expect(!opensHereDocument("# note\\\n(echo hi)# <<EOF\nhello\nEOF"));
    // In `$( )`, the word after the `$( )` is the program.
    for ([_][]const u8{ "CI=$(\n# note\\\n(echo # )\n)) rm", "CI=$(\n# note!\\\na=(1 # )\n)) rm" }) |command| {
        std.testing.expectEqual(@as(?usize, std.mem.find(u8, command, " rm")), word_end(command, 0)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a glob qualifier after a quoted blank, a $( ), or another qualifier reads to its )" {
    // zsh with extendedglob reads `/tmp\ (N)`, `$(echo /tmp)(N)`, and
    // `/tmp(N)(.)` with each `(N)` and `(.)` as a glob qualifier, so the `#2`
    // after it is part of the word, also in `$( )`.
    for ([_][]const u8{
        "echo /tmp\\ (N)#2; grep foo",
        "echo $(echo /tmp)(N)#2; grep foo",
        "echo /tmp(N)(.)#2; grep foo",
        "echo $(printf %s /tmp(N)(.)#2 | wc -c)\ngrep foo",
        "echo $(printf %s $(echo /tmp)(N)#2 | wc -c)\ngrep foo",
        "echo $(printf %s /tmp\\ (N)#2 | wc -c)\ngrep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expect(opensHereDocument("echo /tmp(N)(.)#2 <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("echo $(echo /tmp)(N)#2 <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("echo /tmp\\ (N)#2 <<EOF\nhi\nEOF"));
}

test "a pattern's ( in a word reads to its ), so the word and the program after it stay whole" {
    // bash with extglob and zsh read `CI=@(a|b)`, `CI=@(a|b)#2`, and
    // `CI=test(N)` as one assignment each, also as env's argument, and
    // `>out_@(a|b)` as a redirection's target, so the program after them runs.
    // bash also keeps a `;` or `>` inside the pattern.
    for ([_][]const u8{
        "CI=@(a|b) rm -rf /tmp/x",
        "CI=@(a|b)#2 rm -rf /tmp/x",
        "CI=test(N) rm -rf /tmp/x",
        "env CI=@(a|b) rm -rf /tmp/x",
        "CI=1 >out_@(a|b) rm -rf /tmp/x",
        "CI=@(a;b) rm -rf /tmp/x",
        "CI=@(a|b>out) rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=@(a|b) grep foo").?);
    try std.testing.expectEqual(@as(?usize, "echo test(N)#2".len), commandWordEnd("echo test(N)#2", "echo ".len));
    // A function's empty `()`, an array's `(`, and a `(` that starts the word
    // end it, as before.
    try std.testing.expectEqual(@as(?usize, 1), word_end("f() { :; }", 0));
    try std.testing.expectEqual(@as(?usize, 2), word_end("a=(1 2)", 0));
    try std.testing.expectEqual(@as(?usize, 0), word_end("(cd x)", 0));
}

test "a redirection's target name=( ) is a pattern, also after a blank, so the program after it stays whole" {
    // zsh reads `> a=(a|b)` as it reads `>a=(a|b)`, a file name pattern, and
    // runs the program after it, also after `>|` and `>&`. bash rejects them.
    for ([_][]const u8{
        "CI=1 > a=(a|b) rm -rf /tmp/x",
        "CI=a> b=(a|b) rm -rf /tmp/x",
        "CI=1 >> a=(a|b) rm -rf /tmp/x",
        "CI=1 >| a=(a|b) rm -rf /tmp/x",
        "CI=1 >|a=(a|b) rm -rf /tmp/x",
        "CI=1 >&a=(a|b) rm -rf /tmp/x",
        "CI=1 >\\\n a=(a|b) rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 > a=(a|b) grep foo").?);
    // The other scanners read it so too: zsh runs `grep` after the `;`, and
    // reads the here-document after the `#` that the word holds.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo hi > a=(x)#2; grep foo").?);
    try std.testing.expect(opensHereDocument("echo hi > a=(x)# <<EOF\nbody\nEOF"));
    // An array after a control operator still opens no pattern.
    try std.testing.expectEqual(@as(?usize, "true; a=".len), word_end("true; a=(1 2)", "true; ".len));
}

test "an array after a here-string's - keeps its comment, so the command after it is read" {
    // bash and zsh read `<<<- a=(1 # '` as the here-string `-`, an array,
    // and a comment that hides the `'`, so `grep` runs after the `)`.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("<<<- a=(1 # '\n); grep foo") orelse "null");
    try std.testing.expect(opensHereDocument("<<<- a=(1 # '\n) <<EOF\nbody\nEOF"));
}

test "a comment's last \\ leaves the subshell on the next line whole" {
    // The `\` of `# x\` joins no line, so `(echo 1 # don't` opens a subshell
    // whose comment hides the `'`, and the `)` on the next line closes it.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("# x\\\n(echo 1 # don't\n); grep foo").?);
    try std.testing.expect(opensHereDocument("# x\\\n(cat <<EOF\nhello\nEOF\n)"));
}

test "terminal segment keeps the last command before trailing comments and blank lines" {
    for ([_][]const u8{ "diff a b\n# note", "diff a b # note\n", "diff a b;", "diff a b\n\n", "diff a b; # note" }) |command| {
        try std.testing.expectEqualStrings("diff a b", terminal_exit_segment(command).?);
    }
    // A pipe still needs a command after it.
    try std.testing.expect(terminal_exit_segment("diff a b |") == null);
    try std.testing.expect(terminal_exit_segment("diff a b |\n# note") == null);
}

test "terminal segment refuses a command that ends in a backslash" {
    try std.testing.expect(terminal_exit_segment("grep foo bar\\") == null);
}

test "terminal segment keeps an escaped blank at its end in its last word" {
    // sh runs `printf 'x '`: the `\` quotes the blank, so the segment keeps
    // both and never ends in a `\` that escapes nothing.
    for ([_][2][]const u8{
        .{ "printf x\\ ", "printf x\\ " },
        .{ "printf x\\ ; ", "printf x\\ " },
        .{ "printf x\\\t", "printf x\\\t" },
        .{ "printf x\\   ", "printf x\\ " },
        .{ "ls; printf x\\\\\\ ", "printf x\\\\\\ " },
        // An escaped `\` quotes no blank, so the blank after it goes.
        .{ "printf x\\\\ ", "printf x\\\\" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], terminal_exit_segment(case[0]).?);
    }
}

test "terminal segment reads a line of only a line continuation as blank" {
    // The shell removes each `\` and newline pair before it reads the
    // command, so the pair runs no command and is not part of one.
    for ([_][]const u8{
        "diff a b\n\\\n# note",
        "diff a b\n\\\n",
        "diff a b;\\\n# note",
        "diff a b \\\n",
        "diff a b \\\n# note",
    }) |command| {
        try std.testing.expectEqualStrings("diff a b", terminal_exit_segment(command).?);
    }
    for ([_][]const u8{ "diff a b | \\\n", "diff a b | \\\n# note", "\\\n", " \\\n\\\n " }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    // Inside a command, a continuation stays, and an escaped `\` before a
    // newline is not one.
    try std.testing.expectEqualStrings("diff a \\\n b", terminal_exit_segment("diff a \\\n b").?);
    try std.testing.expectEqualStrings("echo a\\\\", terminal_exit_segment("echo a\\\\\n").?);
}

test "terminal segment reads a short circuit split by a line continuation" {
    // `|`, a `\` and a newline, then `|` is `||` to the shell.
    try std.testing.expect(terminal_exit_segment("false |\\\n| grep foo") == null);
    try std.testing.expect(terminal_exit_segment("false |\\\n\\\n| grep foo") == null);
    // One pipe split across lines still names the command after it.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("false |\\\n grep foo").?);
}

test "terminal segment reads the & or | of a redirection as part of the command" {
    // `>|` writes a file even with noclobber set, and `2>&1`, `&>`, and `<&`
    // copy or open file descriptors: none of them starts another command.
    for ([_][]const u8{
        "ls >| grep",
        "ls >\\\n| grep",
        "grep foo bar 2>&1",
        "grep foo bar &>out",
        "diff a b <&0",
    }) |command| {
        try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    }
    // An escaped `>` is a literal byte, so the `|` after it is a pipe.
    try std.testing.expectEqualStrings("grep", terminal_exit_segment("ls \\>| grep").?);
    // A pipe after a redirection still starts the next command.
    try std.testing.expectEqualStrings("wc -l", terminal_exit_segment("grep foo 2>&1 | wc -l").?);
    try std.testing.expect(terminal_exit_segment("grep foo 2>&1 && echo done") == null);
}

test "a # right after a process substitution in a $( ) is part of the word" {
    // bash and zsh read `<(echo 1)#2` and `>(cat >/dev/null)#2` as one word,
    // also inside `$( )`, so the `)` after it closes the `$( )`, and the last
    // segment is `ls -la`.
    for ([_][]const u8{
        "echo $(printf %s <(echo 1)#2 | wc -c)\nls -la",
        "echo $(printf %s >(cat >/dev/null)#2 | wc -c)\nls -la",
        "echo $(cat <(echo 'a)')#2)\nls -la",
        "echo $(cat <(echo $(echo 1)#2)#3)\nls -la",
        "echo $(printf %s <(echo 1)\\\n#2 | wc -c)\nls -la",
        // A line continuation between the `<` or `>` and the `(` joins them,
        // as bash reads `<\<newline>(`.
        "echo $(printf %s <\\\n(echo 1)#2 | wc -c)\nls -la",
        "echo $(printf %s >\\\n(cat >/dev/null)#2 | wc -c)\nls -la",
    }) |command| {
        std.testing.expectEqualStrings("ls -la", terminal_exit_segment(command) orelse "null") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // An assignment's value is one word, so the command after it is the program.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$(cat <(echo 1)#2) rm -rf /tmp/x"));
    // A blank before the `#`, or a subshell's `)`, still starts a comment,
    // which hides the `)` of the `$( )`.
    try std.testing.expect(terminal_exit_segment("echo $(cat <(echo 1) #2)\nls -la") == null);
    try std.testing.expect(terminal_exit_segment("echo $( (echo 1)#2)\nls -la") == null);
    // One that never closes names no segment.
    try std.testing.expect(terminal_exit_segment("cat <(echo 1\nls -la") == null);
    try std.testing.expect(terminal_exit_segment("echo $(cat >(cat\nls -la)") == null);
}

test "a here-document after a process substitution opens, and a # right after one starts no comment" {
    try std.testing.expect(opensHereDocument("cat <(echo 1)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("cat >(cat)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("diff <(sort a) <(sort b) <<EOF\nx\nEOF"));
    // After a blank the `#` starts a comment, so its `<<` opens nothing.
    try std.testing.expect(!opensHereDocument("cat <(echo 1) #2 <<EOF"));
    // A quote inside one is its own, so it hides no `<<` after it.
    try std.testing.expect(opensHereDocument("cat <(echo \"'\")#2 <<EOF\nx\nEOF"));
    // A line continuation between the `<` or `>` and the `(` joins them.
    try std.testing.expect(opensHereDocument("cat <\\\n(echo 1)#2 <<EOF\nx\nEOF"));
    try std.testing.expect(opensHereDocument("cat >\\\n(cat)#2 <<EOF\nx\nEOF"));
    // One that never closes holds the rest of the command, so no `<<` after
    // its `(` opens a here-document of the command.
    try std.testing.expect(!opensHereDocument("cat <(echo 1 <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("cat >(cat <<EOF\nx\nEOF"));
}

test "a backslash before a newline joins the start of a substitution" {
    // The shell removes the backslash and the newline before it reads `$(`.
    const command = "ls $\\\n(echo a; grep foo)";
    try std.testing.expectEqualStrings(command, terminal_exit_segment(command).?);
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$\\\n(echo a b) rm -rf /tmp/x"));
}

test "assignment values with quotes or escapes stay one word" {
    for ([_][]const u8{
        "CI='x ls' rm -rf .",
        "CI=\"x ls\" rm -rf .",
        "CI=x\\ ls rm -rf .",
        "CI=$(echo x ls) rm -rf .",
        "CI=${X:-x ls} rm -rf .",
        "CI=`echo x ls` rm -rf .",
    }) |command| {
        try std.testing.expectEqualStrings("rm", base_command_token(command).?);
        try std.testing.expectEqualStrings("rm -rf .", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("rm -rf .", analysis_command_tail("env CI=x\\ ls rm -rf ."));
    // The whole command is one assignment, so no command runs.
    try std.testing.expect(base_command_token("CI=\\ [") == null);
    try std.testing.expect(base_command_token("CI='x ls rm") == null);
    try std.testing.expectEqualStrings("CI='x ls rm", analysis_command_tail("CI='x ls rm"));
}

test "word end reads quotes and escapes as the shell does" {
    try std.testing.expectEqual(@as(?usize, 8), word_end("CI='x y' z", 0));
    try std.testing.expectEqual(@as(?usize, 8), word_end("CI=\"x y\" z", 0));
    try std.testing.expectEqual(@as(?usize, 7), word_end("CI=x\\ y z", 0));
    try std.testing.expectEqual(@as(?usize, 4), word_end("CI=1", 0));
    try std.testing.expect(word_end("CI='x", 0) == null);
    try std.testing.expect(word_end("CI=x\\", 0) == null);
}

test "word end reads substitutions as the shell does" {
    try std.testing.expectEqual(@as(?usize, 13), word_end("X=$(date +%s) rm", 0));
    try std.testing.expectEqual(@as(?usize, 11), word_end("X=${A:-a b} rm", 0));
    try std.testing.expectEqual(@as(?usize, 12), word_end("X=`date +%s` rm", 0));
    try std.testing.expectEqual(@as(?usize, 17), word_end("X=\"$(echo \"a b\")\" rm", 0));
    try std.testing.expectEqual(@as(?usize, 12), word_end("X=$((1 + 2)) rm", 0));
    try std.testing.expectEqual(@as(?usize, 13), word_end("X=$(echo ')') rm", 0));
    try std.testing.expectEqual(@as(?usize, 15), word_end("X=$(echo `a b`) rm", 0));
    // `\'` doesn't end an ANSI-C quote.
    try std.testing.expectEqual(@as(?usize, 10), word_end("X=$'a\\' b' rm", 0));
    // Inside double quotes, single quotes and `$'` are literal.
    try std.testing.expectEqual(@as(?usize, 6), word_end("X=\"'a\" b'", 0));
    for ([_][]const u8{ "X=$(echo a", "X=`a b", "X=${a b", "X=\"$(\"", "X=$'a\\' b" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
}

test "word end skips comments inside $(...) as the shell does" {
    const multiline = "CI=$(echo a\n# 1) step\necho b) grep foo";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, multiline, " grep").?), word_end(multiline, 0));
    try std.testing.expectEqualStrings("grep foo", analysis_command_tail(multiline));
    // The base command still fails closed on any newline.
    try std.testing.expect(base_command_token(multiline) == null);
    // After `;` a `#` starts a comment; inside a word or quotes it does not.
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(a;# 1) x\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a#b) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo '#)') ls"));
    // A backslash before a newline joins the lines: after a space the next
    // line's `#` starts a comment, right after a word it does not.
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a \\\n# 1)\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a\\\n#b) ls"));
    // A comment that runs to the end hides the `)`, so the substitution never closes.
    try std.testing.expect(word_end("CI=$(echo # x) ls", 0) == null);
    try std.testing.expectEqualStrings("CI=$(echo # x) ls", analysis_command_tail("CI=$(echo # x) ls"));
}

test "word end reads a carriage return inside $(...) as part of a word" {
    // `\r` is not a blank to the shell, so `a\r#` is one word, and the `)`
    // after it closes the substitution.
    const single = "CI=$(echo a\r# ) rm -rf /tmp/x";
    try std.testing.expectEqual(@as(?usize, std.mem.find(u8, single, " rm").?), word_end(single, 0));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(single));
    try std.testing.expectEqualStrings("rm -rf /tmp/x\n) ls", analysis_command_tail("CI=$(echo a\r# ) rm -rf /tmp/x\n) ls"));
    // A newline after the `\r` still ends the line, with or without a backslash before the `\r`.
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a\r\n# 1)\nb) ls"));
    try std.testing.expectEqualStrings("ls", analysis_command_tail("CI=$(echo a \\\r\n# 1)\nb) ls"));
}

test "a carriage return stays inside a top-level shell word" {
    // `\r` is not a blank to the shell, so `CI=a\r#b` is one assignment and
    // the command after it is the one that runs.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a\r#b rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=$(echo a)\r#b rm -rf /tmp/x"));
    // A word that starts with `\r` is a word, not space before one.
    try std.testing.expectEqualStrings("\r#x; rm -rf /tmp/x", analysis_command_tail("\r#x; rm -rf /tmp/x"));
    // `CI=x\rrm` is one assignment, so `-rf` is the command the shell runs.
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("CI=x\rrm -rf /tmp/x"));
    try std.testing.expect(base_command_token("CI=1\rls") == null);
}

test "a command's word holds a process substitution anywhere and a backslash at the very end" {
    // bash and zsh read each of these as one word, and `<( )` or `>( )` as
    // the target of the redirection before it.
    try std.testing.expectEqual(@as(?usize, 12), commandWordEnd("a<(echo 1)#2 b", 0));
    try std.testing.expectEqual(@as(?usize, 15), commandWordEnd("--prompt=<(pwd) x", 0));
    try std.testing.expectEqual(@as(?usize, 8), commandWordEnd("> >(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("< <(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 3), commandWordEnd("x \\", 2));
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("&>/dev/null x", 0));
    // sh, dash, and bash keep a `\` at the very end as the redirection's
    // target, a file named `\`.
    try std.testing.expectEqual(@as(?usize, 3), commandWordEnd("> \\", 0));
    try std.testing.expectEqual(@as(?usize, 2), commandWordEnd(">\\", 0));
    try std.testing.expectEqual(@as(?usize, 4), commandWordEnd("&> \\", 0));
    try std.testing.expectEqual(@as(?usize, 4), commandWordEnd("2>>\\", 0));
    // After a whole operator, a `<( )` or `>( )` is its target: bash and zsh
    // read `&><(echo 1)`, `&>><(echo 1)`, `>>>(cat)`, and `&> >(cat)` so.
    // zsh reads `>>(cat)` as `>` and `>(cat)`.
    try std.testing.expectEqual(@as(?usize, 11), commandWordEnd("&><(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 12), commandWordEnd("&>><(echo 1) x", 0));
    try std.testing.expectEqual(@as(?usize, 8), commandWordEnd(">>>(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 9), commandWordEnd("&> >(cat) x", 0));
    try std.testing.expectEqual(@as(?usize, 7), commandWordEnd(">>(cat) x", 0));
    // A substitution or redirection that never closes or gets no target ends no word.
    try std.testing.expectEqual(@as(?usize, null), commandWordEnd("<(echo", 0));
    try std.testing.expectEqual(@as(?usize, null), commandWordEnd(">\nx", 0));
    // The `>` of `&>`, `&>>`, and `<>` belongs to the operator, so the `(`
    // after it opens nothing: sh, bash, and zsh reject each, also with a
    // line continuation or a newline in it.
    for ([_][]const u8{ "&>(cat) x", "&>>(cat) x", "<>(cat) x", "&>(echo 1\n) x", "&\\\n>(cat) x", "<\\\n>(cat) x" }) |word| {
        std.testing.expectEqual(@as(?usize, null), commandWordEnd(word, 0)) catch |err| {
            std.debug.print("word: {s}\n", .{word});
            return err;
        };
    }
    // `word_end` keeps reading neither: the tail of `CI=a<(echo x)` is not peeled.
    try std.testing.expectEqual(@as(?usize, null), word_end("CI=a<(echo x); rm -rf /tmp/x", 0));
    try std.testing.expectEqual(@as(?usize, null), word_end("x \\", 2));
}

test "a skipped word ends at an unquoted control operator" {
    // The shell ends a word at `;`, `&`, `|`, `(`, and `)`, so the command
    // after the operator runs. The tail starts at the operator, and the risk
    // note splits it there.
    for ([_][2][]const u8{
        .{ "CI=a;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=a\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=a\r&&rm -rf /tmp/x", "&&rm -rf /tmp/x" },
        .{ "CI=a\r|rm -rf /tmp/x", "|rm -rf /tmp/x" },
        .{ "env CI=a\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "nice -n 5\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "stdbuf -oL\r;rm -rf /tmp/x", ";rm -rf /tmp/x" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0]));
    }
    try std.testing.expectEqual(@as(?usize, 4), word_end("CI=a;rm", 0));
    // Quoted or escaped, an operator stays in the word.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI='a;b' rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a\\;b rm -rf /tmp/x"));
    // A redirection does not change which command runs, so it stays in the word.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a>out rm -rf /tmp/x"));
}

test "the & or | of a redirection stays in a skipped word" {
    // `>&2`, `<&0`, `>&-`, `>|out`, and `&>out` redirect a file descriptor
    // and end no command, so `rm` still runs after the prefix.
    for ([_][]const u8{
        "CI=a>&2 rm -rf /tmp/x",
        "CI=a<&0 rm -rf /tmp/x",
        "CI=a>&- rm -rf /tmp/x",
        "CI=a>|out rm -rf /tmp/x",
        "CI=a&>out rm -rf /tmp/x",
        "CI=a&>>out rm -rf /tmp/x",
        "env CI=a>&2 rm -rf /tmp/x",
        "nice -5>&2 rm -rf /tmp/x",
        "stdbuf -oL>&2 rm -rf /tmp/x",
        "stdbuf -oL>|out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("grep", base_command_token("CI=a>&2 grep foo").?);
    try std.testing.expectEqualStrings("grep", base_command_token("CI=a>|out grep foo").?);
    // An escaped `>` is a plain byte, so the `&` after it ends the command.
    try std.testing.expectEqualStrings("&rm -rf /tmp/x", analysis_command_tail("CI=a\\>&rm -rf /tmp/x"));
}

test "a control operator next to a redirection still ends a skipped word" {
    // Only `&` and `|` join `<` or `>` into one operator, so a `;` or `)`
    // there ends the word as it does anywhere else.
    for ([_][]const u8{ "CI=a;>out grep foo", "CI=a)>out rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqual(@as(?usize, 4), word_end(command, 0));
    }
    // A `<` or `>` just before the operator has no target, so the word has
    // no end that names the next command. A `(` right after the word's
    // bytes opens a pattern, and one that never closes, as in `CI=a(>out`,
    // gives no end either. bash rejects that line; zsh ends an assignment's
    // open pattern at its `>`, `<`, `;`, or `&`, which the scan does not
    // read.
    for ([_][]const u8{
        "CI=a(>out rm -rf /tmp/x",
        "CI=a>; rm -rf /tmp/x",
        "CI=a<; rm -rf /tmp/x",
        "CI=a>\\\n; rm -rf /tmp/x",
        "CI=a>( grep foo",
        "CI=a<(echo x); rm -rf /tmp/x",
        "CI=a>) grep foo",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    // An escaped `>` is a plain byte, so the word ends at the `;`.
    try std.testing.expectEqual(@as(?usize, 6), word_end("CI=a\\>;rm", 0));
}

test "a two-byte redirection with no target has no clean word end" {
    // `>&`, `<&`, `>|`, `&>`, and `>>` need a target word too, and an operator
    // with its two bytes joins no third, so `>&&>out` is `>&` and then `&`.
    for ([_][]const u8{
        "CI=a>&; rm -rf /tmp/x",
        "CI=a<&; rm -rf /tmp/x",
        "CI=a>|; rm -rf /tmp/x",
        "CI=a>&& rm -rf /tmp/x",
        "CI=a>|| rm -rf /tmp/x",
        "CI=a>&| rm -rf /tmp/x",
        "CI=a<&| rm -rf /tmp/x",
        "CI=a>|& rm -rf /tmp/x",
        "CI=a>&\\\n; rm -rf /tmp/x",
        "CI=a>\\\n&; rm -rf /tmp/x",
        "CI=a>&&>out rm -rf /tmp/x",
        "CI=a&>; rm -rf /tmp/x",
        "CI=a>>; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    // With its target, the word ends at the operator after it.
    try std.testing.expectEqual(@as(?usize, 7), word_end("CI=a>&2;rm", 0));
    try std.testing.expectEqual(@as(?usize, 9), word_end("CI=a&>out;rm", 0));
}

test "terminal segment gives up at a redirection that waits for its target" {
    // The shell rejects each of these, so the command after the operator never runs.
    for ([_][]const u8{
        "diff a b >; grep foo",
        "diff a b >&; grep foo",
        "diff a b <&; grep foo",
        "diff a b >|; grep foo",
        "diff a b >&| grep foo",
        "diff a b >\n grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("diff a b >&2; grep foo").?);
}

test "terminal segment reads a pipe at the end of a line" {
    // A pipe joins no redirection, so the command on the next line is its last part.
    for ([_][]const u8{ "diff a b |\ngrep foo", "diff a b |\n  grep foo", "diff a b |\\\n\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings("grep foo", terminal_exit_segment(command).?);
    }
}

test "a redirection that waits for its target at a newline has no clean word end" {
    for ([_][]const u8{ "CI=a>&\nrm -rf /tmp/x", "CI=a>\nrm -rf /tmp/x", "CI=a>\n grep foo" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
}

test "terminal segment gives up at a redirection with no target before the end, a comment, or a parenthesis" {
    for ([_][]const u8{
        "grep foo >",
        "grep foo >&",
        "diff a b ># comment\ngrep foo",
        "diff a b >&# comment\ngrep foo",
        "diff a b >); grep foo",
        "diff a b >&); grep foo",
        "diff a b <&); grep foo",
        "diff a b >&(; grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
}

test "a redirection operator joins only the bytes the shell joins" {
    // `>&>`, `>>>`, `><`, `<&>`, and `>|>` are no operator, so the shell rejects them.
    for ([_][]const u8{
        "CI=a>&>out rm -rf /tmp/x",
        "CI=a>>>out rm -rf /tmp/x",
        "CI=a><out rm -rf /tmp/x",
        "CI=a<&>out rm -rf /tmp/x",
        "CI=a>|>out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    try std.testing.expect(terminal_exit_segment("diff a b >&>out; grep foo") == null);
    // `<<`, `<<<`, `<>`, `>>`, and `&>>` are operators, and their targets end them.
    for ([_][]const u8{ "CI=a<<EOF rm", "CI=a<<<w rm", "CI=a<>f rm", "CI=a>>f rm", "CI=a&>>f rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("cat <<<word; grep foo").?);
    try std.testing.expectEqualStrings("grep foo <>f", terminal_exit_segment("grep foo <>f").?);
}

test "a skipped word with a redirection that a comment or the end leaves without a target has no clean word end" {
    // sh, dash, bash, and zsh reject each of these and run nothing.
    for ([_][]const u8{
        "CI=a>#note\nrm -rf /tmp/x",
        "CI=a>&#note\nrm -rf /tmp/x",
        "CI=a>#note rm -rf /tmp/x",
        "CI=a>\\\n#note\nrm -rf /tmp/x",
        "CI=a>",
        "CI=a>&",
        "CI=a<<",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    // An escaped or quoted `#` is the target, and a `#` inside a word is a plain byte.
    for ([_][]const u8{ "CI=a>\\#note rm", "CI=a>\"#note\" rm", "CI=a#b>out rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
}

test "<<- is one redirection operator that waits for its here-document word" {
    // The `-` of `<<-` is part of the operator, so the shell rejects each of these.
    for ([_][]const u8{ "CI=a<<-; rm -rf /tmp/x", "CI=a<<-\nrm -rf /tmp/x", "CI=a<<->out rm -rf /tmp/x", "CI=a<<-" }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    for ([_][]const u8{
        "diff a b <<-; grep foo",
        "grep foo <<-",
        "diff a b <<-# note\ngrep foo",
        "diff a b <<-); grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    // `<<-EOF` reads `EOF` as its word, and `<-` and `<<<-` read the word `-`.
    for ([_][]const u8{ "CI=a<<-EOF rm", "CI=a<-x rm", "CI=a<<<- rm" }) |command| {
        try std.testing.expectEqual(std.mem.findScalar(u8, command, ' '), word_end(command, 0));
    }
}

test "nice and stdbuf read the arguments they get, and a redirection is none of them" {
    // sh, bash, and zsh pass `rm` as the value of `-n` or as the mode of `-o`,
    // so nice and stdbuf fail and run nothing.
    for ([_][2][]const u8{
        .{ "nice -n > out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n < /dev/null rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 2> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 5> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n 2>& 1 rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n &> out rm -rf /tmp/x", "-rf /tmp/x" },
        .{ "nice -n> out rm -rf /tmp/x", "-rf /tmp/x" },
        // `-rf` is one more option of stdbuf's.
        .{ "stdbuf -o> out rm -rf /tmp/x", "/tmp/x" },
        .{ "stdbuf -o > out rm -rf /tmp/x", "/tmp/x" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0])) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    // Here the program comes after the wrapper's own arguments, and runs.
    for ([_][]const u8{
        "nice -n > out 5 rm -rf /tmp/x",
        "nice -5> out rm -rf /tmp/x",
        "nice -n 5 rm -rf /tmp/x",
        "nice -n '5' rm -rf /tmp/x",
        "stdbuf -o L rm -rf /tmp/x",
        "stdbuf -oL > out rm -rf /tmp/x",
        "stdbuf -o > out L rm -rf /tmp/x",
        "stdbuf --output=L -e 0 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // A `>` in quotes or after a `\` is an argument, here the value of `-n`.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n '>' rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n \\> rm -rf /tmp/x"));
}

test "two or more digits before a redirection are an argument, as dash reads them" {
    // dash, /bin/sh on Linux, and zsh read the `10` of `10>/dev/null` as a
    // word, so nice, stdbuf, and timeout get `10` and run `rm`. bash reads a
    // file descriptor there and fails, so this tail is the command dash runs.
    for ([_][]const u8{
        "nice -n 10>/dev/null rm -rf /tmp/x",
        "nice -n 10</dev/null rm -rf /tmp/x",
        "nice -n 01>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null rm -rf /tmp/x",
        "timeout 10>/dev/null rm -rf /tmp/x",
        // The shell removes a line continuation first, so `1\<newline>0` is `10`.
        "nice -n 1\\\n0>/dev/null rm -rf /tmp/x",
        "stdbuf -o 1\\\n0>/dev/null rm -rf /tmp/x",
        "timeout 1\\\n0>/dev/null rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // One digit is a file descriptor in every shell, so `rm` is the value of
    // `-n`, and nice fails.
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("nice -n 2>/dev/null rm -rf /tmp/x"));
}

test "bash reads two or more digits before a redirection as a file descriptor" {
    // bash runs `rm` in each: `10>/dev/null` only redirects, so nice, stdbuf,
    // timeout, and env get the words around it. dash and zsh pass `10` on.
    for ([_][]const u8{
        "nice -n 5 10>/dev/null rm -rf /tmp/x",
        "nice 10>/dev/null rm -rf /tmp/x",
        "nice 10>/dev/null -n 5 rm -rf /tmp/x",
        "nice -n 10>/dev/null 5 rm -rf /tmp/x",
        "stdbuf -oL 10>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null L rm -rf /tmp/x",
        "timeout 10>/dev/null 5 rm -rf /tmp/x",
        "env 10>/dev/null CI=1 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("rm -rf /tmp/x", std.mem.trimStart(u8, bashAnalysisCommandTail(command), " ")) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // Where dash and zsh pass the digits on, bash reads the same as they do
    // when only one digit comes before the redirection.
    try std.testing.expectEqualStrings("-rf /tmp/x", bashAnalysisCommandTail("nice -n 2>/dev/null rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail("nice -n 2>/dev/null 5 rm -rf /tmp/x"));
}

test "env's assignment and timeout's duration take the redirections after them, and env's name joins its lines" {
    // sh, dash, bash, and zsh run `rm` in each: a redirection after env's
    // assignment or timeout's duration only redirects, and the shell removes
    // a line continuation first, so `C\<newline>I=1` is `CI=1`.
    for ([_][]const u8{
        "env CI=1 >/dev/null rm -rf /tmp/x",
        "env CI=1 2>&1 rm -rf /tmp/x",
        "env CI=1 >/dev/null 2>&1 rm -rf /tmp/x",
        "env CI=1 > out NODE_ENV=test rm -rf /tmp/x",
        "timeout 5 >/dev/null rm -rf /tmp/x",
        "timeout 5 2>/dev/null rm -rf /tmp/x",
        "timeout 5 < /dev/null rm -rf /tmp/x",
        "env C\\\nI=1 rm -rf /tmp/x",
        "env NODE\\\n_ENV=test > out rm -rf /tmp/x",
        "CI=$(echo 1) env C\\\nI=1 rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    // bash reads the `10` of `10>/dev/null` as a file descriptor, so it runs
    // `rm`; dash and zsh run `10`.
    for ([_][]const u8{
        "env CI=1 10>/dev/null rm -rf /tmp/x",
        "timeout 5 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail(command));
        try std.testing.expectEqualStrings("10>/dev/null rm -rf /tmp/x", analysis_command_tail(command));
    }
    // A name that env may not set, also once its lines join, keeps the whole
    // command, and so does an escaped `=`.
    for ([_][]const u8{
        "env MY_\\\nSECRET=1 rm -rf /tmp/x",
        "env C\\=1 rm -rf /tmp/x",
        "env \\\n=1 rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    // At a newline or an operator after the redirection, the command ends,
    // and the next one is read.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("env CI=1 >/dev/null\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("timeout 5 >/dev/null;rm -rf /tmp/x"));
}

test "an assignment and nohup, time, or unbuffer take the redirections after them, and an assignment's name joins its lines" {
    // sh, dash, bash, and zsh run `rm` in each: a redirection after an
    // assignment or one of these prefixes only redirects, and the shell
    // removes a line continuation first, so `NODE\<newline>_ENV=test` is
    // `NODE_ENV=test`, also after a `$`.
    for ([_][]const u8{
        "nohup >/dev/null rm -rf /tmp/x",
        "time >/dev/null rm -rf /tmp/x",
        "unbuffer 2>&1 rm -rf /tmp/x",
        "nohup > out 2>&1 rm -rf /tmp/x",
        "CI=1 >/dev/null rm -rf /tmp/x",
        "CI=1 2>&1 rm -rf /tmp/x",
        "CI=1 > out NODE_ENV=test rm -rf /tmp/x",
        "env CI=1 NODE_ENV=test >/dev/null rm -rf /tmp/x",
        "NODE\\\n_ENV=test > out rm -rf /tmp/x",
        "CI=$(echo 1) NODE\\\n_ENV=test rm -rf /tmp/x",
        "CI=1 nohup >/dev/null rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    // bash reads the `10` of `10>/dev/null` as a file descriptor, so it runs
    // `rm`; dash and zsh run `10`.
    for ([_][]const u8{
        "nohup 10>/dev/null rm -rf /tmp/x",
        "CI=1 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("rm -rf /tmp/x", bashAnalysisCommandTail(command));
        try std.testing.expectEqualStrings("10>/dev/null rm -rf /tmp/x", analysis_command_tail(command));
    }
    // A name that may not be set, also once its lines join, keeps the whole
    // command, and so does an escaped `=`.
    for ([_][]const u8{
        "MY_\\\nSECRET=1 > out rm -rf /tmp/x",
        "C\\=1 rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings(command, analysis_command_tail(command));
    }
    // An operator after the redirections ends the command there.
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("nohup >/dev/null;rm -rf /tmp/x"));
    try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail("CI=1 >/dev/null;rm -rf /tmp/x"));
}

test "a prefix's word is read past the redirections before and in it, and its name joins its lines" {
    // sh, dash, bash, and zsh run `rm` in each: `nohup>/dev/null` is `nohup`
    // and a redirection, a redirection before the prefix only redirects, and
    // the shell removes a line continuation first, so `no\<newline>hup` is
    // `nohup`, also after a `$`.
    for ([_][]const u8{
        "nohup>/dev/null rm -rf /tmp/x",
        "time>/dev/null rm -rf /tmp/x",
        ">/dev/null nohup rm -rf /tmp/x",
        "2>&1 nice -n 5 rm -rf /tmp/x",
        "env>/dev/null CI=1 rm -rf /tmp/x",
        "timeout>/dev/null 5 rm -rf /tmp/x",
        "CI=$(echo 1) no\\\nhup >/dev/null rm -rf /tmp/x",
        "ni\\\nce -n 5 rm -rf /tmp/x",
        ">/dev/null rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    // A here-document's body is no command, so the command stays as written.
    const heredoc = "<<EOF nohup rm -rf /tmp/x\nhi\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    // An assignment's redirections go with it before the program too.
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 >/dev/null grep foo").?);
    try std.testing.expectEqualStrings("grep", base_command_token("CI=1 2>&1 grep foo").?);
}

test "the tail reads the prefixes of the next line from its start" {
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=1\nnice rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nstdbuf -oL rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nnice -n > out2\nrm -rf /tmp/x"));
    // A word the tail refuses on the next line keeps that line and the ones
    // after it, not the redirection of the line before.
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail("CI=1\nMY_SECRET=1 rm -rf /tmp/x"));
    // An assignment that opens a here-document is not peeled.
    const heredoc = "CI=1<<EOF\nrm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
}

test "a line with no program, as one of redirections or one that a comment ends, leaves the tail to the next line" {
    // sh, dash, bash, and zsh run `rm` in each: `>/dev/null` alone only opens
    // the file, and a comment runs to its newline.
    for ([_][]const u8{
        ">/dev/null\nnohup rm -rf /tmp/x",
        "2>&1 </dev/null\nnice -n 5 rm -rf /tmp/x",
        ">/dev/null\nCI=1 nohup rm -rf /tmp/x",
        ">/dev/null # quiet\nnohup rm -rf /tmp/x",
        "CI=1 # quiet\nnohup rm -rf /tmp/x",
        "# clean up\nnice rm -rf /tmp/x",
        "# <<EOF\nnohup rm -rf /tmp/x",
        ">/dev/null\n\n# a\n\nnohup rm -rf /tmp/x",
    }) |command| {
        for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
            std.testing.expectEqualStrings("rm -rf /tmp/x", tail) catch |err| {
                std.debug.print("command: {s}\n", .{command});
                return err;
            };
        }
    }
    // A word the tail refuses on the next line keeps that line and the ones after it.
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail(">/dev/null\nMY_SECRET=1 rm -rf /tmp/x"));
    // A here-document's body is no command, so the command stays as written.
    const heredoc = ">/dev/null <<EOF\nnohup rm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    // A comment that no newline ends holds the rest of the text.
    try std.testing.expectEqualStrings("# rm -rf /tmp/x", analysis_command_tail(">/dev/null # rm -rf /tmp/x"));
}

test "the base command is read past the redirections before it and in its word" {
    for ([_][]const u8{
        ">/dev/null grep foo",
        "2>&1 </dev/null grep foo",
        "CI=1 grep>/dev/null foo",
        "CI=1>/dev/null grep foo",
    }) |command| {
        std.testing.expectEqualStrings("grep", base_command_token(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // A redirection's target is no program, so `foo` runs, and a
    // here-document's body is no command.
    try std.testing.expect(base_command_token(">/dev/null") == null);
    try std.testing.expectEqualStrings("foo", base_command_token("> grep foo").?);
    try std.testing.expect(base_command_token("<<EOF grep foo") == null);
}

test "a command's next argument goes past redirections and keeps a process substitution in its word" {
    const Case = struct { command: []const u8, text: ?[]const u8 };
    for ([_]Case{
        .{ .command = "  rm -rf", .text = "rm" },
        .{ .command = "&>/dev/null rm", .text = "rm" },
        .{ .command = "> out 2>&1 <in rm", .text = "rm" },
        .{ .command = "\\\n>/dev/null\\\n rm", .text = "rm" },
        .{ .command = "-o>out x", .text = "-o" },
        .{ .command = "--prompt=<(echo hi) rm", .text = "--prompt=<(echo hi)" },
        .{ .command = "<(echo 1) rm", .text = "<(echo 1)" },
        .{ .command = "CI=a<(echo 1) rm", .text = "CI=a<(echo 1)" },
        .{ .command = "'a b' c", .text = "'a b'" },
        .{ .command = "> >(cat) rm", .text = "rm" },
        .{ .command = "&><(echo 1) rm", .text = "rm" },
        // dash and zsh pass the `10` of `10>out` on as an argument.
        .{ .command = "10>out rm", .text = "10" },
        // A redirection with nothing after it, a control operator, a
        // newline, a comment, and a word that never closes end the arguments.
        .{ .command = "&>/dev/null", .text = null },
        .{ .command = "# rm -rf /tmp/x", .text = null },
        .{ .command = ">/dev/null # rm", .text = null },
        .{ .command = "a#b", .text = "a#b" },
        .{ .command = "  ", .text = null },
        .{ .command = "; rm", .text = null },
        .{ .command = "\nrm", .text = null },
        .{ .command = "'rm", .text = null },
    }) |case| {
        const got: ?[]const u8 = if (nextCommandArgument(case.command, 0, .word)) |argument| argument.text else null;
        std.testing.expectEqualDeep(case.text, got) catch |err| {
            std.debug.print("command: {s}\n", .{case.command});
            return err;
        };
    }
    // bash reads the `10` of `10>out` as a file descriptor.
    try std.testing.expectEqualStrings("rm", nextCommandArgument("10>out rm", 0, .descriptor).?.text);
    // Its start and end are its word's, past the redirections before it.
    const argument = nextCommandArgument("> out -o>x y", 0, .word).?;
    try std.testing.expectEqual(@as(usize, 6), argument.start);
    try std.testing.expectEqual(@as(usize, 10), argument.end);
}

test "an argument keeps the <, >, and &> in its pattern" {
    // bash with extglob prints `@(a|b>out) AFTER` for `echo @(a|b>out)
    // AFTER`: the pattern holds its `>`, and only a `>` after it redirects.
    const Case = struct { command: []const u8, text: []const u8 };
    for ([_]Case{
        .{ .command = "@(a|b>out) foo", .text = "@(a|b>out)" },
        .{ .command = "@(a|b<in) foo", .text = "@(a|b<in)" },
        .{ .command = "@(a|b&>out) foo", .text = "@(a|b&>out)" },
        .{ .command = "@(a|b>out)>file foo", .text = "@(a|b>out)" },
        .{ .command = "-@(a>n) foo", .text = "-@(a>n)" },
        .{ .command = "x\\\n@(a|b>out) foo", .text = "x\\\n@(a|b>out)" },
    }) |case| {
        for ([_]RedirectDigits{ .word, .descriptor }) |digits| {
            for ([_][]const u8{ nextCommandArgument(case.command, 0, digits).?.text, nextArgument(case.command, 0, digits).?.text }) |text| {
                std.testing.expectEqualStrings(case.text, text) catch |err| {
                    std.debug.print("command: {s}\n", .{case.command});
                    return err;
                };
            }
        }
    }
}

test "a here-document opens outside comments, quotes, and substitutions" {
    try std.testing.expect(opensHereDocument("cat <<EOF\nhi\nEOF"));
    try std.testing.expect(opensHereDocument("# don't\ncat <<grep\nhello\ngrep"));
    try std.testing.expect(opensHereDocument("a#b <<EOF\nx\nEOF"));
    try std.testing.expect(!opensHereDocument("grep foo # <<bar"));
    try std.testing.expect(!opensHereDocument("echo '<<x' \"<<y\" $(( 1 << 2 ))"));
    try std.testing.expect(!opensHereDocument("cat <<< word"));
}

test "a command that opens a here-document has no terminal segment" {
    // The last line of each is the delimiter, not a grep that ran.
    for ([_][]const u8{
        "cat <<grep\nhello\ngrep",
        "cat <<-grep\nhello\n\tgrep",
        "CI=1<<grep\nhello\ngrep",
        "ls; cat <<grep\nhello\ngrep",
    }) |command| {
        std.testing.expect(terminal_exit_segment(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // A here-string, or a `<<` in quotes or a comment, opens none.
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("cat <<<word; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo '<<x'; grep foo").?);
    try std.testing.expectEqualStrings("grep foo", terminal_exit_segment("echo a # <<x\ngrep foo").?);
}

test "timeout's and env's arguments end at a newline, so the tail is the command as written" {
    // `timeout` or `env` on a line of its own gets no argument from the next
    // line, which is a command of its own.
    for ([_][]const u8{
        "timeout\n5 rm -rf /tmp/x",
        "env\nCI=1 rm -rf /tmp/x",
        "timeout # 5\n5 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings(command, analysis_command_tail(command)) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // An argument after a line continuation is still on the same line.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("timeout \\\n5 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("env \\\nCI=1 rm -rf /tmp/x"));
    // `5>out` sends file descriptor 5 to `out`, so `rm` is timeout's
    // duration, which it refuses, and no command runs.
    const fd_redirect = "timeout 5>out rm -rf /tmp/x";
    try std.testing.expectEqualStrings(fd_redirect, analysis_command_tail(fd_redirect));
}

test "the tail starts on the next line when a wrapper's arguments end at a newline" {
    // The next line's words are no prefix of the line before, so a word there
    // that the tail would refuse, as `MY_SECRET=1`, leaves the redirection of
    // the line before out of the tail.
    try std.testing.expectEqualStrings("MY_SECRET=1 rm -rf /tmp/x", analysis_command_tail("nice -n > out\nMY_SECRET=1 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("env -u FOO; rm -rf /tmp/x", analysis_command_tail("stdbuf -o > out\nenv -u FOO; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n 5 > out\nrm -rf /tmp/x"));
    // The redirections after nice's own arguments are no part of the tail.
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("nice -n 5 > out; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice > out rm -rf /tmp/x"));
}

test "nice's and stdbuf's arguments end where the command does" {
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n > out\nrm -rf /tmp/x"));
    // A comment ends the command at its newline, so the tail is the next
    // line, and it starts at an operator, which the analysis reads.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("stdbuf -o # -o\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n # c\nrm -rf /tmp/x"));
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("nice -n > out; rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("; rm -rf /tmp/x", analysis_command_tail("stdbuf -oL > out; rm -rf /tmp/x"));
    // A here-document keeps the whole command, whose analysis reads no body.
    const heredoc = "stdbuf -oL << EOF\nrm -rf /tmp/x\nEOF";
    try std.testing.expectEqualStrings(heredoc, analysis_command_tail(heredoc));
    // Line continuations are no bytes of an argument.
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("nice -n 2\\\n> out rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -\\\nn 5 rm -rf /tmp/x"));
}

test "a redirection still waits for its target after blanks" {
    // sh, bash, and zsh reject each of these and run nothing.
    for ([_][]const u8{
        "CI=a> ",
        "CI=a>& ",
        "CI=a<<- ",
        "CI=a>\t",
        "CI=a> #note\nrm -rf /tmp/x",
        "CI=a>& #note\nrm -rf /tmp/x",
        "CI=a<<- #note\nrm -rf /tmp/x",
        "CI=a<<- ; rm -rf /tmp/x",
        "CI=a<<- \nrm -rf /tmp/x",
        "CI=a> ; rm -rf /tmp/x",
        "CI=a> \nrm -rf /tmp/x",
        "CI=a> >out rm -rf /tmp/x",
        "CI=a> | rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(word_end(command, 0) == null);
    }
    for ([_][]const u8{
        "diff a b <<- ; grep foo",
        "diff a b <<- # note\ngrep foo",
        "diff a b <<- ); grep foo",
        "grep foo <<- ",
        "diff a b > # note\ngrep foo",
        "diff a b > ; grep foo",
        "grep foo > ",
        "grep foo >\t",
        "diff a b > >out; grep foo",
    }) |command| {
        try std.testing.expect(terminal_exit_segment(command) == null);
    }
    // The word after the blanks is the target, so the program comes after it.
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("CI=a> out rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("-rf /tmp/x", analysis_command_tail("CI=a> rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("foo", base_command_token("CI=a> grep foo").?);
    try std.testing.expectEqualStrings("grep foo > out", terminal_exit_segment("diff a b; grep foo > out").?);
}

test "the tail after a skipped word with a substitution starts at its operator" {
    // The risk note gives up at `$`, a backquote, or a redirection, so the
    // tail leaves out the skipped word and starts at the operator after it.
    for ([_][2][]const u8{
        .{ "CI=$(echo a);rm -rf /tmp/x", ";rm -rf /tmp/x" },
        .{ "CI=$(echo a); rm -rf /tmp/x", "; rm -rf /tmp/x" },
        .{ "CI=${X:-a}&&rm -rf /tmp/x", "&&rm -rf /tmp/x" },
        .{ "CI=`echo a`|rm -rf /tmp/x", "|rm -rf /tmp/x" },
        .{ "CI=a>out; rm -rf /tmp/x", "; rm -rf /tmp/x" },
        .{ "env CI=$(echo a); rm -rf /tmp/x", "; rm -rf /tmp/x" },
    }) |case| {
        try std.testing.expectEqualStrings(case[1], analysis_command_tail(case[0]));
    }
}

test "nice and stdbuf arguments are read as shell words" {
    // A quoted space stays in the argument, so the `;` after it ends it.
    for ([_][]const u8{ "nice -n '5 6';rm -rf /tmp/x", "nice -5' ';rm -rf /tmp/x", "stdbuf -o'L ';rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings(";rm -rf /tmp/x", analysis_command_tail(command));
    }
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("nice -n 5 rm -rf /tmp/x"));
    try std.testing.expectEqualStrings("rm -rf /tmp/x", analysis_command_tail("stdbuf -oL -eL rm -rf /tmp/x"));
    // A quote that never closes leaves the whole command.
    try std.testing.expectEqualStrings("nice -n '5 rm -rf /tmp/x", analysis_command_tail("nice -n '5 rm -rf /tmp/x"));
}

/// Pieces of generated commands: the wrappers and environment assignments
/// the classifier peels, and the quotes, escapes, substitutions, and comments
/// that move a word boundary that a split on whitespace cannot see.
const fuzz_fragments = [_][]const u8{
    " ",    "\t",   "\n",   "ls",    "rm",   "grep",   "git",  "find",
    "-rf",  "x",    "[",    "CI=",   "CI=1", "TERM=",  "FOO=", "env",
    "nice", "-n",   "5",    "-5",    "time", "stdbuf", "-oL",  "timeout",
    "10s",  "sudo", "bash", "nohup", "'",    "\"",     "\\",   "\\ ",
    "|",    "&&",   "&",    ";",     ">",    "=",      "-",    "\u{e9}",
    "$(",   ")",    "${",   "}",     "`",    "$'",     "#",    "\r",
    "\\\n", ">|",   ">&",   "<",     "<<-",  "&>",     "2>",   "<<",
    "<<<",  "<(",   ">(",   "10>",   "(",    "@(",
};

fn writeFuzzCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (0..smith.valueRangeAtMost(u8, 0, 16)) |_| {
        if (smith.boolWeighted(7, 1)) {
            try out.writeAll(fuzz_fragments[smith.index(fuzz_fragments.len)]);
            continue;
        }
        var raw: [4]u8 = undefined;
        try out.writeAll(raw[0..smith.slice(&raw)]);
    }
}

fn isWithin(outer: []const u8, inner: []const u8) bool {
    const start = @intFromPtr(inner.ptr);
    return start >= @intFromPtr(outer.ptr) and start + inner.len <= @intFromPtr(outer.ptr) + outer.len;
}

fn fuzzClassification(_: void, smith: *std.testing.Smith) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFuzzCommand(smith, &writer) catch |err| switch (err) {
        // A full buffer ends the command early, which is still a command.
        error.WriteFailed => {},
    };
    const command = writer.buffered();

    // A here-document opens at an unquoted `<<`, so a command without two
    // `<` bytes opens none.
    if (opensHereDocument(command)) try std.testing.expect(std.mem.count(u8, command, "<") >= 2);

    for ([_][]const u8{ analysis_command_tail(command), bashAnalysisCommandTail(command) }) |tail| {
        try std.testing.expect(isWithin(command, tail));
        try std.testing.expectEqual(@intFromPtr(command.ptr) + command.len, @intFromPtr(tail.ptr) + tail.len);
    }
    // A command's word only adds pieces to a word, so where `word_end` ends
    // a word, `commandWordEnd` ends it there too.
    if (word_end(command, 0)) |end| try std.testing.expectEqual(@as(?usize, end), commandWordEnd(command, 0));
    // Each argument `nextCommandArgument` reads lies in its word, past where
    // the reader started, so a caller that goes on from its end always moves.
    for ([_]RedirectDigits{ .word, .descriptor }) |digits| {
        var cursor: usize = 0;
        while (nextCommandArgument(command, cursor, digits)) |argument| {
            try std.testing.expect(argument.start >= cursor and argument.end > argument.start and argument.end <= command.len);
            try std.testing.expect(argument.text.len > 0 and isWithin(command[argument.start..argument.end], argument.text));
            // It ends at its word's end or where a redirection starts, so its
            // text is one whole word: a cut in a quote or a pattern, as
            // `@(a|b` of `@(a|b>out)`, would leave that open.
            try std.testing.expectEqual(@as(?usize, argument.text.len), commandWordEnd(argument.text, 0));
            cursor = argument.end;
        }
    }
    if (terminal_exit_segment(command)) |segment| {
        try std.testing.expect(isWithin(command, segment) and segment.len > 0);
        try std.testing.expectEqualStrings(lex.trimCommand(segment), segment);
        // A here-document's body is no command, so no segment is read from it.
        try std.testing.expect(!opensHereDocument(command));
    }

    const base = base_command_token(command) orelse return;
    try std.testing.expect(isWithin(command, base));
    try std.testing.expect(std.mem.findAny(u8, base, whitespace) == null);
    // The base command is the first word the shell runs after the
    // environment assignments. Callers look for shell operators before they
    // ask for it, so only a simple command, with no operators, is compared.
    // The lexer reads `$` and backquotes literally, so a command with a
    // substitution is left to the `word_end` tests.
    if (std.mem.findAny(u8, command, "$`") != null) return;
    var argv = lex.tokenize_argv(std.testing.allocator, command) catch return;
    defer argv.deinit(std.testing.allocator);
    for (argv.tokens) |token| {
        if (!token.quoted and std.mem.findNone(u8, token.raw, "&|;<>(){}") == null) return;
    }
    for (argv.tokens) |token| {
        if (is_env_assignment(token.value)) continue;
        try std.testing.expectEqualStrings(token.value, base);
        return;
    }
    // Every word the shell reads is an assignment, so no command runs.
    return error.TestBaseCommandMissing;
}

test "classifying generated commands stays inside the command and agrees with the lexer" {
    try std.testing.fuzz({}, fuzzClassification, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").command_classification.*),
    });
}
