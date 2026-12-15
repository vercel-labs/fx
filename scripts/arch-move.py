#!/usr/bin/env python3
"""Moves files in the fx repository and rewrites every place that names them.

    python3 scripts/arch-move.py <map> [--no-zig]

The map holds one move per line, `old -> new`, with paths from the repository
root. A folder ends with `/` on both sides and moves every tracked file in it.
Blank lines and lines that start with `#` are skipped.

The script works out every change before it touches the tree, and changes
nothing when a check fails:

- Zig `@import` and `@embedFile` in code, not in a comment or a string: a
  relative path that names a moved file, or that a moved file holds, is
  written again from the file's new place.
- Every other text in tracked files names paths from the repository root:
  build.zig, the CI path filters, the boundary checks, the count baselines,
  the model drivers, and the docs. Each old path, or a path under an old
  folder, becomes the new one. Files that must stay as they are keep their
  text: the E2E tests and TLA+ models that the arch-v2 rules freeze,
  CHANGELOG.md, whose entries name the paths of their time, and this script's
  own tests, whose fixture paths stand only for themselves. They are listed
  when they name an old path.
- scripts/unit_test_weights.json names unit test groups from src/, each the
  files in it with named tests that fx's test binary runs: a group whose
  moved files all go to one new group is renamed.
- CI runs the same jobs for each moved file as before. Each detector in
  DETECTORS runs on the old path with the old script, and on the new path with
  the new script; in each one of ARM_DETECTORS, the same case arm must take
  both. When a case arm matched the old path by a glob that the new path
  misses, the new path is added to that arm. Every workflow's `paths:` and
  `paths-ignore:` filter must match the new path as it matched the old one.

Two kinds of names are listed for a person to check, not rewritten. Zig
names a symbol after its file's path from src/, such as
`core.app.crash_panic.prepare`, so the quoted ones outside src/ that start
with a moved file's namespace are listed. A Zig import in other text, or in a
Zig comment or string, such as a test fixture's source, is relative to where
the fixture pretends to be, so one whose path ends with a moved file's path
is listed.

Then it moves the files with `git mv`, writes and stages the rewritten files,
runs `zig fmt` on the Zig files it changed, and runs `zig build`. `--no-zig`
skips the last two steps.
"""

from __future__ import annotations

import argparse
import ast
import contextlib
import dataclasses
import fcntl
import fnmatch
import json
import os
import pathlib
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT))

from scripts import child_process, zig_text  # noqa: E402
from scripts.clean_git import clean_git_environment, git_command  # noqa: E402
from scripts.unit_test_shards import group_of, test_names  # noqa: E402
from scripts.zig_imports import display, show_error  # noqa: E402

# The scripts that decide which of CI's jobs a change starts, by its paths.
DETECTORS = ("scripts/detect-ci-need.sh", "scripts/detect-session-compat-need.sh")
# A detector that needs more than a scratch folder holds, such as the macOS
# one, which reads macos.yml and runs scripts/zig_platform_code.py. Its case
# arms are read instead: the same first arm takes the old and the new path.
ARM_DETECTORS = ("scripts/detect-macos-need.sh",)
DETECTOR_HELPER = "scripts/clean-git.sh"
WEIGHTS = "scripts/unit_test_weights.json"
# CHANGELOG.md names the paths of its time. The script's own tests use paths
# such as src/acp/ in fixtures that stand only for themselves, and a move PR
# could not fix them if a rewrite broke them.
KEEP_AS_WRITTEN = ("CHANGELOG.md", "scripts/tests/test_arch_move.py")
# While the arch-v2 runner exists, its list of frozen files is the one list.
# Task 11 of the plan removes it, and then every file is rewritten.
ARCH_V2_RULES = "ci/arch-v2/pr_rules.py"
WORKFLOWS = ".github/workflows/"
SYMLINK_OR_SUBMODULE = ("120000", "160000")
GIT_SECONDS = 120
DETECTOR_SECONDS = 120
ZIG_FMT_SECONDS = 600
# A cold `zig build` of fx takes tens of minutes on a small machine.
ZIG_BUILD_SECONDS = 3 * 3600

MAP_LINE = re.compile(r"(\S+)\s+->\s+(\S+)")
# A new path goes into the detectors' case arms, which bash runs while the
# move is planned, and onto zig's command line, so a map path holds no shell
# or glob syntax, and no segment that reads as an option.
SAFE_SEGMENT = re.compile(r"[A-Za-z0-9_.][A-Za-z0-9_.-]*")
# zig fmt writes a long one over three lines, with a comma after the string.
ZIG_PATH_BUILTIN = re.compile(r'@(import|embedFile)(\s*\(\s*")([^"\\\n]*)("\s*,?\s*\))')
# What Zig source holds that is not code: a comment, a line of a multiline
# string, a character literal, and a string. A builtin's name is code, and
# none of the others starts with `@`.
ZIG_TOKEN = re.compile(r"""//[^\n]*|\\\\[^\n]*|'(?:[^'\\\n]+|\\.)*'|"(?:[^"\\\n]+|\\.)*"|@(?:import|embedFile)(?![A-Za-z0-9_])""")
# A path segment that stands for a folder the path starts from: `.`, `..`, a
# shell variable, or a command's output, as in `$root/src` or `$(pwd)/src`.
ROOT_SEGMENT = re.compile(r"(?:\.\.?|\$\{?\w+\}?|.*\))$")
SEGMENT_BEFORE = re.compile(r"[\w.${}()-]*$")
CASE_START = re.compile(r'^\s*case\s+"\$path"\s+in\s*$')
FILTER_KEY = re.compile(r"^(\s*)(paths|paths-ignore):\s*(.*?)\s*$")
# A flow list on one line, with an optional comment after it.
FLOW_LIST = re.compile(r"""\[((?:[^\]'"]|'[^']*'|"[^"]*")*)\]\s*(?:#.*)?""")
FLOW_ITEM = re.compile(r"""'[^']*'|"[^"]*"|[^,\s][^,]*""")


class MoveError(Exception):
    pass


@dataclasses.dataclass(frozen=True)
class Moves:
    files: dict[str, str]  # each moved file: old path to new path
    names: dict[str, str]  # each map entry without its trailing `/`, for the text rewrite
    folders: frozenset[str]  # the names that were folder entries


@dataclasses.dataclass(frozen=True)
class Plan:
    files: dict[str, str]  # each moved file: old path to new path
    texts: dict[str, str]  # each file whose text changes: new path to new text
    kept: list[str]  # `path:line` where a file kept as written names an old path
    symbols: list[str]  # `path:line` where a quoted Zig namespace of a moved file appears
    imports: list[str]  # `path:line` where text outside Zig source has a Zig import of a moved file
    arms_added: int


def parse_map(text: str) -> list[tuple[str, str]]:
    """The (old, new) pairs of a map. Raises MoveError on a line it cannot
    read, so a typo never moves the wrong file."""
    pairs = []
    for number, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = MAP_LINE.fullmatch(line)
        if match is None:
            raise MoveError(f"map line {number}: write `old -> new`")
        old, new = match.groups()
        for path in (old, new):
            parts = path.removesuffix("/").split("/")
            if path.startswith("/") or any(part in ("", ".", "..") for part in parts):
                raise MoveError(f"map line {number}: {path} must be a plain path from the repository root")
            if not all(SAFE_SEGMENT.fullmatch(part) for part in parts):
                raise MoveError(f"map line {number}: {path} may hold only letters, digits, `_`, `.`, `-` and `/`, and no part may start with `-`")
        if old.endswith("/") != new.endswith("/"):
            raise MoveError(f"map line {number}: a folder ends with / on both sides")
        if old == new:
            raise MoveError(f"map line {number}: {old} moves to itself")
        pairs.append((old, new))
    if not pairs:
        raise MoveError("the map lists no moves")
    return pairs


def expand(pairs: list[tuple[str, str]], tracked: set[str]) -> Moves:
    """Each moved file, from the map's files and folders."""
    files: dict[str, str] = {}
    for old, new in pairs:
        if old.endswith("/"):
            inside = sorted(path for path in tracked if path.startswith(old))
            if not inside:
                raise MoveError(f"{old} holds no tracked file")
            found = [(path, new + path[len(old) :]) for path in inside]
        elif old in tracked:
            found = [(old, new)]
        else:
            raise MoveError(f"{old} is not a tracked file")
        for old_path, new_path in found:
            if not all(SAFE_SEGMENT.fullmatch(part) for part in new_path.split("/")):
                raise MoveError(f"{old_path}: its name may hold only letters, digits, `_`, `.`, `-` and `/`; move it by hand")
            if old_path in (*DETECTORS, *ARM_DETECTORS, DETECTOR_HELPER):
                raise MoveError(f"{old_path}: the move check uses it where it is, so move it by hand")
            if old_path in files:
                raise MoveError(f"{old_path} moves twice")
            files[old_path] = new_path
    targets = list(files.values())
    for new_path in targets:
        if targets.count(new_path) > 1:
            raise MoveError(f"two files move to {new_path}")
        if new_path in tracked:
            raise MoveError(f"{new_path} is a tracked file already")
    return Moves(
        files=files,
        names={old.removesuffix("/"): new.removesuffix("/") for old, new in pairs},
        folders=frozenset(old.removesuffix("/") for old, _ in pairs if old.endswith("/")),
    )


class PathRewriter:
    """Rewrites each path from the repository root that names a moved file or
    a path under a moved folder."""

    def __init__(self, names: dict[str, str], folders: frozenset[str] = frozenset()) -> None:
        self.names = names
        # A top folder's bare name, such as `benchmarks`, is also a word, so
        # it counts as a path only with the `/` after it.
        word_like = {old for old in folders if "/" not in old}
        alternatives = "|".join(re.escape(old) + ("(?=/)" if old in word_like else "") for old in sorted(names, key=len, reverse=True))
        # A name ends where a path cannot go on: `src/a.zig.` at the end of a
        # sentence counts, `src/a.zig.bak` and `src/ab` do not.
        self.pattern = re.compile(rf"(?<![\w.-])(?:{alternatives})(?![\w-]|\.\w)")

    def _from_root(self, text: str, start: int) -> bool:
        """A name after `/` starts at the root only when the segment before
        that `/` stands for a folder: in `tests/x/src/a.zig` it names another
        file."""
        if start == 0 or text[start - 1] != "/":
            return True
        segment = SEGMENT_BEFORE.search(text, max(0, start - 200), start - 1)
        return segment is not None and ROOT_SEGMENT.fullmatch(segment.group(0)) is not None

    def rewrite(self, text: str) -> str:
        def replace(match: re.Match[str]) -> str:
            if not self._from_root(text, match.start()):
                return match.group(0)
            return self.names[match.group(0)]

        return self.pattern.sub(replace, text)

    def mention_lines(self, text: str) -> list[int]:
        lines = []
        for match in self.pattern.finditer(text):
            if self._from_root(text, match.start()):
                lines.append(text.count("\n", 0, match.start()) + 1)
        return sorted(set(lines))


def new_zig_path(builtin: str, arg: str, old_file: str, new_file: str, files: dict[str, str], tracked: set[str]) -> str:
    """The argument of one `@import` or `@embedFile` after the move. A module
    name, or a path that names no tracked file, stays as it is."""
    if builtin == "import" and not (arg.endswith(".zig") or "/" in arg):
        return arg
    target = posixpath.normpath(posixpath.join(posixpath.dirname(old_file), arg))
    if target not in tracked:
        return arg
    new_target = files.get(target, target)
    if new_target == target and new_file == old_file:
        return arg
    relative = posixpath.relpath(new_target, posixpath.dirname(new_file) or ".")
    if arg.startswith("./") and not relative.startswith("../"):
        relative = "./" + relative
    return relative


def zig_path_builtins(text: str) -> tuple[list[re.Match[str]], list[re.Match[str]]]:
    """The `@import` and `@embedFile` calls of Zig source: those in its code,
    and those in its comments and strings, such as a test fixture's source,
    which is relative to where the fixture pretends to be."""
    code_starts = {token.start() for token in ZIG_TOKEN.finditer(text) if token.group(0).startswith("@")}
    code: list[re.Match[str]] = []
    other: list[re.Match[str]] = []
    for match in ZIG_PATH_BUILTIN.finditer(text):
        (code if match.start() in code_starts else other).append(match)
    return code, other


def rewrite_zig(text: str, code: list[re.Match[str]], old_file: str, new_file: str, moves: Moves, tracked: set[str], rewriter: PathRewriter) -> str:
    """A Zig file's text after the move: the import and embed paths in its
    code, `code` from zig_path_builtins, are relative to the file, and the
    rest of its text names paths from the root."""
    parts = []
    last = 0
    for match in code:
        parts.append(rewriter.rewrite(text[last : match.start(3)]))
        parts.append(new_zig_path(match.group(1), match.group(3), old_file, new_file, moves.files, tracked))
        last = match.end(3)
    parts.append(rewriter.rewrite(text[last:]))
    return "".join(parts)


def namespace(path: str) -> str | None:
    """The namespace Zig gives a file of fx's module, rooted at src/."""
    return path[len("src/") : -len(".zig")] if path.startswith("src/") and path.endswith(".zig") else None


def rewrite_weights(text: str, files: dict[str, str], tested: set[str]) -> str:
    """scripts/unit_test_weights.json after the move. A group is the unit
    test files in it, `tested`, the files in src/ with named tests that fx's
    test binary runs, as scripts/unit_test_shards.py counts them. A group
    whose moved files all go to one new group gets that group's name. A group
    that keeps some files keeps its name and seconds."""
    try:
        weights = json.loads(text)
    except json.JSONDecodeError as error:
        raise MoveError(f"{WEIGHTS} is not JSON: {error}") from None
    run_seconds = weights.get("run_seconds", {}) if isinstance(weights, dict) else None
    if not isinstance(run_seconds, dict):
        raise MoveError(f"{WEIGHTS} must hold run_seconds, a map of each group to its seconds")
    members: dict[str, list[str]] = {}
    for path in tested:
        if (name := namespace(path)) is not None:
            members.setdefault(group_of(name), []).append(path)
    renames: dict[str, str] = {}
    for group in run_seconds:
        paths = members.get(group, [])
        if not any(path in files for path in paths):
            continue
        new_groups = {group_of(name) for path in paths if (name := namespace(files.get(path, path))) is not None}
        if group in new_groups:
            continue
        if len(new_groups) != 1:
            raise MoveError(
                f"{WEIGHTS} lists {group}, whose files move to {', '.join(sorted(new_groups)) or 'no group in src/'}: "
                "split its seconds by hand, or measure again with python3 -m scripts.unit_test_shards time"
            )
        (new_group,) = new_groups
        if new_group in run_seconds:
            raise MoveError(f"{WEIGHTS} lists {group}, whose files move to {new_group}, which it lists too: add the seconds by hand")
        if other := next((old for old, new in renames.items() if new == new_group), None):
            raise MoveError(f"{WEIGHTS} lists {other} and {group}, whose files all move to {new_group}: add their seconds by hand")
        renames[group] = new_group
    for old, new in renames.items():
        text = re.sub(rf'(?m)^(\s*)"{re.escape(old)}":', lambda match, new=new: f'{match.group(1)}"{new}":', text)
    return text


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


def add_to_arm(text: str, arm: CaseArm, path: str) -> str:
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
        done = child_process.run(git_command(self.repo, *args), timeout_s=GIT_SECONDS, env=clean_git_environment(**variables), input="", text=True)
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
    arms = case_arms(text)
    blocks = sorted({arm.block for arm in arms})
    return tuple(next((i for i, arm in enumerate(arms) if arm.block == block and arm_matches(arm, path)), None) for block in blocks)


@dataclasses.dataclass(frozen=True)
class DetectorCheck:
    """What a detector does for a change to one path, by its old text and by
    a new one, and how to tell a person they differ."""

    before: Callable[[str], object]  # old path -> what the old text does
    after: Callable[[str, str], object]  # new text, new path -> what it does
    differ: Callable[[str, str, object, object, str], str]  # old path, new path, before, after, new text -> the error


def keep_detector(detector: str, old: str, new: str, files: dict[str, str], check: DetectorCheck) -> tuple[str, int]:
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
                new = add_to_arm(new, new_arms[first], new_path)
                new_arms = case_arms(new)
                added += 1
        after = check.after(new, new_path)
        if after != before:
            raise MoveError(check.differ(old_path, new_path, before, after, new) + ": an earlier case arm takes the new path; fix the arms by hand")
    return new, added


def same_detector_jobs(runner: DetectorRunner, detector: str, old: str, new: str, helpers: tuple[str, str], files: dict[str, str]) -> tuple[str, int]:
    """A DETECTORS script, run on each path: it starts the same jobs."""
    old_helper, new_helper = helpers

    def differ(old_path: str, new_path: str, before: object, after: object, _: str) -> str:
        return f"{detector} starts {sorted(before) or 'no job'} for {old_path} but {sorted(after) or 'no job'} for {new_path}"

    check = DetectorCheck(
        before=lambda path: runner.jobs(detector, old, old_helper, path),
        after=lambda text, path: runner.jobs(detector, text, new_helper, path),
        differ=differ,
    )
    return keep_detector(detector, old, new, files, check)


def same_detector_arms(detector: str, old: str, new: str, files: dict[str, str]) -> tuple[str, int]:
    """An ARM_DETECTORS script, read by its case arms: the same arm takes
    each path."""

    def differ(old_path: str, new_path: str, before: object, after: object, text: str) -> str:
        def shown(found: tuple[int | None, ...], arms: list[CaseArm]) -> str:
            return "; ".join(" | ".join(arms[i].patterns) if i is not None else "no arm" for i in found)

        return f"{detector} takes {old_path} in `{shown(before, case_arms(old))}` but {new_path} in `{shown(after, case_arms(text))}`"

    check = DetectorCheck(before=lambda path: first_arms(old, path), after=first_arms, differ=differ)
    return keep_detector(detector, old, new, files, check)


def unquote(word: str) -> str:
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
        if rest and not rest.startswith("#"):
            flow = FLOW_LIST.fullmatch(rest)
            if flow is None:
                raise MoveError(f"line {index + 1}: cannot read this {key} filter; write it as a list on one line, or one item a line")
            items = [unquote(item) for item in FLOW_ITEM.findall(flow.group(1))]
        else:
            items = []
            for later in lines[index + 1 :]:
                stripped = later.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                # YAML lets a block list start at its key's own indent.
                if len(later) - len(later.lstrip()) < indent or not stripped.startswith("- "):
                    break
                items.append(unquote(re.sub(r"\s+#.*$", "", stripped[2:])))
        found.append((index, key, tuple(items)))
    return found


def github_glob(pattern: str) -> re.Pattern[str]:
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
        if github_glob(pattern[1:] if negated else pattern).fullmatch(path):
            matched = not negated
    return matched


def check_workflow(workflow: str, old: str, new: str, files: dict[str, str]) -> None:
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


def git_text(repo: pathlib.Path, *args: str) -> str:
    done = child_process.run(git_command(repo, *args), timeout_s=GIT_SECONDS, env=clean_git_environment())
    if done.returncode != 0:
        raise MoveError(f"git {args[0]} failed: {done.stderr.decode('utf-8', 'replace').strip()}")
    return done.stdout.decode("utf-8", "surrogateescape")


def tracked_modes(repo: pathlib.Path) -> dict[str, str]:
    """Each tracked file and its mode."""
    modes = {}
    for entry in git_text(repo, "ls-files", "-s", "-z").split("\0"):
        if entry:
            info, path = entry.split("\t", 1)
            modes[path] = info.split(" ", 1)[0]
    return modes


def read_text(path: pathlib.Path) -> str | None:
    """The file's text, or None when it holds binary data. A byte that is not
    UTF-8 is kept as zig_text keeps it, so it writes back the same."""
    data = path.read_bytes()
    return None if b"\0" in data else zig_text.decode(data)


def frozen_patterns(repo: pathlib.Path) -> tuple[str, ...]:
    """The runner's FROZEN_PATHS, read as data, so no code of the repository
    runs here."""
    path = repo / ARCH_V2_RULES
    if not path.is_file():
        return ()
    try:
        for node in ast.parse(path.read_text(encoding="utf-8")).body:
            if isinstance(node, ast.Assign) and [getattr(target, "id", None) for target in node.targets] == ["FROZEN_PATHS"]:
                patterns = ast.literal_eval(node.value)
                if not isinstance(patterns, tuple) or not all(isinstance(pattern, str) for pattern in patterns):
                    raise MoveError(f"{ARCH_V2_RULES}: FROZEN_PATHS is not a tuple of strings")
                return patterns
    except (UnicodeDecodeError, SyntaxError, ValueError) as error:
        raise MoveError(f"{ARCH_V2_RULES} cannot be read: {error}") from None
    raise MoveError(f"{ARCH_V2_RULES} has no FROZEN_PATHS")


def symbol_pattern(moves: Moves) -> re.Pattern[str] | None:
    """A quoted Zig namespace of a moved file or folder in src/, followed by
    `.` and a name."""
    spaces = {name.replace("/", ".") for path in moves.files if (name := namespace(path)) is not None}
    spaces |= {old[len("src/") :].replace("/", ".") for old in moves.names if old.startswith("src/") and not old.endswith(".zig")}
    if not spaces:
        return None
    alternatives = "|".join(re.escape(space) for space in sorted(spaces, key=len, reverse=True))
    return re.compile(rf"""["'`](?:{alternatives})\.\w""")


def make_plan(repo: pathlib.Path, pairs: list[tuple[str, str]]) -> Plan:
    """Every change the move makes, worked out before the tree changes."""
    modes = tracked_modes(repo)
    tracked = set(modes)
    moves = expand(pairs, tracked)
    targets = set(moves.files.values())
    for new_path in sorted(targets):
        parts = new_path.split("/")
        for end in range(1, len(parts)):
            folder = "/".join(parts[:end])
            # git mv refuses a path beyond a symlink, even one to a folder.
            if (repo / folder).is_symlink():
                raise MoveError(f"{new_path}: its folder {folder} is a symlink")
            if folder in tracked or folder in targets or (os.path.lexists(repo / folder) and not (repo / folder).is_dir()):
                raise MoveError(f"{new_path}: its folder {folder} is a file")
        # lexists, since git mv refuses to write over a broken symlink too.
        if os.path.lexists(repo / new_path):
            raise MoveError(f"{new_path} exists already")
    rewriter = PathRewriter(moves.names, moves.folders)
    # Each tail of a moved file's path, such as `regex/regex.zig`: a Zig
    # import in other text, as in a test fixture, names a file from where the
    # fixture pretends to be, so it is listed, not rewritten.
    tails = {old.split("/", end)[-1] for old in moves.files for end in range(old.count("/") + 1)}
    frozen = frozen_patterns(repo)
    symbols_re = symbol_pattern(moves)
    olds: dict[str, str] = {}
    texts: dict[str, str] = {}
    kept: list[str] = []
    symbols: list[str] = []
    imports: list[str] = []
    for old_path in sorted(tracked):
        if modes[old_path] in SYMLINK_OR_SUBMODULE:
            continue
        text = read_text(repo / old_path)
        if text is None:
            continue
        olds[old_path] = text
        new_path = moves.files.get(old_path, old_path)
        if symbols_re is not None and not old_path.startswith("src/"):
            symbols += [f"{new_path}:{text.count(chr(10), 0, m.start()) + 1}" for m in symbols_re.finditer(text)]
        if old_path.endswith(".zig"):
            code, outside_code = zig_path_builtins(text)
        else:
            code, outside_code = [], list(ZIG_PATH_BUILTIN.finditer(text))
        for match in outside_code:
            tail = "/".join(part for part in match.group(3).split("/") if part not in (".", ".."))
            if tail in tails:
                imports.append(f"{new_path}:{text.count(chr(10), 0, match.start()) + 1}")
        if old_path in KEEP_AS_WRITTEN or any(fnmatch.fnmatchcase(old_path, pattern) for pattern in frozen):
            kept += [f"{old_path}:{line}" for line in rewriter.mention_lines(text)]
            continue
        if old_path.endswith(".zig"):
            new = rewrite_zig(text, code, old_path, new_path, moves, tracked, rewriter)
        else:
            new = rewriter.rewrite(text)
        if new != text:
            texts[new_path] = new

    def now(path: str) -> str:
        return texts.get(moves.files.get(path, path), olds.get(path, ""))

    if WEIGHTS in olds:
        tested_names = set(test_names(repo / "src"))
        tested = {path for path in tracked if namespace(path) in tested_names}
        weights = rewrite_weights(now(WEIGHTS), moves.files, tested)
        if weights != olds[WEIGHTS]:
            texts[moves.files.get(WEIGHTS, WEIGHTS)] = weights

    arms_added = 0
    if any(detector in olds for detector in DETECTORS):
        with tempfile.TemporaryDirectory(prefix="arch-move-") as folder:
            runner = DetectorRunner(pathlib.Path(folder))
            helpers = (olds.get(DETECTOR_HELPER, ""), now(DETECTOR_HELPER))
            for detector in DETECTORS:
                if detector in olds:
                    new, added = same_detector_jobs(runner, detector, olds[detector], now(detector), helpers, moves.files)
                    arms_added += added
                    if new != olds[detector]:
                        texts[moves.files.get(detector, detector)] = new
    for detector in ARM_DETECTORS:
        if detector in olds:
            new, added = same_detector_arms(detector, olds[detector], now(detector), moves.files)
            arms_added += added
            if new != olds[detector]:
                texts[detector] = new
    for workflow in sorted(path for path in olds if path.startswith(WORKFLOWS) and path.endswith((".yml", ".yaml"))):
        check_workflow(workflow, olds[workflow], now(workflow), moves.files)
    return Plan(files=moves.files, texts=texts, kept=kept, symbols=symbols, imports=imports, arms_added=arms_added)


def run(argv: list[str], repo: pathlib.Path, what: str, timeout_s: float) -> None:
    """Runs `argv` with its output on the terminal."""
    done = child_process.run(argv, timeout_s=timeout_s, cwd=repo, stdout=None, stderr=None)
    if done.returncode != 0:
        raise MoveError(f"{what} failed with exit status {done.returncode}; the moves stay staged, so `git status` shows them")


def apply(repo: pathlib.Path, plan: Plan, zig: str | None) -> None:
    for old_path, new_path in plan.files.items():
        (repo / new_path).parent.mkdir(parents=True, exist_ok=True)
        git_text(repo, "mv", "--", old_path, new_path)
    for path, text in plan.texts.items():
        (repo / path).write_bytes(text.encode("utf-8", "surrogateescape"))
    for old_path in plan.files:
        folder = (repo / old_path).parent
        while folder != repo and folder.is_dir() and not any(folder.iterdir()):
            folder.rmdir()
            folder = folder.parent
    changed_zig = sorted(path for path in plan.texts if path.endswith(".zig"))
    if zig is not None and changed_zig:
        run([zig, "fmt", *changed_zig], repo, "zig fmt", ZIG_FMT_SECONDS)
    if plan.texts:
        git_text(repo, "add", "--", *sorted(plan.texts))
    if zig is not None:
        run([zig, "build"], repo, "zig build", ZIG_BUILD_SECONDS)


@contextlib.contextmanager
def move_lock(repo: pathlib.Path):
    """Holds this tree's move lock for the block, so two runs never write the
    same files. The system lets it go when the process ends, however it ends."""
    git_dir = pathlib.Path(git_text(repo, "rev-parse", "--absolute-git-dir").strip())
    with open(git_dir / "arch-move.lock", "w", encoding="utf-8") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise MoveError("another arch-move run holds this tree; wait for it to end") from None
        yield


def report(plan: Plan) -> str:
    count = len(plan.files)
    moved_rewritten = len(set(plan.texts) & set(plan.files.values()))
    others = len(plan.texts) - moved_rewritten
    lines = [
        f"moved {count} file{'s' * (count != 1)} ({moved_rewritten} with new paths in it), rewrote {others} other file{'s' * (others != 1)}",
        f"CI starts the same jobs for each moved file; {plan.arms_added} case arm{'s' * (plan.arms_added != 1)} got a new path",
    ]
    # Each `path:line` names a tracked file, which is outside text.
    if plan.kept:
        lines.append("kept as written, though it names an old path:")
        lines += [f"  {display(where)}" for where in plan.kept]
    if plan.imports:
        lines.append("names a moved file in a Zig import outside Zig source; check it by hand:")
        lines += [f"  {display(where)}" for where in plan.imports]
    if plan.symbols:
        lines.append("names a moved file's Zig namespace; check it by hand:")
        lines += [f"  {display(where)}" for where in plan.symbols]
    return "\n".join(lines)


def read_map(path: pathlib.Path) -> str:
    try:
        return path.read_bytes().decode("utf-8")
    except UnicodeDecodeError as error:
        raise MoveError(f"{path} is not UTF-8: {error}") from None


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("map", help="the file that lists `old -> new`, one move per line")
    parser.add_argument("--no-zig", action="store_true", help="skip zig fmt and zig build")
    parser.add_argument("--zig", default="zig", help="the zig to run")
    parser.add_argument("--repo", default=str(REPO_ROOT), help="the repository to change")
    args = parser.parse_args(argv)
    repo = pathlib.Path(args.repo).resolve()
    try:
        # apply runs zig after the tree changed, so a zig that cannot run stops the move first.
        if not args.no_zig and shutil.which(args.zig) is None:
            raise MoveError(f"cannot run {args.zig}: name a zig with --zig, or pass --no-zig")
        with move_lock(repo):
            if git_text(repo, "status", "--porcelain", "--untracked-files=no").strip():
                raise MoveError("the tree has changes: commit or stash them first, so the move is the only change")
            pairs = parse_map(read_map(pathlib.Path(args.map)))
            plan = make_plan(repo, pairs)
            apply(repo, plan, None if args.no_zig else args.zig)
    except (MoveError, OSError, subprocess.TimeoutExpired) as error:
        show_error("arch-move", error)
        return 1
    print(report(plan))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
