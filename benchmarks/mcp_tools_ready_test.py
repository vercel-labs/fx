#!/usr/bin/env python3

import gc
import importlib.util
import inspect
import json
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


DEFAULT_MODULE_PATH = pathlib.Path(__file__).with_name("mcp_tools_ready.py")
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


def poll_process_gone(pid: int, deadline_s: float = CHILD_DEATH_DEADLINE_S) -> bool:
    # A process cannot wait for the death of a process that is not its own child, so a bounded poll is the only way.
    deadline = time.monotonic() + deadline_s
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(CHILD_DEATH_POLL_INTERVAL_S)
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def write_fake_fx_script(path: pathlib.Path, *, zero_timestamps: bool = False) -> None:
    ts = "0" if zero_timestamps else "10"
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
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "hang_with_grandchild.sh"
            grandchild_pid_file = root / "grandchild.pid"
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, sys, time; "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(10)' "
                f"'{grandchild_pid_file}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            before_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))

            kwargs = {}
            if "timeout_s" in inspect.signature(mcp_tools_ready.run_one).parameters:
                kwargs["timeout_s"] = 0.4

            started = time.monotonic()
            try:
                with self.assertRaises(subprocess.TimeoutExpired):
                    mcp_tools_ready.run_one(str(fake_bin), 1, fixture, sys.executable, **kwargs)
                elapsed = time.monotonic() - started
                self.assertLess(elapsed, TIGHT_TIMEOUT_CEILING_S)
                self.assertTrue(grandchild_pid_file.exists(), "grandchild pid file was not written before timeout")
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after timeout",
                )
                after_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
                self.assertEqual(after_dirs - before_dirs, set())
            finally:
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
                f"s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[2]); s.sendall(b\"1\"); s.close(); "
                f"time.sleep(10)' "
                f"'{grandchild_pid_file}' '{ready_sock_path}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            before_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(OWNER_READY_DEADLINE_S)

            orig_communicate = subprocess.Popen.communicate

            def interrupting_communicate(proc_self, input=None, timeout=None):
                subprocess.Popen.communicate = orig_communicate
                conn, _ = ready_srv.accept()
                try:
                    if not conn.recv(1):
                        raise AssertionError("grandchild closed signal socket without sending")
                finally:
                    conn.close()
                raise KeyboardInterrupt()

            subprocess.Popen.communicate = interrupting_communicate
            try:
                with self.assertRaises(KeyboardInterrupt):
                    mcp_tools_ready.run_one(str(fake_bin), 1, fixture, sys.executable)
                self.assertTrue(grandchild_pid_file.exists())
                grandchild_pid = int(grandchild_pid_file.read_text().strip())
                self.assertTrue(
                    poll_process_gone(grandchild_pid),
                    f"grandchild {grandchild_pid} still alive after KeyboardInterrupt cleanup",
                )
                after_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
                self.assertEqual(after_dirs - before_dirs, set())
            finally:
                subprocess.Popen.communicate = orig_communicate
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_timeout_bounds_drain_wait_when_setsid_grandchild_holds_pipes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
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
            before_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))

            ready_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            ready_srv.bind(str(ready_sock_path))
            ready_srv.listen(1)
            ready_srv.settimeout(OWNER_READY_DEADLINE_S)

            orig_communicate = subprocess.Popen.communicate

            def await_setsid_then_communicate(proc_self, input=None, timeout=None):
                if timeout is not None:
                    subprocess.Popen.communicate = orig_communicate
                    conn, _ = ready_srv.accept()
                    try:
                        if not conn.recv(1):
                            raise AssertionError("setsid grandchild closed signal socket without sending")
                    finally:
                        conn.close()
                return orig_communicate(proc_self, input=input, timeout=timeout)

            timeout_s = 0.3
            subprocess.Popen.communicate = await_setsid_then_communicate
            started = time.monotonic()
            try:
                with warnings.catch_warnings(record=True) as caught:
                    warnings.simplefilter("always", ResourceWarning)
                    with self.assertRaises(subprocess.TimeoutExpired):
                        mcp_tools_ready.run_one(str(fake_bin), 1, fixture, sys.executable, timeout_s=timeout_s)
                    gc.collect()
                elapsed = time.monotonic() - started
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
                after_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
                self.assertEqual(after_dirs - before_dirs, set())
            finally:
                subprocess.Popen.communicate = orig_communicate
                ready_srv.close()
                if grandchild_pid_file.exists():
                    try:
                        os.kill(int(grandchild_pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_keep_trace_keeps_dir_on_success_and_removes_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_fx = root / "fake_fx.py"
            write_fake_fx_script(fake_fx, zero_timestamps=False)
            fixture = root / "noop.mjs"
            fixture.write_text("")

            before_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
            res = mcp_tools_ready.run_one(str(fake_fx), 1, fixture, sys.executable, keep_trace=True)
            kept_root = pathlib.Path(res["root"])
            try:
                self.assertTrue(kept_root.is_dir())
                self.assertTrue((kept_root / "trace.log").is_file())
            finally:
                if kept_root.exists():
                    for p in sorted(kept_root.rglob("*"), reverse=True):
                        if p.is_file() or p.is_symlink():
                            p.unlink()
                        elif p.is_dir():
                            p.rmdir()
                    kept_root.rmdir()

            with self.assertRaises(FileNotFoundError):
                mcp_tools_ready.run_one(str(root / "missing-fx"), 1, fixture, sys.executable, keep_trace=True)
            after_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
            self.assertEqual(after_dirs - before_dirs, set())

    def test_owner_connect_delta_ms_is_zero_when_both_timestamps_are_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_fx = root / "fake_fx_zero.py"
            write_fake_fx_script(fake_fx, zero_timestamps=True)
            fixture = root / "noop.mjs"
            fixture.write_text("")

            res = mcp_tools_ready.run_one(str(fake_fx), 1, fixture, sys.executable)
            self.assertIsNotNone(res["owner_connect_delta_ms"])
            self.assertEqual(res["owner_connect_delta_ms"], 0)


if __name__ == "__main__":
    unittest.main()
