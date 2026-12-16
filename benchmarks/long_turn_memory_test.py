#!/usr/bin/env python3

import http.server
import importlib.util
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

SCRIPT = pathlib.Path(__file__).with_name("long_turn_memory.py")
SPEC = importlib.util.spec_from_file_location("long_turn_memory", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
long_turn_memory = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(long_turn_memory)

SCRIPT_TIMEOUT_S = 60

# Exits before its first request, the way a crashed fx does.
FX_THAT_EXITS = "import sys\nsys.exit(3)\n"

# Keeps running until it is killed.
FX_THAT_WAITS = "import time\ntime.sleep(600)\n"


def fake_fx(folder: pathlib.Path, source: str) -> pathlib.Path:
    binary = folder / "fake-fx"
    binary.write_text(f"#!{sys.executable}\n{source}")
    binary.chmod(0o755)
    return binary


def open_fd_count() -> int:
    return len(os.listdir("/proc/self/fd"))


def run_script(*flags: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *flags], capture_output=True, text=True, timeout=SCRIPT_TIMEOUT_S)


def run_main(*flags: str) -> int:
    with mock.patch.object(sys, "argv", [str(SCRIPT), *flags]), mock.patch("builtins.print"):
        return long_turn_memory.main()


@unittest.skipUnless(sys.platform.startswith("linux"), "the benchmark reads /proc, which only Linux has")
class UsageTest(unittest.TestCase):
    def test_an_existing_output_folder_is_a_usage_error(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            result = run_script("--binary", str(binary), "--output", folder)
            self.assertEqual(result.returncode, 2)
            self.assertIn(f"error: --output {folder} already exists", result.stderr)
            self.assertNotIn("Traceback", result.stderr)

    def test_flags_out_of_range_are_usage_errors(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            for flag, value in (("--steps", "0"), ("--bytes", "-1"), ("--limit-mib", "0"), ("--timeout", "0")):
                with self.subTest(flag=flag, value=value):
                    result = run_script("--binary", str(binary), "--output", f"{folder}/out", flag, value)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(f"error: {flag} must", result.stderr)
                    self.assertFalse((pathlib.Path(folder) / "out").exists())


@unittest.skipUnless(sys.platform.startswith("linux"), "the benchmark reads /proc, which only Linux has")
class CleanupTest(unittest.TestCase):
    def test_a_failed_run_closes_the_fixture_server_and_stops_its_thread(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            before, threads = open_fd_count(), set(threading.enumerate())
            real_close = http.server.ThreadingHTTPServer.server_close
            with mock.patch.object(http.server.ThreadingHTTPServer, "server_close", autospec=True, side_effect=real_close) as server_close:
                self.assertEqual(run_main("--binary", str(binary), "--output", f"{folder}/out", "--steps", "1"), 1)
            self.assertEqual(server_close.call_count, 1)
            self.assertEqual(open_fd_count(), before)
            self.assertEqual(set(threading.enumerate()) - threads, set())
            self.assertEqual(json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())["code"], 3)

    def test_a_binary_that_cannot_run_stops_the_fixture(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            binary.chmod(0o644)
            before, threads = open_fd_count(), set(threading.enumerate())
            with self.assertRaises(PermissionError):
                run_main("--binary", str(binary), "--output", f"{folder}/out", "--steps", "1")
            self.assertEqual(set(threading.enumerate()) - threads, set())
            self.assertEqual(open_fd_count(), before)

    def test_an_interrupt_kills_and_reaps_fx_and_stops_the_fixture(self):
        # The deep review of #6802: fx runs in its own session, so Ctrl+C
        # reaches only the benchmark, and fx was left running.
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_WAITS)
            spawned = []
            before, threads = open_fd_count(), set(threading.enumerate())
            real_popen, real_read_text = subprocess.Popen, pathlib.Path.read_text

            def recording_popen(*args, **kwargs):
                proc = real_popen(*args, **kwargs)
                spawned.append(proc)
                return proc

            def interrupt_on_first_sample(path, *args, **kwargs):
                if str(path).startswith("/proc/") and str(path).endswith("/status"):
                    raise KeyboardInterrupt()
                return real_read_text(path, *args, **kwargs)

            try:
                with mock.patch.object(subprocess, "Popen", recording_popen), mock.patch.object(pathlib.Path, "read_text", interrupt_on_first_sample):
                    with self.assertRaises(KeyboardInterrupt):
                        run_main("--binary", str(binary), "--output", f"{folder}/out", "--steps", "1")
                self.assertEqual(len(spawned), 1)
                self.assertEqual(spawned[0].returncode, -signal.SIGKILL)
                self.assertEqual(set(threading.enumerate()) - threads, set())
                self.assertEqual(open_fd_count(), before)
            finally:
                for proc in spawned:
                    if proc.returncode is None:
                        proc.kill()
                        proc.wait()

    def test_an_fx_that_exits_while_its_status_is_read_ends_the_sampling(self):
        # The deep review of #6802: reading /proc/<pid>/status of a process
        # that is exiting can raise ProcessLookupError, not FileNotFoundError.
        with tempfile.TemporaryDirectory() as folder:
            release = pathlib.Path(folder) / "release"
            os.mkfifo(release)
            binary = fake_fx(pathlib.Path(folder), f"import sys\nopen({str(release)!r}).read()\nsys.exit(3)\n")
            real_read_text = pathlib.Path.read_text

            def release_fx_then_lose_it(path, *args, **kwargs):
                if str(path).startswith("/proc/") and str(path).endswith("/status"):
                    os.close(os.open(release, os.O_WRONLY))
                    raise ProcessLookupError(3, "No such process")
                return real_read_text(path, *args, **kwargs)

            with mock.patch.object(pathlib.Path, "read_text", release_fx_then_lose_it):
                code = run_main("--binary", str(binary), "--output", f"{folder}/out", "--steps", "1")
            self.assertEqual(code, 1)
            self.assertEqual(json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())["code"], 3)

    def test_a_timeout_survives_an_fx_group_that_is_already_gone(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_WAITS)
            with mock.patch.object(os, "killpg", side_effect=ProcessLookupError):
                code = run_main("--binary", str(binary), "--output", f"{folder}/out", "--steps", "1", "--timeout", "1")
            self.assertEqual(code, 1)
            self.assertEqual(json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())["code"], -9)


if __name__ == "__main__":
    unittest.main()
