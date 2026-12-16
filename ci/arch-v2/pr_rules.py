"""Checks an `architecture` pull request: its text, its diff against its kind,
and that it leaves today's E2E tests and TLA+ models as they are."""

from __future__ import annotations

import dataclasses
import fnmatch
import re
import subprocess
import pathlib

TICKET = re.compile(r"FXC-[0-9]+")

# The fx-architect v2 rules allow one kind for each pull request. A docs
# ticket needs no check file, so it is a kind of its own.
KINDS = ("guard", "new code", "in-place change", "flag", "move", "delete", "docs")

PRODUCT_PATHS = ("src/*", "sdk/*", "build.zig", "build.zig.zon")
FROZEN_PATHS = ("tests/e2e/*.test.ts", "tests/tla/*.tla", "tests/tla/*.cfg")

# A move may change a line only to rewrite a path in it. A path has no space.
# A quoted path names a file (it ends in an extension) or has a slash; a bare
# path has a slash. With a slash, it also ends in an extension, `/` or `*`, or
# starts at `./`, `../`, or a top folder of the repository.
QUOTED_WORD = re.compile(r"""(["'])([^"'\s]*)\1""")
# Whole runs only, so the scan never backtracks: each run is one word.
BARE_WORD = re.compile(r"[\w.*/-]+")
FILE_END = re.compile(r"\.[A-Za-z][A-Za-z0-9]*$")
TOP_FOLDERS = ("src", "sdk", "tests", "scripts", "ci", "docs", "benchmarks", ".github")
# One pattern of a shell case arm.
CASE_WORD = re.compile(r"[^\s|()]+")
# The files that name each unit test group by its path from src/, with no
# file extension, such as "core/app": scripts/arch-move.py renames a group
# whose tested files all move, and its seconds stay as they are.
GROUP_FILES = ("scripts/unit_test_weights.json",)
GROUP_LINE = re.compile(r'^(\s*)"\w+(?:/\w+)*"(:\s*[0-9.]+,?)$')


@dataclasses.dataclass(frozen=True)
class FileChange:
    status: str  # A, D, M, or R
    old_path: str
    new_path: str
    added: tuple[str, ...]
    removed: tuple[str, ...]
    opaque: bool = False  # a binary or file mode change: it has no lines to judge
    hunks: tuple[tuple[tuple[str, ...], tuple[str, ...]], ...] = ()  # (removed, added) for each hunk


def field_values(body: str, field: str) -> list[str]:
    """The filled values of every `<field>:` line that starts a line of the PR
    text."""
    lines = body.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    found = [line[len(field) + 1 :].strip() for line in lines if line.startswith(f"{field}:")]
    return [value for value in found if value]


def text_problems(body: str) -> tuple[str | None, list[str]]:
    """The kind the PR text names, and what is wrong with its three lines.
    Each line must appear exactly once, at the start of a line."""
    problems = []
    values = {}
    for field in ("Ticket", "Kind", "Size"):
        found = field_values(body, field)
        if len(found) != 1:
            problems.append(f"the PR text needs exactly one filled `{field}:` line, found {len(found)}")
        else:
            values[field] = found[0]
    if "Ticket" in values and TICKET.fullmatch(values["Ticket"]) is None:
        problems.append(f"`Ticket: {values['Ticket']}` is not `FXC-<n>`")
    kind = values.get("Kind", "").lower() or None
    if kind is not None and kind not in KINDS:
        problems.append(f"`Kind: {kind}` is not one of: {', '.join(KINDS)}")
        kind = None
    return kind, problems


def matches(path: str, patterns: tuple[str, ...]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def frozen_problems(changes: list[FileChange]) -> list[str]:
    """Existing E2E tests and TLA+ models must stay as they are; new ones are
    fine."""
    return [
        f"{change.old_path}: an existing E2E test or TLA+ model was changed"
        for change in changes
        if change.status != "A" and matches(change.old_path, FROZEN_PATHS)
    ]


def is_path(word: str, quoted: bool) -> bool:
    if "/" not in word:
        return quoted and FILE_END.search(word) is not None
    return (
        FILE_END.search(word) is not None
        or word.endswith(("/", "*"))
        or word.startswith(("./", "../"))
        or word.split("/", 1)[0] in TOP_FOLDERS
    )


def without_paths(line: str) -> str:
    line = QUOTED_WORD.sub(lambda m: '"<path>"' if is_path(m.group(2), True) else m.group(0), line)
    line = BARE_WORD.sub(lambda m: "<path>" if is_path(m.group(0), False) else m.group(0), line).rstrip()
    return _without_arm_paths(line)


def _without_arm_paths(line: str) -> str:
    """A line that ends a shell case arm's patterns, without the paths at its
    end: scripts/arch-move.py adds a moved file to the arm whose glob took
    it, so CI starts the same jobs for it. Only a whole line of patterns
    counts, so a pipe stage, as in `$(cat a/b.txt | scripts/f.sh)`, never
    does."""
    if not line.endswith(")"):
        return line
    words = [word.strip() for word in line[:-1].split("|")]
    if not all(CASE_WORD.fullmatch(word) for word in words):
        return line
    while len(words) > 1 and words[-1] == "<path>":
        words.pop()
    indent = line[: len(line) - len(line.lstrip())]
    return f"{indent}{' | '.join(words)})"


def only_paths_changed(change: FileChange) -> bool:
    """In each hunk, the removed lines come back as its added lines, in the
    same order, with only their paths changed. A line that moves elsewhere is
    a removal in one hunk and an addition in another, so it fails. A binary or
    mode change has no lines, so it fails too."""
    if change.opaque:
        return False
    names_groups = change.new_path in GROUP_FILES

    def plain(line: str) -> str:
        return without_paths(GROUP_LINE.sub(r'\1"<group>"\2', line) if names_groups else line)

    return all(list(map(plain, removed)) == list(map(plain, added)) for removed, added in change.hunks)


def kind_problems(kind: str, changes: list[FileChange]) -> list[str]:
    """Every way the diff does more than its kind allows."""
    added = [c for c in changes if c.status == "A"]
    deleted = [c for c in changes if c.status == "D"]
    renamed = [c for c in changes if c.status == "R"]
    if not changes:
        return ["the PR changes no files"]
    problems = []

    def refuse(found: list[FileChange], what: str) -> None:
        problems.extend(f"{c.new_path}: a {kind} PR {what}" for c in found)

    if kind == "guard":
        refuse([c for c in changes if matches(c.old_path, PRODUCT_PATHS) or matches(c.new_path, PRODUCT_PATHS)], "changes no product code")
    elif kind == "new code":
        refuse(deleted, "deletes no file")
        refuse(renamed, "moves no file")
        refuse([c for c in changes if c.status == "M" and (c.removed or c.opaque)], "only adds lines to existing files")
    elif kind in ("in-place change", "flag"):
        refuse(deleted, "deletes no file")
        refuse(renamed, "moves no file")
    elif kind == "move":
        refuse(added, "adds no file")
        refuse(deleted, "deletes no file")
        refuse([c for c in changes if c.status in ("R", "M") and not only_paths_changed(c)], "changes only path lines")
    elif kind == "delete":
        refuse(added, "adds no file")
        refuse(renamed, "moves no file")
        refuse([c for c in changes if c.status == "M" and c.opaque], "changes no binary content or file mode")
        added_lines = sum(len(c.added) for c in changes)
        removed_lines = sum(len(c.removed) for c in changes)
        # A binary or empty file has no lines, so deleting only such files
        # removes 0 lines: it passes while the PR adds none.
        if added_lines >= removed_lines and not (deleted and added_lines == 0):
            problems.append(f"a delete PR removes more lines than it adds ({added_lines} added, {removed_lines} removed)")
    elif kind == "docs":
        refuse([c for c in changes if not (c.old_path.endswith(".md") and c.new_path.endswith(".md"))], "changes only Markdown files")
    return problems


def diff_changes(repo: pathlib.Path, base: str, head: str) -> list[FileChange]:
    """The pull request's own changes: from the merge base of `base` and
    `head` to `head`, with renames found. The paths come from `--name-status
    -z`, which never quotes a name; the lines come from the patch, which lists
    the files in the same order. git lists a type change, such as a file that
    became a symlink, once by name but writes it as two patches, the old file
    deleted and the new one added, so it takes both. `-l0` lifts the limit on
    rename detection, so a large move is still a move."""
    common = ["--no-color", "--no-ext-diff", "-M", "-l0", "--end-of-options", f"{base}...{head}"]
    names = git(repo, "diff", "--name-status", "-z", *common)
    patch = git(repo, "diff", "-U0", "--src-prefix=a/", "--dst-prefix=b/", *common)
    entries = parse_name_status(names)
    blocks = [block for block in re.split(r"(?m)^(?=diff --git )", patch) if block.startswith("diff --git ")]
    wanted = sum(2 if status == "T" else 1 for status, _, _ in entries)
    if wanted != len(blocks):
        raise RuntimeError(f"git listed {len(entries)} changed files ({wanted} patches) but wrote {len(blocks)} patches")
    patches = iter(blocks)
    changes = []
    for status, old, new in entries:
        if status == "T":
            first, second = changed_lines(next(patches)), changed_lines(next(patches))
            added, removed = first[0] + second[0], first[1] + second[1]
            changes.append(FileChange("M", old, new, added, removed, True, ((removed, added),)))
        else:
            changes.append(FileChange(status, old, new, *changed_lines(next(patches))))
    return changes


def git(repo: pathlib.Path, *args: str) -> str:
    done = subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True)
    return done.stdout.decode("utf-8", "surrogateescape")


def parse_name_status(text: str) -> list[tuple[str, str, str]]:
    """(status, old path, new path) for each entry. A type change keeps its
    `T`, since it has two patches, and other edits are `M`; a copy counts as a
    new file."""
    fields = text.split("\0")
    entries = []
    i = 0
    while i < len(fields) and fields[i]:
        letter = fields[i][0]
        if letter in "RC":
            old, new = fields[i + 1], fields[i + 2]
            entries.append(("R", old, new) if letter == "R" else ("A", new, new))
            i += 3
        else:
            path = fields[i + 1]
            entries.append((letter if letter in "ADT" else "M", path, path))
            i += 2
    return entries


def changed_lines(
    block: str,
) -> tuple[tuple[str, ...], tuple[str, ...], bool, tuple[tuple[tuple[str, ...], tuple[str, ...]], ...]]:
    """The added and removed lines of one file's -U0 patch, whether it changes
    binary content or the file mode, which have no lines, and the removed and
    added lines of each hunk."""
    hunks: list[tuple[list[str], list[str]]] = []
    opaque = False
    for line in block.split("\n"):
        if not hunks and line.startswith(("Binary files ", "old mode ", "new mode ")):
            opaque = True
        elif line.startswith("@@"):
            hunks.append(([], []))
        elif hunks and line.startswith("-"):
            hunks[-1][0].append(line[1:])
        elif hunks and line.startswith("+"):
            hunks[-1][1].append(line[1:])
    added = tuple(line for _, hunk_added in hunks for line in hunk_added)
    removed = tuple(line for hunk_removed, _ in hunks for line in hunk_removed)
    return added, removed, opaque, tuple((tuple(r), tuple(a)) for r, a in hunks)
