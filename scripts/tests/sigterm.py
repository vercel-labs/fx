"""SIGTERM's default action for the children that the scripts tests start.

A test run started with SIGTERM ignored, as `trap '' TERM` starts one, starts
each child with it ignored. Neither a shell nor `scripts/child_process.py`
undoes that: both keep a signal that was ignored at their start ignored. A
child that a test stops with SIGTERM then runs on until the SIGKILL after
`child_process.STOP_GRACE_SECONDS`, or for good where no SIGKILL comes
(FXC-4211, FXC-4267). Each test that stops a child gives it the default
action, which a run from a terminal has, so it holds however its run was
started."""

from __future__ import annotations

import contextlib
import signal
from collections.abc import Iterator


@contextlib.contextmanager
def default_sigterm() -> Iterator[None]:
    """Gives SIGTERM its default action while the block starts children
    through code that sets no action of its own, such as a script's call of
    `child_process.run`, and puts the action back after it."""
    previous = signal.signal(signal.SIGTERM, signal.SIG_DFL)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)


def default_sigterm_in_child() -> None:
    """The `preexec_fn` of a child that a test starts itself: gives the child
    SIGTERM's default action and leaves the test's own alone."""
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
