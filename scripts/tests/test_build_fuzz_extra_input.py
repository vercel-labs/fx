"""Runs build.zig's refusals of -Dfuzz-extra-input (FXC-4297).

scripts/tests/test_fuzz_nightly.py runs scripts/fuzz_nightly.py against a
fake `zig build`, so these tests run the real one. `zig build -l` runs
build.zig and lists its steps without building any of them, so a case takes
about a second once Zig has compiled the build script.
"""

from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import zig_verbose

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
# build.zig's max_fuzz_input_bytes, the size limit of one saved input.
MAX_INPUT_BYTES = 1024 * 1024
# The first run compiles the build script.
CONFIGURE_TIMEOUT_SECONDS = 600


def a_fuzz_target() -> str:
    registry = json.loads((REPO_ROOT / "tests" / "fuzz" / "targets.json").read_text())
    return registry["targets"][0]["name"]


@unittest.skipIf(shutil.which("zig") is None, "needs zig on PATH")
class FuzzExtraInputTests(unittest.TestCase):
    def setUp(self) -> None:
        self.folder = pathlib.Path(tempfile.mkdtemp(prefix="fx-fuzz-extra-input-"))
        self.addCleanup(shutil.rmtree, self.folder, True)
        # Under CLICOLOR_FORCE, Zig 0.17 colors its errors even on a pipe, and
        # the escapes split "error: " from its message. So each case runs with
        # it set, and configure() must turn color off.
        color = mock.patch.dict(os.environ, {"CLICOLOR_FORCE": "1"})
        color.start()
        self.addCleanup(color.stop)

    def input_of(self, size: int) -> pathlib.Path:
        path = self.folder / f"input-{size}"
        path.write_bytes(b"\0" * size)
        return path

    def configure(self, *options: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["zig", "build", "-l", *options],
            cwd=REPO_ROOT,
            env=zig_verbose.without_color(os.environ),
            capture_output=True,
            text=True,
            timeout=CONFIGURE_TIMEOUT_SECONDS,
        )

    def assert_refused(self, result: subprocess.CompletedProcess[str], message: str) -> None:
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(message, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_it_needs_a_fuzz_target(self) -> None:
        result = self.configure(f"-Dfuzz-extra-input={self.input_of(1)}")
        self.assert_refused(result, "error: -Dfuzz-extra-input needs -Dfuzz-target, the target whose saved inputs it joins")

    def test_it_refuses_a_missing_file(self) -> None:
        missing = self.folder / "missing"
        result = self.configure(f"-Dfuzz-target={a_fuzz_target()}", f"-Dfuzz-extra-input={missing}")
        self.assert_refused(result, f"error: could not read {missing}: FileNotFound")

    def test_it_refuses_a_file_past_a_saved_inputs_limit(self) -> None:
        path = self.input_of(MAX_INPUT_BYTES + 1)
        result = self.configure(f"-Dfuzz-target={a_fuzz_target()}", f"-Dfuzz-extra-input={path}")
        self.assert_refused(result, f"error: {path} is larger than 1 MiB")

    def test_it_takes_a_file_at_the_limit(self) -> None:
        # So the refusal above is the limit's, at its last byte.
        path = self.input_of(MAX_INPUT_BYTES)
        result = self.configure(f"-Dfuzz-target={a_fuzz_target()}", f"-Dfuzz-extra-input={path}")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertRegex(result.stdout, r"(?m)^\s+fuzz\b")


if __name__ == "__main__":
    unittest.main()
