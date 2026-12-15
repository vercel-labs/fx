"""The `scripts/` files that a script imports, directly or through another of
them. A workflow that runs a script lists each such file in its
`pull_request` paths, so a change to a helper alone starts the workflow that
uses it, as #6082 did for `scripts/zig_verbose.py` (FXC-4337). It lists each
`scripts/` file that its jobs run, too, such as `scripts/smoke-binary.sh`
(FXC-4348)."""

from __future__ import annotations

import fnmatch
import pathlib
import re

from scripts.tests.job_files import files_job_steps_name, files_python_file_imports
from scripts.tests.workflow_text import space_indent, top_level_span, trigger_blocks, workflow_jobs

REPO = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO / ".github" / "workflows"


def imported_helpers(entry: str) -> set[str]:
    """Each `scripts/` file that `entry`, a path from the repository's root,
    imports, directly or through another, as a path from the root, with the
    package files those imports load (`job_files.files_python_file_imports`).
    `entry` itself is not in it."""
    seen = {entry}
    todo = [entry]
    while todo:
        for helper in files_python_file_imports(REPO, todo.pop()):
            if helper.startswith("scripts/") and helper not in seen:
                seen.add(helper)
                todo.append(helper)
    seen.discard(entry)
    return seen


def pull_request_paths(workflow: str) -> list[str]:
    """The `paths` of `workflow`'s `pull_request` trigger, in order. The
    trigger is read with trigger_blocks, and `paths:` must be its first line,
    as before. A comment after a header or an entry, or on a line of its own,
    is not part of the list; an entry line of another form, or a tab in a
    line's indent, raises."""
    trigger = trigger_blocks((WORKFLOWS / workflow).read_text(encoding="utf-8")).get("pull_request")
    lines = [] if trigger is None else trigger.splitlines()
    if not lines or re.fullmatch(r"    paths:(?:[ \t]+(?:#.*)?)?", lines[0]) is None:
        raise AssertionError(f"{workflow} has no pull_request paths")
    paths = []
    for line in lines[1:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if space_indent(line) <= 4:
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
    scripts.pgso.stale`, with the package files it loads), as a path from the
    root (`job_files.files_job_steps_name`)."""
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    # Raises unless jobs: is a whole header line, which may end in a comment.
    top_level_span(text, "jobs")
    found: set[str] = set()
    for body in workflow_jobs(text).values():
        found |= {path for path in files_job_steps_name(REPO, body) if path.startswith("scripts/")}
    return found


def covered(path: str, paths: list[str]) -> bool:
    """Whether a change to `path` matches one of a trigger's `paths`, such as
    `scripts/pgso/**`."""
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in paths)
