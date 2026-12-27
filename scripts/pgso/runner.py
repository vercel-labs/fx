from __future__ import annotations

import concurrent.futures
import contextlib
import dataclasses
import json
import os
import pathlib
import selectors
import shlex
import signal
import subprocess
import sys
import threading
import time
from collections import deque
from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
from typing import Any, TextIO, TypeVar

from scripts import child_process
from scripts.zig_imports import display
from scripts.pgso.model import PgsoError, make_folder, path_error

T = TypeVar("T")

BUILD_WORKERS_ENV = "PGSO_BUILD_WORKERS"
DEFAULT_BUILD_WORKERS = 1
MAX_BUILD_WORKER_DIGITS = 9
WORKER_CANCEL_RECHECK_SECONDS = 0.05
_SHOW_LOCK = threading.Lock()
_worker_state = threading.local()
_cancellation_epoch = 0


COMMAND_HEARTBEAT_SECONDS = 30.0
# How long a write to the script's own stdout or stderr waits for room, when
# that stream does not block (`show`).
SINK_WAIT_SECONDS = 30.0
# How often such a wait looks whether the command got a signal. The signal's
# handler only records it and wakes nothing that the wait watches.
SINK_SIGNAL_RECHECK_SECONDS = 0.05
MAX_CAPTURED_OUTPUT_CHARS = 1024 * 1024
# Capture limit for commands whose full output legitimately exceeds 1 MiB, such
# as whole-program symbol tables, linker gc logs, and stale profile probes.
# Kept at 64 MiB (real fx probes are 1-7 MiB) so peak RSS stays bounded on
# 7 GiB macos-15 runners even with PGSO_BUILD_WORKERS=2.
LARGE_OUTPUT_CHARS = 64 * 1024 * 1024
INHERITED_ENVIRONMENT_KEYS = (
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "LOGNAME",
    "PATH",
    "SHELL",
    "SYSTEM_VERSION_COMPAT",
    "TEMP",
    "TERM",
    "TMP",
    "TMPDIR",
    "TZ",
    "USER",
    "__CF_USER_TEXT_ENCODING",
)


@dataclasses.dataclass(frozen=True)
class CommandResult:
    argv: tuple[str, ...]
    returncode: int
    stdout: str
    stderr: str
    elapsed_seconds: float
    stdout_total_chars: int = 0
    stderr_total_chars: int = 0
    stdout_truncated: bool = False
    stderr_truncated: bool = False


class _BoundedCapture:
    def __init__(self, maximum_chars: int) -> None:
        self.maximum_chars = maximum_chars
        self.chunks: deque[str] = deque()
        self.retained_chars = 0
        self.total_chars = 0

    @property
    def truncated(self) -> bool:
        return self.total_chars > self.retained_chars

    def append(self, chunk: str) -> None:
        self.total_chars += len(chunk)
        self.chunks.append(chunk)
        self.retained_chars += len(chunk)
        while self.retained_chars > self.maximum_chars and self.chunks:
            excess = self.retained_chars - self.maximum_chars
            oldest = self.chunks[0]
            if len(oldest) <= excess:
                self.chunks.popleft()
                self.retained_chars -= len(oldest)
            else:
                self.chunks[0] = oldest[excess:]
                self.retained_chars -= excess

    def text(self) -> str:
        retained = "".join(self.chunks)
        if not self.truncated:
            return retained
        omitted = self.total_chars - self.retained_chars
        return f"[pgso truncated {omitted} earlier characters]\n{retained}"

    def take_text(self) -> str:
        """Join retained chunks and release the chunk deque immediately so the
        joined string and the deque are not kept live together during logging."""
        result = self.text()
        self.chunks.clear()
        return result


# GitHub Actions also reads the older "##[command]" form of a workflow
# command, and finds it anywhere in a line, not only at its start, so no
# gutter can stop it. The runner looks for these exact three characters.
LEGACY_COMMAND_MARKER = "##["


def display_line(text: str) -> str:
    """`text` made safe to print on one line, as `display` makes it, and safe
    in a CI log too: the "[" of every LEGACY_COMMAND_MARKER is written as
    \\x5b, as display() writes a byte it escapes, so outside text such as a
    path cannot start a "##[add-mask]" or "##[error]" command. The result
    holds no marker, so it stays the same when it is shown again."""
    return display(text).replace(LEGACY_COMMAND_MARKER, "##\\x5b")


def display_text(text: str) -> str:
    """`text` made safe to print, as `display_line` makes it, but with its
    line breaks and tabs kept: an error can hold outside text of several
    lines, such as git's advice or a tool's stderr, and it must stay readable.
    Each line, and each part between tabs, is escaped on its own, so a
    carriage return or any other control byte still cannot drive the
    terminal."""
    return "\n".join("\t".join(display_line(part) for part in line.split("\t")) for line in text.split("\n"))


PROGRESS_PREFIX = "[pgso] "

# Every line after the first of one entry starts with this gutter, as wide as
# PROGRESS_PREFIX. It is not only spaces: GitHub Actions strips the white space
# at the start of a line before it looks for a "::command::", so a gutter of
# spaces alone would let outside text such as "\n::error::" start one.
CONTINUATION_GUTTER = " " * (len(PROGRESS_PREFIX) - 2) + "| "


def entry_text(text: str) -> str:
    """`text` made safe as display_text makes it, with each line after the
    first behind CONTINUATION_GUTTER, so a line break in outside text cannot
    start a line that looks like a progress entry, an error, or a workflow
    command. Text a caller already escaped stays the same, because display()
    leaves a backslash."""
    return display_text(text).replace("\n", "\n" + CONTINUATION_GUTTER)


def error_with_notes(error: BaseException) -> str:
    """`error` as a failed command shows it: its message, then each note on
    it (BaseException.add_note), such as where an old binary that could not
    be put back is, on a line of its own. Not escaped: the caller shows it
    through entry_text or emit_progress, which put each note behind
    CONTINUATION_GUTTER."""
    notes = getattr(error, "__notes__", ())
    return "\n".join([str(error), *(str(note) for note in notes)])


def emit_progress(
    message: str,
    give_up: Callable[[], bool] | None = None,
    sink: TextIO | None = None,
) -> None:
    """Writes one progress entry to `sink`, stdout unless a caller names
    another. Its message often names outside text, such as a command's
    arguments, a log path under TMPDIR, or a tool's error, so it goes through
    entry_text here, once for every caller. A message of several lines, such
    as git's advice, keeps its lines."""
    show(sys.stdout if sink is None else sink, f"{PROGRESS_PREFIX}{entry_text(message)}\n", give_up)


def show(sink: TextIO, text: str, give_up: Callable[[], bool] | None = None) -> bool:
    """Writes `text` to `sink`, the script's stdout or stderr, and flushes it:
    the one way a pgso script writes there. A stream the script inherits can
    be set not to block, as `bun test` leaves its pipe, so a write it cannot
    take now waits for room, up to SINK_WAIT_SECONDS, and not once `give_up`
    says so, as it does once the command got a signal and the script is
    ending. False when not all of `text` got there."""
    with _SHOW_LOCK:
        try:
            fd = sink.fileno()
        except (AttributeError, OSError, ValueError):
            # Not a stream of the system's, such as a test's StringIO.
            sink.write(text)
            sink.flush()
            return True
        deadline = time.monotonic() + SINK_WAIT_SECONDS
        # What the stream already holds goes first.
        while True:
            try:
                sink.flush()
                break
            except BlockingIOError:
                if not _writable(fd, deadline, give_up):
                    return False
        data = memoryview(text.encode(sink.encoding or "utf-8", errors="replace"))
        while data:
            try:
                data = data[os.write(fd, data):]
            except BlockingIOError:
                if not _writable(fd, deadline, give_up):
                    return False
        return True


def json_result(value: object, **dumps_options: Any) -> str:
    """`value` as one JSON result line, as `json.dumps(value, **dumps_options)`
    writes it, with every LEGACY_COMMAND_MARKER written as "##\\u005b". A
    result can hold outside text, such as a child's error, and json.dumps
    leaves "##[" as it is; "#" appears in JSON only inside a string, so the
    escape is always valid there and the value reads back the same."""
    return json.dumps(value, **dumps_options).replace(LEGACY_COMMAND_MARKER, "##\\u005b") + "\n"


def show_result(text: str) -> None:
    """Writes `text`, a command's result, to stdout as `show` does, and
    raises PgsoError when not all of it got there, so that a script whose
    result was lost does not end as if it gave it."""
    if not show(sys.stdout, text):
        raise PgsoError(f"could not write the result to stdout: it took no more for {SINK_WAIT_SECONDS:g} s")


def _writable(fd: int, deadline: float, give_up: Callable[[], bool] | None = None) -> bool:
    """Whether `fd` has room for a write before `deadline` passes, and before
    `give_up` says to stop, which it looks at every
    SINK_SIGNAL_RECHECK_SECONDS."""
    with selectors.DefaultSelector() as selector:
        selector.register(fd, selectors.EVENT_WRITE)
        while give_up is None or not give_up():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            if give_up is not None:
                remaining = min(remaining, SINK_SIGNAL_RECHECK_SECONDS)
            if selector.select(remaining):
                return True
    return False


def hermetic_environment(home: pathlib.Path) -> dict[str, str]:
    environment = {
        key: os.environ[key]
        for key in INHERITED_ENVIRONMENT_KEYS
        if key in os.environ
    }
    environment["HOME"] = str(home)
    return environment


class CommandFailed(PgsoError):
    """A command that ran and failed on its own: an exit code it may not
    return, a timeout, or stderr where none may be. Its run was real, unlike
    a command that could not start or was cancelled."""


class PipelineCancelled(BaseException):
    """SIGINT or SIGTERM ended a `cancellation_guard` block. Like
    `KeyboardInterrupt`, it subclasses `BaseException` rather than `Exception`
    so retry, fallback, and checkpoint-verification handlers never swallow it."""


def cancellation_epoch() -> int:
    """Monotonic counter incremented each time `cancellation_guard` handles a signal."""
    return _cancellation_epoch


def await_future(
    future: concurrent.futures.Future[T],
    *,
    poll_seconds: float = WORKER_CANCEL_RECHECK_SECONDS,
) -> T:
    """Wait for `future` with short timeouts so main-thread signal handlers run
    promptly even when Linux delivers SIGTERM/SIGINT to a worker thread."""
    while True:
        try:
            return future.result(timeout=poll_seconds)
        except concurrent.futures.TimeoutError:
            pass


def wait_futures(
    futures: Iterable[concurrent.futures.Future[Any]],
    *,
    return_when: str = concurrent.futures.ALL_COMPLETED,
    poll_seconds: float = WORKER_CANCEL_RECHECK_SECONDS,
) -> tuple[set[concurrent.futures.Future[Any]], set[concurrent.futures.Future[Any]]]:
    """Wait on `futures` with short timeouts so main-thread signal handlers run
    promptly even when Linux delivers SIGTERM/SIGINT to a worker thread."""
    pending = set(futures)
    done: set[concurrent.futures.Future[Any]] = set()
    while pending:
        finished, pending = concurrent.futures.wait(
            pending,
            timeout=poll_seconds,
            return_when=return_when,
        )
        done |= finished
        if return_when == concurrent.futures.FIRST_COMPLETED and done:
            break
        if return_when == concurrent.futures.FIRST_EXCEPTION and any(
            not item.cancelled() and item.exception() is not None for item in finished
        ):
            break
    return done, pending


@contextlib.contextmanager
def cancellation_guard() -> Iterator[None]:
    """Turns SIGINT and SIGTERM on the main thread into PipelineCancelled, a
    BaseException, for the block. The handler tells each command that runs off the main thread
    (`child_process.pass_on`), and puts the script's handlers back before it
    raises, so a signal as the block ends leaves nothing swapped
    (`child_process.Handlers`), and a second signal goes to the script's own
    handler. Off the main thread it changes nothing."""

    def cancel(signum: int, _frame: object) -> None:
        global _cancellation_epoch
        _cancellation_epoch += 1
        child_process.pass_on(signum)
        handlers.restore()
        raise PipelineCancelled(f"pipeline cancelled by {signal.Signals(signum).name}")

    handlers = child_process.Handlers({signal.SIGINT: cancel, signal.SIGTERM: cancel})
    with handlers:
        yield


def write_command_log(
    path: pathlib.Path,
    *,
    argv: tuple[str, ...],
    elapsed_seconds: float,
    returncode: int | None,
    stdout: str,
    stderr: str,
    status: str,
    stdout_total_chars: int | None = None,
    stderr_total_chars: int | None = None,
    stdout_truncated: bool = False,
    stderr_truncated: bool = False,
) -> None:
    payload = {
        "argv": argv,
        "command_class": pathlib.Path(argv[0]).name,
        "elapsed_seconds": elapsed_seconds,
        "returncode": returncode,
        "status": status,
        "stderr": stderr,
        "stderr_total_chars": (
            len(stderr) if stderr_total_chars is None else stderr_total_chars
        ),
        "stderr_truncated": stderr_truncated,
        "stdout": stdout,
        "stdout_total_chars": (
            len(stdout) if stdout_total_chars is None else stdout_total_chars
        ),
        "stdout_truncated": stdout_truncated,
    }
    make_folder(path.parent, "command log folder")
    try:
        with path.open("w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2, sort_keys=True)
            stream.write("\n")
    except OSError as error:
        raise PgsoError(f"could not write command log: {path_error(path, error)}") from error


_write_log = write_command_log


class _Shown:
    """A take for `child_process.Child.read`: keeps each chunk of a command's
    output in `capture` and shows it on `sink`. The Child calls it on the
    block's own thread, the one that reads `capture` after."""

    def __init__(self, sink: TextIO, capture: _BoundedCapture, give_up: Callable[[], bool]) -> None:
        self.sink = sink
        self.capture = capture
        # `show`'s: a wait for room on `sink` ends once this says so.
        self.give_up = give_up
        # Whether some output did not reach `sink`; the log keeps it all.
        self.dropped = False

    def __call__(self, chunk: str) -> None:
        self.capture.append(chunk)
        if not show(self.sink, chunk, self.give_up):
            self.dropped = True


def _wait_for_command(
    child: child_process.Child,
    started: float,
    timeout_s: float,
    heartbeat: Callable[[float], None],
    cancel_event: threading.Event | None = None,
) -> bool:
    """Waits for the command to end within `timeout_s` seconds of `started`,
    and calls `heartbeat` with the seconds it has run every
    COMMAND_HEARTBEAT_SECONDS while it runs; whether it ran past its limit.
    The command's output is read only while this waits, and a heartbeat can
    take long, such as one that waits for room on a full stdout, so the next
    one is due a whole period after the last one ends."""
    deadline = started + timeout_s
    next_heartbeat = started + COMMAND_HEARTBEAT_SECONDS
    while True:
        if cancel_event is not None and cancel_event.is_set():
            return False
        now = time.monotonic()
        if now >= deadline:
            return True
        wait_until = min(deadline, next_heartbeat)
        if cancel_event is not None:
            wait_until = min(wait_until, now + WORKER_CANCEL_RECHECK_SECONDS)
        # Below zero only when the script was stopped, such as by SIGSTOP,
        # between the heartbeat and here; then the wait is a look.
        if child.wait(max(wait_until - now, 0.0)):
            return False
        now = time.monotonic()
        if next_heartbeat <= now < deadline:
            heartbeat(now - started)
            next_heartbeat = time.monotonic() + COMMAND_HEARTBEAT_SECONDS


def parse_build_workers(value: str | None) -> int:
    """Parse `PGSO_BUILD_WORKERS`, defaulting to sequential mode (`1`)."""
    if value is None:
        return DEFAULT_BUILD_WORKERS
    if len(value) > MAX_BUILD_WORKER_DIGITS or not value.isascii() or not value.isdigit() or int(value) < 1:
        raise PgsoError(
            f"{BUILD_WORKERS_ENV} must be a positive integer of at most {MAX_BUILD_WORKER_DIGITS} digits"
        )
    return int(value)


def build_workers() -> int:
    """Configured concurrent PGSO build workers from `PGSO_BUILD_WORKERS`."""
    return parse_build_workers(os.environ.get(BUILD_WORKERS_ENV))


def _worker_cancel_event() -> threading.Event | None:
    return getattr(_worker_state, "cancel_event", None)


@contextlib.contextmanager
def _worker_cancel_scope(cancel_event: threading.Event) -> Iterator[None]:
    previous = _worker_cancel_event()
    _worker_state.cancel_event = cancel_event
    try:
        yield
    finally:
        _worker_state.cancel_event = previous


def run_build_steps(
    steps: Sequence[Callable[[], T]],
    *,
    workers: int | None = None,
) -> list[T]:
    """Run independent build steps sequentially or with bounded worker threads.

    Results are returned in exact `steps` order. With `workers > 1`, a failure
    or signal cancels only workers owned by this call and waits for started
    workers to stop and clean up before raising.
    """
    worker_limit = build_workers() if workers is None else workers
    if isinstance(worker_limit, bool) or not isinstance(worker_limit, int) or worker_limit < 1:
        raise PgsoError(f"{BUILD_WORKERS_ENV} must be a positive integer, not {worker_limit!r}")
    if not steps:
        return []
    if worker_limit == 1 or len(steps) == 1:
        return [step() for step in steps]

    cancel_event = threading.Event()
    start_epoch = cancellation_epoch()

    def is_cancelled() -> bool:
        return cancel_event.is_set() or cancellation_epoch() != start_epoch

    def run_one(step: Callable[[], T]) -> T:
        if is_cancelled():
            raise PipelineCancelled("build step cancelled")
        try:
            with _worker_cancel_scope(cancel_event):
                return step()
        except BaseException:
            cancel_event.set()
            raise

    pool = concurrent.futures.ThreadPoolExecutor(
        max_workers=min(worker_limit, len(steps)), thread_name_prefix="pgso-build"
    )
    try:
        futures = [pool.submit(run_one, step) for step in steps]
        wait_futures(futures)
    except BaseException:
        cancel_event.set()
        pool.shutdown(wait=True, cancel_futures=True)
        raise
    else:
        pool.shutdown(wait=True)

    # An earlier step may have stopped in response to a later step's error.
    # Report the build error, not the cancellation it caused.
    for future in futures:
        failure = future.exception()
        if failure is not None and not isinstance(failure, PipelineCancelled):
            raise failure
    return [future.result() for future in futures]


def run_checked(
    argv: Sequence[str | os.PathLike[str]],
    *,
    cwd: pathlib.Path,
    env: Mapping[str, str] | None,
    timeout_s: float,
    log_path: pathlib.Path,
    require_empty_stderr: bool = False,
    max_capture_chars: int | None = None,
    allowed_returncodes: Sequence[int] = (0,),
    stdin_pipe: bool = False,
) -> CommandResult:
    """Run `argv`, logging its output to `log_path`.

    `stdin_pipe` gives the command a stdin pipe that stays open, with nothing
    written to it, until the command exits. Otherwise it inherits stdin.
    """
    argv_tuple = tuple(os.fspath(argument) for argument in argv)
    if not argv_tuple:
        raise PgsoError("cannot run an empty command")
    try:
        child_process.check_time_limit(timeout_s)
    except ValueError as error:
        raise PgsoError(f"command timeout: {error}") from error
    capture_limit = MAX_CAPTURED_OUTPUT_CHARS if max_capture_chars is None else max_capture_chars
    if capture_limit <= 0:
        raise PgsoError("command capture limit must be positive")
    cancel_event = _worker_cancel_event()
    if cancel_event is not None and cancel_event.is_set():
        raise PipelineCancelled(f"build step cancelled before starting: {argv_tuple[0]}")

    command_display = shlex.join(argv_tuple)
    emit_progress(f"command started: {command_display} (log: {log_path})")
    started = time.monotonic()
    stdout_capture = _BoundedCapture(capture_limit)
    stderr_capture = _BoundedCapture(capture_limit)
    cancelled_by: int | None = None
    cancelled_by_sibling = False
    # The child owns the command's process group and its pipes, and ends them
    # all on every way out of the block; it reads the output while this
    # thread waits in it. A signal stops the command; the block logs it as
    # cancelled, and leaving the block raises the signal again to the
    # script's handler. Off the main thread, only the main thread's guard
    # tells the child of a signal (`child_process.pass_on`).
    with contextlib.ExitStack() as owned:
        try:
            child = owned.enter_context(child_process.started(
                argv_tuple,
                cwd=cwd,
                env=None if env is None else dict(env),
                stdin=subprocess.PIPE if stdin_pipe else None,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                encoding="utf-8",
                errors="replace",
            ))
        except OSError as error:
            elapsed_seconds = time.monotonic() - started
            _write_log(
                log_path,
                argv=argv_tuple,
                elapsed_seconds=elapsed_seconds,
                returncode=None,
                stdout="",
                stderr=str(error),
                status="spawn_failed",
            )
            emit_progress(
                f"command spawn failed in {elapsed_seconds:.3f}s: "
                f"{command_display}: {error}"
            )
            if isinstance(error, FileNotFoundError):
                raise PgsoError(f"executable not found: {argv_tuple[0]}") from error
            raise PgsoError(f"could not start command: {error}") from error

        # Once the command got a signal, the script is ending, so a write to
        # a full stdout or stderr no longer waits for room.
        def signalled() -> bool:
            return child.signal is not None or (cancel_event is not None and cancel_event.is_set())

        stdout_shown = _Shown(sys.stdout, stdout_capture, signalled)
        stderr_shown = _Shown(sys.stderr, stderr_capture, signalled)
        child.read("stdout", stdout_shown)
        child.read("stderr", stderr_shown)
        timed_out = _wait_for_command(
            child,
            started,
            timeout_s,
            lambda seconds: emit_progress(f"command still running after {seconds:.1f}s: {command_display} (log: {log_path})", signalled),
            cancel_event=cancel_event,
        )
        # What is left of the group, such as a grandchild that holds the
        # output pipes open, ends with the command, so the reads end too.
        child.finish()
        process = child.process
        # The time the command ran, not the time its output took to drain.
        elapsed_seconds = (child.exited_at if child.exited_at is not None else time.monotonic()) - started
        stdout = stdout_capture.take_text()
        stderr = stderr_capture.take_text()
        for shown, name in ((stdout_shown, "stdout"), (stderr_shown, "stderr")):
            if shown.dropped:
                emit_progress(f"some output of {command_display} did not reach {name}; the log has all of it: {log_path}", signalled)

        def write_status(status: str) -> None:
            _write_log(
                log_path,
                argv=argv_tuple,
                elapsed_seconds=elapsed_seconds,
                returncode=process.returncode,
                stdout=stdout,
                stderr=stderr,
                status=status,
                stdout_total_chars=stdout_capture.total_chars,
                stderr_total_chars=stderr_capture.total_chars,
                stdout_truncated=stdout_capture.truncated,
                stderr_truncated=stderr_capture.truncated,
            )

        if child.signal is not None:
            cancelled_by = child.signal
            write_status("cancelled")
            emit_progress(f"command cancelled after {elapsed_seconds:.3f}s: {command_display}", signalled)
        elif cancel_event is not None and cancel_event.is_set():
            cancelled_by_sibling = True
            write_status("cancelled")
            emit_progress(f"command cancelled after {elapsed_seconds:.3f}s: {command_display}", signalled)

    if cancelled_by is not None:
        # The script's handler of the signal did not raise.
        raise PipelineCancelled(f"command cancelled by {signal.Signals(cancelled_by).name}: {argv_tuple[0]}")
    if cancelled_by_sibling:
        raise PipelineCancelled(f"command cancelled after sibling failure: {argv_tuple[0]}")

    def fail(status: str, message: str) -> CommandFailed:
        """The CommandFailed to raise after its status is logged. A log that
        cannot be written, which `_write_log` reports as a PgsoError, is the
        cause of the error, not a replacement for it, so the command's
        failure is never lost. The run fails either way."""
        failure = CommandFailed(message)
        try:
            write_status(status)
        except PipelineCancelled:
            raise
        except (OSError, PgsoError) as log_error:
            failure.add_note(f"its log could not be written: {log_error}")
            failure.__cause__ = log_error
        return failure

    if timed_out:
        failure = fail("timed_out", f"command timed out after {timeout_s:g} seconds: {argv_tuple[0]}")
        emit_progress(
            f"command timed out in {elapsed_seconds:.3f}s: {command_display}"
        )
        raise failure

    result = CommandResult(
        argv=argv_tuple,
        returncode=process.returncode,
        stdout=stdout,
        stderr=stderr,
        elapsed_seconds=elapsed_seconds,
        stdout_total_chars=stdout_capture.total_chars,
        stderr_total_chars=stderr_capture.total_chars,
        stdout_truncated=stdout_capture.truncated,
        stderr_truncated=stderr_capture.truncated,
    )
    if result.returncode not in allowed_returncodes:
        failure = fail("failed", f"command failed with exit code {result.returncode}: {argv_tuple[0]}")
        emit_progress(
            f"command failed in {elapsed_seconds:.3f}s: {command_display} "
            f"(exit: {result.returncode})"
        )
        raise failure

    if require_empty_stderr and stderr:
        failure = fail("unexpected_stderr", f"command wrote unexpected stderr: {stderr}")
        emit_progress(
            f"command rejected stderr in {elapsed_seconds:.3f}s: {command_display}"
        )
        raise failure

    write_status("passed")
    emit_progress(f"command passed in {elapsed_seconds:.3f}s: {command_display}")
    return result
