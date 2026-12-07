"""Fail CI when a file under src/libfx/ imports a host file that is not in the baseline.

Plan row L17 moves libfx's engine under src/libfx/, and the module that L18
turns on imports nothing outside itself except named modules. Until then a
file under src/libfx/ may import, by path:

- another file under src/libfx/;
- a file under an engine folder that has not moved yet, as
  scripts/libfx-folder-pending.txt lists them, less its ! lines, the files
  the host keeps inside those folders;
- a host file named by a line of scripts/libfx-folder-baseline.txt.

fx's tool pack, src/builtins/, is host content: product code under src/libfx/
never imports it, and no baseline line can allow it. Test code may: a file
under a tests/ folder or named *_test.zig or *_tests.zig, a test block, and
the branch of `if (builtin.is_test) @import(...)` that runs in test builds.

The folders in CLOSED are closed: the engine reaches the workspace (plan row
L18c) and agent profiles (plan row L18e) through their sockets, and the MCP
engine in src/mcp/ uses the MCP core, never the other way (plan row L18f), and
the hooks engine in src/hooks/ is the named module `hooks` (plan row L18g), and
the host's output code in src/core/output/ is the host's alone (plan row L18g), and
the engine reaches image snapshots in src/core/images/ only through the snapshot
socket (plan row L18g), so
no code under src/libfx/, product or test, imports them, whatever the
baseline says.
A file under src/libfx/ embeds (@embedFile) only files under src/libfx/,
product or test code: libfx's module refuses a file outside its folder.
No file under src/libfx/, product or test code, names the theme of the
`shared` module (SHARED_REFUSED): the engine words a row with no style, and
the front end styles it with its own theme (plan row L18g-7).
Only the pairs in CLOSED_STILL_ALLOWED stay, each until the slice it names
removes the import and the entry in one commit; an entry whose import is gone
fails, so the list only shrinks.

Imports that are not paths, such as std or build_options, are named modules
and do not count. The check reads imports as scripts/check_libfx_boundary.py
does. It fails on a host import with no baseline line, on a baseline line
that no longer matches an import, and on an allow-list line that names no
file, so both lists only shrink: scripts/move_engine_folder.py drops a folder
from the allow-list when it moves it. Write the baseline again after a change
that removes host imports with --write-baseline.

Run from the repository root: python3 -m scripts.check_libfx_folder
"""

from __future__ import annotations

import argparse
import pathlib
import posixpath
import re
import sys
from dataclasses import dataclass

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts.check_libfx_boundary import IMPORT, code_of, string_value  # noqa: E402

LIBFX = "src/libfx/"
PACK = "src/builtins/"
TEST_START = re.compile(r"^\s*test\b\s*(\"(?:[^\"\\\\]|\\\\.)*\"|[A-Za-z_][A-Za-z0-9_]*)?\s*\{")
IS_TEST_BRANCH = re.compile(r"\bif\s*\(\s*(?:@import\(\s*\"builtin\"\s*\)|[A-Za-z_][A-Za-z0-9_]*)\.is_test\s*\)\s*$")
# Each closed folder, with the socket the engine reaches it through.
CLOSED: dict[str, str] = {
    "src/core/workspace/": "the workspace through the workspace socket",
    "src/core/profiles/": "agent profiles through the profiles socket",
    "src/host/profiles/": "agent profiles through the profiles socket",
    "src/mcp/": "the MCP engine only from the host; the MCP core's trace writer comes from its owner",
    "src/hooks/": "the hooks engine by its module name, `hooks`",
    "src/core/output/": "nothing: output contracts and transcript text are host code, and the activity files moved to src/libfx/activity/",
    "src/core/images/": "image snapshots through the snapshot socket, `lib.images.SnapshotHost`",
}
# The imports of a closed folder that stay until their slice removes them.
# The slice that removes the last entry leaves this list empty.
CLOSED_STILL_ALLOWED: dict[str, str] = {}
# The names of the `shared` module that no file under src/libfx/ uses, with why.
SHARED_REFUSED: dict[str, str] = {
    "theme": "the front end's theme: the engine words a row with no style, and the front end styles it",
    "theme_retint": "the front end's theme: the engine words a row with no style, and the front end styles it",
}
SHARED_IMPORT = re.compile(r'@import\(\s*"shared"\s*\)')
SHARED_ALIAS = re.compile(r'\bconst\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*@import\(\s*"shared"\s*\)\s*;')
# A file read into another at build time, by a path from the reading file.
EMBED = re.compile(r'@embedFile\(\s*"((?:[^"\\]|\\.)*)"\s*,?\s*\)')
PENDING = "scripts/libfx-folder-pending.txt"
BASELINE = "scripts/libfx-folder-baseline.txt"
BASELINE_HEADER = (
    "# Host files that a file under src/libfx/ still imports (plan row L17), one\n"
    "# `source -> target` line each. The list only shrinks: each cut goes through\n"
    "# a socket. Write it again with python3 -m scripts.check_libfx_folder --write-baseline.\n"
)


@dataclass(frozen=True)
class HostImport:
    """One import of a host file from a file under src/libfx/."""

    source: str
    line: int
    target: str


@dataclass(frozen=True)
class FileImport:
    """One import by path that a file makes, and whether it sits in test code."""

    line: int
    target: str
    in_test: bool


@dataclass(frozen=True)
class Pending:
    """The allow-list: engine folders not moved yet, and the files the host keeps inside them."""

    folders: tuple[str, ...]
    kept: tuple[str, ...]

    def allows(self, target: str) -> bool:
        return target.startswith(self.folders) and not target.startswith(self.kept)


@dataclass(frozen=True)
class Report:
    pack: list[HostImport]
    new: list[HostImport]
    stale_baseline: list[str]
    stale_pending: list[str]
    closed: list[HostImport]
    stale_closed: list[str]
    embeds: list[HostImport]
    shared_refused: list[HostImport]


def read_lines(repo: pathlib.Path, path: str) -> list[str]:
    file = repo / path
    if not file.is_file():
        return []
    return [
        line.strip()
        for line in file.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def read_pending(repo: pathlib.Path) -> Pending:
    lines = read_lines(repo, PENDING)
    return Pending(
        tuple(line for line in lines if not line.startswith("!")),
        tuple(line[1:].strip() for line in lines if line.startswith("!")),
    )


def src_files(repo: pathlib.Path) -> list[str]:
    base = repo / "src"
    if not base.is_dir():
        return []
    return sorted(path.relative_to(repo).as_posix() for path in base.rglob("*") if path.is_file())


def is_test_file(path: str) -> bool:
    return "/tests/" in path or path.endswith(("_test.zig", "_tests.zig"))


def braces_of(code: str) -> int:
    """How much a line of code opens blocks: its `{` less its `}`, outside string and character literals."""
    depth = 0
    quote = None
    index = 0
    while index < len(code):
        char = code[index]
        if quote is not None:
            if char == "\\":
                index += 2
                continue
            if char == quote:
                quote = None
        elif char in "\"'":
            quote = char
        elif char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
        index += 1
    return depth


def test_block_lines(lines: list[str]) -> set[int]:
    """The 1-based numbers of the lines that sit inside a test block."""
    inside = set()
    depth = 0
    test_depth = None
    for number, line in enumerate(lines, 1):
        if test_depth is None and TEST_START.match(line):
            test_depth = depth
        if test_depth is not None:
            inside.add(number)
        depth += braces_of(line)
        if test_depth is not None and depth <= test_depth:
            test_depth = None
    return inside


def file_imports(repo: pathlib.Path, source: str) -> list[FileImport]:
    """Each import by path of a .zig file that exists, read as scripts/check_libfx_boundary.py reads them."""
    lines = [code_of(line) for line in (repo / source).read_text(encoding="utf-8").splitlines()]
    code = "\n".join(lines)
    in_test_file = is_test_file(source)
    in_block = test_block_lines(lines)
    found = []
    for match in IMPORT.finditer(code):
        name = string_value(match.group(1))
        if not name.endswith(".zig"):
            continue
        target = (repo / source).parent / name
        if not target.is_file():
            continue
        line = code.count("\n", 0, match.start()) + 1
        in_branch = IS_TEST_BRANCH.search(code, 0, match.start()) is not None
        found.append(
            FileImport(
                line,
                target.resolve().relative_to(repo.resolve()).as_posix(),
                in_test_file or line in in_block or in_branch,
            )
        )
    return found


def libfx_imports(repo: pathlib.Path) -> list[tuple[str, FileImport]]:
    """Each import by path from a file under src/libfx/."""
    return [
        (source, found)
        for source in src_files(repo)
        if source.startswith(LIBFX) and source.endswith(".zig")
        for found in file_imports(repo, source)
    ]


def pack_imports(repo: pathlib.Path) -> list[HostImport]:
    """Each import of fx's tool pack from product code under src/libfx/."""
    return [
        HostImport(source, found.line, found.target)
        for source, found in libfx_imports(repo)
        if found.target.startswith(PACK) and not found.in_test
    ]


def host_imports(repo: pathlib.Path, pending: Pending) -> list[HostImport]:
    """Each import from a file under src/libfx/ of a file outside it that the allow-list does not cover, less fx's tool pack."""
    return [
        HostImport(source, found.line, found.target)
        for source, found in libfx_imports(repo)
        if not found.target.startswith((LIBFX, PACK)) and not pending.allows(found.target)
    ]


def stale_pending(repo: pathlib.Path, pending: Pending) -> list[str]:
    """Each allow-list line that names no file, and each ! line outside the allow-list."""
    files = src_files(repo)
    stale = [folder for folder in pending.folders if not any(path.startswith(folder) for path in files)]
    for kept in pending.kept:
        if not kept.startswith(pending.folders) or not any(path.startswith(kept) for path in files):
            stale.append(f"!{kept}")
    return stale


def closed_imports(repo: pathlib.Path) -> list[HostImport]:
    """Each import of a closed folder from a file under src/libfx/, test code included."""
    return [HostImport(source, found.line, found.target) for source, found in libfx_imports(repo) if found.target.startswith(tuple(CLOSED))]


def outside_embeds(repo: pathlib.Path) -> list[HostImport]:
    """Each @embedFile in a file under src/libfx/ of a file outside src/libfx/, test code included."""
    found = []
    for source in src_files(repo):
        if not (source.startswith(LIBFX) and source.endswith(".zig")):
            continue
        code = "\n".join(code_of(line) for line in (repo / source).read_text(encoding="utf-8").splitlines())
        for match in EMBED.finditer(code):
            target = posixpath.normpath(posixpath.join(posixpath.dirname(source), string_value(match.group(1))))
            if not target.startswith(LIBFX):
                found.append(HostImport(source, code.count("\n", 0, match.start()) + 1, target))
    return found


def shared_refused(repo: pathlib.Path) -> list[HostImport]:
    """Each use of a SHARED_REFUSED name of `shared` in a file under src/libfx/, test code included,
    as `@import("shared").<name>` or through a const that holds `@import("shared")`."""
    found = []
    names = "|".join(re.escape(name) for name in SHARED_REFUSED)
    for source in src_files(repo):
        if not (source.startswith(LIBFX) and source.endswith(".zig")):
            continue
        code = "\n".join(code_of(line) for line in (repo / source).read_text(encoding="utf-8").splitlines())
        holders = [SHARED_IMPORT.pattern] + [rf"\b{re.escape(alias)}" for alias in SHARED_ALIAS.findall(code)]
        for match in re.finditer(rf"(?:{'|'.join(holders)})\s*\.\s*({names})\b", code):
            found.append(HostImport(source, code.count("\n", 0, match.start()) + 1, f"shared.{match.group(1)}"))
    return found


def report(repo: pathlib.Path, still_allowed: dict[str, str]) -> Report:
    pending = read_pending(repo)
    imports = host_imports(repo, pending)
    allowed = set(read_lines(repo, BASELINE))
    pairs = {f"{found.source} -> {found.target}" for found in imports}
    new = [found for found in imports if f"{found.source} -> {found.target}" not in allowed]
    closed = closed_imports(repo)
    closed_pairs = {f"{found.source} -> {found.target}" for found in closed}
    return Report(
        pack_imports(repo),
        new,
        sorted(allowed - pairs),
        stale_pending(repo, pending),
        [found for found in closed if f"{found.source} -> {found.target}" not in still_allowed],
        sorted(set(still_allowed) - closed_pairs),
        outside_embeds(repo),
        shared_refused(repo),
    )


def write_baseline(repo: pathlib.Path) -> int:
    """Writes the baseline from today's host imports; returns how many lines it has."""
    pairs = sorted({f"{found.source} -> {found.target}" for found in host_imports(repo, read_pending(repo))})
    (repo / BASELINE).write_text(BASELINE_HEADER + "".join(f"{pair}\n" for pair in pairs), encoding="utf-8")
    return len(pairs)


def main(argv: list[str] | None = None, still_allowed: dict[str, str] = CLOSED_STILL_ALLOWED) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=pathlib.Path, default=pathlib.Path("."), help="repository root (default: .)")
    parser.add_argument("--write-baseline", action="store_true", help=f"write {BASELINE} from today's host imports")
    args = parser.parse_args(argv)
    if args.write_baseline:
        count = write_baseline(args.repo)
        print(f"wrote {count} lines to {BASELINE}", file=sys.stderr)
        return 0
    found = report(args.repo, still_allowed)
    if not (
        found.pack
        or found.new
        or found.stale_baseline
        or found.stale_pending
        or found.closed
        or found.stale_closed
        or found.embeds
        or found.shared_refused
    ):
        return 0
    for name, why in SHARED_REFUSED.items():
        items = [item for item in found.shared_refused if item.target == f"shared.{name}"]
        if not items:
            continue
        print(f"Files under {LIBFX} never use shared.{name}, {why}:", file=sys.stderr)
        for item in items:
            print(f"  {item.source}:{item.line} uses {item.target}", file=sys.stderr)
    if found.embeds:
        print(f"Files under {LIBFX} embed only files under {LIBFX}; libfx's module refuses a file outside its folder:", file=sys.stderr)
        for item in found.embeds:
            print(f"  {item.source}:{item.line} embeds {item.target}", file=sys.stderr)
    for folder, reached in CLOSED.items():
        items = [item for item in found.closed if item.target.startswith(folder)]
        if not items:
            continue
        print(f"Files under {LIBFX} reach {reached} and never import {folder}, even with a baseline line:", file=sys.stderr)
        for item in items:
            print(f"  {item.source}:{item.line} imports {item.target}", file=sys.stderr)
    if found.stale_closed:
        print("CLOSED_STILL_ALLOWED names imports that no longer exist; remove them:", file=sys.stderr)
        for pair in found.stale_closed:
            print(f"  {pair}", file=sys.stderr)
    if found.pack:
        print(
            f"Product code under {LIBFX} never imports fx's tool pack, {PACK}; only test code may, and no baseline line allows it:",
            file=sys.stderr,
        )
        for item in found.pack:
            print(f"  {item.source}:{item.line} imports {item.target}", file=sys.stderr)
    if found.new:
        print(
            f"Files under {LIBFX} import only {LIBFX}, named modules, the engine folders in {PENDING},"
            f" and the host files in {BASELINE}:",
            file=sys.stderr,
        )
        for item in found.new:
            print(f"  {item.source}:{item.line} imports {item.target}", file=sys.stderr)
    if found.stale_baseline:
        print(f"{BASELINE} names imports that no longer exist; remove them, or run --write-baseline:", file=sys.stderr)
        for pair in found.stale_baseline:
            print(f"  {pair}", file=sys.stderr)
    if found.stale_pending:
        print(f"{PENDING} names what no longer exists or is not in an engine folder; remove these lines:", file=sys.stderr)
        for line in found.stale_pending:
            print(f"  {line}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
