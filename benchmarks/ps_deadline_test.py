#!/usr/bin/env python3
"""The process tools that the benchmark and test scripts run, `ps`, `lsof`
and `pgrep`, have a deadline (RULES.md R2.3), so one that hangs cannot hang a
benchmark or a test (the deep reviews of #5025, #5038, #5039 and #5042). A
sync call that hangs also stops Bun's own test timeout.

This is a text scan of the .ts, .mjs and .js files under benchmarks/ and
tests/. It checks a call to execFileSync, execSync or spawnSync whose first
argument is the tool's name or path (such as /usr/bin/pgrep) in quotes, and
Bun.spawnSync whose command array starts with it. It also checks a shell
command that runs the tool: the string of execSync, or of `sh -c` (or bash,
zsh) through execFileSync, spawnSync or Bun.spawnSync, in which the tool's
name is a word, also after a pipe. It reads the call up to its closing
parenthesis, also over several lines, without comments and without the text
of strings and regex literals, and it wants a `timeout:` that gives a
deadline: not a number literal that is zero in any form (0, 0_000, 0x0, 0.0),
also with a sign or in parentheses (-0, + 0, (0)), and not `undefined`,
`null`, `NaN`, `Infinity` or `void 0`, with which Node or Bun.spawnSync runs
the call with no deadline. A name or another expression counts as a deadline.
A call that is only in a comment is no call. It does not see a command in a variable, or an options object in a
variable. A file that names none of the calls is not masked, the masking
pass jumps from one quote, comment or `/` to the next, and the call patterns
are tried only where a call name ends in `Sync(`, so the scan of the whole
tree stays under about a second (the #5132 gate: 6 to 9 s before)."""

import bisect
import pathlib
import re
import unittest


BENCHMARKS = pathlib.Path(__file__).resolve().parent
ROOTS = (BENCHMARKS, BENCHMARKS.parent / "tests")
SCRIPT_SUFFIXES = (".ts", ".mjs", ".js")
TOOLS = ("ps", "lsof", "pgrep")
# The calls the scan reads; Bun.spawnSync holds spawnSync.
CALL_NAMES = ("execFileSync", "execSync", "spawnSync")
# The tool's name in quotes.
TOOL = r"[\"'](?:/[\w./-]*/)?(?:" + "|".join(TOOLS) + r")(?=[\"'\s])"
CALL_START = re.compile(r"\b(?:Bun\.spawnSync\(\s*\[\s*" + TOOL + r"|(?<!Bun\.)(?:execFileSync|execSync|spawnSync)\(\s*" + TOOL + ")")
# A shell's command string: execSync's first argument, or the one after `-c`.
SHELL_START = re.compile(
    r"(?:(?<![\w.])execSync\(\s*"
    r"|\b(?:Bun\.spawnSync\(\s*\[\s*|(?<!Bun\.)(?:execFileSync|spawnSync)\(\s*)"
    r"[\"'](?:/[\w./-]*/)?(?:sh|bash|zsh)[\"']\s*,\s*(?:\[\s*)?[\"']-c[\"']\s*,\s*)"
    r"(?=[\"'`])"
)
# A word boundary in a shell command, the tool's name with any folder before
# it, and a character that may follow the name. No boundary or following
# character is one of the name's or folder's characters (SHELL_WORD_RUN).
SHELL_BOUNDARY = r"[\s|;&(`]"
SHELL_TOOL_BODY = r"(?:/[\w./-]*/)?(?:" + "|".join(TOOLS) + r")"
SHELL_TOOL_AFTER = r"[\s;|&)`]"
# The tool's name as a word of a shell command.
SHELL_TOOL = re.compile(r"(?:^|" + SHELL_BOUNDARY + r")" + SHELL_TOOL_BODY + r"(?=" + SHELL_TOOL_AFTER + r"|$)")
# The same, at the start of a command (SHELL_TOOL's `^`).
SHELL_TOOL_FIRST = re.compile(SHELL_TOOL_BODY + r"(?=" + SHELL_TOOL_AFTER + r"|$)")
# The same after a boundary and with a character after it, which one search
# of a whole text finds (shells_naming_a_tool); the name alone; a boundary;
# and a run of the characters a name and its folder are made of.
SHELL_TOOL_INSIDE = re.compile(SHELL_BOUNDARY + SHELL_TOOL_BODY + r"(?=" + SHELL_TOOL_AFTER + r")")
SHELL_TOOL_WORD = re.compile(SHELL_TOOL_BODY)
SHELL_BOUNDARY_CHAR = re.compile(SHELL_BOUNDARY)
SHELL_WORD_RUN = re.compile(r"[\w./-]+")
TIMEOUT_KEY = re.compile(r"\btimeout\s*:\s*")
# A number literal. A radix literal has a digit right after its prefix, so
# `0x_` is no number, and an exponent may hold `_`, as in `0e0_0`.
NUMBER = re.compile(
    r"(?:0[xX][0-9a-fA-F][0-9a-fA-F_]*|0[oO][0-7][0-7_]*|0[bB][01][01_]*"
    r"|\d[\d_]*(?:\.[\d_]*)?(?:[eE][+-]?\d[\d_]*)?|\.\d[\d_]*(?:[eE][+-]?\d[\d_]*)?)n?"
)
# Values that Bun.spawnSync runs with no deadline whatever their sign:
# -Number.NEGATIVE_INFINITY is +Infinity, and the scan takes signs off.
# Node refuses each of them with ERR_OUT_OF_RANGE.
NO_DEADLINE_NAMES = ("undefined", "null", "NaN", "Infinity", "Number.NaN", "Number.POSITIVE_INFINITY", "Number.NEGATIVE_INFINITY")
# A `/` after one of these starts a regex literal, not a division.
REGEX_BEFORE = set("(,=:[!&|?{};+-*%<>~^")


# The places where the masking pass must look: a comment, a quote, a `/`
# that may start a regex literal, and in a template's `${ }` its braces.
CODE_STOP = re.compile(r"//|/\*|[\"'`/]")
NESTED_CODE_STOP = re.compile(r"//|/\*|[\"'`/{}]")
# The text of a ' or " string up to its quote or the end of its line; a
# backslash takes the next character with it, a line break too.
STRING_BODY = {
    quote: re.compile(r"(?:[^" + quote + r"\\\n]|\\[\s\S]?)*") for quote in "'\""
}
# A regex literal's text up to its `/`: a `/` in a [class] does not end it,
# and it ends at the end of its line.
REGEX_BODY = re.compile(r"(?:[^\\\n/\[]|\\[\s\S]?|\[(?:[^\\\n\]]|\\[\s\S]?)*\]?)*")
TEMPLATE_STOP = re.compile(r"\\[\s\S]?|`|\$\{")
NOT_NEWLINE = re.compile(r"[^\n]")


# The two kinds of frame on _Lexer's stack: code, as at the top level or
# inside a template's `${ }`, and a template string.
_CODE = 0
_TEMPLATE = 1


class _Lexer:
    """The one reader of JavaScript text here: comments, quoted strings,
    template strings with their `${ }` code, and regex literals. It builds
    both masks (see masks) and notes where the text of each string ends
    (`ends`), so the shell check reads a command string by the same rules.
    It jumps from one place that matters to the next (CODE_STOP), so plain
    code is not read one character at a time. A template inside a `${ }`
    takes a frame on a stack, not a Python call, so any depth of nesting
    reads in one pass and cannot raise RecursionError."""

    def __init__(self, text: str) -> None:
        self.text = text
        self.size = len(text)
        self.code_parts: list[str] = []
        self.bare_parts: list[str] = []
        # For the quote or backtick that opens a string at i, ends[i] is the
        # index where its text ends: its closing quote or backtick, or where
        # a string that is not closed stops.
        self.ends: dict[int, int] = {}

    def keep(self, start: int, end: int) -> None:
        part = self.text[start:end]
        self.code_parts.append(part)
        self.bare_parts.append(part)

    def comment(self, start: int, end: int) -> None:
        blank = NOT_NEWLINE.sub(" ", self.text[start:end])
        self.code_parts.append(blank)
        self.bare_parts.append(blank)

    def literal(self, start: int, end: int) -> None:
        part = self.text[start:end]
        self.code_parts.append(part)
        self.bare_parts.append(NOT_NEWLINE.sub(" ", part))

    def comment_end(self, at: int, token: str) -> int:
        """The index just after the comment that `token`, // or /*, opens at
        `at`: before its line break, after its */, or at the end of the text
        when it is not closed."""
        if token == "//":
            end = self.text.find("\n", at)
            return self.size if end < 0 else end
        end = self.text.find("*/", at + 2)
        return self.size if end < 0 else end + 2

    def quoted(self, at: int) -> int:
        """Reads the ' or " string whose quote is at `at`; returns the index after it."""
        end = STRING_BODY[self.text[at]].match(self.text, at + 1).end()
        self.keep(at, at + 1)
        self.literal(at + 1, end)
        self.keep(end, end + 1)
        self.ends[at] = end
        return end + 1

    def string(self, at: int) -> int:
        """Reads the string whose quote is at `at`; returns the index after it."""
        if self.text[at] != "`":
            return self.quoted(at)
        self.keep(at, at + 1)
        return self.read([[_TEMPLATE, at, at + 1]], at + 1)

    def code(self) -> None:
        """Reads the whole text as code."""
        self.read([[_CODE, False, 0, ""]], 0)

    def read(self, stack: list[list], index: int) -> int:
        """Reads from `index` until `stack` is empty; returns where it ended.
        A code frame is [_CODE, nested, depth, last]: in a template's `${`
        (nested) it ends at the `}` that closes it, `depth` counts the `{`
        open inside it, and `last` is the last character read, which tells a
        regex literal from a division. A template frame is [_TEMPLATE, at,
        start]: the index of its backtick, and where its text not yet kept
        starts (None while a `${ }` in it is read)."""
        text, size = self.text, self.size
        while stack:
            frame = stack[-1]
            if frame[0] == _TEMPLATE:
                at = frame[1]
                start = index if frame[2] is None else frame[2]
                frame[2] = start
                stop = TEMPLATE_STOP.search(text, index)
                if stop is None:
                    self.literal(start, size)
                    self.ends[at] = size
                    stack.pop()
                    index = size
                    continue
                where, token = stop.start(), stop.group()
                if token == "`":
                    self.literal(start, where)
                    self.keep(where, where + 1)
                    self.ends[at] = where
                    stack.pop()
                    index = where + 1
                elif token == "${":
                    self.literal(start, where)
                    self.keep(where, where + 2)
                    frame[2] = None
                    stack.append([_CODE, True, 0, ""])
                    index = where + 2
                else:
                    index = stop.end()
                continue
            nested, depth, last = frame[1], frame[2], frame[3]
            stop = (NESTED_CODE_STOP if nested else CODE_STOP).search(text, index)
            if stop is None:
                self.keep(index, size)
                stack.pop()
                index = size
                continue
            at, token = stop.start(), stop.group()
            plain = text[index:at].rstrip()
            if plain:
                last = plain[-1]
            self.keep(index, at)
            if token in ("//", "/*"):
                index = self.comment_end(at, token)
                self.comment(at, index)
            elif token in "'\"":
                index = self.quoted(at)
                last = token
            elif token == "`":
                frame[2], frame[3] = depth, token
                self.keep(at, at + 1)
                stack.append([_TEMPLATE, at, at + 1])
                index = at + 1
                continue
            elif token == "/":
                self.keep(at, at + 1)
                if last == "" or last in REGEX_BEFORE:
                    end = REGEX_BODY.match(text, at + 1).end()
                    self.literal(at + 1, end)
                    self.keep(end, end + 1)
                    index = end + 1
                else:
                    index = at + 1
                last = "/"
            elif token == "{":
                self.keep(at, at + 1)
                depth += 1
                last = token
                index = at + 1
            else:
                self.keep(at, at + 1)
                index = at + 1
                if depth == 0:
                    stack.pop()
                    continue
                depth -= 1
                last = token
            frame[2], frame[3] = depth, last
        return index


class _CommentEnds:
    """The line breaks and the */ of a text, each list found once, so the
    reads that string_end starts inside other strings find a comment's end
    by a binary search: a comment that is not closed runs to the end of the
    text, and a str.find from each start read it again for each."""

    def __init__(self, text: str) -> None:
        self.text = text
        self._breaks: list[int] | None = None
        self._closes: list[int] | None = None

    def end(self, at: int, token: str) -> int:
        """_Lexer.comment_end, by the lists."""
        if token == "//":
            if self._breaks is None:
                self._breaks = [found.start() for found in re.finditer("\n", self.text)]
            places, offset, after = self._breaks, at, 0
        else:
            if self._closes is None:
                self._closes = [found.start() for found in re.finditer(r"\*/", self.text)]
            places, offset, after = self._closes, at + 2, 2
        index = bisect.bisect_left(places, offset)
        return places[index] + after if index < len(places) else len(self.text)


class _EndsLexer(_Lexer):
    """_Lexer for the ends alone: it builds no masks, and it finds a
    comment's end through _CommentEnds, shared by every such read of the
    text."""

    def __init__(self, text: str, comments: _CommentEnds) -> None:
        super().__init__(text)
        self.comments = comments

    def keep(self, start: int, end: int) -> None:
        pass

    def comment(self, start: int, end: int) -> None:
        pass

    def literal(self, start: int, end: int) -> None:
        pass

    def comment_end(self, at: int, token: str) -> int:
        return self.comments.end(at, token)


def masks(text: str) -> tuple[str, str, dict[int, int]]:
    """`text` with each // and /* */ comment turned to spaces, and the same
    with the text inside each quoted string, template string and regex
    literal also turned to spaces; the quotes stay, and so does the code in a
    template's `${ }`. Newlines stay, so both line up with `text`. Also the
    end of each string's text, by the index of its opening quote (_Lexer)."""
    lexer = _Lexer(text)
    lexer.code()
    return "".join(lexer.code_parts), "".join(lexer.bare_parts), lexer.ends


def call_text(code: str, start: int) -> str:
    """The code of the call that opens at `code[start]`, up to its closing
    parenthesis. `code` is masks(text)[1], so a parenthesis or a `timeout:`
    in a string or a comment is not there."""
    depth = 0
    for index in range(start, len(code)):
        if code[index] == "(":
            depth += 1
        elif code[index] == ")":
            depth -= 1
            if depth == 0:
                return code[start : index + 1]
    return code[start:]


def timeout_values(call: str) -> list[str]:
    """The value of each `timeout:` in `call`, up to its `,` or the end of
    its object at depth 0, so `(0)`, `f(a, b)` and a value that goes on to
    the next line, such as `null` then `?? 500`, are read whole."""
    values = []
    for key in TIMEOUT_KEY.finditer(call):
        depth = 0
        index = key.end()
        while index < len(call):
            char = call[index]
            if char in "([{":
                depth += 1
            elif char in ")]}":
                if depth == 0:
                    break
                depth -= 1
            elif depth == 0 and char == ",":
                break
            index += 1
        values.append(call[key.end() : index])
    return values


def closing_parens(value: str) -> dict[int, int]:
    """The index of the `)` that closes each `(` in `value`, in one pass."""
    closes: dict[int, int] = {}
    opened: list[int] = []
    for index, char in enumerate(value):
        if char == "(":
            opened.append(index)
        elif char == ")" and opened:
            closes[opened.pop()] = index
    return closes


def unwrapped(value: str) -> str:
    """`value` with its signs, outer parentheses and spaces taken off, as
    `( - (0) )` gives `0`. Each `(` is matched once, so a deep value takes
    one pass."""
    closes = closing_parens(value)
    low, high = 0, len(value)
    while True:
        while low < high and value[low].isspace():
            low += 1
        while high > low and value[high - 1].isspace():
            high -= 1
        if low < high and value[low] in "+-":
            low += 1
        elif low < high and value[low] == "(" and closes.get(low) == high - 1:
            low += 1
            high -= 1
        else:
            return value[low:high]


# Optional chaining, `a?.b` or `f?.()`: a `?.` that a digit does not follow,
# since `a ? .5 : 0` is a choice.
OPTIONAL_CHAIN = re.compile(r"\?\.(?!\d)")


def has_top_level_choice(value: str) -> bool:
    """Whether `value`, the operand of `void`, holds `||`, `??` or `?`
    outside parentheses: then `void 0 || 500` is `500`, not `void`'s
    undefined. The `?.` of optional chaining is no choice: `void
    opts?.timeout` is undefined. Nor is `&&`: `void` binds tighter, so
    `void 0 && 500` is `undefined && 500`, which is undefined."""
    depth = 0
    for index, char in enumerate(value):
        if char in "([{":
            depth += 1
        elif char in ")]}":
            depth -= 1
        elif depth == 0 and (value.startswith(("||", "??"), index) or (char == "?" and not OPTIONAL_CHAIN.match(value, index))):
            return True
    return False


def gives_no_deadline(value: str) -> bool:
    """Whether `value`, a timeout's value, leaves the call with no deadline,
    as Node or Bun then runs it: nothing, a number literal that is zero in
    any form (0, 0_000, 0x0, 0.0, 0e0_0), also with a sign or in parentheses
    (-0, + 0, (0)), `undefined`, `null`, `NaN`, `Infinity` and their
    `Number` names in any sign, or `void` with one operand. A name or
    another expression, such as -LIMIT, nullTimeout or `void 0 || 500`,
    counts as a deadline: the scan does not work out what it holds. A text
    that is no number literal, such as `0x_`, is such an expression."""
    value = unwrapped(value)
    if value == "" or value in NO_DEADLINE_NAMES:
        return True
    if re.match(r"void\b", value):
        return not has_top_level_choice(value[4:])
    if not NUMBER.fullmatch(value):
        return False
    digits = value.removesuffix("n").replace("_", "")
    if re.match(r"0[xXoObB]", digits):
        return int(digits, 0) == 0
    return float(digits) == 0


def has_deadline(call: str) -> bool:
    return any(not gives_no_deadline(value) for value in timeout_values(call))


def string_end(text: str, start: int, ends: dict[int, int], comments: _CommentEnds) -> int:
    """Where the text of the string that opens at `text[start]` ends, with
    the code of any `${...}` in a template, as `ends` (masks) says. A quote
    that masks read as text, such as one in another string, is read from
    there by the same rules (_EndsLexer). Where a string ends depends only
    on where it starts, so the ends that read finds go into `ends` too: the
    next quote in the same string is then found there, and a string with
    many such quotes is read once, not once for each."""
    end = ends.get(start)
    if end is None:
        lexer = _EndsLexer(text, comments)
        lexer.string(start)
        for at, found in lexer.ends.items():
            ends.setdefault(at, found)
        end = lexer.ends[start]
    return end


def shells_naming_a_tool(text: str, opens: list[int], ends: dict[int, int]) -> list[bool]:
    """For each shell command string that opens at an index in `opens`,
    whether SHELL_TOOL finds a process tool in its text (string_end). A tool
    in the text from `begin` to `end` is one of these:
    - a SHELL_TOOL_INSIDE match, with its boundary at `begin` or after and
      its name ending by `end`. The name and folder hold no boundary or
      following character, so each boundary starts at most one such match,
      and one search of the whole text finds them all, in order; the first
      one at `begin` or after ends first.
    - a name at `begin` itself, which only that text's `^` takes.
    - a name that ends at `end`, which that text's `$` takes in place of a
      following character: it is the run of name characters that holds
      `end - 1`, from its start, after a boundary.
    So no text is searched again for each string, as a deep nest of closed
    calls, each with its own end, did."""
    if not opens:
        return []
    comments = _CommentEnds(text)
    inside = list(SHELL_TOOL_INSIDE.finditer(text))
    inside_starts = [found.start() for found in inside]
    runs: list[re.Match[str]] | None = None
    run_starts: list[int] = []
    named = []
    for start in opens:
        begin, end = start + 1, string_end(text, start, ends, comments)
        index = bisect.bisect_left(inside_starts, begin)
        found = index < len(inside) and inside[index].end() <= end
        found = found or SHELL_TOOL_FIRST.match(text, begin, end) is not None
        # A name can end at `end` only when one of the names does.
        if not found and end > begin and any(text.startswith(tool, end - len(tool)) for tool in TOOLS):
            if runs is None:
                runs = list(SHELL_WORD_RUN.finditer(text))
                run_starts = [run.start() for run in runs]
            index = bisect.bisect_right(run_starts, end - 1) - 1
            if index >= 0 and runs[index].end() >= end:
                word = run_starts[index]
                found = (
                    word > begin
                    and SHELL_BOUNDARY_CHAR.match(text, word - 1) is not None
                    and SHELL_TOOL_WORD.fullmatch(text, word, end) is not None
                )
        named.append(found)
    return named


# How far before its "Sync(" each call name starts: Bun.spawnSync,
# execFileSync, spawnSync and execSync.
CALL_NAME_STARTS = (9, 8, 5, 4)


def matches_at_calls(pattern: re.Pattern[str], code: str) -> list[re.Match[str]]:
    """The matches of `pattern` (CALL_START or SHELL_START) in `code`, as
    finditer gives them. Each of them opens with a call name that ends in
    `Sync(`, so the pattern is tried only where such a name can start: a
    plain `str.find` finds those places, while finditer tries the pattern at
    every character of the file."""
    found = []
    index = code.find("Sync(")
    while index >= 0:
        for back in CALL_NAME_STARTS:
            match = pattern.match(code, index - back) if index >= back else None
            if match is not None:
                found.append(match)
                break
        index = code.find("Sync(", index + 1)
    return found


def ps_calls_without_a_deadline(text: str) -> list[str]:
    """The first line of each call in `text` that runs a process tool with no
    `timeout` option."""
    # Each call the scan finds names one of these, so a file that names none
    # holds no call, and it is not masked.
    if not any(name in text for name in CALL_NAMES):
        return []
    code, bare, ends = masks(text)
    starts = [match.start() for match in matches_at_calls(CALL_START, code)]
    shells = matches_at_calls(SHELL_START, code)
    for match, named in zip(shells, shells_naming_a_tool(code, [match.end() for match in shells], ends)):
        if named:
            starts.append(match.start())
    missing = []
    for start in sorted(set(starts)):
        call = call_text(bare, code.index("(", start))
        if not has_deadline(call):
            missing.append(text[start:].splitlines()[0].strip())
    return missing


class PsDeadlineTests(unittest.TestCase):
    def test_every_benchmark_ps_call_has_a_deadline(self) -> None:
        missing = []
        for root in ROOTS:
            for path in sorted(root.rglob("*")):
                if path.suffix in SCRIPT_SUFFIXES and path.is_file() and "node_modules" not in path.parts:
                    for line in ps_calls_without_a_deadline(path.read_text(encoding="utf-8")):
                        missing.append(f"{path.relative_to(BENCHMARKS.parent)}: {line}")
        self.assertEqual([], missing)

    def test_the_scan_finds_a_ps_call_with_no_timeout(self) -> None:
        self.assertEqual(
            ['execFileSync("ps", ["-M", String(pid)], { encoding: "utf8" });'],
            ps_calls_without_a_deadline('execFileSync("ps", ["-M", String(pid)], { encoding: "utf8" });\n'),
        )
        self.assertEqual([], ps_calls_without_a_deadline('execFileSync("ps", ["-M"], { encoding: "utf8", timeout: PS_TIMEOUT_MS });\n'))
        self.assertEqual([], ps_calls_without_a_deadline('execFileSync("git", ["status"], { encoding: "utf8" });\n'))
        self.assertEqual(
            ['execFileSync("lsof", ["-p", "1"], {'],
            ps_calls_without_a_deadline('const lsof = execFileSync("lsof", ["-p", "1"], {\n  encoding: "utf8",\n});\n'),
        )
        self.assertEqual([], ps_calls_without_a_deadline('execFileSync("pgrep", ["-P", "1"], {\n  encoding: "utf8",\n  timeout: MS,\n});\n'))

    def test_the_scan_reads_every_call_form_and_no_false_deadline(self) -> None:
        # The deep review of #5038: single quotes, execSync, spawnSync,
        # Bun.spawnSync, a timeout of 0, and a timeout in a comment.
        found = [
            "execFileSync('ps', ['-M'], { encoding: 'utf8' });",
            'execSync("ps -p 1", { encoding: "utf8" });',
            'spawnSync("lsof", ["-p", "1"]);',
            'Bun.spawnSync(["pgrep", "-P", "1"]);',
            'spawnSync("/usr/bin/pgrep", ["-f", marker]);',
            'execFileSync("/usr/sbin/lsof", ["-p", String(pid)], { encoding: "utf8" });',
            'Bun.spawnSync([ "ps", "-o", "stat=" ], { stdout: "pipe" });',
            'execFileSync("ps", ["-p", pid], { encoding: "utf8", timeout: 0 });',
            'execFileSync("ps", ["-p", pid], { encoding: "utf8", timeout: 0_000 });',
            'execFileSync("ps", ["-p", pid], { encoding: "utf8" }); // timeout: none',
            'execFileSync("ps", ["-p", pid], {\n  encoding: "utf8", // timeout: later\n});',
            # The deep review of #5039: a comment line of its own, also at
            # the start of the line, and a timeout only inside a string.
            'execFileSync("ps", ["-p", pid], {\n  encoding: "utf8",\n// timeout: 10_000\n});',
            'execFileSync("ps", ["-p", pid], {\n  // timeout: 10_000 (later)\n  encoding: "utf8",\n});',
            'execFileSync("ps", ["-o", "timeout: 5", "-p", pid], { encoding: "utf8" });',
            # The deep review of #5042, FOLLOW-UP 4: a timeout in a block
            # comment, and zero in any form.
            'execFileSync("ps", ["-p", "1"], { /* timeout: 10_000 */ encoding: "utf8" });',
            'execFileSync("ps", ["-p", "1"], {\n  /*\n   * timeout: 10_000\n   */\n  encoding: "utf8",\n});',
            'execFileSync("ps", ["-p", "1"], { timeout: 0_0_0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0x0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0X0_0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0o0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0b0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0.0 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0e3 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0_000 // comment\n});',
            # FOLLOW-UP 1: a process tool in a shell's command string.
            'spawnSync("sh", ["-c", `lsof -ti tcp:${port} | xargs kill 2>/dev/null`], { stdio: "ignore" });',
            'execFileSync("bash", ["-c", "ps -p 1"], { encoding: "utf8" });',
            "spawnSync('/bin/zsh', ['-c', 'kill $(pgrep -f marker)']);",
            'Bun.spawnSync(["sh", "-c", "cat list | /usr/sbin/lsof -p 1"]);',
            'execSync("cat list | lsof -p 1", { encoding: "utf8" });',
            'execSync(`ps -o stat= -p ${pid}`);',
        ]
        for text in found:
            with self.subTest(text=text):
                self.assertEqual(1, len(ps_calls_without_a_deadline(text + "\n")))
        clean = [
            "execFileSync('ps', ['-M'], { encoding: 'utf8', timeout: 10_000 });",
            'Bun.spawnSync(["ps", "-o", "stat="], { timeout: 10_000 });',
            'spawnSync("ps", ["-p", "1"], { timeout: PS_TIMEOUT_MS });',
            'execFileSync("ps", ["-p", "1"], { timeout: 100 });',
            'Bun.spawnSync(["git", "status"]);',
            'spawnSync("/usr/bin/pgrep", ["-f", marker], { timeout: 10_000 });',
            'spawnSync("/usr/bin/pstree", ["-p", "1"]);',
            # The deep review of #5039: a parenthesis inside a string, of
            # each kind of quote, does not end the call early.
            'execFileSync("pgrep", ["-f", "a)"], { timeout: 1000 });',
            "execFileSync('pgrep', ['-f', 'a)'], { timeout: 1000 });",
            'execFileSync("pgrep", ["-f", `${name})`], { timeout: 1000 });',
            'execFileSync("pgrep", ["-f", "a\\")"], { timeout: 1000 });',
            'execFileSync("pgrep", ["-f", "http://x)"], { timeout: 1000 });',
            # The deep review of #5042, FOLLOW-UP 4: a call that is only in
            # a comment, numbers that are not zero, a regex literal with a
            # quote, and a template inside a template.
            '// execFileSync("ps", ["-p", "1"], { encoding: "utf8" });',
            '  // const out = execFileSync("lsof", ["-p", "1"]);',
            '/* execFileSync("ps", ["-p", "1"]); */',
            '/**\n * Bun.spawnSync(["pgrep", "-f", x]) once read this.\n */',
            'const a = 1; // then execFileSync("ps", ["-p", "1"])',
            'execFileSync("ps", ["-p", "1"], { timeout: 0x10 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 1_000 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0.5 });',
            'execFileSync("ps", ["-p", "1"], { timeout: 0 + LIMIT });',
            'execFileSync("ps", ["-p", s.replace(/"/g, "")], { timeout: 10_000 });',
            'execFileSync("pgrep", ["-f", `${`a)`})`], { timeout: 1000 });',
            # FOLLOW-UP 1: shell commands with a deadline, or with no tool.
            'spawnSync("sh", ["-c", `lsof -ti tcp:${port} | xargs kill`], { stdio: "ignore", timeout: 10_000 });',
            'execFileSync("bash", ["-c", "git status"], { encoding: "utf8" });',
            'spawnSync("sh", ["-c", "curl -s https://example.com/psql"]);',
            'execSync("git log -1", { encoding: "utf8" });',
            # The #5163 gate: a value that goes on to the next line, and
            # void in a choice, give a deadline.
            'execFileSync("ps", ["-p", "1"], {\n  timeout: null\n    ?? 500,\n});',
            'execFileSync("ps", ["-p", "1"], {\n  timeout: (0)\n    || 500,\n});',
            'execFileSync("ps", ["-p", "1"], {\n  timeout: +\n    LIMIT,\n});',
            'execFileSync("ps", ["-p", "1"], {\n  timeout: undefined\n    ?? 500\n});',
            'execFileSync("ps", ["-p", "1"], { timeout: void 0 || 500 });',
            'execFileSync("ps", ["-p", "1"], { timeout: void 0 ?? 500 });',
            'execFileSync("ps", ["-p", "1"], { timeout: void 0 ? 0 : 500 });',
        ]
        for text in clean:
            with self.subTest(text=text):
                self.assertEqual([], ps_calls_without_a_deadline(text + "\n"))

    def test_the_scan_refuses_every_value_that_gives_no_deadline(self) -> None:
        # The #5132 gate: -0, +0, undefined and null passed as a deadline, and
        # Node then runs the call with none.
        for value in ("-0", "+0", "- 0", "+ 0", "(0)", "-(0)", "( - 0 )", "((0))", "-0x0", "+0.0", "-0_000",
                      "undefined", "null", "(null)", "void 0", "void(0)", "void LIMIT", "void (a || b)", "void\n  0",
                      # The deep review of #5163: Bun.spawnSync runs these with no
                      # deadline, and Node refuses each of them.
                      "NaN", "-NaN", "+NaN", "(NaN)", "Infinity", "+Infinity", "(Infinity)", "-Infinity", "-(Infinity)",
                      "Number.NaN", "Number.POSITIVE_INFINITY", "-Number.NEGATIVE_INFINITY", "0e0_0", "-0E0_0", "0.0e1_0"):
            with self.subTest(value=value, form="one line"):
                self.assertEqual(1, len(ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n')))
            with self.subTest(value=value, form="lines of their own"):
                self.assertEqual(1, len(ps_calls_without_a_deadline(f'spawnSync("pgrep", ["-f", x], {{\n  encoding: "utf8",\n  timeout: {value},\n}});\n')))
        # Look-alikes that hold a deadline, or a value the scan does not work out.
        for value in ("-LIMIT", "+LIMIT", "(LIMIT)", "nullTimeout", "undefinedish", "voidish", "void0", "0.5", "-1", "(0) + LIMIT",
                      "f(0)", "options.timeout", "ms ?? 10_000", "10_000", "NaNish", "InfinityMs", "Number.MAX_SAFE_INTEGER",
                      "Number.NaN_LIMIT", "1e0_3"):
            with self.subTest(value=value):
                self.assertEqual([], ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n'))

    def test_optional_chaining_after_void_is_no_choice(self) -> None:
        # The deep review of #5181, BLOCKING 3: the `?` of `?.` was read as a
        # choice, so `void opts?.timeout` passed as a deadline. Node and Bun
        # run each of the first four with none, and each of the last three
        # with a deadline of 500 ms.
        for value in ("void opts?.timeout", "void fn?.()", "void opts?.a?.b", "void (opts?.timeout ?? 500)"):
            with self.subTest(value=value):
                self.assertEqual(1, len(ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n')))
        for value in ("void x ?.5 : 500", "void x ? .5 : 500", "void opts?.timeout ?? 500"):
            with self.subTest(value=value):
                self.assertEqual([], ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n'))

    def test_a_regex_in_a_shell_template_does_not_end_it(self) -> None:
        # The deep review of #5181, BLOCKING 4: the shell check read the
        # template with a second reader that knew no regex literals, so the
        # `}` of /}/ ended the `${`, and the backtick after it the template.
        # It now reads where masks() says each string ends.
        for text in (
            'spawnSync("sh", ["-c", `echo ${x.replace(/}/g, `a`)} | lsof -ti tcp:80`]);',
            'spawnSync("sh", ["-c", `echo ${x.match(/`/)} | ps -p 1`]);',
            'execSync(`echo ${a.split(/["\']/).join(`-`)} && pgrep -f fx`);',
            'spawnSync("sh", ["-c", `echo ${/* } ` */ x} | lsof -ti tcp:80`]);',
        ):
            with self.subTest(text=text):
                self.assertEqual(1, len(ps_calls_without_a_deadline(text + "\n")))
        self.assertEqual([], ps_calls_without_a_deadline('spawnSync("sh", ["-c", `echo ${x.replace(/}/g, `a`)} | lsof -ti tcp:80`], { timeout: 10_000 });\n'))
        # A regex in the template after the tool does not hide it either.
        self.assertEqual(1, len(ps_calls_without_a_deadline('execSync(`ps -p ${pid.replace(/`/g, "")}`);\n')))

    def test_a_value_that_is_no_number_never_ends_the_scan(self) -> None:
        # The deep review of #5163: NUMBER took a radix prefix with only
        # underscores, so int("0x", 0) raised ValueError and ended the scan.
        # Such a text is no number literal; it counts as an expression.
        for value in ("0x_", "-0x_", "0b_", "0o_", "(0b_)", "0X__", "0x_n", "+(0o_)", "0e_", "0b1__0"):
            with self.subTest(value=value):
                self.assertEqual([], ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n'))
        import random

        # Values built from a number's parts, so the odd forms come up often.
        chooser = random.Random(5163)
        for _ in range(20_000):
            body = "".join(chooser.choice("01_eE+-.n") for _ in range(chooser.randint(0, 5)))
            value = chooser.choice(("", "-", "+", "(", "- (")) + chooser.choice(("0x", "0X", "0o", "0b", "0", "1", ".", "")) + body
            with self.subTest(value=value):
                gives_no_deadline(value)

    def test_file_text_never_ends_the_scan(self) -> None:
        # The #5309 gate: a string that the file ends in, after a final
        # backslash, made the old string_end step past the end, and shell_command
        # raised IndexError.
        for text in ('spawnSync("sh","-c","\\', 'execSync(`\\', 'spawnSync("sh", ["-c", `${"\\', "execSync('\\", 'spawnSync("sh","-c",`a ${`b\\'):
            with self.subTest(text=text):
                ps_calls_without_a_deadline(text)
        # Hostile file text built from the scan's own tokens.
        import random

        parts = ("spawnSync(", "execSync(", "Bun.spawnSync([", '"sh"', '"-c"', '"ps"', "`", "${", "}", '"', "'", "\\", "/", "/*", "*/", "//", "\n", ",", "(", ")", "[", "]", "{", "timeout:", "0", "ps -p 1", " ")
        chooser = random.Random(5309)
        for _ in range(20_000):
            text = "".join(chooser.choice(parts) for _ in range(chooser.randint(1, 12)))
            with self.subTest(text=text):
                ps_calls_without_a_deadline(text)

    def test_every_helper_in_the_scan_has_a_caller(self) -> None:
        # The deep review of #5163: masked() was left with no caller after
        # the scan began to call masks() itself.
        import ast

        tree = ast.parse(pathlib.Path(__file__).read_text(encoding="utf-8"))
        helpers = {node.name for node in tree.body if isinstance(node, ast.FunctionDef)}
        called = {node.func.id for node in ast.walk(tree) if isinstance(node, ast.Call) and isinstance(node.func, ast.Name)}
        self.assertEqual(set(), helpers - called)

    def test_and_after_void_is_no_choice(self) -> None:
        # The deep review of #5319, FOLLOW-UP 1: `void` binds tighter than
        # `&&`, so `void 0 && 500` is undefined, and Node and Bun run the
        # call with no deadline; it passed as a choice. With `||` or `??`
        # after it, the value can be a deadline (1000 and 500 ms in both).
        for value in ("void 0 && 500", "void opts?.x && 500", "void arr?.[0]", "void a && b && 500"):
            with self.subTest(value=value):
                self.assertEqual(1, len(ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n')))
        for value in ("void 0 && 500 || 1000", "void 0 ?? 500", "void 0 || 500", "void 0 && 500 ? 1 : 500"):
            with self.subTest(value=value):
                self.assertEqual([], ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n'))

    def test_deep_nesting_reads_in_one_pass(self) -> None:
        # The deep review of #5319, FOLLOW-UP 4: each template nested in a
        # `${ }` took three Python calls, so about 800 levels raised
        # RecursionError, and a string holding many shell calls was read once
        # for each of them, in time that grew with the square of their count.
        import time

        for name, text in (
            ("templates as code", "execSync(`${ " * 20_000 + "\n"),
            ("shell calls in a string", 'const s = "' + "execSync(`${ " * 20_000 + '";\n'),
            ("closed templates as code", "execSync(" + "`${" * 20_000 + "1" + "}`" * 20_000 + ");\n"),
        ):
            with self.subTest(case=name):
                started = time.perf_counter()
                self.assertEqual([], ps_calls_without_a_deadline(text))
                self.assertLess(time.perf_counter() - started, 1.0)
        # The tool at the end of a deep shell template is still found.
        deep = 'execSync(`' + "${`" * 3_000 + "x" + "`}" * 3_000 + ' | ps -p 1`);\n'
        self.assertEqual(1, len(ps_calls_without_a_deadline(deep)))
        code, bare, ends = masks(deep)
        self.assertEqual((len(deep), len(deep)), (len(code), len(bare)))
        self.assertEqual(3_001, len(ends))

    def test_nested_closed_calls_and_comments_in_strings_read_in_linear_time(self) -> None:
        # The deep review of #5382, FOLLOW-UP 1: deeply nested closed calls
        # each have their own end, and each text was searched again (4,000
        # took 4.1 s); and an unclosed comment in a template inside a string
        # ran to the end of the file, and each shell call there read it again
        # and built its masks (2,000 took 3.8 s).
        import time

        n = 20_000
        for name, text, found in (
            ("closed nested calls", "execSync(`${" * n + "1" + "}`)" * n, 0),
            ("a /* comment in a string", "const s = '" + "execSync(`${ /* " * n + "';\n", 0),
            ("a // comment in a string", "const s = '" + "execSync(`${ // " * n + "';\n", 0),
        ):
            with self.subTest(case=name):
                started = time.perf_counter()
                self.assertEqual(found, len(ps_calls_without_a_deadline(text)))
                self.assertLess(time.perf_counter() - started, 2.0)
        # Each of many nested calls that run ps is still found.
        self.assertEqual(200, len(ps_calls_without_a_deadline("execSync(`${" * 200 + "`ps -p 1`" + "}`)" * 200)))

    def test_the_tool_search_reads_each_kind_of_place(self) -> None:
        # shells_naming_a_tool finds a tool in the middle of a command, at its
        # start, and at its end, as SHELL_TOOL does in the command alone.
        for command, found in (
            ("echo; ps -p 1", True), ("ps", True), ("echo ps", True), ("/usr/bin/pgrep fx", True),
            ("echo /bin/lsof", True), ("echo xps", False), ("echo ps2", False), ("echo $ps", False),
            ("echo ps/x", False), ("a|lsof", True), ("(ps)", True), ("echo {ps", False),
        ):
            for quote in ('"', "'", "`"):
                text = f"execSync({quote}{command}{quote});\n"
                with self.subTest(command=command, quote=quote):
                    self.assertEqual(1 if found else 0, len(ps_calls_without_a_deadline(text)))
                    self.assertEqual(found, SHELL_TOOL.search(command) is not None)

    def test_deep_parentheses_take_one_pass(self) -> None:
        # The #5163 gate: each `(` taken off read the whole value again, so
        # thousands of them took a time that grew with the square of the
        # depth.
        import time

        value = "(" * 4000 + "0" + ")" * 4000
        started = time.perf_counter()
        found = ps_calls_without_a_deadline(f'execFileSync("ps", ["-p", "1"], {{ timeout: {value} }});\n')
        self.assertEqual(1, len(found))
        self.assertLess(time.perf_counter() - started, 0.1)

    def test_a_shell_template_with_a_nested_template_is_read_whole(self) -> None:
        # The deep review of #5132: shell_command ended the `sh -c` template
        # at the backtick of a template inside `${...}`, so the lsof after it
        # was not seen.
        for text in (
            'spawnSync("sh", ["-c", `echo ${`hi`} | lsof -ti tcp:80`]);',
            'spawnSync("sh", ["-c", `echo ${a ? `x` : "y"} | ps -p 1`]);',
            'execSync(`echo ${`a ${`b`}`} && pgrep -f fx`);',
            'spawnSync("bash", ["-c", `echo ${ {a: 1}.a } | lsof -ti tcp:80`]);',
        ):
            with self.subTest(text=text):
                self.assertEqual(1, len(ps_calls_without_a_deadline(text + "\n")))
        self.assertEqual([], ps_calls_without_a_deadline('spawnSync("sh", ["-c", `echo ${`hi`} | lsof -ti tcp:80`], { timeout: 10_000 });\n'))

    def test_a_call_after_strings_comments_and_regex_literals_is_still_found(self) -> None:
        # The masking must not swallow code: a string, a block comment, a
        # regex literal and a nested template before a call leave it seen.
        text = "\n".join([
            'const glob = "src/**/*.ts";',
            "/* one */ const re = /[/]\"'`/g;",
            "const t = `a ${`b ${c}`} d`;",
            "const ratio = a / b / c;",
            'execFileSync("ps", ["-p", "1"], { encoding: "utf8" });',
        ])
        self.assertEqual(['execFileSync("ps", ["-p", "1"], { encoding: "utf8" });'], ps_calls_without_a_deadline(text + "\n"))


if __name__ == "__main__":
    unittest.main()
