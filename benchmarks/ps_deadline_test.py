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
of strings and regex literals, and it wants a `timeout:` that is not zero in
any form (0, 0_000, 0x0, 0.0). A call that is only in a comment is no call.
It does not see a command in a variable, or an options object in a
variable."""

import pathlib
import re
import unittest


BENCHMARKS = pathlib.Path(__file__).resolve().parent
ROOTS = (BENCHMARKS, BENCHMARKS.parent / "tests")
SCRIPT_SUFFIXES = (".ts", ".mjs", ".js")
TOOLS = ("ps", "lsof", "pgrep")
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
# The tool's name as a word of a shell command.
SHELL_TOOL = re.compile(r"(?:^|[\s|;&(`])(?:/[\w./-]*/)?(?:" + "|".join(TOOLS) + r")(?=[\s;|&)`]|$)")
TIMEOUT = re.compile(r"\btimeout\s*:\s*([^,})\n]+)")
NUMBER = re.compile(r"(?:0[xX][0-9a-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+|\d[\d_]*(?:\.[\d_]*)?(?:[eE][+-]?\d+)?|\.\d[\d_]*(?:[eE][+-]?\d+)?)n?")
# A `/` after one of these starts a regex literal, not a division.
REGEX_BEFORE = set("(,=:[!&|?{};+-*%<>~^")


def masked(text: str, strings: bool) -> str:
    """`text` with each // and /* */ comment turned to spaces and, when
    `strings`, also the text inside each quoted string, template string and
    regex literal; the quotes stay, and so does the code in a template's
    `${ }`. Newlines stay, so the result lines up with `text`."""
    out = list(text)
    size = len(text)

    def blank(start: int, end: int) -> None:
        for index in range(start, min(end, size)):
            if out[index] != "\n":
                out[index] = " "

    def string_end(start: int, quote: str) -> int:
        # ' and " strings end at their quote or at the end of the line.
        index = start
        while index < size and text[index] != quote and text[index] != "\n":
            index += 2 if text[index] == "\\" else 1
        return index

    def regex_end(start: int) -> int:
        index = start
        in_class = False
        while index < size and text[index] != "\n":
            char = text[index]
            if char == "\\":
                index += 2
                continue
            if char == "[":
                in_class = True
            elif char == "]":
                in_class = False
            elif char == "/" and not in_class:
                return index
            index += 1
        return index

    def code(index: int, nested: bool) -> int:
        # Reads code from `index`; inside a template's `${`, up to its `}`.
        depth = 0
        last = ""
        while index < size:
            char = text[index]
            if text.startswith("//", index):
                end = text.find("\n", index)
                end = size if end < 0 else end
                blank(index, end)
                index = end
                continue
            if text.startswith("/*", index):
                end = text.find("*/", index + 2)
                end = size if end < 0 else end + 2
                blank(index, end)
                index = end
                continue
            if char in "'\"":
                end = string_end(index + 1, char)
                if strings:
                    blank(index + 1, end)
                index = end + 1
                last = char
                continue
            if char == "`":
                index = template(index + 1)
                last = char
                continue
            if char == "/" and (last == "" or last in REGEX_BEFORE):
                end = regex_end(index + 1)
                if strings:
                    blank(index + 1, end)
                index = end + 1
                last = "/"
                continue
            if nested and char == "{":
                depth += 1
            elif nested and char == "}":
                if depth == 0:
                    return index + 1
                depth -= 1
            if not char.isspace():
                last = char
            index += 1
        return size

    def template(index: int) -> int:
        start = index
        while index < size:
            if text[index] == "\\":
                index += 2
                continue
            if text[index] == "`":
                if strings:
                    blank(start, index)
                return index + 1
            if text.startswith("${", index):
                if strings:
                    blank(start, index)
                index = code(index + 2, True)
                start = index
                continue
            index += 1
        if strings:
            blank(start, size)
        return size

    code(0, False)
    return "".join(out)


def call_text(code: str, start: int) -> str:
    """The code of the call that opens at `code[start]`, up to its closing
    parenthesis. `code` is masked(text, strings=True), so a parenthesis or a
    `timeout:` in a string or a comment is not there."""
    depth = 0
    for index in range(start, len(code)):
        if code[index] == "(":
            depth += 1
        elif code[index] == ")":
            depth -= 1
            if depth == 0:
                return code[start : index + 1]
    return code[start:]


def is_zero(value: str) -> bool:
    """Whether `value`, a timeout's value, is a number literal that is zero,
    in any form. A name or an expression is not."""
    value = value.strip()
    if not NUMBER.fullmatch(value):
        return False
    digits = value.removesuffix("n").replace("_", "")
    if re.match(r"0[xXoObB]", digits):
        return int(digits, 0) == 0
    return float(digits) == 0


def has_deadline(call: str) -> bool:
    return any(not is_zero(match.group(1)) for match in TIMEOUT.finditer(call))


def shell_command(text: str, start: int) -> str:
    """The text of the string that opens at `text[start]`."""
    quote = text[start]
    index = start + 1
    while index < len(text) and text[index] != quote and (quote == "`" or text[index] != "\n"):
        index += 2 if text[index] == "\\" else 1
    return text[start + 1 : index]


def ps_calls_without_a_deadline(text: str) -> list[str]:
    """The first line of each call in `text` that runs a process tool with no
    `timeout` option."""
    code = masked(text, strings=False)
    bare = masked(text, strings=True)
    starts = [match.start() for match in CALL_START.finditer(code)]
    for match in SHELL_START.finditer(code):
        if SHELL_TOOL.search(shell_command(code, match.end())):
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
        ]
        for text in clean:
            with self.subTest(text=text):
                self.assertEqual([], ps_calls_without_a_deadline(text + "\n"))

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
