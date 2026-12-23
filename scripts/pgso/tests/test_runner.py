from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import select
import shlex
import signal
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from scripts import child_process
from scripts.pgso import runner
from scripts.pgso.model import PgsoError
from scripts.pgso.runner import cancellation_guard, run_checked
from scripts.tests.sigterm import default_sigterm


class FakeChild:
    """A `child_process.Child` that has ended: it gives `output` on stdout,
    ended at `exited_at`, and got `signal`, or none."""

    def __init__(self, output: str, *, exited_at: float, returncode: int = 0, signal: int | None = None) -> None:
        self.process = mock.Mock(returncode=returncode, args=("fixture",))
        self.output = output
        self.exited_at = exited_at
        self.signal = signal
        self.finished = 0

    def read(self, name: str, take) -> None:
        if name == "stdout" and self.output:
            take(self.output)

    def wait(self, _timeout_s: float) -> bool:
        return True

    def finish(self) -> None:
        self.finished += 1


def full_pipe() -> tuple[int, int, int]:
    """A pipe whose write end does not block, filled until it takes no more:
    its read end, its write end, and how many bytes it holds."""
    read_end, write_end = os.pipe()
    os.set_blocking(write_end, False)
    held = 0
    while True:
        try:
            held += os.write(write_end, b"f" * 4096)
        except BlockingIOError:
            return read_end, write_end, held


def read_exactly(fd: int, count: int, seconds: float) -> bytes:
    """`count` bytes of `fd`, or what came within `seconds`."""
    deadline = time.monotonic() + seconds
    data = b""
    while len(data) < count:
        ready, _, _ = select.select([fd], [], [], max(0.0, deadline - time.monotonic()))
        if not ready:
            break
        data += os.read(fd, count - len(data))
    return data


class SteppedClock:
    """A monotonic clock that moves only when a test moves it: by setting
    `now`, or by `stall_after_next_read`, which moves it right after the next
    read, as a SIGSTOP between that read and the one after it would."""

    def __init__(self, now: float) -> None:
        self.now = now
        self._stall_seconds = 0.0

    def monotonic(self) -> float:
        value = self.now
        self.now += self._stall_seconds
        self._stall_seconds = 0.0
        return value

    def stall_after_next_read(self, seconds: float) -> None:
        self._stall_seconds = seconds


# A wait loop that never ends fails the test instead of hanging it.
MAX_RECORDED_WAITS = 100


class RecordedChild:
    """A command for `runner._wait_for_command`: each wait moves `clock` by its
    seconds and is kept in `waits`, and the command ends at wait number
    `waits_until_end` (None: never). A wait below zero raises ValueError, as
    `child_process.Child.wait` does."""

    def __init__(self, clock: SteppedClock, waits_until_end: int | None) -> None:
        self.clock = clock
        self.waits_until_end = waits_until_end
        self.waits: list[float] = []

    def wait(self, seconds: float) -> bool:
        if seconds < 0:
            raise ValueError(f"a wait takes some seconds or none, not {seconds!r}")
        self.waits.append(seconds)
        if len(self.waits) > MAX_RECORDED_WAITS:
            raise AssertionError(f"more than {MAX_RECORDED_WAITS} waits")
        self.clock.now += seconds
        return self.waits_until_end is not None and len(self.waits) >= self.waits_until_end


class PgsoRunnerTests(unittest.TestCase):
    def test_explicit_capture_bound_keeps_complete_tool_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            with contextlib.redirect_stdout(io.StringIO()), mock.patch("scripts.pgso.runner.MAX_CAPTURED_OUTPUT_CHARS", 32):
                result = run_checked(
                    (sys.executable, "-c", "print('x' * 128, end='')"),
                    cwd=pathlib.Path(tmp), env=os.environ.copy(), timeout_s=5,
                    log_path=pathlib.Path(tmp) / "symbols.json", max_capture_chars=256,
                )
            self.assertEqual("x" * 128, result.stdout)
            self.assertFalse(result.stdout_truncated)

    def test_elapsed_stops_at_process_exit_before_output_drains(self) -> None:
        # The command ended at 2.0; its output drained by 10.0.
        child = FakeChild("child output\n", exited_at=2.0)
        clock = iter([1.0])
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            with (
                mock.patch("scripts.pgso.runner.child_process.started", return_value=contextlib.nullcontext(child)),
                mock.patch("scripts.pgso.runner.time.monotonic", side_effect=lambda: next(clock, 10.0)),
                contextlib.redirect_stdout(io.StringIO()),
            ):
                result = run_checked(["fixture"], cwd=root, env={}, timeout_s=20, log_path=root / "timing.json")
            self.assertEqual(1.0, result.elapsed_seconds)
            self.assertEqual("child output\n", result.stdout)
            self.assertEqual(1, child.finished)
            log = json.loads((root / "timing.json").read_text())
            self.assertEqual(result.elapsed_seconds, log["elapsed_seconds"])

    def test_cancellation_guard_converts_sigterm_and_restores_handlers(self) -> None:
        installed: dict[object, object] = {}

        def install(signum, handler):
            installed[signum] = handler

        with (
            mock.patch("scripts.pgso.runner.signal.getsignal", return_value="original"),
            mock.patch("scripts.pgso.runner.signal.signal", side_effect=install),
        ):
            with self.assertRaisesRegex(runner.PipelineCancelled, "cancelled by SIGTERM"):
                with cancellation_guard():
                    handler = installed[signal.SIGTERM]
                    assert callable(handler)
                    handler(signal.SIGTERM, None)

        self.assertEqual("original", installed[signal.SIGINT])
        self.assertEqual("original", installed[signal.SIGTERM])

    def test_a_signal_in_the_middle_of_the_guards_swap_back_leaves_nothing_swapped(self) -> None:
        # Ctrl-C right after the guard puts SIGINT's handler back must not
        # raise in the middle of the swap back and leave SIGTERM with the guard.
        originals = {signum: signal.getsignal(signum) for signum in (signal.SIGINT, signal.SIGTERM)}
        self.addCleanup(lambda: [signal.signal(signum, handler) for signum, handler in originals.items()])
        signal.signal(signal.SIGINT, signal.default_int_handler)
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        real = signal.signal
        armed: list[bool] = []

        def then_ctrl_c(signum: int, handler: object) -> object:
            previous = real(signum, handler)
            if armed and signum == signal.SIGINT and handler is signal.default_int_handler:
                armed.clear()
                # To the main thread, as the system gives it to a script
                # with no other thread.
                signal.pthread_kill(threading.main_thread().ident, signal.SIGINT)
            return previous

        with mock.patch.object(signal, "signal", then_ctrl_c), self.assertRaises(KeyboardInterrupt):
            with cancellation_guard():
                armed.append(True)
        self.assertEqual([], armed, "the swap back never put SIGINT's handler back")
        self.assertIs(signal.default_int_handler, signal.getsignal(signal.SIGINT))
        self.assertIs(signal.SIG_DFL, signal.getsignal(signal.SIGTERM))

    def test_a_command_off_the_main_thread_stops_when_the_main_threads_guard_fires(self) -> None:
        # Python gives a signal only to the main thread; the guard passes it
        # on to the commands that run on other threads.
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            fifo = root / "pid"
            os.mkfifo(fifo)
            errors: list[BaseException] = []

            def invoke() -> None:
                try:
                    run_checked(["sh", "-c", 'echo $$ > "$1"; exec sleep 30', "sh", str(fifo)], cwd=root, env=os.environ.copy(), timeout_s=60, log_path=root / "off-main.json")
                except BaseException as error:
                    errors.append(error)

            worker = threading.Thread(target=invoke, daemon=True)
            fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, fd)
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(runner.PipelineCancelled, "pipeline cancelled by SIGTERM"), cancellation_guard():
                    worker.start()
                    ready, _, _ = select.select([fd], [], [], 10)
                    self.assertTrue(ready, "the command never started")
                    pid = int(os.read(fd, 64).split()[0])
                    began = time.monotonic()
                    signal.pthread_kill(threading.main_thread().ident, signal.SIGTERM)
                worker.join(child_process.STOP_GRACE_SECONDS + 5)
            self.assertFalse(worker.is_alive(), "the command off the main thread still runs")
            self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)
            self.assertEqual(1, len(errors))
            self.assertRegex(str(errors[0]), "command cancelled by SIGTERM")
            with self.assertRaises(ProcessLookupError):
                os.kill(pid, 0)
            self.assertEqual("cancelled", json.loads((root / "off-main.json").read_text())["status"])

    def test_a_command_needs_a_time_limit_of_some_seconds(self) -> None:
        # NaN and infinity are refused too.
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            for limit in (None, True, 0, -1, float("nan"), float("inf")):
                with self.subTest(limit=limit), self.assertRaisesRegex(PgsoError, "command timeout"):
                    run_checked(["true"], cwd=root, env={}, timeout_s=limit, log_path=root / "limit.json")

    def test_a_result_that_cannot_be_written_fails_the_command(self) -> None:
        # A result that a stdout which does not block never takes must not end
        # the command with exit 0 and no result.
        from scripts.pgso import corpus, distributed

        read_end, write_end, _ = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        manifest = str(pathlib.Path(__file__).resolve().parents[1] / "corpus.json")
        commands = {
            "corpus --list": lambda: corpus.main(["--manifest", manifest, "--list"]),
            "distributed plan": lambda: distributed.main(["plan", "--phase", "measure", "--target", "aarch64-macos"]),
        }
        for name, command in commands.items():
            with self.subTest(command=name):
                errors = io.StringIO()
                with mock.patch.object(runner, "SINK_WAIT_SECONDS", 0.2), contextlib.redirect_stdout(sink), contextlib.redirect_stderr(errors):
                    self.assertEqual(1, command())
                self.assertIn("could not write the result to stdout", errors.getvalue())

    def test_a_listing_waits_for_room_on_a_stdout_that_does_not_block(self) -> None:
        # The pgso entry points do not write their results with print, which
        # raises BlockingIOError on such a stream once it is full.
        from scripts.pgso import corpus

        read_end, write_end, held = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        has_waited = threading.Event()
        writable = runner._writable

        def noted(*args) -> bool:
            has_waited.set()
            return writable(*args)

        results: list[object] = []

        def invoke() -> None:
            try:
                results.append(corpus.main(["--manifest", str(pathlib.Path(__file__).resolve().parents[1] / "corpus.json"), "--list"]))
            except BaseException as error:
                results.append(error)

        with mock.patch.object(runner, "_writable", noted), contextlib.redirect_stdout(sink):
            worker = threading.Thread(target=invoke, daemon=True)
            worker.start()
            waited = has_waited.wait(10)
            drained = read_exactly(read_end, held, 10)
            while worker.is_alive():
                drained += read_exactly(read_end, 1 << 16, 0.2)
            worker.join(10)
            drained += read_exactly(read_end, 1 << 16, 0.2)
        self.assertEqual([0], results)
        self.assertTrue(waited, "no write waited for room")
        self.assertIn(b"intentional exclusions:\n", drained)

    def test_child_output_is_visible_before_the_command_finishes(self) -> None:
        class LiveOutput(io.StringIO):
            def __init__(self) -> None:
                super().__init__()
                self.marker_seen = threading.Event()

            def write(self, value: str) -> int:
                written = super().write(value)
                if "early output" in value:
                    self.marker_seen.set()
                return written

        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            stdout = LiveOutput()
            errors: list[Exception] = []

            def invoke() -> None:
                try:
                    run_checked(
                        [
                            sys.executable,
                            "-c",
                            (
                                "import time; "
                                "print('early ' + 'output', flush=True); "
                                "time.sleep(1)"
                            ),
                        ],
                        cwd=root,
                        env=os.environ.copy(),
                        timeout_s=5,
                        log_path=root / "live-before-exit.json",
                    )
                except Exception as error:
                    errors.append(error)

            with contextlib.redirect_stdout(stdout):
                worker = threading.Thread(target=invoke, daemon=True)
                worker.start()
                observed_while_running = stdout.marker_seen.wait(timeout=0.5)
                command_still_running = worker.is_alive()
                worker.join(timeout=3)

            self.assertTrue(observed_while_running)
            self.assertTrue(command_still_running)
            self.assertFalse(worker.is_alive())
            self.assertEqual([], errors)

    def test_after_a_heartbeat_that_takes_long_the_command_waits_a_whole_period(self) -> None:
        # A heartbeat that waits for room on a full stdout must not leave the
        # next one due at once: each later wait would be a look of none, the
        # command's output would be read one chunk a heartbeat, and it would
        # run past its limit. A clock that moves only when the test moves it.
        period = runner.COMMAND_HEARTBEAT_SECONDS
        for heartbeat_seconds in (period * 0.99, period, period * 2.5):
            with self.subTest(heartbeat_seconds=heartbeat_seconds):
                clock = [0.0]
                waits: list[float] = []

                class Child:
                    def wait(self, seconds: float) -> bool:
                        waits.append(seconds)
                        if seconds < 0:
                            raise ValueError(seconds)
                        clock[0] += seconds
                        return len(waits) >= 4

                def slow_heartbeat(_seconds: float) -> None:
                    clock[0] += heartbeat_seconds

                with mock.patch.object(runner.time, "monotonic", lambda: clock[0]):
                    self.assertFalse(runner._wait_for_command(Child(), 0.0, 10_000, slow_heartbeat))
                self.assertEqual([period] * 4, waits)

    def test_a_heartbeat_waits_no_longer_than_the_command_has_left(self) -> None:
        clock = [0.0]
        waits: list[float] = []
        period = runner.COMMAND_HEARTBEAT_SECONDS

        class Child:
            def wait(self, seconds: float) -> bool:
                waits.append(seconds)
                clock[0] += seconds
                return False

        def slow_heartbeat(_seconds: float) -> None:
            clock[0] += period / 2

        with mock.patch.object(runner.time, "monotonic", lambda: clock[0]):
            self.assertTrue(runner._wait_for_command(Child(), 0.0, period * 2, slow_heartbeat))
        self.assertEqual([period, period / 2], waits)

    def test_a_stall_after_a_heartbeat_leaves_one_look_then_a_whole_period(self) -> None:
        # The script can be stopped,
        # such as by SIGSTOP, after a heartbeat set the next one and before
        # the loop reads the clock again. The next heartbeat is then already
        # due, and the wait for it is below zero, which `Child.wait` refuses.
        period = runner.COMMAND_HEARTBEAT_SECONDS
        clock = SteppedClock(0.0)
        child = RecordedChild(clock, waits_until_end=4)
        heartbeats: list[float] = []

        def heartbeat(seconds: float) -> None:
            heartbeats.append(seconds)
            if len(heartbeats) == 1:
                clock.stall_after_next_read(period * 1.5)

        with mock.patch.object(runner.time, "monotonic", clock.monotonic):
            self.assertFalse(runner._wait_for_command(child, 0.0, 10_000, heartbeat))
        self.assertEqual([period, 0.0, period, period], child.waits)
        self.assertEqual([period, period * 2.5, period * 3.5], heartbeats)

    def test_a_stall_before_the_first_wait_leaves_one_look_then_a_whole_period(self) -> None:
        # A stall between the
        # command's start and the first wait leaves the first heartbeat due.
        period = runner.COMMAND_HEARTBEAT_SECONDS
        clock = SteppedClock(period * 1.5)
        child = RecordedChild(clock, waits_until_end=3)
        heartbeats: list[float] = []
        with mock.patch.object(runner.time, "monotonic", clock.monotonic):
            self.assertFalse(runner._wait_for_command(child, 0.0, 10_000, heartbeats.append))
        self.assertEqual([0.0, period, period], child.waits)
        self.assertEqual([period * 1.5, period * 2.5], heartbeats)

    def test_a_heartbeat_that_runs_past_the_deadline_ends_the_wait_at_once(self) -> None:
        # A heartbeat crosses the deadline.
        period = runner.COMMAND_HEARTBEAT_SECONDS
        clock = SteppedClock(0.0)
        child = RecordedChild(clock, waits_until_end=None)
        heartbeats: list[float] = []

        def heartbeat(seconds: float) -> None:
            heartbeats.append(seconds)
            clock.now += period * 1.5

        with mock.patch.object(runner.time, "monotonic", clock.monotonic):
            self.assertTrue(runner._wait_for_command(child, 0.0, period * 2, heartbeat))
        self.assertEqual([period], child.waits)
        self.assertEqual([period], heartbeats)

    def test_a_command_that_writes_much_ends_in_time_while_heartbeats_wait_on_a_full_stdout(self) -> None:
        # With each heartbeat waiting SINK_WAIT_SECONDS on a full stdout, every
        # wait after the first would be a look that reads one chunk, and a
        # healthy command would time out.
        read_end, write_end, _ = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        written_chars = 4 * 1024 * 1024
        # The command waits past its first heartbeat before it writes, so the
        # heartbeats, not the first wait, have to leave it time to be read.
        child_code = f"import sys, time; time.sleep(0.5); sys.stderr.write('e' * {written_chars}); sys.stderr.flush()"
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            with (
                mock.patch.object(runner, "SINK_WAIT_SECONDS", 0.1),
                mock.patch.object(runner, "COMMAND_HEARTBEAT_SECONDS", 0.1),
                contextlib.redirect_stdout(sink),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                result = run_checked(
                    [sys.executable, "-c", child_code],
                    cwd=root, env=os.environ.copy(), timeout_s=10, log_path=root / "much.json",
                )
        self.assertEqual(written_chars, result.stderr_total_chars)

    def test_silent_command_emits_periodic_heartbeats(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            stdout = io.StringIO()

            with (
                contextlib.redirect_stdout(stdout),
                mock.patch(
                    "scripts.pgso.runner.COMMAND_HEARTBEAT_SECONDS",
                    0.05,
                    create=True,
                ),
            ):
                run_checked(
                    [sys.executable, "-c", "import time; time.sleep(0.2)"],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=root / "heartbeat.json",
                )

            output = stdout.getvalue()
            self.assertRegex(
                output,
                r"\[pgso\] command still running after \d+\.\d+s",
            )
            self.assertIn("heartbeat.json", output)

    def test_progress_lines_show_the_command_and_its_log_path_escaped(self) -> None:
        # The command and the log path, which can come from TMPDIR, reach the
        # progress lines escaped.
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp) / "logs\x1b]0;t\x07"
            root.mkdir()
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                run_checked(
                    [sys.executable, "-c", "pass", "a\x1b[2J\u202e\rb"],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=root / "run.json",
                )
            output = stdout.getvalue()
            started = next(line for line in output.splitlines() if line.startswith("[pgso] command started"))
            self.assertIn("a\\x1b[2J\\u202e\\x0db", started)
            self.assertIn("logs\\x1b]0;t\\x07/run.json", started)
            for raw in ("\x1b", "\x07", "\r", "\u202e"):
                self.assertNotIn(raw, output)

    def test_a_progress_message_keeps_its_line_breaks_and_escaped_text(self) -> None:
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            runner.emit_progress("error: first\n\tsecond \\x1b already escaped \x1b[2J")
        self.assertEqual("[pgso] error: first\n     | \tsecond \\x1b already escaped \\x1b[2J\n", stdout.getvalue())

    def test_a_line_break_in_a_progress_message_cannot_start_a_progress_entry(self) -> None:
        # A line feed in outside text must not start a new line that could
        # read as the pipeline's own "[pgso]" entry.
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            runner.emit_progress("command started: /tmp/a\n[pgso] command passed in 0.001s: fake")
        lines = stdout.getvalue().splitlines()
        self.assertEqual(["[pgso] command started: /tmp/a", "     | [pgso] command passed in 0.001s: fake"], lines)
        self.assertEqual(1, sum(line.startswith("[pgso]") for line in lines))

    def test_a_line_break_in_a_progress_message_cannot_start_a_workflow_command(self) -> None:
        # GitHub Actions strips the white space at the start of a line before
        # it looks for "::command::", so a gutter of spaces alone would let
        # "\n::error::" in outside text start one.
        for command in ("::error::injected", "::warning::x", "::add-mask::x", "::stop-commands::t", "\t::error::x"):
            with self.subTest(command=command):
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout):
                    runner.emit_progress(f"command started: /tmp/a\n{command}")
                for line in stdout.getvalue().splitlines():
                    self.assertFalse(line.lstrip().startswith("::"), line)
                    self.assertFalse(line.startswith(" ") and not line.startswith(runner.CONTINUATION_GUTTER), line)

    def test_a_progress_entry_goes_to_the_sink_its_caller_names(self) -> None:
        # corpus.py's retry line goes to stderr through emit_progress, with
        # the same prefix and gutter.
        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            runner.emit_progress("retrying: a\nb\x1b", sink=stderr)
        self.assertEqual("", stdout.getvalue())
        self.assertEqual("[pgso] retrying: a\n     | b\\x1b\n", stderr.getvalue())

    def test_outside_text_cannot_start_a_legacy_workflow_command(self) -> None:
        # The runner also reads "##[command]"
        # anywhere in a line, so the gutter cannot stop it.
        for text in ("##[add-mask]x", "mid ##[error title=forged]x", "a\n##[warning]b", "###[set-output name=a]b", "#\t#[error]x"):
            with self.subTest(text=text):
                stdout = io.StringIO()
                with contextlib.redirect_stdout(stdout):
                    runner.emit_progress(f"command started: {text}")
                self.assertNotIn("##[", stdout.getvalue())
                self.assertNotIn("##[", runner.entry_text(text))
                self.assertNotIn("##[", runner.display_line(text))
        self.assertEqual("a ##\\x5badd-mask]x", runner.display_line("a ##[add-mask]x"))
        shown = runner.display_line("##[error]x\x1b")
        self.assertEqual(shown, runner.display_line(shown))
        self.assertEqual("plain # [x] #x [y]", runner.display_line("plain # [x] #x [y]"))

    def test_a_json_result_cannot_start_a_legacy_workflow_command(self) -> None:
        # The unit-tests summary keeps a child's error, and
        # json.dumps leaves "##[" as it is.
        value = {"error": "fx-test ended early ##[add-mask]x", "list": ["###[error]y"]}
        for options in ({"indent": 2, "sort_keys": True}, {"separators": (",", ":"), "sort_keys": True}):
            with self.subTest(options=options):
                text = runner.json_result(value, **options)
                self.assertNotIn("##[", text)
                self.assertTrue(text.endswith("\n"))
                self.assertEqual(value, json.loads(text))
        self.assertEqual(json.dumps({"a": [1, "b"]}) + "\n", runner.json_result({"a": [1, "b"]}))

    def test_the_unit_tests_summary_cannot_start_a_legacy_workflow_command(self) -> None:
        # `python3 -m scripts.pgso unit-tests` prints its
        # summary, which keeps the first run's error, as JSON on stdout.
        import argparse

        from scripts.pgso import __main__ as pgso_main

        summary = {"retried": True, "first_attempt": {"error": "fx-test ended early ##[add-mask]x", "failed_tests": []}}
        arguments = argparse.Namespace(command="unit-tests", output_dir=pathlib.Path("out"), zig=None, llvm_bin=None, target=None, update_channel=None, shard=None)
        stdout = io.StringIO()
        with (
            mock.patch.object(pgso_main, "parse_args", return_value=arguments),
            mock.patch.object(pgso_main, "ensure_fresh_output", return_value=pathlib.Path("out")),
            mock.patch.object(pgso_main.Toolchain, "discover", return_value=None),
            mock.patch.object(pgso_main.unit_tests, "transformed_unit_tests", return_value=summary),
            contextlib.redirect_stdout(stdout),
        ):
            self.assertEqual(0, pgso_main.main([]))
        self.assertNotIn("##[", stdout.getvalue())
        self.assertEqual(summary, json.loads(stdout.getvalue()))

    def test_a_line_break_in_a_command_or_log_path_stays_behind_the_gutter(self) -> None:
        # run_checked's own lines, with a line feed
        # in the command and in the log path.
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp) / "logs\n[pgso] fake"
            root.mkdir()
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                run_checked(
                    [sys.executable, "-c", "pass", "a\n::error::b\n[pgso] command passed in 0.001s: fake"],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=root / "run.json",
                )
            for line in stdout.getvalue().splitlines():
                self.assertTrue(line.startswith(("[pgso] command ", runner.CONTINUATION_GUTTER)), line)
                self.assertFalse(line.lstrip().startswith("::"), line)

    def test_success_streams_command_lifecycle_and_child_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            stdout = io.StringIO()
            stderr = io.StringIO()

            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                run_checked(
                    [
                        sys.executable,
                        "-c",
                        (
                            "import sys; "
                            "print('live stdout', flush=True); "
                            "print('live stderr', file=sys.stderr, flush=True)"
                        ),
                    ],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=root / "live.json",
                )

            output = stdout.getvalue()
            self.assertIn("[pgso] command started", output)
            self.assertIn("live stdout\n", output)
            self.assertRegex(output, r"\[pgso\] command passed in \d+\.\d{3}s")
            self.assertLess(output.index("command started"), output.index("live stdout"))
            self.assertLess(output.index("live stdout"), output.index("command passed"))
            self.assertIn("live stderr\n", stderr.getvalue())

    def test_failure_streams_terminal_status_after_child_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            stdout = io.StringIO()

            with (
                contextlib.redirect_stdout(stdout),
                self.assertRaisesRegex(PgsoError, "command failed with exit code 7"),
            ):
                run_checked(
                    [
                        sys.executable,
                        "-c",
                        "print('failure detail', flush=True); raise SystemExit(7)",
                    ],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=root / "failure.json",
                )

            output = stdout.getvalue()
            self.assertIn("failure detail\n", output)
            self.assertRegex(output, r"\[pgso\] command failed in \d+\.\d{3}s")
            self.assertLess(output.index("failure detail"), output.index("command failed"))

    def test_success_captures_output_and_writes_a_bounded_log(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            log_path = pathlib.Path(tmp) / "stage.json"
            env = os.environ.copy()
            env["PGSO_TEST_SECRET"] = "must-not-be-logged"

            result = run_checked(
                [
                    sys.executable,
                    "-c",
                    "import sys; print('stdout'); print('stderr', file=sys.stderr)",
                ],
                cwd=pathlib.Path(tmp),
                env=env,
                timeout_s=5,
                log_path=log_path,
            )

            self.assertEqual(0, result.returncode)
            self.assertEqual("stdout\n", result.stdout)
            self.assertEqual("stderr\n", result.stderr)
            self.assertGreaterEqual(result.elapsed_seconds, 0)
            log = json.loads(log_path.read_text())
            self.assertEqual(pathlib.Path(sys.executable).name, log["command_class"])
            self.assertEqual("passed", log["status"])
            self.assertNotIn("environment", log)
            self.assertNotIn("must-not-be-logged", log_path.read_text())

    def test_noisy_output_is_truncated_in_memory_and_in_the_json_log(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "bounded.json"
            with (
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
                mock.patch(
                    "scripts.pgso.runner.MAX_CAPTURED_OUTPUT_CHARS",
                    128,
                ),
            ):
                result = run_checked(
                    [
                        sys.executable,
                        "-c",
                        "import sys; print('x' * 4096); print('y' * 4096, file=sys.stderr)",
                    ],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=log_path,
                )

            log = json.loads(log_path.read_text())
            self.assertTrue(result.stdout_truncated)
            self.assertTrue(result.stderr_truncated)
            self.assertTrue(log["stdout_truncated"])
            self.assertTrue(log["stderr_truncated"])
            self.assertGreater(log["stdout_total_chars"], 4096)
            self.assertGreater(log["stderr_total_chars"], 4096)
            self.assertLess(len(log["stdout"]), 256)
            self.assertLess(len(log["stderr"]), 256)

    def test_interruption_terminates_the_process_group_and_logs_cancellation(self) -> None:
        # A signal whose handler does not raise still ends the command as
        # cancelled.
        child = FakeChild("partial stdout\n", exited_at=0.0, returncode=-2, signal=signal.SIGINT)
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "cancelled.json"
            with (
                mock.patch("scripts.pgso.runner.child_process.started", return_value=contextlib.nullcontext(child)),
                contextlib.redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(runner.PipelineCancelled, "command cancelled by SIGINT"),
            ):
                run_checked(["fixture"], cwd=root, env={}, timeout_s=5, log_path=log_path)
            self.assertEqual(1, child.finished)
            log = json.loads(log_path.read_text())
            self.assertEqual("cancelled", log["status"])
            self.assertEqual("partial stdout\n", log["stdout"])

    def test_a_signal_stops_the_command_and_reaches_the_cancellation_guard(self) -> None:
        def at_wait(step: str) -> None:
            if step == "waiting" and not sent:
                sent.append(step)
                os.kill(os.getpid(), signal.SIGTERM)

        sent: list[str] = []
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "cancelled.json"
            began = time.monotonic()
            with (
                mock.patch.object(child_process, "_step_hook", at_wait),
                contextlib.redirect_stdout(io.StringIO()),
                self.assertRaisesRegex(runner.PipelineCancelled, "pipeline cancelled by SIGTERM"),
                cancellation_guard(),
            ):
                run_checked(["sh", "-c", "echo before; exec sleep 20"], cwd=root, env=os.environ.copy(), timeout_s=60, log_path=log_path)
            self.assertLess(time.monotonic() - began, child_process.STOP_GRACE_SECONDS)
            log = json.loads(log_path.read_text())
            self.assertEqual("cancelled", log["status"])
            self.assertEqual(-signal.SIGTERM, log["returncode"])

    def test_output_reaches_a_stdout_that_does_not_block_once_it_has_room(self) -> None:
        # A write to a stdout that `bun test` left set not to block can raise
        # BlockingIOError, and the reader must not close the child's pipe in
        # the middle of its output.
        read_end, write_end, held = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        has_waited = threading.Event()
        writable = runner._writable

        def noted(*args) -> bool:
            has_waited.set()
            return writable(*args)

        output = "x" * 200_000
        results: list[runner.CommandResult] = []
        errors: list[BaseException] = []

        def invoke() -> None:
            try:
                with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
                    results.append(run_checked(
                        [sys.executable, "-c", f"print('x' * {len(output)}, end='')"],
                        cwd=pathlib.Path(tmp), env=os.environ.copy(), timeout_s=30, log_path=pathlib.Path(tmp) / "out.json",
                    ))
            except BaseException as error:
                errors.append(error)

        with mock.patch.object(runner, "_writable", noted, create=True), contextlib.redirect_stdout(sink):
            worker = threading.Thread(target=invoke, daemon=True)
            worker.start()
            # The pipe is full, so the first write waits for room; only then
            # does the test read it.
            waited = has_waited.wait(10)
            shown = read_exactly(read_end, held, 10)
            drained = b""
            while worker.is_alive() or not drained.endswith(output[-10:].encode()):
                chunk = read_exactly(read_end, 1 << 16, 0.2)
                if not chunk and not worker.is_alive():
                    break
                drained += chunk
            worker.join(10)
        self.assertEqual([], errors)
        self.assertTrue(waited, "no write waited for room")
        self.assertEqual(held, len(shown))
        self.assertEqual(output, results[0].stdout)
        self.assertIn(output.encode(), drained)

    def test_a_stdout_that_stays_full_gives_up_after_its_bound_and_keeps_the_output(self) -> None:
        read_end, write_end, _ = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            began = time.monotonic()
            with mock.patch.object(runner, "SINK_WAIT_SECONDS", 0.2), contextlib.redirect_stdout(sink):
                result = run_checked(
                    [sys.executable, "-c", "print('kept', end='')"],
                    cwd=root, env=os.environ.copy(), timeout_s=30, log_path=root / "out.json",
                )
            self.assertLess(time.monotonic() - began, 10)
            self.assertEqual("kept", result.stdout)
            self.assertEqual("kept", json.loads((root / "out.json").read_text())["stdout"])

    def test_a_signal_ends_the_wait_for_room_on_a_full_stdout_at_once(self) -> None:
        # With a stdout that does not block and stays full, a signal took
        # the reader's wait for room, THREAD_GRACE_SECONDS, and one wait of
        # SINK_WAIT_SECONDS for each cancel line to end the script, and a
        # second Ctrl-C did not shorten them.
        read_end, write_end, _ = full_pipe()
        self.addCleanup(os.close, read_end)
        # Room for the start line only; the command's output fills the rest.
        os.read(read_end, 4096)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        waiting = threading.Event()
        writable = runner._writable

        def noted(*args) -> bool:
            waiting.set()
            return writable(*args)

        signalled_at: list[float] = []

        def signal_once_full() -> None:
            if waiting.wait(10):
                # A short line still fits in the last page the output left
                # part empty; fill it too, so no line has room.
                with contextlib.suppress(BlockingIOError):
                    while True:
                        os.write(write_end, b"f")
                signalled_at.append(time.monotonic())
                os.kill(os.getpid(), signal.SIGTERM)

        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "cancelled.json"
            sender = threading.Thread(target=signal_once_full, daemon=True)
            # SINK_WAIT_SECONDS stays 30 s: only the signal may end the waits.
            with (
                mock.patch.object(runner, "_writable", noted),
                contextlib.redirect_stdout(sink),
                self.assertRaisesRegex(runner.PipelineCancelled, "pipeline cancelled by SIGTERM"),
                cancellation_guard(),
            ):
                sender.start()
                run_checked(
                    [sys.executable, "-c", "import sys, time; sys.stdout.write('x' * 100000); sys.stdout.flush(); time.sleep(20)"],
                    cwd=root, env=os.environ.copy(), timeout_s=60, log_path=log_path,
                )
            ended_at = time.monotonic()
            sender.join(10)
            self.assertEqual(1, len(signalled_at), "the command's output never filled stdout")
            took = ended_at - signalled_at[0]
            self.assertLess(took, 2, f"the script took {took:.2f} s to end after the signal")
            log = json.loads(log_path.read_text())
            self.assertEqual("cancelled", log["status"])

    def test_a_write_to_a_full_stream_gives_up_once_told_to(self) -> None:
        read_end, write_end, _ = full_pipe()
        self.addCleanup(os.close, read_end)
        sink = open(write_end, "w", encoding="utf-8", closefd=True)
        self.addCleanup(sink.close)
        stop = threading.Event()
        timer = threading.Timer(0.2, stop.set)
        timer.start()
        self.addCleanup(timer.cancel)
        began = time.monotonic()
        self.assertFalse(runner.show(sink, "more\n", stop.is_set))
        took = time.monotonic() - began
        self.assertGreaterEqual(took, 0.15)
        self.assertLess(took, 1, f"the write took {took:.2f} s to give up")

    def test_a_listed_exit_code_passes_and_any_other_still_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            def run(code: int) -> CommandResult:
                return run_checked(
                    [sys.executable, "-c", f"import sys; sys.exit({code})"],
                    cwd=pathlib.Path(tmp),
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=pathlib.Path(tmp) / f"exit-{code}.json",
                    allowed_returncodes=(1,),
                )

            self.assertEqual(1, run(1).returncode)
            for code in (0, 7):
                with self.subTest(code=code):
                    with self.assertRaisesRegex(
                        PgsoError, f"command failed with exit code {code}"
                    ):
                        run(code)

    def test_nonzero_exit_raises_after_logging_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            log_path = pathlib.Path(tmp) / "stage.json"

            with self.assertRaisesRegex(
                PgsoError,
                "command failed with exit code 7",
            ):
                run_checked(
                    [
                        sys.executable,
                        "-c",
                        "import sys; print('before failure'); sys.exit(7)",
                    ],
                    cwd=pathlib.Path(tmp),
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=log_path,
                )

            log = json.loads(log_path.read_text())
            self.assertEqual(7, log["returncode"])
            self.assertEqual("before failure\n", log["stdout"])
            self.assertEqual("failed", log["status"])

    def test_empty_stderr_policy_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            log_path = pathlib.Path(tmp) / "stage.json"

            with self.assertRaisesRegex(PgsoError, "wrote unexpected stderr"):
                run_checked(
                    [
                        sys.executable,
                        "-c",
                        "import sys; print('optimizer warning', file=sys.stderr)",
                    ],
                    cwd=pathlib.Path(tmp),
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=log_path,
                    require_empty_stderr=True,
                )

            log = json.loads(log_path.read_text())
            self.assertEqual("unexpected_stderr", log["status"])
            self.assertEqual("optimizer warning\n", log["stderr"])

    def test_missing_executable_fails_closed_and_writes_a_log(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            log_path = pathlib.Path(tmp) / "stage.json"

            with self.assertRaisesRegex(PgsoError, "executable not found"):
                run_checked(
                    [str(pathlib.Path(tmp) / "missing-command")],
                    cwd=pathlib.Path(tmp),
                    env=os.environ.copy(),
                    timeout_s=5,
                    log_path=log_path,
                )

            log = json.loads(log_path.read_text())
            self.assertEqual("spawn_failed", log["status"])
            self.assertIsNone(log["returncode"])

    def test_a_failed_command_stays_a_command_failure_when_its_log_cannot_be_written(self) -> None:
        # The PGSO control check counts only a CommandFailed as a scenario's
        # own failure (scripts/pgso/corpus.py `_check_on_control`). A log
        # path that is a folder makes the real log write fail.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "log.json"
            log_path.mkdir()
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(runner.CommandFailed) as caught:
                run_checked(["/bin/sh", "-c", "exit 3"], cwd=root, env=os.environ.copy(), timeout_s=30, log_path=log_path)

        self.assertEqual("command failed with exit code 3: /bin/sh", str(caught.exception))
        self.assertIsInstance(caught.exception.__cause__, PgsoError)
        self.assertIn("could not write command log", str(caught.exception.__cause__))
        self.assertIn("its log could not be written", "\n".join(caught.exception.__notes__))

    def test_a_cancel_while_a_failure_is_logged_stays_a_cancel(self) -> None:
        # The signal handler raises PipelineCancelled wherever the main
        # thread is, here in the failure's log write.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            with mock.patch.object(runner, "_write_log", side_effect=runner.PipelineCancelled("pipeline cancelled by SIGTERM")), \
                    contextlib.redirect_stderr(io.StringIO()), self.assertRaises(runner.PipelineCancelled):
                run_checked(["/bin/sh", "-c", "exit 3"], cwd=root, env=os.environ.copy(), timeout_s=30, log_path=root / "log.json")

    def test_a_passing_command_whose_log_cannot_be_written_still_fails(self) -> None:
        # Only a command's own failure keeps its error; a pass that cannot be
        # logged fails as it did before.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            log_path = root / "log.json"
            log_path.mkdir()
            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(PgsoError) as caught:
                run_checked(["/bin/sh", "-c", "exit 0"], cwd=root, env=os.environ.copy(), timeout_s=30, log_path=log_path)

        self.assertNotIsInstance(caught.exception, runner.CommandFailed)
        self.assertIn("could not write command log", str(caught.exception))

    def test_only_a_command_that_ran_and_failed_is_a_command_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for argv, failed in (
                (["/bin/sh", "-c", "exit 3"], True),
                (["/bin/sh", "-c", "echo noise >&2"], True),
                ([str(root / "missing-program")], False),
            ):
                with self.subTest(argv=argv):
                    with self.assertRaises(PgsoError) as caught:
                        run_checked(argv, cwd=root, env=os.environ.copy(), timeout_s=30, log_path=root / "log.json", require_empty_stderr=True)
                    self.assertEqual(failed, isinstance(caught.exception, runner.CommandFailed))

    def test_timeout_terminates_the_whole_process_group(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            marker = root / "child-survived"
            log_path = root / "stage.json"
            script = root / "timeout-fixture.sh"
            script.write_text(
                "#!/bin/sh\n"
                f"(sleep 1; printf survived > {shlex.quote(str(marker))}) &\n"
                "printf 'started\\n'\n"
                "sleep 30\n",
                encoding="utf-8",
            )

            with self.assertRaisesRegex(PgsoError, "timed out after 0.5 seconds"), default_sigterm():
                run_checked(
                    ["/bin/sh", str(script)],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=0.5,
                    log_path=log_path,
                )

            time.sleep(1.2)
            self.assertFalse(marker.exists())
            log = json.loads(log_path.read_text())
            self.assertEqual("timed_out", log["status"])
            self.assertIn("started\n", log["stdout"])


# An error of several lines that holds outside text, as git's or a tool's
# stderr can: its line breaks and tab must stay, everything else is escaped.
HOSTILE = "git status failed: fatal: detected dubious ownership\nTo add an exception, call:\n\n\tgit config --global --add safe.directory /r\x1b[2J\r\u009b2J \udcff"
SHOWN = "git status failed: fatal: detected dubious ownership\nTo add an exception, call:\n\n\tgit config --global --add safe.directory /r\\x1b[2J\\x0d\\x9b2J \\xff"
GUTTERED = SHOWN.replace("\n", "\n     | ")


class ErrorTextTests(unittest.TestCase):
    """How PGSO prints a PgsoError: escaped, with its line breaks and tabs
    kept."""

    def test_display_text_keeps_line_breaks_and_tabs_and_escapes_the_rest(self) -> None:
        self.assertEqual(SHOWN, runner.display_text(HOSTILE))
        self.assertEqual("plain caf\u00e9 \u6f22\u5b57", runner.display_text("plain caf\u00e9 \u6f22\u5b57"))
        SHOWN.encode("utf-8")

    def test_the_pgso_command_prints_an_error_escaped_with_its_lines(self) -> None:
        from scripts.pgso import __main__ as pgso_main

        stderr = io.StringIO()
        with mock.patch.object(pgso_main, "parse_args", side_effect=PgsoError(HOSTILE)), contextlib.redirect_stderr(stderr):
            self.assertEqual(1, pgso_main.main([]))
        self.assertEqual(f"PGSO failed: {GUTTERED}\n", stderr.getvalue())

    def test_every_pgso_command_puts_an_error_s_later_lines_behind_the_gutter(self) -> None:
        # The stderr errors of the pgso, corpus and distributed commands keep
        # no line feed in outside text at column 0.
        from scripts.pgso import __main__ as pgso_main
        from scripts.pgso import corpus, distributed

        forged = "manifest does not exist: /tmp/missing\n[pgso] command passed in 0.001s: fake\n::error::x"
        cases = (
            ("PGSO failed: ", lambda: mock.patch.object(pgso_main, "parse_args", side_effect=PgsoError(forged)), lambda: pgso_main.main([])),
            ("PGSO corpus failed: ", lambda: mock.patch.object(corpus, "load_corpus", side_effect=PgsoError(forged)), lambda: corpus.main(["--manifest", "corpus.json", "--list"])),
            ("Distributed PGSO failed: ", lambda: mock.patch.object(distributed, "run_plan", side_effect=PgsoError(forged)), lambda: distributed.main(["plan", "--phase", "training", "--target", "aarch64-macos"])),
        )
        for label, patch, run in cases:
            with self.subTest(label=label):
                stderr = io.StringIO()
                with patch(), contextlib.redirect_stderr(stderr):
                    self.assertEqual(1, run())
                lines = stderr.getvalue().splitlines()
                self.assertEqual(f"{label}manifest does not exist: /tmp/missing", lines[0])
                self.assertEqual(["     | [pgso] command passed in 0.001s: fake", "     | ::error::x"], lines[1:])

    def test_the_addon_command_prints_an_error_escaped(self) -> None:
        from scripts.pgso import addon

        stderr = io.StringIO()
        stdout = io.StringIO()
        with mock.patch.object(addon, "_parser") as parser, mock.patch.object(addon, "_run_command", side_effect=PgsoError(HOSTILE)), \
                contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(stdout):
            parser.return_value.parse_args.return_value = mock.Mock()
            self.assertEqual(1, addon.main([]))
        self.assertEqual(f"[pgso] error: {GUTTERED}\n", stderr.getvalue())
        self.assertEqual("", stdout.getvalue())


class BuildWorkerConcurrencyTests(unittest.TestCase):
    def test_parse_build_workers_defaults_to_sequential_and_rejects_invalid_values(self) -> None:
        self.assertEqual("PGSO_BUILD_WORKERS", runner.BUILD_WORKERS_ENV)
        self.assertEqual(1, runner.DEFAULT_BUILD_WORKERS)
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(1, runner.build_workers())
        for raw, expected in (("1", 1), ("2", 2), ("4", 4)):
            with self.subTest(raw=raw):
                self.assertEqual(expected, runner.parse_build_workers(raw))
                with mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": raw}):
                    self.assertEqual(expected, runner.build_workers())
        for invalid in ("", "0", "-1", "abc", " 2", "2 ", "2.0", "true", "2\n", "9" * 5000):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(PgsoError, "PGSO_BUILD_WORKERS"):
                runner.parse_build_workers(invalid)

    def test_run_build_steps_concurrent_bounded_and_preserves_order(self) -> None:
        lock = threading.Lock()
        active = 0
        peak = 0
        order: list[int] = []
        two_started = threading.Barrier(2, timeout=5)
        second_finished = threading.Event()

        def step(index: int) -> int:
            nonlocal active, peak
            with lock:
                active += 1
                peak = max(peak, active)
            try:
                if index < 2:
                    two_started.wait()
                if index == 0:
                    self.assertTrue(second_finished.wait(5))
                with lock:
                    order.append(index)
                if index == 1:
                    second_finished.set()
                return index
            finally:
                with lock:
                    active -= 1

        def sequential(index: int) -> int:
            self.assertEqual(threading.current_thread(), threading.main_thread())
            return index

        for workers, action in ((1, sequential), (2, step)):
            steps = [lambda i=i, action=action: action(i) for i in range(4)]
            self.assertEqual([0, 1, 2, 3], runner.run_build_steps(steps, workers=workers))
        self.assertLess(order.index(1), order.index(0))
        self.assertEqual(2, peak)

    def test_cancellation_cannot_hide_the_failure_that_started_it(self) -> None:
        started = threading.Event()

        def first() -> None:
            event = runner._worker_cancel_event()
            started.set()
            self.assertTrue(event.wait(5))
            raise runner.PipelineCancelled("sibling stopped")

        def second() -> None:
            self.assertTrue(started.wait(5))
            raise PgsoError("link failed")

        # Both completions can be ready when the coordinator wakes up.
        with self.assertRaisesRegex(PgsoError, "link failed"):
            runner.run_build_steps([first, second], workers=2)

    def test_run_build_steps_cancels_only_owned_workers_on_sibling_failure(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            owned_fifo = root / "owned.pid"
            unowned_fifo = root / "unowned.pid"
            release_unowned = root / "release-unowned"
            os.mkfifo(owned_fifo)
            os.mkfifo(str(owned_fifo) + ".stop")
            os.mkfifo(unowned_fifo)
            os.mkfifo(release_unowned)

            unowned_errors: list[BaseException] = []
            unowned_fd = os.open(unowned_fifo, os.O_RDWR | os.O_NONBLOCK)
            owned_fd = os.open(owned_fifo, os.O_RDWR | os.O_NONBLOCK)
            release_fd = os.open(release_unowned, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, release_fd)
            self.addCleanup(os.close, unowned_fd)
            self.addCleanup(os.close, owned_fd)

            def run_unowned() -> None:
                try:
                    run_checked(
                        [
                            "sh",
                            "-c",
                            'echo $$ > "$1"; read -r _ < "$2"',
                            "sh",
                            str(unowned_fifo),
                            str(release_unowned),
                        ],
                        cwd=root,
                        env=os.environ.copy(),
                        timeout_s=30,
                        log_path=root / "unowned.json",
                    )
                except BaseException as error:
                    unowned_errors.append(error)

            unowned_thread = threading.Thread(target=run_unowned, daemon=True)
            unowned_thread.start()
            ready, _, _ = select.select([unowned_fd], [], [], 10)
            self.assertTrue(ready, "unowned child never started")
            unowned_pid = int(os.read(unowned_fd, 64).split()[0])

            queued_ran = False

            def step_slow_owned() -> str:
                run_checked(
                    ["sh", "-c", 'echo $$ > "$1"; read -r _ < "$1.stop"', "sh", str(owned_fifo)],
                    cwd=root,
                    env=os.environ.copy(),
                    timeout_s=30,
                    log_path=root / "owned.json",
                )
                return "unreachable"

            def step_failing() -> str:
                ready_owned, _, _ = select.select([owned_fd], [], [], 10)
                self.assertTrue(ready_owned, "owned child never started")
                os.read(owned_fd, 64)
                raise PgsoError("sibling build failed")

            def step_queued() -> str:
                nonlocal queued_ran
                queued_ran = True
                return "queued"

            started = time.monotonic()
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(PgsoError, "sibling build failed"):
                    runner.run_build_steps([step_slow_owned, step_failing, step_queued], workers=2)
            elapsed = time.monotonic() - started

            self.assertLess(elapsed, 5.0)
            self.assertFalse(queued_ran)
            self.assertEqual("cancelled", json.loads((root / "owned.json").read_text())["status"])
            # Unowned child outside run_build_steps was NOT cancelled.
            self.assertEqual([], unowned_errors)
            os.kill(unowned_pid, 0)
            os.write(release_fd, b"go\n")
            unowned_thread.join(timeout=10)
            self.assertFalse(unowned_thread.is_alive())
            self.assertEqual("passed", json.loads((root / "unowned.json").read_text())["status"])

    def test_run_build_steps_cancellation_guard_stops_all_owned_workers_on_sigterm(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            fifo_a = root / "a.pid"
            fifo_b = root / "b.pid"
            os.mkfifo(fifo_a)
            os.mkfifo(fifo_b)
            os.mkfifo(str(fifo_a) + ".stop")
            os.mkfifo(str(fifo_b) + ".stop")
            fd_a = os.open(fifo_a, os.O_RDWR | os.O_NONBLOCK)
            fd_b = os.open(fifo_b, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, fd_a)
            self.addCleanup(os.close, fd_b)
            queued_ran = False

            def make_worker(fifo: pathlib.Path, log_name: str):
                def worker() -> None:
                    run_checked(
                        ["sh", "-c", 'echo $$ > "$1"; read -r _ < "$1.stop"', "sh", str(fifo)],
                        cwd=root,
                        env=os.environ.copy(),
                        timeout_s=30,
                        log_path=root / log_name,
                    )

                return worker

            def queued_step() -> None:
                nonlocal queued_ran
                queued_ran = True

            def trigger_sigterm() -> None:
                for fd in (fd_a, fd_b):
                    ready, _, _ = select.select([fd], [], [], 10)
                    if ready:
                        os.read(fd, 64)
                signal.pthread_kill(threading.main_thread().ident, signal.SIGTERM)

            killer = threading.Thread(target=trigger_sigterm, daemon=True)
            self.addCleanup(killer.join, 5)
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(runner.PipelineCancelled, "SIGTERM"), cancellation_guard():
                    killer.start()
                    runner.run_build_steps(
                        [make_worker(fifo_a, "a.json"), make_worker(fifo_b, "b.json"), queued_step],
                        workers=2,
                    )
            killer.join(timeout=5)
            self.assertFalse(queued_ran)
            self.assertEqual("cancelled", json.loads((root / "a.json").read_text())["status"])
            self.assertEqual("cancelled", json.loads((root / "b.json").read_text())["status"])

    def test_run_build_steps_sigterm_to_worker_thread_stops_promptly_without_starting_queued_step(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-runner-") as tmp:
            root = pathlib.Path(tmp)
            fifo_a = root / "a.pid"
            fifo_b = root / "b.pid"
            os.mkfifo(fifo_a)
            os.mkfifo(fifo_b)
            fd_a = os.open(fifo_a, os.O_RDWR | os.O_NONBLOCK)
            fd_b = os.open(fifo_b, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, fd_a)
            self.addCleanup(os.close, fd_b)
            queued_ran = False
            worker_tids: list[int] = []
            lock = threading.Lock()
            tids_ready = threading.Event()
            signalled_at: list[float] = []

            def make_worker(fifo: pathlib.Path, log_name: str):
                def worker() -> None:
                    with lock:
                        worker_tids.append(threading.get_ident())
                        if len(worker_tids) >= 2:
                            tids_ready.set()
                    run_checked(
                        ["sh", "-c", 'echo $$ > "$1"; exec sleep 6', "sh", str(fifo)],
                        cwd=root,
                        env=os.environ.copy(),
                        timeout_s=30,
                        log_path=root / log_name,
                    )

                return worker

            def queued_step() -> None:
                nonlocal queued_ran
                queued_ran = True

            def trigger_worker_sigterm() -> None:
                self.assertTrue(tids_ready.wait(timeout=10.0))
                for fd in (fd_a, fd_b):
                    ready, _, _ = select.select([fd], [], [], 10.0)
                    if ready:
                        os.read(fd, 64)
                with lock:
                    target_tid = worker_tids[0]
                signalled_at.append(time.monotonic())
                signal.pthread_kill(target_tid, signal.SIGTERM)

            killer = threading.Thread(target=trigger_worker_sigterm, daemon=True)
            self.addCleanup(killer.join, 5)
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(runner.PipelineCancelled, "SIGTERM"), cancellation_guard():
                    killer.start()
                    runner.run_build_steps(
                        [make_worker(fifo_a, "a.json"), make_worker(fifo_b, "b.json"), queued_step],
                        workers=2,
                    )
            finished_at = time.monotonic()
            killer.join(timeout=5)
            self.assertEqual(len(signalled_at), 1)
            self.assertLess(finished_at - signalled_at[0], 2.0)
            self.assertFalse(queued_ran)
            self.assertEqual("cancelled", json.loads((root / "a.json").read_text())["status"])
            self.assertEqual("cancelled", json.loads((root / "b.json").read_text())["status"])

    def test_pipeline_cancelled_is_base_exception_not_exception(self) -> None:
        self.assertTrue(issubclass(runner.PipelineCancelled, BaseException))
        self.assertFalse(issubclass(runner.PipelineCancelled, Exception))
        self.assertFalse(issubclass(runner.PipelineCancelled, PgsoError))


if __name__ == "__main__":
    unittest.main()
