#!/usr/bin/env python3

import gc
import importlib.util
import inspect
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest


DEFAULT_MODULE_PATH = pathlib.Path(__file__).with_name("mcp_tools_ready.py")
CHILD_DEATH_POLL_INTERVAL_S = 0.02
CHILD_DEATH_DEADLINE_S = 1.0
OWNER_READY_DEADLINE_S = 5.0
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
    ready_file: pathlib.Path | None = None,
    padding: str = "",
) -> subprocess.Popen:
    if ignore_term:
        code = (
            "import pathlib, signal, sys, time; "
            "marker, ready = sys.argv[1], sys.argv[2]; "
            "signal.signal(signal.SIGTERM, lambda *_: pathlib.Path(marker).write_text('TERM')); "
            "pathlib.Path(ready).write_text('READY'); "
            "time.sleep(30)"
        )
        args = [sys.executable, "-c", code, str(term_marker), str(ready_file)]
    else:
        args = [sys.executable, "-c", "import time; time.sleep(30)"]
    if padding:
        args.append(padding)
    args.extend(["--fx-internal-mcp-owner", str(fx_home)])
    return subprocess.Popen(
        args,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )


def poll_process_gone(pid: int, deadline_s: float = CHILD_DEATH_DEADLINE_S) -> bool:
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

            proc_a = spawn_fake_owner(fx_home_a, padding="--pad-" + ("x" * 120))
            proc_b = spawn_fake_owner(fx_home_b, padding="--pad-" + ("y" * 120))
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
            ready_file = root / "owner-ready"

            proc_a = spawn_fake_owner(fx_home_a, ignore_term=True, term_marker=marker, ready_file=ready_file)
            proc_b = spawn_fake_owner(fx_home_b)
            try:
                deadline = time.monotonic() + OWNER_READY_DEADLINE_S
                while time.monotonic() < deadline and not ready_file.exists():
                    time.sleep(CHILD_DEATH_POLL_INTERVAL_S)
                self.assertTrue(ready_file.exists(), "fake owner did not register SIGTERM handler before deadline")

                mcp_tools_ready.wait_or_stop_owner(fx_home_a, grace_s=0.1)
                rc_a = proc_a.wait(timeout=2.0)
                self.assertEqual(rc_a, -signal.SIGKILL)
                self.assertEqual(marker.read_text(), "TERM")
                self.assertIsNone(proc_b.poll())
            finally:
                for proc in (proc_a, proc_b):
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()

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
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_bin = root / "interrupt_with_grandchild.sh"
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

            orig_communicate = subprocess.Popen.communicate

            def interrupting_communicate(proc_self, input=None, timeout=None):
                subprocess.Popen.communicate = orig_communicate
                deadline = time.monotonic() + OWNER_READY_DEADLINE_S
                while time.monotonic() < deadline and not grandchild_pid_file.exists():
                    time.sleep(CHILD_DEATH_POLL_INTERVAL_S)
                if not grandchild_pid_file.exists():
                    raise AssertionError("grandchild pid file was not written before KeyboardInterrupt")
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
            fake_bin.write_text(
                f"#!/bin/sh\n"
                f"{sys.executable} -c 'import os, pathlib, sys, time; os.setsid(); "
                f"pathlib.Path(sys.argv[1]).write_text(str(os.getpid())); time.sleep(10)' "
                f"'{grandchild_pid_file}' &\n"
                f"sleep 10\n"
            )
            fake_bin.chmod(0o755)
            fixture = root / "noop.mjs"
            fixture.write_text("")
            before_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))

            timeout_s = 0.3
            started = time.monotonic()
            try:
                with self.assertRaises(subprocess.TimeoutExpired):
                    mcp_tools_ready.run_one(str(fake_bin), 1, fixture, sys.executable, timeout_s=timeout_s)
                elapsed = time.monotonic() - started
                self.assertLess(
                    elapsed,
                    timeout_s + mcp_tools_ready.PROC_DRAIN_WAIT_S + SETSID_DRAIN_SLACK_S,
                )
                after_dirs = set(pathlib.Path("/tmp").glob("fx-mcp-ready-*"))
                self.assertEqual(after_dirs - before_dirs, set())
                gc.collect()
            finally:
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
