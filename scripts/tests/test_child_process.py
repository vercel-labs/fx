"""Checks scripts/child_process.py, the one way a script starts a child
process, through the scripts that use it: each child's group is stopped on
every way out, every wait has a time limit, and no script starts a child
another way."""

from __future__ import annotations

import argparse
import array
import ast
import contextlib
import gc
import io
import os
import pathlib
import re
import select
import signal
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import warnings
from unittest import mock

from scripts import check_boundaries, check_unused_imports, child_process, fuzz_nightly, zig_facts
from scripts.pgso import distributed
from scripts.tests import process_state
from scripts.tests.sigterm import default_sigterm
from scripts.zig_imports import display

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
    "asyncio.subprocess": {"create_subprocess_exec", "create_subprocess_shell"},
    "pty": {"fork", "spawn"},
}


def spawns(module: str, name: str) -> bool:
    return name in SPAWNERS.get(module, ()) or (module == "os" and name.startswith(("exec", "spawn")))


def dotted(node: ast.AST) -> str | None:
    """`a.b.c` for a name or a chain of attributes on one, else None."""
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute) and (base := dotted(node.value)) is not None:
        return f"{base}.{node.attr}"
    return None


def imported_modules(tree: ast.AST) -> dict[str, str]:
    """Each name `tree` binds to a module, and that module: `import a.b`
    binds `a`, `import a.b as c` binds `c` to `a.b`, and `from a import b`
    binds `b` when `a.b` is a module that starts programs."""
    modules = {}
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                head = alias.name.split(".")[0]
                modules[alias.asname or head] = alias.name if alias.asname else head
        elif isinstance(node, ast.ImportFrom) and node.module:
            for alias in node.names:
                if f"{node.module}.{alias.name}" in SPAWNERS:
                    modules[alias.asname or alias.name] = f"{node.module}.{alias.name}"
    return modules


def starts(source: bytes, shown: str) -> list[str]:
    """Each place in `source` that names a way to start another program,
    outside a type annotation, as `shown:line: module.name`. A wildcard
    import of a module that starts programs counts too."""
    tree = ast.parse(source, filename=shown)
    modules = imported_modules(tree)
    annotations = [node.annotation for node in ast.walk(tree) if isinstance(node, (ast.arg, ast.AnnAssign)) and node.annotation]
    annotations += [node.returns for node in ast.walk(tree) if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.returns]
    typed = {id(part) for annotation in annotations for part in ast.walk(annotation)}
    found = []
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module in SPAWNERS:
            found += [f"{shown}:{node.lineno}: {node.module}.{alias.name}" for alias in node.names if alias.name == "*" or spawns(node.module, alias.name)]
        elif isinstance(node, ast.Attribute) and id(node) not in typed and (base := dotted(node.value)) is not None:
            head, _, rest = base.partition(".")
            if head in modules:
                module = f"{modules[head]}.{rest}" if rest else modules[head]
                if spawns(module, node.attr):
                    found.append(f"{shown}:{node.lineno}: {module}.{node.attr}")
    return found


def to_main(signum: int) -> None:
    """Sends `signum` to this process's main thread, as the system gives a
    signal to a script that has no other thread. A test process can hold
    threads that other tests left, and one of them could take a signal sent
    to the whole process while the main thread holds the signals."""
    signal.pthread_kill(threading.main_thread().ident, signum)


def handlers() -> dict[int, object]:
    """This process's actions for the signals that the tests change."""
    return {signum: signal.getsignal(signum) for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)}


def alive(pid: int) -> bool:
    """Whether `pid` runs. A zombie counts as gone, since some sandboxes have
    no first process that reaps orphans (scripts/tests/process_state.py)."""
    return process_state.running(pid)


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
        # The first cleanup runs last, after every restore: a later test in
        # this process runs with the actions that this one leaves.
        found = handlers()
        self.addCleanup(lambda: self.assertEqual(found, handlers(), "the test left a signal's action changed"))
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

    def test_text_that_is_not_utf8_is_kept_and_shown_as_bytes(self) -> None:
        # A strict decode would raise UnicodeDecodeError here, in the caller,
        # and the text would be lost.
        done = child_process.run(["sh", "-c", r"printf 'out \376\n'; printf 'bad \377 byte\n' >&2"], timeout_s=10, text=True)
        named = child_process.run(["sh", "-c", r"printf 'bad \377 byte\n' >&2"], timeout_s=10, text=True, errors="replace")
        self.assertEqual(("out \udcfe\n", "bad \udcff byte\n"), (done.stdout, done.stderr))
        self.assertEqual("bad \\xff byte", display(done.stderr.strip()))
        # A caller that names its own `errors` keeps them.
        self.assertEqual("bad \ufffd byte\n", named.stderr)

    def test_a_str_for_a_child_in_bytes_mode_is_refused(self) -> None:
        # As `subprocess.run` refuses it. The refusal stops the child with
        # SIGTERM, before the SIGKILL after the grace (FXC-4305).
        began = time.monotonic()
        with self.assertRaises(TypeError), default_sigterm():
            child_process.run(["cat"], timeout_s=10, input="in")
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_a_feed_to_a_child_with_no_stdin_pipe_says_so_for_text_and_bytes(self) -> None:
        # The #4559 gate (N3): a str gave a TypeError about text mode.
        for data in ("in", b"in"):
            with self.subTest(data=data), child_process.started(["true"], stdout=subprocess.PIPE) as child:
                with self.assertRaisesRegex(ValueError, "no stdin pipe"):
                    child.feed(data)
                child.read("stdout", lambda chunk: None)
                self.assertTrue(child.wait(10))
                child.finish()

    def test_a_refused_feed_leaves_the_stdin_pipe_to_a_later_feed(self) -> None:
        # The #4586 gate (M1): the refused str took the pipe, so the bytes
        # that followed were refused too and cat never saw its input end.
        # Then (run 2): a number or a list took the pipe before memoryview
        # refused it. A view whose bytes are not in one piece could not be
        # written, and took the pipe too.
        seen = []
        with child_process.started(["cat"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            for refused in ("in", 123, ["x"], memoryview(b"abcd")[::2]):
                with self.subTest(refused=refused), self.assertRaises(TypeError):
                    child.feed(refused)
            child.feed(b"in")
            child.read("stdout", seen.append)
            self.assertTrue(child.wait(10))
            child.finish()
        self.assertEqual(b"in", b"".join(seen))

    def test_a_feed_of_a_buffer_that_is_not_bytes_sends_all_its_bytes(self) -> None:
        # The #4586 gate (N4): an array of 4-byte items sent a quarter of its
        # bytes, because each write's byte count cut the view by items. The
        # array is four writes of items long, so this holds whatever the
        # platform's write size is.
        data = array.array("i", range(4 * child_process.WRITE_BYTES))
        seen = []
        with child_process.started(["cat"], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            child.feed(data)
            child.read("stdout", seen.append)
            self.assertTrue(child.wait(10))
            child.finish()
        self.assertEqual(data.tobytes(), b"".join(seen))

    def test_run_needs_a_time_limit(self) -> None:
        with self.assertRaises(TypeError):
            child_process.run(["true"])

    def test_text_read_from_one_child_goes_to_another_unchanged(self) -> None:
        # The deep review of #4577: `read` kept the byte as a surrogate, but
        # `feed` encoded with the pipe's strict errors and raised
        # UnicodeEncodeError.
        read = child_process.run(["sh", "-c", r"printf 'bad \377\n'"], timeout_s=10, text=True).stdout
        self.assertEqual("bad \udcff\n", read)
        fed = child_process.run(["od", "-An", "-tx1"], timeout_s=10, text=True, input=read)
        self.assertEqual(["62", "61", "64", "20", "ff", "0a"], fed.stdout.split())
        # A caller that names its own `errors` keeps them for the input too.
        named = child_process.run(["od", "-An", "-tx1"], timeout_s=10, text=True, input=read, errors="replace")
        self.assertEqual(["62", "61", "64", "20", "3f", "0a"], named.stdout.split())

    def test_an_empty_errors_name_is_the_caller_s_as_subprocess_takes_it(self) -> None:
        # The deep review of #4577: "" counted as no name, so the output was
        # decoded with "surrogateescape" where `subprocess` refuses the name.
        argv = ["sh", "-c", r"printf 'bad \377\n'"]
        with self.assertRaises(LookupError):
            subprocess.run(argv, capture_output=True, text=True, errors="", timeout=10)
        with self.assertRaises(LookupError):
            child_process.run(argv, timeout_s=10, text=True, errors="")

    def test_a_time_limit_stops_a_grandchild_that_holds_the_pipes(self) -> None:
        pid_file = self.folder / "pid"
        began = time.monotonic()
        with self.assertRaisesRegex(zig_facts.FactsError, "did not finish in 1 s"), default_sigterm():
            zig_facts.zig_run(["sh", "-c", GRANDCHILD, "sh", str(pid_file)], 1)
        pid = self.watch(int(pid_file.read_text()))
        self.assertLess(time.monotonic() - began, 1 + child_process.STOP_GRACE_SECONDS)
        self.assertTrue(gone(pid), "the grandchild still runs")

    def test_the_output_before_a_time_limit_is_kept(self) -> None:
        began = time.monotonic()
        with self.assertRaises(subprocess.TimeoutExpired) as late, default_sigterm():
            child_process.run(["sh", "-c", "echo early; exec sleep 20"], timeout_s=0.5, text=True)
        self.assertEqual("early\n", late.exception.output)
        # SIGTERM stopped the child, not the SIGKILL after the grace (FXC-4305).
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_sigterm_and_sighup_stop_the_child_and_end_the_script_as_they_would(self) -> None:
        for signum in (signal.SIGTERM, signal.SIGHUP):
            with self.subTest(signal=signum.name):
                fifo = self.fifo(signum.name)
                # A test run started with the signal ignored, as `nohup`
                # starts one with SIGHUP ignored, starts each script with it
                # ignored too. Python keeps an ignored signal ignored, and so
                # does child_process, so the script never ended and the wait
                # timed out. The script sets the signal's default action, which
                # it has when started from a terminal, so the test holds however
                # its run was started. It sets SIGTERM's too, since the stop
                # sends it to the child: a child that kept it ignored outlived
                # it until the SIGKILL after STOP_GRACE_SECONDS (FXC-4211).
                script = self.script(
                    """
                    import signal, sys
                    from scripts import zig_facts
                    signal.signal(signal.SIGTERM, signal.SIG_DFL)
                    signal.signal(int(sys.argv[3]), signal.SIG_DFL)
                    zig_facts.zig_run(["sh", "-c", sys.argv[1], "sh", sys.argv[2]], 60)
                    print("the script went on")
                    """,
                    CHILD,
                    str(fifo),
                    str(int(signum)),
                )
                pid = self.watch(read_pid(fifo))
                began = time.monotonic()
                script.send_signal(signum)
                output, _ = script.communicate(timeout=END_SECONDS)
                self.assertEqual(-signum, script.returncode, output)
                self.assertTrue(gone(pid), "the child still runs")
                self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_ctrl_c_stops_the_fuzzer_group(self) -> None:
        # A test run that a shell starts in the background, as `cmd &`,
        # starts with SIGINT ignored, and so does each script it starts.
        # Python keeps an ignored signal ignored, and so does child_process,
        # so the script never took the Ctrl-C and the wait timed out. The
        # script sets Python's own handler, which it has when started from a
        # terminal, so the test holds however its run was started. It sets
        # SIGTERM's default action too, since the stop sends it to the group
        # (FXC-4211).
        fifo = self.fifo()
        script = self.script(
            """
            import pathlib, signal, sys
            from scripts import fuzz_nightly
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            signal.signal(signal.SIGINT, signal.default_int_handler)
            fuzz_nightly.run_process(["sh", "-c", sys.argv[1], "sh", sys.argv[2]], pathlib.Path("."), 60)
            """,
            GRANDCHILD,
            str(fifo),
        )
        pid = self.watch(read_pid(fifo))
        began = time.monotonic()
        script.send_signal(signal.SIGINT)
        output, _ = script.communicate(timeout=END_SECONDS)
        self.assertIn("KeyboardInterrupt", output)
        self.assertTrue(gone(pid), "the fuzzer's child still runs")
        # Without SIGTERM's default action, the group ran on until the
        # SIGKILL after the grace, and the test still passed (FXC-4268).
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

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
        began = time.monotonic()
        script.send_signal(signal.SIGTERM)
        output, _ = script.communicate(timeout=END_SECONDS)
        self.assertEqual((0, "pipeline cancelled by SIGTERM\n"), (script.returncode, output))
        self.assertTrue(gone(pid), "the child still runs")
        # SIGTERM stopped the child, not the SIGKILL after the grace (FXC-4305).
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_run_refuses_a_time_limit_that_is_not_some_seconds(self) -> None:
        for limit in (None, 0, -1, float("nan"), float("inf")):
            with self.subTest(limit=limit), self.assertRaises(ValueError):
                child_process.run(["true"], timeout_s=limit)

    def test_leaving_the_block_stops_what_is_left_of_the_group(self) -> None:
        pid_file = self.folder / "pid"
        # The grandchild ignores SIGTERM, and its parent ends at once.
        left = "(trap '' TERM; exec sleep 20) & echo $! > \"$1\""
        with child_process.started(["sh", "-c", left, "sh", str(pid_file)]) as child:
            self.assertTrue(child.wait(10))
            pid = self.watch(int(pid_file.read_text()))
            self.assertTrue(alive(pid))
        self.assertTrue(gone(pid), "the grandchild still runs")

    def test_leaving_the_block_never_waits_for_threads_whose_work_ended(self) -> None:
        # A reader is still alive for a moment after its wake. The wait for
        # the readers looked at whether they were alive, so 2 to 5 children
        # in 100 waited out THREAD_GRACE_SECONDS.
        slowest = 0.0
        for _ in range(300):
            began = time.monotonic()
            child_process.run(["true"], timeout_s=10)
            slowest = max(slowest, time.monotonic() - began)
        self.assertLess(slowest, 1, f"the slowest of 300 children took {slowest:.2f} s")

    def test_a_child_whose_end_cannot_be_watched_is_killed_at_once(self) -> None:
        # In a script of its own, so a block that waits for the child forever
        # fails at the limit instead of hanging the tests.
        script = self.script(
            """
            from unittest import mock
            from scripts import child_process

            start_child = child_process.Child._start
            processes = []

            def refuse_the_watch(child):
                raise OSError("no watch")

            def kept(child, argv, options):
                try:
                    start_child(child, argv, options)
                finally:
                    processes.append(child.process)

            with mock.patch.object(child_process.Child, "_watch_exit", refuse_the_watch), mock.patch.object(child_process.Child, "_start", kept):
                try:
                    with child_process.started(["sleep", "20"]):
                        print("the block ran with no watch")
                except OSError as error:
                    print("raised:", error)
            print("returncode:", processes[0].returncode)
            """
        )
        began = time.monotonic()
        try:
            output, _ = script.communicate(timeout=child_process.STOP_GRACE_SECONDS)
        except subprocess.TimeoutExpired:
            self.fail(f"the block still waited for the child after {child_process.STOP_GRACE_SECONDS} s")
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)
        self.assertEqual(["raised: no watch", f"returncode: {-signal.SIGKILL}"], output.splitlines())


class OneOwnerTests(Scratch):
    """The Child starts no thread, so nothing it holds is shared or left: the
    deep review of #4503 found a pipe leaked when a reader thread could not
    start (B3), and a capture read and written by two threads (B4)."""

    def test_a_block_starts_no_thread_and_its_takes_run_on_its_own_thread(self) -> None:
        takers: set[int] = set()
        threads = threading.active_count()
        seen = []
        with child_process.started(["sh", "-c", "cat; echo err >&2"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
            child.read("stdout", lambda chunk: takers.add(threading.get_ident()) or seen.append(chunk))
            child.read("stderr", lambda chunk: takers.add(threading.get_ident()))
            child.feed(b"x" * 300_000)
            seen_threads = threading.active_count()
            self.assertTrue(child.wait(10))
            child.finish()
        self.assertEqual(threads, seen_threads, "the block started a thread")
        self.assertEqual({threading.get_ident()}, takers)
        self.assertEqual(300_000, len(b"".join(seen)))

    def test_a_thread_that_cannot_start_leaks_no_pipe(self) -> None:
        # Every thread but the old watcher fails to start, as when the system
        # has no more threads to give.
        start = threading.Thread.start

        def refuse(thread: threading.Thread) -> None:
            if getattr(getattr(thread, "_target", None), "__name__", "") == "_watch":
                return start(thread)
            raise RuntimeError("can't start new thread")

        fds = set(os.listdir("/dev/fd"))
        with mock.patch.object(threading.Thread, "start", refuse):
            done = child_process.run(["sh", "-c", "cat; echo out"], timeout_s=10, input="in\n", text=True)
        self.assertEqual("in\nout\n", done.stdout)
        gc.collect()
        self.assertEqual(fds, set(os.listdir("/dev/fd")), "a file is still open")

    def test_every_way_out_of_a_block_leaves_no_file_and_no_child(self) -> None:
        class Failed(Exception):
            pass

        def raises(_chunk: object) -> None:
            raise Failed

        def fails(_child: child_process.Child) -> None:
            raise Failed

        ways = {
            "the end": lambda child: child.wait(10),
            "an error in the block": fails,
            "a take that raises": lambda child: child.read("stderr", raises) or child.wait(10),
            "a stream read to its end": lambda child: child.stream("stderr", 10).read(),
        }
        # The child ends at once and leaves a grandchild in its group.
        left = "echo err >&2; sleep 20 </dev/null >/dev/null 2>&1 & echo $! > \"$1\""
        for name, way in ways.items():
            with self.subTest(way=name):
                pid_file = self.folder / name.replace(" ", "-")
                fds = set(os.listdir("/dev/fd"))
                with contextlib.suppress(Failed):
                    with child_process.started(["sh", "-c", left, "sh", str(pid_file)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
                        child.collect("stdout")
                        child.feed(b"in")
                        way(child)
                if pid_file.exists() and pid_file.read_text().strip():
                    self.assertTrue(gone(self.watch(int(pid_file.read_text()))), "the grandchild still runs")
                self.assertEqual(fds, set(os.listdir("/dev/fd")), "a file is still open")

    def test_the_group_is_never_signalled_once_the_child_is_reaped(self) -> None:
        # A reaped child's group id can name another group, so a signal to it
        # could stop processes that are not the script's.
        late = []
        killpg = os.killpg

        def checked(pgid: int, signum: int) -> None:
            try:
                os.waitid(os.P_PID, pgid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            except ChildProcessError:
                late.append(signal.Signals(signum).name)
            killpg(pgid, signum)

        began = time.monotonic()
        with mock.patch.object(child_process.os, "killpg", checked), default_sigterm():
            child_process.run(["true"], timeout_s=10)
            with self.assertRaises(subprocess.TimeoutExpired):
                child_process.run(["sleep", "20"], timeout_s=0.2)
            with child_process.started(["true"]) as child:
                child.stop()
                child.stop()
        self.assertEqual([], late)
        # SIGTERM stopped the sleep, not the SIGKILL after the grace (FXC-4305).
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)


class SignalTests(Scratch):
    """A signal at each step of a child's life, sent by `_step_hook` at that
    exact step: it is acted on once, by the handler the script had, and the
    child's group, its pipes, its threads, and the handlers are all as they
    were before, in a bounded time."""

    STEPS = (
        "swapping SIGINT",
        "swapping SIGTERM",
        "swapping SIGHUP",
        "starting",
        "started",
        "waiting",
        "stopping",
        "draining",
        "closing",
        "restoring SIGINT",
        "restoring SIGTERM",
        "restoring SIGHUP",
        # After the close took the held signals, while it still holds them.
        "closed",
    )
    # How long a block waits for a child that only a signal ends.
    WAIT_SECONDS = 0.5

    def setUp(self) -> None:
        super().setUp()
        for name, seconds in (("STOP_GRACE_SECONDS", 1), ("DRAIN_GRACE_SECONDS", 1)):
            patch = mock.patch.object(child_process, name, seconds)
            patch.start()
            self.addCleanup(patch.stop)
        # A test sets self.originals to the handlers it installs, so the
        # restore keeps its own copy of the ones the test found (FXC-4227).
        found = handlers()
        self.originals = dict(found)
        self.addCleanup(lambda: [signal.signal(signum, handler) for signum, handler in found.items()])

    @contextlib.contextmanager
    def signals_at(self, *plan: tuple[str, int]):
        """Sends each signal of `plan` to this process at its step, in order,
        and fails unless each one was sent."""
        pending = list(plan)

        def hook(step: str) -> None:
            while pending and pending[0][0] == step:
                to_main(pending.pop(0)[1])

        with mock.patch.object(child_process, "_step_hook", hook):
            yield
        self.assertEqual([], pending, "a step never came")

    @contextlib.contextmanager
    def stops_within_grace(self, *raised: type[BaseException]):
        """Fails unless the block starts a stop that ends before
        STOP_GRACE_SECONDS, timed from its SIGTERM: a child that ignored
        SIGTERM ran on until the SIGKILL after the grace, and the test still
        passed (FXC-4334). A block that ends, or ends with one of `raised`,
        the exceptions its signals raise, with no stop fails too, since it
        checked nothing (FXC-4383)."""
        sent: list[float] = []
        terminate = child_process.Child._terminate

        def timed(child: child_process.Child) -> None:
            sent.append(time.monotonic())
            terminate(child)

        with mock.patch.object(child_process.Child, "_terminate", timed):
            try:
                yield
            except raised:
                self.assertTrue(sent, "the block ran no stop")
                raise
            else:
                self.assertTrue(sent, "the block ran no stop")
            finally:
                # Another error says nothing about the stop, but one that ran
                # still must not wait out its grace.
                if sent:
                    self.assertLess(time.monotonic() - sent[0], child_process.STOP_GRACE_SECONDS, "the stop waited for its grace")

    def block(self, pid_file: pathlib.Path) -> None:
        """A child that only a signal ends, with every pipe, as a script
        uses one: its output read while the block waits, and its input
        left to close. A pipe the Child leaves open fails it, though the
        garbage collector would close it."""
        child = None
        with warnings.catch_warnings(record=True) as caught:
            warnings.simplefilter("always", ResourceWarning)
            try:
                with child_process.started(["sh", "-c", GRANDCHILD, "sh", str(pid_file)], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
                    child.collect("stdout")
                    child.wait(self.WAIT_SECONDS)
            finally:
                child = None
                gc.collect()
                self.assertEqual([], [str(warning.message) for warning in caught if issubclass(warning.category, ResourceWarning)])

    def quiet_block(self, pid_file: pathlib.Path, seconds: float) -> None:
        """A child that only a signal ends, with no pipe of the Child's: the
        end reads no output, so a signal whose number waits in the wake pipe
        waits there until the close."""
        with child_process.started(["sh", "-c", GRANDCHILD, "sh", str(pid_file)]) as child:
            child.wait(seconds)

    def assert_nothing_left(self, pid_file: pathlib.Path, fds: set[str]) -> None:
        if pid_file.exists() and pid_file.read_text().strip():
            self.assertTrue(gone(self.watch(int(pid_file.read_text()))), "the grandchild still runs")
        self.assertEqual(self.originals, {signum: signal.getsignal(signum) for signum in self.originals})
        self.assertEqual(fds, set(os.listdir("/dev/fd")), "a file is still open")

    def test_a_signal_at_each_step_is_acted_on_once_and_leaves_nothing(self) -> None:
        class Stopped(Exception):
            pass

        def stop(signum: int, _frame: object) -> None:
            raise Stopped(signum)

        for step in self.STEPS:
            for kind, signum in (("ctrl-c", signal.SIGINT), ("raising", signal.SIGTERM), ("non-raising", signal.SIGHUP)):
                with self.subTest(step=step, kind=kind):
                    calls: list[int] = []
                    signal.signal(signal.SIGINT, signal.default_int_handler)
                    signal.signal(signal.SIGTERM, stop)
                    signal.signal(signal.SIGHUP, lambda number, _frame: calls.append(number))
                    self.originals = {number: signal.getsignal(number) for number in self.originals}
                    pid_file = self.folder / f"{step}-{kind}"
                    fds = set(os.listdir("/dev/fd"))
                    began = time.monotonic()
                    raised = None
                    try:
                        with self.signals_at((step, signum)), self.stops_within_grace(KeyboardInterrupt, Stopped):
                            self.block(pid_file)
                    except (KeyboardInterrupt, Stopped) as error:
                        raised = type(error)
                    expected = {"ctrl-c": KeyboardInterrupt, "raising": Stopped, "non-raising": None}[kind]
                    self.assertIs(expected, raised)
                    self.assertEqual([signal.SIGHUP] if kind == "non-raising" else [], calls)
                    self.assertLess(time.monotonic() - began, self.WAIT_SECONDS + 3)
                    self.assert_nothing_left(pid_file, fds)

    def test_a_signal_with_its_default_action_at_each_step_ends_the_script_and_its_group(self) -> None:
        for step in self.STEPS:
            with self.subTest(step=step):
                pid_file = self.folder / step
                script = self.script(
                    """
                    import os, signal, subprocess, sys, time
                    from scripts import child_process
                    # A run that starts with a signal ignored, as `cmd &`
                    # ignores SIGINT and nohup SIGHUP, passes it on ignored,
                    # and the Child leaves an ignored signal alone: its swap
                    # and restore steps would never come.
                    signal.signal(signal.SIGTERM, signal.SIG_DFL)
                    signal.signal(signal.SIGINT, signal.default_int_handler)
                    signal.signal(signal.SIGHUP, signal.SIG_DFL)
                    child_process.STOP_GRACE_SECONDS = float(sys.argv[4])
                    sent = []
                    def hook(step):
                        if step == sys.argv[1] and not sent:
                            sent.append(step)
                            os.kill(os.getpid(), signal.SIGTERM)
                    child_process._step_hook = hook
                    # The test times the stop from its own SIGTERM: at a step
                    # after the stop began, the stop has already ended, and
                    # its grace with it.
                    terminate = child_process.Child._terminate
                    def timed(child):
                        print("SIGTERM at", time.monotonic(), flush=True)
                        terminate(child)
                    child_process.Child._terminate = timed
                    with child_process.started(["sh", "-c", sys.argv[2], "sh", sys.argv[3]], stdout=subprocess.PIPE) as child:
                        child.collect("stdout")
                        child.wait(0.5)
                    print("the script went on")
                    """,
                    step,
                    GRANDCHILD,
                    str(pid_file),
                    str(child_process.STOP_GRACE_SECONDS),
                )
                output, _ = script.communicate(timeout=END_SECONDS)
                ended = time.monotonic()
                self.assertEqual(-signal.SIGTERM, script.returncode, output)
                # The clock is the system's, so the script's time and this
                # one compare.
                sent = re.findall(r"^SIGTERM at (\S+)$", output, re.M)
                self.assertEqual(1, len(sent), output)
                self.assertLess(ended - float(sent[0]), child_process.STOP_GRACE_SECONDS, "the stop waited for its grace")
                if pid_file.exists() and pid_file.read_text().strip():
                    self.assertTrue(gone(self.watch(int(pid_file.read_text()))), "the grandchild still runs")

    def test_a_handler_that_does_not_raise_drops_no_later_signal(self) -> None:
        # The deep review of #4410: a second signal while the first one's
        # handler ran stayed kept, and every signal after it was dropped.
        calls: list[int] = []
        signal.signal(signal.SIGHUP, lambda number, _frame: calls.append(number))
        signal.signal(signal.SIGINT, signal.default_int_handler)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        pid_file = self.folder / "pid"
        fds = set(os.listdir("/dev/fd"))
        began = time.monotonic()
        with self.assertRaises(KeyboardInterrupt):
            with self.signals_at(("waiting", signal.SIGHUP), ("stopping", signal.SIGINT)):
                self.block(pid_file)
        self.assertEqual([signal.SIGHUP], calls)
        self.assertLess(time.monotonic() - began, 3)
        self.assert_nothing_left(pid_file, fds)

    def test_a_second_signal_while_the_group_stops_kills_it_at_once(self) -> None:
        fifo = self.fifo()
        stubborn = "import os, signal, sys, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(30)"
        signal.signal(signal.SIGINT, signal.default_int_handler)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        with mock.patch.object(child_process, "STOP_GRACE_SECONDS", 10):
            with self.assertRaises(KeyboardInterrupt):
                with child_process.started([sys.executable, "-c", stubborn, str(fifo)], stdout=subprocess.PIPE, text=True) as child:
                    # The child ignores SIGTERM before the first signal comes.
                    self.watch(read_pid(fifo))
                    began = time.monotonic()
                    with self.signals_at(("waiting", signal.SIGINT), ("stopping", signal.SIGINT)):
                        child.wait(30)
        self.assertLess(time.monotonic() - began, 2, "the stop waited for its grace")
        self.assertTrue(gone(child.process.pid))

    def test_signals_are_raised_again_in_the_order_they_came(self) -> None:
        # One that comes while the Child puts the handlers back waits until
        # they are back, and still comes after the ones before it.
        calls: list[int] = []
        signal.signal(signal.SIGHUP, lambda number, _frame: calls.append(number))
        signal.signal(signal.SIGINT, lambda number, _frame: calls.append(number))
        # The Child leaves an ignored SIGTERM alone, as a run under
        # `trap '' TERM` has it, and then no "restoring SIGTERM" step comes.
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        pid_file = self.folder / "pid"
        fds = set(os.listdir("/dev/fd"))
        with self.signals_at(("waiting", signal.SIGHUP), ("restoring SIGTERM", signal.SIGINT)), self.stops_within_grace():
            self.block(pid_file)
        self.assertEqual([signal.SIGHUP, signal.SIGINT], calls)
        self.assert_nothing_left(pid_file, fds)

    def test_a_signal_still_in_the_wake_pipe_is_raised_before_one_the_close_holds(self) -> None:
        # The deep review of #4559 (B2): SIGTERM at draining, then SIGINT at
        # closing, raised SIGINT first, since the close took the held signal
        # before the one still in the wake pipe.
        class Stopped(Exception):
            pass

        def stop(signum: int, _frame: object) -> None:
            raise Stopped(signum)

        signal.signal(signal.SIGINT, signal.default_int_handler)
        signal.signal(signal.SIGTERM, stop)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        pid_file = self.folder / "pid"
        fds = set(os.listdir("/dev/fd"))
        raised = None
        try:
            with self.signals_at(("draining", signal.SIGTERM), ("closing", signal.SIGINT)), self.stops_within_grace(Stopped, KeyboardInterrupt):
                self.quiet_block(pid_file, self.WAIT_SECONDS)
        except (Stopped, KeyboardInterrupt) as error:
            # Caught here, so a SIGINT raised first fails this test alone.
            raised = type(error).__name__
        self.assertEqual("Stopped", raised, "SIGTERM came first, so its handler runs first")
        self.assert_nothing_left(pid_file, fds)

    # The steps that run with the signals held, each set in one hold that the
    # Child takes them in: two signals that both come in one hold are raised
    # in number order, since the system keeps no order for signals it holds.
    # One that comes at "closed", after the close took them, waits until the
    # ones before it have run; two that both come there go in the system's
    # order.
    HELD_TOGETHER = (
        frozenset({"swapping SIGINT", "swapping SIGTERM", "swapping SIGHUP"}),
        frozenset({"closing", "restoring SIGINT", "restoring SIGTERM", "restoring SIGHUP"}),
    )

    def test_two_signals_at_every_pair_of_steps_are_raised_again_in_the_order_they_came(self) -> None:
        # One signal at each step could not show the order that the deep
        # review of #4559 (B2) found reversed, nor one that comes after the
        # close took the held signals, which ran before them (the #4595 gate).
        calls: list[int] = []
        for number in self.originals:
            signal.signal(number, lambda signum, _frame: calls.append(signum))
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        waiting = self.STEPS.index("waiting")
        for first_at, first_step in enumerate(self.STEPS):
            for second_step in self.STEPS[first_at:]:
                # A signal before the wait ends it before its first look.
                if second_step == "waiting" and first_at < waiting:
                    continue
                if first_step == second_step == "closed":
                    continue
                for first, second in ((signal.SIGHUP, signal.SIGINT), (signal.SIGINT, signal.SIGHUP)):
                    with self.subTest(first=f"{first.name} at {first_step}", second=f"{second.name} at {second_step}"):
                        calls.clear()
                        pid_file = self.folder / f"{first_step}-{second_step}-{first.name}"
                        fds = set(os.listdir("/dev/fd"))
                        with self.signals_at((first_step, first), (second_step, second)), self.stops_within_grace():
                            self.quiet_block(pid_file, 0.2)
                        held = any(first_step in steps and second_step in steps for steps in self.HELD_TOGETHER)
                        expected = sorted((first, second)) if held else [first, second]
                        self.assertEqual([number.name for number in expected], [signal.Signals(number).name for number in calls])
                        self.assert_nothing_left(pid_file, fds)

    def test_a_swap_in_that_fails_keeps_the_wakeup_fd_the_script_had(self) -> None:
        # The deep review of #4559 (follow-up 2): a swap in whose wake pipe
        # the system refused set the script's wakeup fd to none as it backed
        # out.
        theirs = os.pipe()
        os.set_blocking(theirs[1], False)
        # Left blocking, which set_wakeup_fd refuses.
        refused = os.pipe()
        self.addCleanup(lambda: [os.close(fd) for fd in (*theirs, *refused)])
        before = signal.set_wakeup_fd(theirs[1])
        try:
            with self.assertRaises(ValueError):
                with child_process.Handlers({signal.SIGHUP: lambda *_: None}, wakeup_fd=refused[1]):
                    pass
            self.assertEqual(self.originals[signal.SIGHUP], signal.getsignal(signal.SIGHUP))
        finally:
            kept = signal.set_wakeup_fd(before)
        self.assertEqual(theirs[1], kept)

    def test_two_signals_before_the_stop_kill_the_group_at_once(self) -> None:
        # The deep review of #4503 (follow-up 3): two signals that came before
        # the stop began still waited STOP_GRACE_SECONDS.
        fifo = self.fifo()
        stubborn = "import os, signal, sys, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(30)"
        signal.signal(signal.SIGINT, signal.default_int_handler)
        self.originals = {number: signal.getsignal(number) for number in self.originals}

        def twice(step: str) -> None:
            if step == "waiting" and not sent:
                sent.append(step)
                to_main(signal.SIGINT)
                to_main(signal.SIGINT)

        sent: list[str] = []
        with mock.patch.object(child_process, "STOP_GRACE_SECONDS", 10):
            with self.assertRaises(KeyboardInterrupt):
                with child_process.started([sys.executable, "-c", stubborn, str(fifo)], stdout=subprocess.PIPE, text=True) as child:
                    self.watch(read_pid(fifo))
                    began = time.monotonic()
                    with mock.patch.object(child_process, "_step_hook", twice):
                        child.wait(30)
        self.assertLess(time.monotonic() - began, 2, "the stop waited for its grace")
        self.assertTrue(gone(child.process.pid))

    def test_a_signal_in_the_middle_of_the_swap_back_leaves_nothing_swapped(self) -> None:
        # The deep review of #4503 (B1): Ctrl-C right after the script's
        # SIGINT handler was put back raised in the middle of the swap back,
        # and left SIGTERM and SIGHUP with the Child, the wake pipe set, and
        # its two ends open.
        signal.signal(signal.SIGINT, signal.default_int_handler)
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        signal.signal(signal.SIGHUP, signal.SIG_DFL)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        real = signal.signal
        armed: list[bool] = []

        def then_ctrl_c(signum: int, handler: object) -> object:
            previous = real(signum, handler)
            if armed and signum == signal.SIGINT and handler is signal.default_int_handler:
                armed.clear()
                to_main(signal.SIGINT)
            return previous

        fds = set(os.listdir("/dev/fd"))
        raised = 0
        with mock.patch.object(signal, "signal", then_ctrl_c):
            try:
                with child_process.started(["true"]) as child:
                    self.assertTrue(child.wait(10))
                    armed.append(True)
            except KeyboardInterrupt:
                raised += 1
        self.assertEqual([], armed, "the swap back never put SIGINT's handler back")
        self.assertEqual(1, raised)
        self.assertEqual(self.originals, {signum: signal.getsignal(signum) for signum in self.originals})
        self.assertEqual(-1, signal.set_wakeup_fd(-1), "the wake pipe is still set")
        self.assertEqual(fds, set(os.listdir("/dev/fd")), "a file is still open")

    def test_a_pipe_that_a_process_outside_the_group_holds_waits_a_bounded_time_and_a_signal_ends_the_wait(self) -> None:
        # The deep review of #4410: a second Ctrl-C while the script waited
        # for a reader that such a pipe held was swallowed.
        outside = "import os, sys, time; os.setsid(); open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(20)"
        # The child's own stdout is the pipe under test, and the outside
        # process holds it; the child ends at once, or waits for a signal.
        holder = f"import subprocess, sys, time; subprocess.Popen([sys.executable, '-c', {outside!r}, sys.argv[1]], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL); sys.argv[2] == 'wait' and time.sleep(20)"
        signal.signal(signal.SIGINT, signal.default_int_handler)
        # The stop sends SIGTERM to the child that waits: it starts with the
        # default action, as from a terminal, however the run was started.
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        self.originals = {number: signal.getsignal(number) for number in self.originals}
        # With no signal, the read of what is left ends at its bound; with a
        # signal before it, it does not begin; with one in it, it ends at
        # once. A long bound shows a read that a signal does not end.
        cases = (
            ("end", "end", (), 1),
            ("a signal in the read", "end", (("draining", signal.SIGINT),), 10),
            ("a signal before the read", "wait", (("waiting", signal.SIGINT),), 10),
        )
        for name, mode, plan, grace in cases:
            with self.subTest(case=name), mock.patch.object(child_process, "DRAIN_GRACE_SECONDS", grace):
                fifo = self.fifo(name.replace(" ", "-"))
                with contextlib.ExitStack() as raised:
                    if plan:
                        raised.enter_context(self.assertRaises(KeyboardInterrupt))
                    with child_process.started([sys.executable, "-c", holder, str(fifo), mode], stdout=subprocess.PIPE, text=True) as child:
                        output = child.collect("stdout")
                        # The outside process left the group before any
                        # signal comes.
                        outside_pid = self.watch(read_pid(fifo))
                        began = time.monotonic()
                        with self.signals_at(*plan):
                            child.wait(END_SECONDS)
                            child.finish()
                waited = time.monotonic() - began
                self.assertEqual("", output())
                # A signal ends the wait before the stop's grace for the
                # child: under `trap '' TERM` the child of "a signal before
                # the read" ignored SIGTERM and the stop waited out its grace
                # before the SIGKILL (FXC-4268).
                self.assertLess(waited, grace + 2 if not plan else child_process.STOP_GRACE_SECONDS)
                self.assertTrue(alive(outside_pid))
                os.kill(outside_pid, signal.SIGKILL)
                self.assertTrue(gone(outside_pid))
                self.assertEqual(self.originals, {signum: signal.getsignal(signum) for signum in self.originals})


def line_within(process: subprocess.Popen, seconds: float) -> str:
    """The next line `process` writes, or "" when none comes within
    `seconds`."""
    ready, _, _ = select.select([process.stdout], [], [], seconds)
    return process.stdout.readline() if ready else ""


class SnapshotTests(Scratch):
    """pgso's `repository_copy._extract` reads git's output itself. The deep
    review of #4503 (B2) found that Ctrl-C, even twice, never ended it when
    git, or a grandchild that holds its stdout, ignored SIGTERM."""

    CODE = """
        import pathlib, sys
        from scripts import child_process
        from scripts.pgso import repository_copy
        from scripts.pgso.model import PgsoError
        from scripts.pgso.runner import cancellation_guard
        child_process.STOP_GRACE_SECONDS = float(sys.argv[2])
        child_process._step_hook = lambda step: step == "stopping" and print("stopping", flush=True)
        folder = pathlib.Path(sys.argv[1])
        try:
            with cancellation_guard():
                repository_copy._extract(folder, "HEAD", folder / "tree")
        except PgsoError as error:
            print(error)
        """
    GITS = {
        "git ignores SIGTERM": "trap '' TERM; echo $$ > \"$FX_TEST_FIFO\"; exec sleep 30",
        "a grandchild that holds stdout ignores SIGTERM": "(trap '' TERM; exec sleep 30) & echo $! > \"$FX_TEST_FIFO\"; wait",
    }

    def test_ctrl_c_ends_the_snapshot_once_the_stop_has_its_grace_and_twice_at_once(self) -> None:
        for name, body in self.GITS.items():
            self.fake("git", body)
            for count, grace in ((1, 1), (2, 30)):
                with self.subTest(git=name, ctrl_c=count):
                    fifo = self.fifo(f"{len(self.pids)}")
                    with mock.patch.dict(os.environ, {"FX_TEST_FIFO": str(fifo)}):
                        script = self.script(self.CODE, str(self.folder), str(grace))
                    pid = self.watch(read_pid(fifo))
                    began = time.monotonic()
                    script.send_signal(signal.SIGINT)
                    if count == 2:
                        self.assertEqual("stopping\n", line_within(script, END_SECONDS), "the first Ctrl-C did not stop git")
                        script.send_signal(signal.SIGINT)
                    try:
                        output, _ = script.communicate(timeout=END_SECONDS)
                    except subprocess.TimeoutExpired:
                        self.fail(f"the snapshot still read after {END_SECONDS} s")
                    self.assertIn("pipeline cancelled by SIGINT", output)
                    self.assertLess(time.monotonic() - began, (grace if count == 1 else 0) + 3)
                    self.assertTrue(gone(pid), "git's group still runs")

    def test_a_snapshot_whose_git_never_ends_fails_at_its_limit(self) -> None:
        self.fake("git", "exec sleep 30")
        began = time.monotonic()
        # git starts with SIGTERM's default action and the stop's whole
        # grace, so a git that ignored SIGTERM, which only the SIGKILL after
        # the grace ends, fails the time check below.
        with default_sigterm():
            script = self.script(self.CODE.replace("try:", "repository_copy.GIT_TIMEOUT_S = 0.5\n        try:"), str(self.folder), str(child_process.STOP_GRACE_SECONDS))
        try:
            output, _ = script.communicate(timeout=END_SECONDS)
        except subprocess.TimeoutExpired:
            self.fail(f"the snapshot still read after {END_SECONDS} s")
        self.assertIn("did not end within its time limit", output)
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)


class TimeLimitTests(Scratch):
    """A test that stops a child at its limit starts it with SIGTERM's
    default action, and its stop ends before STOP_GRACE_SECONDS. Under
    `trap '' TERM` each such child ignored SIGTERM and ran on until the
    SIGKILL after the grace, and the class took 21.9 s, against 1.9 s
    without the trap (FXC-4267)."""

    def test_a_gh_whose_reason_is_not_utf8_keeps_it(self) -> None:
        self.fake("gh", r"printf 'HTTP 401: Bad \377credentials\n' >&2; exit 4")
        with self.assertRaises(fuzz_nightly.FuzzNightlyError) as raised:
            fuzz_nightly.run_gh(["issue", "list"], None)
        self.assertEqual("gh issue failed with status 4: HTTP 401: Bad \udcffcredentials", str(raised.exception))
        self.assertEqual("gh issue failed with status 4: HTTP 401: Bad \\xffcredentials", display(str(raised.exception)))

    def test_a_wait_and_a_stream_refuse_a_time_that_is_not_some_seconds(self) -> None:
        # The deep review of #4503 (follow-up 2).
        with child_process.started(["true"], stdout=subprocess.PIPE) as child:
            for seconds in (None, True, -1, float("nan"), float("inf")):
                with self.subTest(wait=seconds), self.assertRaises(ValueError):
                    child.wait(seconds)
            for seconds in (None, 0, -1, float("nan"), float("inf")):
                with self.subTest(stream=seconds), self.assertRaises(ValueError):
                    child.stream("stdout", seconds)
            # Zero looks without a wait.
            self.assertTrue(child.wait(10))
            self.assertTrue(child.wait(0))

    def test_a_stream_ends_at_its_limit_while_the_child_writes_all_the_time(self) -> None:
        # The deep review of #4559 (B1): a pipe that stayed readable was read
        # past the limit, 1.50 s against 0.25 s.
        stopped = time.monotonic()
        with default_sigterm(), child_process.started(["yes"], stdout=subprocess.PIPE) as child:
            stream = child.stream("stdout", 0.25)
            began = time.monotonic()
            with self.assertRaisesRegex(TimeoutError, "did not end within its time limit"):
                while time.monotonic() - began < 5:
                    stream.read(4096)
                    # A reader slower than the child, as tarfile writing to
                    # disk is slower than git archive: `yes` fills the pipe
                    # again, so it is readable at every look.
                    time.sleep(0.01)
            self.assertLess(time.monotonic() - began, 0.25 + 1)
        # Leaving the block stops `yes`.
        self.assertLess(time.monotonic() - stopped, child_process.STOP_GRACE_SECONDS)

    def test_a_poll_sees_a_child_that_has_ended(self) -> None:
        with child_process.started(["true"]) as child:
            # Waits for the child to end and leaves it for the Child to reap.
            os.waitid(os.P_PID, child.process.pid, os.WEXITED | os.WNOWAIT)
            self.assertTrue(child.wait(0))

    def test_every_time_limit_option_takes_only_some_seconds(self) -> None:
        # The deep review of #4559 (follow-up 1): pgso's measure and
        # fuzz_nightly's options took NaN and infinity.
        for text in ("0", "-1", "nan", "inf", "x"):
            with self.subTest(text=text), self.assertRaises(argparse.ArgumentTypeError):
                child_process.time_limit_option(text)
        self.assertEqual(1.5, child_process.time_limit_option("1.5"))
        for option in ("--budget-seconds", "--round-timeout-seconds"):
            for text in ("0", "nan", "inf"):
                with self.subTest(option=option, text=text), contextlib.redirect_stderr(io.StringIO()) as shown, self.assertRaises(SystemExit):
                    fuzz_nightly.main(["run", "--target", "t", "--out", str(self.folder), option, text])
                self.assertIn("a time limit must be some seconds", shown.getvalue())
        for text in ("0", "nan", "inf"):
            arguments = ["measure", "--candidate-dir", "c", "--output-dir", "o", "--kind", "startup", "--name", "n", "--timeout-seconds", text]
            with self.subTest(measure=text), contextlib.redirect_stderr(io.StringIO()) as shown, self.assertRaises(SystemExit):
                distributed._parser().parse_args(arguments)
            self.assertIn("a time limit must be some seconds", shown.getvalue())

    def test_check_boundaries_fails_when_git_does_not_end(self) -> None:
        self.fake("git", "exec sleep 20")
        began = time.monotonic()
        with mock.patch.object(check_boundaries, "GIT_SECONDS", 0.5), default_sigterm():
            with self.assertRaisesRegex(check_boundaries.CheckError, r"^git ls-files did not finish in 0\.5 s$"):
                check_boundaries.Tree(self.folder).files("src")
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_check_unused_imports_fails_when_git_does_not_end(self) -> None:
        self.fake("git", "exec sleep 20")
        began = time.monotonic()
        with mock.patch.object(check_unused_imports, "GIT_SECONDS", 0.5), default_sigterm():
            with self.assertRaisesRegex(SystemExit, r"^git ls-files did not finish in 0\.5 s$"):
                check_unused_imports.tracked_zig_files(self.folder)
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)

    def test_a_gh_that_does_not_end_fails_the_report(self) -> None:
        self.fake("gh", "exec sleep 20")
        began = time.monotonic()
        with mock.patch.object(fuzz_nightly, "GH_SECONDS", 0.5), default_sigterm():
            with self.assertRaisesRegex(fuzz_nightly.FuzzNightlyError, r"^gh issue did not finish in 0\.5 s$"):
                fuzz_nightly.run_gh(["issue", "list"], None)
        self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)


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

    def test_the_check_finds_a_wildcard_import_and_a_submodule(self) -> None:
        # The deep review of #4410: a wildcard import of subprocess and the
        # asyncio.subprocess module were not found.
        source = textwrap.dedent(
            """
            from subprocess import *
            import asyncio.subprocess as asp
            import asyncio.subprocess
            from asyncio import subprocess as sub
            asp.create_subprocess_exec("true")
            asyncio.subprocess.create_subprocess_shell("true")
            sub.create_subprocess_exec("true")
            asyncio.subprocess.PIPE
            """
        ).encode()
        self.assertEqual(
            ["x.py:2: subprocess.*", "x.py:6: asyncio.subprocess.create_subprocess_exec", "x.py:7: asyncio.subprocess.create_subprocess_shell", "x.py:8: asyncio.subprocess.create_subprocess_exec"],
            sorted(starts(source, "x.py"), key=lambda line: int(line.split(":")[1])),
        )


if __name__ == "__main__":
    unittest.main()
