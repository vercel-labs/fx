"""Checks for FXC-3924: each ACP v1 message type encodes and decodes the same.

Runs the protocol module's tests (ZIG_TEST) and requires every one of them to
pass, with the two tests that TESTS names among them: every
schema message has a type, and every sample of every message decodes and
encodes back to the same bytes, twice. A tree without those tests fails, so
this check fails before src/protocol/acp/ exists.
"""

from __future__ import annotations

import pathlib
import re
import subprocess
import unittest

# The two tests in src/protocol/acp/acp.zig that this check needs.
TESTS = (
    "every message in the ACP v1 schema has a type with the schema's method and side",
    "every ACP v1 message sample decodes and encodes back to the same bytes",
)
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
ZIG_TEST = ["zig", "test", "src/protocol/protocol.zig"]
# A line Zig's test runner writes for each test that passed.
PASSED = re.compile(r"^\d+/\d+ (?P<name>.+?)\.\.\.OK$", re.MULTILINE)


def passed_tests(output: str) -> set[str]:
    return {match.group("name") for match in PASSED.finditer(output)}


def missing(passed: set[str]) -> list[str]:
    return [name for name in TESTS if not any(test.endswith(f".test.{name}") for test in passed)]


class RoundTripTests(unittest.TestCase):
    def test_every_message_type_encodes_and_decodes_the_same(self) -> None:
        done = subprocess.run(ZIG_TEST, cwd=REPO_ROOT, capture_output=True, text=True, errors="replace", check=False)
        output = done.stdout + done.stderr
        self.assertEqual(0, done.returncode, output[-4000:])
        self.assertEqual([], missing(passed_tests(output)), output[-4000:])


class ParserTests(unittest.TestCase):
    def test_only_tests_that_passed_count(self) -> None:
        output = (
            f"1/3 acp.acp.test.{TESTS[0]}...OK\n"
            f"2/3 acp.acp.test.{TESTS[1]}...FAIL (TestExpectedEqual)\n"
            "3/3 jsonrpc_codec.test.writeId handles all id types...OK\n"
        )
        self.assertEqual([TESTS[1]], missing(passed_tests(output)))

    def test_a_test_of_another_name_does_not_count(self) -> None:
        output = f"1/2 acp.acp.test.{TESTS[0]} again...OK\n2/2 acp.acp.test.x {TESTS[1]}...OK\n"
        self.assertEqual(list(TESTS), missing(passed_tests(output)))


if __name__ == "__main__":
    unittest.main()
