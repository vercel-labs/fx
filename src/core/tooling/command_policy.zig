const std = @import("std");
const command_classification = @import("../shell_command/command_classification.zig");
const command_lex = @import("../shell_command/command_lex.zig");

const DestructiveEffect = enum {
    discard_version_control_state,
    remove_files,
};

/// Returns a destructive effect only when it appears at an executed command
/// position. Unknown wrappers and quoted or argument text remain unresolved.
fn destructive_effect_for(command: []const u8) ?DestructiveEffect {
    var buffer: [max_joined_command_bytes]u8 = undefined;
    for (analysisTails(joinLineContinuations(command, &buffer))) |analysis| {
        if (destructive_effect_in_analysis(analysis)) |effect| return effect;
    }
    return null;
}

/// The command's tail past its safe prefixes as each shell reads two or more
/// digits right before `<` or `>`: dash and zsh read a word, so
/// `nice -n 10>/dev/null rm` runs `rm`, and bash reads a file descriptor, so
/// `nice -n 5 10>/dev/null rm` runs `rm`. A command gets a note when either
/// shell runs what the note is about.
fn analysisTails(command: []const u8) [2][]const u8 {
    return .{ command_classification.analysis_command_tail(command), command_classification.bashAnalysisCommandTail(command) };
}

/// Returns a short policy note for command text with a high-risk shape.
pub fn command_risk_note_for(command: []const u8) ?[]const u8 {
    const risk = destructive_effect_for(command) orelse return null;
    return risk_note_for(risk);
}

/// Returns a narrow alternative when the command text has an unambiguous safer path.
pub fn command_safer_alternative_for(written: []const u8) ?[]const u8 {
    var buffer: [max_joined_command_bytes]u8 = undefined;
    const command = joinLineContinuations(written, &buffer);
    const tails = analysisTails(command);
    for (tails) |tail| {
        if (destructive_effect_in_analysis(tail)) |risk| return safer_alternative_for_risk(risk);
    }

    if (has_shell_boundary(command)) return null;
    const analysis = tails[0];
    const base = command_classification.base_command_token(analysis) orelse return null;
    if (std.mem.eql(u8, base, "cat") or std.mem.eql(u8, base, "less") or std.mem.eql(u8, base, "more")) {
        return "safer: use read_file for file inspection";
    }
    if (std.mem.eql(u8, base, "ls")) {
        return "safer: use glob_files for discovery";
    }
    if (is_pattern_matcher(base)) {
        return "safer: use grep_files for exact local search";
    }
    if (std.mem.eql(u8, base, "find")) {
        return "safer: use glob_files for discovery";
    }
    return null;
}

fn risk_note_for(risk: DestructiveEffect) []const u8 {
    return switch (risk) {
        .discard_version_control_state => "note: command may discard version-control state",
        .remove_files => "note: command may remove files forcefully",
    };
}

fn safer_alternative_for_risk(risk: DestructiveEffect) []const u8 {
    return switch (risk) {
        .discard_version_control_state => "safer: inspect git status first and revert only the intended files",
        .remove_files => "safer: inspect targets first",
    };
}

/// Returns an informational annotation for non-error non-zero exit codes.
fn semantic_exit_annotation(command_text: []const u8, exit_code: i64, stderr_text: []const u8) ?[]const u8 {
    if (exit_code == 0) return null;

    var buffer: [max_joined_command_bytes]u8 = undefined;
    for (analysisTails(joinLineContinuations(command_text, &buffer))) |analysis| {
        if (exitAnnotationFor(analysis, exit_code, stderr_text)) |note| return note;
    }
    return null;
}

fn exitAnnotationFor(analysis: []const u8, exit_code: i64, stderr_text: []const u8) ?[]const u8 {
    // A command that opens a here-document has no terminal segment, as its
    // body is no command, so it gets no note.
    const terminal = command_classification.terminal_exit_segment(analysis) orelse return null;
    // A `$` before the last command, as in `CI=$(echo 1) gr\<newline>ep foo`,
    // keeps `semantic_exit_annotation` from joining the lines, so the last
    // command's own lines are joined here.
    var buffer: [max_joined_command_bytes]u8 = undefined;
    const base = command_classification.base_command_token(joinLineContinuations(terminal, &buffer)) orelse return null;

    if (is_pattern_matcher(base)) {
        return if (exit_code == 1) "note: no matches found" else null;
    }
    if (std.mem.eql(u8, base, "find")) {
        if (exit_code != 1 or !looks_like_find_access_issue(stderr_text)) return null;
        return "note: some paths could not be read";
    }
    if (std.mem.eql(u8, base, "diff") or std.mem.eql(u8, base, "cmp")) {
        return if (exit_code == 1) "note: compared files differ" else null;
    }
    if (std.mem.eql(u8, base, "test") or std.mem.eql(u8, base, "[")) {
        return if (exit_code == 1) "note: condition evaluated false" else null;
    }
    return null;
}

/// The longest command whose line continuations the policy joins before it
/// reads the words. A longer command is read as written.
const max_joined_command_bytes = 64 * 1024;

/// `command` without the `\` and newline pairs that the shell removes before
/// it splits words, so `r\<newline>m` and `sudo \<newline>-u root rm` read
/// as `rm` and `sudo -u root rm`. A pair stays in single quotes, in a
/// comment, and after an escaping `\`. A `#` right after the `)` of a `<( )`
/// or `>( )` is part of its word, as bash reads `<(echo 1)#2`, so it starts
/// no comment. The joined command goes to `buffer`.
/// `command` comes back as written when it has no pair, when it does not
/// fit, or when a `$`, a backquote, or a `<<` comes outside single quotes,
/// even with a pair between its bytes: a substitution such as `"$(echo '"')"`
/// nests quotes this scan does not follow, the shells read pairs in `$'...'`
/// differently, and a here-document's body is no command.
fn joinLineContinuations(command: []const u8, buffer: []u8) []const u8 {
    if (std.mem.find(u8, command, "\\\n") == null or command.len > buffer.len) return command;

    var len: usize = 0;
    var quote: enum { none, single, double } = .none;
    var in_comment = false;
    // Whether the next byte starts a word, so a `#` there starts a comment.
    // A removed pair keeps it: `a\<newline>#b` is the word `a#b`.
    var word_start = true;
    // The parentheses open at the scan, one bit each, the innermost in bit
    // 0: a 1 for the `(` of a `<(` or `>(`, after whose `)` the word goes on,
    // as in `<(echo 1)#2`, and a 0 for a subshell's. A deeper nest stays as
    // written.
    var parens: u64 = 0;
    var depth: usize = 0;
    // How deep the scan is in a ksh pattern or a zsh glob qualifier, as in
    // `@(#a|b)` or `test(N)`: a `#` in one starts no comment, and the word
    // goes on after its `)`.
    var pattern_depth: usize = 0;
    // Whether the byte before is an unquoted `<` or `>`. A removed pair
    // keeps it, as bash reads `<\<newline>(` as `<(`.
    var after_angle = false;
    // Where a comment ended the line before: its `\` joins no line, so a
    // look-back from a `(` stops at its newline.
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];
        const follows_angle = after_angle;
        after_angle = false;
        if (in_comment) {
            in_comment = ch != '\n';
            word_start = !in_comment;
            if (!in_comment) line_start = i;
        } else if (quote == .single) {
            if (ch == '\'') quote = .none;
        } else if (ch == '\\' and i + 1 < command.len) {
            i += 1;
            if (command[i] == '\n') {
                after_angle = follows_angle;
                continue;
            }
            buffer[len] = ch;
            buffer[len + 1] = command[i];
            len += 2;
            word_start = false;
            continue;
        } else if (ch == '$' or ch == '`') {
            return command;
        } else if (quote == .double) {
            if (ch == '"') quote = .none;
        } else if (pattern_depth > 0) {
            switch (ch) {
                '(' => pattern_depth += 1,
                ')' => pattern_depth -= 1,
                '\'' => quote = .single,
                '"' => quote = .double,
                else => {},
            }
            word_start = false;
        } else if (ch == '(' and !word_start and command_lex.opensPatternAfterWordAt(command[line_start..], i - line_start)) {
            pattern_depth = 1;
            word_start = false;
        } else {
            if (ch == '<' and command_lex.byteAfterContinuations(command, i + 1) == '<') return command;
            in_comment = ch == '#' and word_start;
            if (ch == '\'') quote = .single;
            if (ch == '"') quote = .double;
            word_start = std.mem.findScalar(u8, command_lex.word_delimiters, ch) != null;
            switch (ch) {
                '(' => {
                    if (depth == @bitSizeOf(u64)) return command;
                    parens = parens << 1 | @intFromBool(follows_angle);
                    depth += 1;
                },
                ')' => if (depth > 0) {
                    if (parens & 1 == 1) word_start = false;
                    parens >>= 1;
                    depth -= 1;
                },
                '<', '>' => after_angle = true,
                else => {},
            }
        }
        buffer[len] = ch;
        len += 1;
    }
    return buffer[0..len];
}

fn destructive_effect_in_analysis(command: []const u8) ?DestructiveEffect {
    var effect: ?DestructiveEffect = null;
    var in_single = false;
    var in_double = false;
    var escaped = false;
    var in_comment = false;
    var word_active = false;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const ch = command[i];
        if (in_comment) {
            if (ch != '\n') continue;
            in_comment = false;
            word_active = false;
            segment_start = i + 1;
            continue;
        }
        if (escaped) {
            escaped = false;
            if (ch != '\n') word_active = true;
            continue;
        }
        if (ch == '\\' and !in_single) {
            escaped = true;
            continue;
        }
        if (ch == '\'' and !in_double) {
            in_single = !in_single;
            word_active = true;
            continue;
        }
        if (ch == '"' and !in_single) {
            in_double = !in_double;
            word_active = true;
            continue;
        }
        if (!in_single and (ch == '$' or ch == '`')) return null;
        if (in_single or in_double) continue;
        if (ch == '#' and !word_active) {
            if (effect == null) {
                effect = warning_at_command_position(command[segment_start..i]);
            }
            in_comment = true;
            continue;
        }
        // `\r` is not a blank to the shell, so it stays part of the word.
        if (ch == ' ' or ch == '\t') {
            word_active = false;
            continue;
        }
        if (ch == '<' or ch == '>' or ch == '(' or ch == ')' or
            ch == '{' or ch == '}') return null;

        const boundary_start = i;
        const boundary_end = switch (ch) {
            ';', '\n', '&' => blk: {
                if (ch == '&' and i + 1 < command.len and command[i + 1] == '&') {
                    i += 1;
                    break :blk i + 1;
                }
                break :blk i + 1;
            },
            '|' => blk: {
                if (i + 1 < command.len and command[i + 1] == '|') {
                    i += 1;
                    break :blk i + 1;
                }
                break :blk i + 1;
            },
            else => {
                word_active = true;
                continue;
            },
        };
        if (effect == null) {
            effect = warning_at_command_position(command[segment_start..boundary_start]);
        }
        word_active = false;
        segment_start = boundary_end;
    }
    if (in_single or in_double or escaped) return null;
    if (!in_comment and effect == null) {
        effect = warning_at_command_position(command[segment_start..]);
    }
    return effect;
}

/// A command here has no `<` or `>` (`destructive_effect_in_analysis`
/// refuses them), so how a shell reads two or more digits before one matters
/// only in an `su -c` script.
fn warning_at_command_position(command: []const u8) ?DestructiveEffect {
    return switch (readCommandPosition(command, .word)) {
        .effect => |effect| effect,
        .su_script => |script| warning_in_su_script(script),
    };
}

/// What decides the effect of the command at a command position: the
/// effect itself, or the script of an `su -c`, whose own command does.
const CommandPosition = union(enum) { effect: ?DestructiveEffect, su_script: SuScript };

/// Reads the command at a command position. `sudo` and `doas` run the
/// command after their options, so the loop reads that one next, and a long
/// run of them needs no deeper stack. Its callers give it no command that
/// opens a here-document: `destructive_effect_in_analysis` refuses every
/// `<`, and `warning_in_su_script` refuses a first command that opens one.
/// Its words are read with `nextCommandArgument`, so the program comes after
/// the assignments and the redirections before it, as in `CI=a<(pwd) rm` or
/// `&>/dev/null rm`. Here and in the readers it calls, a name or an option
/// is compared without its line continuations (`max_joined_word_bytes`).
fn readCommandPosition(command: []const u8, digits: command_classification.RedirectDigits) CommandPosition {
    var current = command;
    while (true) {
        var first = command_classification.nextCommandArgument(current, 0, digits) orelse return .{ .effect = null };
        while (command_classification.startsAssignment(first.text)) {
            first = command_classification.nextCommandArgument(current, first.end, digits) orelse return .{ .effect = null };
        }
        var name_buffer: [max_joined_word_bytes]u8 = undefined;
        const name = command_classification.joinedWord(first.text, &name_buffer);

        if (std.mem.eql(u8, name, "su")) {
            return if (su_command_tail(current, first.end, digits)) |script| .{ .su_script = script } else .{ .effect = null };
        }
        if (privileged_command_tail(current, name, first.end, digits)) |tail| {
            current = tail;
            continue;
        }

        const rest = current[first.end..];
        return .{ .effect = git_destructive_effect(name, rest, digits) orelse file_removal_effect(name, rest, digits) };
    }
}

/// The longest word that the readers of a command position compare without
/// its line continuations, as the shell reads `r\<newline>m` as `rm` and
/// `-\<newline>-hard` as `--hard`. They compare each word so, as a `$` before
/// the word, as in `CI=$(echo 1) r\<newline>m`, keeps
/// `joinLineContinuations` from joining the command first. A longer word is
/// compared as written.
const max_joined_word_bytes = 256;

fn privileged_command_tail(command: []const u8, name: []const u8, end: usize, digits: command_classification.RedirectDigits) ?[]const u8 {
    if (std.mem.eql(u8, name, "sudo") or std.mem.eql(u8, name, "doas")) {
        return sudo_like_command_tail(command, end, digits);
    }
    return null;
}

/// `su -c` hands its script to another shell, which removes the line
/// continuations that the quotes kept, as `su -c 'r\<newline>m -rf x'` runs
/// `rm`. In double quotes the outer shell first takes out its own escapes, so
/// `su -c "r\\<newline>m -rf x"` hands su `r\<newline>m -rf x`. A script
/// that runs `su -c` again is read in the same loop, so each nested script
/// takes no more stack: it goes to the buffer that does not hold the text it
/// came from, and its joined text to the other one. Never inlined, so the
/// buffers stay out of the frames of the callers when there is no `su -c`.
/// The script is read as dash and zsh read two or more digits before a `<`
/// or `>`, and as bash reads them (`RedirectDigits`), so
/// `su -c '10>/dev/null rm -rf x'` gets its note: bash runs `rm`.
fn warning_in_su_script(outer: SuScript) ?DestructiveEffect {
    return warningInSuScriptAs(outer, .word) orelse warningInSuScriptAs(outer, .descriptor);
}

noinline fn warningInSuScriptAs(outer: SuScript, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    var buffers: [2][max_joined_command_bytes]u8 = undefined;
    var script = outer;
    // The buffer that does not hold the script's text, so the script can go there.
    var free: usize = 0;
    while (true) {
        const text = if (suScriptText(script, &buffers[free])) |copy| blk: {
            const joined = joinLineContinuations(copy, &buffers[1 - free]);
            if (joined.ptr == copy.ptr) free = 1 - free;
            break :blk joined;
        } else script.text;
        // Only the script's first command is read, as
        // `su -c 'sudo -u<newline>root rm -rf x'` runs `sudo -u` and then
        // `root`, and a here-document's body on the lines after it is no
        // command, so a first command that opens one gets no note. A word
        // that never closes is a syntax error, and the shell runs nothing.
        // A line with no program, as `>/dev/null` or `CI=1 # quiet`, runs
        // none, so the first command is on a line after it.
        var lines = text;
        const first = while (true) {
            const command = firstCommand(lines) orelse return null;
            if (command_classification.opensHereDocument(command)) return null;
            if (hasProgram(command, digits)) break command;
            lines = lines[lineAfter(lines, command) orelse return null ..];
        };
        switch (readCommandPosition(first, digits)) {
            .effect => |effect| return effect,
            .su_script => |next| script = next,
        }
    }
}

/// The first command of `script`: past the blanks, newlines, line
/// continuations, and comments before it, as the shell skips them, up to the
/// newline, comment, or control operator that ends it outside quotes,
/// substitutions, and line continuations. Its words are read as
/// `commandWordEnd` reads them, so `&>out` is a redirection, a `<( )` or
/// `>( )` is part of its word, as the `#` of `<(pwd)#2` starts no comment,
/// and a `\` at the end is a byte of the last word. Null when a word never
/// closes, as an unclosed quote or a `>` before a newline does.
fn firstCommand(script: []const u8) ?[]const u8 {
    const start = firstCommandStart(script);
    var at = start;
    while (at < script.len) {
        const joined = command_lex.skipLineContinuations(script, at);
        if (joined != at) {
            at = joined;
            continue;
        }
        switch (script[at]) {
            ' ', '\t' => {
                at += 1;
                continue;
            },
            '\n', '#' => return script[start..at],
            else => {},
        }
        const end = command_classification.commandWordEnd(script, at) orelse return null;
        // A control operator, such as the `;` of `rm -rf; foo`, is a word
        // of no bytes, and it ends the command.
        if (end == at) return script[start..at];
        at = end;
    }
    return script[start..];
}

/// Whether `command` names a program after its assignments and
/// redirections, as `readCommandPosition` reads them.
fn hasProgram(command: []const u8, digits: command_classification.RedirectDigits) bool {
    var at: usize = 0;
    while (command_classification.nextCommandArgument(command, at, digits)) |word| {
        if (!command_classification.startsAssignment(word.text)) return true;
        at = word.end;
    }
    return false;
}

/// Where the line after `command`, a command that `firstCommand` read from
/// `script`, starts: past the newline that ends it, or past a comment and its
/// newline. Null when a control operator or the end of `script` ends it.
fn lineAfter(script: []const u8, command: []const u8) ?usize {
    const end = @intFromPtr(command.ptr) - @intFromPtr(script.ptr) + command.len;
    if (end >= script.len) return null;
    const newline = switch (script[end]) {
        '\n' => end,
        '#' => std.mem.findScalarPos(u8, script, end, '\n') orelse return null,
        else => return null,
    };
    return newline + 1;
}

/// Where the first command of `script` starts, past the blanks, newlines,
/// line continuations, and comments before it.
fn firstCommandStart(script: []const u8) usize {
    var at: usize = 0;
    while (at < script.len) {
        const joined = command_lex.skipLineContinuations(script, at);
        if (joined != at) {
            at = joined;
            continue;
        }
        switch (script[at]) {
            ' ', '\t', '\n' => at += 1,
            '#' => at = std.mem.findScalarPos(u8, script, at, '\n') orelse script.len,
            else => return at,
        }
    }
    return at;
}

/// The script as su gets it, copied to `buffer`. In double quotes the outer
/// shell first takes out its own escapes: a `\` before `$`, a backquote,
/// `"`, or `\` quotes that byte and goes, a `\` before a newline joins the
/// lines and goes with the newline, and any other `\` stays. Null when the
/// script does not fit `buffer`, so it is read as written.
fn suScriptText(script: SuScript, buffer: []u8) ?[]const u8 {
    const text = script.text;
    if (text.len > buffer.len) return null;
    if (!script.double_quoted) {
        @memcpy(buffer[0..text.len], text);
        return buffer[0..text.len];
    }
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            const next = text[i + 1];
            if (next == '\n') {
                i += 1;
                continue;
            }
            if (std.mem.findScalar(u8, "$`\"\\", next) != null) {
                buffer[len] = next;
                len += 1;
                i += 1;
                continue;
            }
        }
        buffer[len] = text[i];
        len += 1;
    }
    return buffer[0..len];
}

/// The script of `su -c`, and whether double quotes hold it.
const SuScript = struct { text: []const u8, double_quoted: bool = false };

/// The command that `sudo` or `doas` runs, after their own options, the
/// assignments, and the redirections, read with `nextCommandArgument`, so an
/// option's value such as `<(echo hi)` is one word, and `&>/dev/null` is none.
fn sudo_like_command_tail(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?[]const u8 {
    var cursor = start;
    while (command_classification.nextCommandArgument(command, cursor, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--")) {
            const next = command_classification.nextCommandArgument(command, token.end, digits) orelse return null;
            return command[next.start..];
        }
        if (command_classification.startsAssignment(token.text)) {
            cursor = token.end;
            continue;
        }
        if (std.mem.startsWith(u8, text, "-")) {
            if (privilege_option_takes_value(text)) {
                const value = command_classification.nextCommandArgument(command, token.end, digits) orelse return null;
                cursor = value.end;
            } else {
                cursor = token.end;
            }
            continue;
        }
        return command[token.start..];
    }
    return null;
}

fn privilege_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-u") or
        std.mem.eql(u8, option, "-g") or
        std.mem.eql(u8, option, "-h") or
        std.mem.eql(u8, option, "-p") or
        std.mem.eql(u8, option, "-C") or
        std.mem.eql(u8, option, "-T") or
        std.mem.eql(u8, option, "-U") or
        std.mem.eql(u8, option, "--user") or
        std.mem.eql(u8, option, "--group") or
        std.mem.eql(u8, option, "--host") or
        std.mem.eql(u8, option, "--prompt") or
        std.mem.eql(u8, option, "--close-from") or
        std.mem.eql(u8, option, "--command-timeout") or
        std.mem.eql(u8, option, "--other-user");
}

/// The script after `su`'s `-c`. `su`'s words are read with
/// `nextCommandArgument`, so a `-c` in a quoted value, as in `-s "a -c b"`,
/// is no option, and the redirections around `-c`, as in `-c >/dev/null` or
/// `-c>/dev/null`, are none of its words.
fn su_command_tail(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?SuScript {
    var cursor = start;
    while (command_classification.nextCommandArgument(command, cursor, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        if (std.mem.eql(u8, command_classification.joinedWord(token.text, &buffer), "-c")) {
            return parse_su_command_argument(command, token.end, digits);
        }
        cursor = token.end;
    }
    return null;
}

/// The script that `-c` takes: the next argument, without the quotes that
/// start it.
fn parse_su_command_argument(command: []const u8, start: usize, digits: command_classification.RedirectDigits) ?SuScript {
    const word = (command_classification.nextCommandArgument(command, start, digits) orelse return null).text;

    const quote = word[0];
    if (quote == '\'' or quote == '"') {
        const payload_start = 1;
        var escaped = false;
        var i: usize = payload_start;
        while (i < word.len) : (i += 1) {
            const ch = word[i];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (quote == '"' and ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == quote) return .{ .text = word[payload_start..i], .double_quoted = quote == '"' };
        }
        return null;
    }
    return .{ .text = word };
}

fn git_destructive_effect(command_name: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    if (!std.mem.eql(u8, std.Io.Dir.path.basename(command_name), "git")) return null;

    const sub = git_subcommand(rest, digits) orelse return null;
    var sub_buffer: [max_joined_word_bytes]u8 = undefined;
    const sub_name = command_classification.joinedWord(sub.text, &sub_buffer);
    const args = git_effect_args(sub_name, rest[sub.end..], digits);

    if (!args.supported or args.help_or_version) return null;
    if (std.mem.eql(u8, sub_name, "reset") and args.hard_reset) {
        return .discard_version_control_state;
    }
    if (std.mem.eql(u8, sub_name, "clean") and !args.dry_run) {
        return .remove_files;
    }
    if (std.mem.eql(u8, sub_name, "rm") and
        !args.dry_run and
        args.has_operand)
    {
        return .remove_files;
    }
    return null;
}

const GitEffectArgs = struct {
    supported: bool = true,
    dry_run: bool = false,
    help_or_version: bool = false,
    hard_reset: bool = false,
    has_operand: bool = false,
};

fn git_effect_args(subcommand: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) GitEffectArgs {
    var args: GitEffectArgs = .{};
    var options = true;
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        offset = token.end;
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (options and std.mem.eql(u8, text, "--")) {
            options = false;
            continue;
        }
        if (!options) {
            args.has_operand = true;
            continue;
        }
        if (std.mem.eql(u8, subcommand, "clean")) {
            if (clean_exclude_short_index(text)) |exclude_index| {
                if (std.mem.findScalar(u8, text[1..exclude_index], 'n') != null) {
                    args.dry_run = true;
                }
                if (std.mem.findScalar(u8, text[1..exclude_index], 'h') != null) {
                    args.help_or_version = true;
                }
                if (exclude_index + 1 == text.len) {
                    const pattern = command_classification.nextCommandArgument(rest, offset, digits) orelse {
                        args.supported = false;
                        break;
                    };
                    offset = pattern.end;
                }
                continue;
            }
            if (std.mem.eql(u8, text, "--exclude")) {
                const pattern = command_classification.nextCommandArgument(rest, offset, digits) orelse {
                    args.supported = false;
                    break;
                };
                offset = pattern.end;
                continue;
            }
            if (std.mem.startsWith(u8, text, "--exclude=")) {
                if (text.len == "--exclude=".len) args.supported = false;
                continue;
            }
        }
        if (std.mem.eql(u8, text, "--help") or
            std.mem.eql(u8, text, "--version") or
            std.mem.eql(u8, text, "-h") or
            short_option_contains(text, 'h')) args.help_or_version = true;
        if (std.mem.eql(u8, text, "--hard")) args.hard_reset = true;
        if (std.mem.eql(u8, text, "--dry-run") or
            std.mem.eql(u8, text, "-n") or
            short_option_contains(text, 'n')) args.dry_run = true;
        if (std.mem.eql(u8, text, "--pathspec-from-file") and
            !std.mem.eql(u8, subcommand, "clean"))
        {
            const path = command_classification.nextCommandArgument(rest, offset, digits) orelse break;
            args.has_operand = true;
            offset = path.end;
            continue;
        }
        if (!std.mem.eql(u8, subcommand, "clean") and
            std.mem.startsWith(u8, text, "--pathspec-from-file=") and
            text.len > "--pathspec-from-file=".len)
        {
            args.has_operand = true;
            continue;
        }
        if (!std.mem.startsWith(u8, text, "-")) args.has_operand = true;
    }
    return args;
}

fn clean_exclude_short_index(option: []const u8) ?usize {
    if (option.len < 2 or option[0] != '-' or option[1] == '-') return null;
    const relative = std.mem.findScalar(u8, option[1..], 'e') orelse return null;
    return relative + 1;
}

fn short_option_contains(option: []const u8, needle: u8) bool {
    return option.len > 2 and
        option[0] == '-' and
        option[1] != '-' and
        std.mem.findScalar(u8, option[1..], needle) != null;
}

fn git_subcommand(rest: []const u8, digits: command_classification.RedirectDigits) ?command_classification.Token {
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--")) {
            return command_classification.nextCommandArgument(rest, token.end, digits);
        }
        if (!std.mem.startsWith(u8, text, "-")) return token;
        if (git_global_option_takes_value(text)) {
            const value = command_classification.nextCommandArgument(rest, token.end, digits) orelse return null;
            offset = value.end;
            continue;
        }
        if (git_global_option_has_inline_value(text) or
            git_global_flag(text))
        {
            offset = token.end;
            continue;
        }
        return null;
    }
    return null;
}

fn git_global_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-C") or
        std.mem.eql(u8, option, "-c") or
        std.mem.eql(u8, option, "--git-dir") or
        std.mem.eql(u8, option, "--work-tree") or
        std.mem.eql(u8, option, "--namespace") or
        std.mem.eql(u8, option, "--config-env");
}

fn git_global_option_has_inline_value(option: []const u8) bool {
    if (std.mem.startsWith(u8, option, "-C") and option.len > 2) return true;
    if (std.mem.startsWith(u8, option, "-c") and option.len > 2) return true;
    for ([_][]const u8{
        "--git-dir=",
        "--work-tree=",
        "--namespace=",
        "--config-env=",
    }) |prefix| {
        if (std.mem.startsWith(u8, option, prefix) and option.len > prefix.len) {
            return true;
        }
    }
    return false;
}

fn git_global_flag(option: []const u8) bool {
    return std.mem.eql(u8, option, "--bare") or
        std.mem.eql(u8, option, "--no-replace-objects") or
        std.mem.eql(u8, option, "--literal-pathspecs") or
        std.mem.eql(u8, option, "--glob-pathspecs") or
        std.mem.eql(u8, option, "--noglob-pathspecs") or
        std.mem.eql(u8, option, "--icase-pathspecs") or
        std.mem.eql(u8, option, "--no-optional-locks") or
        std.mem.eql(u8, option, "--no-pager") or
        std.mem.eql(u8, option, "--paginate") or
        std.mem.eql(u8, option, "-p") or
        std.mem.eql(u8, option, "-P");
}

fn file_removal_effect(command_name: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) ?DestructiveEffect {
    const executable = std.Io.Dir.path.basename(command_name);
    if (!(std.mem.eql(u8, executable, "rm") or
        std.mem.eql(u8, executable, "rmdir") or
        std.mem.eql(u8, executable, "unlink") or
        std.mem.eql(u8, executable, "shred"))) return null;
    return if (removal_has_operand(executable, rest, digits)) .remove_files else null;
}

fn removal_has_operand(executable: []const u8, rest: []const u8, digits: command_classification.RedirectDigits) bool {
    var offset: usize = 0;
    while (command_classification.nextCommandArgument(rest, offset, digits)) |token| {
        offset = token.end;
        var buffer: [max_joined_word_bytes]u8 = undefined;
        const text = command_classification.joinedWord(token.text, &buffer);
        if (std.mem.eql(u8, text, "--help") or
            std.mem.eql(u8, text, "--version")) return false;
        if (std.mem.eql(u8, text, "--")) {
            return command_classification.nextCommandArgument(rest, offset, digits) != null;
        }
        if (std.mem.eql(u8, executable, "shred") and
            shred_option_takes_value(text))
        {
            const value = command_classification.nextCommandArgument(rest, offset, digits) orelse return false;
            offset = value.end;
            continue;
        }
        if (std.mem.eql(u8, text, "-") or
            !std.mem.startsWith(u8, text, "-")) return true;
    }
    return false;
}

fn shred_option_takes_value(option: []const u8) bool {
    return std.mem.eql(u8, option, "-n") or
        std.mem.eql(u8, option, "-s") or
        std.mem.eql(u8, option, "--iterations") or
        std.mem.eql(u8, option, "--size") or
        std.mem.eql(u8, option, "--random-source");
}

fn is_pattern_matcher(command: []const u8) bool {
    return std.mem.eql(u8, command, "grep") or
        std.mem.eql(u8, command, "egrep") or
        std.mem.eql(u8, command, "fgrep") or
        std.mem.eql(u8, command, "rg") or
        std.mem.eql(u8, command, "ag");
}

fn looks_like_find_access_issue(stderr_text: []const u8) bool {
    return contains_ascii_ignore_case(stderr_text, "permission denied") or
        contains_ascii_ignore_case(stderr_text, "operation not permitted");
}

fn contains_ascii_ignore_case(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (ascii_eql_ignore_case(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn ascii_eql_ignore_case(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (std.ascii.toLower(left) != std.ascii.toLower(right)) return false;
    }
    return true;
}

fn has_shell_boundary(command: []const u8) bool {
    return std.mem.findScalar(u8, command, ';') != null or
        std.mem.findScalar(u8, command, '&') != null or
        std.mem.findScalar(u8, command, '|') != null or
        std.mem.findScalar(u8, command, '<') != null or
        std.mem.findScalar(u8, command, '>') != null or
        std.mem.findScalar(u8, command, '$') != null or
        std.mem.findScalar(u8, command, '`') != null or
        std.mem.findScalar(u8, command, '\n') != null;
}

test "command risk note detects git hard reset" {
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("git reset --hard").?);
}

test "command safer alternative explains risky commands" {
    try std.testing.expectEqualStrings("safer: inspect git status first and revert only the intended files", command_safer_alternative_for("git reset --hard").?);
    try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for("rm -rf /tmp/x").?);
}

test "command safer alternative maps shell inspection to dedicated tools" {
    try std.testing.expectEqualStrings("safer: use read_file for file inspection", command_safer_alternative_for("cat src/main.zig").?);
    try std.testing.expectEqualStrings("safer: use glob_files for discovery", command_safer_alternative_for("ls src").?);
    try std.testing.expectEqualStrings("safer: use grep_files for exact local search", command_safer_alternative_for("rg needle src").?);
    try std.testing.expectEqualStrings("safer: use glob_files for discovery", command_safer_alternative_for("find src -name '*.zig'").?);
}

test "command safer alternative stays conservative for compound commands" {
    try std.testing.expect(command_safer_alternative_for("cat src/main.zig | wc -l") == null);
    try std.testing.expect(command_safer_alternative_for("git status") == null);
}

test "command risk note stays narrow for ordinary git operations" {
    try std.testing.expect(command_risk_note_for("git status") == null);
    try std.testing.expect(command_risk_note_for("git log --oneline") == null);
    try std.testing.expect(command_risk_note_for("git commit --no-verify -m ok") == null);
}

test "command risk note detects forceful removal" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("rm -rf /tmp/x").?);
}

test "command risk note detects direct destructive effects only" {
    for ([_][]const u8{
        "rm scratch.txt",
        "rmdir generated",
        "unlink stale-link",
        "shred secret.txt",
        "git clean -fd",
        "git rm tracked.txt",
        "/bin/rm scratch.txt",
        "/usr/bin/git clean -fd",
        "git -C nested clean -fd",
        "git --git-dir=.git rm tracked.txt",
    }) |command| {
        try std.testing.expectEqual(
            DestructiveEffect.remove_files,
            destructive_effect_for(command).?,
        );
        try std.testing.expectEqualStrings(
            "note: command may remove files forcefully",
            command_risk_note_for(command).?,
        );
    }

    try std.testing.expect(command_risk_note_for("git clean --dry-run") == null);
    try std.testing.expect(command_risk_note_for("git clean -nd") == null);
    try std.testing.expect(command_risk_note_for("git clean -nfeignored") == null);
    try std.testing.expect(command_risk_note_for("git -C nested clean --dry-run") == null);
    try std.testing.expect(command_risk_note_for("git rm --dry-run tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm -n -- tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm --help") == null);
    try std.testing.expect(command_risk_note_for("git clean --help") == null);
    try std.testing.expect(command_risk_note_for("git clean -h") == null);
    try std.testing.expect(command_risk_note_for("git clean -hf") == null);
    try std.testing.expect(command_risk_note_for("git clean -fh") == null);
    try std.testing.expect(command_risk_note_for("git rm -h tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git rm -hf tracked.txt") == null);
    try std.testing.expect(command_risk_note_for("git reset -h --hard") == null);
    try std.testing.expect(command_risk_note_for("git reset -hq --hard") == null);
    try std.testing.expect(command_risk_note_for("git -C clean status") == null);
    try std.testing.expect(command_risk_note_for("git --unknown clean -fd") == null);
    try std.testing.expect(command_risk_note_for("rtk rm -rf generated") == null);
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git rm -- -n").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git clean -f -- -n").?,
    );
    for ([_][]const u8{
        "git clean -f -e --dry-run",
        "git clean -f --exclude --dry-run",
        "git clean -f -e-n",
        "git clean -fe-n",
        "git clean -f --exclude=--dry-run",
        "git clean -f -ehelp",
        "git clean -f -fehelp",
    }) |command| {
        try std.testing.expectEqual(
            DestructiveEffect.remove_files,
            destructive_effect_for(command).?,
        );
    }
    try std.testing.expectEqual(
        DestructiveEffect.discard_version_control_state,
        destructive_effect_for("git reset --hard HEAD~1").?,
    );
}

test "command destructive effect leaves unsupported and targetless removal unresolved" {
    for ([_][]const u8{
        "rm",
        "rm -f",
        "rm --help",
        "rm --version",
        "rm # no target",
        "rm -- # no target",
        "rmdir --verbose",
        "unlink --help",
        "shred -n 3",
        "git rm # no target",
        "git rm -- # no target",
        "git reset # --hard",
        "rm -f; printf ok",
        "git rm --dry-run; printf ok",
        "rm -f < input.txt",
        "rm victim > output.txt",
        "printf ok # harmless; rm victim",
        "cat <<EOF\nrm victim\nEOF",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }

    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("rm -- -n").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("git clean -f # --dry-run").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf ok # ignored; rm first\nrm second").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\ #bar; rm victim").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\;#bar; rm victim").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("printf foo\\" ++ "\n#bar; rm victim").?,
    );
    try std.testing.expect(
        destructive_effect_for("printf \\" ++ "\n# comment; rm ignored") == null,
    );
    try std.testing.expectEqual(
        DestructiveEffect.discard_version_control_state,
        destructive_effect_for("git reset --hard; printf ok").?,
    );
    try std.testing.expectEqual(
        DestructiveEffect.remove_files,
        destructive_effect_for("rm victim; printf ok").?,
    );
}

test "command risk note detects privilege-wrapped removal" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("sudo rm -rf /tmp").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("doas rm -rf /tmp").?);
}

test "command risk note detects privilege-wrapped git reset" {
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("sudo git reset --hard").?);
}

test "command risk note sees past quoted and escaped assignment values" {
    // Each value hides a space from a split on whitespace, so `ls` looked
    // like the command and the removal like its arguments.
    for ([_][]const u8{
        "CI='x ls' rm -rf /tmp/x",
        "CI=\"x ls\" rm -rf /tmp/x",
        "CI=x\\ ls rm -rf /tmp/x",
        "env CI=x\\ ls rm -rf /tmp/x",
        "sudo CI='x ls' rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI='x ls' git reset --hard").?);
    // An assignment whose quote never closes names no command.
    try std.testing.expect(command_risk_note_for("CI='x ls rm -rf /tmp/x") == null);
}

test "command risk note sees past substitutions in safe assignment values" {
    // Each value holds a space, so a split on whitespace ended the
    // assignment inside the substitution and found no command after it.
    for ([_][]const u8{
        "CI=$(echo a b) rm -rf /tmp/x",
        "CI=\"$(echo a b)\" rm -rf /tmp/x",
        "CI=${X:-a b} rm -rf /tmp/x",
        "CI=`echo a b` rm -rf /tmp/x",
        "env CI=$(echo a b) rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    // Other assignments stay in the analyzed command, and a substitution can
    // expand to any command, so the note doesn't guess.
    try std.testing.expect(command_risk_note_for("X=$(date +%s) rm -rf /tmp/x") == null);
    // A `)` in a comment inside the substitution does not end it.
    try std.testing.expectEqualStrings(
        "note: command may remove files forcefully",
        command_risk_note_for("CI=$(echo a\n# 1) step\necho b) rm -rf /tmp/x").?,
    );
}

test "command risk note reads a carriage return as part of a word" {
    // The shell reads `a\r#` as one word, so the `#` starts no comment and
    // the removal after it runs.
    for ([_][]const u8{
        "CI=$(echo a\r# ) rm -rf /tmp/x",
        "printf a\r#x; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    // After a newline, a `#` still starts a comment that hides the removal.
    try std.testing.expect(command_risk_note_for("printf a\r\n# x; rm -rf /tmp/x") == null);
}

test "command risk note keeps a carriage return inside a top-level word" {
    // Each `\r` is part of a word to the shell, so no `#` after it starts a
    // comment, no assignment ends at it, and `\r--help` is a path, not an option.
    for ([_][]const u8{
        "\r#x; rm -rf /tmp/x",
        "rm -rf \r# /tmp/x",
        "rm -rf \r--help /tmp/x",
        "git clean -fd \r--dry-run .",
        "CI=a\r#b rm -rf /tmp/x",
        "CI=$(echo a)\r#b rm -rf /tmp/x",
        "sudo CI=a\r#b rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    // `CI=x\rrm` is one assignment, so the shell runs `-rf`, not `rm`.
    try std.testing.expect(command_risk_note_for("CI=x\rrm -rf /tmp/x") == null);
}

test "command risk note sees a removal after an unspaced operator" {
    // The shell runs the removal after each operator, with or without a space
    // or a `\r` before it.
    for ([_][]const u8{
        "CI=a;rm -rf /tmp/x",
        "CI=a&rm -rf /tmp/x",
        "CI=a\r;rm -rf /tmp/x",
        "CI=a\r&&rm -rf /tmp/x",
        "CI=a\r|rm -rf /tmp/x",
        "env CI=a\r;rm -rf /tmp/x",
        "nice -n 5\r;rm -rf /tmp/x",
        "stdbuf -oL\r;rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a>out rm -rf /tmp/x").?);
}

test "command risk note sees a removal after a redirection in a skipped word" {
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
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI=a>&2 git reset --hard").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("CI=a>&2 diff a b", 1, "").?);
}

test "command notes skip a command after a syntax error next to a redirection" {
    // sh, dash, bash, and zsh reject `)>`, `>)`, `>;`, and `<;`, so no
    // command runs, and zsh exits 1 for it.
    for ([_][]const u8{ "CI=a)>out rm -rf /tmp/x", "CI=a>; rm -rf /tmp/x", "CI=a<; rm -rf /tmp/x" }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
    }
    try std.testing.expect(semantic_exit_annotation("CI=a)>out diff a b", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("CI=a>) grep foo", 1, "") == null);
}

test "command notes skip a command after a two-byte redirection with no target" {
    // sh, dash, bash, and zsh run no command for any of these.
    for ([_][]const u8{
        "CI=a>&; rm -rf /tmp/x",
        "CI=a<&; rm -rf /tmp/x",
        "CI=a>|; rm -rf /tmp/x",
        "CI=a>&& rm -rf /tmp/x",
        "CI=a>&&>out rm -rf /tmp/x",
        "env CI=a>&; rm -rf /tmp/x",
        "nice -5>&; rm -rf /tmp/x",
        "stdbuf -oL>&; rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
    }
    for ([_][]const u8{ "CI=a>&; grep foo", "CI=a<&; grep foo", "CI=a>|; grep foo", "CI=a>; grep foo", "CI=a>&&>out diff a b" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    // With its target, the redirection leaves the next command its note.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a>&2; rm -rf /tmp/x").?);
}

test "command notes skip a command after a redirection the shell rejects, and keep a pipe split by a newline" {
    // sh, dash, bash, and zsh run no command for any of these.
    for ([_][]const u8{
        "CI=a>&\nrm -rf /tmp/x",
        "CI=a>\nrm -rf /tmp/x",
        "CI=a>&>out rm -rf /tmp/x",
        "CI=a>>>out rm -rf /tmp/x",
        "CI=a><out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{ "grep foo >", "diff a b ># comment\ngrep foo", "diff a b >); grep foo", "CI=a>\n grep foo" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    // A pipe at the end of a line still hands its exit to the next command.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("diff a b |\ngrep foo", 1, "").?);
}

test "command notes skip a command after a redirection that a comment, the end, or <<- leaves without a target" {
    // sh, dash, bash, and zsh run no command for any of these.
    for ([_][]const u8{
        "CI=a>#note\nrm -rf /tmp/x",
        "CI=a>&#note\nrm -rf /tmp/x",
        "CI=a>#note rm -rf /tmp/x",
        "CI=a<<-; rm -rf /tmp/x",
        "CI=a<<-\nrm -rf /tmp/x",
        "CI=a<<->out rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{
        "CI=a>#note\ngrep foo",
        "diff a b <<-; grep foo",
        "grep foo <<-",
        "diff a b <<-# note\ngrep foo",
        "diff a b <<-); grep foo",
    }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    // An escaped or quoted `#` is the redirection's target, so `rm` runs.
    for ([_][]const u8{ "CI=a>\\#note rm -rf /tmp/x", "CI=a>\"#note\" rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "command notes read nice's and stdbuf's arguments past their redirections" {
    // sh, bash, and zsh pass `rm` or `grep` as the value of `-n` or as the
    // mode of `-o`, so nice and stdbuf fail and run nothing.
    for ([_][]const u8{
        "nice -n > out rm -rf /tmp/x",
        "nice -n < /dev/null rm -rf /tmp/x",
        "nice -n 2> out rm -rf /tmp/x",
        "nice -n 5> out rm -rf /tmp/x",
        "nice -n 2>& 1 rm -rf /tmp/x",
        "nice -n &> out rm -rf /tmp/x",
        "stdbuf -o> out rm -rf /tmp/x",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    for ([_][]const u8{ "nice -n > out grep foo", "nice -n 2> out grep foo", "nice -n 5> out grep foo", "nice -n 2>& 1 grep foo", "nice -n &> out grep foo", "stdbuf -o> out grep foo" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    // After the wrapper's own arguments, the program runs.
    for ([_][]const u8{ "nice -n > out 5 rm -rf /tmp/x", "nice -5> out rm -rf /tmp/x", "stdbuf -o L rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n > out 5 grep foo", 1, "").?);
}

test "command notes read two or more digits before a redirection as an argument, as dash does" {
    // dash, /bin/sh on Linux, and zsh pass `10` to nice, stdbuf, or timeout
    // and run the program after it. bash reads a file descriptor and fails.
    for ([_][]const u8{
        "nice -n 10>/dev/null rm -rf /tmp/x",
        "stdbuf -o 10>/dev/null rm -rf /tmp/x",
        "timeout 10>/dev/null rm -rf /tmp/x",
    }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("command: {s}\n", .{command});
            return error.TestExpectedNote;
        };
        try std.testing.expectEqualStrings("note: command may remove files forcefully", note);
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n 10>/dev/null grep foo", 1, "").?);
}

test "command notes read two or more digits before a redirection as bash does too" {
    // bash reads `10>/dev/null` as a redirection only, so each of these runs
    // the program after nice's, stdbuf's, timeout's, or env's own words.
    const commands = [_][]const u8{
        "nice -n 5 10>/dev/null ",
        "nice 10>/dev/null ",
        "nice 10>/dev/null -n 5 ",
        "nice -n 10>/dev/null 5 ",
        "stdbuf -oL 10>/dev/null ",
        "stdbuf -o 10>/dev/null L ",
        "timeout 10>/dev/null 5 ",
        "env 10>/dev/null CI=1 ",
    };
    inline for (commands) |prefix| {
        const removal = prefix ++ "rm -rf /tmp/x";
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(removal) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{removal});
            return err;
        };
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(removal).?);
        const grep = prefix ++ "grep foo";
        std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(grep, 1, "") orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{grep});
            return err;
        };
    }
    // dash reads `1\<newline>0` as `10` and passes it to timeout, also where a
    // `$` keeps the policy from joining the line continuation first.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) timeout 1\\\n0>/dev/null rm -rf /tmp/x").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 1\\\n0>/dev/null grep $HOME", 1, "").?);
    // One digit is a file descriptor in every shell, so `rm` is the value of
    // `-n`, and nothing is removed.
    try std.testing.expect(command_risk_note_for("nice -n 2>/dev/null rm -rf /tmp/x") == null);
}

test "command notes read the program after env's assignment or timeout's duration and their redirections" {
    // sh, dash, bash, and zsh run the program after a redirection that
    // follows env's assignment or timeout's duration, and they remove the
    // line continuation in env's `C\<newline>I=1` first. bash reads
    // `10>/dev/null` as a redirection only.
    const commands = [_][]const u8{
        "env CI=1 >/dev/null ",
        "env CI=1 2>&1 ",
        "timeout 5 >/dev/null ",
        "timeout 5 2>/dev/null ",
        "env C\\\nI=1 ",
        "env CI=1 10>/dev/null ",
        "timeout 5 10>/dev/null ",
    };
    inline for (commands) |prefix| {
        const removal = prefix ++ "rm -rf /tmp/x";
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(removal) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{removal});
            return err;
        };
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(removal).?);
        const grep = prefix ++ "grep foo";
        std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(grep, 1, "") orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{grep});
            return err;
        };
    }
    // A `$` keeps the policy from joining the line continuation first, and
    // the shell still reads `CI=1`.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) env C\\\nI=1 rm -rf /tmp/x").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("env C\\\nI=1 grep $HOME", 1, "").?);
}

test "nice's and stdbuf's arguments end at a newline, a comment, or an operator, so the next command is read" {
    const removal = "note: command may remove files forcefully";
    // sh, dash, bash, and zsh run `rm` or `grep` after nice or stdbuf fails.
    for ([_][]const u8{
        "nice -n > out\nrm -rf /tmp/x",
        "stdbuf -o\nrm -rf /tmp/x",
        "stdbuf -o> out\nrm -rf /tmp/x",
        "stdbuf -i\nrm -rf /tmp/x",
        "stdbuf -e\nrm -rf /tmp/x",
        "stdbuf --output\nrm -rf /tmp/x",
        "stdbuf -o # -o\nrm -rf /tmp/x",
        "nice -n # c\nrm -rf /tmp/x",
        // With no value before an operator, nice fails there.
        "nice -n > out; rm -rf /tmp/x",
        "nice -n 2> out; rm -rf /tmp/x",
        "nice -n 2>&1; rm -rf /tmp/x",
        "nice -n &> out; rm -rf /tmp/x",
        "nice -n < /dev/null; rm -rf /tmp/x",
        "nice -n > out || rm -rf /tmp/x",
        // stdbuf's redirections end at the operator, too.
        "stdbuf -oL > out; rm -rf /tmp/x",
        "stdbuf > out; rm -rf /tmp/x",
        "stdbuf -o L > out; rm -rf /tmp/x",
        "stdbuf -oL > out || rm -rf /tmp/x",
    }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("no note for: {s}\n", .{command});
            return error.TestExpectedRiskNote;
        };
        try std.testing.expectEqualStrings(removal, note);
    }
    for ([_][]const u8{ "nice -n > out\ngrep foo", "stdbuf -o\ngrep foo", "stdbuf -o > out\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(command, 1, "").?);
    }
}

test "command notes read no command in the here-document of a nice or stdbuf redirection" {
    // The body is data: sh, bash, and zsh run only `stdbuf` or `nice` and `cat`.
    for ([_][]const u8{
        "stdbuf -oL << EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf << EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o L << EOF\ngit reset --hard\nEOF",
        "stdbuf -oL <<- EOF\n\trm -rf /tmp/x\nEOF",
        "stdbuf -oL << EOF cat\nrm -rf /tmp/x\nEOF",
        "stdbuf -oL<<EOF cat\nrm -rf /tmp/x\nEOF",
        "nice -n << EOF 5 cat\nrm -rf /tmp/x\nEOF",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // A here-string opens no document, so the program after it runs.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("stdbuf -oL <<< x rm -rf /tmp/x").?);
}

test "command notes read nice's and stdbuf's arguments past line continuations the join leaves" {
    // A `$` keeps the join from running, so the pairs stay: sh, bash, and zsh
    // still read `2\<newline>>` as `2>` and `-o\<newline>>` as `-o>`.
    for ([_][]const u8{ "CI=$(echo 1) nice -n 2\\\n> out rm -rf /tmp/x", "CI=$(echo 1) stdbuf -o\\\n> out rm -rf /tmp/x" }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    for ([_][]const u8{ "nice -n 2\\\n> out grep $HOME", "stdbuf -o\\\n> out grep $HOME" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$(echo 1) nice -n\\\n > out 5 rm -rf /tmp/x").?);
}

test "command notes read the next line after nice or stdbuf fails at a newline" {
    // nice or stdbuf has no value at the newline and fails, and sh, bash, and
    // zsh then run the next line, whose own prefix is the analysis's to read.
    for ([_][]const u8{
        "nice -n > out\nMY_SECRET=1 rm -rf /tmp/x",
        "stdbuf -o > out\nMY_SECRET=1 rm -rf /tmp/x",
        "nice -n > out\nenv -u FOO; rm -rf /tmp/x",
        "stdbuf -o > out\ntimeout bad; rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes find a here-document after a quote that a substitution or $'...' holds" {
    // sh, bash, and zsh read each `<<EOF` as a here-document, so the body never
    // runs: the `"` in `$(echo '"')`, the `\'` in `$'\''`, and the `'` in
    // `${X:-"'"}` end no quotes.
    for ([_][]const u8{
        "stdbuf -o \"$(echo '\"')\"<<EOF\nrm -rf /tmp/x\nEOF",
        "nice -n \"$(echo '\"')\"<<EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o $'\\''<<EOF\nrm -rf /tmp/x\nEOF",
        "nice -n $'\\''<<EOF\nrm -rf /tmp/x\nEOF",
        "stdbuf -o \"${X:-\"'\"}\"<<EOF\nrm -rf /tmp/x\nEOF",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // The body's last line is the delimiter, not a grep that ran.
    try std.testing.expect(semantic_exit_annotation("stdbuf -o \"$(echo '\"')\"<<grep\nhello\ngrep", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("cat <<grep\nhello\ngrep", 1, "") == null);
}

test "command notes read past the redirections after nice's own arguments" {
    // sh, bash, and zsh run `rm` in each: the redirection goes with nice.
    for ([_][]const u8{
        "nice > out; rm -rf /tmp/x",
        "nice > out\nrm -rf /tmp/x",
        "nice > out rm -rf /tmp/x",
        "nice -5 > out; rm -rf /tmp/x",
        "nice -n 5 > out; rm -rf /tmp/x",
        "nice -n 5 > out rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice -n 5 > out grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("nice > out grep foo", 1, "").?);
}

test "the exit note skips a here-document's body but reads past a comment" {
    // A `<<` in a comment opens nothing, so the grep's exit note stays.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo # <<bar", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("# <<bar\ngrep foo", 1, "").?);
    // A quote in a comment hides no here-document after it, so the
    // delimiter line `grep` gets no note, and neither does an
    // assignment's here-document.
    for ([_][]const u8{
        "# don't\ncat <<grep\nhello\ngrep",
        "echo ok # it's fine\ncat <<grep\nhello\ngrep",
        "# \"\ncat <<grep\nhello\ngrep",
        "# $(\ncat <<grep\nhello\ngrep",
        "# don't\ncat <<grep\nhello\ngrep\n# won't",
        "CI=1<<grep\nhello\ngrep",
        "env CI=1<<grep\nhello\ngrep",
    }) |command| {
        std.testing.expect(semantic_exit_annotation(command, 1, "") == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes read no command in the here-document of an assignment" {
    // sh, bash, and zsh read the body as data and run no `rm`.
    for ([_][]const u8{ "CI=1<<EOF\nrm -rf /tmp/x\nEOF", "env CI=1<<EOF\nrm -rf /tmp/x\nEOF" }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "command notes read no command in the here-document of an assignment in an su -c script" {
    // su hands the script to a shell, and sh, bash, and zsh read the body as
    // data and run no `rm`, also after sudo or doas, which get no command.
    for ([_][]const u8{
        "su -c 'CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c \"CI=1<<EOF\nrm -rf /tmp/x\nEOF\"",
        "su -c 'CI=1 A=2<<-EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'doas CI=1<<EOF\nrm -rf /tmp/x\nEOF'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // Without a here-document the script runs `rm`: a here-string, `<<<`,
    // only gives it its input.
    for ([_][]const u8{
        "su -c 'CI=1 rm -rf /tmp/x'",
        "su -c 'sudo CI=1 rm -rf /tmp/x'",
        "su -c 'CI=1<<<word rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "an su -c script's first command ends with its first line, and a here-document after it is data" {
    // The shell that su starts ends the first command at its first newline,
    // and reads a here-document's body as data, so none of these runs `rm`
    // or `git reset --hard`: sudo, git, rm, or su gets no more words.
    for ([_][]const u8{
        "su -c 'sudo -n<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo -u root<<EOF\nrm -rf /tmp/x\nEOF'",
        "su -c 'sudo -u\nroot rm -rf /tmp/x'",
        "su -c 'git reset -q<<EOF\n--hard\nEOF'",
        "su -c 'git reset\n--hard'",
        "su -c 'rm -rf<<EOF\nfoo\nEOF'",
        "su -c 'rm -rf\nfoo'",
        "su -c \"su -c\n'rm -rf /tmp/x'\"",
        // A comment ends with its line, so the next line is a command of its own.
        "su -c 'sudo -u # root\nroot rm -rf /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // A newline in quotes, or one that a line continuation removes, is part
    // of the first line, so these run `rm`.
    for ([_][]const u8{
        "su -c 'rm -rf \"/tmp/a\nb\"'",
        "su -c 'sudo -u root rm -rf /tmp/x\necho done'",
        "su -c 'sudo -u \\\nroot rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c 'git reset --hard\necho done'").?);
}

test "an su -c script's first command starts past blank lines and comments, and ends at a comment, an operator, or a word that never closes" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    // sh, dash, bash, and zsh skip the blank lines, blanks, and comments
    // before the first command, so each of these runs `rm` or `git reset --hard`.
    for ([_][2][]const u8{
        .{ "su -c '\nrm -rf /tmp/x'", removal },
        .{ "su -c '   \nrm -rf /tmp/x'", removal },
        .{ "su -c '# note\nrm -rf /tmp/x'", removal },
        .{ "su -c '\n\ngit reset --hard'", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    // A comment, an operator, or a newline ends the first command, and a
    // word that never closes, as an unclosed quote or a `>` with no target
    // before a newline, is a syntax error, so none of these runs `rm` or
    // `git reset --hard`: sudo, doas, su, git, or rm gets no more words.
    for ([_][]const u8{
        "su -c 'sudo -u # rm -rf /tmp/x'",
        "su -c 'sudo -u # rm -rf /tmp/x\necho ok'",
        "su -c 'doas -u # rm -rf /tmp/x'",
        "su -c \"su # -c 'rm -rf /tmp/x'\"",
        "su -c 'rm -rf; foo'",
        "su -c 'rm -rf | cat'",
        "su -c \"su -x; -c 'rm -rf /tmp/x'\"",
        "su -c 'git reset <(echo 1)\n--hard'",
        "su -c 'su -x <(echo 1)\n-c \"rm -rf /tmp/x\"'",
        "su -c 'git reset >\n--hard'",
        "su -c 'git reset >#note\n--hard'",
        "su -c 'sudo -u >\nrm -rf /tmp/x'",
        "su -c 'sudo -u >;\nrm -rf /tmp/x'",
        "su -c \"git reset '\n--hard\"",
        "su -c \"sudo -u '\nrm -rf /tmp/x\"",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // Deeper substitutions than the reader follows never close for it either.
    var deep: [192]u8 = undefined;
    var len: usize = 0;
    for ("su -c 'git reset ") |byte| {
        deep[len] = byte;
        len += 1;
    }
    for (0..35) |_| {
        deep[len] = '$';
        deep[len + 1] = '(';
        len += 2;
    }
    for ("\n--hard'") |byte| {
        deep[len] = byte;
        len += 1;
    }
    try std.testing.expect(command_risk_note_for(deep[0..len]) == null);
}

test "an su -c script's first command keeps an &> redirection, a process substitution in a word or as a target, and a backslash at its end" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    // bash and zsh run `rm` or `git reset --hard` in each: `&>` and `&>>`
    // redirect, `<( )` and `>( )` are pieces of a word or a redirection's
    // target, and a `\` at the end of the script is a byte of its last word.
    for ([_][2][]const u8{
        .{ "su -c 'rm -rf &>/dev/null /tmp/x'", removal },
        .{ "su -c 'rm -rf &>>/dev/null /tmp/x'", removal },
        .{ "su -c 'git reset &>/dev/null --hard'", discard },
        .{ "su -c 'git reset &> /dev/null --hard'", discard },
        .{ "su -c 'git reset &>>/dev/null --hard'", discard },
        .{ "su -c 'git reset &\\\n>/dev/null --hard'", discard },
        .{ "su -c 'sudo --prompt=<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p x<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p <(pwd)a<(pwd) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p a<(pwd)#2 rm -rf /tmp/x'", removal },
        .{ "su -c 'rm -rf a<(echo 1)'", removal },
        .{ "su -c 'git reset --hard a<(echo 1)'", discard },
        .{ "su -c 'rm -rf > >(cat) /tmp/x'", removal },
        .{ "su -c 'git reset > >(cat) --hard'", discard },
        .{ "su -c 'git reset < <(echo 1) --hard'", discard },
        .{ "su -c 'git reset 2> >(cat) --hard'", discard },
        .{ "su -c 'rm -rf /tmp/x \\'", removal },
        .{ "su -c 'git reset --hard \\'", discard },
        // sh, dash, and bash also take a `\` at the end as a redirection's
        // target, a file named `\`, and run the command.
        .{ "su -c 'rm -rf /tmp/x > \\'", removal },
        .{ "su -c 'rm -rf /tmp/x >\\'", removal },
        .{ "su -c 'rm -rf /tmp/x &> \\'", removal },
        .{ "su -c 'git reset --hard > \\'", discard },
        .{ "su -c 'git reset --hard &>\\'", discard },
        // bash and zsh read a `<( )` after `&>` as its target.
        .{ "su -c 'git reset &><(echo 1) --hard'", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    // A lone `&` or `&&` still ends the first command, so `rm` gets no target.
    // sh, bash, and zsh reject a `(` right after `&>`, `&>>`, or `<>`, so
    // those scripts run nothing.
    for ([_][]const u8{
        "su -c 'rm -rf & foo'",
        "su -c 'rm -rf && foo'",
        "su -c 'git reset &>(cat) --hard'",
        "su -c 'git reset &>>(cat) --hard'",
        "su -c 'git reset <>(cat) --hard'",
        "su -c 'git reset &>(echo 1\n) --hard'",
        "su -c 'rm -rf <>(cat) /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "timeout's and env's arguments end at a newline" {
    // `timeout` on a line of its own runs no command, and sh, bash, and zsh
    // read the next line as a command of its own, so `5 rm` runs `5`.
    try std.testing.expect(command_risk_note_for("timeout\n5 rm -rf /tmp/x") == null);
    try std.testing.expect(semantic_exit_annotation("timeout\n5 grep foo", 1, "") == null);
    // The next line's own command still gets its notes.
    for ([_][]const u8{
        "timeout\nrm -rf /tmp/x",
        "timeout 5\nrm -rf /tmp/x",
        "env\nCI=1 rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("env\nCI=1 grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 5 grep foo", 1, "").?);
}

test "command notes read the prefixes of each line" {
    // sh, bash, and zsh run `rm` in each: the next line is a command of its
    // own, and its prefixes are read from its start.
    for ([_][]const u8{
        "nice -n > out\nnice -n > out2\nrm -rf /tmp/x",
        "nice -n > out\nnice rm -rf /tmp/x",
        "stdbuf -o > out\nstdbuf -oL rm -rf /tmp/x",
        "CI=1\nnice rm -rf /tmp/x",
        "CI=1\nstdbuf -oL rm -rf /tmp/x",
        "CI=1\ntimeout 5 rm -rf /tmp/x",
        "CI=1\nnohup rm -rf /tmp/x",
        "CI=1\nenv NODE_ENV=prod rm -rf /tmp/x",
        "CI=1\nnice -n > out\nrm -rf /tmp/x",
        "nice\nstdbuf -oL rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=1\nnice grep foo", 1, "").?);
}

test "command notes read the word after a redirection and its blanks as the target" {
    // sh, bash, and zsh run no command for these: the redirection has no target,
    // or, in the last one, `rm` is the target and `-rf` is the program.
    for ([_][]const u8{
        "CI=a> #note\nrm -rf /tmp/x",
        "CI=a>& #note\nrm -rf /tmp/x",
        "CI=a<<- #note\nrm -rf /tmp/x",
        "CI=a<<- ; rm -rf /tmp/x",
        "CI=a<<- \nrm -rf /tmp/x",
        "CI=a> ; rm -rf /tmp/x",
        "CI=a> \nrm -rf /tmp/x",
        "CI=a> rm -rf /tmp/x",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
    }
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=a> out rm -rf /tmp/x").?);
    for ([_][]const u8{ "CI=a> #note\ngrep foo", "CI=a> \ngrep foo", "CI=a<<- \ngrep foo", "CI=a> grep foo", "diff a b > ; grep foo", "grep foo > " }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
}

test "command risk note sees a removal after a skipped word with a substitution" {
    for ([_][]const u8{
        "CI=$(echo a); rm -rf /tmp/x",
        "CI=$(echo a);rm -rf /tmp/x",
        "CI=$(echo a)&&rm -rf /tmp/x",
        "CI=$(echo a)|rm -rf /tmp/x",
        "CI=${X:-a}; rm -rf /tmp/x",
        "CI=`echo a`; rm -rf /tmp/x",
        "CI=a>out; rm -rf /tmp/x",
        "env CI=$(echo a); rm -rf /tmp/x",
        "CI=$(echo a) CI=2;rm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("CI=$(echo a); git reset --hard").?);
}

test "command risk note sees a removal after quoted nice and stdbuf arguments" {
    for ([_][]const u8{ "nice -n '5 6';rm -rf /tmp/x", "nice -5' ';rm -rf /tmp/x", "stdbuf -o'L ';rm -rf /tmp/x" }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "command risk note detects quoted su command payload" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'rm -rf /tmp'").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c \"git reset --hard\"").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su root -c 'rm -rf /tmp'").?);
}

test "command risk note fails closed for malformed su command payload" {
    try std.testing.expect(command_risk_note_for("su -c 'rm -rf /tmp") == null);
    try std.testing.expect(command_risk_note_for("su -c \"git reset --hard") == null);
}

test "command risk note detects process-control wrapped removal" {
    try std.testing.expect(command_risk_note_for("nice rm -rf /tmp") != null);
}

test "command risk note detects timeout wrapped git reset" {
    try std.testing.expect(command_risk_note_for("timeout 5 git reset --hard") != null);
}

test "command risk note detects safe env wrapped git reset" {
    try std.testing.expect(command_risk_note_for("env NODE_ENV=prod git reset --hard") != null);
}

test "command risk note sees removal after unknown env prefix" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("MY_SECRET=x rm -rf /tmp").?);
}

test "command risk note ignores quoted command text" {
    try std.testing.expect(command_risk_note_for("echo 'rm -rf /tmp'") == null);
}

test "command risk note ignores command text in argument string" {
    try std.testing.expect(command_risk_note_for("git commit -m \"rm -rf /tmp\"") == null);
}

test "command risk note detects command after sequence boundary" {
    try std.testing.expect(command_risk_note_for("echo ok; rm -f scratch") != null);
}

test "semantic annotation explains grep exit one" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar", 1, "").?);
}

test "semantic annotation sees past substitutions in assignment values" {
    // Each value holds a space, so a split on whitespace ended the word
    // inside the substitution and found no command.
    for ([_][]const u8{
        "CI=$(echo a b) grep foo .",
        "CI=\"$(echo a b)\" grep foo .",
        "CI=${X:-a b} grep foo .",
        "CI=`echo a b` grep foo .",
        "env CI=$(echo a b) grep foo .",
    }) |command| {
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(command, 1, "").?);
    }
    // A substitution that never closes names no command.
    try std.testing.expect(semantic_exit_annotation("CI=$(echo a b grep foo .", 1, "") == null);
}

test "semantic annotation leaves grep real errors alone" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar", 2, "") == null);
}

test "semantic annotation leaves zero exits alone" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar", 0, "") == null);
}

test "semantic annotation explains find partial access" {
    try std.testing.expectEqualStrings("note: some paths could not be read", semantic_exit_annotation("find /tmp -name foo", 1, "find: /tmp/private: Permission denied").?);
    try std.testing.expectEqualStrings("note: some paths could not be read", semantic_exit_annotation("find /tmp -name foo", 1, "find: /tmp/private: Operation not permitted").?);
}

test "semantic annotation leaves find usage errors alone" {
    try std.testing.expect(semantic_exit_annotation("find /tmp -bad", 1, "find: -bad: unknown primary or operator") == null);
    try std.testing.expect(semantic_exit_annotation("find /tmp -name", 1, "find: -name: requires additional arguments") == null);
}

test "semantic annotation explains diff differences" {
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b", 1, "").?);
}

test "semantic annotation explains test false" {
    try std.testing.expectEqualStrings("note: condition evaluated false", semantic_exit_annotation("test -f foo", 1, "").?);
}

test "semantic annotation explains bracket alias false" {
    try std.testing.expectEqualStrings("note: condition evaluated false", semantic_exit_annotation("[ -f foo ]", 1, "").?);
}

test "semantic annotation handles wrapped grep" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("timeout 5 grep foo bar.txt", 1, "").?);
}

test "semantic annotation uses last pipe segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("diff a b | grep changed", 1, "").?);
}

test "semantic annotation uses last sequence segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("ls -la; grep foo bar.txt", 1, "").?);
}

test "semantic annotation uses last newline segment" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("ls -la\ngrep foo bar.txt", 1, "").?);
}

test "semantic annotation ignores default last pipe segment" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar | wc -l", 1, "") == null);
}

test "semantic annotation declines short circuit commands" {
    try std.testing.expect(semantic_exit_annotation("grep foo bar && echo done", 1, "") == null);
}

test "semantic annotation declines background commands" {
    try std.testing.expect(semantic_exit_annotation("true & grep foo bar", 1, "") == null);
}

test "semantic annotation ignores quoted pipe" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep 'foo|bar' baz", 1, "").?);
}

test "semantic annotation reads the command a comment leaves" {
    // The `; grep foo` is in a comment, so `ls` ran last and its exit means nothing here.
    try std.testing.expect(semantic_exit_annotation("ls # ; grep foo", 1, "") == null);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b # | grep x", 1, "").?);
}

test "semantic annotation sees past operators inside substitutions" {
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep $(echo a; echo b) file", 1, "").?);
    // A backslash and a newline between `$` and `(` still open a substitution, so `ls` ran last.
    try std.testing.expect(semantic_exit_annotation("ls $\\\n(echo a; grep foo)", 1, "") == null);
}

test "semantic annotation reads the last command before a trailing comment line" {
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b\n# note", 1, "").?);
}

test "semantic annotation reads line continuations as the shell does" {
    // A line of only a continuation runs nothing, so `diff` ran last.
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b\n\\\n# note", 1, "").?);
    // `|\<newline>|` is `||`, which gets no note, as `||` does: the exit can come from either side.
    try std.testing.expect(semantic_exit_annotation("false |\\\n| grep foo", 1, "") == null);
}

test "semantic annotation joins the last command's lines after a $" {
    // The `$` keeps the whole command from being joined, and the shell still
    // runs `grep` or `diff` last.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=$(echo 1) gr\\\nep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo $HOME; gr\\\nep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("CI=$(echo 1) di\\\nff a b", 1, "").?);
}

test "semantic annotation reads a redirection to stdout as part of the command" {
    // `2>&1` sends errors to stdout and starts no background job, so `grep` ran last.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar 2>&1", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("grep foo bar &>out", 1, "").?);
    try std.testing.expectEqualStrings("note: compared files differ", semantic_exit_annotation("diff a b <&0", 1, "").?);
    // `>|` writes the file `grep`, so `ls` ran last and its exit means nothing here.
    try std.testing.expect(semantic_exit_annotation("ls >| grep", 1, "") == null);
    // A redirection before the program or in its word only redirects, so `grep` ran last.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo ok; >/dev/null grep foo", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("CI=1 grep>/dev/null foo", 1, "").?);
}

test "command risk note sees a substitution opened across a line continuation" {
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("CI=$\\\n(echo a b) rm -rf /tmp/x").?);
}

test "command risk note reads words that line continuations split or separate" {
    // The shell removes each `\` and newline pair before it splits words.
    const remove = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "\\\nnice rm -rf /tmp/x", remove },
        .{ "sudo \\\n-u root rm -rf /tmp/x", remove },
        .{ "su -c \\\n'rm -rf /tmp/x'", remove },
        .{ "rm\\\n -rf /tmp/x", remove },
        .{ "r\\\nm -rf /tmp/x", remove },
        .{ "echo \"a\\\nb\"; rm -rf /tmp/x", remove },
        .{ "\\\ntimeout 5 git reset --hard", discard },
        .{ "\\\nenv NODE_ENV=prod git reset --hard", discard },
        .{ "CI=1 \\\ntimeout 5 git reset --hard", discard },
        .{ "git \\\nreset --hard", discard },
        .{ "git reset \\\n--hard", discard },
        .{ "rm \\\n--help", null },
        .{ "rm \\\n", null },
        // After a blank, the joined `#` starts a comment.
        .{ "echo a \\\n# rm -rf /tmp/x", null },
        // `\\` is a literal `\`, so the joined program is `\rm`.
        .{ "\\\\\\\nrm -rf /tmp/x", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        if (case[1]) |expected| {
            try std.testing.expectEqualStrings(expected, note.?);
        } else {
            try std.testing.expect(note == null);
        }
    }
}

test "safer path and exit note read words that line continuations split" {
    try std.testing.expectEqualStrings("safer: use read_file for file inspection", command_safer_alternative_for("cat \\\nREADME.md").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("gr\\\nep foo \\\nbar", 1, "").?);
}

test "a # in a pattern or glob qualifier or right after its ) starts no comment, so the line continuations after it join" {
    // bash with extglob reads `@(#a|b)` and `@(a|b)#2` as one word, and zsh
    // reads `test(N)#2` so, so the `\<newline>` later on the line joins `gr`
    // and `ep`.
    var buffer: [max_joined_command_bytes]u8 = undefined;
    for ([_][2][]const u8{
        .{ "echo @(#a|b); gr\\\nep foo bar", "echo @(#a|b); grep foo bar" },
        .{ "echo @(a|b)#2; gr\\\nep foo bar", "echo @(a|b)#2; grep foo bar" },
        .{ "echo test(N)#2; gr\\\nep foo bar", "echo test(N)#2; grep foo bar" },
        .{ "echo @(a|*(#b)); gr\\\nep foo bar", "echo @(a|*(#b)); grep foo bar" },
        .{ "echo @(a|')'#); gr\\\nep foo bar", "echo @(a|')'#); grep foo bar" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
        try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation(case[0], 1, "").?);
    }
    // An array's `(` and a function's empty `()` open no pattern, so a `#`
    // after their `)` starts a comment, whose last `\` joins no line.
    for ([_][]const u8{ "a=(1 2) #x\\\ngrep foo", "f()# x\\\ngrep foo" }) |command| {
        try std.testing.expectEqualStrings(command, joinLineContinuations(command, &buffer));
    }
    // A removal after a pattern in `$( )` is the program the shell runs.
    for ([_][]const u8{
        "CI=$(printf %s @(a|b)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s test(N)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(echo @(#a|b)) rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a ( after a comment's last \\ or after a quoted blank, a $( ), or a qualifier is read as the shell reads it" {
    const remove = "note: command may remove files forcefully";
    // A `\` at the end of a comment joins no line, so the `(` on the next
    // line opens a subshell or an array, whose `#` starts a comment; the
    // `)` on the line after closes it, and the next `)` closes the `$( )`.
    // zsh with extendedglob reads a glob qualifier after a quoted blank,
    // after a `$( )`, and after another qualifier, and its `#2` is part of
    // the word. Each shell runs `rm`.
    for ([_][]const u8{
        "CI=$(\n# note\\\n(echo # )\n)) rm -rf /tmp/x",
        "CI=$(\n# note!\\\na=(1 # )\n)) rm -rf /tmp/x",
        "CI=$(printf %s /tmp\\ (N)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s /tmp(N)(.)#2 | wc -c) rm -rf /tmp/x",
        "CI=$(printf %s $(echo /tmp)(N)#2 | wc -c) rm -rf /tmp/x",
    }) |command| {
        std.testing.expectEqualStrings(remove, command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // The comment in the array keeps its last `\`, and the pair later on the
    // line after joins `gr` and `ep`.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("# note!\\\na=(1 # x\\\n2); gr\\\nep foo bar", 1, "").?);
    // The `#2` after a second qualifier or after a quoted blank starts no
    // comment, so the pair later on the line joins.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo /tmp(N)(.)#2; gr\\\nep foo bar", 1, "").?);
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo /tmp\\ (N)#2; gr\\\nep foo bar", 1, "").?);
}

test "a removal after an assignment or a redirection whose word holds a pattern gets its note" {
    // bash with extglob and zsh read each pattern as part of its word, so
    // they run `rm`.
    for ([_][]const u8{
        "CI=@(a|b) rm -rf /tmp/x",
        "CI=@(a|b)#2 rm -rf /tmp/x",
        "CI=test(N) rm -rf /tmp/x",
        "env CI=@(a|b) rm -rf /tmp/x",
        "CI=1 >out_@(a|b) rm -rf /tmp/x",
        "su -c 'CI=@(a|b) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "a removal after a redirection whose target name=( ) holds a pattern gets its note, also after a blank" {
    // zsh reads each target as a file name pattern, as it reads
    // `>a=(a|b)`, so it runs `rm`.
    for ([_][]const u8{
        "CI=1 > a=(a|b) rm -rf /tmp/x",
        "CI=a> b=(a|b) rm -rf /tmp/x",
        "CI=1 >| a=(a|b) rm -rf /tmp/x",
        "su -c 'CI=1 > a=(a|b) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // The `#` that such a target holds starts no comment, so the line
    // continuation after it joins `grep`, as zsh joins it.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo hi > a=(x)#2; gr\\\nep foo bar", 1, "").?);
}

test "an option word that holds a pattern is read whole, so a > in it hides none of its letters" {
    // bash with extglob passes `-@(a>n)` on as one word, as it passes
    // `-@(a|n)`, so each reads as its twin.
    for ([_][2][]const u8{
        .{ "git clean -f -@(a>n)", "git clean -f -@(a|n)" },
        .{ "git clean -f -@(a>h)", "git clean -f -@(a|h)" },
        .{ "su -c 'git clean -f -@(a>n)'", "su -c 'git clean -f -@(a|n)'" },
    }) |pair| {
        std.testing.expectEqualDeep(command_risk_note_for(pair[1]), command_risk_note_for(pair[0])) catch |err| {
            std.debug.print("command: {s}\n", .{pair[0]});
            return err;
        };
    }
}

test "command notes read a command as written when its line continuations cannot be joined" {
    // A here-document and a `$'...'` quote keep their pairs, so nothing is joined.
    try std.testing.expect(semantic_exit_annotation("cat <<E\n\\\nE\ngr\\\nep foo bar", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("gr\\\nep $'a\\\nb' bar", 1, "") == null);
    // The last command after a `$'...'` quote holds no `$` of its own, so its
    // lines are joined, and every shell runs `grep` last.
    try std.testing.expectEqualStrings("note: no matches found", semantic_exit_annotation("echo $'a\\\nb'; gr\\\nep foo bar", 1, "").?);

    // A command longer than the join buffer still gets the note that its words as written show.
    const alloc = std.testing.allocator;
    const long = try std.mem.concat(alloc, u8, &.{ "echo ", &@as([max_joined_command_bytes]u8, @splat('a')), ";\\\nrm -rf /tmp/x" });
    defer alloc.free(long);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(long).?);
}

test "a line continuation anywhere in a command with no quotes or comments leaves its notes unchanged" {
    for ([_][]const u8{
        "nice rm -rf /tmp/x",
        "sudo -u root rm -rf /tmp/x",
        "su -c rm",
        "CI=1 timeout 5 git reset --hard",
        "env NODE_ENV=prod git clean -fd",
        "rm --help",
        "cat README.md",
        "grep foo bar",
    }) |command| {
        for (0..command.len + 1) |at| {
            var buffer: [64]u8 = undefined;
            var split: std.Io.Writer = .fixed(&buffer);
            try split.print("{s}\\\n{s}", .{ command[0..at], command[at..] });
            const continued = split.buffered();
            try std.testing.expectEqual(destructive_effect_for(command), destructive_effect_for(continued));
            try expectSameNote(command_safer_alternative_for(command), command_safer_alternative_for(continued));
            try expectSameNote(semantic_exit_annotation(command, 1, ""), semantic_exit_annotation(continued, 1, ""));
        }
    }
}

fn expectSameNote(expected: ?[]const u8, actual: ?[]const u8) !void {
    const text = expected orelse return std.testing.expect(actual == null);
    try std.testing.expectEqualStrings(text, actual orelse return error.TestUnexpectedResult);
}

test "command notes read a command with a substitution, a $'...' quote, or a here-document as written" {
    // A `$` or a `<<` stops the join, even with a pair between its bytes, so
    // each comment ends at its newline and `rm` runs, as in sh, bash, and zsh.
    for ([_][]const u8{
        "CI=\"$(echo '\"')\" echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=\"${x:-\"'\"}\" echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=$\\\n'a\\'' echo \"'\" # foo \\\nrm -rf /tmp/x",
        "CI=\"`echo '\"'`\" echo \"'\" # foo \\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
        try std.testing.expectEqualStrings("safer: inspect targets first", command_safer_alternative_for(command).?);
    }
    // `<\<newline><` is `<<`, so `grep` is in the here-document and never runs.
    for ([_][]const u8{ "cat <\\\n<E\necho \\\nE\ngr\\\nep foo bar", "cat <\\\n<E\n\\\nE\ngr\\\nep foo bar" }) |command| {
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
}

test "an su -c script is read as bash and as dash and zsh read 10>, and su's words go past quotes and redirections" {
    // bash reads the `10` of `10>/dev/null` as a file descriptor, so it runs
    // the command after it: `rm`, `git reset --hard` in /tmp, and
    // `git clean -fd`, whose `-e` takes `-n`. dash and zsh run `10`.
    // su gets `-c` and the script past the redirections around `-c`, and the
    // `-c` in the quoted value of `-s` is no option.
    for ([_][]const u8{
        "su -c '10>/dev/null rm -rf /tmp/x'",
        "su -c '00>/dev/null rm -rf /tmp/x'",
        "su -c 'sudo 10>/dev/null rm -rf /tmp/x'",
        "su -c 'sudo -u 10>/dev/null root rm -rf /tmp/x'",
        "su -c 'git 10>/dev/null reset --hard'",
        "su -c 'git -C 10>/dev/null /tmp reset --hard'",
        "su -c 'git clean -e 10>/dev/null -n -fd'",
        "su -c 'rm -rf 10>/dev/null'",
        "su -s \"a -c b\" -c \"rm -rf /tmp/x\"",
        "su -s \"a -c b\" -c 'rm -rf /tmp/x'",
        "su -c 'su -c >/dev/null \"rm -rf /tmp/x\"'",
        "su -c 'su -c>/dev/null \"rm -rf /tmp/x\"'",
        "su -c 'su -c &>/dev/null \"rm -rf /tmp/x\"'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) != null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // The shell removes the line continuation in an assignment's name, so
    // the program after `NODE\<newline>_ENV=test` is `rm`, also after `sudo`.
    for ([_][]const u8{
        "su -c 'CI=$(echo 1) NODE\\\n_ENV=test rm -rf /tmp/x'",
        "su -c 'sudo NODE\\\n_ENV=test CI=$(echo 1) rm -rf /tmp/x'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) != null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
    // `rm` is an argument of `echo` in each shell, and `-n` keeps clean a dry
    // run when `-e` takes `10`.
    try std.testing.expect(command_risk_note_for("su -c 'echo 10>/dev/null rm -rf /tmp/x'") == null);
    try std.testing.expect(command_risk_note_for("su -c 'git clean -e x 10>/dev/null -n -fd'") == null);
}

test "command risk note joins the line continuations of an su -c script" {
    // The quotes keep the pairs for su's shell, which removes them before it reads words.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'r\\\nm -rf /tmp/x'").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c 'git \\\nreset --hard'").?);
    try std.testing.expect(command_risk_note_for("su -c 'rm \\\n--help'") == null);
    try std.testing.expect(command_risk_note_for("su -c 'rm \\\n'") == null);
}

test "command risk note reads names and options that line continuations split after a $" {
    // A `$` keeps the policy from joining the lines first, and sh, dash,
    // bash, and zsh still remove each pair before they split words, so they
    // run `rm`, `sudo -u root rm`, and `git reset --hard`.
    const remove = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "CI=$(echo 1) r\\\nm -rf /tmp/x", remove },
        .{ "CI=$(echo 1) /bin/r\\\nm -rf /tmp/x", remove },
        .{ "su -c 'CI=$(echo 1) s\\\nudo rm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) sudo -\\\nu root rm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) sudo -\\\n- r\\\nm -rf /tmp/x'", remove },
        .{ "su -c 'CI=$(echo 1) s\\\nu -\\\nc \"rm -rf /tmp/x\"'", remove },
        .{ "CI=$(echo 1) g\\\nit reset -\\\n-hard", discard },
        .{ "CI=$(echo 1) git cl\\\nean -f\\\nd", remove },
        .{ "CI=$(echo 1) git -\\\nC /tmp/r reset --hard", discard },
        // `-n` takes `3`, so shred gets no file.
        .{ "CI=$(echo 1) shred -\\\nn 3", null },
        .{ "CI=$(echo 1) r\\\nm -\\\n-help", null },
        .{ "CI=$(echo 1) git reset -\\\n-soft", null },
        .{ "CI=$(echo 1) git clean -\\\nn", null },
        .{ "su -c 'CI=$(echo 1) sudo -\\\nu root'", null },
        // In single quotes the pair is a part of the name, so the program is no `rm`.
        .{ "CI=$(echo 1) 'r\\\nm' -rf /tmp/x", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        std.testing.expectEqualStrings(case[1] orelse "none", note orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }

    // A word longer than the buffer is compared as written: an operand still
    // starts with its first byte.
    const alloc = std.testing.allocator;
    const long = try std.mem.concat(alloc, u8, &.{ "CI=$(echo 1) rm -rf /tmp/", &@as([max_joined_word_bytes]u8, @splat('a')), "\\\nb" });
    defer alloc.free(long);
    try std.testing.expectEqualStrings(remove, command_risk_note_for(long).?);
}

test "an su -c script's line with no program leaves its first command to the next line" {
    // sh, dash, bash, and zsh run `rm` in each script: `>/dev/null` alone
    // only opens the file, an assignment alone only sets a variable, and a
    // comment runs to its newline.
    const remove = "note: command may remove files forcefully";
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "su -c '>/dev/null\nrm -rf /tmp/x'", remove },
        .{ "su -c 'CI=1 # quiet\nrm -rf /tmp/x'", remove },
        .{ "su -c 'CI=1\nrm -rf /tmp/x'", remove },
        .{ "su -c '2>&1 </dev/null\nCI=1\n# a\nsudo rm -rf /tmp/x'", remove },
        .{ "su -c \">/dev/null\nrm -rf /tmp/x\"", remove },
        .{ "su -c 'CI=1\nsu -c \"rm -rf /tmp/x\"'", remove },
        .{ "su -c 'CI=$(echo 1) >/dev/null\nr\\\nm -rf /tmp/x'", remove },
        // A here-document's body is no command.
        .{ "su -c '>/dev/null <<EOF\nrm -rf /tmp/x\nEOF'", null },
        // A comment that no newline ends holds the rest of the script.
        .{ "su -c 'CI=1 # rm -rf /tmp/x'", null },
    }) |case| {
        const note = command_risk_note_for(case[0]);
        std.testing.expectEqualStrings(case[1] orelse "none", note orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "command risk note reads a double-quoted su -c script as the outer shell passes it on" {
    // The outer shell takes out the `\` of `\\`, so su's shell reads `r\<newline>m`
    // and joins it, as sh, bash, and zsh do.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"r\\\\\nm -rf /tmp/x\"").?);
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("su -c \"git \\\\\nreset --hard\"").?);
    try std.testing.expect(command_risk_note_for("su -c \"rm \\\\\n--help\"") == null);
    // The outer shell's own line continuation goes before su sees the script.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"r\\\nm -rf /tmp/x\"").?);
    // In single quotes the script goes on as written.
    try std.testing.expect(command_risk_note_for("su -c 'r\\\\\nm -rf /tmp/x'") == null);
}

test "a double-quoted su -c script gets the notes of its single-quoted twin" {
    // The outer shell takes the `\` out of `\"`, `\$`, and a backquote, and
    // keeps it before any other byte, so su's shell gets the same script.
    for ([_][2][]const u8{
        .{ "su -c \"rm -rf \\\"/tmp/x\\\"\"", "su -c 'rm -rf \"/tmp/x\"'" },
        .{ "su -c \"rm -rf /tmp/\\$x\"", "su -c 'rm -rf /tmp/$x'" },
        .{ "su -c \"rm -rf /tmp/\\`echo x\\`\"", "su -c 'rm -rf /tmp/`echo x`'" },
        .{ "su -c \"rm -rf /tmp/\\a\"", "su -c 'rm -rf /tmp/\\a'" },
    }) |pair| {
        try expectSameNote(command_risk_note_for(pair[1]), command_risk_note_for(pair[0]));
    }
    // sh, bash, and zsh run `rm` for each.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"rm -rf \\\"/tmp/x\\\"\"").?);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c \"rm -rf /tmp/\\a\"").?);

    // A script longer than the buffers is read as written.
    const gpa = std.testing.allocator;
    const blanks = try gpa.alloc(u8, max_joined_command_bytes);
    defer gpa.free(blanks);
    @memset(blanks, ' ');
    const long = try std.mem.concat(gpa, u8, &.{ "su -c \"rm -rf /tmp/x", blanks, "\"" });
    defer gpa.free(long);
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(long).?);
}

/// `innermost` in `depth` scripts of `su -c` in double quotes, each one
/// opened by `opening`, with a `\` before each byte that the outer shell
/// reads itself. The caller owns the result.
fn nestInSuScripts(gpa: std.mem.Allocator, depth: usize, opening: []const u8, innermost: []const u8) ![]u8 {
    var text = try gpa.dupe(u8, innermost);
    errdefer gpa.free(text);
    for (0..depth) |_| {
        var outer: std.ArrayList(u8) = .empty;
        errdefer outer.deinit(gpa);
        try outer.appendSlice(gpa, opening);
        for (text) |ch| {
            if (std.mem.findScalar(u8, "\"\\$`", ch) != null) try outer.append(gpa, '\\');
            try outer.append(gpa, ch);
        }
        try outer.append(gpa, '"');
        gpa.free(text);
        text = try outer.toOwnedSlice(gpa);
    }
    return text;
}

/// The size of this binary's static TLS block on Linux, and 0 elsewhere.
/// glibc takes the block from the stack that a thread asks for, so the
/// thread gets that much less, and when the block is larger than the stack,
/// `pthread_create` fails with EINVAL, which `std.Thread.spawn` takes as
/// unreachable. Each `threadlocal` of every test in the binary is in it.
fn staticTlsBytes() usize {
    if (@import("builtin").target.os.tag == .linux) {
        for (std.posix.getSelfPhdrs()) |phdr| {
            if (phdr.type == .TLS) return @intCast(phdr.memsz);
        }
    }
    return 0;
}

/// The stack of fx-core.wasm (`build.zig`), which the thread below gets.
const small_stack_bytes = 1024 * 1024;

/// The least stack that the thread below must keep after the static TLS:
/// twice what the notes of these commands take. On Linux x86_64, lowering
/// the thread's stack until they failed showed that they take 270,304 bytes
/// beyond the static TLS in ReleaseSafe, and 212,936 in Debug.
const min_stack_left_bytes = 528 * 1024;

/// The notes of each command, read on a thread with the 1 MiB stack of
/// fx-core.wasm (`build.zig`).
const SmallStackNotes = struct {
    commands: []const []const u8,
    notes: [8]?[]const u8 = @splat(null),
    safer: [8]?[]const u8 = @splat(null),

    fn run(self: *SmallStackNotes) void {
        for (self.commands, 0..) |command, i| {
            self.notes[i] = command_risk_note_for(command);
            self.safer[i] = command_safer_alternative_for(command);
        }
    }
};

test "command notes read a deep nest of su -c, sudo, and doas on a 1 MiB stack" {
    const gpa = std.testing.allocator;
    var commands: std.ArrayList([]const u8) = .empty;
    defer {
        for (commands.items) |command| gpa.free(command);
        commands.deinit(gpa);
    }
    try commands.ensureUnusedCapacity(gpa, 7);
    // sh, bash, and zsh run `rm` for each.
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 8, "su -c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 14, "su -c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 8, "su -c \"", "r\\\nm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 2, "su -c \"", "su -c 'r\\\nm -rf /tmp/x'"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 6, "su \\\n-c \"", "rm -rf /tmp/x"));
    commands.appendAssumeCapacity(try nestInSuScripts(gpa, 3, "su -c \"", "sudo doas sudo doas sudo doas rm -rf /tmp/x"));
    var wrappers: std.ArrayList(u8) = .empty;
    defer wrappers.deinit(gpa);
    for (0..10_000) |_| try wrappers.appendSlice(gpa, "sudo doas ");
    try wrappers.appendSlice(gpa, "rm -rf /tmp/x");
    commands.appendAssumeCapacity(try wrappers.toOwnedSlice(gpa));

    // A large `threadlocal` of any test in this binary, such as a fuzz
    // test's scratch buffers, would leave this thread less stack, or none.
    const tls_bytes = staticTlsBytes();
    const stack_left = small_stack_bytes -| tls_bytes;
    if (stack_left < min_stack_left_bytes) {
        std.debug.print("the 1 MiB thread keeps {d} bytes of stack after {d} bytes of static TLS, under the {d} it needs; keep large buffers out of `threadlocal`\n", .{ stack_left, tls_bytes, min_stack_left_bytes });
        return error.StaticTlsTooLarge;
    }
    var notes: SmallStackNotes = .{ .commands = commands.items };
    const thread = try std.Thread.spawn(.{ .stack_size = small_stack_bytes }, SmallStackNotes.run, .{&notes});
    thread.join();
    for (commands.items, 0..) |command, i| {
        errdefer std.debug.print("command {d}, {d} bytes\n", .{ i, command.len });
        try std.testing.expectEqualStrings("note: command may remove files forcefully", notes.notes[i] orelse "none");
        try std.testing.expectEqualStrings("safer: inspect targets first", notes.safer[i] orelse "none");
    }
}

test "command risk note sees a removal after a line continuation at the start of a command" {
    // The shell removes each `\` and newline pair before it reads words, so `rm` is the program.
    for ([_][]const u8{
        "\\\nrm -rf /tmp/x",
        "echo a;\\\nrm -rf /tmp/x",
        "echo a |\\\n rm -rf /tmp/x",
        "echo a &&\\\n\\\n rm -rf /tmp/x",
        "CI=1 \\\nrm -rf /tmp/x",
        "FOO=1 \\\nrm -rf /tmp/x",
        "sudo \\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
    try std.testing.expectEqualStrings("note: command may discard version-control state", command_risk_note_for("echo a;\\\ngit reset --hard").?);
}

test "command risk note reads line continuations only where the shell removes them" {
    // Each case runs `rm` in sh, dash, bash, and zsh exactly when it gets a note.
    for ([_][]const u8{
        "echo 'a;\\\nrm -rf /tmp/x'",
        "echo \"a;\\\nrm -rf /tmp/x\"",
        // The joined word is the assignment `FOO=1rm`, so `-rf` is the program.
        "FOO=1\\\nrm -rf /tmp/x",
        // `\\` is a literal backslash, so the joined program is `\rm`.
        "\\\\\\\nrm -rf /tmp/x",
        "\\\n",
        "\\\n\\\n",
    }) |command| {
        try std.testing.expect(command_risk_note_for(command) == null);
        try std.testing.expect(command_safer_alternative_for(command) == null);
        try std.testing.expect(semantic_exit_annotation(command, 1, "") == null);
    }
    for ([_][]const u8{
        // After `\\` the newline ends the command, so `rm` starts the next one.
        "\\\\\nrm -rf /tmp/x",
        "FOO=1 BAR=2 \\\nrm -rf /tmp/x",
        "FOO=1 \\\nBAR=2 \\\nrm -rf /tmp/x",
        "FOO=1\\\n BAR=2 rm -rf /tmp/x",
        "rm -rf /tmp/x \\\n",
        // A comment ends at its newline, even after a backslash.
        "# a \\\nrm -rf /tmp/x",
        "echo a #\\\nrm -rf /tmp/x",
    }) |command| {
        try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for(command).?);
    }
}

test "the join reads a # right after a process substitution's ) as part of the word" {
    var buffer: [256]u8 = undefined;
    // bash reads `<(echo 1)#2` and `>(cat)#2` as one word each, also when a
    // line continuation splits the `<` and the `(`, and with a subshell
    // inside, so it removes each pair after the `#`.
    for ([_][2][]const u8{
        .{ "cat <(echo 1)#2 \\\n| grep foo", "cat <(echo 1)#2 | grep foo" },
        .{ "cat >(cat)#2 r\\\nm", "cat >(cat)#2 rm" },
        .{ "cat <\\\n(echo 1)#2 r\\\nm", "cat <(echo 1)#2 rm" },
        .{ "cat <( (echo 1) )#2 r\\\nm", "cat <( (echo 1) )#2 rm" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    // After a subshell's `)` or a blank, the `#` starts a comment, and the
    // pair in it stays.
    for ([_][]const u8{ "(echo 1)#2 r\\\nm", "cat <(echo 1) #2 r\\\nm" }) |command| {
        try std.testing.expectEqualStrings(command, joinLineContinuations(command, &buffer));
    }
    // The `#` starts no comment, so a `<<` after it on the line is read, and
    // the command stays as written.
    const here_document = "r\\\nm <(echo 1)#2 <<EOF\nx\\\ny\nEOF";
    try std.testing.expectEqualStrings(here_document, joinLineContinuations(here_document, &buffer));
    // A pair before one is still removed, so the su -c script runs `rm`.
    try std.testing.expectEqualStrings("note: command may remove files forcefully", command_risk_note_for("su -c 'r\\\nm -rf /tmp/x <(echo 1)#2'").?);
    // A pair after one is removed too: sudo -p takes `<(pwd)#2` as its
    // prompt, and the script runs `rm`, as with a plain prompt.
    for ([_][]const u8{ "su -c 'sudo -p <(pwd)#2 r\\\nm -rf /tmp/x'", "su -c 'sudo -p a#2 r\\\nm -rf /tmp/x'" }) |command| {
        const note = command_risk_note_for(command) orelse {
            std.debug.print("command: {s}\n", .{command});
            return error.TestExpectedNote;
        };
        try std.testing.expectEqualStrings("note: command may remove files forcefully", note);
    }
    // After a blank, the `#` starts a comment, and the next line runs `m`.
    try std.testing.expect(command_risk_note_for("su -c 'sudo -p <(pwd) #2 r\\\nm -rf /tmp/x'") == null);
}

test "the join holds a nest of 64 parentheses, and a ) that closes nothing or hides in quotes keeps it in step" {
    var buffer: [512]u8 = undefined;
    // bash reads 64 process substitutions, one inside the next, and removes
    // the pair after the last `)#2`. The join keeps one bit for each, so a
    // 65th leaves the command as written.
    var command_buffer: [512]u8 = undefined;
    var expected_buffer: [512]u8 = undefined;
    for ([_]usize{ 64, 65 }) |depth| {
        var command: std.Io.Writer = .fixed(&command_buffer);
        try command.writeAll("cat ");
        for (0..depth) |_| try command.writeAll("<(");
        try command.writeAll("echo 1");
        for (0..depth) |_| try command.writeAll(")");
        try command.writeAll("#2 r\\\nm");
        const written = command.buffered();
        var expected: std.Io.Writer = .fixed(&expected_buffer);
        if (depth == 64) {
            try expected.print("{s}rm", .{written[0 .. written.len - "r\\\nm".len]});
        } else {
            try expected.writeAll(written);
        }
        std.testing.expectEqualStrings(expected.buffered(), joinLineContinuations(written, &buffer)) catch |err| {
            std.debug.print("depth: {d}\n", .{depth});
            return err;
        };
    }
    // bash removes each pair after the `#2`.
    for ([_][2][]const u8{
        // A `)` that closes nothing, as a case pattern's, leaves the nest as it was.
        .{ "case x in x) cat <(echo 1)#2 r\\\nm;; esac", "case x in x) cat <(echo 1)#2 rm;; esac" },
        // A line continuation, or two, between the `>` or `<` and its `(` keeps it.
        .{ "cat >\\\n(cat)#2 r\\\nm", "cat >(cat)#2 rm" },
        .{ "cat <\\\n\\\n(echo 1)#2 r\\\nm", "cat <(echo 1)#2 rm" },
        // A `)` in quotes or in a comment inside one closes nothing.
        .{ "cat <(echo ')')#2 r\\\nm", "cat <(echo ')')#2 rm" },
        .{ "cat <(echo \")\")#2 r\\\nm", "cat <(echo \")\")#2 rm" },
        .{ "cat <(echo 1 # )\n)#2 r\\\nm", "cat <(echo 1 # )\n)#2 rm" },
    }) |case| {
        std.testing.expectEqualStrings(case[1], joinLineContinuations(case[0], &buffer)) catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
}

test "semantic annotation ignores unknown base command" {
    try std.testing.expect(semantic_exit_annotation("python3 myscript.py", 1, "") == null);
}

test "semantic annotation ignores default nonzero command" {
    try std.testing.expect(semantic_exit_annotation("ls -z", 1, "") == null);
}

test "semantic annotation handles empty and malformed input" {
    try std.testing.expect(semantic_exit_annotation("", 1, "") == null);
    try std.testing.expect(semantic_exit_annotation("grep 'unterminated", 1, "") == null);
}

/// Pieces of generated commands: the programs, wrappers, and options the
/// policy reads, and the quotes, escapes, comments, line continuations, and
/// operators that decide where a command starts.
const fuzz_fragments = [_][]const u8{
    " ",      "\t",    "\n",     "\r",       "\\\n", "\\",     "'",       "\"",
    "#",      ";",     "|",      "||",       "&",    "&&",     ">",       "<",
    "2>&1",   "$(",    ")",      "`",        "=",    "-",      "--",      "rm",
    "-rf",    "rmdir", "unlink", "shred",    "-n",   "/tmp/x", "git",     "reset",
    "--hard", "clean", "-fd",    "checkout", ".",    "-C",     "sudo",    "doas",
    "su",     "-c",    "-u",     "root",     "env",  "nice",   "timeout", "5",
    "CI=1",   "FOO=",  "--help", "grep",     "find", "diff",   "test",    "[",
    "cat",    "ls",    "stdbuf", "<<",       "<<-",  "<<<",    "$'",      "(",
    "<(",     ">(",    "&>",     "10>",      "@(",
};

const fuzz_exit_codes = [_]i64{ 0, 1, 2, 127, -1 };

const fuzz_stderr = [_][]const u8{ "", "find: 'x': Permission denied", "Operation not permitted", "grep: x: No such file" };

fn writeFuzzCommand(smith: *std.testing.Smith, out: *std.Io.Writer) std.Io.Writer.Error!void {
    for (0..smith.valueRangeAtMost(u8, 0, 24)) |_| {
        if (smith.boolWeighted(7, 1)) {
            try out.writeAll(fuzz_fragments[smith.index(fuzz_fragments.len)]);
            continue;
        }
        var raw: [4]u8 = undefined;
        try out.writeAll(raw[0..smith.slice(&raw)]);
    }
}

/// A command that runs nothing gets no note, no safer path, and no exit note.
fn expectNoPolicyText(command: []const u8, stderr_text: []const u8) !void {
    try std.testing.expect(destructive_effect_for(command) == null);
    try std.testing.expect(command_safer_alternative_for(command) == null);
    try std.testing.expect(semantic_exit_annotation(command, 1, stderr_text) == null);
}

fn fuzzPolicy(_: void, smith: *std.testing.Smith) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFuzzCommand(smith, &writer) catch |err| switch (err) {
        // A full buffer ends the command early, which is still a command.
        error.WriteFailed => {},
    };
    const command = writer.buffered();
    const exit_code = fuzz_exit_codes[smith.index(fuzz_exit_codes.len)];
    const stderr_text = fuzz_stderr[smith.index(fuzz_stderr.len)];

    if (destructive_effect_for(command)) |risk| {
        try std.testing.expectEqualStrings(risk_note_for(risk), command_risk_note_for(command).?);
        try std.testing.expectEqualStrings(safer_alternative_for_risk(risk), command_safer_alternative_for(command).?);
    } else {
        try std.testing.expect(command_risk_note_for(command) == null);
    }

    if (semantic_exit_annotation(command, exit_code, stderr_text)) |annotation| {
        try std.testing.expectEqual(1, exit_code);
        if (std.mem.eql(u8, annotation, "note: some paths could not be read")) {
            try std.testing.expect(looks_like_find_access_issue(stderr_text));
        }
    }

    // Text in single quotes is one argument, and a comment runs nothing.
    var wrapped_buffer: [buffer.len + 8]u8 = undefined;
    if (std.mem.findScalar(u8, command, '\'') == null) {
        var wrapped: std.Io.Writer = .fixed(&wrapped_buffer);
        try wrapped.print("echo '{s}'", .{command});
        try expectNoPolicyText(wrapped.buffered(), stderr_text);
    }
    if (std.mem.findScalar(u8, command, '\n') == null) {
        var wrapped: std.Io.Writer = .fixed(&wrapped_buffer);
        try wrapped.print("# {s}", .{command});
        try expectNoPolicyText(wrapped.buffered(), stderr_text);
    }
}

test "an su -c script's command reads its words past redirections and with process substitutions" {
    const removal = "note: command may remove files forcefully";
    const discard = "note: command may discard version-control state";
    // bash and zsh run `rm` or `git reset --hard` in each: a redirection is
    // no word of the command, and a `<( )` stays in its word, also as an
    // assignment's value or an option's.
    for ([_][2][]const u8{
        .{ "su -c 'CI=a<(echo 1) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo CI=a<(echo 1) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo --prompt=<(echo hello) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo -p <(echo hello) rm -rf /tmp/x'", removal },
        .{ "su -c 'sudo &>/dev/null rm -rf /tmp/x'", removal },
        .{ "su -c '&>/dev/null rm -rf /tmp/x'", removal },
        .{ "su -c 'rm 2>/dev/null -rf /tmp/x'", removal },
        .{ "su -c 'git &>/dev/null reset --hard'", discard },
        .{ "su -c '>/dev/null git reset --hard'", discard },
        .{ "su -c 'git -C /tmp >/dev/null reset --hard'", discard },
        .{ "su -c 'git rm 2>/dev/null x'", removal },
        // dash and zsh pass `10` on to rm, which removes it.
        .{ "su -c 'rm -rf 10>/dev/null'", removal },
        // A quoted space keeps git's option value in one word.
        .{ "git -c 'user.name=a b' reset --hard", discard },
    }) |case| {
        std.testing.expectEqualStrings(case[1], command_risk_note_for(case[0]) orelse "none") catch |err| {
            std.debug.print("command: {s}\n", .{case[0]});
            return err;
        };
    }
    // A redirection gives rm and git rm no operand, so nothing is removed.
    for ([_][]const u8{
        "su -c 'rm -rf &>/dev/null'",
        "su -c 'rm -rf >/dev/null'",
        "su -c 'rm -rf 2>&1'",
        "su -c 'git rm >/dev/null'",
    }) |command| {
        std.testing.expect(command_risk_note_for(command) == null) catch |err| {
            std.debug.print("command: {s}\n", .{command});
            return err;
        };
    }
}

test "policy notes on generated commands agree and never come from quoted or comment text" {
    try std.testing.fuzz({}, fuzzPolicy, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").command_policy.*),
    });
}
