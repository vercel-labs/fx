"""The `scripts/` files that a script imports, directly or through another of
them. A workflow that runs a script lists each such file in its
`pull_request` paths, so a change to a helper alone starts the workflow that
uses it, as #6082 did for `scripts/zig_verbose.py` (FXC-4337). It lists each
`scripts/` file that its jobs run, too, such as `scripts/smoke-binary.sh`
(FXC-4348), and each local composite action that they use, with the
scripts that action runs (FXC-4384)."""

from __future__ import annotations

import ast
import pathlib
import re

from scripts.tests.workflow_text import trigger_blocks, workflow_jobs

REPO = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO / ".github" / "workflows"

# A `scripts/` path in a run step: alone, after `./`, or after the workspace
# variable, as in `"$GITHUB_WORKSPACE/scripts/download-verified.sh"`. A path
# inside another folder, such as `tests/scripts/x`, is not one.
SCRIPT_PATH = re.compile(r"(?:(?<![\w./-])|(?<![\w./-])\./|\$GITHUB_WORKSPACE/|\$\{GITHUB_WORKSPACE\}/)(scripts/[\w./-]+)")
SCRIPT_MODULE = re.compile(r"\bpython3? -m (scripts(?:\.\w+)+)")
LOCAL_ACTION = re.compile(r"\buses:[ \t]*['\"]?\./(\.github/actions/[\w.-]+)")


def _code(text: str) -> str:
    """`text` without its comments. A comment starts at a `#` at a line's
    start or after whitespace, in YAML and in a run step's shell alike."""
    return "\n".join(re.split(r"(?:^|\s)#", line, maxsplit=1)[0] for line in text.splitlines())


def _module_files(name: str) -> list[pathlib.Path]:
    """The files that importing the `scripts` module `name` runs: the
    `__init__.py` of each package on the way, then the module's own file. A
    name past the last module, such as a function's in `from scripts.x import
    f`, adds nothing."""
    parts = name.split(".")
    if parts[0] != "scripts":
        return []
    found = []
    for end in range(1, len(parts) + 1):
        base = REPO.joinpath(*parts[:end])
        if (base / "__init__.py").is_file():
            found.append(base / "__init__.py")
        elif base.with_suffix(".py").is_file():
            found.append(base.with_suffix(".py"))
            break
        else:
            break
    return found


def _package(path: pathlib.Path) -> list[str]:
    """The package that `path` is in, as names: its folder, or the folder an
    `__init__.py` is the package of."""
    return list(path.relative_to(REPO).parent.parts)


def _direct(path: pathlib.Path) -> set[pathlib.Path]:
    """The `scripts` files that `path` imports, absolutely or relatively, with
    the `__init__.py` of each package they are in."""
    found: set[pathlib.Path] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"), filename=str(path))):
        if isinstance(node, ast.ImportFrom):
            if node.level == 0:
                base = node.module or ""
            else:
                package = _package(path)
                if node.level - 1 > len(package):
                    continue
                base = ".".join(package[: len(package) - (node.level - 1)] + ([node.module] if node.module else []))
            names = ([base] if base else []) + [f"{base}.{alias.name}" if base else alias.name for alias in node.names]
        elif isinstance(node, ast.Import):
            names = [alias.name for alias in node.names]
        else:
            continue
        for name in names:
            found.update(_module_files(name))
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
    """The `paths` of `workflow`'s `pull_request` trigger, in order, each
    without its quotes and a comment after it."""
    text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
    trigger = trigger_blocks(text).get("pull_request", "")
    block = re.search(r"^    paths:[ \t]*(?:#.*)?\n((?:(?:      - .*|[ \t]*(?:#.*)?)\n)+)", trigger, re.MULTILINE)
    if block is None:
        raise AssertionError(f"{workflow} has no pull_request paths")
    paths = []
    for line in _code(block.group(1)).splitlines():
        item = line.strip()
        if not item:
            continue
        item = item.removeprefix("-").strip()
        if len(item) >= 2 and item[0] == item[-1] and item[0] in "'\"":
            item = item[1:-1]
        paths.append(item)
    return paths


def _local_actions_in(text: str) -> set[str]:
    """The local actions that `text`, without its comments, uses."""
    return set(LOCAL_ACTION.findall(_code(text)))


def _action_file(action: str) -> pathlib.Path:
    """The metadata file of the local action in folder `action`."""
    for name in ("action.yml", "action.yaml"):
        if (REPO / action / name).is_file():
            return REPO / action / name
    raise AssertionError(f"{action} has no action.yml")


def local_actions(workflow: str) -> set[str]:
    """Each local composite action that `workflow`'s jobs use, as its folder
    from the root, such as `.github/actions/setup-pgso`, also one that
    another of them uses."""
    jobs = "\n".join(workflow_jobs((WORKFLOWS / workflow).read_text(encoding="utf-8")).values())
    seen: set[str] = set()
    todo = list(_local_actions_in(jobs))
    while todo:
        action = todo.pop()
        if action in seen:
            continue
        seen.add(action)
        todo.extend(_local_actions_in(_action_file(action).read_text(encoding="utf-8")) - seen)
    return seen


def _scripts_in(text: str) -> set[str]:
    """Each `scripts/` file that `text`, without its comments, runs: by its
    path, or as a module with `python3 -m`, with the `__init__.py` of each
    package on the way and a package's `__main__.py`."""
    found = set()
    for line in _code(text).splitlines():
        found.update(name for name in SCRIPT_PATH.findall(line) if (REPO / name).is_file())
        for module in SCRIPT_MODULE.findall(line):
            files = _module_files(module)
            main = REPO.joinpath(*module.split(".")) / "__main__.py"
            if files and files[-1].name == "__init__.py" and main.is_file():
                files.append(main)
            found.update(file.relative_to(REPO).as_posix() for file in files)
    return found


def scripts_run_by(workflow: str) -> set[str]:
    """Each `scripts/` file that `workflow`'s jobs run, and the local
    composite actions they use, by its path (such as
    `scripts/smoke-binary.sh`) or as a module (such as `python3 -m
    scripts.pgso.stale`), as a path from the root."""
    jobs = "\n".join(workflow_jobs((WORKFLOWS / workflow).read_text(encoding="utf-8")).values())
    found = _scripts_in(jobs)
    for action in local_actions(workflow):
        found |= _scripts_in(_action_file(action).read_text(encoding="utf-8"))
    return found


def _glob(pattern: str) -> re.Pattern[str]:
    """A GitHub Actions `paths` pattern as a regular expression: `*` matches
    any characters but `/`, `**/` any folders or none, `**` any characters,
    `?` and `+` make the character before them optional or repeated, `[...]`
    is a set of characters, and `\\` escapes the character after it."""
    out = []
    index = 0
    while index < len(pattern):
        char = pattern[index]
        if char == "*":
            if pattern.startswith("**/", index):
                out.append("(?:.*/)?")
                index += 3
                continue
            if pattern.startswith("**", index):
                out.append(".*")
                index += 2
                continue
            out.append("[^/]*")
        elif char in "?+":
            out.append(char)
        elif char == "[":
            end = pattern.find("]", index + 1)
            if end < 0:
                raise AssertionError(f"unclosed [ in paths pattern {pattern!r}")
            out.append(pattern[index : end + 1])
            index = end + 1
            continue
        elif char == "\\" and index + 1 < len(pattern):
            out.append(re.escape(pattern[index + 1]))
            index += 2
            continue
        else:
            out.append(re.escape(char))
        index += 1
    return re.compile("".join(out))


def covered(path: str, paths: list[str]) -> bool:
    """Whether a change to `path` starts a trigger with these `paths`, as
    GitHub reads them: the last pattern that matches decides, and a pattern
    that starts with `!` leaves the path out."""
    included = False
    for pattern in paths:
        negated = pattern.startswith("!")
        if _glob(pattern[1:] if negated else pattern).fullmatch(path):
            included = not negated
    return included
