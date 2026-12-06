"""Read fx's Zig import graph and report where libfx crosses into the CLI side.

Reads every relative `@import("....zig")` under `src/`, outside comments and
multiline strings, resolves it against the importing file's folder, and keeps
the edges whose target exists. It prints one JSON document:

  files      every .zig file under src/
  edges      every [from, to] import edge between those files
  roots      the libfx roots that exist
  cli_side   the files on the CLI side
  doors      for each module with a front door: the door, the module's files,
             and the edges from outside the module that end past the door
  crossings  the first crossings: edges from a file libfx reaches through
             engine files only into a CLI-side file

The walk stops at the CLI side, so an engine file that libfx reaches only
through a CLI file is not walked, and cutting a crossing removes everything
libfx reached through it. tests/tla/import_rules/ImportRules.tla states the
rules these lists feed, and tests/tla/drivers/import_rules/driver.ts checks
two commits' graphs against it.

Usage:
  python3 scripts/import_graph.py [<repo-root>]

scripts/check-libfx-boundary.sh is the CI guard for the same rule: it fails
on any crossing. This script takes the libfx roots and the CLI side from that
guard, so both read one definition.
"""

from __future__ import annotations

import json
import os
import pathlib
import posixpath
import sys
from collections.abc import Iterable, Iterator, Sequence

# Run as a script, this file still imports its neighbours as scripts.*.
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts.check_libfx_boundary import BANNED, IMPORT, ROOTS, code_of, string_value  # noqa: E402
from scripts.unit_test_shards import IMPORTS_FILE  # noqa: E402

LIBFX_ROOTS = tuple(sorted(ROOTS))
# The folders libfx may never reach: the terminal app and the command line.
CLI_DIRECTORIES = BANNED
# src/unit_test_files.zig imports every file with tests for the unit test
# shards. It is a generated, test-only list that only src/main.zig imports, so
# it is no dependency, and the boundary scripts skip it too. src/fuzz_targets.zig
# is the same kind of list for the fuzz binary: it imports each fuzz target's
# own file, which a front door does not stand for (X147).
NOT_READ = (f"src/{IMPORTS_FILE}", "src/fuzz_targets.zig")
# Each module folder and its front door: outside code imports only the door.
DOORS = {
    "src/libfx/agent": "src/libfx/agent/agent.zig",
    "src/core/agents": "src/core/agents/agents.zig",
    "src/libfx/session": "src/libfx/session/session.zig",
    "src/libfx/host": "src/libfx/host/host.zig",
    "src/libfx/workspace": "src/libfx/workspace/workspace.zig",
    "src/libfx/profiles": "src/libfx/profiles/profiles.zig",
    "src/libfx/hooks": "src/libfx/hooks/hooks.zig",
    "src/libfx/permissions": "src/libfx/permissions/permissions.zig",
    "src/libfx/compactor": "src/libfx/compactor/compactor.zig",
    "src/libfx/continuation": "src/libfx/continuation/continuation.zig",
    "src/core/indexer": "src/core/indexer/indexer.zig",
    "src/core/image_data": "src/core/image_data/images.zig",
    "src/core/activity": "src/core/activity/activity.zig",
    "src/libfx/model": "src/libfx/model/model.zig",
    "src/libfx/subagent": "src/libfx/subagent/subagent.zig",
    "src/libfx/modes": "src/libfx/modes/modes.zig",
    "src/libfx/tools": "src/libfx/tools/tools.zig",
    "src/libfx/mcp": "src/libfx/mcp/mcp.zig",
    "src/libfx/mcp/core": "src/libfx/mcp/core/core.zig",
    "src/libfx/mcp/protocol": "src/libfx/mcp/protocol/protocol.zig",
    "src/libfx/quiesce": "src/libfx/quiesce/quiesce.zig",
    "src/libfx/recovery": "src/libfx/recovery/recovery.zig",
    "src/libfx/session_manager": "src/libfx/session_manager/api.zig",
    "src/libfx/skills": "src/libfx/skills/skills.zig",
    "src/libfx": "src/libfx/lib.zig",
}

Edge = tuple[str, str]


def is_cli(path: str) -> bool:
    return path.startswith(CLI_DIRECTORIES)


def module_of(path: str) -> str | None:
    """The innermost module folder that holds `path`: a module under
    src/libfx/ keeps its own door."""
    holding = [folder for folder in DOORS if path.startswith(folder + "/")]
    return max(holding, key=len) if holding else None


def import_targets(text: str) -> Iterator[str]:
    """Each `.zig` path that `text` imports, read as scripts/check_libfx_boundary.py reads it."""
    if "@import(" not in text:
        return
    # code_of reads a line one character at a time; a line with no comment
    # and no multiline string is all code.
    code = "\n".join(code_of(line) if "//" in line or "\\\\" in line else line for line in text.splitlines())
    for match in IMPORT.finditer(code):
        name = string_value(match.group(1))
        if name.endswith(".zig"):
            yield name


def zig_files(repo_root: pathlib.Path) -> list[str]:
    found = []
    for folder, _, names in os.walk(repo_root / "src"):
        relative = pathlib.Path(folder).relative_to(repo_root).as_posix()
        found.extend(f"{relative}/{name}" for name in names if name.endswith(".zig"))
    return sorted(path for path in found if path not in NOT_READ)


def import_edges(repo_root: pathlib.Path, files: Sequence[str]) -> list[Edge]:
    known = set(files)
    edges = set()
    for path in files:
        text = (repo_root / path).read_text(encoding="utf-8", errors="replace")
        for target in import_targets(text):
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
            if resolved in known:
                edges.add((path, resolved))
    return sorted(edges)


def first_crossings(edges: Iterable[Edge], roots: Iterable[str]) -> list[Edge]:
    imports: dict[str, list[str]] = {}
    for source, target in edges:
        imports.setdefault(source, []).append(target)
    walked: set[str] = set()
    pending = [root for root in roots if not is_cli(root)]
    crossings = set()
    while pending:
        path = pending.pop()
        if path in walked:
            continue
        walked.add(path)
        for target in imports.get(path, ()):
            if is_cli(target):
                crossings.add((path, target))
            elif target not in walked:
                pending.append(target)
    return sorted(crossings)


def doors(files: Sequence[str], edges: Iterable[Edge]) -> dict[str, dict[str, object]]:
    report: dict[str, dict[str, object]] = {
        folder: {"door": door, "files": [], "violations": []} for folder, door in DOORS.items()
    }
    for path in files:
        folder = module_of(path)
        if folder:
            report[folder]["files"].append(path)
    for source, target in edges:
        folder = module_of(target)
        if folder and module_of(source) != folder and target != DOORS[folder]:
            report[folder]["violations"].append([source, target])
    return report


def graph(repo_root: pathlib.Path) -> dict[str, object]:
    files = zig_files(pathlib.Path(repo_root))
    edges = import_edges(pathlib.Path(repo_root), files)
    roots = [root for root in LIBFX_ROOTS if root in set(files)]
    return {
        "files": files,
        "edges": [list(edge) for edge in edges],
        "roots": roots,
        "cli_side": [path for path in files if is_cli(path)],
        "doors": doors(files, edges),
        "crossings": [list(edge) for edge in first_crossings(edges, roots)],
    }


def main(argv: Sequence[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) > 1 or (args and args[0].startswith("-")):
        sys.stderr.write(__doc__)
        return 2
    repo_root = pathlib.Path(args[0]) if args else pathlib.Path(__file__).resolve().parents[1]
    if not (repo_root / "src").is_dir():
        sys.stderr.write(f"{repo_root}: no src/ folder\n")
        return 2
    json.dump(graph(repo_root), sys.stdout, indent=1)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
