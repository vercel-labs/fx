#!/usr/bin/env python3
"""Runs a program on a terminal that answers late.

Usage: slowtty.py [--delay-ms N] [--answers-only] [--drop-cursor-answers] [--burst HEX] [--type-after OUT_HEX IN_HEX] [--log PATH] -- PROGRAM [ARG...]

The program gets a pseudo-terminal of its own, the size of this one. What it
writes reaches this terminal at once. Every byte this terminal sends, the
answers to the program's queries and the keys a person types, reaches the
program N milliseconds (600 by default) after it arrived, in order, as on a
terminal that is slow to answer. The relay ends when the program ends, with
its exit status.

--answers-only: only this terminal's reports are late, in the order it sent
them, as a terminal answers its queries in order: cursor position, device
attributes, color, and mode reports. Every other byte, such as a key or a
paste, reaches the program at once.
--drop-cursor-answers: this terminal never answers a cursor position query,
but answers every other query.
--burst HEX: holds every byte this terminal sends until it answers a device
attributes query, then sends the bytes HEX stands for and every held byte in
one write, as a slow link delivers what a person typed together with the
terminal's answers. Bytes after that go at once.
--type-after OUT_HEX IN_HEX: once the program has written the bytes OUT_HEX,
sends it the bytes IN_HEX in a write of their own, as a key a person types at
that moment.
--log PATH: writes the line "answer" to PATH each time this terminal sends a
cursor position report, so a test can wait until the terminal has read every
byte the program wrote before its cursor query, and "burst" when --burst sends.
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


USAGE = "usage: slowtty.py [--delay-ms N] [--answers-only] [--drop-cursor-answers] [--burst HEX] [--type-after OUT_HEX IN_HEX] [--log PATH] -- PROGRAM [ARG...]"
CURSOR_REPORT = re.compile(rb"\x1b\[\d+;\d+R")
# Every report a terminal sends back to a query: a cursor position, a
# private-mode report such as device attributes or a color scheme, an OSC
# reply such as the background color, or a DCS reply.
TERMINAL_REPORT = re.compile(
    rb"\x1b\[\d+;\d+R|\x1b\[\?[\d;]*\$?[cnuy]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1bP[^\x1b]*\x1b\\"
)
DEVICE_ATTRIBUTES_REPORT = re.compile(rb"\x1b\[\?[\d;]*c")


def parse_args(argv):
    delay_ms = 600
    answers_only = False
    drop_cursor_answers = False
    burst = None
    type_after = None
    log_path = None
    args = list(argv)
    while args and args[0] != "--":
        if args[0] == "--delay-ms" and len(args) > 1:
            delay_ms = int(args[1])
            args = args[2:]
        elif args[0] == "--answers-only":
            answers_only = True
            args = args[1:]
        elif args[0] == "--drop-cursor-answers":
            drop_cursor_answers = True
            args = args[1:]
        elif args[0] == "--burst" and len(args) > 1:
            burst = bytes.fromhex(args[1])
            args = args[2:]
        elif args[0] == "--type-after" and len(args) > 2:
            type_after = (bytes.fromhex(args[1]), bytes.fromhex(args[2]))
            args = args[3:]
        elif args[0] == "--log" and len(args) > 1:
            log_path = args[1]
            args = args[2:]
        else:
            raise SystemExit(USAGE)
    if not args or len(args) < 2:
        raise SystemExit(USAGE)
    return delay_ms, answers_only, drop_cursor_answers, burst, type_after, log_path, args[1:]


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
    """The bytes of `data` in order, each run marked as a terminal report or not."""
    parts = []
    start = 0
    for match in TERMINAL_REPORT.finditer(data):
        if match.start() > start:
            parts.append((False, data[start:match.start()]))
        parts.append((True, match.group()))
        start = match.end()
    if start < len(data):
        parts.append((False, data[start:]))
    return parts


def relay(delay_ms, answers_only, drop_cursor_answers, burst, type_after, log_path, program):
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
    # What --burst holds until the terminal answers a device attributes query.
    burst_held = b"" if burst is not None else None
    # The end of what the program wrote, until --type-after finds its bytes.
    written_tail = b"" if type_after is not None else None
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
                if written_tail is not None:
                    written_tail = (written_tail + data)[-(len(type_after[0]) + len(data)):]
                    if type_after[0] in written_tail:
                        write_all(master, type_after[1])
                        written_tail = None
            if stdin_open and stdin in readable:
                data = os.read(stdin, 65536)
                if not data:
                    stdin_open = False
                    continue
                now = time.monotonic()
                if drop_cursor_answers:
                    data = CURSOR_REPORT.sub(b"", data)
                    if not data:
                        continue
                if log_path is not None and CURSOR_REPORT.search(data):
                    with open(log_path, "a") as log:
                        log.write("answer\n")
                if burst_held is not None:
                    burst_held += data
                    if DEVICE_ATTRIBUTES_REPORT.search(burst_held):
                        write_all(master, burst + burst_held)
                        burst_held = None
                        if log_path is not None:
                            with open(log_path, "a") as log:
                                log.write("burst\n")
                    continue
                if burst is not None:
                    write_all(master, data)
                    continue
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
    delay_ms, answers_only, drop_cursor_answers, burst, type_after, log_path, program = parse_args(sys.argv[1:])
    sys.exit(relay(delay_ms, answers_only, drop_cursor_answers, burst, type_after, log_path, program))


if __name__ == "__main__":
    main()
