"""The one way a script under `scripts/` starts a child process.

Each child starts in its own process group, so stopping the group also stops
what the child started, such as the fuzzer processes of `zig build fuzz` or a
grandchild that holds the output pipes open. `started` gives a `Child` for a
`with` block. The `Child` owns the group, the child's pipes, the threads that
read or write them, and, on the main thread, the script's handlers of Ctrl-C,
SIGTERM, and SIGHUP (R3.9). `run` needs a time limit (R2.3).

A child in its own group does not get the terminal's Ctrl-C or a signal sent
to the script's group, so the script passes them on. While a `Child` lives, a
signal does two things only: it is recorded, and the child's group gets
SIGTERM, so the wait for the child ends. Leaving the block stops and reaps the
group, closes the pipes, gives the threads a bounded time to end, puts the
script's handlers back, and only then raises each recorded signal again, in
the order it came, to the handler the script had. A signal that comes while
the group stops, or while the threads end, cuts that wait short: the group
gets SIGKILL at once, and the threads are left. Ctrl-C raises
KeyboardInterrupt, a handler of the script's own runs, such as pgso's
`cancellation_guard`, and a signal with its default action ends the script.

`scripts/tests/test_child_process.py` fails when a script starts a child
another way.
"""

from __future__ import annotations

import codecs
import contextlib
import io
import math
import os
import select
import signal
import subprocess
import threading
import time
from collections.abc import Callable, Iterator, Sequence

# How long a stopped group has to end after SIGTERM, before SIGKILL.
STOP_GRACE_SECONDS = 5
# How long leaving a block waits for its threads once the group has ended. A
# thread still reading then reads a pipe that a process outside the group
# holds open; it is left to end, and to close that pipe, when that process
# does.
THREAD_GRACE_SECONDS = 5
# How much a reading thread asks for at a time.
READ_BYTES = 4096

_PASSED_ON = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

# A test sets this to run code at each named step of a `Child`'s life, such
# as sending a signal at that exact step (`scripts/tests/test_child_process.py`).
_step_hook: Callable[[str], None] | None = None


def _step(name: str) -> None:
    if _step_hook is not None:
        _step_hook(name)


class Child:
    """One child process in its own group, and all that it holds, for the
    `with` block of `started`. Only the `Child` signals, waits for, and reaps
    the child: it signals the group only while the child is not yet reaped,
    since a reaped child's group id can name another group."""

    def __init__(self) -> None:
        self.process: subprocess.Popen | None = None
        # Each signal the block got, once, in the order it came.
        self.signals: list[int] = []
        # When the child was seen to end, by `time.monotonic`.
        self.exited_at: float | None = None
        # How many signals came, each one counted, so a wait can see one more.
        self._received = 0
        self._handlers: dict[int, object] = {}
        self._exited = False
        self._reaping = False
        self._reaped = False
        self._finished = False
        # The pipes that no thread of the `Child` reads or writes: the block
        # uses them on its own thread, and leaving the block closes them.
        self._pipes: list[io.IOBase] = []
        # The threads whose work has not ended, each taken off by itself
        # under `_wake_lock`; those still here once the block is left are
        # left running.
        self._threads: list[threading.Thread] = []
        self._watcher: threading.Thread | None = None
        # The watcher, each thread as it ends, and the signal handler write a
        # byte here, and a wait reads it, so a wait ends at once on any.
        self._wake_read, self._wake_write = os.pipe()
        os.set_blocking(self._wake_read, False)
        os.set_blocking(self._wake_write, False)
        # A thread left running wakes under this lock, so that it never
        # writes to the wake pipe once it is closed, when its number can name
        # another file. The handler takes no lock; it runs only while the
        # pipe is open.
        self._wake_lock = threading.Lock()
        self._wake_closed = False
        # The wake pipe of the script before this `Child` (`_take_signals`).
        self._old_wakeup: int | None = None
        # How a reading thread decodes a pipe in text mode, when the block
        # names no `errors` (`_start`). A child's output is outside text, and
        # a strict decode would stop the thread at the first byte that is not
        # UTF-8 and lose the rest.
        self._decode_errors = "surrogateescape"

    @property
    def signal(self) -> int | None:
        """The first signal the block got, or None."""
        return self.signals[0] if self.signals else None

    def read(self, name: str, take: Callable[[str | bytes], None]) -> None:
        """Reads the child's `name` pipe, "stdout" or "stderr", on a thread of
        its own until the pipe ends, and gives each chunk to `take` as it
        comes: text for a pipe in text mode, with line ends as `subprocess`
        gives them, else bytes. Text is decoded with the `errors` the block
        was started with, or, when it named none, with "surrogateescape", so
        bytes that are not UTF-8 stay in the text and `display` in
        `scripts/zig_imports.py` shows them as \\xNN. The thread owns the pipe
        and closes it."""
        pipe = self._take_pipe(name)
        self._run_thread(_read_all, pipe, take, self._decode_errors)

    def collect(self, name: str) -> Callable[[], str | bytes]:
        """Reads the child's `name` pipe as `read` does, and gives a function
        that returns all that was read so far."""
        empty = "" if isinstance(getattr(self.process, name), io.TextIOBase) else b""
        chunks: list[str | bytes] = []
        self.read(name, chunks.append)
        return lambda: empty.join(chunks)

    def feed(self, data: str | bytes) -> None:
        """Writes `data` to the child's stdin on a thread of its own, then
        closes it. A child that ends without reading it all loses the rest."""
        pipe = self._take_pipe("stdin")
        self._run_thread(_write_all, pipe, data)

    def wait(self, timeout_s: float) -> bool:
        """Whether the child ended within `timeout_s` seconds. When the
        script gets a signal, the child is stopped, so the wait ends once it
        has, after STOP_GRACE_SECONDS at most."""
        deadline = time.monotonic() + timeout_s
        while not self._exited:
            if self.signals:
                self.stop()
                return True
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            _step("waiting")
            self._sleep(remaining)
        return True

    def stop(self) -> None:
        """Stops the child and every process left in its group, and reaps the
        child: SIGTERM, then SIGKILL once the child ends or STOP_GRACE_SECONDS
        pass. Once the child is reaped, it does nothing."""
        if self.process is None or self._reaped:
            return
        received = self._received
        self._signal_group(signal.SIGTERM)
        _step("stopping")
        self._wait_until(time.monotonic() + STOP_GRACE_SECONDS, received)
        self._signal_group(signal.SIGKILL)
        self._wait_until(None)
        self._reaping = True
        self.process.wait()
        self._reaped = True
        if self._watcher is not None:
            self._watcher.join()

    def finish(self) -> None:
        """Ends what the block began: stops and reaps the group, closes the
        pipes the block used, and waits up to THREAD_GRACE_SECONDS for the
        threads. Leaving the block does this too, once."""
        if self._finished:
            return
        self._finished = True
        self.stop()
        for pipe in self._pipes:
            # Input not yet written has nobody to read it now.
            with contextlib.suppress(BrokenPipeError):
                pipe.close()
        self._pipes = []
        received = self._received
        _step("joining")
        deadline = time.monotonic() + THREAD_GRACE_SECONDS
        while self._running():
            remaining = deadline - time.monotonic()
            if remaining <= 0 or self._received > received:
                break
            self._sleep(remaining)

    def _running(self) -> bool:
        """Whether a thread of the block has work that has not ended."""
        with self._wake_lock:
            return bool(self._threads)

    def _take_pipe(self, name: str) -> io.IOBase:
        pipe = getattr(self.process, name)
        if pipe is None or pipe not in self._pipes:
            raise ValueError(f"the child has no {name} pipe of its own to give")
        self._pipes.remove(pipe)
        return pipe

    def _run_thread(self, target: Callable[..., None], *args: object) -> None:
        def run() -> None:
            try:
                target(*args)
            finally:
                # Off the list before its wake, under the same lock, so a
                # wait that the wake ends finds it gone; the thread itself
                # can still be alive for a while after.
                with self._wake_lock:
                    self._threads.remove(thread)
                    if not self._wake_closed:
                        self._wake()

        thread = threading.Thread(target=run, daemon=True)
        with self._wake_lock:
            self._threads.append(thread)
        try:
            thread.start()
        except BaseException:
            with self._wake_lock:
                self._threads.remove(thread)
            raise

    def _start(self, argv: Sequence[str | os.PathLike[str]], options: dict[str, object]) -> None:
        self._decode_errors = options.get("errors") or self._decode_errors
        self.process = subprocess.Popen(argv, start_new_session=True, **options)
        self._pipes = [pipe for pipe in (self.process.stdin, self.process.stdout, self.process.stderr) if pipe is not None]
        watcher = threading.Thread(target=self._watch, daemon=True)
        try:
            watcher.start()
        except BaseException:
            # Nothing would see the child end, so leaving the block does not
            # wait for it: it kills the group at once and reaps the child.
            self._exited = True
            raise
        self._watcher = watcher
        # A signal that came while the child started could not stop it yet.
        if self.signals:
            self._signal_group(signal.SIGTERM)

    def _watch(self) -> None:
        """Waits for the child to end without reaping it, so its group id
        stays its own until `stop` reaps it."""
        with contextlib.suppress(ChildProcessError):
            # Raised when the child was reaped already: it has ended.
            os.waitid(os.P_PID, self.process.pid, os.WEXITED | os.WNOWAIT)
        self.exited_at = time.monotonic()
        self._exited = True
        self._wake()

    def _receive(self, signum: int, _frame: object) -> None:
        """The handler of a passed-on signal while the `Child` lives: it only
        records the signal and stops the group, so it never raises in the
        middle of the `Child`'s work."""
        self._received += 1
        if signum not in self.signals:
            self.signals.append(signum)
        if self.process is not None and not self._reaping:
            self._signal_group(signal.SIGTERM)
        self._wake()

    def _take_signals(self) -> None:
        """Puts `_receive` in place of each passed-on handler that is the
        default or a function, on the main thread, where Python runs signal
        handlers. A signal the script ignores stays ignored."""
        if threading.current_thread() is not threading.main_thread():
            return
        # The system can give a signal to any thread, such as a reader in
        # its read, while this thread waits on the wake pipe. Python then
        # writes the signal's number to the pipe, so the wait ends at once
        # and the handler runs.
        self._old_wakeup = signal.set_wakeup_fd(self._wake_write, warn_on_full_buffer=False)
        for signum in _PASSED_ON:
            handler = signal.getsignal(signum)
            if handler is signal.SIG_DFL or callable(handler):
                # Kept first, so that leaving puts it back even when a signal
                # comes between the two lines.
                self._handlers[signum] = handler
                signal.signal(signum, self._receive)
                _step("installing")

    def _end(self) -> None:
        """Leaves the block: `finish`, then the script's handlers back, then
        each recorded signal raised again to them."""
        try:
            if self.process is not None:
                self.finish()
        finally:
            _step("restoring")
            for signum, handler in self._handlers.items():
                signal.signal(signum, handler)
            if self._old_wakeup is not None:
                signal.set_wakeup_fd(self._old_wakeup)
            # The watcher writes to the wake pipe until the child ends, and
            # a thread left running checks under the lock.
            if self._watcher is None or not self._watcher.is_alive():
                with self._wake_lock:
                    self._wake_closed = True
                    os.close(self._wake_read)
                    os.close(self._wake_write)
            for signum in self.signals:
                signal.raise_signal(signum)

    def _signal_group(self, signum: int) -> None:
        try:
            os.killpg(self.process.pid, signum)
        except (ProcessLookupError, PermissionError):
            # The group is gone, or holds only the ended child: macOS refuses a
            # signal to a group of zombies with EPERM.
            pass

    def _wake(self) -> None:
        with contextlib.suppress(BlockingIOError):
            os.write(self._wake_write, b"\0")

    def _sleep(self, seconds: float | None) -> None:
        """Waits up to `seconds` (None for no limit) for a wake."""
        ready, _, _ = select.select([self._wake_read], [], [], seconds)
        if ready:
            with contextlib.suppress(BlockingIOError):
                os.read(self._wake_read, 4096)

    def _wait_until(self, deadline: float | None, received: int | None = None) -> None:
        """Waits until the child ends, until `deadline` passes, or, given the
        count of signals `received` before, until another signal comes."""
        while not self._exited:
            if received is not None and self._received > received:
                return
            if deadline is None:
                self._sleep(None)
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            self._sleep(remaining)


def _read_all(pipe: io.IOBase, take: Callable[[str | bytes], None], errors: str) -> None:
    # `read` of a pipe waits for all it asks for, or for the pipe's end, so
    # each read takes what the pipe has now.
    try:
        if isinstance(pipe, io.TextIOWrapper):
            raw = pipe.buffer
            decoder = io.IncrementalNewlineDecoder(codecs.getincrementaldecoder(pipe.encoding)(errors=errors), translate=True)
        else:
            raw, decoder = pipe, None
        read = getattr(raw, "read1", raw.read)
        while chunk := read(READ_BYTES):
            if decoder is None:
                take(chunk)
            elif text := decoder.decode(chunk):
                take(text)
        if decoder is not None and (text := decoder.decode(b"", final=True)):
            take(text)
    finally:
        pipe.close()


def _write_all(pipe: io.IOBase, data: str | bytes) -> None:
    with contextlib.suppress(BrokenPipeError):
        try:
            pipe.write(data)
        finally:
            pipe.close()


@contextlib.contextmanager
def started(argv: Sequence[str | os.PathLike[str]], **options: object) -> Iterator[Child]:
    """`argv` started in its own process group, with `subprocess.Popen`'s
    `options`, as a `Child` for the block. Leaving the block, by any way,
    ends the `Child` as the module's docstring says."""
    child = Child()
    try:
        child._take_signals()
        _step("starting")
        child._start(argv, options)
        _step("started")
        yield child
    finally:
        child._end()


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
    if timeout_s is None or not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ValueError(f"a child needs a time limit of some seconds, not {timeout_s!r}")
    options.setdefault("stdout", subprocess.PIPE)
    options.setdefault("stderr", subprocess.PIPE)
    if input is not None:
        options["stdin"] = subprocess.PIPE
    with started(argv, **options) as child:
        stdout = child.collect("stdout") if child.process.stdout is not None else None
        stderr = child.collect("stderr") if child.process.stderr is not None else None
        if input is not None:
            child.feed(input)
        ended = child.wait(timeout_s)
        child.finish()
        output = stdout() if stdout is not None else None
        errors = stderr() if stderr is not None else None
        if not ended:
            raise subprocess.TimeoutExpired(child.process.args, timeout_s, output=output, stderr=errors)
    completed = subprocess.CompletedProcess(child.process.args, child.process.returncode, output, errors)
    if check:
        completed.check_returncode()
    return completed
