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

PROCESS_STATE_SPEC = importlib.util.spec_from_file_location("process_state", pathlib.Path(__file__).with_name("process_state.py"))
assert PROCESS_STATE_SPEC is not None and PROCESS_STATE_SPEC.loader is not None
process_state = importlib.util.module_from_spec(PROCESS_STATE_SPEC)
PROCESS_STATE_SPEC.loader.exec_module(process_state)

READY_DEADLINE_S = 5.0
DEATH_SIGNAL_DEADLINE_S = 2.0
DEATH_POLL_INTERVAL_S = 0.01


def wait_for_socket_eof(conn: socket.socket, deadline_s: float = DEATH_SIGNAL_DEADLINE_S) -> bool:
    readable, _, _ = select.select([conn], [], [], deadline_s)
    if not readable:
        return False
    return conn.recv(1) == b""


def poll_process_gone(pid: int, deadline_s: float = DEATH_SIGNAL_DEADLINE_S) -> bool:
    # Socket EOF fires before a reparented zombie is reaped, and POSIX provides no reap
    # signal for non-children. A zombie counts as gone (process_state.running): a
    # subreaper that reaps late can keep it one until the test command ends.
    deadline = time.monotonic() + deadline_s
    while True:
        if not process_state.running(pid):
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


class RunOnceStartFailureTests(unittest.TestCase):
    def test_a_binary_that_cannot_run_leaves_no_open_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            binary = pathlib.Path(tmp) / "not-executable"
            binary.write_text("#!/bin/sh\nexit 0\n")
            before = len(os.listdir("/dev/fd"))
            with self.assertRaises(PermissionError):
                first_frame.run_once(str(binary), tmp, os.environ.copy(), window_s=0.05, marker="READY", rows=24, cols=80)
            self.assertEqual(len(os.listdir("/dev/fd")), before)


class RunOnceInterruptTests(unittest.TestCase):
    def test_an_interrupt_kills_and_reaps_an_fx_that_ignores_hangup(self) -> None:
        # Closing the terminal sends SIGHUP, so Ctrl+C also kills and reaps an
        # fx that ignores it and runs in its own session.
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            binary = pathlib.Path(tmp) / "ignores-hangup"
            binary.write_text(
                f"#!{sys.executable}\n"
                "import signal, time\n"
                "signal.signal(signal.SIGHUP, signal.SIG_IGN)\n"
                "print('READY', flush=True)\n"
                "time.sleep(600)\n"
            )
            binary.chmod(0o755)
            real_popen, real_select = subprocess.Popen, select.select
            spawned: list[subprocess.Popen] = []

            def recording_popen(*args, **kwargs):
                proc = real_popen(*args, **kwargs)
                spawned.append(proc)
                return proc

            def interrupt_once_fx_is_ready(readers, writers, errors, timeout):
                seen = b""
                while b"READY" not in seen:
                    real_select(readers, [], [], READY_DEADLINE_S)
                    seen += os.read(readers[0], 4096)
                raise KeyboardInterrupt()

            try:
                with mock.patch.object(subprocess, "Popen", recording_popen), mock.patch.object(select, "select", interrupt_once_fx_is_ready):
                    with self.assertRaises(KeyboardInterrupt):
                        first_frame.run_once(str(binary), tmp, os.environ.copy(), window_s=60, marker="READY", rows=24, cols=80)
                self.assertEqual(len(spawned), 1)
                self.assertEqual(spawned[0].returncode, -signal.SIGKILL)
            finally:
                for proc in spawned:
                    if proc.returncode is None:
                        proc.kill()
                        proc.wait()


SCRIPT_PATH = pathlib.Path(__file__).with_name("first_frame.py")


class FirstFrameUsageTests(unittest.TestCase):
    def test_flags_out_of_range_are_usage_errors(self) -> None:
        # `--window inf` or `nan` would never send Ctrl+D, so run_once would
        # wait forever.
        cases = (
            ("--window", "inf"),
            ("--window", "nan"),
            ("--window", "-1"),
            ("--runs", "0"),
            ("--warmup", "-1"),
            ("--rows", "0"),
            ("--cols", "0"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            missing_binary = str(pathlib.Path(tmp) / "missing-fx")
            for flag, value in cases:
                with self.subTest(flag=flag, value=value):
                    result = subprocess.run(
                        [sys.executable, str(SCRIPT_PATH), "--binary", missing_binary, flag, value],
                        capture_output=True,
                        text=True,
                        timeout=60,
                    )
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn(f"error: {flag} must", result.stderr)
                    self.assertNotIn("Traceback", result.stderr)

    def test_the_smallest_valid_flags_pass_the_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing_binary = str(pathlib.Path(tmp) / "missing-fx")
            result = subprocess.run(
                [sys.executable, str(SCRIPT_PATH), "--binary", missing_binary, "--window", "0", "--runs", "1", "--warmup", "0", "--rows", "1", "--cols", "1"],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("error: not executable", result.stderr)


def exited_unreaped_child() -> subprocess.Popen:
    """A child that has exited and is not reaped yet: a zombie."""
    child = subprocess.Popen(["true"])
    deadline = time.monotonic() + 10
    while process_state.process_state(child.pid) != "Z" and time.monotonic() < deadline:
        time.sleep(0.01)
    if process_state.process_state(child.pid) != "Z":
        raise AssertionError("the child did not become a zombie")
    return child


def first_signal_check_passes():
    """os.kill passes on its first call, as for a process reaped just after
    that check; later calls are the real os.kill."""
    from unittest import mock

    real_kill = os.kill
    calls = 0

    def kill(pid: int, signum: int) -> None:
        nonlocal calls
        calls += 1
        if calls > 1:
            real_kill(pid, signum)

    return mock.patch.object(os, "kill", kill)


class PollProcessGoneTests(unittest.TestCase):
    # os.kill(pid, 0) alone takes a zombie for a running process, so under a
    # subreaper that reaps late the poll would wait out its deadline for a
    # grandchild that has exited.

    def test_a_child_that_exited_and_is_not_reaped_is_gone(self) -> None:
        child = exited_unreaped_child()
        try:
            self.assertTrue(poll_process_gone(child.pid, deadline_s=0.5))
        finally:
            child.wait()

    def test_a_reaped_process_is_gone_even_if_the_signal_check_passes(self) -> None:
        from unittest import mock

        child = subprocess.Popen(["true"])
        child.wait()
        with first_signal_check_passes():
            self.assertTrue(poll_process_gone(child.pid, deadline_s=0.5))

    def test_this_process_is_not_gone(self) -> None:
        self.assertFalse(poll_process_gone(os.getpid(), deadline_s=0.2))

    def test_a_process_that_its_reaper_takes_is_gone(self) -> None:
        # /proc shows a zombie as dead ("X") while its reaper takes it, and
        # running() must not take that for a process that still runs.
        from unittest import mock

        for state in ("X", "x"):
            with self.subTest(state=state), mock.patch.object(os, "kill"), mock.patch.object(process_state, "process_state", return_value=state):
                self.assertFalse(process_state.running(12345))


class ProcessStateWithoutProcTests(unittest.TestCase):
    # CI runs on Linux, where /proc/self/stat is there: these run the `ps`
    # branch of process_state, which macOS takes.

    def without_proc(self):
        from unittest import mock

        real_exists = pathlib.Path.exists
        return mock.patch.object(
            pathlib.Path, "exists", lambda path, *args, **kwargs: False if str(path) == "/proc/self/stat" else real_exists(path, *args, **kwargs)
        )

    def test_ps_tells_a_running_a_zombie_and_a_gone_process(self) -> None:
        child = exited_unreaped_child()
        try:
            with self.without_proc():
                self.assertNotIn(process_state.process_state(os.getpid()), (None, "Z"))
                self.assertTrue(process_state.running(os.getpid()))
                self.assertEqual("Z", process_state.process_state(child.pid))
                self.assertFalse(process_state.running(child.pid))
        finally:
            child.wait()
        with self.without_proc():
            self.assertIsNone(process_state.process_state(child.pid))

    def test_a_process_that_proc_hides_or_another_user_owns_is_running(self) -> None:
        # A /proc record that refuses to be read (hidepid=1) raises
        # PermissionError, and so does os.kill(pid, 0) for another user's pid,
        # which is there.
        from unittest import mock

        real_exists, real_read_text = pathlib.Path.exists, pathlib.Path.read_text
        record = f"/proc/{os.getpid()}/stat"

        def exists(path, *args, **kwargs):
            return True if str(path) == "/proc/self/stat" else real_exists(path, *args, **kwargs)

        def read_text(path, *args, **kwargs):
            if str(path) == record:
                raise PermissionError(13, "Permission denied", record)
            return real_read_text(path, *args, **kwargs)

        with mock.patch.object(pathlib.Path, "exists", exists), mock.patch.object(pathlib.Path, "read_text", read_text):
            self.assertIsNone(process_state.process_state(os.getpid()))
            self.assertTrue(process_state.running(os.getpid()))
        for state in ("S", None):
            with self.subTest(state=state), mock.patch.object(os, "kill", side_effect=PermissionError(1, "Operation not permitted")), mock.patch.object(process_state, "process_state", return_value=state):
                self.assertTrue(process_state.running(12345))

    def test_a_live_process_whose_state_cannot_be_read_is_running(self) -> None:
        # A hidden pid, or a `ps` that prints nothing for a
        # process that runs, is not a process that stopped.
        from unittest import mock

        with self.subTest(case="no state"), mock.patch.object(process_state, "process_state", return_value=None):
            self.assertTrue(process_state.running(os.getpid()))
        with self.subTest(case="ps prints nothing"), self.without_proc(), mock.patch.object(process_state.subprocess, "run", return_value=mock.Mock(stdout="")):
            self.assertTrue(process_state.running(os.getpid()))

    def test_a_reaped_process_is_stopped_when_only_the_first_signal_check_passes(self) -> None:
        child = subprocess.Popen(["true"])
        child.wait()
        with self.without_proc(), first_signal_check_passes():
            self.assertFalse(process_state.running(child.pid))
        with first_signal_check_passes():
            self.assertFalse(process_state.running(child.pid))

    def test_ps_has_a_deadline(self) -> None:
        from unittest import mock

        with self.without_proc(), mock.patch.object(process_state.subprocess, "run", return_value=mock.Mock(stdout="")) as run:
            self.assertIsNone(process_state.process_state(os.getpid()))
        self.assertEqual(10, run.call_args.kwargs["timeout"])


class BalancedScheduleTests(unittest.TestCase):
    def test_balanced_schedule_balances_predecessors_for_two_three_and_four_arms(self) -> None:
        import collections

        repo_root = str(pathlib.Path(__file__).resolve().parents[1])
        if repo_root not in sys.path:
            sys.path.insert(0, repo_root)
        from scripts.benchmark_schedule import balanced_schedule

        for arm_count in (1, 2, 3, 4):
            runs_per_arm = arm_count * 3
            warmup_per_arm = 2
            sched = balanced_schedule(arm_count, runs_per_arm, warmup_per_arm=warmup_per_arm)
            with self.subTest(arm_count=arm_count):
                self.assertEqual(arm_count * warmup_per_arm, len(sched.warmup))
                self.assertEqual(sched.seed_arm, sched.warmup[-1])
                self.assertEqual(
                    {arm: warmup_per_arm for arm in range(arm_count)},
                    dict(collections.Counter(sched.warmup)),
                )
                self.assertEqual(arm_count * runs_per_arm, len(sched.measured))
                self.assertEqual(
                    {arm: runs_per_arm for arm in range(arm_count)},
                    dict(collections.Counter(sched.measured)),
                )
                pairs = collections.Counter(
                    zip((sched.warmup[-1], *sched.measured[:-1]), sched.measured)
                )
                expected_pairs = {
                    (prev, curr): runs_per_arm // arm_count
                    for prev in range(arm_count)
                    for curr in range(arm_count)
                }
                self.assertEqual(expected_pairs, dict(pairs))

        # Remainder runs still visit each arm exactly runs_per_arm times.
        rem = balanced_schedule(3, 5, warmup_per_arm=1)
        self.assertEqual({0: 5, 1: 5, 2: 5}, dict(collections.Counter(rem.measured)))
        self.assertEqual(rem.seed_arm, rem.warmup[-1])

    def test_first_frame_runs_binaries_in_predecessor_balanced_order(self) -> None:
        import collections

        with tempfile.TemporaryDirectory(prefix="fx-first-frame-order-") as tmp:
            tmp_path = pathlib.Path(tmp)
            trace_file = tmp_path / "order.txt"
            json_out = tmp_path / "out.json"
            stubs = []
            for label in ("A", "B", "C"):
                stub = tmp_path / f"stub-{label}"
                stub.write_text(
                    "#!/usr/bin/env python3\n"
                    "import os, sys\n"
                    f"with open({str(trace_file)!r}, 'a', encoding='utf-8') as fh:\n"
                    f"    fh.write({label!r} + '\\n')\n"
                    "sys.stdout.write('Run /help\\n')\n"
                    "sys.stdout.flush()\n"
                    "sys.stdin.read(1)\n",
                    encoding="utf-8",
                )
                stub.chmod(0o755)
                stubs.append(str(stub))

            argv = [
                sys.executable,
                str(SCRIPT_PATH),
                "--isolated-home",
                "--cwd",
                tmp,
                "--runs",
                "6",
                "--warmup",
                "1",
                "--window",
                "0.02",
                "--json",
                str(json_out),
            ]
            for stub in stubs:
                argv.extend(["--binary", stub])
            proc = subprocess.run(argv, capture_output=True, text=True, timeout=60)
            self.assertEqual(0, proc.returncode, proc.stderr)

            seq = trace_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(3 + 18, len(seq), seq)
            warmup_seq, measured_seq = seq[:3], seq[3:]
            self.assertEqual({"A": 1, "B": 1, "C": 1}, dict(collections.Counter(warmup_seq)))
            self.assertEqual({"A": 6, "B": 6, "C": 6}, dict(collections.Counter(measured_seq)))
            self.assertNotEqual(["A", "B", "C"] * 6, measured_seq)
            pairs = collections.Counter(zip((warmup_seq[-1], *measured_seq[:-1]), measured_seq))
            expected_pairs = {(p, c): 2 for p in ("A", "B", "C") for c in ("A", "B", "C")}
            self.assertEqual(expected_pairs, dict(pairs))


if __name__ == "__main__":
    unittest.main()
