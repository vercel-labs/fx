"""Fail CI when libfx's import closure reaches the terminal app or the CLI.

libfx builds fx-core.wasm and the Node addon from src/wasm_core_main.zig and
src/napi_core_main.zig. Neither may import src/ui/, which draws fx's terminal
screen, src/core/app/, which runs the terminal app, or src/core/cli/, which
reads fx's command line and runs its commands, even through other files:
libfx has no terminal and no command line, and a host draws its own screen.

The check follows every @import of a .zig path from those two files, the way
the source reads: an import inside a test block or a comptime branch counts
too, as does one that zig fmt splits over several lines or whose path uses
string escapes, and an import in a comment does not. It prints each import
that crosses into a banned folder, with the chain of imports that reaches it
from an entry point.

The two roots reach the engine only through src/libfx/lib.zig, the front door.
Each root may import directly only lib.zig, the files under src/acp/ (until L24
puts the ACP server behind lib.zig), the files under src/protocol/libfx/, which
turn libfx's events into protocol messages for the host and the bindings both
and reach the engine only through lib.zig, its own JavaScript host transports
(src/gateway/host_*, src/gateway/js_host_* and src/core/hosts/js_host_*) and
src/napi_fetch_state.zig. Any other path that a root imports directly fails the
check, even when the file is not in a banned folder. Imports that are not paths,
such as std or node_api, do not count.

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
BANNED = ("src/ui/", "src/core/app/", "src/core/cli/")
LIB = "src/libfx/lib.zig"
DIRECT_FILES = (LIB, "src/napi_fetch_state.zig")
DIRECT_PREFIXES = (
    "src/acp/",
    "src/protocol/libfx/",
    "src/gateway/host_",
    "src/gateway/js_host_",
    "src/core/hosts/js_host_",
)

# zig fmt may split the call over lines, with a comma after the path.
IMPORT = re.compile(r'@import\(\s*"((?:[^"\\]|\\.)*)"\s*,?\s*\)')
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
class DirectImport:
    """One import a libfx root makes of a file it may not import directly."""

    root: str
    line: int
    target: str


def code_of(line: str) -> str:
    """The part of a Zig source line that is code: no comment, no multiline string."""
    if line.lstrip().startswith("\\\\"):
        return ""
    quote = None
    index = 0
    while index < len(line):
        char = line[index]
        if quote is not None:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
        elif char in "\"'":
            quote = char
        elif line.startswith("//", index):
            return line[:index]
        index += 1
    return line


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
    code = "\n".join(code_of(line) for line in text.splitlines())
    for match in IMPORT.finditer(code):
        name = string_value(match.group(1))
        if not name.endswith(".zig"):
            continue
        target = (repo / source).parent / name
        if not target.is_file():
            continue
        line = code.count("\n", 0, match.start()) + 1
        found.append((line, target.resolve().relative_to(repo.resolve()).as_posix()))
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


def is_direct_allowed(target: str) -> bool:
    return target in DIRECT_FILES or target.startswith(DIRECT_PREFIXES)


def direct_imports(repo: Path, roots: tuple[str, ...] = ROOTS) -> list[DirectImport]:
    """Every import a root makes directly of a file it may only reach through lib.zig."""
    return [
        DirectImport(root, line, target)
        for root in roots
        for line, target in imports_of(repo, root)
        if not is_direct_allowed(target)
    ]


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
    found = crossings(args.repo)
    direct = direct_imports(args.repo)
    if not found and not direct:
        return 0
    if found:
        print(
            f"libfx ({', '.join(ROOTS)}) may not import {', '.join(BANNED)}, even through other files:",
            file=sys.stderr,
        )
        for crossing in found:
            print(f"  {crossing.source}:{crossing.line} imports {crossing.target}", file=sys.stderr)
            print(f"    reached by {' -> '.join(crossing.chain)}", file=sys.stderr)
    if direct:
        print(f"libfx's roots reach the engine only through {LIB}:", file=sys.stderr)
        for breach in direct:
            print(
                f"  {breach.root}:{breach.line} imports {breach.target} directly; reach it through {LIB}",
                file=sys.stderr,
            )
    return 1


if __name__ == "__main__":
    sys.exit(main())
