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
(src/gateway/host_*, src/gateway/js_host_* and src/core/hosts/js_host_*),
fx's pack in src/builtins/, which is host content, and
src/napi_fetch_state.zig. Any other path that a root imports directly fails the
check, even when the file is not in a banned folder. Imports that are not paths,
such as std or node_api, do not count.

The host, src/main.zig and the files under src/core/app/ and src/core/cli/,
also reaches libfx's engine only through lib.zig (plan row L16). The engine is
the files the plan sends to libfx/: src/libfx/agent/, session/, compactor/,
subagent/, skills/, mcp/, tooling/ and permissions/, less the screen code
that goes to the TUI. Each
direct import the host still makes is a line of scripts/libfx-host-baseline.txt,
so the check fails on a new one and on a line that no longer matches an import,
and the baseline only shrinks. An area whose imports all go through lib.zig is
closed: a direct import into it fails even with a baseline line. Regenerate the
baseline after a change that removes imports with --write-host-baseline.

The roots also never reach the host-only files in HOST_ONLY, even through
other files: fx's own binary hands them to the engine, as it hands the auto
reviewer its review recorder, and the SDK builds do not.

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
# Host files that only fx's own binary uses, which the libfx roots never reach,
# even through other files: each reads an FX_DEBUG_* switch or does other work
# that only fx's own hosts hand the engine (plan row L18g-1).
HOST_ONLY = ("src/host/permissions/review_record.zig",)
LIB = "src/libfx/lib.zig"
# The WebAssembly roots install the host's panic handler themselves; it
# moves to src/bindings/wasm/ with them in L23.
DIRECT_FILES = (LIB, "src/napi_fetch_state.zig", "src/core/hosts/wasm_panic.zig")
DIRECT_PREFIXES = (
    "src/acp/",
    "src/protocol/libfx/",
    "src/gateway/host_",
    "src/gateway/js_host_",
    "src/core/hosts/js_host_",
    "src/builtins/",
)

HOST_FILES = ("src/main.zig",)
HOST_FOLDERS = ("src/core/app/", "src/core/cli/")
ENGINE_AREAS = (
    ("agent and worker", ("src/libfx/agent/",)),
    ("session", ("src/libfx/session/",)),
    ("compactor", ("src/libfx/compactor/",)),
    ("subagent", ("src/libfx/subagent/",)),
    ("skills", ("src/libfx/skills/",)),
    ("MCP core", ("src/libfx/mcp/",)),
    ("tool runner", ("src/libfx/tools/",)),
    ("permissions", ("src/libfx/permissions/",)),
)
# Areas whose host imports all go through lib.zig.
CLOSED_AREAS: tuple[str, ...] = (
    "compactor",
    "skills",
    "MCP core",
    "subagent",
    "tool runner",
    "permissions",
    "agent and worker",
    "session",
)
HOST_BASELINE = "scripts/libfx-host-baseline.txt"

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


@dataclass(frozen=True)
class HostEdge:
    """One import the host makes directly of a libfx engine file."""

    source: str
    line: int
    target: str
    area: str


@dataclass(frozen=True)
class HostReport:
    """What the host rule finds: new direct imports, stale baseline lines, imports into closed areas."""

    new: list[HostEdge]
    stale: list[tuple[str, str]]
    closed: list[HostEdge]


def engine_area(target: str) -> str | None:
    """The engine area `target` belongs to, or None for a file the host may import."""
    for name, prefixes in ENGINE_AREAS:
        if target.startswith(prefixes):
            return name
    return None


def host_sources(repo: Path) -> list[str]:
    sources = [path for path in HOST_FILES if (repo / path).is_file()]
    for folder in HOST_FOLDERS:
        base = repo / folder
        if base.is_dir():
            sources.extend(sorted(path.relative_to(repo).as_posix() for path in base.rglob("*.zig")))
    return sources


def host_edges(repo: Path) -> list[HostEdge]:
    """Every direct import of an engine file from the host, in file and line order."""
    edges = []
    for source in host_sources(repo):
        for line, target in imports_of(repo, source):
            area = engine_area(target)
            if area is not None:
                edges.append(HostEdge(source, line, target, area))
    return edges


def read_host_baseline(repo: Path) -> list[tuple[str, str]]:
    path = repo / HOST_BASELINE
    if not path.is_file():
        return []
    pairs = []
    for text in path.read_text(encoding="utf-8").splitlines():
        text = text.strip()
        if not text or text.startswith("#"):
            continue
        source, _, target = text.partition(" -> ")
        pairs.append((source.strip(), target.strip()))
    return pairs


def host_report(repo: Path, closed: tuple[str, ...] = CLOSED_AREAS) -> HostReport:
    """Each direct host import beyond its baseline lines, each baseline line beyond the imports, and each import into a closed area."""
    allowed: dict[tuple[str, str], int] = {}
    for pair in read_host_baseline(repo):
        allowed[pair] = allowed.get(pair, 0) + 1
    new = []
    closed_edges = []
    for edge in host_edges(repo):
        pair = (edge.source, edge.target)
        if edge.area in closed:
            closed_edges.append(edge)
        if allowed.get(pair, 0) > 0:
            allowed[pair] -= 1
        elif edge.area not in closed:
            new.append(edge)
    stale = [pair for pair, count in sorted(allowed.items()) for _ in range(count)]
    return HostReport(new, stale, closed_edges)


def write_host_baseline(repo: Path, closed: tuple[str, ...] = CLOSED_AREAS) -> int:
    """Writes the baseline from today's direct host imports outside the closed areas; returns their count."""
    lines = sorted(f"{edge.source} -> {edge.target}" for edge in host_edges(repo) if edge.area not in closed)
    header = (
        "# The host's direct imports of libfx engine files, one line per import (plan row L16).\n"
        "# scripts/check_libfx_boundary.py fails on an import missing here and on a line here that\n"
        "# matches no import, so this list only shrinks. Regenerate it with:\n"
        "#   python3 -m scripts.check_libfx_boundary --write-host-baseline\n"
    )
    (repo / HOST_BASELINE).parent.mkdir(parents=True, exist_ok=True)
    (repo / HOST_BASELINE).write_text(header + "".join(line + "\n" for line in lines), encoding="utf-8")
    return len(lines)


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
    parser.add_argument("--closed", action="append", help="treat this engine area as closed (default: CLOSED_AREAS)")
    parser.add_argument("--write-host-baseline", action="store_true", help=f"rewrite {HOST_BASELINE} from today's imports")
    args = parser.parse_args(argv)
    closed = tuple(args.closed) if args.closed else CLOSED_AREAS
    if args.write_host_baseline:
        count = write_host_baseline(args.repo, closed)
        print(f"{HOST_BASELINE}: {count} direct host imports")
        return 0
    found = crossings(args.repo)
    host_only = crossings(args.repo, banned=HOST_ONLY)
    direct = direct_imports(args.repo)
    host = host_report(args.repo, closed)
    if not found and not host_only and not direct and not host.new and not host.stale and not host.closed:
        return 0
    if found:
        print(
            f"libfx ({', '.join(ROOTS)}) may not import {', '.join(BANNED)}, even through other files:",
            file=sys.stderr,
        )
        for crossing in found:
            print(f"  {crossing.source}:{crossing.line} imports {crossing.target}", file=sys.stderr)
            print(f"    reached by {' -> '.join(crossing.chain)}", file=sys.stderr)
    if host_only:
        print(
            f"libfx ({', '.join(ROOTS)}) may not reach fx's host-only files {', '.join(HOST_ONLY)}, even through other files:",
            file=sys.stderr,
        )
        for crossing in host_only:
            print(f"  {crossing.source}:{crossing.line} imports {crossing.target}", file=sys.stderr)
            print(f"    reached by {' -> '.join(crossing.chain)}", file=sys.stderr)
    if direct:
        print(f"libfx's roots reach the engine only through {LIB}:", file=sys.stderr)
        for breach in direct:
            print(
                f"  {breach.root}:{breach.line} imports {breach.target} directly; reach it through {LIB}",
                file=sys.stderr,
            )
    if host.new or host.closed:
        print(f"The host ({', '.join(HOST_FILES + HOST_FOLDERS)}) reaches libfx's engine only through {LIB}:", file=sys.stderr)
        for edge in host.new:
            print(f"  {edge.source}:{edge.line} imports {edge.target} directly ({edge.area}); reach it through {LIB}", file=sys.stderr)
        for edge in host.closed:
            print(f"  {edge.source}:{edge.line} imports {edge.target}, in a closed area ({edge.area}); reach it through {LIB}", file=sys.stderr)
    if host.stale:
        print(f"{HOST_BASELINE} lists imports the host no longer makes:", file=sys.stderr)
        for source, target in host.stale:
            print(f"  {source} -> {target} is in the baseline but no longer imported; remove the line", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
