#!/usr/bin/env python3
"""session_list_pages.py names a failure in one line and keeps its work dir,
also when `fx sessions convert` does not end within its deadline (the deep
review of #5042, FOLLOW-UP 2: the TimeoutExpired was a traceback)."""

import contextlib
import importlib.util
import io
import os
import pathlib
import sys
import tempfile
import time
import unittest
from unittest import mock


MODULE_PATH = pathlib.Path(__file__).with_name("session_list_pages.py")
SPEC = importlib.util.spec_from_file_location("session_list_pages", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
session_list_pages = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(session_list_pages)


class FailureTests(unittest.TestCase):
    def run_main(self, binary: pathlib.Path, work: pathlib.Path) -> tuple[int, str]:
        stderr = io.StringIO()
        argv = ["session_list_pages.py", "--binary", str(binary), "--v1", "1", "--v2", "1", "--rounds", "1", "--work", str(work)]
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
            session_list_pages.main()
        return raised.exception.code, stderr.getvalue()

    def test_a_convert_that_does_not_end_in_time_is_named_and_ended(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            pid_file = root / "convert.pid"
            binary = root / "fx"
            binary.write_text(f"#!/bin/sh\necho $$ > {pid_file}\nexec sleep 30\n")
            binary.chmod(0o755)
            work = root / "work"
            with mock.patch.object(session_list_pages, "CONVERT_TIMEOUT_SECONDS", 0.5):
                code, stderr = self.run_main(binary, work)
            self.assertEqual(1, code)
            self.assertIn(f"error: {binary} sessions convert --json did not end within 0.5 s\n", stderr)
            self.assertIn(f"work dir kept for inspection: {work}\n", stderr)
            self.assertNotIn("Traceback", stderr)
            self.assertTrue(work.is_dir())
            # subprocess.run ended the command at its deadline.
            pid = int(pid_file.read_text())
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            else:
                self.fail(f"the convert command {pid} still runs")

    def test_a_convert_that_fails_keeps_its_message(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            binary = root / "fx"
            binary.write_text("#!/bin/sh\necho 'convert refused' >&2\nexit 3\n")
            binary.chmod(0o755)
            work = root / "work"
            code, stderr = self.run_main(binary, work)
            self.assertEqual(1, code)
            self.assertIn(f"error: {binary} sessions convert --json exited 3: convert refused\n", stderr)
            self.assertIn(f"work dir kept for inspection: {work}\n", stderr)


if __name__ == "__main__":
    unittest.main()
