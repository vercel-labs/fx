"""Fail CI when a file under src/protocol/ imports anything outside src/protocol/.

src/protocol/ holds the ACP v1 and sh.fx message types and the JSON-RPC codec.
Clients in other repositories build it as the `protocol` module of build.zig
without the rest of fx, so its files import only std, builtin, and each other.
An import of another fx file, or of a build module such as build_options or
fuzz_corpus, would break that build.

The check reads every .zig file under src/protocol/ the way
scripts/check_libfx_boundary.py reads libfx's imports: an import inside a test
block or a comptime branch counts too, as does one that zig fmt splits over
several lines or whose path uses string escapes, and an import in a comment
does not. It prints each import that reaches out of the folder, and each
import of a .zig file that does not exist: a file moved into the folder keeps
its old relative paths, which may now point inside it at nothing.

Run from the repository root: python3 -m scripts.check_protocol_boundary
"""

from __future__ import annotations

import argparse
import posixpath
import sys
from dataclasses import dataclass
from pathlib import Path

from scripts.check_libfx_boundary import IMPORT, code_of, imports_of, string_value

FOLDER = "src/protocol/"
MODULES = ("std", "builtin")


@dataclass(frozen=True)
class Reach:
    """One import from a file under src/protocol/ of something outside it."""

    source: str
    line: int
    target: str
    missing: bool = False


def named_imports_of(repo: Path, source: str) -> list[tuple[int, str]]:
    """Each (line, name) that `source` imports, as written: a module such as std, or a .zig path."""
    text = (repo / source).read_text(encoding="utf-8")
    code = "\n".join(code_of(line) for line in text.splitlines())
    return [(code.count("\n", 0, match.start()) + 1, string_value(match.group(1))) for match in IMPORT.finditer(code)]


def protocol_files(repo: Path) -> list[str]:
    return sorted(path.relative_to(repo).as_posix() for path in (repo / FOLDER).rglob("*.zig"))


def reaches(repo: Path) -> list[Reach]:
    """Every import a file under src/protocol/ makes of a file outside it or of a module other than std and builtin."""
    found = []
    for source in protocol_files(repo):
        for line, target in imports_of(repo, source):
            if not target.startswith(FOLDER):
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."), help="repository root (default: .)")
    args = parser.parse_args(argv)
    found = reaches(args.repo)
    if not found:
        return 0
    print(f"{FOLDER} builds without the rest of fx, so its files import only {' and '.join(MODULES)} and each other:", file=sys.stderr)
    for reach in found:
        missing = ", which does not exist" if reach.missing else ""
        print(f"  {reach.source}:{reach.line} imports {reach.target}{missing}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
