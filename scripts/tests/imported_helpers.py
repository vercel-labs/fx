"""The `scripts/` files that a script imports, directly or through another of
them. A workflow that runs a script lists each such file in its
`pull_request` paths, so a change to a helper alone starts the workflow that
uses it, as #6082 did for `scripts/zig_verbose.py` (FXC-4337). It lists each
`scripts/` file that its jobs run, too, such as `scripts/smoke-binary.sh`
(FXC-4348)."""

from __future__ import annotations

import ast
import fnmatch
import pathlib
import re

REPO = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO / ".github" / "workflows"


def _direct(path: pathlib.Path) -> set[pathlib.Path]:
    """The `scripts` modules that `path` imports, as files."""
    found = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"), filename=str(path))):
        if isinstance(node, ast.ImportFrom) and node.module and node.level == 0:
            names = [node.module] + [f"{node.module}.{alias.name}" for alias in node.names]
        elif isinstance(node, ast.Import):
            names = [alias.name for alias in node.names]
        else:
            continue
        for name in names:
            if name.split(".")[0] != "scripts":
                continue
            file = REPO.joinpath(*name.split(".")).with_suffix(".py")
            if file.is_file():
                found.add(file)
    return found


def imported_helpers(entry: str) -> set[str]:
    """Each `scripts/` file that `entry`, a path from the repository's root,
    imports, directly or through another, as a path from the root. `entry`
    itself is not in it."""
    start = REPO / entry
    seen: set[pathlib.Path] = set()
    todo = [start]
    while todo:
        file = todo.pop()
        if file in seen:
            continue
        seen.add(file)
        todo.extend(_direct(file) - seen)
    seen.discard(start)
    return {file.relative_to(REPO).as_posix() for file in seen}


def pull_request_paths(workflow: str) -> list[str]:
    """The `paths` of `workflow`'s `pull_request` trigger, in order."""
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    block = re.search(r"^  pull_request:\n    paths:\n((?:      - .*\n)+)", text, re.MULTILINE)
    if block is None:
        raise AssertionError(f"{workflow} has no pull_request paths")
    return [line.removeprefix("      - ").strip('"') for line in block.group(1).splitlines()]


def scripts_run_by(workflow: str) -> set[str]:
    """Each `scripts/` file that `workflow`'s jobs run, by its path (such as
    `scripts/smoke-binary.sh`) or as a module (such as `python3 -m
    scripts.pgso.stale`), as a path from the root."""
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    jobs = text[text.index("\njobs:\n") :]
    found = set()
    for line in jobs.splitlines():
        names = re.findall(r"(?<![\w./-])(scripts/[\w./-]+)", line)
        names += [module.replace(".", "/") + ".py" for module in re.findall(r"python3 -m (scripts(?:\.\w+)+)", line)]
        found.update(name for name in names if (REPO / name).is_file())
    return found


def covered(path: str, paths: list[str]) -> bool:
    """Whether a change to `path` matches one of a trigger's `paths`, such as
    `scripts/pgso/**`."""
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in paths)
