"""Fail CI when libfx's import closure reaches the terminal app.

libfx builds fx-core.wasm and the Node addon from src/wasm_core_main.zig and
src/napi_core_main.zig. Neither may import src/ui/, which draws fx's terminal
screen, or src/core/app/, which runs the terminal app, even through other
files: libfx has no terminal, and a host draws its own screen.

The check follows every @import of a .zig path from those two files, the way
Zig reads the source. It reads each file from start to end as Zig's tokenizer
does, so a comment, a string, a char literal, or a multiline string is read
whole wherever it starts and an @import inside one never counts, while space
or comments may sit between @import, its bracket, and its path. An import
inside a test block or a comptime branch counts too, as does one whose path
uses string escapes. Like Zig, it follows a path from the folder of the file
as it was imported, even when that file is a link, and a file counts as
banned when that path or the file it really is lies in a banned folder.

It prints each import that crosses into a banned folder, with the chain of
imports that reaches it from an entry point. A file it cannot follow, such as
one outside the repository or one that is not UTF-8, fails the check with the
reason.

Run from the repository root: python3 -m scripts.check_libfx_boundary
"""

from __future__ import annotations

import argparse
import posixpath
import re
import sys
from collections import deque
from dataclasses import dataclass
from pathlib import Path

ROOTS = ("src/wasm_core_main.zig", "src/napi_core_main.zig")
BANNED = ("src/ui/", "src/core/app/")

# What Zig allows between two tokens: space and line comments. A comment runs
# to the end of its line, so the import below can't end one early and match
# text inside it. Two gaps never sit side by side, as in `{GAP},?{GAP}`: a run
# of space could then be split between them in every way, which is quadratic.
GAP = r"(?:\s|//[^\n]*(?![^\n]))*"
STRING = r'"(?:[^"\\\n]|\\.)*"'
# A string, char literal, or quoted name that is not closed on its line runs
# to the line's end, where Zig reports it, so the next line is read as code. A
# closed-only pattern would retry from each quote inside it, which is
# quadratic on a long line.
OPEN_STRING = r'"(?:[^"\\\n]|\\.?)*(?:"|$)'
OPEN_CHAR = r"'(?:[^'\\\n]|\\.?)*(?:'|$)"
# One step of reading Zig source, tried in this order at each position: an
# import call, or one whole token that may hold the text of one (a comment, a
# multiline string line, a string, a char literal, a quoted name, any other
# builtin), or a run of text that can't start any of them. No string, char
# literal, or comment runs past its line.
SOURCE = re.compile(
    rf"""
    (?P<import>@import(?![A-Za-z0-9_]){GAP}\({GAP}(?P<path>{STRING}){GAP}(?:,{GAP})?\))
    | //[^\n]*
    | \\\\[^\n]*
    | {OPEN_STRING}
    | {OPEN_CHAR}
    | @{OPEN_STRING}
    | @[A-Za-z_][A-Za-z0-9_]*
    | [^"'/\\@]+
    | .
    """,
    re.VERBOSE | re.MULTILINE,
)
ESCAPE = re.compile(r"\\(x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)")
SIMPLE_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}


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


def string_value(literal: str) -> str:
    """The text of a Zig string literal's contents, with its escapes decoded as
    Zig reads them: `\\xNN` is one byte and `\\u{...}` is the UTF-8 of a code
    point. An escape Zig rejects, such as a code point past U+10FFFF or a
    surrogate, stays as written, so the path names no file."""

    def escape_bytes(match: re.Match[str]) -> bytes:
        escape = match.group(1)
        if escape[0] == "x" and len(escape) == 3:
            return bytes([int(escape[1:], 16)])
        if escape[0] == "u" and len(escape) > 1:
            code_point = int(escape[2:-1], 16)
            if code_point <= 0x10FFFF and not 0xD800 <= code_point <= 0xDFFF:
                return chr(code_point).encode("utf-8")
            return match.group(0).encode("utf-8")
        return SIMPLE_ESCAPES.get(escape, match.group(0)).encode("utf-8")

    out = bytearray()
    written = 0
    for match in ESCAPE.finditer(literal):
        out += literal[written : match.start()].encode("utf-8")
        out += escape_bytes(match)
        written = match.end()
    out += literal[written:].encode("utf-8")
    # Bytes that are not UTF-8 stay as the same bytes in a file name.
    return out.decode("utf-8", errors="surrogateescape")


def import_paths(text: str) -> list[tuple[int, str]]:
    """Each (line, path) of an @import("path") in Zig source `text`, path decoded."""
    found = []
    line = 1
    counted = 0
    for match in SOURCE.finditer(text):
        if match.group("import") is None:
            continue
        line += text.count("\n", counted, match.start())
        counted = match.start()
        found.append((line, string_value(match.group("path")[1:-1])))
    return found


def read_source(repo: Path, source: str) -> str:
    """The text of `source`, with its line breaks as written."""
    try:
        with open(repo / source, encoding="utf-8", newline="") as file:
            return file.read()
    except UnicodeDecodeError:
        raise CheckError(f"{source} is not UTF-8") from None
    except OSError as error:
        raise CheckError(f"{source} cannot be read: {error.strerror}") from None


def real_path(repo: Path, path: str) -> str | None:
    """The repository path of the file `path` really is, or None outside it."""
    real = (repo / path).resolve()
    root = repo.resolve()
    return real.relative_to(root).as_posix() if real.is_relative_to(root) else None


def imports_of(repo: Path, source: str) -> list[tuple[int, str]]:
    """Each (line, repository path as written) that `source` imports and that exists."""
    found = []
    for line, name in import_paths(read_source(repo, source)):
        if not name.endswith(".zig"):
            continue
        target = posixpath.normpath(posixpath.join(posixpath.dirname(source), name))
        if posixpath.isabs(target) or target == ".." or target.startswith("../"):
            raise CheckError(f"{source}:{line} imports {name}, which is outside the repository")
        if (repo / target).is_file():
            found.append((line, target))
    return found


def crossings(repo: Path, roots: tuple[str, ...] = ROOTS, banned: tuple[str, ...] = BANNED) -> list[Crossing]:
    """Every import into a banned folder from the files the roots reach without one."""
    parent: dict[str, str | None] = {root: None for root in roots}
    queue = deque(roots)
    found = []
    while queue:
        source = queue.popleft()
        for line, target in imports_of(repo, source):
            real = real_path(repo, target)
            if target.startswith(banned) or (real is not None and real.startswith(banned)):
                links_to = real if real != target else None
                found.append(Crossing(source, line, target, chain_to(parent, source), links_to))
            elif target not in parent:
                parent[target] = source
                queue.append(target)
    return found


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
        print(f"libfx boundary check: {error}", file=sys.stderr)
        return 1
    if not found:
        return 0
    print(
        f"libfx ({', '.join(ROOTS)}) may not import {' or '.join(BANNED)}, even through other files:",
        file=sys.stderr,
    )
    for crossing in found:
        link = f", a link to {crossing.links_to}" if crossing.links_to else ""
        print(f"  {crossing.source}:{crossing.line} imports {crossing.target}{link}", file=sys.stderr)
        print(f"    reached by {' -> '.join(crossing.chain)}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
