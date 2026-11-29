#!/usr/bin/env python3

import importlib.util
import os
import pathlib
import signal
import socket
import sys
import tempfile
import time
import unittest


MODULE_PATH = pathlib.Path(__file__).with_name("first_frame.py")
SPEC = importlib.util.spec_from_file_location("first_frame_under_test", MODULE_PATH)
assert SPEC is not None and SPEC.loader is not None
first_frame = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(first_frame)

READY_DEADLINE_S = 5.0
DEATH_POLL_INTERVAL_S = 0.02
DEATH_POLL_DEADLINE_S = 1.0


def poll_process_gone(pid: int, deadline_s: float = DEATH_POLL_DEADLINE_S) -> bool:
    # A process cannot wait for the death of a process that is not its own child, so a bounded poll is the only way.
    deadline = time.monotonic() + deadline_s
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(DEATH_POLL_INTERVAL_S)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


class FirstFrameTests(unittest.TestCase):
    def test_run_once_timeout_kills_process_group_including_grandchild(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hang_with_grandchild.sh"
            grandchild_pid_file = root / "grandchild.pid"
            ready_sock_path = root / "ready.sock"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, socket, sys, time; "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); s.close(); "
                f"time.sleep(10)' "
                f"'{grandchild_pid_file}' '{ready_sock_path}' &\n"
                f"printf 'READY\\n'\n"
                f"while :; do sleep 10; done\n"
            )
            fake_bin.chmod(0o755)

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(READY_DEADLINE_S)

            orig_wait4 = os.wait4
            seen_ready = False

            def await_grandchild_on_first_wait(pid, options):
                nonlocal seen_ready
                if not seen_ready:
                    seen_ready = True
                    conn, _ = ready_srv.accept()
                    try:
                        if not conn.recv(1):
                            raise AssertionError("grandchild closed signal socket without sending")
                    finally:
                        conn.close()
                return orig_wait4(pid, options)

            os.wait4 = await_grandchild_on_first_wait
            try:
                sample = first_frame.run_once(
                    str(fake_bin),
                    str(root),
                    os.environ.copy(),
                    window_s=0.05,
                    marker="READY",
                    rows=24,
                    cols=80,
                    eof_timeout_s=0.2,
                )
                self.assertEqual(sample["status"], -9)
                self.assertTrue(grandchild_pid_file.exists(), "grandchild pid file was not written")
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after timeout group kill",
                )
            finally:
                os.wait4 = orig_wait4
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass


if __name__ == "__main__":
    unittest.main()
