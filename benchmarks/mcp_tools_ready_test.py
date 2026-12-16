#!/usr/bin/env python3

import gc
import importlib.util
import inspect
import json
import os
import pathlib
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import warnings
import weakref


DEFAULT_MODULE_PATH = pathlib.Path(__file__).with_name("mcp_tools_ready.py")
PROCESS_STATE_SPEC = importlib.util.spec_from_file_location("process_state", pathlib.Path(__file__).with_name("process_state.py"))
assert PROCESS_STATE_SPEC is not None and PROCESS_STATE_SPEC.loader is not None
process_state = importlib.util.module_from_spec(PROCESS_STATE_SPEC)
PROCESS_STATE_SPEC.loader.exec_module(process_state)
CHILD_DEATH_POLL_INTERVAL_S = 0.02
CHILD_DEATH_DEADLINE_S = 1.0
OWNER_READY_DEADLINE_S = 5.0
OWNER_READY_RACE_ROUNDS = 50
TIGHT_TIMEOUT_CEILING_S = 1.8
SETSID_DRAIN_SLACK_S = 0.5


def load_module(path: pathlib.Path = DEFAULT_MODULE_PATH):
    spec = importlib.util.spec_from_file_location("mcp_tools_ready_under_test", path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


mcp_tools_ready = load_module(
    pathlib.Path(os.environ["MCP_TOOLS_READY_TEST_TARGET"])
    if "MCP_TOOLS_READY_TEST_TARGET" in os.environ
    else DEFAULT_MODULE_PATH
)


def spawn_fake_owner(
    fx_home: pathlib.Path,
    *,
    ignore_term: bool = False,
    term_marker: pathlib.Path | None = None,
    padding: str = "",
) -> tuple[subprocess.Popen, int | None, int | None]:
    r_fd: int | None = None
    term_r_fd: int | None = None
    pass_fds: tuple[int, ...] = ()
    if ignore_term:
        r_fd, w_fd = os.pipe()
        term_r_fd, term_w_fd = os.pipe()
        pass_fds = (w_fd, term_w_fd)
        code = (
            "import os, pathlib, signal, sys, time\n"
            "marker, ready_fd, term_fd = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])\n"
            "def on_term(*_):\n"
            "    if marker:\n"
            "        pathlib.Path(marker).write_text('TERM')\n"
            "    os.write(term_fd, b'T')\n"
            "signal.signal(signal.SIGTERM, on_term)\n"
            "os.write(ready_fd, b'1')\n"
            "os.close(ready_fd)\n"
            "time.sleep(30)\n"
        )
        args = [sys.executable, "-c", code, str(term_marker) if term_marker is not None else "", str(w_fd), str(term_w_fd)]
    else:
        args = [sys.executable, "-c", "import time; time.sleep(30)"]
    if padding:
        args.append(padding)
    args.extend(["--fx-internal-mcp-owner", str(fx_home)])
    try:
        proc = subprocess.Popen(
            args,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            pass_fds=pass_fds,
            start_new_session=True,
        )
    except BaseException:
        if r_fd is not None:
            os.close(r_fd)
        if term_r_fd is not None:
            os.close(term_r_fd)
        raise
    finally:
        for fd in pass_fds:
            os.close(fd)
    return proc, r_fd, term_r_fd


def wait_for_socket_eof(conn: socket.socket, deadline_s: float = CHILD_DEATH_DEADLINE_S) -> bool:
    readable, _, _ = select.select([conn], [], [], deadline_s)
    if not readable:
        return False
    return conn.recv(1) == b""


def wait_for_exit_signal(pid: int, deadline: float) -> bool | None:
    if hasattr(os, "pidfd_open"):
        try:
            pidfd = os.pidfd_open(pid)
        except ProcessLookupError:
            return True
        except OSError:
            return None
        try:
            remaining = max(0.0, deadline - time.monotonic())
            readable, _, _ = select.select([pidfd], [], [], remaining)
            return bool(readable)
        finally:
            os.close(pidfd)
    if hasattr(select, "kqueue") and hasattr(select, "KQ_FILTER_PROC"):
        kq = select.kqueue()
        try:
            ev = select.kevent(
                pid,
                filter=select.KQ_FILTER_PROC,
                flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                fflags=select.KQ_NOTE_EXIT,
            )
            remaining = max(0.0, deadline - time.monotonic())
            return bool(kq.control([ev], 1, remaining))
        except ProcessLookupError:
            return True
        except OSError:
            return None
        finally:
            kq.close()
    return None


def poll_process_gone(pid: int, deadline_s: float = CHILD_DEATH_DEADLINE_S) -> bool:
    deadline = time.monotonic() + deadline_s
    signaled = wait_for_exit_signal(pid, deadline)
    if signaled is False:
        return False
    # Exit signals (socket EOF, pidfd, kqueue NOTE_EXIT) fire before a reparented
    # non-child zombie is reaped, and POSIX provides no reap signal for non-children.
    # A zombie counts as gone (process_state.running): a subreaper that reaps late can
    # keep it one until the test command ends.
    while True:
        if not process_state.running(pid):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(CHILD_DEATH_POLL_INTERVAL_S)


def write_fake_fx_script(
    path: pathlib.Path,
    *,
    zero_timestamps: bool = False,
    foreign_record: pathlib.Path | None = None,
) -> None:
    ts = "0" if zero_timestamps else "10"
    # With foreign_record, the fake fx makes a foreign /tmp folder while run_one runs
    # and writes its path there, so the test can check and remove it.
    foreign = ""
    if foreign_record is not None:
        foreign = (
            "import tempfile\n"
            f"pathlib.Path({str(foreign_record)!r}).write_text("
            "tempfile.mkdtemp(prefix='fx-mcp-ready-foreign-', dir='/tmp'))\n"
        )
    script = f"""#!{sys.executable}
import json, os, pathlib, sys, urllib.request

base = os.environ["FX_GATEWAY_BASE_URL"]
chat = os.environ["FX_TEST_GATEWAY_CHAT_URL"]
models = os.environ["FX_TEST_GATEWAY_MODELS_URL"]
trace = pathlib.Path(os.environ["FX_TRACE_LOG"])
mcp_cfg = json.loads((pathlib.Path(os.environ["HOME"]) / ".fx" / "mcp.json").read_text())

urllib.request.urlopen(models).read()
req1 = urllib.request.Request(chat, data=b'{{"step":1}}', method="POST")
urllib.request.urlopen(req1).read()
{foreign}

for srv in mcp_cfg.get("mcp", {{}}).values():
    wire = pathlib.Path(srv["environment"]["FX_MCP_WIRE_LOG"])
    wire.write_text(json.dumps({{"message": {{"method": "tools/list"}}}}) + "\\n")

req2 = urllib.request.Request(chat, data=b'{{"mcp_s0_echo": true}}', method="POST")
urllib.request.urlopen(req2).read()

trace.write_text(
    "{ts} [mcp-owner] owner started pid=123\\n"
    "{ts} [mcp-owner] owner connected socket=/tmp/fake.sock\\n"
)
print('{{"ok": true}}')
"""
    path.write_text(script)
    path.chmod(0o755)


class McpToolsReadyTests(unittest.TestCase):
    def test_owner_pids_for_waits_for_ps_with_a_deadline(self) -> None:
        # The deep review of #5017: ps ran with no timeout, so a ps that hung
        # hung the benchmark. A timeout is raised, never read as "no owner".
        from unittest import mock

        listed = subprocess.CompletedProcess(["ps"], 0, stdout="", stderr="")
        with mock.patch.object(mcp_tools_ready.subprocess, "run", return_value=listed) as run:
            self.assertEqual([], mcp_tools_ready.owner_pids_for(b"/tmp/home/.fx"))
        self.assertEqual(mcp_tools_ready.PS_TIMEOUT_SECONDS, run.call_args.kwargs.get("timeout"))
        hung = subprocess.TimeoutExpired(["ps"], mcp_tools_ready.PS_TIMEOUT_SECONDS)
        with mock.patch.object(mcp_tools_ready.subprocess, "run", side_effect=hung), self.assertRaises(subprocess.TimeoutExpired):
            mcp_tools_ready.owner_pids_for(b"/tmp/home/.fx")

    def test_owner_pids_for_finds_long_cmdline_under_columns_80_and_ignores_other_fx_home(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fx_home_a = root / "run-a" / "home" / ".fx"
            fx_home_b = root / "run-a" / "home" / ".fx2"
            fx_home_a.mkdir(parents=True)
            fx_home_b.mkdir(parents=True)

            proc_a, _ = spawn_fake_owner(fx_home_a, padding="--pad-" + ("x" * 120))[:2]
            proc_b, _ = spawn_fake_owner(fx_home_b, padding="--pad-" + ("y" * 120))[:2]
            prev_columns = os.environ.get("COLUMNS")
            try:
                os.environ["COLUMNS"] = "80"
                pids = mcp_tools_ready.owner_pids_for(fx_home_a)
                self.assertIn(proc_a.pid, pids)
                self.assertNotIn(proc_b.pid, pids)
            finally:
                if prev_columns is None:
                    os.environ.pop("COLUMNS", None)
                else:
                    os.environ["COLUMNS"] = prev_columns
                for proc in (proc_a, proc_b):
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()

    def test_wait_or_stop_owner_escalates_term_to_kill_for_target_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fx_home_a = root / "a" / "home" / ".fx"
            fx_home_b = root / "b" / "home" / ".fx"
            fx_home_a.mkdir(parents=True)
            fx_home_b.mkdir(parents=True)
            marker = root / "term-seen"

            proc_a, ready_r_fd, term_r_fd = spawn_fake_owner(fx_home_a, ignore_term=True, term_marker=marker)
            proc_b, _, _ = spawn_fake_owner(fx_home_b)
            try:
                assert ready_r_fd is not None
                readable, _, _ = select.select([ready_r_fd], [], [], OWNER_READY_DEADLINE_S)
                if not readable or not os.read(ready_r_fd, 1):
                    self.fail("fake owner did not signal SIGTERM handler readiness before deadline")

                mcp_tools_ready.wait_or_stop_owner(fx_home_a, grace_s=0.1)
                rc_a = proc_a.wait(timeout=2.0)
                self.assertEqual(rc_a, -signal.SIGKILL)
                self.assertEqual(marker.read_text(), "TERM")
                self.assertIsNone(proc_b.poll())
            finally:
                if ready_r_fd is not None:
                    os.close(ready_r_fd)
                if term_r_fd is not None:
                    os.close(term_r_fd)
                for proc in (proc_a, proc_b):
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()

    def test_fake_owner_signals_ready_only_after_sigterm_handler_is_installed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fx_home = root / "home" / ".fx"
            fx_home.mkdir(parents=True)
            marker = root / "term-seen"
            prev_affinity = os.sched_getaffinity(0) if hasattr(os, "sched_setaffinity") else None
            if prev_affinity is not None:
                os.sched_setaffinity(0, {next(iter(prev_affinity))})

            try:
                for attempt in range(OWNER_READY_RACE_ROUNDS):
                    if marker.exists():
                        marker.unlink()
                    proc, ready_r_fd, term_r_fd = spawn_fake_owner(fx_home, ignore_term=True, term_marker=marker)
                    try:
                        assert ready_r_fd is not None and term_r_fd is not None
                        readable, _, _ = select.select([ready_r_fd], [], [], OWNER_READY_DEADLINE_S)
                        if not readable or not os.read(ready_r_fd, 1):
                            self.fail(f"attempt {attempt}: fake owner did not signal readiness before deadline")
                        os.kill(proc.pid, signal.SIGTERM)
                        term_ready, _, _ = select.select([term_r_fd], [], [], CHILD_DEATH_DEADLINE_S)
                        if not term_ready:
                            self.fail(f"attempt {attempt}: timed out waiting for SIGTERM signal pipe")
                        sig_byte = os.read(term_r_fd, 1)
                        if not sig_byte:
                            proc.wait(timeout=1.0)
                        self.assertIsNone(
                            proc.poll(),
                            f"attempt {attempt}: fake owner exited {proc.poll()} instead of catching SIGTERM",
                        )
                        self.assertEqual(sig_byte, b"T")
                        self.assertTrue(
                            marker.exists() and marker.read_text() == "TERM",
                            f"attempt {attempt}: SIGTERM handler did not record marker",
                        )
                    finally:
                        if ready_r_fd is not None:
                            os.close(ready_r_fd)
                        if term_r_fd is not None:
                            os.close(term_r_fd)
                        if proc.poll() is None:
                            proc.kill()
                            proc.wait()
            finally:
                if prev_affinity is not None:
                    os.sched_setaffinity(0, prev_affinity)

    def test_timeout_kills_process_group_so_grandchild_pipes_do_not_block(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hang_with_grandchild.sh"
            grandchild_pid_file = root / "grandchild.pid"
            ready_sock_path = root / "ready.sock"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, socket, sys, time; "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); "
                f"time.sleep(10)' "
                f"'{grandchild_pid_file}' '{ready_sock_path}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            run_base = root / "runs"
            run_base.mkdir()

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(OWNER_READY_DEADLINE_S)

            orig_communicate = subprocess.Popen.communicate
            grandchild_conn: socket.socket | None = None
            target_proc_ref: weakref.ref[subprocess.Popen] | None = None
            started: float | None = None
            drain_finished: float | None = None

            def await_grandchild_then_communicate(proc_self, input=None, timeout=None):
                nonlocal grandchild_conn, target_proc_ref, started, drain_finished
                if target_proc_ref is None and timeout is not None:
                    # Keep only a weakref so the wrapper never extends Popen's lifetime past run_one().
                    target_proc_ref = weakref.ref(proc_self)
                    conn, _ = ready_srv.accept()
                    grandchild_conn = conn
                    if not conn.recv(1):
                        raise AssertionError("grandchild closed signal socket without sending")
                    started = time.monotonic()
                try:
                    return orig_communicate(proc_self, input=input, timeout=timeout)
                finally:
                    if target_proc_ref is not None and proc_self is target_proc_ref():
                        drain_finished = time.monotonic()

            kwargs = {}
            if "timeout_s" in inspect.signature(mcp_tools_ready.run_one).parameters:
                kwargs["timeout_s"] = 0.4

            subprocess.Popen.communicate = await_grandchild_then_communicate
            try:
                with self.assertRaises(subprocess.TimeoutExpired):
                    mcp_tools_ready.run_one(
                        str(fake_bin), 1, fixture, sys.executable, base_dir=run_base, **kwargs
                    )
                self.assertIsNotNone(started)
                self.assertIsNotNone(drain_finished)
                assert started is not None and drain_finished is not None
                elapsed = drain_finished - started
                self.assertLess(elapsed, TIGHT_TIMEOUT_CEILING_S)
                self.assertTrue(grandchild_pid_file.exists(), "grandchild pid file was not written before timeout")
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertIsNotNone(grandchild_conn)
                assert grandchild_conn is not None
                self.assertTrue(
                    wait_for_socket_eof(grandchild_conn),
                    f"grandchild {grandchild_pid} still alive after timeout",
                )
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after timeout",
                )
                self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])
            finally:
                subprocess.Popen.communicate = orig_communicate
                if grandchild_conn is not None:
                    grandchild_conn.close()
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_finally_kills_process_group_on_keyboard_interrupt(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "interrupt_with_grandchild.sh"
            grandchild_pid_file = root / "grandchild.pid"
            ready_sock_path = root / "ready.sock"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, socket, sys, time; "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); "
                f"time.sleep(10)' "
                f"'{grandchild_pid_file}' '{ready_sock_path}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            run_base = root / "runs"
            run_base.mkdir()

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(OWNER_READY_DEADLINE_S)

            orig_communicate = subprocess.Popen.communicate
            grandchild_conn: socket.socket | None = None

            def interrupting_communicate(proc_self, input=None, timeout=None):
                nonlocal grandchild_conn
                subprocess.Popen.communicate = orig_communicate
                conn, _ = ready_srv.accept()
                grandchild_conn = conn
                if not conn.recv(1):
                    raise AssertionError("grandchild closed signal socket without sending")
                raise KeyboardInterrupt()

            subprocess.Popen.communicate = interrupting_communicate
            try:
                with self.assertRaises(KeyboardInterrupt):
                    mcp_tools_ready.run_one(
                        str(fake_bin), 1, fixture, sys.executable, base_dir=run_base
                    )
                self.assertTrue(grandchild_pid_file.exists())
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertIsNotNone(grandchild_conn)
                assert grandchild_conn is not None
                self.assertTrue(
                    wait_for_socket_eof(grandchild_conn),
                    f"grandchild {grandchild_pid} still alive after KeyboardInterrupt cleanup",
                )
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after KeyboardInterrupt cleanup",
                )
                self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])
            finally:
                subprocess.Popen.communicate = orig_communicate
                if grandchild_conn is not None:
                    grandchild_conn.close()
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_timeout_bounds_drain_wait_when_setsid_grandchild_holds_pipes(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "setsid_grandchild.sh"
            grandchild_pid_file = root / "setsid-grandchild.pid"
            ready_sock_path = root / "setsid-ready.sock"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, socket, sys, time; os.setsid(); "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); "
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); s.close(); "
                f"time.sleep(10)' "
                f"'{grandchild_pid_file}' '{ready_sock_path}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            run_base = root / "runs"
            run_base.mkdir()

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(OWNER_READY_DEADLINE_S)

            orig_communicate = subprocess.Popen.communicate
            target_proc_ref: weakref.ref[subprocess.Popen] | None = None
            started: float | None = None
            drain_finished: float | None = None

            def await_setsid_then_communicate(proc_self, input=None, timeout=None):
                nonlocal target_proc_ref, started, drain_finished
                if target_proc_ref is None and timeout is not None:
                    # Keep only a weakref so gc.collect() inside catch_warnings collects any leaked pipe.
                    target_proc_ref = weakref.ref(proc_self)
                    conn, _ = ready_srv.accept()
                    try:
                        if not conn.recv(1):
                            raise AssertionError("setsid grandchild closed signal socket without sending")
                    finally:
                        conn.close()
                    started = time.monotonic()
                try:
                    return orig_communicate(proc_self, input=input, timeout=timeout)
                finally:
                    if target_proc_ref is not None and proc_self is target_proc_ref():
                        drain_finished = time.monotonic()

            timeout_s = 0.3
            subprocess.Popen.communicate = await_setsid_then_communicate
            try:
                with warnings.catch_warnings(record=True) as caught:
                    warnings.simplefilter("always", ResourceWarning)
                    with self.assertRaises(subprocess.TimeoutExpired):
                        mcp_tools_ready.run_one(
                            str(fake_bin),
                            1,
                            fixture,
                            sys.executable,
                            timeout_s=timeout_s,
                            base_dir=run_base,
                        )
                    gc.collect()
                self.assertIsNotNone(started)
                self.assertIsNotNone(drain_finished)
                assert started is not None and drain_finished is not None
                elapsed = drain_finished - started
                self.assertTrue(grandchild_pid_file.exists(), "setsid grandchild pid file was not written")
                resource_warnings = [w for w in caught if issubclass(w.category, ResourceWarning)]
                self.assertEqual(
                    resource_warnings,
                    [],
                    f"unexpected ResourceWarning(s): {[str(w.message) for w in resource_warnings]}",
                )
                self.assertGreaterEqual(elapsed, mcp_tools_ready.PROC_DRAIN_WAIT_S)
                self.assertLess(
                    elapsed,
                    timeout_s + mcp_tools_ready.PROC_DRAIN_WAIT_S + SETSID_DRAIN_SLACK_S,
                )
                self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])
            finally:
                subprocess.Popen.communicate = orig_communicate
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_keep_trace_keeps_dir_on_success_and_removes_on_failure(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            run_base = root / "runs"
            run_base.mkdir()
            fake_fx = root / "fake_fx.py"
            write_fake_fx_script(fake_fx, zero_timestamps=False)
            fixture = root / "noop.mjs"
            fixture.write_text("")

            res = mcp_tools_ready.run_one(
                str(fake_fx), 1, fixture, sys.executable, keep_trace=True, base_dir=run_base
            )
            kept_root = pathlib.Path(res["root"])
            self.assertEqual(kept_root.parent, run_base)
            try:
                self.assertTrue(kept_root.is_dir())
                self.assertTrue((kept_root / "trace.log").is_file())
            finally:
                shutil.rmtree(kept_root, ignore_errors=True)

            with self.assertRaises(FileNotFoundError):
                mcp_tools_ready.run_one(
                    str(root / "missing-fx"),
                    1,
                    fixture,
                    sys.executable,
                    keep_trace=True,
                    base_dir=run_base,
                )
            self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])

    def test_owner_connect_delta_ms_is_zero_when_both_timestamps_are_zero(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            run_base = root / "runs"
            run_base.mkdir()
            fake_fx = root / "fake_fx_zero.py"
            write_fake_fx_script(fake_fx, zero_timestamps=True)
            fixture = root / "noop.mjs"
            fixture.write_text("")

            res = mcp_tools_ready.run_one(
                str(fake_fx), 1, fixture, sys.executable, base_dir=run_base
            )
            self.assertIsNotNone(res["owner_connect_delta_ms"])
            self.assertEqual(res["owner_connect_delta_ms"], 0)
            self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])

    def test_foreign_tmp_dir_during_run_does_not_fail_leak_check(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            run_base = root / "runs"
            run_base.mkdir()
            fake_fx = root / "fake_fx.py"
            foreign_record = root / "foreign-path"
            write_fake_fx_script(fake_fx, zero_timestamps=False, foreign_record=foreign_record)
            fixture = root / "noop.mjs"
            fixture.write_text("")

            try:
                mcp_tools_ready.run_one(
                    str(fake_fx), 1, fixture, sys.executable, base_dir=run_base
                )
                foreign_dir = pathlib.Path(foreign_record.read_text())
                self.assertTrue(foreign_dir.is_dir())
                self.assertEqual(list(run_base.glob("fx-mcp-ready-*")), [])
            finally:
                if foreign_record.exists():
                    shutil.rmtree(foreign_record.read_text(), ignore_errors=True)

    def test_owner_pids_for_finds_an_owner_whose_fx_home_has_a_space(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fx_home = root / "run with space" / "home" / ".fx"
            other_home = root / "run with space" / "home" / ".fx2"
            spaced_sibling = root / "run with space" / "home" / ".fx 2"
            fx_home.mkdir(parents=True)
            other_home.mkdir(parents=True)
            spaced_sibling.mkdir(parents=True)

            proc, _ = spawn_fake_owner(fx_home)[:2]
            other, _ = spawn_fake_owner(other_home)[:2]
            sibling, _ = spawn_fake_owner(spaced_sibling)[:2]
            try:
                pids = mcp_tools_ready.owner_pids_for(fx_home)
                self.assertIn(proc.pid, pids)
                self.assertNotIn(other.pid, pids)
                self.assertNotIn(sibling.pid, pids)
                self.assertIn(proc.pid, mcp_tools_ready.owner_pids_for(os.fsencode(fx_home)))
            finally:
                for owner in (proc, other, sibling):
                    if owner.poll() is None:
                        owner.kill()
                        owner.wait()

    def test_the_fixture_thread_is_joined_before_its_socket_closes(self) -> None:
        # The deep review of #6802: the serve_forever thread was never kept,
        # so nothing waited for it before the socket closed.
        import http.server
        import threading
        from unittest import mock

        real_serve = http.server.ThreadingHTTPServer.serve_forever
        real_join = threading.Thread.join
        real_close = http.server.ThreadingHTTPServer.server_close
        serving_threads: list[threading.Thread] = []
        joined: list[threading.Thread] = []
        unjoined_at_close: list[threading.Thread] = []

        def recording_serve(server, *args, **kwargs):
            serving_threads.append(threading.current_thread())
            return real_serve(server, *args, **kwargs)

        def recording_join(thread, *args, **kwargs):
            real_join(thread, *args, **kwargs)
            joined.append(thread)

        def checking_close(server):
            unjoined_at_close.extend(thread for thread in serving_threads if thread not in joined)
            real_close(server)

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            run_base = root / "runs"
            run_base.mkdir()
            fake_fx = root / "fake_fx.py"
            write_fake_fx_script(fake_fx)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            with (
                mock.patch.object(http.server.ThreadingHTTPServer, "serve_forever", recording_serve),
                mock.patch.object(threading.Thread, "join", recording_join),
                mock.patch.object(http.server.ThreadingHTTPServer, "server_close", checking_close),
            ):
                mcp_tools_ready.run_one(str(fake_fx), 1, fixture, sys.executable, base_dir=run_base)
        self.assertEqual(len(serving_threads), 1)
        self.assertEqual(unjoined_at_close, [])
        self.assertFalse(serving_threads[0].is_alive())

    def test_two_requests_at_once_get_different_steps(self) -> None:
        # The deep review of #6802: handler threads read and grew `arrivals`
        # without a lock, so two requests could both take step 0. The tracer
        # holds the first request that reaches `arrivals.append` until the
        # other request reaches the lock or `arrivals.append` too.
        import linecache
        import threading

        hold_deadline_s = 10.0
        arrived = threading.Condition()
        arrived_threads: set[int] = set()
        holder: int | None = None

        def hold_at_the_append(frame, event, arg):
            nonlocal holder
            if event != "line":
                return hold_at_the_append
            line = linecache.getline(frame.f_code.co_filename, frame.f_lineno).strip()
            at_append = line.startswith("arrivals.append")
            if not (at_append or line.startswith("with lock")):
                return hold_at_the_append
            with arrived:
                arrived_threads.add(threading.get_ident())
                arrived.notify_all()
                if at_append and holder is None:
                    holder = threading.get_ident()
                    arrived.wait_for(lambda: len(arrived_threads) >= 2, timeout=hold_deadline_s)
            return hold_at_the_append

        def trace_do_post(frame, event, arg):
            if event == "call" and frame.f_code.co_name == "do_POST" and frame.f_code.co_filename == mcp_tools_ready.__file__:
                return hold_at_the_append
            return None

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = pathlib.Path(tmp)
            run_base = root / "runs"
            run_base.mkdir()
            replies = root / "replies.json"
            fake_fx = root / "fake_fx.py"
            fake_fx.write_text(
                f"#!{sys.executable}\n"
                "import json, os, threading, urllib.request\n"
                "chat = os.environ['FX_TEST_GATEWAY_CHAT_URL']\n"
                "replies = []\n"
                "def post():\n"
                "    request = urllib.request.Request(chat, data=b'{\"mcp_s0_echo\": true}', method='POST')\n"
                "    replies.append(urllib.request.urlopen(request).read().decode())\n"
                "posts = [threading.Thread(target=post) for _ in range(2)]\n"
                "for thread in posts: thread.start()\n"
                "for thread in posts: thread.join()\n"
                f"open({str(replies)!r}, 'w').write(json.dumps(replies))\n"
            )
            fake_fx.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            threading.settrace(trace_do_post)
            try:
                mcp_tools_ready.run_one(str(fake_fx), 0, fixture, sys.executable, base_dir=run_base)
            finally:
                threading.settrace(None)
            bodies = json.loads(replies.read_text())
        self.assertEqual(len(bodies), 2)
        self.assertEqual(sorted("tool-call" in body for body in bodies), [False, True])

    def test_run_one_rejects_a_missing_base_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prev_cwd = os.getcwd()
            os.chdir(root)
            try:
                with self.assertRaises(TypeError):
                    mcp_tools_ready.run_one("fx", 1, root / "noop.mjs", sys.executable, base_dir=None)
                self.assertFalse((root / "None").exists())
            finally:
                os.chdir(prev_cwd)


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
    # The deep review of #5000: os.kill(pid, 0) alone took a zombie for a
    # running process, so under a subreaper that reaps late the poll waited
    # out its deadline for a grandchild that had exited.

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


if __name__ == "__main__":
    unittest.main()
