"""The one way a script under `scripts/` starts a child process.

Each child starts in its own process group, so stopping the group also stops
what the child started, such as the fuzzer processes of `zig build fuzz` or a
grandchild that holds the output pipes open. The group is stopped whatever
ends the wait: the child's own end, the time limit, an error, Ctrl-C, SIGTERM,
or SIGHUP (R3.9). `run` needs a time limit (R2.3).

A child in its own group does not get the terminal's Ctrl-C or a signal sent
to the script's group, so the script passes them on. While a child runs,
Ctrl-C, SIGTERM, and SIGHUP stop the group and then do what they would have
done without the child: Ctrl-C raises KeyboardInterrupt, a handler of the
script's own runs, such as pgso's `cancellation_guard`, and a signal with its
default action ends the script.

`scripts/tests/test_child_process.py` fails when a script starts a child
another way.
"""

from __future__ import annotations

import contextlib
import os
import signal
import subprocess
import threading
from collections.abc import Iterator, Sequence

# How long a stopped group has to end after SIGTERM, before SIGKILL.
STOP_GRACE_SECONDS = 5

_PASSED_ON = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


class _Ended(BaseException):
    """A signal with its default action, raised while a child runs."""


def start(argv: Sequence[str | os.PathLike[str]], **options: object) -> subprocess.Popen:
    """`argv` started in its own process group, with `subprocess.Popen`'s
    `options`. For a caller that watches the child itself, such as pgso's
    `run_checked`: it owns the child and calls `stop` on every way out."""
    return subprocess.Popen(argv, start_new_session=True, **options)


def stop(process: subprocess.Popen) -> None:
    """Stops `process` and every process left in its group: SIGTERM, then
    SIGKILL once the child ends or STOP_GRACE_SECONDS pass. A group's id stays
    taken while any process of the group lives, so the signals reach only that
    group, even after the child was waited for."""
    _signal_group(process, signal.SIGTERM)
    try:
        process.wait(timeout=STOP_GRACE_SECONDS)
    except subprocess.TimeoutExpired:
        pass
    _signal_group(process, signal.SIGKILL)
    process.wait()


def _signal_group(process: subprocess.Popen, signum: int) -> None:
    try:
        os.killpg(process.pid, signum)
    except (ProcessLookupError, PermissionError):
        # The group is gone, or holds only the ended child: macOS refuses a
        # signal to a group of zombies with EPERM.
        pass


@contextlib.contextmanager
def started(argv: Sequence[str | os.PathLike[str]], **options: object) -> Iterator[subprocess.Popen]:
    """`argv` started with `start` for the block. Leaving the block, by any
    way, stops the child's group and waits for it. Each pipe belongs to the
    code that reads it, which closes it: closing a pipe that another thread
    still reads would wait for that read, which a process outside the group
    can hold open."""
    with _passed_on() as signals:
        process = start(argv, **options)
        try:
            signals.arm()
            yield process
        finally:
            signals.disarm()
            stop(process)


def run(
    argv: Sequence[str | os.PathLike[str]],
    *,
    timeout_s: float,
    input: bytes | str | None = None,
    check: bool = False,
    **options: object,
) -> subprocess.CompletedProcess:
    """`argv` run to its end, as `subprocess.run` runs it, with stdout and
    stderr captured unless `options` names them. When it runs past
    `timeout_s`, its group is stopped and TimeoutExpired carries the output
    read so far."""
    options.setdefault("stdout", subprocess.PIPE)
    options.setdefault("stderr", subprocess.PIPE)
    if input is not None:
        options["stdin"] = subprocess.PIPE
    with started(argv, **options) as process:
        # Only this thread reads the pipes, so it closes them, however the
        # run ends.
        with _pipes_closed(process):
            try:
                stdout, stderr = process.communicate(input, timeout=timeout_s)
            except subprocess.TimeoutExpired:
                stop(process)
                try:
                    stdout, stderr = process.communicate(timeout=STOP_GRACE_SECONDS)
                except subprocess.TimeoutExpired:
                    # A process that left the group holds the pipes open.
                    stdout = stderr = None
                raise subprocess.TimeoutExpired(process.args, timeout_s, output=stdout, stderr=stderr) from None
    completed = subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)
    if check:
        completed.check_returncode()
    return completed


@contextlib.contextmanager
def _pipes_closed(process: subprocess.Popen) -> Iterator[None]:
    """Closes `process`'s pipes when the block ends, by any way."""
    try:
        yield
    finally:
        for pipe in (process.stdout, process.stderr, process.stdin):
            if pipe is not None:
                # Input not yet written has nobody to read it now.
                with contextlib.suppress(BrokenPipeError):
                    pipe.close()


class _Signals:
    """Ctrl-C, SIGTERM, and SIGHUP while a child runs. While the caller waits
    on the child, armed, the first one goes at once to the handler the script
    had, or raises _Ended for a signal with its default action, so the caller
    stops the child. While the child starts or stops, it is kept, and goes on
    when the wait begins or after the block, so nothing ends the script
    between starting the child and owning it or while it stops the child."""

    def __init__(self, handlers: dict[int, object]) -> None:
        self.handlers = handlers
        self.armed = False
        self.kept: int | None = None
        self.ended: int | None = None

    def receive(self, signum: int, _frame: object) -> None:
        if self.kept is not None or self.ended is not None:
            return
        self.kept = signum
        if self.armed:
            self.pass_on()

    def arm(self) -> None:
        self.armed = True
        if self.kept is not None:
            self.pass_on()

    def disarm(self) -> None:
        self.armed = False

    def pass_on(self) -> None:
        signum, self.kept = self.kept, None
        self.armed = False
        handler = self.handlers[signum]
        if handler is signal.SIG_DFL:
            self.ended = signum
            raise _Ended
        handler(signum, None)
        # The handler did not raise, so the caller still waits on the child.
        self.armed = True


@contextlib.contextmanager
def _passed_on() -> Iterator[_Signals]:
    """Ctrl-C, SIGTERM, and SIGHUP go to a `_Signals` for the block, on the
    main thread, where Python runs signal handlers. A signal the script
    ignores stays ignored. After the block the script's handlers are back,
    and a signal still kept, or one with its default action, is raised again
    to them."""
    handlers = {}
    if threading.current_thread() is threading.main_thread():
        for signum in _PASSED_ON:
            handler = signal.getsignal(signum)
            if handler is signal.SIG_DFL or callable(handler):
                handlers[signum] = handler
    signals = _Signals(handlers)
    for signum in handlers:
        signal.signal(signum, signals.receive)
    try:
        yield signals
    finally:
        for signum, handler in handlers.items():
            signal.signal(signum, handler)
        again = signals.ended if signals.ended is not None else signals.kept
        if again is not None:
            signal.raise_signal(again)
