"""Pins how tests/tla/auth/check.sh reads Design A's TLC coverage counts.

A fake java stands in for TLC and prints a chosen log, so each test runs the
real check.sh on LoginRoutes-design-a without a model check.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
CHECK = ROOT / "tests" / "tla" / "auth" / "check.sh"
SPEC = ROOT / "tests" / "tla" / "auth" / "LoginRoutes.tla"

FAKE_JAVA = """#!/bin/sh
[ "$1" = -version ] && exit 0
cat "$FAKE_TLC_LOG"
"""

PASSED = "Model checking completed. No error has been found.\n"


def init_body_line() -> int:
    """Returns the first line of Init's body, a line with no coverage note."""
    lines = SPEC.read_text().splitlines()
    return lines.index("Init ==") + 2


def release_body_line() -> int:
    """Returns Release's first line that sets a variable, below a two-line coverage note."""
    lines = SPEC.read_text().splitlines()
    head = lines.index("Release(k, v, next) ==")
    if not lines[head - 2].startswith("\\* coverage:"):
        raise ValueError("Release lost its two-line coverage note")
    return next(i for i in range(head, len(lines)) if "lock' =" in lines[i]) + 1


COVERAGE_HEADER = "The coverage statistics at 2026-12-14 12:00:00\n"


def coverage_block(line: int, count: int) -> str:
    return (
        COVERAGE_HEADER
        + f"  line {line}, col 5 to line {line}, col 40 of module LoginRoutes: {count}\n"
    )


class LoginRoutesCoverageTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        java_home = self.root / "jdk"
        (java_home / "bin").mkdir(parents=True)
        java = java_home / "bin" / "java"
        java.write_text(FAKE_JAVA)
        java.chmod(0o755)
        jar = self.root / "tla2tools.jar"
        jar.write_text("")
        self.tlc_log = self.root / "tlc.log"
        self.env = {
            **os.environ,
            "JAVA_HOME": str(java_home),
            "TLA2TOOLS_JAR": str(jar),
            "FAKE_TLC_LOG": str(self.tlc_log),
            "TMPDIR": str(self.root),
        }

    def tearDown(self) -> None:
        self.temp.cleanup()

    def check(self, tlc_output: str) -> subprocess.CompletedProcess[str]:
        self.tlc_log.write_text(tlc_output)
        return subprocess.run(
            ["sh", str(CHECK), "LoginRoutes-design-a"],
            env=self.env, capture_output=True, text=True,
        )

    def test_a_run_whose_log_has_no_coverage_statistics_fails(self) -> None:
        result = self.check(PASSED)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("ok    LoginRoutes-design-a: no error", result.stdout)
        self.assertIn(
            "FAIL  LoginRoutes-design-a: TLC printed no coverage statistics",
            result.stdout,
        )

    def test_a_run_that_reaches_every_line_passes(self) -> None:
        result = self.check(coverage_block(init_body_line(), 3) + PASSED)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("FAIL", result.stdout)

    def test_an_unreached_line_without_a_coverage_note_fails(self) -> None:
        line = init_body_line()
        result = self.check(coverage_block(line, 0) + PASSED)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(
            f"FAIL  LoginRoutes-design-a: no behavior reaches LoginRoutes.tla line {line}:",
            result.stdout,
        )

    def test_only_the_last_coverage_block_counts(self) -> None:
        line = init_body_line()
        result = self.check(coverage_block(line, 0) + coverage_block(line, 7) + PASSED)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def assert_no_counts_fails(self, tlc_output: str) -> None:
        result = self.check(tlc_output)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(
            "FAIL  LoginRoutes-design-a: TLC printed no coverage statistics",
            result.stdout,
        )

    def test_a_coverage_header_with_no_counts_fails(self) -> None:
        self.assert_no_counts_fails(COVERAGE_HEADER + "End of statistics.\n" + PASSED)

    def test_counts_in_a_form_the_check_cannot_read_fail(self) -> None:
        line = init_body_line()
        self.assert_no_counts_fails(
            COVERAGE_HEADER
            + f"  line {line}, col 5 to line {line}, col 40 of module LoginRoutes: 0:0\n"
            + PASSED
        )

    def test_a_last_coverage_block_with_no_counts_fails(self) -> None:
        self.assert_no_counts_fails(
            coverage_block(init_body_line(), 3) + COVERAGE_HEADER + PASSED
        )

    def test_a_coverage_note_above_the_definition_excuses_its_lines(self) -> None:
        result = self.check(coverage_block(release_body_line(), 0) + PASSED)
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("FAIL", result.stdout)


if __name__ == "__main__":
    unittest.main()
