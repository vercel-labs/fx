"""Fail CI when libfx's import closure reaches the terminal app.

libfx builds fx-core.wasm and the Node addon from src/wasm_core_main.zig and
src/napi_core_main.zig. Neither may import src/ui/, which draws fx's terminal
screen, src/core/app/, which runs the terminal app, or src/core/intercom/,
which owns local-machine session discovery and spool I/O, even through other
files: libfx has no terminal or local intercom, and a host draws its own screen.

The check follows every @import of a .zig path from those two files, the way
Zig reads the source: Zig's own parser finds them (scripts/zig_facts.py), so
an @import inside a comment or a string never counts, and one in a test
block, in a comptime branch, or with string escapes in its path does. Like Zig, it follows a path from the folder of the file as it
was imported, even when that file is a link, and a file counts as banned when
that path or the file it really is lies in a banned folder.

It prints each import that crosses into a banned folder, with the chain of
imports that reaches it from an entry point. A file it cannot follow, such as
one outside the repository or one Zig cannot parse, fails the check with the
reason.

Run from the repository root: python3 -m scripts.check_libfx_boundary
"""

from __future__ import annotations

import argparse
import os
import posixpath
import stat
import sys
from dataclasses import dataclass
from pathlib import Path

from scripts import zig_facts
from scripts.zig_imports import ImportPathError, display, import_path, real_path

ROOTS = ("src/wasm_core_main.zig", "src/napi_core_main.zig")
BANNED = ("src/ui/", "src/core/app/", "src/core/intercom/")


@dataclass(frozen=True)
class Crossing:
    """One import from a file libfx reaches into a banned folder."""

    source: str
    line: int
    target: str
    chain: tuple[str, ...]
    # The file `target` really is, when it is a link to a banned file.
    links_to: str | None = None


class CheckError(Exception):
    """A file the check cannot follow, with the reason."""


def facts_of(repo: Path, sources: list[str]) -> dict[str, zig_facts.Facts]:
    """What Zig reads in each file of `sources`, all in one run of its parser."""
    try:
        found = zig_facts.read(repo, sources)
    except zig_facts.FactsError as error:
        raise CheckError(str(error)) from None
    for source in sources:
        if found[source].error is not None:
            raise CheckError(f"{source}: {found[source].error}")
    return found


def imports_of(repo: Path, source: str, facts: zig_facts.Facts) -> list[tuple[int, str]]:
    """Each (line, repository path as written) that `source` imports and that exists."""
    found = []
    for line, name in facts.imports:
        try:
            target = import_path(source, name)
        except ImportPathError as error:
            raise CheckError(f"{source}:{line}: {error}") from None
        if target is None:
            continue
        if posixpath.isabs(target) or target == ".." or target.startswith("../"):
            raise CheckError(f"{source}:{line} imports {name}, which is outside the repository")
        # A file that is not there, as Zig would report, is not followed; one
        # the check cannot follow, such as a link loop, fails it.
        try:
            info = os.stat(repo / target)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError as error:
            raise CheckError(f"{source}:{line} imports {name}, which cannot be read: {error.strerror or error}") from None
        # Zig's parser reads only a regular file, as Zig does.
        if not stat.S_ISREG(info.st_mode):
            raise CheckError(f"{source}:{line} imports {name}, which is not a regular file")
        found.append((line, target))
    return found


def crossings(repo: Path, roots: tuple[str, ...] = ROOTS, banned: tuple[str, ...] = BANNED) -> list[Crossing]:
    """Every import into a banned folder from the files the roots reach without one."""
    parent: dict[str, str | None] = {root: None for root in roots}
    level = list(roots)
    found = []
    resolved = repo.resolve()
    # Breadth first, one level of files in each run of Zig's parser.
    while level:
        facts = facts_of(repo, level)
        following = []
        for source in level:
            for line, target in imports_of(repo, source, facts[source]):
                try:
                    real = real_path(resolved, target)
                except ImportPathError as error:
                    raise CheckError(f"{source}:{line}: {error}") from None
                if target.startswith(banned) or (real is not None and real.startswith(banned)):
                    links_to = real if real != target else None
                    found.append(Crossing(source, line, target, chain_to(parent, source), links_to))
                elif target not in parent:
                    parent[target] = source
                    following.append(target)
        level = following
    return found


def missing_banned(repo: Path, banned: tuple[str, ...] = BANNED) -> list[str]:
    """Each banned folder that is not a folder in `repo`: a folder that moved
    would leave the check nothing to guard, so `main` fails on one."""
    return [folder for folder in banned if not (repo / folder).is_dir()]


def chain_to(parent: dict[str, str | None], path: str) -> tuple[str, ...]:
    """The imports from an entry point down to `path`, entry point first."""
    chain = []
    step: str | None = path
    while step is not None:
        chain.append(step)
        step = parent[step]
    return tuple(reversed(chain))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."), help="repository root (default: .)")
    args = parser.parse_args(argv)
    try:
        found = crossings(args.repo)
    except CheckError as error:
        # The reason holds paths and import paths from the repository.
        print(f"libfx boundary check: {display(str(error))}", file=sys.stderr)
        return 1
    # A banned folder that moved would leave the check nothing to guard.
    gone = missing_banned(args.repo)
    if gone:
        if len(gone) == 1:
            message = f"{gone[0]} is named in the check but is not a folder in the tree"
        else:
            message = f"{' and '.join(gone)} are named in the check but are not folders in the tree"
        print(f"libfx boundary check: {display(message)}", file=sys.stderr)
        return 1
    if not found:
        return 0
    print(
        f"libfx ({', '.join(ROOTS)}) may not import {' or '.join(BANNED)}, even through other files:",
        file=sys.stderr,
    )
    for crossing in found:
        link = f", a link to {display(crossing.links_to)}" if crossing.links_to else ""
        print(f"  {display(crossing.source)}:{crossing.line} imports {display(crossing.target)}{link}", file=sys.stderr)
        print(f"    reached by {' -> '.join(display(step) for step in crossing.chain)}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
