#!/usr/bin/env python3
"""Stress /resume's first page (S4.10, D124) while the store changes under it.

It makes a profile of --sessions saved sessions in two folders, lists it once
so the recent file exists, and then for --seconds opens /resume again and
again in the first folder while chaos runs beside it:

- writers: --writers fx processes forking sessions in both folders, so the
  index grows and its appends refresh the recent file; some are killed with
  SIGKILL mid-write;
- killer: `fx sessions` runs killed with SIGKILL at a random moment, often
  while they write the recent file;
- deleter: session folders removed or renamed behind fx's back;
- damage: the recent file flipped, cut, emptied, or given an older header;
- older fx: index.jsonl replaced by a copy under a new file, as an older fx's
  rewrite leaves it.

Every open is timed from Enter to the first row on the terminal. Every
--check-every opens the chaos pauses, the open's rows are compared with the
rows a full listing gives at that moment, and the chaos goes on. A fork killed
before its index line leaves a session folder that only a full listing finds.
The recent file holds the orphans the last full listing saw, so the check
reads the index before fx starts: every listed session it names must show, in
order, and an orphan may show or not; each one left out is counted. The run
fails when a first page read from the recent file takes more than the limit,
or when any checked first page differs from the full listing in any other way.

Usage:
  python3 benchmarks/resume_first_page_stress.py --binary ./zig-out/bin/fx --sessions 200000 --seconds 120
"""

from __future__ import annotations

import argparse
import functools
import gc
import importlib.util
import json
import os
import random
import re
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("resume_first_page", HERE / "resume_first_page.py")
bench = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bench)

# A row's title: a profile session, a fork of one, or a fork a kill left
# before it was titled.
ROW_RE = re.compile(rb"resume bench \d+(?: \(fork\))?|Untitled session")
CHAOS_PAUSE_S = 0.05
WRITER_KILL_CHANCE = 0.1
KILLED_LIST_MAX_S = 0.4
DELETE_EVERY_S = 0.5
CHECK_SETTLE_MS = 500
LIST_LIMIT = 100
# Long enough for one frame's reads, far shorter than the whole listing.
LINGER_MS = 30


class Chaos:
    """Background changes to the store, which pause on request."""

    def __init__(self, binary: str, root: Path, folders: list[Path], sessions: int, writers: int, seed: int, damage_every_s: float, rewrite_every_s: float):
        self.binary = binary
        self.home = root / "home"
        self.store = self.home / ".fx" / "sessions" / "v2"
        self.folders = folders
        self.sessions = sessions
        self.writers = writers
        self.damage_every_s = damage_every_s
        self.rewrite_every_s = rewrite_every_s
        self.random = random.Random(seed)
        self.stop = threading.Event()
        self.running = threading.Event()
        self.running.set()
        self.busy = 0
        self.busy_lock = threading.Condition()
        self.counts = {"forks": 0, "writer_kills": 0, "list_kills": 0, "deletes": 0, "renames": 0, "damages": 0, "rewrites": 0}
        self.threads = []

    def env(self) -> dict:
        return {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(self.home), "FX_SOUND": "0", "FX_AUTO_UPGRADE": "0", "FX_DISABLE_KEYCHAIN": "1"}

    def step(self, action):
        """Runs `action` unless paused; a pause waits for every step in flight."""
        self.running.wait()
        if self.stop.is_set():
            return
        with self.busy_lock:
            self.busy += 1
        try:
            action()
        finally:
            with self.busy_lock:
                self.busy -= 1
                self.busy_lock.notify_all()

    def pause(self):
        self.running.clear()
        with self.busy_lock:
            while self.busy:
                self.busy_lock.wait()

    def resume(self):
        self.running.set()

    def loop(self, action, every_s: float):
        while not self.stop.is_set():
            self.step(action)
            self.stop.wait(every_s * (0.5 + self.random.random()))

    def fork(self):
        index = self.random.randrange(self.sessions)
        folder = self.folders[index % len(self.folders)]
        proc = subprocess.Popen([self.binary, "session", "fork", bench.session_id_for(index), "--json"], cwd=folder, env=self.env(),
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        if self.random.random() < WRITER_KILL_CHANCE:
            time.sleep(self.random.random() * 0.05)
            proc.send_signal(signal.SIGKILL)
            self.counts["writer_kills"] += 1
        proc.wait()
        self.counts["forks"] += 1

    def killed_list(self):
        proc = subprocess.Popen([self.binary, "sessions", "--json"], cwd=self.folders[0], env=self.env(),
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        time.sleep(self.random.random() * KILLED_LIST_MAX_S)
        proc.send_signal(signal.SIGKILL)
        proc.wait()
        self.counts["list_kills"] += 1

    def delete(self):
        index = self.random.randrange(self.sessions)
        folder = self.store / bench.session_id_for(index)
        if not folder.exists():
            return
        if self.random.random() < 0.5:
            shutil.rmtree(folder, ignore_errors=True)
            self.counts["deletes"] += 1
        else:
            folder.rename(self.store / f"renamed{index:011d}")
            self.counts["renames"] += 1

    def damage(self):
        path = self.store / ".index-recent"
        try:
            data = bytearray(path.read_bytes())
        except FileNotFoundError:
            return
        kind = self.random.randrange(4)
        if kind == 0 and data:
            data[self.random.randrange(len(data))] ^= 0x20
        elif kind == 1:
            data = data[: self.random.randrange(len(data) + 1)]
        elif kind == 2:
            data = bytearray()
        else:
            data[: len(b"fx-index-recent-v0")] = b"fx-index-recent-v0"
        path.write_bytes(bytes(data))
        self.counts["damages"] += 1

    def rewrite(self):
        index = self.store / "index.jsonl"
        copy = self.store / "index.older-fx"
        shutil.copyfile(index, copy)
        os.replace(copy, index)
        self.counts["rewrites"] += 1

    def start(self):
        plans = [(self.fork, 0.0)] * self.writers + [
            (self.killed_list, 1.0),
            (self.delete, DELETE_EVERY_S),
            (self.damage, self.damage_every_s),
            (self.rewrite, self.rewrite_every_s),
        ]
        for action, every in plans:
            thread = threading.Thread(target=self.loop, args=(action, every), daemon=True)
            thread.start()
            self.threads.append(thread)

    def finish(self):
        self.stop.set()
        self.running.set()
        for thread in self.threads:
            thread.join()


def page_rows(screen: bytes) -> list[str]:
    """The titles of the rows on the first page, top to bottom."""
    return [match.group(0).decode() for match in ROW_RE.finditer(screen)]


def indexed_ids(store: Path) -> set[str]:
    """The sessions index.jsonl names now: each put, less each tombstone."""
    ids: set[str] = set()
    gone: set[str] = set()
    for line in (store / "index.jsonl").read_bytes().split(b"\n"):
        try:
            record = json.loads(line)
        except ValueError:
            continue
        if record.get("op") == "put" and record.get("id") not in gone:
            ids.add(record["id"])
        elif record.get("op") == "del":
            ids.discard(record.get("id"))
            gone.add(record.get("id"))
    return ids


def expected_rows(page: list[str], listed: list[tuple[str, str]], before: set[str]) -> tuple[list[str], int]:
    """The rows the page must show, given the full listing and the sessions
    the index named before the open, and how many listed orphans it left out.

    A listed session the index did not name may show or not: the recent file
    holds the orphans the last full listing saw, and the open's own fx may add
    one to the index before its page. Every other listed session must show,
    in order. Titles repeat ("Untitled session"), so the match tries every
    way to leave orphans out."""
    @functools.cache
    def fits(i: int, j: int) -> int | None:
        # The orphans left out to make page[j:] from listed[i:], or None.
        if j == len(page):
            return 0
        if i == len(listed):
            return None
        title, sid = listed[i]
        taken = fits(i + 1, j + 1) if title == page[j] else None
        if sid in before:
            return taken
        skipped = fits(i + 1, j)
        options = [n for n in (taken, None if skipped is None else skipped + 1) if n is not None]
        return min(options) if options else None

    left_out = fits(0, 0)
    if left_out is not None:
        return page, left_out
    # No way fits: show what a page of only the named sessions would be.
    return [title for title, sid in listed if sid in before][: len(page)], 0


def listed_rows(binary: str, chaos: Chaos, folder: Path) -> list[tuple[str, str]]:
    """The titles and ids a full listing shows first, in the picker's order."""
    out = subprocess.run([binary, "sessions", "--json", "--limit", str(LIST_LIMIT)], cwd=folder, env=chaos.env(),
                         capture_output=True, check=True).stdout
    sessions = json.loads(out)["sessions"]
    # The picker breaks equal times by the larger id.
    sessions.sort(key=lambda s: (-s["updated_at_ms"], [-ord(c) for c in s["id"]]))
    return [(s["title"], s["id"]) for s in sessions]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--sessions", type=int, default=200_000)
    parser.add_argument("--seconds", type=float, default=120.0)
    parser.add_argument("--writers", type=int, default=4)
    parser.add_argument("--check-every", type=int, default=5, metavar="N", help="compare rows with a full listing every N opens")
    parser.add_argument("--settle-ms", type=int, default=300)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--damage-every", type=float, default=7.0, metavar="S", help="seconds between damages to the recent file")
    parser.add_argument("--rewrite-every", type=float, default=11.0, metavar="S", help="seconds between index rewrites by an older fx")
    parser.add_argument("--work", metavar="DIR")
    parser.add_argument("--json", metavar="PATH")
    args = parser.parse_args()
    binary = os.path.abspath(args.binary)
    work = Path(args.work).resolve() if args.work else Path(tempfile.mkdtemp(prefix="fx-resume-stress-"))
    root = work / "profile"
    folders = bench.write_profile(root, args.sessions, 2)
    chaos = Chaos(binary, root, folders, args.sessions, args.writers, args.seed, args.damage_every, args.rewrite_every)
    subprocess.run([binary, "sessions", "--json"], cwd=folders[0], env=chaos.env(), stdout=subprocess.DEVNULL, check=True)
    shows_rows = lambda screen: ROW_RE.search(screen) is not None
    opens = []
    mismatches = []
    orphans = 0
    chaos.start()
    deadline = time.time() + args.seconds
    run = 0
    try:
        while time.time() < deadline:
            checking = run % args.check_every == args.check_every - 1
            if checking:
                chaos.pause()
                indexed = indexed_ids(chaos.store)
                # Free the parse before the timed open, so the harness's own
                # collection does not land inside it.
                gc.collect()
            trace = work / "trace.log"
            trace.unlink(missing_ok=True)
            sample = bench.time_resume(binary, folders[0], root / "home", b"", args.settle_ms, trace, shown=shows_rows, linger_ms=LINGER_MS)
            if checking:
                # The first page's own frame, before the whole listing redraws it.
                rows = page_rows(sample["screen"])
                listed = listed_rows(binary, chaos, folders[0])
                truth, left_out = expected_rows(rows, listed, indexed)
                orphans += left_out
                if rows != truth:
                    mismatches.append({"run": run, "page": rows, "listing": truth,
                                       "listed": [[title, sid, sid in indexed] for title, sid in listed[: len(rows) + 5]]})
                chaos.resume()
            opens.append({"ms": sample["ms"], "read_ms": sample.get("read_ms"), "source": sample["source"], "checked": checking})
            run += 1
    finally:
        chaos.finish()
    from_file = [o["ms"] for o in opens if o["source"] == "recent file"]
    over = [ms for ms in from_file if ms > bench.LIMIT_MS]
    summary = {
        "sessions": args.sessions,
        "opens": len(opens),
        "from_recent_file": len(from_file),
        "from_whole_listing": len(opens) - len(from_file),
        "recent_file_ms": {
            "median": statistics.median(from_file) if from_file else None,
            "p95": sorted(from_file)[int(0.95 * (len(from_file) - 1))] if from_file else None,
            "max": max(from_file) if from_file else None,
            "over_limit": len(over),
        },
        "checked": sum(o["checked"] for o in opens),
        "mismatches": mismatches,
        "orphans_left_out": orphans,
        "chaos": chaos.counts,
    }
    print(json.dumps(summary, indent=2))
    if args.json:
        Path(args.json).write_text(json.dumps({"summary": summary, "opens": opens}, indent=2) + "\n")
    if not args.work:
        shutil.rmtree(work, ignore_errors=True)
    return 0 if not over and not mismatches else 1


if __name__ == "__main__":
    sys.exit(main())
