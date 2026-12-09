#!/usr/bin/env python3
"""The process tools that the benchmark scripts run, `ps`, `lsof` and `pgrep`,
have a deadline (RULES.md R2.3), so one that hangs cannot hang the benchmark
(the deep reviews of #5025 and #5038).

This is a text scan of the .ts, .mjs and .js scripts. It checks a call to
execFileSync, execSync or spawnSync whose first argument is the tool's name in
quotes, and it finds the `timeout:` option up to the call's closing
parenthesis, also over several lines. It does not see a command in a variable
or a template string, a path such as /bin/ps, or Bun.spawnSync."""

import pathlib
import re
import unittest


BENCHMARKS = pathlib.Path(__file__).resolve().parent
SCRIPT_SUFFIXES = (".ts", ".mjs", ".js")
TOOLS = ("ps", "lsof", "pgrep")
CALL_START = re.compile(r"\b(?:execFileSync|execSync|spawnSync)\(\s*[\"'](" + "|".join(TOOLS) + r")[\"']")


def call_text(text: str, start: int) -> str:
    """The call that opens at `text[start]`, up to its closing parenthesis."""
    depth = 0
    for index in range(start, len(text)):
        if text[index] == "(":
            depth += 1
        elif text[index] == ")":
            depth -= 1
            if depth == 0:
                return text[start : index + 1]
    return text[start:]


def ps_calls_without_a_deadline(text: str) -> list[str]:
    """The first line of each call in `text` that runs a process tool with no
    `timeout` option."""
    missing = []
    for match in CALL_START.finditer(text):
        call = call_text(text, match.end() - len(match.group(0)) + match.group(0).index("("))
        if not re.search(r"\btimeout\s*:", call):
            missing.append(text[match.start() :].splitlines()[0].strip())
    return missing


class PsDeadlineTests(unittest.TestCase):
    def test_every_benchmark_ps_call_has_a_deadline(self) -> None:
        missing = []
        for path in sorted(BENCHMARKS.rglob("*")):
            if path.suffix in SCRIPT_SUFFIXES and path.is_file() and "node_modules" not in path.parts:
                for line in ps_calls_without_a_deadline(path.read_text(encoding="utf-8")):
                    missing.append(f"{path.relative_to(BENCHMARKS)}: {line}")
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


if __name__ == "__main__":
    unittest.main()
