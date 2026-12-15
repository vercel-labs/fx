#!/usr/bin/env python3
"""Time plain fx's launch with many saved sessions, for one or more fx binaries.

For each session count it builds a made-up profile, then runs
`benchmarks/first_frame.py` with that profile as HOME and its workspace as the
working directory. Plain fx checks at every launch whether the session `fx -c`
opens there left an interrupted turn, so the CPU time of a launch shows any
work that grows with saved sessions (RULES.md R2.2).

Each session is a closed root session with one committed turn, written the way
fx writes it: `~/.fx/sessions/v2/<id>/log.jsonl` with checksummed lines, and one
`put` line per session in `index.jsonl` whose log stamp matches the log, so fx
trusts every entry, as on a machine at rest. Half the sessions are in the
workspace and half in another folder. A profile is kept in --work and reused.

Usage:
  python3 benchmarks/startup_saved_sessions.py --binary /tmp/fx-base --binary ./zig-out/bin/fx
  python3 benchmarks/startup_saved_sessions.py --binary ./zig-out/bin/fx --sessions 60000 --runs 10
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

DEFAULT_SESSIONS = (60_000, 200_000)
DEFAULT_RUNS = 10
FIRST_TS_MS = 1_790_000_000_000
SESSION_STEP_MS = 1_000
# Every log gets this modification time, so its stamp is known in advance.
LOG_MTIME_S = 1_790_000_000
HOST_COUNT = 5
OTHER_WORKSPACE = "/Users/example/other"
PRIVATE_DIR_MODE = 0o700
PRIVATE_FILE_MODE = 0o600
FIRST_FRAME = Path(__file__).with_name("first_frame.py")


def crc32c_table() -> list[int]:
    table = []
    for byte in range(256):
        crc = byte
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
        table.append(crc)
    return table


CRC_TABLE = crc32c_table()


def crc32c(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for byte in data:
        crc = CRC_TABLE[(crc ^ byte) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


def framed(payload: str) -> str:
    """One line as fx frames it: the payload, then its CRC32C."""
    return f'{payload},"crc":"{crc32c(payload.encode()):08x}"}}\n'


def session_id(index: int) -> str:
    return f"bench{index:07d}"


def log_text(sid: str, workspace: str, ts: int) -> str:
    w = json.dumps(workspace, ensure_ascii=False)
    lines = [
        f'{{"v":1,"seq":1,"ts":{ts},"kind":"session_created","id":"{sid}","workspace":{w},"role":"root","host":"app"',
        f'{{"v":1,"seq":2,"ts":{ts},"kind":"turn_started","turn":1',
        f'{{"v":1,"seq":3,"ts":{ts},"kind":"item","turn":1,"type":"user","data":{{"text":"Benchmark prompt {sid}"}}',
        f'{{"v":1,"seq":4,"ts":{ts},"kind":"item","turn":1,"type":"assistant","data":{{"text":"Benchmark reply"}}',
        f'{{"v":1,"seq":5,"ts":{ts},"kind":"turn_committed","turn":1',
        f'{{"v":1,"seq":6,"ts":{ts},"kind":"closed"',
    ]
    return "".join(framed(line) for line in lines)


def index_line(sid: str, workspace: str, ts: int, log_len: int) -> str:
    w = json.dumps(workspace, ensure_ascii=False)
    opened = ",".join([str(ts)] + ["0"] * (HOST_COUNT - 1))
    return framed(
        f'{{"op":"put","id":"{sid}","role":"root","host":"app","workspace":{w},"origin":{w},'
        f'"created":{ts},"updated":{ts},"turns":1,"opened":[{opened}],'
        f'"log":{log_len},"log_mtime":{LOG_MTIME_S * 1000},"updated_key":"message","turns_key":"ended"'
    )


def write_private(path: Path, data: bytes) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, PRIVATE_FILE_MODE)
    with os.fdopen(fd, "wb") as out:
        out.write(data)


def generate(home: Path, workspace: str, count: int) -> None:
    """Writes `count` saved sessions under `home`, which must not exist."""
    root = home / ".fx" / "sessions" / "v2"
    root.mkdir(parents=True, mode=PRIVATE_DIR_MODE)
    index = []
    for i in range(count):
        sid = session_id(i)
        where = workspace if i % 2 == 0 else OTHER_WORKSPACE
        ts = FIRST_TS_MS + i * SESSION_STEP_MS
        folder = root / sid
        folder.mkdir(mode=PRIVATE_DIR_MODE)
        data = log_text(sid, where, ts).encode()
        log = folder / "log.jsonl"
        write_private(log, data)
        os.utime(log, (LOG_MTIME_S, LOG_MTIME_S))
        index.append(index_line(sid, where, ts, len(data)))
    write_private(root / "index.jsonl", "".join(index).encode())


def profile(work: Path, count: int) -> tuple[Path, Path]:
    """The home and workspace of the profile with `count` sessions, made once."""
    home = work / f"home-{count}"
    workspace = work / "workspace"
    workspace.mkdir(exist_ok=True)
    done = home / ".complete"
    if not done.exists():
        if home.exists():
            sys.exit(f"error: {home} is an unfinished profile; remove it")
        print(f"generating {count} sessions in {home}", file=sys.stderr)
        generate(home, str(workspace), count)
        done.touch()
    return home, workspace


def count_at_least_one(text: str) -> int:
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", action="append", required=True, help="fx binary to time; repeat for each one")
    parser.add_argument("--sessions", action="append", type=count_at_least_one,
                        help=f"saved sessions in the profile; repeat for each count (default: {DEFAULT_SESSIONS})")
    parser.add_argument("--runs", type=count_at_least_one, default=DEFAULT_RUNS, help="launches per binary and count")
    parser.add_argument("--work", type=Path, help="folder for the profiles, kept between runs (default: a temporary one)")
    args = parser.parse_args()

    temp = None
    work = args.work
    if work is None:
        temp = tempfile.TemporaryDirectory(prefix="fx-startup-sessions-")
        work = Path(temp.name)
    work = work.resolve()
    work.mkdir(parents=True, exist_ok=True)
    failed = False
    for count in args.sessions or DEFAULT_SESSIONS:
        home, workspace = profile(work, count)
        print(f"\n{count} saved sessions", flush=True)
        command = [sys.executable, str(FIRST_FRAME), "--runs", str(args.runs), "--cwd", str(workspace),
                   "--env", f"HOME={home}", "--env", "FX_SOUND=0"]
        for binary in args.binary:
            command += ["--binary", binary]
        failed |= subprocess.run(command).returncode != 0
    if temp:
        temp.cleanup()
    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
