"""scripts/tests/process_state.py: a zombie and a process whose state cannot
be read are stopped, by /proc where it is there and by `ps` elsewhere (the
deep review of #5000)."""

from __future__ import annotations

import os
import pathlib
import subprocess
import time
import unittest
from unittest import mock

from scripts.tests import process_state


def exited_unreaped_child() -> subprocess.Popen:
    """A child that has exited and is not reaped yet: a zombie."""
    child = subprocess.Popen(["true"])
    deadline = time.monotonic() + 10
    while process_state.process_state(child.pid) != "Z" and time.monotonic() < deadline:
        time.sleep(0.01)
    assert process_state.process_state(child.pid) == "Z", "the child did not become a zombie"
    return child


def first_signal_check_passes():
    """os.kill passes on its first call, as for a process reaped just after
    that check; later calls are the real os.kill."""
    real_kill = os.kill
    calls = 0

    def kill(pid: int, signum: int) -> None:
        nonlocal calls
        calls += 1
        if calls > 1:
            real_kill(pid, signum)

    return mock.patch.object(os, "kill", kill)


def without_proc():
    """/proc/self/stat looks absent, so process_state takes its `ps` branch,
    as on macOS. CI runs these tests on Linux, which has /proc."""
    real_exists = pathlib.Path.exists
    return mock.patch.object(
        pathlib.Path, "exists", lambda path, *args, **kwargs: False if str(path) == "/proc/self/stat" else real_exists(path, *args, **kwargs)
    )


class ProcessStateTests(unittest.TestCase):
    def test_a_child_that_exited_and_is_not_reaped_is_stopped(self) -> None:
        child = exited_unreaped_child()
        try:
            self.assertFalse(process_state.running(child.pid))
        finally:
            child.wait()

    def test_a_reaped_process_is_stopped_even_if_the_signal_check_passes(self) -> None:
        child = subprocess.Popen(["true"])
        child.wait()
        self.assertIsNone(process_state.process_state(child.pid))
        with first_signal_check_passes():
            self.assertFalse(process_state.running(child.pid))

    def test_this_process_is_running(self) -> None:
        self.assertNotIn(process_state.process_state(os.getpid()), (None, "Z"))
        self.assertTrue(process_state.running(os.getpid()))

    def test_a_live_process_whose_state_cannot_be_read_is_running(self) -> None:
        # The #5017 gate: a hidden pid, or a `ps` that prints nothing for a
        # process that runs, is not a process that stopped.
        with self.subTest(case="no state"), mock.patch.object(process_state, "process_state", return_value=None):
            self.assertTrue(process_state.running(os.getpid()))
        with self.subTest(case="ps prints nothing"), without_proc(), mock.patch.object(process_state.subprocess, "run", return_value=mock.Mock(stdout="")):
            self.assertTrue(process_state.running(os.getpid()))

    def test_ps_tells_a_running_a_zombie_and_a_gone_process(self) -> None:
        child = exited_unreaped_child()
        try:
            with without_proc():
                self.assertNotIn(process_state.process_state(os.getpid()), (None, "Z"))
                self.assertTrue(process_state.running(os.getpid()))
                self.assertEqual("Z", process_state.process_state(child.pid))
                self.assertFalse(process_state.running(child.pid))
        finally:
            child.wait()
        with without_proc():
            self.assertIsNone(process_state.process_state(child.pid))
            with first_signal_check_passes():
                self.assertFalse(process_state.running(child.pid))

    def test_ps_has_a_deadline(self) -> None:
        with without_proc(), mock.patch.object(process_state.subprocess, "run", return_value=mock.Mock(stdout="")) as run:
            self.assertIsNone(process_state.process_state(os.getpid()))
        self.assertEqual(["ps", "-o", "stat=", "-p", str(os.getpid())], run.call_args.args[0])
        self.assertEqual(10, run.call_args.kwargs["timeout"])


if __name__ == "__main__":
    unittest.main()
