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
- A file moved into a folder that build.zig makes a module of its own
  (scripts/named_modules.py) is reached from outside that folder by the
  module's name: an import of it becomes `@import("<module>").<file name>`,
  the module's front door gets `pub const <file name> = @import(...)` and a
  line in its `test` block, so the module's test build runs the file's
  tests, and src/unit_test_files.zig drops it, since fx's own tests no
  longer run it. A file in a subfolder gets only the test line. The move
  stops when an import cannot go through the door: an `@embedFile` from
  outside, a file in a subfolder, an import over more than one line, a name
  the door has already, or a moved file whose own import leaves the folder.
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
- CI runs the same jobs for each moved file as before, as
  scripts/arch_move_ci.py checks: a case arm of a change detector whose glob
  the new path misses gets the new path.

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

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT))

from scripts import child_process, zig_text  # noqa: E402
from scripts.arch_move_ci import CHECK_FILES, MoveError, is_safe_path, keep_ci_jobs  # noqa: E402
from scripts.clean_git import clean_git_environment, git_command  # noqa: E402
from scripts.named_modules import NamedModule, module_of, present  # noqa: E402
from scripts.unit_test_shards import IMPORTS_FILE, group_of, test_names  # noqa: E402
from scripts.zig_imports import display, show_error  # noqa: E402

WEIGHTS = "scripts/unit_test_weights.json"
# CHANGELOG.md names the paths of its time. The script's own tests use paths
# such as src/acp/ in fixtures that stand only for themselves, and a move PR
# could not fix them if a rewrite broke them.
KEEP_AS_WRITTEN = ("CHANGELOG.md", "scripts/tests/test_arch_move.py")
# While the arch-v2 runner exists, its list of frozen files is the one list.
# Task 11 of the plan removes it, and then every file is rewritten.
ARCH_V2_RULES = "ci/arch-v2/pr_rules.py"
SYMLINK_OR_SUBMODULE = ("120000", "160000")
GIT_SECONDS = 120
ZIG_FMT_SECONDS = 600
# A cold `zig build` of fx takes tens of minutes on a small machine.
ZIG_BUILD_SECONDS = 3 * 3600

MAP_LINE = re.compile(r"(\S+)\s+->\s+(\S+)")
# zig fmt writes a long one over three lines, with a comma after the string.
ZIG_PATH_BUILTIN = re.compile(r'@(import|embedFile)(\s*\(\s*")([^"\\\n]*)("\s*,?\s*\))')
# What Zig source holds that is not code: a comment, a line of a multiline
# string, a character literal, and a string. A builtin's name is code, and
# none of the others starts with `@`. A quote's body takes one character a
# step, never a run, so a quote that no quote closes is scanned in linear
# time.
ZIG_TOKEN = re.compile(r"""//[^\n]*|\\\\[^\n]*|'(?:[^'\\\n]|\\.)*'|"(?:[^"\\\n]|\\.)*"|@(?:import|embedFile)(?![A-Za-z0-9_])""")
# A path segment that stands for a folder the path starts from: `.`, `..`, a
# shell variable, or a command's output, as in `$root/src` or `$(pwd)/src`.
ROOT_SEGMENT = re.compile(r"(?:\.\.?|\$\{?\w+\}?|.*\))$")
SEGMENT_BEFORE = re.compile(r"[\w.${}()-]*$")
# The list of fx's own test files, which scripts/unit_test_shards.py writes.
TEST_LIST = f"src/{IMPORTS_FILE}"
TEST_BLOCK = "test {"
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
# Words Zig does not take as a plain name (`@"..."` aside), so a file named
# after one cannot be a door's `pub const`.
ZIG_RESERVED = frozenset(
    "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum "
    "errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub "
    "resume return struct suspend switch test threadlocal try union unreachable var volatile while "
    "anyerror anyopaque bool comptime_float comptime_int false f16 f32 f64 f80 f128 isize noreturn null type true "
    "undefined usize void c_char c_short c_ushort c_int c_uint c_long c_ulong c_longlong c_ulonglong c_longdouble".split()
)
# An integer type, such as u8 or i64, is a primitive too.
INTEGER_TYPE = re.compile(r"[iu][0-9]+")


@dataclasses.dataclass(frozen=True)
class Moves:
    files: dict[str, str]  # each moved file: old path to new path
    names: dict[str, str]  # each map entry without its trailing `/`, for the text rewrite
    folders: frozenset[str]  # the names that were folder entries
    modules: tuple[NamedModule, ...] = ()  # the named modules whose door the tree has (named_modules)


@dataclasses.dataclass(frozen=True)
class Plan:
    files: dict[str, str]  # each moved file: old path to new path
    texts: dict[str, str]  # each file whose text changes: new path to new text
    kept: list[str]  # `path:line` where a file kept as written names an old path
    symbols: list[str]  # `path:line` where a quoted Zig namespace of a moved file appears
    imports: list[str]  # `path:line` where text outside Zig code has a Zig import of a moved file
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
            if not is_safe_path(path.removesuffix("/")):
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
    modules = named_modules(tracked)
    doors = {module.door for module in modules}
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
            if not is_safe_path(new_path):
                raise MoveError(f"{old_path}: its name may hold only letters, digits, `_`, `.`, `-` and `/`; move it by hand")
            if old_path in CHECK_FILES:
                raise MoveError(f"{old_path}: the move check uses it where it is, so move it by hand")
            if old_path in doors:
                raise MoveError(f"{old_path} is a module's front door, which build.zig names: move it by hand")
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
        modules=modules,
    )


def named_modules(tracked: set[str]) -> tuple[NamedModule, ...]:
    """The named modules whose front door is a tracked file."""
    return present(tracked.__contains__)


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
        through_door = module_import(match, old_file, new_file, moves, tracked)
        if through_door is None:
            parts.append(new_zig_path(match.group(1), match.group(3), old_file, new_file, moves.files, tracked))
            last = match.end(3)
        else:
            parts.append(through_door)
            last = match.end()
    parts.append(rewriter.rewrite(text[last:]))
    return "".join(parts)


def rewrite_zig_file(text: str, old_file: str, new_file: str, moves: Moves, tracked: set[str], rewriter: PathRewriter) -> tuple[str, str]:
    """A Zig file after the move: its text with the lines that the move adds
    or drops (zig_structure), and that text with its paths rewritten
    (rewrite_zig)."""
    edited = zig_structure(text, old_file, moves)
    code, _ = zig_path_builtins(edited)
    return edited, rewrite_zig(edited, code, old_file, new_file, moves, tracked, rewriter)


def moved_into(module: NamedModule, old: str, new: str) -> bool:
    return module.holds(new) and not module.holds(old)


def door_name(module: NamedModule, path: str) -> str:
    """The name by which the door of `module` exports `path`, a file moved
    into its folder: the file's name without `.zig`."""
    rest = path[len(module.folder) + 1 :]
    name = rest.removesuffix(".zig")
    if "/" in rest or name == rest:
        raise MoveError(
            f"{path}: outside {module.folder}/ it is reached only through the module {module.name}, "
            f"whose door exports the .zig files right in that folder: add it to {module.door} by hand first"
        )
    if IDENTIFIER.fullmatch(name) is None or name in ZIG_RESERVED or INTEGER_TYPE.fullmatch(name):
        raise MoveError(f"{path}: {name} is no plain Zig name, so {module.door} cannot export the file by it: rename the file first")
    return name


def module_import(match: re.Match[str], old_file: str, new_file: str, moves: Moves, tracked: set[str]) -> str | None:
    """What takes the place of the path and the closing bracket of one
    `@import` or `@embedFile` in code (ZIG_PATH_BUILTIN) when a file outside
    a named module's folder names a file moved into it: the module's name,
    the bracket, and the file's name in the door. None for any other
    import."""
    builtin, arg = match.group(1), match.group(3)
    if not moves.modules or (builtin == "import" and not (arg.endswith(".zig") or "/" in arg)):
        return None
    target = posixpath.normpath(posixpath.join(posixpath.dirname(old_file), arg))
    if target not in tracked:
        return None
    new_target = moves.files.get(target, target)
    home = module_of(new_file, moves.modules)
    into = module_of(new_target, moves.modules)
    shown = f'{old_file}: @{builtin}("{arg}")'
    if home is not None and home != into and moved_into(home, old_file, new_file):
        raise MoveError(f"{shown}: the file moves into {home.folder}/, the module {home.name}, and this names {new_target} outside it: cut that import first")
    if into is None or into == home or not moved_into(into, target, new_target):
        return None
    if builtin == "embedFile":
        raise MoveError(f"{shown}: {new_target} moves into {into.folder}/, the module {into.name}, which no file outside it can embed from: move the embed first")
    if "\n" in match.group(0):
        raise MoveError(f'{shown}: write the import on one line first, so that it becomes @import("{into.name}").<name> on that line')
    return f"{into.name}{match.group(4)}.{door_name(into, new_target)}"


def zig_structure(text: str, path: str, moves: Moves) -> str:
    """The Zig file `path` with the lines that the move adds or drops before
    its paths are rewritten: a named module's front door gets each .zig file
    moved into its folder, and src/unit_test_files.zig drops each one, since
    the module's own test build runs its tests."""
    moved_in = {old: new for old, new in moves.files.items() if (module := module_of(new, moves.modules)) is not None and moved_into(module, old, new)}
    if not moved_in:
        return text
    if path == TEST_LIST:
        return without_listed(text, moved_in)
    door = next((module for module in moves.modules if module.door == path), None)
    if door is None:
        return text
    return with_door_lines(text, door, sorted(new for new in moved_in.values() if door.holds(new) and new.endswith(".zig")))


def without_listed(text: str, moved_in: dict[str, str]) -> str:
    """src/unit_test_files.zig without the list line of each moved file."""
    lines = text.split("\n")
    code, _ = zig_path_builtins(text)
    dropped = set()
    for match in code:
        target = posixpath.normpath(posixpath.join(posixpath.dirname(TEST_LIST), match.group(3)))
        line = text.count("\n", 0, match.start())
        if match.group(1) == "import" and target in moved_in and lines[line] == f'    _ = @import("{match.group(3)}");':
            dropped.add(line)
    return "\n".join(text_line for number, text_line in enumerate(lines) if number not in dropped)


def with_door_lines(text: str, module: NamedModule, paths: list[str]) -> str:
    """The door of `module` with each of `paths`, .zig files moved into its
    folder: a `pub const` for a file right in the folder, after the last
    line before the `test {` block, and a line in that block for each file,
    so that the module's test build runs its tests. A line the door has
    already is not added again."""
    if not paths:
        return text
    lines = text.split("\n")
    starts = [number for number, line in enumerate(lines) if line == TEST_BLOCK]
    end = next((number for number in range(starts[0] + 1, len(lines)) if lines[number] == "}"), None) if len(starts) == 1 else None
    if end is None:
        raise MoveError(f"{module.door}: a front door needs one top-level `test {{` block, closed by a `}}` line, to run the tests of the files moved in")
    block = lines[starts[0] + 1 : end]
    exports: list[str] = []
    tests: list[str] = []
    for path in paths:
        relative = posixpath.relpath(path, posixpath.dirname(module.door))
        test_line = f'    _ = @import("{relative}");'
        if test_line not in block:
            tests.append(test_line)
        if "/" in relative:
            continue
        name = door_name(module, path)
        export = f'pub const {name} = @import("{relative}");'
        if export in lines:
            continue
        if re.search(rf"(?m)^\s*(?:pub\s+)?(?:const|var|fn)\s+{name}\b", text):
            raise MoveError(f"{module.door} declares {name} already, the name it would export {path} by: rename one of them first")
        exports.append(export)
    at = starts[0]
    while at > 0 and lines[at - 1] == "":
        at -= 1
    return "\n".join(lines[:at] + exports + lines[at:end] + tests + lines[end:])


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
            _, outside_code = zig_path_builtins(text)
        else:
            outside_code = list(ZIG_PATH_BUILTIN.finditer(text))
        for match in outside_code:
            tail = "/".join(part for part in match.group(3).split("/") if part not in (".", ".."))
            if tail in tails:
                imports.append(f"{new_path}:{text.count(chr(10), 0, match.start()) + 1}")
        if old_path in KEEP_AS_WRITTEN or any(fnmatch.fnmatchcase(old_path, pattern) for pattern in frozen):
            kept += [f"{old_path}:{line}" for line in rewriter.mention_lines(text)]
            continue
        if old_path.endswith(".zig"):
            _, new = rewrite_zig_file(text, old_path, new_path, moves, tracked, rewriter)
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

    detectors, arms_added = keep_ci_jobs(olds, now, moves.files)
    texts.update(detectors)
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
        # Every rewritten file is tracked, a moved one at its new path. A
        # plain `git add` fails on a tracked file under a folder that an
        # ignore rule covers, as a checkout's info/exclude can cover .fx/;
        # --update stages tracked files only, whatever the ignore rules say.
        # Git writes the index whole or not at all.
        try:
            git_text(repo, "add", "--update", "--", *sorted(plan.texts))
        except MoveError as error:
            raise MoveError(f"{error}; the moves stay staged and the rewritten files stay unstaged, so `git status` shows them") from None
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
        lines.append("names a moved file in a Zig import outside Zig code; check it by hand:")
        lines += [f"  {display(where)}" for where in plan.imports]
    if plan.symbols:
        lines.append("names a moved file's Zig namespace; check it by hand:")
        lines += [f"  {display(where)}" for where in plan.symbols]
    return "\n".join(lines)


def _read_map(path: pathlib.Path) -> str:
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
        # apply runs zig in the repository after the tree changed, so the zig
        # is found from here, and one that cannot run stops the move first.
        zig = None if args.no_zig else shutil.which(args.zig)
        if not args.no_zig and zig is None:
            raise MoveError(f"cannot run {args.zig}: name a zig with --zig, or pass --no-zig")
        with move_lock(repo):
            if git_text(repo, "status", "--porcelain", "--untracked-files=no").strip():
                raise MoveError("the tree has changes: commit or stash them first, so the move is the only change")
            pairs = parse_map(_read_map(pathlib.Path(args.map)))
            plan = make_plan(repo, pairs)
            apply(repo, plan, None if zig is None else os.path.abspath(zig))
    except (MoveError, OSError, subprocess.TimeoutExpired) as error:
        show_error("arch-move", error)
        return 1
    print(report(plan))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
