"""Fail CI when libfx's import closure reaches the terminal app.

libfx builds fx-core.wasm and the Node addon from src/wasm_core_main.zig and
src/napi_core_main.zig. Neither may import src/ui/, which draws fx's terminal
screen, or src/core/app/, which runs the terminal app, even through other
files: libfx has no terminal, and a host draws its own screen.

The check follows every @import of a .zig path from those two files, the way
Zig reads the source: it splits each file into Zig's tokens, so an @import in
a comment, a string, or a multiline string never counts, and space or
comments may sit between @import, its bracket, and its path. An import inside
a test block or a comptime branch counts too, as does one whose path uses
string escapes. It prints each import that crosses into a banned folder, with
the chain of imports that reaches it from an entry point, and fails on an
import whose path leaves the repository, which it cannot follow.

Run from the repository root: python3 -m scripts.check_libfx_boundary
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import deque
from dataclasses import dataclass
from pathlib import Path

ROOTS = ("src/wasm_core_main.zig", "src/napi_core_main.zig")
BANNED = ("src/ui/", "src/core/app/")

# Zig's tokens, in the order its tokenizer tries them at one position. Only
# builtins, strings, and brackets matter here; the rest only has to be
# skipped whole, so that an @import inside it is never read.
TOKEN = re.compile(
    r"""
    (?P<space>\s+)
    | (?P<comment>//[^\n]*)
    | (?P<multiline>\\\\[^\n]*)
    | (?P<string>"(?:[^"\\\n]|\\.)*")
    | (?P<char>'(?:[^'\\\n]|\\.)*')
    | (?P<quoted>@"(?:[^"\\\n]|\\.)*")
    | (?P<builtin>@[A-Za-z_][A-Za-z0-9_]*)
    | (?P<word>[A-Za-z0-9_]+)
    | (?P<other>.)
    """,
    re.VERBOSE | re.DOTALL,
)
SKIPPED = ("space", "comment", "multiline")
ESCAPE = re.compile(r'\\(x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)')
SIMPLE_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}


@dataclass(frozen=True)
class Crossing:
    """One import from a file libfx reaches into a banned folder."""

    source: str
    line: int
    target: str
    chain: tuple[str, ...]


@dataclass(frozen=True)
class Token:
    """One Zig token, named by its TOKEN group, and the line it starts on."""

    kind: str
    text: str
    line: int


class OutsideRepository(Exception):
    """An import whose path leaves the repository."""


def tokens_of(text: str) -> list[Token]:
    """The tokens of Zig source `text`, without space, comments, and multiline strings."""
    found = []
    line = 1
    for match in TOKEN.finditer(text):
        if match.lastgroup not in SKIPPED:
            found.append(Token(match.lastgroup, match.group(), line))
        line += match.group().count("\n")
    return found


def import_paths(text: str) -> list[tuple[int, str]]:
    """Each (line, path) of an @import("path") in Zig source `text`, path decoded."""
    tokens = tokens_of(text)
    found = []
    for index, token in enumerate(tokens):
        if token.kind != "builtin" or token.text != "@import":
            continue
        call = [t.text if t.kind == "other" else t.kind for t in tokens[index + 1 : index + 5]]
        if call[:3] == ["(", "string", ")"] or call[:4] == ["(", "string", ",", ")"]:
            found.append((token.line, string_value(tokens[index + 2].text[1:-1])))
    return found


def string_value(literal: str) -> str:
    """The text of a Zig string literal's contents, with its escapes decoded."""

    def decode(match: re.Match[str]) -> str:
        escape = match.group(1)
        if escape[0] == "x":
            return chr(int(escape[1:], 16))
        if escape[0] == "u" and len(escape) > 1:
            return chr(int(escape[2:-1], 16))
        return SIMPLE_ESCAPES.get(escape, match.group(0))

    return ESCAPE.sub(decode, literal)


def imports_of(repo: Path, source: str) -> list[tuple[int, str]]:
    """Each (line, repo-relative path) that `source` imports and that exists."""
    found = []
    text = (repo / source).read_text(encoding="utf-8")
    for line, name in import_paths(text):
        if not name.endswith(".zig"):
            continue
        target = (repo / source).parent / name
        if not target.is_file():
            continue
        resolved = target.resolve()
        if not resolved.is_relative_to(repo.resolve()):
            raise OutsideRepository(f"{source}:{line} imports {name}, which is outside the repository")
        found.append((line, resolved.relative_to(repo.resolve()).as_posix()))
    return found


def crossings(repo: Path, roots: tuple[str, ...] = ROOTS, banned: tuple[str, ...] = BANNED) -> list[Crossing]:
    """Every import into a banned folder from the files the roots reach without one."""
    parent: dict[str, str | None] = {root: None for root in roots}
    queue = deque(roots)
    found = []
    while queue:
        source = queue.popleft()
        for line, target in imports_of(repo, source):
            if target.startswith(banned):
                found.append(Crossing(source, line, target, chain_to(parent, source)))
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
    except OutsideRepository as error:
        print(f"libfx boundary check: {error}", file=sys.stderr)
        return 1
    if not found:
        return 0
    print(
        f"libfx ({', '.join(ROOTS)}) may not import {' or '.join(BANNED)}, even through other files:",
        file=sys.stderr,
    )
    for crossing in found:
        print(f"  {crossing.source}:{crossing.line} imports {crossing.target}", file=sys.stderr)
        print(f"    reached by {' -> '.join(crossing.chain)}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
