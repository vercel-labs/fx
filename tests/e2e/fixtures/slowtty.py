#!/usr/bin/env python3
"""Runs a program on a terminal that answers late.

Usage: slowtty.py [--delay-ms N] -- PROGRAM [ARG...]

The program gets a pseudo-terminal of its own, the size of this one. What it
writes reaches this terminal at once. Every byte this terminal sends, the
answers to the program's queries and the keys a person types, reaches the
program N milliseconds (600 by default) after it arrived, in order, as on a
terminal that is slow to answer. The relay ends when the program ends, with
its exit status.
"""

import errno
import fcntl
import os
import pty
import select
import signal
import sys
import termios
import time
import tty


def parse_args(argv):
    delay_ms = 600
    args = list(argv)
    while args and args[0] != "--":
        if args[0] == "--delay-ms" and len(args) > 1:
            delay_ms = int(args[1])
            args = args[2:]
        else:
            raise SystemExit("usage: slowtty.py [--delay-ms N] -- PROGRAM [ARG...]")
    if not args or len(args) < 2:
        raise SystemExit("usage: slowtty.py [--delay-ms N] -- PROGRAM [ARG...]")
    return delay_ms, args[1:]


def copy_size(source_fd, target_fd):
    try:
        size = fcntl.ioctl(source_fd, termios.TIOCGWINSZ, b"\0" * 8)
        fcntl.ioctl(target_fd, termios.TIOCSWINSZ, size)
    except OSError:
        pass


def start(program, master, slave):
    pid = os.fork()
    if pid == 0:
        os.close(master)
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        for fd in (0, 1, 2):
            os.dup2(slave, fd)
        if slave > 2:
            os.close(slave)
        try:
            os.execvp(program[0], program)
        finally:
            os._exit(127)
    os.close(slave)
    return pid


def write_all(fd, data):
    while data:
        try:
            written = os.write(fd, data)
        except InterruptedError:
            continue
        data = data[written:]


def relay(delay_ms, program):
    stdin = sys.stdin.fileno()
    stdout = sys.stdout.fileno()
    master, slave = pty.openpty()
    copy_size(stdin, slave)
    pid = start(program, master, slave)

    resized = [False]

    def on_winch(_signum, _frame):
        resized[0] = True

    signal.signal(signal.SIGWINCH, on_winch)
    saved = termios.tcgetattr(stdin) if os.isatty(stdin) else None
    if saved is not None:
        tty.setraw(stdin)
    # Each entry is (when it is due, in seconds of the monotonic clock, bytes).
    held = []
    stdin_open = True
    try:
        while True:
            if resized[0]:
                resized[0] = False
                copy_size(stdin, master)
            now = time.monotonic()
            while held and held[0][0] <= now:
                write_all(master, held.pop(0)[1])
            timeout = max(0.0, held[0][0] - now) if held else None
            watched = [master] + ([stdin] if stdin_open else [])
            try:
                readable, _, _ = select.select(watched, [], [], timeout)
            except InterruptedError:
                continue
            if master in readable:
                try:
                    data = os.read(master, 65536)
                except OSError as err:
                    if err.errno != errno.EIO:
                        raise
                    data = b""
                if not data:
                    break
                write_all(stdout, data)
            if stdin_open and stdin in readable:
                data = os.read(stdin, 65536)
                if not data:
                    stdin_open = False
                else:
                    held.append((time.monotonic() + delay_ms / 1000.0, data))
    finally:
        if saved is not None:
            termios.tcsetattr(stdin, termios.TCSAFLUSH, saved)
    _, status = os.waitpid(pid, 0)
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    return 128 + os.WTERMSIG(status)


def main():
    delay_ms, program = parse_args(sys.argv[1:])
    sys.exit(relay(delay_ms, program))


if __name__ == "__main__":
    main()
