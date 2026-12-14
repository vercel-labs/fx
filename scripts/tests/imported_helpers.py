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

from scripts.tests.workflow_text import top_level_span, trigger_blocks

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
    """The `paths` of `workflow`'s `pull_request` trigger, in order. The
    trigger is read with trigger_blocks, and `paths:` must be its first line,
    as before. A comment after a header or an entry, or on a line of its own,
    is not part of the list; an entry line of another form raises."""
    trigger = trigger_blocks((WORKFLOWS / workflow).read_text(encoding="utf-8")).get("pull_request")
    lines = [] if trigger is None else trigger.splitlines()
    if not lines or re.fullmatch(r"    paths:(?:[ \t]+(?:#.*)?)?", lines[0]) is None:
        raise AssertionError(f"{workflow} has no pull_request paths")
    paths = []
    for line in lines[1:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if len(line) - len(line.lstrip(" ")) <= 4:
            break
        entry = re.fullmatch(r"      - ([^\s#]\S*)(?:[ \t]+#.*)?[ \t]*", line)
        if entry is None:
            raise AssertionError(f"{workflow} has a pull_request paths line that is no entry: {line!r}")
        paths.append(entry.group(1).strip('"'))
    if not paths:
        raise AssertionError(f"{workflow} has no pull_request paths")
    return paths


def scripts_run_by(workflow: str) -> set[str]:
    """Each `scripts/` file that `workflow`'s jobs run, by its path (such as
    `scripts/smoke-binary.sh`) or as a module (such as `python3 -m
    scripts.pgso.stale`), as a path from the root."""
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    # From the jobs: block to the end of the file, as before, but found as a
    # whole header line, which may end in a comment.
    jobs = text[top_level_span(text, "jobs")[0] :]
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
