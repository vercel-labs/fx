#!/usr/bin/env python3

import gc
import importlib.util
import inspect
import os
import pathlib
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import warnings


DEFAULT_MODULE_PATH = pathlib.Path(__file__).with_name("first_frame.py")


def load_module(path: pathlib.Path = DEFAULT_MODULE_PATH):
    spec = importlib.util.spec_from_file_location("first_frame_under_test", path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


first_frame = load_module(
    pathlib.Path(os.environ["FIRST_FRAME_TEST_TARGET"])
    if "FIRST_FRAME_TEST_TARGET" in os.environ
    else DEFAULT_MODULE_PATH
)

READY_DEADLINE_S = 5.0
DEATH_SIGNAL_DEADLINE_S = 2.0
DEATH_POLL_INTERVAL_S = 0.01


def wait_for_socket_eof(conn: socket.socket, deadline_s: float = DEATH_SIGNAL_DEADLINE_S) -> bool:
    readable, _, _ = select.select([conn], [], [], deadline_s)
    if not readable:
        return False
    return conn.recv(1) == b""


def poll_process_gone(pid: int, deadline_s: float = DEATH_SIGNAL_DEADLINE_S) -> bool:
    # Socket EOF fires before PID 1 reaps a reparented zombie, and POSIX provides no reap
    # signal for non-children; bound the post-exit zombie-reap check against `deadline`.
    deadline = time.monotonic() + deadline_s
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(DEATH_POLL_INTERVAL_S)


class FirstFrameTests(unittest.TestCase):
    def test_run_once_timeout_kills_process_group_including_grandchild_and_sets_returncode(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hang_with_grandchild.sh"
            grandchild_pid_file = root / "grandchild.pid"
            ready_sock_path = root / "ready.sock"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, signal, socket, sys, time; "
                f"signal.signal(signal.SIGHUP, signal.SIG_IGN); "
                f"signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); "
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
            orig_popen = subprocess.Popen
            seen_ready = False
            grandchild_conn: socket.socket | None = None
            spawned: list[subprocess.Popen] = []

            def await_grandchild_on_first_wait(pid, options):
                nonlocal seen_ready, grandchild_conn
                if not seen_ready:
                    seen_ready = True
                    conn, _ = ready_srv.accept()
                    grandchild_conn = conn
                    if not conn.recv(1):
                        raise AssertionError("grandchild closed signal socket without sending")
                return orig_wait4(pid, options)

            def recording_popen(*args, **kwargs):
                proc = orig_popen(*args, **kwargs)
                spawned.append(proc)
                return proc

            run_kwargs = {}
            if "eof_timeout_s" in inspect.signature(first_frame.run_once).parameters:
                run_kwargs["eof_timeout_s"] = 0.2

            os.wait4 = await_grandchild_on_first_wait
            subprocess.Popen = recording_popen
            try:
                with warnings.catch_warnings(record=True) as caught:
                    warnings.simplefilter("always", ResourceWarning)
                    sample = first_frame.run_once(
                        str(fake_bin),
                        str(root),
                        os.environ.copy(),
                        window_s=0.05,
                        marker="READY",
                        rows=24,
                        cols=80,
                        **run_kwargs,
                    )
                    self.assertEqual(len(spawned), 1)
                    proc_rc = spawned[0].returncode
                    spawned.clear()
                    gc.collect()

                self.assertEqual(sample["status"], -9)
                self.assertTrue(grandchild_pid_file.exists(), "grandchild pid file was not written")
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertIsNotNone(grandchild_conn)
                assert grandchild_conn is not None
                self.assertTrue(
                    wait_for_socket_eof(grandchild_conn),
                    f"grandchild {grandchild_pid} still alive after timeout group kill",
                )
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after timeout group kill",
                )

                still_running = [
                    str(w.message)
                    for w in caught
                    if issubclass(w.category, ResourceWarning) and "still running" in str(w.message)
                ]
                self.assertEqual(still_running, [], f"unexpected ResourceWarning(s): {still_running}")
                resource_warnings = [str(w.message) for w in caught if issubclass(w.category, ResourceWarning)]
                self.assertEqual(resource_warnings, [], f"unexpected ResourceWarning(s): {resource_warnings}")
                self.assertEqual(proc_rc, -signal.SIGKILL)
            finally:
                os.wait4 = orig_wait4
                subprocess.Popen = orig_popen
                if grandchild_conn is not None:
                    grandchild_conn.close()
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_run_once_normal_exit_sets_returncode_without_resource_warning(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "exit_cleanly.sh"
            fake_bin.write_text("#!/bin/sh\nprintf 'READY\\n'\nexit 0\n")
            fake_bin.chmod(0o755)

            orig_popen = subprocess.Popen
            spawned: list[subprocess.Popen] = []

            def recording_popen(*args, **kwargs):
                proc = orig_popen(*args, **kwargs)
                spawned.append(proc)
                return proc

            subprocess.Popen = recording_popen
            try:
                with warnings.catch_warnings(record=True) as caught:
                    warnings.simplefilter("always", ResourceWarning)
                    sample = first_frame.run_once(
                        str(fake_bin),
                        str(root),
                        os.environ.copy(),
                        window_s=0.05,
                        marker="READY",
                        rows=24,
                        cols=80,
                    )
                    self.assertEqual(len(spawned), 1)
                    proc_rc = spawned[0].returncode
                    spawned.clear()
                    gc.collect()

                self.assertEqual(sample["status"], 0)
                resource_warnings = [str(w.message) for w in caught if issubclass(w.category, ResourceWarning)]
                self.assertEqual(resource_warnings, [], f"unexpected ResourceWarning(s): {resource_warnings}")
                self.assertEqual(proc_rc, 0)
            finally:
                subprocess.Popen = orig_popen


if __name__ == "__main__":
    unittest.main()
