#!/usr/bin/env python3
"""Runs a program on a terminal that answers late.

Usage: slowtty.py [--delay-ms N] [--answers-only] [--log PATH] -- PROGRAM [ARG...]

The program gets a pseudo-terminal of its own, the size of this one. What it
writes reaches this terminal at once. Every byte this terminal sends, the
answers to the program's queries and the keys a person types, reaches the
program N milliseconds (600 by default) after it arrived, in order, as on a
terminal that is slow to answer. The relay ends when the program ends, with
its exit status.

--answers-only: only this terminal's cursor position reports are late; every
other byte, such as a key or a paste, reaches the program at once.
--log PATH: writes the line "answer" to PATH each time this terminal sends a
cursor position report, so a test can wait until the terminal has read every
byte the program wrote before its cursor query.
"""

import errno
import fcntl
import os
import pty
import re
import select
import signal
import sys
import termios
import time
import tty


USAGE = "usage: slowtty.py [--delay-ms N] [--answers-only] [--log PATH] -- PROGRAM [ARG...]"
CURSOR_REPORT = re.compile(rb"\x1b\[\d+;\d+R")


def parse_args(argv):
    delay_ms = 600
    answers_only = False
    log_path = None
    args = list(argv)
    while args and args[0] != "--":
        if args[0] == "--delay-ms" and len(args) > 1:
            delay_ms = int(args[1])
            args = args[2:]
        elif args[0] == "--answers-only":
            answers_only = True
            args = args[1:]
        elif args[0] == "--log" and len(args) > 1:
            log_path = args[1]
            args = args[2:]
        else:
            raise SystemExit(USAGE)
    if not args or len(args) < 2:
        raise SystemExit(USAGE)
    return delay_ms, answers_only, log_path, args[1:]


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


def split_answers(data):
    """The bytes of `data` in order, each run marked as a cursor report or not."""
    parts = []
    start = 0
    for match in CURSOR_REPORT.finditer(data):
        if match.start() > start:
            parts.append((False, data[start:match.start()]))
        parts.append((True, match.group()))
        start = match.end()
    if start < len(data):
        parts.append((False, data[start:]))
    return parts


def relay(delay_ms, answers_only, log_path, program):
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
                    continue
                now = time.monotonic()
                if log_path is not None and CURSOR_REPORT.search(data):
                    with open(log_path, "a") as log:
                        log.write("answer\n")
                if not answers_only:
                    held.append((now + delay_ms / 1000.0, data))
                    continue
                for is_answer, part in split_answers(data):
                    held.append((now + delay_ms / 1000.0 if is_answer else now, part))
                # Bytes go out when they are due; bytes due at the same time
                # keep the order they came in.
                held.sort(key=lambda entry: entry[0])
    finally:
        if saved is not None:
            termios.tcsetattr(stdin, termios.TCSAFLUSH, saved)
    _, status = os.waitpid(pid, 0)
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    return 128 + os.WTERMSIG(status)


def main():
    delay_ms, answers_only, log_path, program = parse_args(sys.argv[1:])
    sys.exit(relay(delay_ms, answers_only, log_path, program))


if __name__ == "__main__":
    main()
