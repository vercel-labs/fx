#!/usr/bin/env python3
"""Time /resume's first page with many saved sessions (S4.10).

The script makes a profile of --sessions saved sessions, each with one turn and
a title, spread over --workspaces folders, and an index.jsonl that lists them,
as fx writes them. For each run it starts fx in the first folder on a fresh
pseudo-terminal, waits for the first frame and --settle-ms of quiet, types
/resume, and times Enter to the moment the newest session's title reaches the
terminal. The first run of a profile has no recent file yet, so it lists every
session and writes the file; later runs read the first page from it.

Usage:
  python3 benchmarks/resume_first_page.py --binary ./zig-out/bin/fx --sessions 60000 --sessions 200000
  python3 benchmarks/resume_first_page.py --binary ./zig-out/bin/fx --sessions 2000 --runs 3 --json out.json
"""

from __future__ import annotations

import argparse
import fcntl
import importlib.util
import json
import os
import re
import select
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("first_frame", HERE / "first_frame.py")
first_frame = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(first_frame)

LIMIT_MS = 5.0
DEFAULT_RUNS = 10
DEFAULT_SETTLE_MS = 3000
QUIET_MS = 500
READY_MARKER = b"Run /help"
TYPE_ECHO_TIMEOUT_S = 10.0
PAGE_TIMEOUT_S = 300.0
ROWS, COLS = 40, 120
FIRST_UPDATED_MS = 1_790_000_000_000
SESSION_STEP_MS = 1_000
PRIVATE_DIR_MODE = 0o700
PRIVATE_FILE_MODE = 0o600
TITLE_PREFIX = "resume bench "
BENCH_MODEL = "openai/gpt-5"
WORK_DIR_PREFIX = "fx-resume-first-page-"
# No model call happens here; a closed loopback port keeps a stray request local.
NO_MODEL_GATEWAY_URL = "http://127.0.0.1:9"


class BenchmarkError(Exception):
    """A failure that stops the run and is printed to stderr."""


def _crc32c_table() -> list[int]:
    table = []
    for n in range(256):
        c = n
        for _ in range(8):
            c = (0x82F63B78 ^ (c >> 1)) if c & 1 else (c >> 1)
        table.append(c)
    return table


CRC_TABLE = _crc32c_table()


def crc32c(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for byte in data:
        crc = CRC_TABLE[(crc ^ byte) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF


def seal(payload: str) -> bytes:
    """One framed line as fx writes it: the payload, its CRC32C, a newline."""
    head = payload.encode()
    return head + b',"crc":"%08x"}\n' % crc32c(head)


def session_id_for(index: int) -> str:
    return f"r{index:011d}"


def log_middle(ts_ms: int) -> bytes:
    """The log lines between a session's first line and its title, the same for each session."""
    lines = [
        f'{{"v":1,"seq":2,"ts":{ts_ms},"kind":"set","key":"prefs","value":{{"provider":"gateway","model":"{BENCH_MODEL}","effort":"auto","fast_mode":false}}',
        f'{{"v":1,"seq":3,"ts":{ts_ms},"kind":"set","key":"permissions","value":{{"schema_version":2,"next_generation":1,"rules":[]}}',
        f'{{"v":1,"seq":4,"ts":{ts_ms},"kind":"set","key":"language","value":"und-Latn"',
        f'{{"v":1,"seq":5,"ts":{ts_ms},"kind":"turn_started","turn":1',
        f'{{"v":1,"seq":6,"ts":{ts_ms},"kind":"item","turn":1,"type":"user","data":{{"text":"bench","images":[],"work_id":null}}',
        f'{{"v":1,"seq":7,"ts":{ts_ms},"kind":"item","turn":1,"type":"assistant","data":{{"text":"done","provider_replay":null,"standalone_response":false}}',
        f'{{"v":1,"seq":8,"ts":{ts_ms},"kind":"item","turn":1,"type":"turn_end","data":{{"files":[],"turn_summary":{{"started_at_ms":{ts_ms},"completed_at_ms":{ts_ms},"thinking_duration_ms":0,"turn_duration_ms":0,"token_progress":{{"input_tokens":1,"output_tokens":1,"input_exact":false,"output_exact":true}}}}}}',
        f'{{"v":1,"seq":9,"ts":{ts_ms},"kind":"turn_committed","turn":1',
    ]
    return b"".join(seal(line) for line in lines)


def write_profile(root: Path, sessions: int, workspaces: int) -> list[Path]:
    """Writes the profile and returns the workspace folders, newest first."""
    folders = [root / f"project-{n}" for n in range(workspaces)]
    for folder in folders:
        folder.mkdir(parents=True)
    store = root / "home" / ".fx" / "sessions" / "v2"
    store.mkdir(parents=True, mode=PRIVATE_DIR_MODE)
    (store / ".tmp").mkdir(mode=PRIVATE_DIR_MODE)
    middle = log_middle(FIRST_UPDATED_MS)
    closed = seal(f'{{"v":1,"seq":11,"ts":{FIRST_UPDATED_MS},"kind":"closed"')
    index_lines = []
    for i in range(sessions):
        session_id = session_id_for(i)
        workspace = str(folders[i % workspaces])
        updated_ms = FIRST_UPDATED_MS + i * SESSION_STEP_MS
        folder = store / session_id
        folder.mkdir(mode=PRIVATE_DIR_MODE)
        (folder / "blobs").mkdir(mode=PRIVATE_DIR_MODE)
        first = seal(f'{{"v":1,"seq":1,"ts":{FIRST_UPDATED_MS},"kind":"session_created","id":"{session_id}","workspace":{json.dumps(workspace)},"role":"root","host":"app"')
        log = folder / "log.jsonl"
        title = seal(f'{{"v":1,"seq":10,"ts":{FIRST_UPDATED_MS},"kind":"set","key":"title","value":"{TITLE_PREFIX}{i}"')
        log.write_bytes(first + middle + title + closed)
        log.chmod(PRIVATE_FILE_MODE)
        (folder / "lock").write_bytes(b"")
        # Whole seconds, so the stamp the index keeps reads back the same.
        mtime_s = updated_ms // 1000
        os.utime(log, (mtime_s, mtime_s))
        size = log.stat().st_size
        index_lines.append(seal(
            f'{{"op":"put","id":"{session_id}","role":"root","host":"app","workspace":{json.dumps(workspace)},'
            f'"origin":{json.dumps(workspace)},"title":"{TITLE_PREFIX}{i}","language":"und-Latn",'
            f'"created":{updated_ms - 1},"updated":{updated_ms},"turns":1,"opened":[{updated_ms},0,0,0,0],'
            f'"log":{size},"log_mtime":{mtime_s * 1000},"updated_key":"message","turns_key":"ended"'
        ))
    index = store / "index.jsonl"
    index.write_bytes(b"".join(index_lines))
    index.chmod(PRIVATE_FILE_MODE)
    (store / "index.lock").write_bytes(b"")
    return folders


def newest_title(sessions: int, workspaces: int) -> bytes:
    """The title of the newest session in the first workspace."""
    newest = max(i for i in range(sessions - workspaces, sessions) if i % workspaces == 0)
    return f"{TITLE_PREFIX}{newest}".encode()


def time_resume(binary: str, workspace: Path, home: Path, title: bytes, settle_ms: int, trace: Path, shown=None, linger_ms: int = 0) -> dict:
    """Times Enter on /resume to the first output after it where `shown`, or
    by default `title` on the screen, holds. The screen it returns holds what
    came until `linger_ms` passed with no output after that, so a frame that
    arrived in more than one read is whole."""
    shown = shown or (lambda screen: title in screen)
    master, slave = os.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", ROWS, COLS, 0, 0))

    def become_session_leader():
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HOME": str(home),
        "TERM": "xterm-256color",
        "FX_SOUND": "0",
        "FX_AUTO_UPGRADE": "0",
        "FX_DISABLE_KEYCHAIN": "1",
        "AI_GATEWAY_API_KEY": "fx-benchmark-no-model-calls",
        "FX_GATEWAY_BASE_URL": NO_MODEL_GATEWAY_URL,
        "FX_TRACE_LOG": str(trace),
        "FX_TRACE_SCOPES": "core,session",
    }
    proc = subprocess.Popen([binary], cwd=workspace, env=env, stdin=slave, stdout=slave, stderr=slave,
                            preexec_fn=become_session_leader, close_fds=True)
    os.close(slave)
    seen = b""
    last_output = time.perf_counter()
    ready_at = None
    phase = "start"
    enter_at = shown_at = None
    deadline = time.perf_counter() + PAGE_TIMEOUT_S
    try:
        while time.perf_counter() < deadline:
            ready, _, _ = select.select([master], [], [], 0.0005)
            now = time.perf_counter()
            if ready:
                data = os.read(master, 65536)
                if not data:
                    break
                now = time.perf_counter()
                last_output = now
                reply = first_frame.query_replies(data)
                if reply:
                    os.write(master, reply)
                seen = (seen + data)[-262144:]
                if phase == "start" and READY_MARKER in seen:
                    ready_at = now
                    phase = "settle"
                elif phase == "typed" and b"/resume" in seen:
                    phase = "echoed"
                    echoed_at = now
                elif phase == "enter" and shown(seen):
                    shown_at = now
                    phase = "linger"
            if phase == "linger" and now - last_output >= linger_ms / 1000:
                break
            if phase == "settle" and now - ready_at >= settle_ms / 1000 and now - last_output >= QUIET_MS / 1000:
                seen = b""
                os.write(master, b"/resume")
                phase = "typed"
                typed_at = now
            elif phase == "typed" and now - typed_at > TYPE_ECHO_TIMEOUT_S:
                raise BenchmarkError("fx never echoed /resume")
            elif phase == "echoed" and now - echoed_at >= QUIET_MS / 1000 and now - last_output >= QUIET_MS / 1000:
                seen = b""
                enter_at = time.perf_counter()
                os.write(master, b"\r")
                phase = "enter"
    finally:
        first_frame.kill_process_group(proc)
        proc.wait()
        os.close(master)
    if shown_at is None:
        raise BenchmarkError(f"the newest session's title never showed (phase {phase})")
    read = re.search(r"session picker first page listed sessions=\d+ elapsed_us=(\d+)", trace.read_text(errors="replace"))
    source = "recent file" if read else "whole listing"
    sample = {"ms": round((shown_at - enter_at) * 1000, 3), "source": source, "screen": seen}
    if read:
        # How long fx took to read the page, inside the time above.
        sample["read_ms"] = int(read.group(1)) / 1000
    return sample


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", required=True, help="the fx binary to time")
    parser.add_argument("--sessions", type=int, action="append", required=True, metavar="N",
                        help="saved sessions in a profile; repeat for more profiles")
    parser.add_argument("--workspaces", type=int, default=1, metavar="N", help="folders the sessions spread over (default: 1)")
    parser.add_argument("--runs", type=int, default=DEFAULT_RUNS, metavar="N", help=f"runs per profile (default: {DEFAULT_RUNS})")
    parser.add_argument("--settle-ms", type=int, default=DEFAULT_SETTLE_MS, metavar="MS",
                        help=f"wait after the first frame before typing (default: {DEFAULT_SETTLE_MS})")
    parser.add_argument("--work", metavar="DIR", help="work dir, which must be empty or missing (default: a new temporary directory)")
    parser.add_argument("--json", metavar="PATH", help="write every sample here as JSON")
    parser.add_argument("--keep", action="store_true", help="keep the work dir")
    return parser


def main() -> int:
    args = build_parser().parse_args()
    binary = os.path.abspath(args.binary)
    if not os.access(binary, os.X_OK):
        raise BenchmarkError(f"not an executable file: {binary}")
    work = Path(args.work).resolve() if args.work else Path(tempfile.mkdtemp(prefix=WORK_DIR_PREFIX))
    work.mkdir(parents=True, exist_ok=True)
    if any(work.iterdir()) and args.work:
        raise BenchmarkError(f"work dir must be empty or missing: {work}")
    results = []
    try:
        for count in args.sessions:
            root = work / f"sessions-{count}"
            made = time.perf_counter()
            folders = write_profile(root, count, args.workspaces)
            print(f"{count} sessions: profile made in {time.perf_counter() - made:.1f} s", flush=True)
            title = newest_title(count, args.workspaces)
            samples = []
            for run in range(args.runs):
                sample = time_resume(binary, folders[0], root / "home", title, args.settle_ms, root / f"trace-{run}.log")
                del sample["screen"]
                samples.append(sample)
                read = f", read {sample['read_ms']} ms" if 'read_ms' in sample else ""
                print(f"  run {run}: {sample['ms']} ms ({sample['source']}{read})", flush=True)
            later = [s["ms"] for s in samples[1:]] or [samples[0]["ms"]]
            median = statistics.median(later)
            verdict = "pass" if median <= LIMIT_MS else "fail"
            print(f"  median after the first run: {median:.2f} ms, limit {LIMIT_MS} ms: {verdict}", flush=True)
            results.append({"sessions": count, "workspaces": args.workspaces, "samples": samples, "median_ms": median, "verdict": verdict})
            if not args.keep:
                shutil.rmtree(root, ignore_errors=True)
    finally:
        if args.json:
            Path(args.json).write_text(json.dumps(results, indent=2) + "\n")
        if not args.keep:
            shutil.rmtree(work, ignore_errors=True)
    return 0 if all(r["verdict"] == "pass" for r in results) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BenchmarkError as err:
        print(f"resume_first_page: {err}", file=sys.stderr)
        sys.exit(2)
