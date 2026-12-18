"""Checks an `architecture` pull request: its text, its diff against its kind,
and that it leaves today's E2E tests and TLA+ models as they are."""

from __future__ import annotations

import collections
import dataclasses
import fnmatch
import importlib.util
import re
import subprocess
import pathlib
import sys
import tempfile
from collections.abc import Callable, Iterator

from scripts.arch_move_ci import ARM_DETECTORS, CHECK_FILES, DETECTORS, CaseArm, MoveError, arm_matches, case_arms, first_arms_in, is_safe_path
from scripts.unit_test_shards import group_of, test_names

TICKET = re.compile(r"FXC-[0-9]+")

# The fx-architect v2 rules allow one kind for each pull request. A docs
# ticket needs no check file, so it is a kind of its own.
KINDS = ("guard", "new code", "in-place change", "flag", "move", "delete", "docs")

PRODUCT_PATHS = ("src/*", "sdk/*", "build.zig", "build.zig.zon")
FROZEN_PATHS = ("tests/e2e/*.test.ts", "tests/tla/*.tla", "tests/tla/*.cfg")

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def _load_arch_move():
    """scripts/arch-move.py, loaded from its file next to this one: the move
    rule takes the move script's own rewrites, so the two cannot differ. In
    CI both are the base commit's, so a pull request cannot change either."""
    name = "arch_v2_arch_move"
    spec = importlib.util.spec_from_file_location(name, REPO_ROOT / "scripts" / "arch-move.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    # dataclasses looks the module up by name.
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


arch_move = _load_arch_move()

# A move may change a line only to rewrite a path in it. A path has no space.
# A quoted path names a file (it ends in an extension) or has a slash; a bare
# path has a slash. With a slash, it also ends in an extension, `/` or `*`, or
# starts at `./`, `../`, or a top folder of the repository.
QUOTED_WORD = re.compile(r"""(["'])([^"'\s]*)\1""")
# Whole runs only, so the scan never backtracks: each run is one word.
BARE_WORD = re.compile(r"[\w.*/-]+")
FILE_END = re.compile(r"\.[A-Za-z][A-Za-z0-9]*$")
TOP_FOLDERS = ("src", "sdk", "tests", "scripts", "ci", "docs", "benchmarks", ".github")
# And each changed line must be the line as scripts/arch-move.py writes it
# for the PR's renames, from the line in the merge base:
# - A path from the repository root that names a renamed file becomes its new
#   path. One that names a folder whose tracked files all moved to one new
#   folder may become that folder's new path, or stay, since the move map may
#   name the folder (`old/ -> new/`) or each file in it.
# - A Zig `@import` or `@embedFile` path is written again from the file's new
#   place, so it names the same file.
# - In the CI change detectors, the first case arm that took a moved file
#   gets ` | <new path>` before its `)` when its glob misses the new path, so
#   CI starts the same jobs for it (scripts/arch_move_ci.py).
# - In the unit test weights, a group whose tested files all move to one new
#   group gets that group's name, and its seconds stay as they are. As
#   before, only while the weights file stays where it is.
ARM_FILES = (*DETECTORS, *ARM_DETECTORS)
# A case arm's last line: its patterns, then `)` and what follows it, as
# scripts/arch_move_ci.py finds the `)` it adds paths before.
ARM_END = re.compile(r"(.*)\)(\s*)")
HUNK_START = re.compile(r"^@@ -([0-9]+)")
# The patch header of an edited submodule, mode 160000 (a gitlink).
SUBMODULE_INDEX = re.compile(r"index [0-9a-f]+\.\.[0-9a-f]+ 160000")
GROUP_FILES = (arch_move.WEIGHTS,)
GROUP_LINE = re.compile(r'^(\s*)"(\w+(?:/\w+)*)"(:\s*[0-9.]+,?)$')
# Stands in for a rewritten path in the move script's output. The move
# script reads a file that holds one as binary and leaves it as it is, and so
# does the rule.
MARK = "\0"


@dataclasses.dataclass(frozen=True)
class FileChange:
    status: str  # A, D, M, or R
    old_path: str
    new_path: str
    added: tuple[str, ...]
    removed: tuple[str, ...]
    opaque: bool = False  # a binary or file mode change: it has no lines to judge
    hunks: tuple[tuple[tuple[str, ...], tuple[str, ...]], ...] = ()  # (removed, added) for each hunk
    hunk_starts: tuple[int, ...] = ()  # the old line, from 1, of each hunk's first removed line
    old_text: str = ""  # the text in the merge base, read for an edited or renamed file with changed lines
    new_text: str = ""  # the text after the change, read for a CI change detector only


@dataclasses.dataclass(frozen=True)
class BaseTree:
    """What the move rule reads from a PR's merge base, the tree that
    scripts/arch-move.py would have moved files in."""

    modes: dict[str, str]  # each tracked path and its git mode
    # Each file in src/ with named tests in fx's test binary, as
    # scripts/unit_test_shards.py finds them; read only when the PR changes
    # the unit test weights.
    tested: frozenset[str] = frozenset()


def field_values(body: str, field: str) -> list[str]:
    """The filled values of every `<field>:` line that starts a line of the PR
    text."""
    lines = body.replace("\r\n", "\n").replace("\r", "\n").split("\n")
    found = [line[len(field) + 1 :].strip() for line in lines if line.startswith(f"{field}:")]
    return [value for value in found if value]


def text_problems(body: str) -> tuple[str | None, list[str]]:
    """The kind the PR text names, and what is wrong with its three lines.
    Each line must appear exactly once, at the start of a line."""
    problems = []
    values = {}
    for field in ("Ticket", "Kind", "Size"):
        found = field_values(body, field)
        if len(found) != 1:
            problems.append(f"the PR text needs exactly one filled `{field}:` line, found {len(found)}")
        else:
            values[field] = found[0]
    if "Ticket" in values and TICKET.fullmatch(values["Ticket"]) is None:
        problems.append(f"`Ticket: {values['Ticket']}` is not `FXC-<n>`")
    kind = values.get("Kind", "").lower() or None
    if kind is not None and kind not in KINDS:
        problems.append(f"`Kind: {kind}` is not one of: {', '.join(KINDS)}")
        kind = None
    return kind, problems


def matches(path: str, patterns: tuple[str, ...]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def frozen_problems(changes: list[FileChange]) -> list[str]:
    """Existing E2E tests and TLA+ models must stay as they are; new ones are
    fine."""
    return [
        f"{change.old_path}: an existing E2E test or TLA+ model was changed"
        for change in changes
        if change.status != "A" and matches(change.old_path, FROZEN_PATHS)
    ]


def is_path(word: str, quoted: bool) -> bool:
    if "/" not in word:
        return quoted and FILE_END.search(word) is not None
    return (
        FILE_END.search(word) is not None
        or word.endswith(("/", "*"))
        or word.startswith(("./", "../"))
        or word.split("/", 1)[0] in TOP_FOLDERS
    )


def without_paths(line: str) -> str:
    line = QUOTED_WORD.sub(lambda m: '"<path>"' if is_path(m.group(2), True) else m.group(0), line)
    return BARE_WORD.sub(lambda m: "<path>" if is_path(m.group(0), False) else m.group(0), line).rstrip()


def _same_but_paths(removed: str, added: str) -> bool:
    return without_paths(removed) == without_paths(added)


def module_imports(names: tuple[str, ...]) -> re.Pattern[str] | None:
    """An import of a named module by its name, with the name of a file
    in its door after it, as scripts/arch-move.py writes an import of a file
    moved into the module's folder."""
    if not names:
        return None
    return re.compile(rf'@import\("(?:{"|".join(re.escape(name) for name in names)})"\)(?:\.[A-Za-z_][A-Za-z0-9_]*)?')


def _same_but_import_paths(removed: str, added: str, modules: re.Pattern[str] | None) -> bool:
    """_same_but_paths, where an import of a named module by its name counts
    as a path too."""
    if modules is None:
        return _same_but_paths(removed, added)
    return _same_but_paths(*(modules.sub('@import("<path>")', line) for line in (removed, added)))


def _new_lines(old_lines: list[str], change: FileChange) -> list[str] | None:
    """The lines of the file after the change, from its lines in the merge
    base and its -U0 hunks, or None when the hunks do not fit those lines. A
    hunk that removes no line adds its lines after the line it names."""
    lines: list[str] = []
    done = 0
    for start, (removed, added) in zip(change.hunk_starts, change.hunks):
        at = start - 1 if removed else start
        if at < done or old_lines[at : at + len(removed)] != list(removed):
            return None
        lines += old_lines[done:at] + list(added)
        done = at + len(removed)
    return lines + old_lines[done:]


# One part of a line as the move script may write it: text it writes, or a
# folder path it writes as it was or as the folder's new path.
LinePart = str | tuple[str, str]


def _parents(path: str) -> Iterator[str]:
    parts = path.split("/")
    return ("/".join(parts[:end]) for end in range(1, len(parts)))


def _whole_folders(files: dict[str, str], modes: dict[str, str]) -> dict[str, str]:
    """Each folder whose tracked files all move in `files`, each keeping its
    place in the folder, to one new folder, so the move map may name it as
    `old/ -> new/`: the old folder to the new one, both without the `/`."""
    tracked_in = collections.Counter(folder for path in modes for folder in _parents(path))
    moved_in: collections.Counter[str] = collections.Counter()
    target: dict[str, str | None] = {}
    for old, new in files.items():
        for folder in _parents(old):
            rest = old[len(folder) :]
            to = new[: -len(rest)] if new.endswith(rest) and len(new) > len(rest) else None
            if target.setdefault(folder, to) != to:
                target[folder] = None
            moved_in[folder] += 1
    return {folder: to for folder, to in target.items() if to is not None and to != folder and moved_in[folder] == tracked_in[folder]}


def line_allows(parts: list[LinePart], line: str) -> bool:
    """`line` is one way to write `parts`. Each place it can be at is a
    position in `line`, so the walk takes at most the parts times the
    line's length."""
    ends = {0}
    for part in parts:
        options = (part,) if isinstance(part, str) else part
        ends = {end + len(option) for end in ends for option in options if line.startswith(option, end)}
        if not ends:
            return False
    return len(line) in ends


@dataclasses.dataclass(frozen=True)
class ArmAddition:
    paths: frozenset[str]  # the new paths the move script may add to the arm
    arm: CaseArm  # the arm in the detector's new text


def _arm_additions(old_text: str, new_text: str, moved: dict[str, str]) -> dict[int, ArmAddition]:
    """For each line, from 0, of a detector's old text that ends a case arm's
    patterns, what scripts/arch-move.py may add to it: the new paths of the
    moved files that the arm took first in its `case` block. Any other line,
    such as a pipe stage in `$(cat a/b.txt | scripts/f.sh)`, gets none, and
    so does a detector whose arms the move script cannot read, or whose
    arms changed in number, or a new path with shell or glob syntax, all of
    which the move script refuses."""
    try:
        old_arms, new_arms = case_arms(old_text), case_arms(new_text)
    except MoveError:
        return {}
    if len(old_arms) != len(new_arms):
        return {}
    found: dict[int, set[str]] = {}
    for old, new in moved.items():
        if not is_safe_path(new):
            continue
        for first in first_arms_in(old_arms, old):
            if first is not None:
                found.setdefault(first, set()).add(new)
    return {old_arms[i].last_line: ArmAddition(frozenset(paths), new_arms[i]) for i, paths in found.items()}


def same_but_arm_paths(removed: str, added: str, addition: ArmAddition | None, allows: Callable[[str], bool]) -> bool:
    """`added` is a way the move script writes `removed`, as `allows` judges
    it, or one with ` | <path>` alternatives at the end of a case arm's
    patterns as the move script adds them: each one of `addition.paths`, at
    most once, and only when the arm's other patterns miss it. The removed
    line keeps all its patterns, so a move cannot drop one, and keeps what
    follows its `)`, as the move script does."""
    if allows(added):
        return True
    end = ARM_END.fullmatch(added)
    if addition is None or end is None:
        return False
    patterns, after = end.groups()
    count = patterns.count(" | ") - removed.count(" | ")
    if count < 1:
        return False
    parts = patterns.split(" | ")
    paths = parts[-count:]
    if len(set(paths)) != count or not set(paths) <= addition.paths:
        return False
    others = CaseArm(addition.arm.block, addition.arm.last_line, addition.arm.patterns[:-count])
    if any(arm_matches(others, path) for path in paths):
        return False
    return allows(" | ".join(parts[:-count]) + ")" + after)


def _same_but_group(removed: str, added: str, renames: frozenset[tuple[str, str]]) -> bool:
    """`added` is `removed` with only its paths changed, or with its unit test
    group renamed as a moved file's group changed."""
    if _same_but_paths(removed, added):
        return True
    old, new = GROUP_LINE.fullmatch(removed), GROUP_LINE.fullmatch(added)
    return (
        old is not None
        and new is not None
        and (old.group(1), old.group(3)) == (new.group(1), new.group(3))
        and (old.group(2), new.group(2)) in renames
    )


def _group_renames(moved: dict[str, str]) -> frozenset[tuple[str, str]]:
    """Each (old group, new group) of a moved Zig file in src/, as
    scripts/unit_test_shards.py names groups."""
    renames = set()
    for old, new in moved.items():
        if all(path.startswith("src/") and path.endswith(".zig") for path in (old, new)):
            renames.add((group_of(old[len("src/") : -len(".zig")]), group_of(new[len("src/") : -len(".zig")])))
    return frozenset(renames)


class MoveRule:
    """The lines scripts/arch-move.py writes for a PR's renames, worked out
    from the merge base with the move script's own rewrites."""

    def __init__(self, tree: BaseTree, renamed: dict[str, str]) -> None:
        self.tree = tree
        self.renamed = renamed
        self.tracked = set(tree.modes)
        # The move script moves no other file: it refuses a path with shell or
        # glob syntax, and a file the move check runs.
        self.files = {old: new for old, new in renamed.items() if is_safe_path(old) and is_safe_path(new) and old not in CHECK_FILES}
        self.folders = _whole_folders(self.files, tree.modes)
        self.names = {**self.files, **self.folders}
        self.entries = sorted(self.names)
        # The move script's rewriter with a mark for each name in place of
        # its new path, so its output shows where each path was rewritten.
        marks = {old: f"{MARK}{n}{MARK}" for n, old in enumerate(self.entries)}
        folders = frozenset(self.folders)
        self.rewriter = arch_move.PathRewriter(marks, folders) if marks else None
        modules = arch_move.named_modules(self.tracked)
        self.moves = arch_move.Moves(files=self.files, names=marks, folders=folders, modules=modules)
        self.module_imports = module_imports(tuple(module.name for module in modules))

    def _written(self, change: FileChange) -> tuple[str, str] | None:
        """The file's text with the lines the move script adds or drops, and
        that text as the move script writes it, with a mark for each
        rewritten path. None for a file that the move script keeps as it
        is: a symlink, a submodule, a binary file (one with a NUL byte, which
        git may show as text), a frozen file, a file it keeps as written,
        and a file whose rename it refuses, since it then writes nothing; and
        for a Zig file whose import the move script cannot write, since it
        then stops the move."""
        text = change.old_text
        if (
            self.rewriter is None
            or (change.old_path != change.new_path and change.old_path not in self.files)
            or MARK in text
            or self.tree.modes.get(change.old_path) in arch_move.SYMLINK_OR_SUBMODULE
            or change.old_path in arch_move.KEEP_AS_WRITTEN
            or matches(change.old_path, FROZEN_PATHS)
        ):
            return None
        if change.old_path.endswith(".zig"):
            try:
                return arch_move.rewrite_zig_file(text, change.old_path, change.new_path, self.moves, self.tracked, self.rewriter)
            except MoveError:
                return None
        return text, self.rewriter.rewrite(text)

    def _line_parts(self, written: str) -> list[list[LinePart]]:
        """The parts of each line, from 0, of the file as the move script
        writes it (_written). A renamed file's path is always rewritten; a
        whole folder's path may stay, when the map names each file in it."""
        lines: list[list[LinePart]] = [[]]
        for n, piece in enumerate(written.split(MARK)):
            if n % 2:
                old = self.entries[int(piece)]
                lines[-1].append(self.names[old] if old in self.files else (old, self.names[old]))
                continue
            first, *rest = piece.split("\n")
            lines[-1].append(first)
            lines += [[line] for line in rest]
        return lines

    def _weights_lines(self, text: str) -> list[str] | None:
        """The unit test weights as the move script renames their groups, or
        None when it refuses to."""
        try:
            return arch_move.rewrite_weights(text, self.files, set(self.tree.tested)).split("\n")
        except MoveError:
            return None

    def only_paths_changed(self, change: FileChange) -> bool:
        """In each hunk, the removed lines come back as its added lines, in
        the same order, as scripts/arch-move.py writes them. A line that
        moves elsewhere is a removal in one hunk and an addition in another,
        so it fails. A binary or mode change has no lines, so it fails too.
        Each line must also keep all but its paths, as before the move
        script's own lines were checked, so the rule only became stricter."""
        if change.opaque or len(change.hunk_starts) != len(change.hunks):
            return False
        replay = self._written(change)
        if replay is None:
            # The move script keeps the file as it is: it adds no case arm
            # path and renames no unit test group in it either.
            return not change.hunks
        edited, written = replay
        old_lines = change.old_text.split("\n")
        parts = self._line_parts(written)

        def allows(line: int, removed: str, added: str) -> bool:
            return _same_but_import_paths(removed, added, self.module_imports) and line_allows(parts[line], added)

        if edited != change.old_text:
            # The move script added or dropped lines (arch_move.zig_structure),
            # so the file after the change must be those lines, each line as
            # the move script writes it.
            new_lines = _new_lines(old_lines, change)
            edited_lines = edited.split("\n")
            if new_lines is None or len(new_lines) != len(edited_lines):
                return False
            return all(before == after or allows(line, before, after) for line, (before, after) in enumerate(zip(edited_lines, new_lines)))

        # The move script adds case arm paths only to a detector at its own
        # path, as it does with unit test groups.
        if change.old_path in ARM_FILES and change.new_path in ARM_FILES:
            additions = _arm_additions(change.old_text, change.new_text, self.files)

            def same(line: int, removed: str, added: str) -> bool:
                return same_but_arm_paths(removed, added, additions.get(line), lambda text: allows(line, removed, text))

        elif change.old_path in GROUP_FILES and change.new_path in GROUP_FILES:
            weights = self._weights_lines(change.old_text)
            renames = _group_renames(self.renamed)

            def same(line: int, removed: str, added: str) -> bool:
                if not _same_but_group(removed, added, renames):
                    return False
                renamed = weights is not None and line < len(weights) and weights[line] != removed and weights[line] == added
                return renamed or allows(line, removed, added)

        else:

            def same(line: int, removed: str, added: str) -> bool:
                return allows(line, removed, added)

        for start, (removed, added) in zip(change.hunk_starts, change.hunks):
            if len(removed) != len(added):
                return False
            for line, (old, new) in enumerate(zip(removed, added), start - 1):
                # The patch and the merge base's text are the same file.
                if not (0 <= line < len(old_lines) and old_lines[line] == old and same(line, old, new)):
                    return False
        return True


def kind_problems(kind: str, changes: list[FileChange], tree: BaseTree | None = None) -> list[str]:
    """Every way the diff does more than its kind allows. A move needs the
    merge base's `tree` (read_base_tree)."""
    added = [c for c in changes if c.status == "A"]
    deleted = [c for c in changes if c.status == "D"]
    renamed = [c for c in changes if c.status == "R"]
    if not changes:
        return ["the PR changes no files"]
    problems = []

    def refuse(found: list[FileChange], what: str) -> None:
        problems.extend(f"{c.new_path}: a {kind} PR {what}" for c in found)

    if kind == "guard":
        refuse([c for c in changes if matches(c.old_path, PRODUCT_PATHS) or matches(c.new_path, PRODUCT_PATHS)], "changes no product code")
    elif kind == "new code":
        refuse(deleted, "deletes no file")
        refuse(renamed, "moves no file")
        refuse([c for c in changes if c.status == "M" and (c.removed or c.opaque)], "only adds lines to existing files")
    elif kind in ("in-place change", "flag"):
        refuse(deleted, "deletes no file")
        refuse(renamed, "moves no file")
    elif kind == "move":
        refuse(added, "adds no file")
        refuse(deleted, "deletes no file")
        if tree is None:
            raise ValueError("a move PR is judged against its merge base: pass read_base_tree()")
        rule = MoveRule(tree, {c.old_path: c.new_path for c in renamed})
        refuse([c for c in changes if c.status in ("R", "M") and not rule.only_paths_changed(c)], "changes only path lines")
    elif kind == "delete":
        refuse(added, "adds no file")
        refuse(renamed, "moves no file")
        refuse([c for c in changes if c.status == "M" and c.opaque], "changes no binary content or file mode")
        added_lines = sum(len(c.added) for c in changes)
        removed_lines = sum(len(c.removed) for c in changes)
        # A binary or empty file has no lines, so deleting only such files
        # removes 0 lines: it passes while the PR adds none.
        if added_lines >= removed_lines and not (deleted and added_lines == 0):
            problems.append(f"a delete PR removes more lines than it adds ({added_lines} added, {removed_lines} removed)")
    elif kind == "docs":
        refuse([c for c in changes if not (c.old_path.endswith(".md") and c.new_path.endswith(".md"))], "changes only Markdown files")
    return problems


def diff_changes(repo: pathlib.Path, base: str, head: str) -> list[FileChange]:
    """The pull request's own changes: from the merge base of `base` and
    `head` to `head`, with renames found. The paths come from `--name-status
    -z`, which never quotes a name; the lines come from the patch, which lists
    the files in the same order. git lists a type change, such as a file that
    became a symlink, once by name but writes it as two patches, the old file
    deleted and the new one added, so it takes both. `-l0` lifts the limit on
    rename detection, so a large move is still a move. `--submodule=short`
    writes an edited submodule as the patch that changed_lines reads, whatever
    `diff.submodule` a git config sets."""
    common = ["--no-color", "--no-ext-diff", "-M", "-l0", "--end-of-options", f"{base}...{head}"]
    names = git(repo, "diff", "--name-status", "-z", *common)
    patch = git(repo, "diff", "-U0", "--submodule=short", "--src-prefix=a/", "--dst-prefix=b/", *common)
    entries = parse_name_status(names)
    blocks = [block for block in re.split(r"(?m)^(?=diff --git )", patch) if block.startswith("diff --git ")]
    wanted = sum(2 if status == "T" else 1 for status, _, _ in entries)
    if wanted != len(blocks):
        raise RuntimeError(f"git listed {len(entries)} changed files ({wanted} patches) but wrote {len(blocks)} patches")
    patches = iter(blocks)
    changes = []
    for status, old, new in entries:
        if status == "T":
            first, second = changed_lines(next(patches)), changed_lines(next(patches))
            added, removed = first[0] + second[0], first[1] + second[1]
            changes.append(FileChange("M", old, new, added, removed, True, ((removed, added),), (1,)))
        else:
            changes.append(FileChange(status, old, new, *changed_lines(next(patches))))
    # A move's changed lines are judged against the whole text in the merge
    # base, as the move script rewrites it. The case arms of a changed
    # detector are also read from its new text, which holds the arm's
    # patterns after the move.
    edited = [i for i, c in enumerate(changes) if c.status in ("M", "R") and c.hunks and not c.opaque]
    if edited:
        fork = merge_base(repo, base, head)
        for i in edited:
            change = changes[i]
            changes[i] = dataclasses.replace(
                change,
                old_text=git(repo, "show", "--end-of-options", f"{fork}:{change.old_path}"),
                new_text=git(repo, "show", "--end-of-options", f"{head}:{change.new_path}") if change.new_path in ARM_FILES else "",
            )
    return changes


def merge_base(repo: pathlib.Path, base: str, head: str) -> str:
    return git(repo, "merge-base", "--end-of-options", base, head).strip()


def read_base_tree(repo: pathlib.Path, base: str, head: str, changes: list[FileChange]) -> BaseTree:
    """What the move rule reads from the merge base of `base` and `head`:
    each tracked path and its mode, as `git ls-files -s` lists them for the
    move script, and, when the PR changes the unit test weights, the files
    with named tests, as the move script reads them from src/."""
    fork = merge_base(repo, base, head)
    modes = {}
    for entry in git(repo, "ls-tree", "-r", "-z", "--full-tree", "--end-of-options", fork).split("\0"):
        if entry:
            info, path = entry.split("\t", 1)
            modes[path] = info.split(" ", 1)[0]
    if not any(c.old_path in GROUP_FILES and c.new_path in GROUP_FILES and c.hunks for c in changes) or not any(path.startswith("src/") for path in modes):
        return BaseTree(modes)
    with tempfile.TemporaryDirectory(prefix="arch-v2-") as folder:
        archive = subprocess.run(["git", "archive", "--format=tar", fork, "src"], cwd=repo, check=True, capture_output=True).stdout
        subprocess.run(["tar", "-x", "-C", folder], input=archive, check=True, capture_output=True)
        names = set(test_names(pathlib.Path(folder) / "src"))
    return BaseTree(modes, frozenset(path for path in modes if arch_move.namespace(path) in names))


def git(repo: pathlib.Path, *args: str) -> str:
    done = subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True)
    return done.stdout.decode("utf-8", "surrogateescape")


def parse_name_status(text: str) -> list[tuple[str, str, str]]:
    """(status, old path, new path) for each entry. A type change keeps its
    `T`, since it has two patches, and other edits are `M`; a copy counts as a
    new file."""
    fields = text.split("\0")
    entries = []
    i = 0
    while i < len(fields) and fields[i]:
        letter = fields[i][0]
        if letter in "RC":
            old, new = fields[i + 1], fields[i + 2]
            entries.append(("R", old, new) if letter == "R" else ("A", new, new))
            i += 3
        else:
            path = fields[i + 1]
            entries.append((letter if letter in "ADT" else "M", path, path))
            i += 2
    return entries


def changed_lines(
    block: str,
) -> tuple[tuple[str, ...], tuple[str, ...], bool, tuple[tuple[tuple[str, ...], tuple[str, ...]], ...], tuple[int, ...]]:
    """The added and removed lines of one file's -U0 patch, whether it changes
    binary content, the file mode, or a submodule's commit, which have no
    lines, the removed and added lines of each hunk, and the old line each
    hunk starts at. git writes a submodule's commit as a hunk, but the merge
    base holds no file to read for it."""
    hunks: list[tuple[list[str], list[str]]] = []
    starts: list[int] = []
    opaque = False
    for line in block.split("\n"):
        if not hunks and (line.startswith(("Binary files ", "old mode ", "new mode ")) or SUBMODULE_INDEX.fullmatch(line)):
            opaque = True
        elif line.startswith("@@"):
            start = HUNK_START.match(line)
            if start is None:
                raise RuntimeError(f"cannot read the hunk header {line!r}")
            starts.append(int(start.group(1)))
            hunks.append(([], []))
        elif hunks and line.startswith("-"):
            hunks[-1][0].append(line[1:])
        elif hunks and line.startswith("+"):
            hunks[-1][1].append(line[1:])
    added = tuple(line for _, hunk_added in hunks for line in hunk_added)
    removed = tuple(line for hunk_removed, _ in hunks for line in hunk_removed)
    return added, removed, opaque, tuple((tuple(r), tuple(a)) for r, a in hunks), tuple(starts)
