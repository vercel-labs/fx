"""Checks how scripts/zig_facts.py builds its tool and which build it runs.

CI saves Zig's global cache and restores it on other runners, so the tool
in it must run on any CPU of its architecture, and a build made with other
options must never be run.
"""

from __future__ import annotations

import hashlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from scripts import zig_facts

VERSION = "0.17.1"


class ToolBuildTests(unittest.TestCase):
    def setUp(self) -> None:
        zig_facts._tool = None
        self.addCleanup(setattr, zig_facts, "_tool", None)
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.cache = Path(scratch.name) / "zig-cache"
        self.commands: list[list[str]] = []

    def fake_zig(self, command: list[str], seconds: int, **options: object) -> subprocess.CompletedProcess[bytes]:
        self.commands.append(command)
        if command[1] == "env":
            output = f'.{{\n    .global_cache_dir = "{self.cache}",\n    .version = "{VERSION}",\n}}\n'
            return subprocess.CompletedProcess(command, 0, output.encode("utf-8"), b"")
        emit = next(arg for arg in command if arg.startswith("-femit-bin="))
        Path(emit.removeprefix("-femit-bin=")).write_bytes(b"built")
        return subprocess.CompletedProcess(command, 0, b"", b"")

    def tool(self) -> Path:
        with mock.patch.object(zig_facts.shutil, "which", return_value="/z/zig"), mock.patch.object(zig_facts, "zig_run", self.fake_zig):
            return zig_facts.tool()

    def builds(self) -> list[list[str]]:
        return [command for command in self.commands if command[1] == "build-exe"]

    def test_the_tool_is_built_for_the_baseline_cpu(self) -> None:
        # CI's Checks and models job restored a tool built on a runner with
        # newer CPU features, and the compactor check died with status -4.
        self.tool()
        [build] = self.builds()
        self.assertIn("-mcpu=baseline", build)
        self.assertEqual(["-O", "ReleaseSafe"], build[2:4])

    def test_a_tool_built_with_other_options_is_not_run(self) -> None:
        # The key of a build for the building machine's CPU, as main made
        # it before: the source and the Zig version only.
        old_key = hashlib.sha256(zig_facts.SOURCE.read_bytes() + b"\0" + VERSION.encode("utf-8")).hexdigest()[:16]
        old = self.cache / "fx-zig-facts" / old_key / "zig_facts"
        old.parent.mkdir(parents=True)
        old.write_bytes(b"native")
        tool = self.tool()
        self.assertNotEqual(old, tool)
        self.assertEqual(1, len(self.builds()))
        self.assertEqual(b"built", tool.read_bytes())

    def test_a_built_tool_is_run_again_without_a_build(self) -> None:
        first = self.tool()
        zig_facts._tool = None
        self.assertEqual(first, self.tool())
        self.assertEqual(1, len(self.builds()))


if __name__ == "__main__":
    unittest.main()
