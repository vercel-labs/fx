"""Deletes main's Actions cache entries under one key prefix that no job has
read for more than a limit, MAX_AGE unless --max-age-hours says otherwise.

pr.yml (`binary-size`) and nightly.yml (`binary-size-macos-build`) save each
main commit's binaries under a key that ends in the commit, and a pull request
restores only its base commit's entry, almost always within an hour.
maintenance.yml (`prune`) deletes the Zig cache entries of build files that main no longer has, which only pull requests on an older base
read. Old entries are seldom read again but fill the repository's cache quota,
and eviction then removes the entries read longest ago, which can be main's
current Zig caches.

Usage: python3 -m scripts.delete_stale_caches --prefix <prefix> --keep-suffix=<suffix>
           [--max-age-hours <hours>] [--hash-keys]

<suffix> starts with "-", so it is given after "=".

Every entry on refs/heads/main whose key starts with <prefix> and was last read
more than the limit ago is deleted, except one whose key ends with <suffix>,
such as the commit that was just saved or main's build-file hash. With
--hash-keys, <suffix> must be "-" and a 64-digit hash, and only a key that also
ends in "-" and such a hash is deleted, as setup-zig's keys do. A failed list or delete call deletes nothing
more and prints a warning that names what stays, as does a listed item that is
not a cache entry, and the script still exits 0 for any error but a bad argument:
the cache only makes later runs faster, so pruning it never fails a check.
Needs gh with GH_TOKEN, which needs the actions: write permission, and
GITHUB_REPOSITORY.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass

from scripts import child_process
from scripts.zig_imports import display

# An entry no job has read for this long is deleted. Over one day of main
# commits, 410 of the 412 binary-size entries that a job read again were read
# within 12 hours of the save.
MAX_AGE = datetime.timedelta(hours=12)
# The longest limit --max-age-hours takes, so a typo cannot keep every entry.
MAX_AGE_HOURS_LIMIT = 168
MAIN = "refs/heads/main"
HASH_SUFFIX = re.compile(r"-[0-9a-f]{64}")
GH_TIMEOUT_SECONDS = 120


@dataclass(frozen=True)
class Entry:
    id: int
    key: str
    ref: str
    last_accessed: datetime.datetime


# An API time: a date and time, a fraction of any length, and a zone of "Z", a
# "+HH:MM" or "-HH:MM" offset, or none, which reads as UTC.
API_TIME = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})?")


def parse_time(text: str) -> datetime.datetime:
    """An API time such as 2026-12-12T08:08:21.936795Z, converted to UTC. Its
    fraction can have more than the six digits that fromisoformat reads, so it
    is cut to six. Raises ValueError for any other text."""
    match = API_TIME.fullmatch(text)
    if match is None:
        raise ValueError(f"not a time: {text!r}")
    whole, fraction, zone = match.groups()
    stamp = whole + (f".{fraction[:6]}" if fraction else "") + ("+00:00" if zone in (None, "Z") else zone)
    return datetime.datetime.fromisoformat(stamp).astimezone(datetime.timezone.utc)


def show(text: str) -> str:
    """`text` made safe to print in a workflow log: display() escapes control
    characters, such as a newline that would start a line read as a workflow
    command, and each lone surrogate that display() keeps is written as
    \\uNNNN, so print never fails on it."""
    return "".join(f"\\u{ord(ch):04x}" if 0xD800 <= ord(ch) <= 0xDFFF else ch for ch in display(text))


def describe(error: BaseException) -> str:
    """An exception's type and message, cut to 200 characters."""
    return f"{type(error).__name__}: {error}"[:200]


def parse_entry(line: str) -> Entry | str:
    """The cache entry in `line`, one API cache object as JSON, or why the
    line is not one: an object with an integer id and a string key, ref, and
    last_accessed_at that is a time. Any exception while reading the line
    only makes it a line to skip, with the exception named in the reason, so
    one odd line never stops the prune of the others."""
    try:
        return read_entry(line)
    except Exception as error:  # noqa: BLE001 - one line must never stop the others
        return f"reading it raised {describe(error)}"


def read_entry(line: str) -> Entry | str:
    """parse_entry's work, which may raise."""
    try:
        item = json.loads(line)
    except RecursionError as error:
        return f"it is nested too deeply to read ({describe(error)})"
    except ValueError as error:
        return f"it is not JSON ({describe(error)})"
    if not isinstance(item, dict):
        return "it is not an object"
    id = item.get("id")
    if not isinstance(id, int) or isinstance(id, bool):
        return "its id is not an integer"
    for field in ("key", "ref", "last_accessed_at"):
        if not isinstance(item.get(field), str):
            return f"its {field} is not a string"
    try:
        accessed = parse_time(item["last_accessed_at"])
    except Exception as error:  # noqa: BLE001 - such as OverflowError outside years 1 to 9999
        return f"its last_accessed_at is not a time ({describe(error)})"
    return Entry(id, item["key"], item["ref"], accessed)


def parse_entries(lines: str) -> tuple[list[Entry], list[tuple[str, str]]]:
    """The entries in `lines`, one per line, and each other line with why it
    is not an entry."""
    entries: list[Entry] = []
    skipped: list[tuple[str, str]] = []
    for line in lines.splitlines():
        if not line.strip():
            continue
        parsed = parse_entry(line)
        if isinstance(parsed, Entry):
            entries.append(parsed)
        else:
            skipped.append((line, parsed))
    return entries, skipped


def stale_entries(
    entries: list[Entry],
    prefix: str,
    keep_suffix: str,
    now: datetime.datetime,
    max_age: datetime.timedelta = MAX_AGE,
    hash_keys: bool = False,
) -> list[Entry]:
    """The entries to delete: on main, under `prefix`, not ending with
    `keep_suffix`, and last read more than `max_age` before `now`. With
    `hash_keys`, only keys that end in "-" and a 64-digit hash."""
    return [
        entry
        for entry in entries
        if entry.ref == MAIN
        and entry.key.startswith(prefix)
        and not entry.key.endswith(keep_suffix)
        and (not hash_keys or (len(entry.key) >= len(prefix) + 65 and HASH_SUFFIX.fullmatch(entry.key[-65:]) is not None))
        and now - entry.last_accessed > max_age
    ]


def argument_problem(prefix: str, keep_suffix: str, max_age_hours: int = 12, hash_keys: bool = False) -> str | None:
    """Why the arguments cannot be used, or None. A prefix must name one
    family of keys up to a "-", so it never matches another target whose name
    starts the same way."""
    if len(prefix) < 7 or not prefix.endswith("-"):
        return f"the prefix {prefix!r} must be at least 7 characters and end with '-'"
    if len(keep_suffix) < 8:
        return f"the keep suffix {keep_suffix!r} must be at least 8 characters"
    if hash_keys and HASH_SUFFIX.fullmatch(keep_suffix) is None:
        return f"with --hash-keys, the keep suffix {keep_suffix!r} must be '-' and a 64-digit hash"
    if not 1 <= max_age_hours <= MAX_AGE_HOURS_LIMIT:
        return f"--max-age-hours {max_age_hours} must be 1 to {MAX_AGE_HOURS_LIMIT}"
    return None


def gh(*args: str) -> subprocess.CompletedProcess[str]:
    """Runs gh. A gh that cannot start or times out counts as a failed call."""
    try:
        return child_process.run(["gh", *args], timeout_s=GH_TIMEOUT_SECONDS, text=True)
    except (OSError, subprocess.TimeoutExpired) as error:
        return subprocess.CompletedProcess(["gh", *args], 1, "", str(error))


def main(argv: list[str]) -> int:
    """Parses `argv` and prunes. A bad argument returns 2; every other error
    only warns and returns 0, so pruning never fails the run."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--keep-suffix", required=True)
    parser.add_argument("--max-age-hours", type=int, default=int(MAX_AGE.total_seconds() // 3600))
    parser.add_argument("--hash-keys", action="store_true")
    options = parser.parse_args(argv)
    problem = argument_problem(options.prefix, options.keep_suffix, options.max_age_hours, options.hash_keys)
    if problem:
        print(f"::error::{display(problem)}", file=sys.stderr)
        return 2
    try:
        prune(options.prefix, options.keep_suffix, datetime.timedelta(hours=options.max_age_hours), options.hash_keys)
    except Exception as error:  # noqa: BLE001 - pruning must never fail the run
        print(f"::warning::pruning {show(options.prefix)} stopped, so the entries not yet deleted stay: {show(repr(error))}")
    return 0


def prune(prefix: str, keep_suffix: str, max_age: datetime.timedelta = MAX_AGE, hash_keys: bool = False) -> None:
    """Deletes main's entries under `prefix` that no job read for `max_age`,
    but one whose key ends with `keep_suffix`, and logs each one."""
    repo = os.environ["GITHUB_REPOSITORY"]

    listed = gh(
        "api",
        "--paginate",
        f"repos/{repo}/actions/caches?key={prefix}&ref={MAIN}&per_page=100",
        "--jq",
        ".actions_caches[]",
    )
    if listed.returncode != 0:
        print(f"::warning::could not list the cache entries under {show(prefix)}, so every one stays: {show(listed.stderr.strip())}")
        return
    entries, skipped = parse_entries(listed.stdout)
    for line, why in skipped:
        print(f"::warning::skipped a listed item under {show(prefix)}, because {show(why)}, so it stays: {show(line[:200])}")

    now = datetime.datetime.now(datetime.timezone.utc)
    stale = stale_entries(entries, prefix, keep_suffix, now, max_age, hash_keys)
    deleted = failed = 0
    for entry in stale:
        hours = (now - entry.last_accessed).total_seconds() / 3600
        result = gh("api", "-X", "DELETE", f"repos/{repo}/actions/caches/{entry.id}")
        if result.returncode != 0:
            print(f"::warning::could not delete {show(entry.key)}, last read {hours:.1f} h ago, so it stays: {show(result.stderr.strip())}")
            failed += 1
            continue
        print(f"deleted {show(entry.key)}, last read {hours:.1f} h ago")
        deleted += 1
    print(f"{show(prefix)}: {len(entries)} entries, {deleted} deleted, {failed} not deleted, {len(entries) - deleted} kept, {len(skipped)} items skipped")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
