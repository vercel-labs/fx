"""Fail CI when src/protocol/ imports what its rules do not allow.

src/protocol/ holds the ACP v1 and sh.fx message types and the JSON-RPC codec.
Clients in other repositories build it as the `protocol` module of build.zig
without the rest of fx, so its files import only std, builtin, and each other.
An import of another fx file, or of a build module such as build_options or
fuzz_corpus, would break that build.

src/protocol/libfx/ turns libfx's events into protocol messages and handles
the requests of libfx sessions, for the fx host and the bindings both. Its
files import only src/libfx/lib.zig, the rest of src/protocol/, std and
builtin: every engine file they reach has a name in lib.zig. The rest of
src/protocol/ never imports src/protocol/libfx/, so the protocol module stays
without fx, and lib.zig never reaches src/protocol/libfx/, even through other
files, because the protocol's libfx code is the front door's client.

The check reads every import the way scripts/check_libfx_boundary.py reads
libfx's imports: an import inside a test block or a comptime branch counts
too, as does one that zig fmt splits over several lines or whose path uses
string escapes, and an import in a comment does not. It prints each import
that breaks a rule, and each import of a .zig file that does not exist: a file
moved into the folder keeps its old relative paths, which may now point inside
it at nothing.

Run from the repository root: python3 -m scripts.check_protocol_boundary
"""

from __future__ import annotations

import argparse
import posixpath
import sys
from collections import deque
from dataclasses import dataclass
from pathlib import Path

from scripts.check_libfx_boundary import IMPORT, chain_to, code_of, imports_of, string_value

FOLDER = "src/protocol/"
LIBFX_FOLDER = "src/protocol/libfx/"
FRONT_DOOR = "src/libfx/lib.zig"
MODULES = ("std", "builtin")


@dataclass(frozen=True)
class Reach:
    """One import from a file under src/protocol/ that its folder's rule does not allow."""

    source: str
    line: int
    target: str
    missing: bool = False


@dataclass(frozen=True)
class FrontDoorReach:
    """One import, in the front door's closure, of a file under src/protocol/libfx/."""

    source: str
    line: int
    target: str
    chain: tuple[str, ...]


def named_imports_of(repo: Path, source: str) -> list[tuple[int, str]]:
    """Each (line, name) that `source` imports, as written: a module such as std, or a .zig path."""
    text = (repo / source).read_text(encoding="utf-8")
    code = "\n".join(code_of(line) for line in text.splitlines())
    return [(code.count("\n", 0, match.start()) + 1, string_value(match.group(1))) for match in IMPORT.finditer(code)]


def protocol_files(repo: Path) -> list[str]:
    return sorted(path.relative_to(repo).as_posix() for path in (repo / FOLDER).rglob("*.zig"))


def allowed(source: str, target: str) -> bool:
    """Whether a file under src/protocol/ may import the existing file `target`."""
    if source.startswith(LIBFX_FOLDER):
        return target == FRONT_DOOR or target.startswith(FOLDER)
    return target.startswith(FOLDER) and not target.startswith(LIBFX_FOLDER)


def reaches(repo: Path) -> list[Reach]:
    """Every import a file under src/protocol/ makes that its folder's rule does not allow."""
    found = []
    for source in protocol_files(repo):
        for line, target in imports_of(repo, source):
            if not allowed(source, target):
                found.append(Reach(source, line, target))
        for line, name in named_imports_of(repo, source):
            if not name.endswith(".zig"):
                if name not in MODULES:
                    found.append(Reach(source, line, name))
                continue
            target = posixpath.normpath(posixpath.join(posixpath.dirname(source), name))
            if not (repo / target).is_file():
                found.append(Reach(source, line, target, missing=True))
    return sorted(found, key=lambda reach: (reach.source, reach.line))


def front_door_reaches(repo: Path) -> list[FrontDoorReach]:
    """Every import of a file under src/protocol/libfx/ that lib.zig reaches, even through other files."""
    if not (repo / FRONT_DOOR).is_file():
        return []
    parent: dict[str, str | None] = {FRONT_DOOR: None}
    queue = deque([FRONT_DOOR])
    found = []
    while queue:
        source = queue.popleft()
        for line, target in imports_of(repo, source):
            if target.startswith(LIBFX_FOLDER):
                found.append(FrontDoorReach(source, line, target, chain_to(parent, source)))
            elif target not in parent:
                parent[target] = source
                queue.append(target)
    return found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."), help="repository root (default: .)")
    args = parser.parse_args(argv)
    found = reaches(args.repo)
    from_front_door = front_door_reaches(args.repo)
    libfx = [reach for reach in found if reach.source.startswith(LIBFX_FOLDER)]
    rest = [reach for reach in found if not reach.source.startswith(LIBFX_FOLDER)]
    for header, group in (
        (f"{FOLDER} builds without the rest of fx, so its files outside {LIBFX_FOLDER} import only {' and '.join(MODULES)} and each other:", rest),
        (f"{LIBFX_FOLDER} imports only {FRONT_DOOR}, {FOLDER}, {' and '.join(MODULES)}:", libfx),
    ):
        if not group:
            continue
        print(header, file=sys.stderr)
        for reach in group:
            missing = ", which does not exist" if reach.missing else ""
            print(f"  {reach.source}:{reach.line} imports {reach.target}{missing}", file=sys.stderr)
    if from_front_door:
        print(f"{FRONT_DOOR} never reaches {LIBFX_FOLDER}, even through other files:", file=sys.stderr)
        for reach in from_front_door:
            print(f"  {reach.source}:{reach.line} imports {reach.target}", file=sys.stderr)
            print(f"    reached by {' -> '.join(reach.chain)}", file=sys.stderr)
    return 1 if found or from_front_door else 0


if __name__ == "__main__":
    sys.exit(main())
