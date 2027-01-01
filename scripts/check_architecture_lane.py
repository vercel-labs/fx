"""Keep the moves of the fx-architect v2 work to pull requests with the
`architecture` label.

fx moves to a new layout in small pull requests. The others must not get in
its way, so this check fails a change that:

- creates one of NEW_FOLDERS, or a folder inside one, that the base commit
  does not have;
- moves a file into or out of one of NEW_FOLDERS, or a folder inside one (a
  rename that keeps its folder passes);
- moves a file on the move map, scripts/architecture_move_map.txt.

Edits, deletions, and new files in folders that exist pass. A move is a
rename that git finds, with no limit on the number of files, or a file that
leaves its place (deleted, or paired by git with another file) and an added
file with the same name, which is how git shows a move with many edits. A deleted file and an added file with another name that
git does not pair are new code, not a move. The move map is
read from the base and the head commit, so a change cannot take a path off
the map and move its file at the same time.

ci/arch-v2/run.py runs it on every pull request without the label.

Usage, from the repository root:
  scripts/check-architecture-lane.sh [--base <commit>] [--head <commit>]

The base is origin/main and the head is HEAD unless given. The change is the
diff from their merge base to the head.
"""

from __future__ import annotations

import argparse
import pathlib
import subprocess
import sys
from dataclasses import dataclass

from scripts import child_process
from scripts.clean_git import clean_git_environment, command_name, git_command
from scripts.zig_imports import display, show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
LABEL = "architecture"
NEW_FOLDERS = ("src/host/", "src/libfx/", "src/frontend/", "src/bindings/")
MOVE_MAP = "scripts/architecture_move_map.txt"
GIT_SECONDS = 120
HOW_TO_FIX = f"keep the files where they are, or do the move as fx-architect v2 work, in a pull request with the `{LABEL}` label"


class LaneError(Exception):
    """A commit or a file that the check cannot read, with the reason."""


@dataclass(frozen=True)
class Change:
    """One changed file: A (added), D (deleted), M (edited), or R (moved)."""

    status: str
    old_path: str
    new_path: str


def git(root: pathlib.Path, *args: str) -> str:
    argv = git_command(root, *args)
    try:
        done = child_process.run(argv, timeout_s=GIT_SECONDS, env=clean_git_environment())
    except subprocess.TimeoutExpired:
        raise LaneError(f"{command_name(argv)} did not finish in {GIT_SECONDS} seconds") from None
    if done.returncode != 0:
        message = done.stderr.decode("utf-8", "replace").strip()
        raise LaneError(f"{command_name(argv)} failed: {message}")
    return done.stdout.decode("utf-8", "surrogateescape")


def changes(root: pathlib.Path, base: str, head: str) -> list[Change]:
    """The change from the merge base of `base` and `head` to `head`. Paths
    come from `-z` output, which git never quotes. `-l0` lifts the limit on
    rename detection, so a large move is still a move."""
    fields = git(root, "diff", "--name-status", "-z", "--no-color", "--no-ext-diff", "-M", "-l0", "--end-of-options", f"{base}...{head}").split("\0")
    found = []
    i = 0
    while i < len(fields) and fields[i]:
        letter = fields[i][0]
        if letter == "R":
            found.append(Change("R", fields[i + 1], fields[i + 2]))
            i += 3
        elif letter == "C":
            found.append(Change("A", fields[i + 2], fields[i + 2]))
            i += 3
        else:
            path = fields[i + 1]
            found.append(Change(letter if letter in "AD" else "M", path, path))
            i += 2
    return found


def folders_at(root: pathlib.Path, commit: str) -> set[str]:
    """Every folder in `commit`, each ending with `/`."""
    listed = git(root, "ls-tree", "-r", "-d", "-z", "--name-only", "--end-of-options", commit)
    return {f"{path}/" for path in listed.split("\0") if path}


def parse_move_map(where: str, text: str) -> list[str]:
    """The paths of a move map. A line that is not a plain path from the
    repository root fails, so a typo cannot drop a path."""
    entries = []
    for number, line in enumerate(text.splitlines(), start=1):
        path = line.strip()
        if not path or path.startswith("#"):
            continue
        parts = path.rstrip("/").split("/")
        if any(char.isspace() for char in path) or path.startswith("/") or any(part in ("", ".", "..") for part in parts):
            raise LaneError(f"{where}:{number}: {path!r} is not a path from the repository root")
        entries.append(path)
    return entries


def move_map(root: pathlib.Path, base: str, head: str) -> list[str]:
    """The paths on the move map at `base` and at `head`. A map that neither
    has fails, so deleting it cannot turn the check off."""
    entries: dict[str, None] = {}
    for commit in (base, head):
        if git(root, "ls-tree", "-z", "--name-only", "--end-of-options", commit, "--", MOVE_MAP):
            entries.update(dict.fromkeys(parse_move_map(f"{commit}:{MOVE_MAP}", git(root, "show", "--end-of-options", f"{commit}:{MOVE_MAP}"))))
    if not entries:
        raise LaneError(f"{MOVE_MAP} is missing or lists no path at {base} and at {head}")
    return list(entries)


def on_move_map(path: str, entries: list[str]) -> bool:
    """Whether `path` is on the map: named by an entry, or under one. An
    entry for a folder covers it with or without its closing `/`."""
    return any(path == entry or path.startswith(f"{entry.rstrip('/')}/") for entry in entries)


def in_new_folder(path: str) -> bool:
    return path.startswith(NEW_FOLDERS)


def crosses_new_folder(old_path: str, new_path: str) -> bool:
    """Whether moving `old_path` to `new_path` takes a file into or out of a
    new folder, or a folder inside one."""
    changes_folder = old_path.rpartition("/")[0] != new_path.rpartition("/")[0]
    return changes_folder and (in_new_folder(old_path) or in_new_folder(new_path))


def created_folder(path: str, folders: set[str]) -> str | None:
    """The first of NEW_FOLDERS, or of the folders inside them, that adding
    `path` creates. A file named like one of NEW_FOLDERS takes its place, so
    it counts as creating it."""
    parts = path.split("/")
    candidates = ["/".join(parts[:end]) + "/" for end in range(1, len(parts))]
    if f"{path}/" in NEW_FOLDERS:
        candidates.append(f"{path}/")
    return next((folder for folder in candidates if in_new_folder(folder) and folder not in folders), None)


def file_name(path: str) -> str:
    return path.rpartition("/")[2]


def same_name_moves(found: list[Change], entries: list[str]) -> list[tuple[str, str]]:
    """Each file that left its place paired with each added file of the same
    name that a rule could refuse, as (old path, new path). git finds a
    rename only while most of the file stays the same, so a move with more
    edits shows as a deletion and a new file; the same name still marks it
    as a move. A file leaves its place when it is deleted, or when git pairs
    it with another file, such as a copy left behind. Every added file with
    the name counts, so a second one cannot hide the move. A file off the map
    and outside NEW_FOLDERS pairs only with added files in NEW_FOLDERS, so
    many files with one name in a normal change make no pairs."""
    added: dict[str, list[str]] = {}
    added_in_new_folder: dict[str, list[str]] = {}
    for change in found:
        if change.status == "A":
            name = file_name(change.new_path)
            added.setdefault(name, []).append(change.new_path)
            if in_new_folder(change.new_path):
                added_in_new_folder.setdefault(name, []).append(change.new_path)
    pairs = []
    for change in found:
        if change.status not in ("D", "R"):
            continue
        guarded = in_new_folder(change.old_path) or on_move_map(change.old_path, entries)
        targets = added if guarded else added_in_new_folder
        pairs += [(change.old_path, new_path) for new_path in targets.get(file_name(change.old_path), [])]
    return pairs


def move_reasons(old_path: str, new_path: str, entries: list[str]) -> list[str]:
    """Why moving `old_path` to `new_path` needs the `architecture` label."""
    reasons = []
    if crosses_new_folder(old_path, new_path):
        reasons.append(f"moves a file into or out of {', '.join(NEW_FOLDERS)}")
    if on_move_map(old_path, entries):
        reasons.append(f"moves a file on the move map, {MOVE_MAP}")
    return reasons


def problems(root: pathlib.Path, base: str, head: str) -> list[str]:
    """Every way the change from `base` to `head` does work that only a pull
    request with the `architecture` label may do, sorted."""
    found = changes(root, base, head)
    folders = folders_at(root, base)
    entries = move_map(root, base, head)
    lines = []
    created: dict[str, str] = {}
    for old_path, new_path in same_name_moves(found, entries):
        lines += [f"{old_path} -> {new_path}: {reason} (deleted, and added with the same name)" for reason in move_reasons(old_path, new_path, entries)]
    for change in found:
        if change.status == "R":
            lines += [f"{change.old_path} -> {change.new_path}: {reason}" for reason in move_reasons(change.old_path, change.new_path, entries)]
        if change.status in ("A", "R"):
            folder = created_folder(change.new_path, folders)
            if folder is not None:
                created.setdefault(folder, change.new_path)
    lines += [f"{path}: creates {folder}, a new fx-architect v2 folder" for folder, path in created.items()]
    return sorted(lines)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        prog="scripts/check-architecture-lane.sh",
        description=__doc__.split("\n\n")[0],
    )
    parser.add_argument("--base", default="origin/main", help="the commit the change starts from (default: origin/main)")
    parser.add_argument("--head", default="HEAD", help="the commit the change ends at (default: HEAD)")
    args = parser.parse_args(argv)
    try:
        found = problems(REPO_ROOT, args.base, args.head)
    except LaneError as error:
        show_error("architecture lane", error)
        return 1
    if not found:
        print("architecture lane: no move or new folder of the fx-architect v2 work")
        return 0
    print(display(f"architecture lane: {len(found)} problems; {HOW_TO_FIX}:"), file=sys.stderr)
    for line in found:
        print(f"  {display(line)}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
