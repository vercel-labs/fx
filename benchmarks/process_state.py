"""Whether a process still runs, for the benchmark tests. scripts/tests/
process_state.py keeps the same rule for the scripts tests: benchmarks and
scripts import nothing from each other."""

from __future__ import annotations

import os
import pathlib
import subprocess

# How long `ps` may take to print one state (RULES.md R2.3).
PS_TIMEOUT_SECONDS = 10

# The states of a process that has exited: a zombie, and a dead one that
# its reaper takes (running()).
STOPPED_STATES = ("Z", "X", "x")


def process_state(pid: int) -> str | None:
    """The state letter of `pid`, such as "S", "R" or "Z", from
    /proc/<pid>/stat where /proc exists, else from `ps -o stat= -p`, or None
    when it cannot be read: the process is gone, or its state is hidden.
    running() tells those two apart."""
    if pathlib.Path("/proc/self/stat").exists():
        try:
            record = pathlib.Path(f"/proc/{pid}/stat").read_text()
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            # PermissionError: /proc hides the pid, as with hidepid=1.
            return None
        # The state follows the last ")", since the name can hold one.
        return record.rsplit(")", 1)[1].split()[0]
    listed = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)],
        capture_output=True,
        text=True,
        timeout=PS_TIMEOUT_SECONDS,
    )
    return listed.stdout.strip()[:1] or None


def running(pid: int) -> bool:
    """Whether `pid` still runs. os.kill(pid, 0) alone is not enough: it
    succeeds for a zombie too, and a process that is not this one's own
    child stays a zombie until whoever reaps orphans waits for it. Under a
    subreaper that reaps late, such as a container's init or a tool that
    runs the tests, a stopped process can stay one until the test command
    ends. A zombie is stopped, and so is a dead one: /proc shows a zombie
    as "X" (or "x" on older kernels) while its reaper takes it, so a check
    right after one that saw "Z" can see "X" (FXC-3651). A process whose
    state cannot be read, such as a pid that /proc hides or one that `ps`
    prints nothing for, is asked once more: only one that is gone by then,
    reaped since the first check, is stopped."""
    if not exists(pid):
        return False
    state = process_state(pid)
    if state is None:
        return exists(pid)
    return state not in STOPPED_STATES


def exists(pid: int) -> bool:
    """Whether a process `pid` is there, a zombie too. PermissionError means
    that it is there but belongs to another user."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True
