"""Checks scripts/child_process.py, the one way a script starts a child
process, through the scripts that use it: each child's group is stopped on
every way out, every wait has a time limit, and no script starts a child
another way."""

from __future__ import annotations

import ast
import os
import pathlib
import select
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from unittest import mock

from scripts import check_boundaries, check_unused_imports, child_process, fuzz_nightly, zig_facts

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
# How long a test waits for a child to write its pid, for a stopped process
# to be gone, and for a signalled script to end.
PID_SECONDS = 10
GONE_SECONDS = 5
END_SECONDS = 15
# A child that writes its pid to "$1", then waits; and one whose own child,
# in the background, writes its pid and holds the output pipes open.
CHILD = "echo $$ > \"$1\"; exec sleep 20"
GRANDCHILD = "sleep 20 & echo $! > \"$1\"; wait"

# The ways Python starts another program, by module.
SPAWNERS = {
    "subprocess": {"run", "Popen", "call", "check_call", "check_output", "getoutput", "getstatusoutput"},
    "os": {"system", "popen", "fork", "forkpty", "posix_spawn", "posix_spawnp"},
    "asyncio": {"create_subprocess_exec", "create_subprocess_shell"},
    "pty": {"fork", "spawn"},
}


def spawns(module: str, name: str) -> bool:
    return name in SPAWNERS.get(module, ()) or (module == "os" and name.startswith(("exec", "spawn")))


def starts(source: bytes, shown: str) -> list[str]:
    """Each place in `source` that names a way to start another program,
    outside a type annotation, as `shown:line: module.name`."""
    tree = ast.parse(source, filename=shown)
    modules = {alias.asname or alias.name: alias.name for node in ast.walk(tree) if isinstance(node, ast.Import) for alias in node.names}
    annotations = [node.annotation for node in ast.walk(tree) if isinstance(node, (ast.arg, ast.AnnAssign)) and node.annotation]
    annotations += [node.returns for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.returns]
    typed = {id(part) for annotation in annotations for part in ast.walk(annotation)}
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module in SPAWNERS:
            found += [f"{shown}:{node.lineno}: {node.module}.{alias.name}" for alias in node.names if spawns(node.module, alias.name)]
        elif isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id in modules and id(node) not in typed:
            if spawns(modules[node.value.id], node.attr):
                found.append(f"{shown}:{node.lineno}: {modules[node.value.id]}.{node.attr}")
    return found


def alive(pid: int) -> bool:
    """Whether `pid` runs. A zombie counts as gone, since some sandboxes have
    no first process that reaps orphans."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True, timeout=10).stdout.strip()
    return state != "" and not state.startswith("Z")


def gone(pid: int) -> bool:
    """Whether `pid` is gone within GONE_SECONDS: SIGKILL ends a process soon
    after it is sent, not at once."""
    deadline = time.monotonic() + GONE_SECONDS
    while alive(pid):
        if time.monotonic() > deadline:
            return False
        time.sleep(0.02)
    return True


def read_pid(fifo: pathlib.Path) -> int:
    """The pid a child writes to `fifo`. The test holds a write end too, so
    the read waits for the child's line and never meets an early end."""
    fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
    try:
        ready, _, _ = select.select([fd], [], [], PID_SECONDS)
        if not ready:
            raise AssertionError(f"no pid in {fifo} after {PID_SECONDS} s")
        return int(os.read(fd, 64).split()[0])
    finally:
        os.close(fd)


class Scratch(unittest.TestCase):
    def setUp(self) -> None:
        self.folder = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.folder)], check=False))
        self.pids: list[int] = []
        self.addCleanup(self.stop_leftovers)

    def stop_leftovers(self) -> None:
        for pid in self.pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def watch(self, pid: int) -> int:
        self.pids.append(pid)
        return pid

    def fifo(self, name: str = "pid") -> pathlib.Path:
        path = self.folder / name
        os.mkfifo(path)
        return path

    def script(self, code: str, *args: str) -> subprocess.Popen:
        """A Python script that runs `code` from the repository, as a script
        under `scripts/` runs."""
        process = subprocess.Popen(
            [sys.executable, "-c", textwrap.dedent(code), *args],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        self.addCleanup(process.wait)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        return process

    def fake(self, name: str, body: str) -> None:
        """A program `name` on PATH, before the real one, that runs `body`."""
        program = self.folder / "bin" / name
        program.parent.mkdir(exist_ok=True)
        program.write_text(f"#!/bin/sh\n{body}\n")
        program.chmod(0o755)
        patch = mock.patch.dict(os.environ, {"PATH": f"{program.parent}{os.pathsep}{os.environ['PATH']}"})
        patch.start()
        self.addCleanup(patch.stop)


class ChildProcessTests(Scratch):
    def test_run_gives_the_output_the_status_and_the_input(self) -> None:
        done = child_process.run(["sh", "-c", "cat; echo err >&2; exit 3"], timeout_s=10, input="in\n", text=True)
        self.assertEqual(("in\n", "err\n", 3), (done.stdout, done.stderr, done.returncode))
        with self.assertRaises(subprocess.CalledProcessError) as failed:
            child_process.run(["sh", "-c", "echo out; exit 4"], timeout_s=10, check=True)
        self.assertEqual((4, b"out\n"), (failed.exception.returncode, failed.exception.output))

    def test_run_needs_a_time_limit(self) -> None:
        with self.assertRaises(TypeError):
            child_process.run(["true"])

    def test_a_time_limit_stops_a_grandchild_that_holds_the_pipes(self) -> None:
        pid_file = self.folder / "pid"
        began = time.monotonic()
        with self.assertRaisesRegex(zig_facts.FactsError, "did not finish in 1 s"):
            zig_facts.zig_run(["sh", "-c", GRANDCHILD, "sh", str(pid_file)], 1)
        pid = self.watch(int(pid_file.read_text()))
        self.assertLess(time.monotonic() - began, 1 + child_process.STOP_GRACE_SECONDS)
        self.assertTrue(gone(pid), "the grandchild still runs")

    def test_the_output_before_a_time_limit_is_kept(self) -> None:
        with self.assertRaises(subprocess.TimeoutExpired) as late:
            child_process.run(["sh", "-c", "echo early; exec sleep 20"], timeout_s=0.5, text=True)
        self.assertEqual("early\n", late.exception.output)

    def test_sigterm_and_sighup_stop_the_child_and_end_the_script_as_they_would(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=signum.name):
                fifo = self.fifo(signum.name)
                script = self.script(
                    """
                    import sys
                    from scripts import zig_facts
                    zig_facts.zig_run(["sh", "-c", sys.argv[1], "sh", sys.argv[2]], 60)
                    print("the script went on")
                    """,
                    CHILD,
                    str(fifo),
                )
                pid = self.watch(read_pid(fifo))
                script.send_signal(signum)
                output, _ = script.communicate(timeout=END_SECONDS)
                self.assertEqual(-signum, script.returncode, output)
                self.assertTrue(gone(pid), "the child still runs")

    def test_ctrl_c_stops_the_fuzzer_group(self) -> None:
        fifo = self.fifo()
        script = self.script(
            """
            import pathlib, sys
            from scripts import fuzz_nightly
            fuzz_nightly.run_process(["sh", "-c", sys.argv[1], "sh", sys.argv[2]], pathlib.Path("."), 60)
            """,
            GRANDCHILD,
            str(fifo),
        )
        pid = self.watch(read_pid(fifo))
        script.send_signal(signal.SIGINT)
        output, _ = script.communicate(timeout=END_SECONDS)
        self.assertIn("KeyboardInterrupt", output)
        self.assertTrue(gone(pid), "the fuzzer's child still runs")

    def test_a_signal_the_script_handles_keeps_its_handler(self) -> None:
        fifo = self.fifo()
        script = self.script(
            """
            import sys
            from scripts import child_process
            from scripts.pgso.model import PgsoError
            from scripts.pgso.runner import cancellation_guard
            with cancellation_guard():
                try:
                    child_process.run(["sh", "-c", sys.argv[1], "sh", sys.argv[2]], timeout_s=60)
                except PgsoError as error:
                    print(error)
            """,
            CHILD,
            str(fifo),
        )
        pid = self.watch(read_pid(fifo))
        script.send_signal(signal.SIGTERM)
        output, _ = script.communicate(timeout=END_SECONDS)
        self.assertEqual((0, "pipeline cancelled by SIGTERM\n"), (script.returncode, output))
        self.assertTrue(gone(pid), "the child still runs")

    def test_ctrl_c_is_not_held_by_a_pipe_that_a_process_outside_the_group_holds(self) -> None:
        # The gate of #4410: leaving the block closed the pipes, and a close
        # waits for a read that another thread is in, which a process that
        # left the group can hold open for as long as it runs.
        fifo = self.fifo()
        script = self.script(
            """
            import subprocess, sys, threading
            from scripts import child_process
            outside = "import os, sys, time; os.setsid(); open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(20)"
            # The outside process keeps only the child's stdout, the pipe
            # under test, and none of the test's own.
            child = f"import subprocess, sys; subprocess.Popen([sys.executable, '-c', {outside!r}, sys.argv[1]], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL)"
            with child_process.started([sys.executable, "-c", child, sys.argv[1]], stdout=subprocess.PIPE) as process:
                process.wait()
                reader = threading.Thread(target=process.stdout.read, daemon=True)
                reader.start()
                print("reading", flush=True)
                reader.join()
            """,
            str(fifo),
        )
        self.watch(read_pid(fifo))
        self.assertEqual("reading\n", script.stdout.readline())
        time.sleep(0.3)
        script.send_signal(signal.SIGINT)
        sent = time.monotonic()
        try:
            output, _ = script.communicate(timeout=END_SECONDS)
        except subprocess.TimeoutExpired:
            self.fail(f"the script still runs {END_SECONDS} s after Ctrl-C")
        self.assertLess(time.monotonic() - sent, child_process.STOP_GRACE_SECONDS)
        self.assertIn("KeyboardInterrupt", output)

    def test_leaving_the_block_stops_what_is_left_of_the_group(self) -> None:
        pid_file = self.folder / "pid"
        # The grandchild ignores SIGTERM, and its parent ends at once.
        left = "(trap '' TERM; exec sleep 20) & echo $! > \"$1\""
        with child_process.started(["sh", "-c", left, "sh", str(pid_file)]) as process:
            process.wait()
            pid = self.watch(int(pid_file.read_text()))
            self.assertTrue(alive(pid))
        self.assertTrue(gone(pid), "the grandchild still runs")

    def test_ctrl_c_while_the_child_starts_stops_it_once_the_wait_begins(self) -> None:
        start = child_process.start
        pids = []

        def start_then_ctrl_c(*args: object, **options: object) -> subprocess.Popen:
            process = start(*args, **options)
            pids.append(self.watch(process.pid))
            signal.raise_signal(signal.SIGINT)
            return process

        with mock.patch.object(child_process, "start", start_then_ctrl_c):
            with self.assertRaises(KeyboardInterrupt):
                child_process.run(["sleep", "20"], timeout_s=60)
        self.assertTrue(gone(pids[0]), "the child still runs")
        self.assertIs(signal.default_int_handler, signal.getsignal(signal.SIGINT))

    def test_a_signal_is_kept_while_the_child_starts_or_stops(self) -> None:
        calls = []
        handlers = {signal.SIGINT: lambda signum, _frame: calls.append(signum), signal.SIGTERM: signal.SIG_DFL}
        signals = child_process._Signals(handlers)
        signals.receive(signal.SIGINT, None)
        self.assertEqual([], calls)
        signals.arm()
        self.assertEqual([signal.SIGINT], calls)
        # A handler that does not raise leaves the wait armed.
        signals.receive(signal.SIGINT, None)
        self.assertEqual([signal.SIGINT, signal.SIGINT], calls)
        signals.disarm()
        signals.receive(signal.SIGTERM, None)
        self.assertEqual((signal.SIGTERM, None), (signals.kept, signals.ended))
        armed = child_process._Signals(handlers)
        armed.arm()
        with self.assertRaises(child_process._Ended):
            armed.receive(signal.SIGTERM, None)
        armed.receive(signal.SIGINT, None)
        self.assertEqual((None, signal.SIGTERM, 2), (armed.kept, armed.ended, len(calls)))


class TimeLimitTests(Scratch):
    def test_check_boundaries_fails_when_git_does_not_end(self) -> None:
        self.fake("git", "exec sleep 20")
        with mock.patch.object(check_boundaries, "GIT_SECONDS", 0.5):
            with self.assertRaisesRegex(check_boundaries.CheckError, r"^git ls-files did not finish in 0\.5 s$"):
                check_boundaries.Tree(self.folder).files("src")

    def test_check_unused_imports_fails_when_git_does_not_end(self) -> None:
        self.fake("git", "exec sleep 20")
        with mock.patch.object(check_unused_imports, "GIT_SECONDS", 0.5):
            with self.assertRaisesRegex(SystemExit, r"^git ls-files did not finish in 0\.5 s$"):
                check_unused_imports.tracked_zig_files(self.folder)

    def test_a_gh_that_does_not_end_fails_the_report(self) -> None:
        self.fake("gh", "exec sleep 20")
        with mock.patch.object(fuzz_nightly, "GH_SECONDS", 0.5):
            with self.assertRaisesRegex(fuzz_nightly.FuzzNightlyError, r"^gh issue did not finish in 0\.5 s$"):
                fuzz_nightly.run_gh(["issue", "list"], None)


class OneWayTests(unittest.TestCase):
    def test_scripts_start_children_only_through_child_process(self) -> None:
        found = []
        for path in sorted(SCRIPTS.rglob("*.py")):
            relative = path.relative_to(ROOT)
            if "tests" in relative.parts or path.name.startswith("test_") or path == SCRIPTS / "child_process.py":
                continue
            found += starts(path.read_bytes(), str(relative))
        self.assertEqual([], found, "start each child with scripts/child_process.py")

    def test_the_check_finds_each_way_to_start_a_child(self) -> None:
        for module, names in SPAWNERS.items():
            for name in names:
                self.assertTrue(spawns(module, name))
        self.assertTrue(spawns("os", "execvp") and spawns("os", "spawnlp"))
        self.assertFalse(spawns("subprocess", "PIPE") or spawns("os", "environ"))
        source = textwrap.dedent(
            """
            import functools
            import os
            import subprocess as sp
            from subprocess import PIPE, check_output
            def f(p: sp.Popen) -> sp.Popen:
                q: sp.Popen = p
                functools.partial(sp.run, ["git"])
                return os.posix_spawn
            """
        ).encode()
        self.assertEqual(
            ["x.py:5: subprocess.check_output", "x.py:8: subprocess.run", "x.py:9: os.posix_spawn"],
            sorted(starts(source, "x.py"), key=lambda line: int(line.split(":")[1])),
        )


if __name__ == "__main__":
    unittest.main()
