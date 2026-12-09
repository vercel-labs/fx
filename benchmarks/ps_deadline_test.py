#!/usr/bin/env python3
"""The process tools that the benchmark and test scripts run, `ps`, `lsof`
and `pgrep`, have a deadline (RULES.md R2.3), so one that hangs cannot hang a
benchmark or a test (the deep reviews of #5025, #5038 and #5039). A sync call
that hangs also stops Bun's own test timeout.

This is a text scan of the .ts, .mjs and .js files under benchmarks/ and
tests/. It checks a call to execFileSync, execSync or spawnSync whose first
argument is the tool's name or path (such as /usr/bin/pgrep) in quotes, or a
shell command that starts with it,
and Bun.spawnSync whose command array
starts with it. It reads the call up to its closing parenthesis, also over
several lines, without // comments and the text of quoted strings, and it
wants a `timeout:` that is not 0.
It does not see a command in a variable or a template string, or an
options object in a variable."""

import pathlib
import re
import unittest


BENCHMARKS = pathlib.Path(__file__).resolve().parent
ROOTS = (BENCHMARKS, BENCHMARKS.parent / "tests")
SCRIPT_SUFFIXES = (".ts", ".mjs", ".js")
TOOLS = ("ps", "lsof", "pgrep")
# The tool's name in quotes, or the start of a shell command (execSync).
TOOL = r"[\"'](?:/[\w./-]*/)?(?:" + "|".join(TOOLS) + r")(?=[\"'\s])"
CALL_START = re.compile(r"\b(?:Bun\.spawnSync\(\s*\[\s*" + TOOL + r"|(?<!Bun\.)(?:execFileSync|execSync|spawnSync)\(\s*" + TOOL + ")")
# A `timeout` option whose value is not 0 (0 turns the deadline off).
DEADLINE = re.compile(r"\btimeout\s*:\s*(?!0\b|0[_.]?0*\s*[,}\n])\S")


def call_text(text: str, start: int) -> str:
    """The code of the call that opens at `text[start]`, up to its closing
    parenthesis. A parenthesis in a quoted string (', " or `) or in a //
    comment does not count, and the result keeps neither a comment nor the
    text inside quotes, so a `timeout:` there is not a deadline."""
    code = []
    depth = 0
    index = start
    while index < len(text):
        char = text[index]
        if char in "'\"`":
            end = index + 1
            while end < len(text) and text[end] != char and not (char != "`" and text[end] == "\n"):
                end += 2 if text[end] == "\\" else 1
            code.append(char + char)
            index = end + 1
            continue
        if text.startswith("//", index):
            end = text.find("\n", index)
            index = len(text) if end < 0 else end
            continue
        code.append(char)
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                break
        index += 1
    return "".join(code)


def ps_calls_without_a_deadline(text: str) -> list[str]:
    """The first line of each call in `text` that runs a process tool with no
    `timeout` option."""
    missing = []
    for match in CALL_START.finditer(text):
        code = call_text(text, match.start() + match.group(0).index("("))
        if not DEADLINE.search(code):
            missing.append(text[match.start() :].splitlines()[0].strip())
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
        ]
        for text in clean:
            with self.subTest(text=text):
                self.assertEqual([], ps_calls_without_a_deadline(text + "\n"))


if __name__ == "__main__":
    unittest.main()
