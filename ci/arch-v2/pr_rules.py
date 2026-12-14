"""Checks an `architecture` pull request: its text, its diff against its kind,
and that it leaves today's E2E tests and TLA+ models as they are."""

from __future__ import annotations

import dataclasses
import fnmatch
import re
import subprocess
import pathlib

TICKET_LINE = re.compile(r"^Ticket:[ \t]*(FXC-[0-9]+)[ \t]*$", re.MULTILINE)
KIND_LINE = re.compile(r"^Kind:[ \t]*(\S.*?)[ \t]*$", re.MULTILINE)
SIZE_LINE = re.compile(r"^Size:[ \t]*(\S.*?)[ \t]*$", re.MULTILINE)

# RULES.md section 1: one kind for each pull request. A docs ticket needs no
# check file (section 1a), so it is a kind of its own.
KINDS = ("guard", "new code", "in-place change", "flag", "move", "delete", "docs")

PRODUCT_PATHS = ("src/*", "sdk/*", "build.zig", "build.zig.zon")
FROZEN_PATHS = ("tests/e2e/*.test.ts", "tests/tla/*.tla", "tests/tla/*.cfg")

# A move may change a line only to rewrite a path in it. A path is a quoted
# string with a slash or a file extension, or a bare word with a slash.
QUOTED_PATH = re.compile(r"""(["'])[^"'\n]*(?:/|\.[A-Za-z0-9]+)[^"'\n]*\1""")
BARE_PATH = re.compile(r"[\w.*-]+(?:/[\w.*-]+)+/?")


@dataclasses.dataclass(frozen=True)
class FileChange:
    status: str  # A, D, M, or R
    old_path: str
    new_path: str
    added: tuple[str, ...]
    removed: tuple[str, ...]


def text_problems(body: str) -> tuple[str | None, list[str]]:
    """The kind the PR text names, and what is missing from it."""
    body = body.replace("\r\n", "\n").replace("\r", "\n")
    problems = []
    if TICKET_LINE.search(body) is None:
        problems.append("the PR text has no `Ticket: FXC-<n>` line")
    kind_match = KIND_LINE.search(body)
    kind = kind_match.group(1).lower() if kind_match else None
    if kind is None:
        problems.append("the PR text has no `Kind:` line")
    elif kind not in KINDS:
        problems.append(f"`Kind: {kind}` is not one of: {', '.join(KINDS)}")
        kind = None
    if SIZE_LINE.search(body) is None:
        problems.append("the PR text has no `Size:` line")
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


def without_paths(line: str) -> str:
    return BARE_PATH.sub("<path>", QUOTED_PATH.sub("<path>", line)).rstrip()


def only_paths_changed(change: FileChange) -> bool:
    return sorted(map(without_paths, change.removed)) == sorted(map(without_paths, change.added))


def kind_problems(kind: str, changes: list[FileChange]) -> list[str]:
    """Every way the diff does more than its kind allows."""
    added = [c for c in changes if c.status == "A"]
    deleted = [c for c in changes if c.status == "D"]
    renamed = [c for c in changes if c.status == "R"]
    problems = []

    def refuse(found: list[FileChange], what: str) -> None:
        problems.extend(f"{c.new_path}: a {kind} PR {what}" for c in found)

    if kind == "guard":
        refuse([c for c in changes if matches(c.old_path, PRODUCT_PATHS) or matches(c.new_path, PRODUCT_PATHS)], "changes no product code")
    elif kind == "new code":
        refuse(deleted, "deletes no file")
        refuse(renamed, "moves no file")
        refuse([c for c in changes if c.status == "M" and c.removed], "only adds lines to existing files")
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
        added_lines = sum(len(c.added) for c in changes)
        removed_lines = sum(len(c.removed) for c in changes)
        if added_lines >= removed_lines:
            problems.append(f"a delete PR removes more lines than it adds ({added_lines} added, {removed_lines} removed)")
    elif kind == "docs":
        refuse([c for c in changes if not c.new_path.endswith(".md")], "changes only Markdown files")
    return problems


def diff_changes(repo: pathlib.Path, base: str, head: str) -> list[FileChange]:
    """The pull request's own changes: from the merge base of `base` and
    `head` to `head`, with renames found."""
    patch = subprocess.run(
        [
            "git", "-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff",
            "-U0", "-M", "--src-prefix=a/", "--dst-prefix=b/", f"{base}...{head}",
        ],
        cwd=repo,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return parse_patch(patch)


def parse_patch(patch: str) -> list[FileChange]:
    changes: list[FileChange] = []
    for block in re.split(r"(?m)^(?=diff --git )", patch):
        if block.startswith("diff --git "):
            changes.append(parse_block(block))
    return changes


def parse_block(block: str) -> FileChange:
    header, *lines = block.split("\n")
    old_path = new_path = header_path(header)
    status = "M"
    added: list[str] = []
    removed: list[str] = []
    in_hunk = False
    for line in lines:
        if line.startswith("@@"):
            in_hunk = True
        elif in_hunk and line.startswith("+"):
            added.append(line[1:])
        elif in_hunk and line.startswith("-"):
            removed.append(line[1:])
        elif in_hunk:
            continue
        elif line.startswith("new file mode"):
            status = "A"
        elif line.startswith("deleted file mode"):
            status = "D"
        elif line.startswith("rename from "):
            status, old_path = "R", line.removeprefix("rename from ")
        elif line.startswith("rename to "):
            new_path = line.removeprefix("rename to ")
        elif line.startswith("--- a/"):
            old_path = line.removeprefix("--- a/")
        elif line.startswith("+++ b/"):
            new_path = line.removeprefix("+++ b/")
    if status == "A":
        old_path = new_path
    if status == "D":
        new_path = old_path
    return FileChange(status, old_path, new_path, tuple(added), tuple(removed))


def header_path(header: str) -> str:
    """The path in `diff --git a/<p> b/<p>` when both halves are the same."""
    rest = header.removeprefix("diff --git a/")
    half = (len(rest) - len(" b/")) // 2
    return rest[:half]
