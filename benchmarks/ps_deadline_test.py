#!/usr/bin/env python3
"""Every `ps` that a benchmark script runs has a deadline (RULES.md R2.3), so
a `ps` that hangs cannot hang the benchmark (the deep review of #5025)."""

import pathlib
import re
import unittest


BENCHMARKS = pathlib.Path(__file__).resolve().parent
SCRIPT_SUFFIXES = (".ts", ".mjs", ".js")
# execFileSync("ps", [...], { ... }) or spawnSync("ps", ...), on one line.
PS_CALL = re.compile(r"\b(?:execFileSync|execSync|spawnSync)\(\s*[\"']ps[\"'][^\n]*")


def ps_calls_without_a_deadline(text: str) -> list[str]:
    """The lines of `text` that run `ps` with no `timeout` option."""
    return [match.group(0).strip() for match in PS_CALL.finditer(text) if "timeout:" not in match.group(0)]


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
        self.assertEqual([], ps_calls_without_a_deadline('execFileSync("lsof", ["-p", "1"], { encoding: "utf8" });\n'))


if __name__ == "__main__":
    unittest.main()
