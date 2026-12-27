"""The one way a script under `scripts/` starts a child process.

Each child starts in its own process group, so stopping the group also stops
what the child started, such as the fuzzer processes of `zig build fuzz` or a
grandchild that holds the output pipes open. `started` gives a `Child` for a
`with` block. The `Child` owns the group, the child's pipes, and, on the main
thread, the script's handlers of Ctrl-C, SIGTERM, and SIGHUP (RULES D7). It starts
no thread: while the block waits in the Child (`wait`, `stop`, `finish`, or a
read of `stream`), one pump on the block's own thread moves the child's output
and input and sees the child end. `run` needs a time limit (RULES D10), and every
time limit holds whatever the child writes: the pump looks at its deadline
before each wait, and `wait(0)`, the one look that does not wait, is a call of
its own. Every time limit of a script is checked by `check_time_limit`.

A child in its own group does not get the terminal's Ctrl-C or a signal sent
to the script's group, so the Child passes them on:

- While the Child lives, its handler of each of the three signals does
  nothing. Python writes the signal's number to the Child's wake pipe as the
  signal comes, and the pump reads it there, so a signal never cuts the
  Child's work in the middle.
- The Child swaps those handlers in, and back, with the three signals held
  (`Handlers`, `_signals_held`): one that comes during a swap waits until the
  swap is whole, and the Child then takes it itself.
- The first signal stops the group: SIGTERM, then SIGKILL once the child ends
  or STOP_GRACE_SECONDS pass. The call that the block waits in then ends as it
  says: `wait` gives True, and a read of `stream` meets the end.
- A second signal kills the group at once, and the reads end, whoever holds
  the other end of a pipe.
- Leaving the block stops and reaps the group, closes every pipe, puts the
  script's handlers back, and only then raises each signal it got again, in
  the order it came, to the handler the script had. One function reads every
  signal (`_take_signals`): those in the wake pipe first, then those held,
  which came later. Two that came in one hold go in number order, since the
  system keeps no order for them. The signals stay held until each one got
  is raised again, so one that comes after the close took the held ones
  runs after all of them (`_replay`). Ctrl-C raises
  KeyboardInterrupt, a handler of the script's own runs, such as pgso's
  `cancellation_guard`, and a signal with its default action ends the script.

Python runs signal handlers only on the main thread, so all of this holds only
for a Child there. A Child on another thread swaps no handler and gets a
signal only when a handler of the script's own on the main thread passes it on
(`pass_on`), as `cancellation_guard` does; it then stops its group the same
way, and raises nothing again.

The pump sees the child end without reaping it, by `pidfd_open` on Linux and
by kqueue on macOS, so the group is signalled only while its id is still the
child's.

`scripts/tests/test_child_process.py` fails when a script starts a child
another way.
"""

from __future__ import annotations

import argparse
import codecs
import contextlib
import functools
import io
import math
import os
import select
import selectors
import signal
import subprocess
import threading
import time
from collections.abc import Callable, Iterator, Mapping, Sequence

# How long a stopped group has to end after SIGTERM, before SIGKILL.
STOP_GRACE_SECONDS = 5
# How long leaving a block reads what is left of the output the Child reads,
# once the group has ended. A process outside the group can hold a pipe open;
# the pipe is then closed with the rest unread.
DRAIN_GRACE_SECONDS = 5
# How much the pump reads from a pipe at a time.
READ_BYTES = 32768
# A write of at most this much to a pipe that has room never waits.
WRITE_BYTES = getattr(select, "PIPE_BUF", 512)

_PASSED_ON = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

# A test sets this to run code at each named step, such as sending a signal at
# that exact step (`scripts/tests/test_child_process.py`).
_step_hook: Callable[[str], None] | None = None


def _step(name: str) -> None:
    if _step_hook is not None:
        _step_hook(name)


def check_time_limit(seconds: object) -> float:
    """`seconds`, when it is a time limit of some seconds (RULES D10); else
    ValueError, for None, a bool, NaN, infinity, zero, or less. Every time
    limit of a script is checked here: a child's, and each option and file
    value that gives one (`time_limit_option`)."""
    if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or not math.isfinite(seconds) or seconds <= 0:
        raise ValueError(f"a time limit must be some seconds, not {seconds!r}")
    return float(seconds)


def time_limit_option(text: str) -> float:
    """A command-line option's time limit, as `check_time_limit` checks it:
    the `type` of an argparse option."""
    try:
        return check_time_limit(float(text))
    except ValueError as error:
        raise argparse.ArgumentTypeError(str(error)) from None


@contextlib.contextmanager
def _signals_held() -> Iterator[None]:
    """Holds Ctrl-C, SIGTERM, and SIGHUP on this thread for the block: one
    that comes waits, and its handler runs as the block ends. On the main
    thread, the one where Python runs handlers, no handler of theirs runs
    inside the block, since the scripts start no other thread that the
    system could give them to."""
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, _PASSED_ON)
    try:
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)


class Handlers:
    """Handlers of the passed-on signals in place of the script's own, while
    it is entered, on the main thread; off it, where Python sets none, it
    changes nothing. Each swap, in and back, runs with the signals held, so a
    signal finds either the old handlers or the new ones, never some of each.
    A new handler raises nothing, or first puts the old ones back with
    `restore`: then a signal that comes as the block ends, before the swap
    back holds the signals, still leaves nothing swapped."""

    def __init__(self, handlers: Mapping[int, Callable[[int, object], None]], wakeup_fd: int | None = None) -> None:
        self._new = dict(handlers)
        self._wakeup_fd = wakeup_fd
        self._old: dict[int, object] = {}
        self._old_wakeup = -1
        # Whether the swap in set the wakeup fd, so the swap back puts the
        # old one back only then.
        self._wakeup_swapped = False
        self._swapped = False

    def __enter__(self) -> Handlers:
        with _signals_held():
            self.swap_in()
        return self

    def __exit__(self, *_exc: object) -> None:
        self.restore()

    def restore(self) -> None:
        """Puts the script's handlers back; once, however often it is called."""
        with _signals_held():
            self.swap_back()

    def swap_in(self) -> None:
        """The swap in, for a caller that holds the signals."""
        if threading.current_thread() is not threading.main_thread():
            return
        self._swapped = True
        try:
            if self._wakeup_fd is not None:
                self._old_wakeup = signal.set_wakeup_fd(self._wakeup_fd, warn_on_full_buffer=False)
                self._wakeup_swapped = True
            for signum, handler in self._new.items():
                _step(f"swapping {signal.Signals(signum).name}")
                # Kept first, so that the swap back puts it back even when
                # the next line fails.
                self._old[signum] = signal.getsignal(signum)
                signal.signal(signum, handler)
        except BaseException:
            self.swap_back()
            raise

    def swap_back(self) -> None:
        """The swap back, for a caller that holds the signals."""
        if not self._swapped:
            return
        self._swapped = False
        for signum, handler in self._old.items():
            _step(f"restoring {signal.Signals(signum).name}")
            signal.signal(signum, handler)
        if self._wakeup_swapped:
            self._wakeup_swapped = False
            signal.set_wakeup_fd(self._old_wakeup)

    def signals(self) -> tuple[int, ...]:
        """The signals whose handlers this swaps."""
        return tuple(self._old)


# Each Child off the main thread, which `pass_on` tells of a signal. Changed
# under the lock, which a signal's handler can take again on the same thread.
_off_main: dict[int, Child] = {}
_off_main_lock = threading.RLock()


def pass_on(signum: int) -> None:
    """Tells each Child off the main thread of `signum`, a signal that the
    main thread got. A handler of the script's own calls it, as pgso's
    `cancellation_guard` does, since Python gives a signal only to the main
    thread. A Child is listed only while its wake pipe is open."""
    with _off_main_lock:
        for child in _off_main.values():
            with contextlib.suppress(BlockingIOError):
                os.write(child._wake_write, bytes([signum]))


class _Reader:
    """The take of one output pipe that the pump reads (`Child.read`), with
    the decoder of a pipe in text mode."""

    def __init__(self, pipe: io.IOBase, take: Callable[[str | bytes], None], errors: str) -> None:
        self.take = take
        self.decoder = None
        if isinstance(pipe, io.TextIOWrapper):
            self.decoder = io.IncrementalNewlineDecoder(codecs.getincrementaldecoder(pipe.encoding)(errors=errors), translate=True)

    def give(self, data: bytes) -> None:
        """Gives `data` to the take; b"" is the pipe's end."""
        if self.decoder is None:
            if data:
                self.take(data)
        elif text := self.decoder.decode(data, final=not data):
            self.take(text)


class _Stream(io.RawIOBase):
    """One output pipe that the block reads itself (`Child.stream`)."""

    def __init__(self, child: Child, name: str, deadline: float) -> None:
        super().__init__()
        self._child = child
        self._name = name
        self._deadline = deadline

    def readable(self) -> bool:
        return True

    def readinto(self, buffer: memoryview) -> int:
        return self._child._read_stream(self._name, buffer, self._deadline)


class Child:
    """One child process in its own group, and all that it holds, for the
    `with` block of `started`. Only the Child signals, waits for, and reaps
    the child, and it signals the group only while the child is not yet
    reaped, since a reaped child's group id can name another group. Use it on
    the thread that started it."""

    def __init__(self) -> None:
        self.process: subprocess.Popen | None = None
        # Each signal the block got, once, in the order it came.
        self.signals: list[int] = []
        # When the child was seen to end, by `time.monotonic`.
        self.exited_at: float | None = None
        # How many signals came, each one counted, so a wait can see one more.
        self._received = 0
        self._thread = threading.current_thread()
        self._on_main = self._thread is threading.main_thread()
        self._handlers: Handlers | None = None
        self._selector: selectors.BaseSelector | None = None
        self._wake_read: int | None = None
        self._wake_write: int | None = None
        # What tells the pump that the child ended: a pidfd, or a kqueue.
        self._exit_watch: object | None = None
        # The child's pipes that are still open, by name; leaving closes them.
        self._pipes: dict[str, io.IOBase] = {}
        self._taken: set[str] = set()
        self._readers: dict[str, _Reader] = {}
        self._input = memoryview(b"")
        self._exited = False
        self._stopping = False
        self._kill_at = 0.0
        self._killed = False
        self._reaped = False
        self._finished = False
        # The signal mask that `_close` held the signals from, which `_replay`
        # puts back.
        self._held_mask: set[int] | None = None

    @property
    def signal(self) -> int | None:
        """The first signal the block got, or None."""
        self._take_signals()
        return self.signals[0] if self.signals else None

    def read(self, name: str, take: Callable[[str | bytes], None]) -> None:
        """Reads the child's `name` pipe, "stdout" or "stderr", while the
        block waits in the Child, and gives each chunk to `take` as it comes,
        on the block's thread: text for a pipe in text mode, with line ends as
        `subprocess` gives them, else bytes."""
        pipe = self._take_pipe(name)
        self._readers[name] = _Reader(pipe, take, self._text_errors)
        self._selector.register(pipe.fileno(), selectors.EVENT_READ, functools.partial(self._read_some, name))

    def collect(self, name: str) -> Callable[[], str | bytes]:
        """Reads the child's `name` pipe as `read` does, and gives a function
        that returns all that was read so far."""
        empty = "" if isinstance(self._pipes.get(name), io.TextIOBase) else b""
        chunks: list[str | bytes] = []
        self.read(name, chunks.append)
        return lambda: empty.join(chunks)

    def feed(self, data: str | bytes) -> None:
        """Writes `data` to the child's stdin while the block waits in the
        Child, then closes it. A buffer that is not bytes, such as an
        `array.array`, goes as all its bytes. A child that ends without
        reading it all loses the rest."""
        # A child with no stdin pipe of its own is told so first, whatever
        # `data` is, and a refused `data` leaves the pipe to a later feed.
        pipe = self._pipe_to_give("stdin")
        if isinstance(data, str):
            if not isinstance(pipe, io.TextIOBase):
                raise TypeError("a child's stdin takes bytes unless the child runs in text mode")
            data = data.encode(pipe.encoding, self._text_errors)
        # Refuses what is not a buffer, such as a number or a list, and a
        # buffer whose bytes are not in one piece, before the pipe is taken.
        # The view counts bytes, as `_write_some` slices it by the bytes
        # each write took, not by the buffer's own items.
        view = memoryview(data).cast("B")
        self._take_pipe("stdin")
        self._input = view
        if not self._input:
            self._close_pipe("stdin")
            return
        self._selector.register(pipe.fileno(), selectors.EVENT_WRITE, self._write_some)

    def stream(self, name: str, timeout_s: float) -> io.BufferedReader:
        """The child's `name` pipe as a file that the block reads itself, such
        as for `tarfile`. Each read waits in the Child, so the rest moves
        meanwhile. Once the block got a signal, a read stops the group and
        meets the end. The whole stream has `timeout_s` seconds: a read after
        that raises TimeoutError."""
        deadline = time.monotonic() + check_time_limit(timeout_s)
        self._take_pipe(name)
        return io.BufferedReader(_Stream(self, name, deadline), READ_BYTES)

    def wait(self, timeout_s: float) -> bool:
        """Whether the child ended within `timeout_s` seconds; zero looks
        without a wait. When the block gets a signal, the child is stopped,
        so the wait ends once it has: after STOP_GRACE_SECONDS at most, or at
        once on a second signal."""
        if isinstance(timeout_s, bool) or not isinstance(timeout_s, (int, float)) or not math.isfinite(timeout_s) or timeout_s < 0:
            raise ValueError(f"a wait takes some seconds or none, not {timeout_s!r}")
        if timeout_s == 0:
            self._look()
        else:
            self._pump(lambda: self._exited or bool(self.signals), time.monotonic() + timeout_s)
        if self.signals:
            self.stop()
            return True
        return self._exited

    def stop(self) -> None:
        """Stops the child and every process left in its group, and reaps the
        child: SIGTERM, then SIGKILL once the child ends or STOP_GRACE_SECONDS
        pass, or at once on a second signal. Once the child is reaped, it does
        nothing."""
        if self.process is None or self._reaped:
            return
        if not self._exited:
            if not self._stopping:
                self._terminate()
            _step("stopping")
            self._pump(lambda: self._exited, None)
        # What is left of the group, such as a grandchild, ends with the
        # child, while the group's id is still the child's.
        self._signal_group(signal.SIGKILL)
        self.process.wait()
        self._reaped = True
        self._close_exit_watch()

    def finish(self) -> None:
        """Ends what the block began: stops and reaps the group, reads what is
        left of the output the Child reads, for DRAIN_GRACE_SECONDS at most and
        not at all once the block got a signal, and closes every pipe. Leaving
        the block does this too, once."""
        if self._finished:
            return
        self._finished = True
        try:
            self.stop()
            # Input not yet written has nobody to read it now.
            self._close_pipe("stdin")
            _step("draining")
            if self._readers and self.signal is None:
                received = self._received
                self._pump(lambda: not self._readers or self._received > received, time.monotonic() + DRAIN_GRACE_SECONDS)
        finally:
            self._close_pipes()

    def _receive(self, _signum: int, _frame: object) -> None:
        """The handler of a passed-on signal while the Child lives. It does
        nothing, so it cuts nothing: Python has already written the signal's
        number to the wake pipe, where the pump reads it."""

    def _take_signals(self, held: tuple[int, ...] = ()) -> None:
        """Notes each passed-on signal that came, in the order it came, on the
        Child's own thread: first each one whose number waits in the wake
        pipe, which came before the signals were held, then each of `held`
        that waits while they are held, which came after. It is the one
        reader of both, so no caller can take them in another order. Two of
        `held` that both wait are taken in number order, since the system
        keeps no order for them."""
        if threading.current_thread() is not self._thread:
            return
        while self._wake_read is not None:
            try:
                data = os.read(self._wake_read, READ_BYTES)
            except BlockingIOError:
                break
            if not data:
                break
            for number in data:
                if number in _PASSED_ON:
                    self._note(number)
        if held and self._on_main:
            for signum in sorted(signal.sigpending() & set(held)):
                signal.sigwait({signum})
                self._note(signum)

    def _note(self, signum: int) -> None:
        self._received += 1
        if signum not in self.signals:
            self.signals.append(signum)

    def _open(self) -> None:
        """Makes what the Child needs before the child starts, with the
        signals held, so that each thing has its owner from the moment it is
        made."""
        with _signals_held():
            self._wake_read, self._wake_write = os.pipe()
            os.set_blocking(self._wake_read, False)
            os.set_blocking(self._wake_write, False)
            self._selector = selectors.DefaultSelector()
            self._selector.register(self._wake_read, selectors.EVENT_READ, self._take_signals)
            if self._on_main:
                # A signal the script ignores stays ignored.
                ours = {signum: self._receive for signum in _PASSED_ON if _passes_on(signal.getsignal(signum))}
                self._handlers = Handlers(ours, wakeup_fd=self._wake_write)
                self._handlers.swap_in()
                # A signal that came during the swap waits, held. The Child
                # takes it here, as the close takes one, so the system's own
                # order for held signals, which differs between systems,
                # decides nothing.
                self._take_signals(self._handlers.signals())
            else:
                with _off_main_lock:
                    _off_main[id(self)] = self

    def _start(self, argv: Sequence[str | os.PathLike[str]], options: dict[str, object]) -> None:
        # How `read` decodes and `feed` encodes a pipe in text mode: with the
        # block's `errors`, or, when it named none, with "surrogateescape". A
        # child's output is outside text, and a strict decode would fail at
        # the first byte that is not UTF-8 and lose the rest; this way the
        # bytes stay, `display` in `scripts/zig_imports.py` shows them as
        # \\xNN, and text read from one child goes to another unchanged. A
        # name the block gives is its own, even an empty one, as `subprocess`
        # takes it.
        errors = options.get("errors")
        self._text_errors = "surrogateescape" if errors is None else str(errors)
        self.process = subprocess.Popen(argv, start_new_session=True, **options)
        self._pipes = {name: pipe for name in ("stdin", "stdout", "stderr") if (pipe := getattr(self.process, name)) is not None}
        try:
            self._watch_exit()
        except BaseException:
            # Nothing would see the child end, so leaving the block does not
            # wait for it: it kills the group at once and reaps the child.
            self._exited = True
            raise

    def _watch_exit(self) -> None:
        pid = self.process.pid
        if hasattr(os, "pidfd_open"):
            self._exit_watch = os.pidfd_open(pid)
            self._selector.register(self._exit_watch, selectors.EVENT_READ, self._note_exit)
            return
        if not hasattr(select, "kqueue"):
            raise OSError("this system has no way to see a child end without reaping it")
        self._exit_watch = select.kqueue()
        try:
            self._exit_watch.control([select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT, select.KQ_NOTE_EXIT)], 0, 0)
        except ProcessLookupError:
            # The child ended already. It stays a zombie, its id its own,
            # until `stop` reaps it.
            self._note_exit()
            return
        self._selector.register(self._exit_watch.fileno(), selectors.EVENT_READ, self._note_exit)

    def _note_exit(self) -> None:
        if self._exited:
            return
        self._exited = True
        self.exited_at = time.monotonic()
        self._unregister(self._exit_fd())

    def _exit_fd(self) -> int | None:
        if self._exit_watch is None:
            return None
        return self._exit_watch if isinstance(self._exit_watch, int) else self._exit_watch.fileno()

    def _close_exit_watch(self) -> None:
        watch, self._exit_watch = self._exit_watch, None
        if watch is None:
            return
        self._unregister(watch if isinstance(watch, int) else watch.fileno())
        if isinstance(watch, int):
            os.close(watch)
        else:
            watch.close()

    def _terminate(self) -> None:
        self._signal_group(signal.SIGTERM)
        self._stopping = True
        self._kill_at = time.monotonic() + STOP_GRACE_SECONDS

    def _act(self) -> None:
        """Stops the group for the signals noted so far: the first starts a
        stop, and a second kills the group at once. A stop whose grace has
        passed kills the group too."""
        self._take_signals()
        if self.process is None or self._exited:
            return
        if self.signals and not self._stopping:
            self._terminate()
        if self._stopping and not self._killed and (self._received >= 2 or time.monotonic() >= self._kill_at):
            self._signal_group(signal.SIGKILL)
            self._killed = True

    def _pump(self, done: Callable[[], bool], deadline: float | None) -> bool:
        """Moves the child's output and input, and notes its end and each
        signal, until `done()` or until `deadline` passes (None: no deadline);
        whether `done()`. The deadline is looked at before each wait, so a
        pipe that stays readable, or a child that writes all the time, keeps
        nothing going past it. `_look` is the one look that does not wait."""
        while True:
            self._act()
            if done():
                return True
            now = time.monotonic()
            if deadline is not None and now >= deadline:
                return False
            timeout = None if deadline is None else deadline - now
            if self._stopping and not self._killed and not self._exited:
                until_kill = max(self._kill_at - now, 0.0)
                timeout = until_kill if timeout is None else min(timeout, until_kill)
            _step("waiting")
            for key, _events in self._selector.select(timeout):
                key.data()

    def _look(self) -> None:
        """One look that does not wait (`wait(0)`): moves what is ready now,
        and notes the child's end and each signal."""
        self._act()
        for key, _events in self._selector.select(0):
            key.data()
        self._act()

    def _read_some(self, name: str) -> None:
        reader = self._readers[name]
        data = os.read(self._pipes[name].fileno(), READ_BYTES)
        if not data:
            self._close_pipe(name)
        reader.give(data)

    def _write_some(self) -> None:
        try:
            written = os.write(self._pipes["stdin"].fileno(), self._input[:WRITE_BYTES])
        except BrokenPipeError:
            # The child closed its stdin: nobody reads the rest.
            written = len(self._input)
        self._input = self._input[written:]
        if not self._input:
            self._close_pipe("stdin")

    def _read_stream(self, name: str, buffer: memoryview, deadline: float) -> int:
        """One read of the `name` pipe for `stream`: what came before
        `deadline`, the end once the block got a signal, or TimeoutError once
        the deadline has passed, however much the child still writes."""
        pipe = self._pipes.get(name)
        if pipe is None:
            return 0
        fd = pipe.fileno()
        got: list[bytes] = []
        # Read only while the block asks, so that output it has not asked for
        # waits in the pipe.
        self._selector.register(fd, selectors.EVENT_READ, lambda: got.append(os.read(fd, len(buffer))))
        try:
            self._pump(lambda: bool(got) or bool(self.signals), deadline)
        finally:
            self._unregister(fd)
        if not got:
            if self.signals:
                self.stop()
                return 0
            raise TimeoutError(f"the child's {name} did not end within its time limit")
        data = got[0]
        if not data:
            self._close_pipe(name)
        buffer[: len(data)] = data
        return len(data)

    def _pipe_to_give(self, name: str) -> io.IOBase:
        """The child's `name` pipe, if the block has not taken it yet."""
        pipe = self._pipes.get(name)
        if pipe is None or name in self._taken:
            raise ValueError(f"the child has no {name} pipe of its own to give")
        return pipe

    def _take_pipe(self, name: str) -> io.IOBase:
        pipe = self._pipe_to_give(name)
        self._taken.add(name)
        return pipe

    def _unregister(self, fd: int | None) -> None:
        if fd is not None and self._selector is not None:
            with contextlib.suppress(KeyError, ValueError):
                self._selector.unregister(fd)

    def _close_pipe(self, name: str) -> None:
        pipe = self._pipes.pop(name, None)
        if pipe is None:
            return
        self._readers.pop(name, None)
        self._unregister(pipe.fileno())
        with contextlib.suppress(BrokenPipeError):
            pipe.close()

    def _close_pipes(self) -> None:
        for name in list(self._pipes):
            self._close_pipe(name)

    def _signal_group(self, signum: int) -> None:
        if self._reaped:
            return
        try:
            os.killpg(self.process.pid, signum)
        except (ProcessLookupError, PermissionError):
            # The group is gone, or holds only the ended child: macOS refuses a
            # signal to a group of zombies with EPERM.
            pass

    def _close(self) -> None:
        """Closes all that the Child holds, reaps a child that `finish` left,
        and puts the script's handlers back, all with the signals held, so
        that no handler of the script's runs before all of it is done. It
        leaves them held: `_replay` raises the recorded ones again first."""
        self._held_mask = signal.pthread_sigmask(signal.SIG_BLOCK, _PASSED_ON)
        _step("closing")
        try:
            self._close_pipes()
            if self.process is not None and not self._reaped:
                # `finish` did not end, such as when a take raised.
                self._signal_group(signal.SIGKILL)
                self.process.wait()
                self._reaped = True
        finally:
            swapped = ()
            if self._handlers is not None:
                swapped = self._handlers.signals()
                self._handlers.swap_back()
            self._take_signals(swapped)
            with _off_main_lock:
                _off_main.pop(id(self), None)
            self._close_exit_watch()
            if self._selector is not None:
                self._selector.close()
                self._selector = None
            for fd in (self._wake_read, self._wake_write):
                if fd is not None:
                    os.close(fd)
            self._wake_read = self._wake_write = None
            _step("closed")

    def _replay(self) -> None:
        """Raises each recorded signal again, in the order it came, to the
        script's handler, on the main thread, and then lets go of the signals
        that `_close` held. Each one is raised while they are held, and let go
        alone, so its handler runs before the next one is raised; one that
        came after the close took the held signals waits, held, until every
        one before it has run."""
        mask, self._held_mask = self._held_mask, None
        try:
            if self._on_main:
                for signum in self.signals:
                    signal.raise_signal(signum)
                    # Python runs the handler as the signal is let go.
                    signal.pthread_sigmask(signal.SIG_UNBLOCK, {signum})
                    signal.pthread_sigmask(signal.SIG_BLOCK, {signum})
        finally:
            if mask is not None:
                signal.pthread_sigmask(signal.SIG_SETMASK, mask)

    def _end(self) -> None:
        """Leaves the block: `finish`, then `_close`, then `_replay`."""
        try:
            try:
                if self.process is not None:
                    self.finish()
            finally:
                self._close()
        finally:
            self._replay()


def _passes_on(handler: object) -> bool:
    return handler is signal.SIG_DFL or callable(handler)


@contextlib.contextmanager
def started(argv: Sequence[str | os.PathLike[str]], **options: object) -> Iterator[Child]:
    """`argv` started in its own process group, with `subprocess.Popen`'s
    `options`, as a `Child` for the block. Leaving the block, by any way,
    ends the Child as the module's docstring says."""
    child = Child()
    try:
        child._open()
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
    check_time_limit(timeout_s)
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
