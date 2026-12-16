"""The CI check of scripts/arch-move.py: CI starts the same jobs for each
moved file at its new path as at its old one.

Each detector in DETECTORS runs on the old path with the old script, and on
the new path with the new script; in each one of ARM_DETECTORS, the same case
arm must take both. When a case arm matched the old path by a glob that the
new path misses, the new path is added to that arm. Every workflow's `paths:`
and `paths-ignore:` filter must match the new path as it matched the old one.
"""

from __future__ import annotations

import dataclasses
import fnmatch
import pathlib
import posixpath
import re
import tempfile
from collections.abc import Callable

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command

# The scripts that decide which of CI's jobs a change starts, by its paths.
DETECTORS = ("scripts/detect-ci-need.sh", "scripts/detect-session-compat-need.sh")
# A detector that needs more than a scratch folder holds, such as the macOS
# one, which reads macos.yml and runs scripts/zig_platform_code.py. Its case
# arms are read instead: the same first arm takes the old and the new path.
ARM_DETECTORS = ("scripts/detect-macos-need.sh",)
DETECTOR_HELPER = "scripts/clean-git.sh"
# The check runs these where they are, so it cannot see a move of one of them
# break it.
CHECK_FILES = (*DETECTORS, *ARM_DETECTORS, DETECTOR_HELPER)
WORKFLOWS = ".github/workflows/"
SCRATCH_GIT_SECONDS = 120
DETECTOR_SECONDS = 120

# A new path goes into the detectors' case arms, which bash runs while the
# move is planned, and onto zig's command line, so a moved file's path holds
# no shell or glob syntax, and no segment that reads as an option. Then each
# ` | <path>` the move adds to an arm is one literal pattern.
SAFE_SEGMENT = re.compile(r"[A-Za-z0-9_.][A-Za-z0-9_.-]*")
CASE_START = re.compile(r'^\s*case\s+"\$path"\s+in\s*$')
FILTER_KEY = re.compile(r"^(\s*)(paths|paths-ignore):\s*(.*?)\s*$")
# A flow list on one line, with an optional comment after it.
FLOW_LIST = re.compile(r"""\[((?:[^\]'"]|'[^']*'|"[^"]*")*)\]\s*(?:#.*)?""")
FLOW_ITEM = re.compile(r"""'[^']*'|"[^"]*"|[^,\s][^,]*""")


class MoveError(Exception):
    """A move that a check refuses, before the tree changes."""


def is_safe_path(path: str) -> bool:
    return all(SAFE_SEGMENT.fullmatch(part) for part in path.split("/"))


def keep_ci_jobs(olds: dict[str, str], now: Callable[[str], str], files: dict[str, str]) -> tuple[dict[str, str], int]:
    """The new text of each detector whose case arms must take a moved
    file's new path, and how many arms got one. `olds` holds each tracked
    text file's text before the move, `now(old path)` its text after the
    rewrite, and `files` each moved file's old and new path. Raises MoveError
    when CI would start other jobs for a new path than for its old one."""
    texts: dict[str, str] = {}
    arms_added = 0
    if any(detector in olds for detector in DETECTORS):
        with tempfile.TemporaryDirectory(prefix="arch-move-") as folder:
            runner = DetectorRunner(pathlib.Path(folder))
            helpers = (olds.get(DETECTOR_HELPER, ""), now(DETECTOR_HELPER))
            for detector in DETECTORS:
                if detector in olds:
                    new, added = _same_detector_jobs(runner, detector, olds[detector], now(detector), helpers, files)
                    arms_added += added
                    if new != olds[detector]:
                        texts[detector] = new
    for detector in ARM_DETECTORS:
        if detector in olds:
            new, added = _same_detector_arms(detector, olds[detector], now(detector), files)
            arms_added += added
            if new != olds[detector]:
                texts[detector] = new
    for workflow in sorted(path for path in olds if path.startswith(WORKFLOWS) and path.endswith((".yml", ".yaml"))):
        _check_workflow(workflow, olds[workflow], now(workflow), files)
    return texts, arms_added


@dataclasses.dataclass(frozen=True)
class CaseArm:
    block: int  # the `case "$path" in` block, counted from 0
    last_line: int  # the line, from 0, that ends the arm's patterns with `)`
    patterns: tuple[str, ...]


def case_arms(text: str) -> list[CaseArm]:
    """The arms of each `case "$path" in` block of a detector, in order.
    An arm's patterns may span lines that end with `\\`; its commands follow
    on lines of their own and end with `;;`."""
    arms = []
    block = -1
    in_case = expecting = False
    pending: list[str] = []
    for index, line in enumerate(text.split("\n")):
        stripped = line.strip()
        if CASE_START.match(line):
            block, in_case, expecting, pending = block + 1, True, True, []
        elif not in_case:
            continue
        elif stripped.startswith("esac"):
            in_case = False
        elif expecting:
            if not stripped or stripped.startswith("#"):
                continue
            words = stripped.removesuffix("\\").strip()
            if ")" in words[:-1] or "(" in words:
                raise MoveError(f"line {index + 1}: cannot read this case arm; put its commands on lines of their own")
            pending.append(words.removesuffix(")"))
            if words.endswith(")"):
                patterns = tuple(word.strip() for word in " ".join(pending).split("|") if word.strip())
                arms.append(CaseArm(block, index, patterns))
                pending, expecting = [], False
        elif stripped.endswith(";;"):
            expecting = True
    return arms


def arm_matches(arm: CaseArm, path: str) -> bool:
    # A case pattern's `*` also matches `/`, as fnmatch's does.
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in arm.patterns)


def _add_to_arm(text: str, arm: CaseArm, path: str) -> str:
    lines = text.split("\n")
    lines[arm.last_line] = re.sub(r"\)(\s*)$", lambda match: f" | {path}){match.group(1)}", lines[arm.last_line])
    return "\n".join(lines)


class DetectorRunner:
    """Runs a detector script on a change that touches one path only, in a
    scratch repository whose base commit is empty."""

    def __init__(self, folder: pathlib.Path) -> None:
        self.folder = folder
        self.repo = folder / "repo"
        self.repo.mkdir()
        self._git("init", "--quiet")
        self.blob = self._git("hash-object", "-w", "--stdin")
        self.base = self._git("commit-tree", self._git("mktree"), "-m", "base")
        self.commits: dict[str, str] = {}
        self.script_folders: dict[tuple[str, str], pathlib.Path] = {}

    def _git(self, *args: str, index: pathlib.Path | None = None) -> str:
        variables = {
            "GIT_AUTHOR_NAME": "arch-move",
            "GIT_AUTHOR_EMAIL": "arch-move@example.com",
            "GIT_COMMITTER_NAME": "arch-move",
            "GIT_COMMITTER_EMAIL": "arch-move@example.com",
        }
        if index is not None:
            variables["GIT_INDEX_FILE"] = str(index)
        done = child_process.run(git_command(self.repo, *args), timeout_s=SCRATCH_GIT_SECONDS, env=clean_git_environment(**variables), input="", text=True)
        if done.returncode != 0:
            raise MoveError(f"git {args[0]} failed in the detector's scratch repository: {done.stderr.strip()}")
        return done.stdout.strip()

    def _commit_touching(self, path: str) -> str:
        if path not in self.commits:
            index = self.folder / "index"
            index.unlink(missing_ok=True)
            self._git("update-index", "--add", "--cacheinfo", f"100644,{self.blob},{path}", index=index)
            tree = self._git("write-tree", index=index)
            self.commits[path] = self._git("commit-tree", tree, "-p", self.base, "-m", path)
        return self.commits[path]

    def jobs(self, detector: str, script: str, helper: str, path: str) -> frozenset[str]:
        """The outputs that `script`, the text of `detector`, sets to true for
        a change to `path` alone."""
        key = (script, helper)
        if key not in self.script_folders:
            folder = self.folder / f"scripts-{len(self.script_folders)}"
            folder.mkdir()
            (folder / posixpath.basename(detector)).write_text(script, encoding="utf-8")
            (folder / posixpath.basename(DETECTOR_HELPER)).write_text(helper, encoding="utf-8")
            self.script_folders[key] = folder
        output = self.folder / "output"
        output.write_text("", encoding="utf-8")
        environment = clean_git_environment(GITHUB_OUTPUT=str(output))
        for name in ("GITHUB_STEP_SUMMARY", "CI_NEED_REQUESTED", "SESSION_COMPAT_REQUESTED"):
            environment.pop(name, None)
        script_path = self.script_folders[key] / posixpath.basename(detector)
        done = child_process.run(
            ["bash", str(script_path), self.base, self._commit_touching(path)],
            timeout_s=DETECTOR_SECONDS,
            cwd=self.repo,
            env=environment,
            text=True,
        )
        if done.returncode != 0:
            raise MoveError(f"{detector} failed for {path}: {done.stderr.strip()}")
        lines = output.read_text(encoding="utf-8").splitlines()
        return frozenset(name for name, _, value in (line.partition("=") for line in lines) if value == "true")


def first_arms(text: str, path: str) -> tuple[int | None, ...]:
    """For each `case "$path" in` block, the arm, counted from 0 over all
    blocks, that takes `path` first, or None. Bash runs only that arm."""
    return first_arms_in(case_arms(text), path)


def first_arms_in(arms: list[CaseArm], path: str) -> tuple[int | None, ...]:
    """first_arms of a detector whose case arms are `arms`."""
    blocks = sorted({arm.block for arm in arms})
    return tuple(next((i for i, arm in enumerate(arms) if arm.block == block and arm_matches(arm, path)), None) for block in blocks)


@dataclasses.dataclass(frozen=True)
class _DetectorCheck:
    """What a detector does for a change to one path, by its old text and by
    a new one, and how to tell a person they differ."""

    before: Callable[[str], object]  # old path -> what the old text does
    after: Callable[[str, str], object]  # new text, new path -> what it does
    differ: Callable[[str, str, object, object, str], str]  # old path, new path, before, after, new text -> the error


def _keep_detector(detector: str, old: str, new: str, files: dict[str, str], check: _DetectorCheck) -> tuple[str, int]:
    """The new text of `detector` after it does the same for each moved
    file's new path as the old text did for its old path, and how many arms
    got a new path. When the first arm that took the old path misses the new
    one, the new path is added to it. Raises MoveError when that is not
    enough."""
    added = 0
    for old_path, new_path in files.items():
        before = check.before(old_path)
        if check.after(new, new_path) == before:
            continue
        old_arms, new_arms = case_arms(old), case_arms(new)
        if len(old_arms) != len(new_arms):
            raise MoveError(f"{detector}: the rewrite changed its case arms")
        for first in first_arms(old, old_path):
            if first is not None and not arm_matches(new_arms[first], new_path):
                new = _add_to_arm(new, new_arms[first], new_path)
                new_arms = case_arms(new)
                added += 1
        after = check.after(new, new_path)
        if after != before:
            raise MoveError(check.differ(old_path, new_path, before, after, new) + ": an earlier case arm takes the new path; fix the arms by hand")
    return new, added


def _same_detector_jobs(runner: DetectorRunner, detector: str, old: str, new: str, helpers: tuple[str, str], files: dict[str, str]) -> tuple[str, int]:
    """A DETECTORS script, run on each path: it starts the same jobs."""
    old_helper, new_helper = helpers

    def differ(old_path: str, new_path: str, before: object, after: object, _: str) -> str:
        return f"{detector} starts {sorted(before) or 'no job'} for {old_path} but {sorted(after) or 'no job'} for {new_path}"

    check = _DetectorCheck(
        before=lambda path: runner.jobs(detector, old, old_helper, path),
        after=lambda text, path: runner.jobs(detector, text, new_helper, path),
        differ=differ,
    )
    return _keep_detector(detector, old, new, files, check)


def _same_detector_arms(detector: str, old: str, new: str, files: dict[str, str]) -> tuple[str, int]:
    """An ARM_DETECTORS script, read by its case arms: the same arm takes
    each path."""

    def differ(old_path: str, new_path: str, before: object, after: object, text: str) -> str:
        def shown(found: tuple[int | None, ...], arms: list[CaseArm]) -> str:
            return "; ".join(" | ".join(arms[i].patterns) if i is not None else "no arm" for i in found)

        return f"{detector} takes {old_path} in `{shown(before, case_arms(old))}` but {new_path} in `{shown(after, case_arms(text))}`"

    check = _DetectorCheck(before=lambda path: first_arms(old, path), after=first_arms, differ=differ)
    return _keep_detector(detector, old, new, files, check)


def _unquote(word: str) -> str:
    word = word.strip()
    return word[1:-1] if len(word) >= 2 and word[0] == word[-1] and word[0] in "'\"" else word


def workflow_filters(text: str) -> list[tuple[int, str, tuple[str, ...]]]:
    """Each `paths:` and `paths-ignore:` list of a workflow: its line, from
    0, its key, and its patterns. Raises MoveError on a list it cannot read,
    so a filter it misread never lets a move through."""
    lines = text.split("\n")
    found = []
    for index, line in enumerate(lines):
        match = FILTER_KEY.match(line)
        if match is None:
            continue
        indent, key, rest = len(match.group(1)), match.group(2), match.group(3)
        unreadable = MoveError(f"line {index + 1}: cannot read this {key} filter; write it as a list on one line, or one item a line")
        if rest and not rest.startswith("#"):
            flow = FLOW_LIST.fullmatch(rest)
            if flow is None:
                raise unreadable
            items = [_unquote(item) for item in FLOW_ITEM.findall(flow.group(1))]
        else:
            items = []
            item_indent = None
            for later in lines[index + 1 :]:
                stripped = later.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                later_indent = len(later) - len(later.lstrip())
                # YAML lets a block list start at its key's own indent, so
                # there only a line that is no item ends it.
                if later_indent < indent or (later_indent == indent and not stripped.startswith("-")):
                    break
                item_indent = later_indent if item_indent is None else item_indent
                is_item = stripped == "-" or stripped.startswith("- ")
                value = re.sub(r"(?:^|\s+)#.*$", "", stripped[1:]).strip() if is_item else ""
                # Any other line, such as a flow list, a scalar, or an item
                # whose value goes on below it, is YAML this does not read.
                if later_indent != item_indent or not value:
                    raise unreadable
                items.append(_unquote(value))
            if not items:
                raise unreadable
        found.append((index, key, tuple(items)))
    return found


def _github_glob(pattern: str) -> re.Pattern[str]:
    """GitHub's filter pattern: `*` stays in one folder, `**` crosses them."""
    parts = []
    index = 0
    while index < len(pattern):
        if pattern.startswith("**/", index):
            parts.append("(?:.*/)?")
            index += 3
        elif pattern.startswith("**", index):
            parts.append(".*")
            index += 2
        elif pattern[index] == "*":
            parts.append("[^/]*")
            index += 1
        elif pattern[index] == "?":
            parts.append("[^/]")
            index += 1
        else:
            parts.append(re.escape(pattern[index]))
            index += 1
    return re.compile("".join(parts))


def filter_matches(patterns: tuple[str, ...], path: str) -> bool:
    """Whether a filter list takes `path`; a later `!pattern` takes it out."""
    matched = False
    for pattern in patterns:
        negated = pattern.startswith("!")
        if _github_glob(pattern[1:] if negated else pattern).fullmatch(path):
            matched = not negated
    return matched


def _check_workflow(workflow: str, old: str, new: str, files: dict[str, str]) -> None:
    try:
        old_filters, new_filters = workflow_filters(old), workflow_filters(new)
    except MoveError as error:
        raise MoveError(f"{workflow} {error}") from None
    if len(old_filters) != len(new_filters):
        raise MoveError(f"{workflow}: the rewrite changed its filters")
    for (line, key, old_patterns), (_, _, new_patterns) in zip(old_filters, new_filters):
        for old_path, new_path in files.items():
            before, after = filter_matches(old_patterns, old_path), filter_matches(new_patterns, new_path)
            if before != after:
                takes = "takes" if before else "skips"
                raise MoveError(f"{workflow} line {line + 1}: its {key} filter {takes} {old_path} but not {new_path}: fix the filter by hand")
