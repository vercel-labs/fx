"""Move engine folders under src/libfx/ and rewrite every path that names them.

Plan row L17 moves libfx's engine files under src/libfx/ one folder per pull
request. Each move is this tool's output alone, so a reviewer can read it, and
a rerun after a merge repairs what the merge brought back.

A move of OLD to NEW, both folders under src/:

0. refuses, and changes nothing, when a Zig string literal outside an
   import names a moved folder or file by its path relative to src/, such as
   "core/x/y.zig" in a test that walks src/: the tool cannot know what the
   string means, so it lists each one, and --allow-src-relative-strings goes
   on and lists them for a fix by hand. It also refuses, and changes
   nothing, when it would split a named module: a
   module that build.zig roots at a file imports only files under that
   file's folder, so a move takes all of the folder or none of it. It also
   refuses when a file would change the module that owns it: the import
   graph gives each file to the innermost folder of DOORS in
   scripts/import_graph.py that holds it, so a folder with no front door of
   its own that moves under src/libfx/ would become part of libfx, and each
   import of it from outside would pass libfx's door;
1. reads the import graph of src/ before it changes anything;
2. moves each file under OLD to the same place under NEW, with git mv for a
   tracked file, except the files that scripts/libfx-folder-pending.txt keeps
   on the host (its ! lines);
3. rewrites each relative @import in src/ that names a moved file, or that a
   moved file makes: it resolves the path from the importer's old place and
   writes it again from the importer's new place. It reads imports the way
   scripts/check_libfx_boundary.py does, so an import in a comment or a
   multiline string stays, and one that zig fmt split over lines changes;
4. rewrites path text in a fixed list of files (`in_path_text`): each
   `src/core/x` path, and the quoted parts `"src", "core", "x"` that a driver
   joins into the same path;
5. drops OLD and its ! lines from scripts/libfx-folder-pending.txt, the
   allow-list of scripts/check_libfx_folder.py;
6. renames the moved files' entries in src/unit_test_files.zig, the list
   that scripts/unit_test_shards.py writes, each on its own line, and adds
   no other file;
7. runs zig fmt on the Zig files it changed;
8. reads the graph again and fails unless it is the old graph with every path
   moved: the graph check. A move adds and removes no import;
9. prints each line of any other file that still names OLD, for a fix by
   hand. RULES.md is one of them: it changes only with its owner's approval
   (R0.1).

A second run with the same moves changes nothing. When a merge brings back a
file under OLD or an import of a path under OLD, a rerun moves the file and
rewrites the import.

--verify-graph BASE checks a moved tree later: the graph of commit BASE, with
every path moved, must be the working tree's graph, and each file must keep
the module that owned it at BASE, moved.

Usage:
  python3 -m scripts.move_engine_folder [--repo DIR] [--no-fmt] OLD=NEW [OLD=NEW ...]
  python3 -m scripts.move_engine_folder [--repo DIR] --verify-graph BASE OLD=NEW [OLD=NEW ...]
"""

from __future__ import annotations

import argparse
import ast
import io
import os
import pathlib
import posixpath
import re
import subprocess
import sys
import tarfile
import tempfile
from collections.abc import Iterable
from dataclasses import dataclass, field

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))

from scripts import unit_test_shards  # noqa: E402
from scripts.check_libfx_boundary import IMPORT, code_of, string_value  # noqa: E402
from scripts.import_graph import NOT_READ, import_targets  # noqa: E402

PENDING = "scripts/libfx-folder-pending.txt"
IMPORT_GRAPH = "scripts/import_graph.py"
UNIT_TEST_FILES = f"src/{unit_test_shards.IMPORTS_FILE}"
# Files the tool reads but never rewrites as path text: RULES.md changes only
# with its owner's approval (R0.1); the pending list and the unit test list
# have their own steps.
NEVER_REWRITTEN = ("RULES.md", PENDING, UNIT_TEST_FILES)
PATH_TEXT_FILES = (
    "build.zig",
    "AGENTS.md",
    "tests/AGENTS.md",
    "tests/tla/README.md",
    "tests/fuzz/targets.json",
    "scripts/detect-ci-need.sh",
    "scripts/libfx-host-baseline.txt",
    "scripts/libfx-folder-baseline.txt",
)

Edge = tuple[str, str]
IMPORT_LINE = re.compile(r'^    _ = @import\("([^"]+)"\);$', re.MULTILINE)
# A file read into another at build time, by a path from the reading file, as
# an import names one. It can name any file, not only Zig.
EMBED = re.compile(r'@embedFile\(\s*"((?:[^"\\]|\\.)*)"\s*,?\s*\)')
MODULE_ROOT = re.compile(r'"(src/[^"\s]+\.zig)"')
STRING = re.compile(r'"((?:[^"\\]|\\.)*)"')


@dataclass(frozen=True)
class Move:
    old: str
    new: str


@dataclass
class Mapping:
    """Where each path goes: under a moved folder to the same place under its
    new folder, unless the host keeps it. A ! line keeps a file while its
    folder moves; a move that names the file itself moves it."""

    moves: list[Move]
    kept: tuple[str, ...] = ()
    # The files after the move, so an import of an old path that no longer
    # exists can still be resolved.
    after: set[str] = field(default_factory=set)

    def is_kept(self, path: str) -> bool:
        return any(path.startswith(prefix) for prefix in self.kept)

    def moved(self, path: str) -> str:
        for move in self.moves:
            if path == move.old or path.startswith(move.old + "/"):
                if path != move.old and self.is_kept(path):
                    return path
                return move.new + path[len(move.old) :]
        return path


def usage(message: str) -> int:
    print(f"usage: {message}", file=sys.stderr)
    print(__doc__.split("Usage:")[1], file=sys.stderr)
    return 2


def parse_moves(values: Iterable[str]) -> list[Move] | str:
    """The moves `values` name, or why they are not usable."""
    moves = []
    for value in values:
        old, sep, new = value.partition("=")
        old, new = old.strip().rstrip("/"), new.strip().rstrip("/")
        if not sep or not old or not new:
            return f"{value!r} is not OLD=NEW"
        if not old.startswith("src/") or not new.startswith("src/"):
            return f"{value!r}: both folders must be under src/"
        if old == new or new.startswith(old + "/") or old.startswith(new + "/"):
            return f"{value!r}: one folder may not hold the other"
        moves.append(Move(old, new))
    if not moves:
        return "name at least one OLD=NEW"
    return moves


def git(repo: pathlib.Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True).stdout


def listed_files(repo: pathlib.Path) -> list[str]:
    """Tracked files and new files git does not ignore, that exist."""
    found = git(repo, "ls-files", "-z", "--cached", "--others", "--exclude-standard").split("\0")
    return sorted({path for path in found if path and (repo / path).is_file()})


def tracked_files(repo: pathlib.Path) -> set[str]:
    return {path for path in git(repo, "ls-files", "-z", "--cached").split("\0") if path}


def relative_import(source: str, target: str) -> str:
    """The @import path from file `source` to file `target`."""
    return posixpath.relpath(target, posixpath.dirname(source))


def resolve(source: str, name: str) -> str:
    return posixpath.normpath(posixpath.join(posixpath.dirname(source), name))


def rewrite_imports(text: str, source_old: str, source_new: str, mapping: Mapping) -> str:
    """`text` of the file that moves from `source_old` to `source_new`, with
    each import and @embedFile path that the move touches written from the
    importer's new place: one that names a moved file, one a moved file makes,
    and one that names an old path under a moved folder. Any other stays as
    it is."""
    if "@import" not in text and "@embedFile" not in text:
        return text
    lines = text.split("\n")
    # code_of keeps the start of each line, so a column in `code` is the
    # same column in `lines`.
    code_lines = [code_of(line) for line in lines]
    code = "\n".join(code_lines)
    starts = [0]
    for line in code_lines[:-1]:
        starts.append(starts[-1] + len(line) + 1)
    edits = []
    paths = [(match, True) for match in IMPORT.finditer(code)] + [(match, False) for match in EMBED.finditer(code)]
    for match, is_import in sorted(paths, key=lambda found: found[0].start()):
        name = string_value(match.group(1))
        # An import of a name without .zig is a module, such as std; a read
        # file can be of any kind.
        if is_import and not name.endswith(".zig"):
            continue
        resolved = resolve(source_old, name)
        target = mapping.moved(resolved)
        if target not in mapping.after:
            continue
        # Neither end moves: the import stays as written, even when a
        # shorter path names the same file.
        if source_new == source_old and target == resolved:
            continue
        wanted = relative_import(source_new, target)
        if wanted == name:
            continue
        start = match.start(1)
        index = code.count("\n", 0, start)
        edits.append((index, start - starts[index], len(match.group(1)), wanted))
    for index, column, length, wanted in reversed(edits):
        line = lines[index]
        lines[index] = line[:column] + wanted + line[column + length :]
    return "\n".join(lines)


def in_path_text(path: str) -> bool:
    """Whether the tool rewrites path text in `path`: the fixed list."""
    if path in NEVER_REWRITTEN:
        return False
    if path in PATH_TEXT_FILES:
        return True
    if path.startswith("src/") and path.endswith(".zig"):
        return True
    if path.startswith("tests/tla/drivers/"):
        return True
    if path.startswith(".github/workflows/") and path.endswith((".yml", ".yaml")):
        return True
    folder, name = posixpath.split(path)
    if folder == "scripts" and (name.endswith(".py") or (name.startswith("check-") and name.endswith("-boundary.sh"))):
        return True
    return False


def slash_form(folder: str) -> re.Pattern[str]:
    """`folder` as a path, with the rest of the path after it."""
    return re.compile(r"(?<![\w.-])" + re.escape(folder) + r"(?![\w-])((?:/[\w.-]+)*/?)")


def parts_form(folder: str) -> re.Pattern[str]:
    """`folder` as quoted parts, as `join(REPO_ROOT, "src", "core", "x")` writes it."""
    return re.compile(r"([\"'])" + r"\1\s*,\s*\1".join(re.escape(part) for part in folder.split("/")) + r"\1(?=\s*[,)\]])")


def short_form(folder: str) -> re.Pattern[str]:
    """`folder` as a path from src/, such as `core/x`, not after `src/`."""
    return re.compile(r"(?<![\w./-])" + re.escape(folder.removeprefix("src/")) + r"(?![\w-])")


def rewrite_path_text(text: str, mapping: Mapping) -> str:
    for move in mapping.moves:

        def slash(match: re.Match[str], move: Move = move) -> str:
            rest = match.group(1)
            named = (move.old + rest).rstrip("/.")
            if named != move.old and mapping.is_kept(named):
                return match.group(0)
            return move.new + rest

        def parts(match: re.Match[str], move: Move = move) -> str:
            quote = match.group(1)
            return quote + f"{quote}, {quote}".join(move.new.split("/")) + quote

        text = slash_form(move.old).sub(slash, text)
        text = parts_form(move.old).sub(parts, text)
    return text


def read_text(repo: pathlib.Path, path: str) -> str | None:
    try:
        return (repo / path).read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return None


def write_text(repo: pathlib.Path, path: str, text: str) -> None:
    (repo / path).write_text(text, encoding="utf-8")


def read_pending(repo: pathlib.Path) -> list[str] | None:
    path = repo / PENDING
    return path.read_text(encoding="utf-8").splitlines(keepends=True) if path.is_file() else None


def kept_prefixes(lines: list[str] | None) -> tuple[str, ...]:
    return tuple(line.strip()[1:].strip() for line in lines or () if line.strip().startswith("!"))


def shrink_pending(lines: list[str], moves: list[Move], files: Iterable[str]) -> list[str]:
    """`lines` without each moved folder's line and its ! lines, and without
    each ! line that names the start of a moved path, such as a prefix that
    keeps two files of one name stem, once no file it keeps is left among
    `files`, the files after the move."""
    left = list(files)
    kept = []
    for line in lines:
        entry = line.strip().removeprefix("!").strip().rstrip("/")
        if any(entry == move.old or entry.startswith(move.old + "/") for move in moves):
            continue
        if (
            line.strip().startswith("!")
            and any(move.old.startswith(entry) for move in moves)
            and not any(path.startswith(entry) for path in left)
        ):
            continue
        kept.append(line)
    return kept


def moved_unit_test_list(text: str, mapping: Mapping) -> str:
    """src/unit_test_files.zig with the entries of moved files renamed. CI
    writes the list again before each shard, so the copy in git may miss
    newer test files, and the move adds none of them."""
    def rename(match: re.Match[str]) -> str:
        name = mapping.moved(f"src/{match.group(1)}").removeprefix("src/")
        return f'    _ = @import("{name}");'

    # Each entry keeps its line, so the move's diff holds only the renames.
    return IMPORT_LINE.sub(rename, text)


def zig_sources(files: Iterable[str]) -> list[str]:
    return sorted(path for path in files if path.startswith("src/") and path.endswith(".zig") and path not in NOT_READ)


def rewritten_sources(files: Iterable[str]) -> list[str]:
    """The Zig files whose imports a move rewrites: every one under src/, the
    fuzz root too, which the import graph does not read, but not the unit test
    list, which `moved_unit_test_list` renames."""
    return sorted(path for path in files if path.startswith("src/") and path.endswith(".zig") and path != UNIT_TEST_FILES)


def graph_of(repo: pathlib.Path, files: Iterable[str], mapping: Mapping | None = None) -> tuple[set[str], set[Edge]]:
    """The Zig files of src/ and their import edges. With `mapping`, an import
    of an old path under a moved folder counts as an import of that file, so
    the edges are the ones the move must keep."""
    sources = zig_sources(files)
    known = set(sources)
    edges = set()
    for source in sources:
        text = read_text(repo, source) or ""
        for name in import_targets(text):
            target = resolve(source, name)
            if target in known:
                edges.add((source, target))
            elif mapping is not None and mapping.moved(target) != target and mapping.moved(target) in mapping.after:
                edges.add((source, target))
    return known, edges


def graph_difference(
    before: tuple[set[str], set[Edge]], after: tuple[set[str], set[Edge]], mapping: Mapping
) -> list[str]:
    """How `after` differs from `before` with every path moved."""
    files = {mapping.moved(path) for path in before[0]}
    edges = {(mapping.moved(source), mapping.moved(target)) for source, target in before[1]}
    lines = [f"missing file: {path}" for path in sorted(files - after[0])]
    lines += [f"added file: {path}" for path in sorted(after[0] - files)]
    lines += [f"missing: {source} -> {target}" for source, target in sorted(edges - after[1])]
    lines += [f"added: {source} -> {target}" for source, target in sorted(after[1] - edges)]
    return lines


def zig_fmt(repo: pathlib.Path, paths: list[str]) -> None:
    if paths:
        subprocess.run(["zig", "fmt", *paths], cwd=repo, check=True, capture_output=True)


def remove_empty_folders(repo: pathlib.Path, folder: str) -> None:
    base = repo / folder
    if not base.is_dir():
        return
    for path, _, _ in sorted(os.walk(base), key=lambda entry: -len(entry[0])):
        if not os.listdir(path):
            os.rmdir(path)


def other_hits(repo: pathlib.Path, files: Iterable[str], moves: list[Move], mapping: Mapping) -> list[str]:
    """Each line outside the fixed list that still names a moved folder, and
    each line outside src/ that names one by its path from src/."""
    hits = []
    for path in sorted(files):
        text = read_text(repo, path)
        if text is None:
            continue
        rewritten = in_path_text(path)
        for number, line in enumerate(text.splitlines(), 1):
            if any(names_folder(line, item, mapping, rewritten, path.endswith(".zig")) for item in moves):
                hits.append(f"{path}:{number}: {line.strip()}")
    return hits


def names_folder(line: str, item: Move, mapping: Mapping, rewritten: bool, zig: bool) -> bool:
    """Whether `line` still names the moved folder: as a path or quoted parts
    in a file the tool does not rewrite, or by its path from src/ outside a
    Zig file, where an import path looks the same."""
    if not rewritten:
        for match in slash_form(item.old).finditer(line):
            named = (item.old + match.group(1)).rstrip("/.")
            if named == item.old or not mapping.is_kept(named):
                return True
        if parts_form(item.old).search(line):
            return True
    return not zig and short_form(item.old).search(line) is not None


class DoorsUnreadable(Exception):
    """scripts/import_graph.py has no DOORS table the tool can read."""


def doors_in(text: str | None) -> list[str]:
    """The module folders of the DOORS table in the text of
    scripts/import_graph.py: each folder whose files outside code reaches only
    through its front door. No file means no table."""
    if text is None:
        return []
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        raise DoorsUnreadable(f"{IMPORT_GRAPH} does not parse: {error.msg}, line {error.lineno}") from error
    for node in tree.body:
        targets = node.targets if isinstance(node, ast.Assign) else [node.target] if isinstance(node, ast.AnnAssign) else []
        if any(isinstance(target, ast.Name) and target.id == "DOORS" for target in targets) and node.value is not None:
            try:
                table = ast.literal_eval(node.value)
            except ValueError as error:
                raise DoorsUnreadable(f"{IMPORT_GRAPH}: DOORS is not a literal table") from error
            if not isinstance(table, dict) or not all(isinstance(folder, str) for folder in table):
                raise DoorsUnreadable(f"{IMPORT_GRAPH}: DOORS is not a table of folders")
            return sorted(table)
    raise DoorsUnreadable(f"{IMPORT_GRAPH} has no DOORS table")


def owner_of(path: str, folders: Iterable[str]) -> str | None:
    """The innermost module folder that holds `path`, as scripts/import_graph.py's module_of reads it."""
    holding = [folder for folder in folders if path.startswith(folder + "/")]
    return max(holding, key=len) if holding else None


def owner_changes(files: Iterable[str], mapping: Mapping, before: list[str], after: list[str]) -> list[str]:
    """Each Zig file whose module owner after the move, from the `after`
    folders, is not its owner before it, from the `before` folders, moved."""
    lines = []
    for path in zig_sources(files):
        was = owner_of(path, before)
        expected = mapping.moved(was) if was is not None else None
        now = owner_of(mapping.moved(path), after)
        if now != expected:
            lines.append(f"{mapping.moved(path)}: {owner_name(expected)} before the move, {owner_name(now)} after it")
    return lines


def owner_name(folder: str | None) -> str:
    return folder if folder is not None else "no module with a front door"


def module_roots(repo: pathlib.Path) -> list[str]:
    """The files under src/ that build.zig names, outside its comments: the
    roots of its modules, such as src/main.zig."""
    text = read_text(repo, "build.zig") or ""
    code = "\n".join(code_of(line) for line in text.split("\n"))
    return sorted(set(MODULE_ROOT.findall(code)))


def inside(path: str, folder: str) -> bool:
    return path == folder or path.startswith(folder + "/")


def module_splits(moves: list[Move], roots: list[str], kept: tuple[str, ...]) -> list[str]:
    """Why each move splits a module. A module can import only files under
    its root's folder, so a move takes all of that folder or none of it: it
    may not take part of the folder out, and it may not move the folder and
    keep some of its files on the host."""
    found = []
    for item in moves:
        for root in roots:
            folder = posixpath.dirname(root)
            takes_part = inside(item.old, folder) and item.old != folder and not inside(item.new, folder)
            leaves_part = inside(folder, item.old) and any(inside(prefix, folder) for prefix in kept)
            if takes_part or leaves_part:
                found.append(
                    f"{item.old}={item.new}: {folder}/ is the root folder of the module build.zig roots at "
                    f"{root}, and a move takes all of it or none of it"
                )
    return found


def src_relative_strings(repo: pathlib.Path, files: Iterable[str], moves: list[Move]) -> list[str]:
    """Each Zig string literal, outside an @import or an @embedFile, that names
    a moved folder or file by its path relative to src/, as `path:line: "text"`."""
    names = [item.old.removeprefix("src/") for item in moves]
    hits = []
    for path in zig_sources(files):
        text = read_text(repo, path)
        if text is None:
            continue
        code = "\n".join(code_of(line) for line in text.splitlines())
        calls = [match.span() for match in IMPORT.finditer(code)] + [match.span() for match in EMBED.finditer(code)]
        for match in STRING.finditer(code):
            if any(start <= match.start() < end for start, end in calls):
                continue
            value = string_value(match.group(1))
            if any(value == name or value.startswith(name + "/") for name in names):
                line = code.count("\n", 0, match.start()) + 1
                hits.append(f'{path}:{line}: "{value}"')
    return hits


def move(repo: pathlib.Path, moves: list[Move], fmt: bool = True, allow_src_relative_strings: bool = False) -> int:
    repo = repo.resolve()
    strings = src_relative_strings(repo, listed_files(repo), moves)
    if strings and not allow_src_relative_strings:
        print(
            "These Zig strings name a moved folder by its path relative to src/; the tool cannot tell what "
            "they mean. Fix them with the move, or run again with --allow-src-relative-strings to go on and "
            "fix them by hand. Nothing changed:",
            file=sys.stderr,
        )
        for line in strings:
            print(f"  {line}", file=sys.stderr)
        return 1
    pending = read_pending(repo)
    mapping = Mapping(moves, kept_prefixes(pending))
    splits = module_splits(moves, module_roots(repo), mapping.kept)
    if splits:
        print("The move would split a named module; nothing changed:", file=sys.stderr)
        for line in splits:
            print(f"  {line}", file=sys.stderr)
        return 1
    before_files = listed_files(repo)
    try:
        doors = doors_in(read_text(repo, IMPORT_GRAPH))
    except DoorsUnreadable as error:
        print(f"{error}; nothing changed", file=sys.stderr)
        return 1
    # The path text step rewrites DOORS with the move, so a moved folder's
    # door moves with it.
    changes = owner_changes(before_files, mapping, doors, [mapping.moved(folder) for folder in doors])
    if changes:
        print(
            "The move would change the module that owns these files, though every import stays; "
            f"give the folder its own front door in DOORS of {IMPORT_GRAPH} first. Nothing changed:",
            file=sys.stderr,
        )
        for line in changes:
            print(f"  {line}", file=sys.stderr)
        return 1
    mapping.after = {mapping.moved(path) for path in before_files}
    before_graph = graph_of(repo, before_files, mapping)
    to_move = [path for path in before_files if mapping.moved(path) != path]
    kept = [path for path in before_files if any(path.startswith(m.old + "/") for m in moves) and mapping.is_kept(path)]

    import_texts = {}
    for source in rewritten_sources(before_files):
        text = read_text(repo, source)
        if text is None:
            continue
        rewritten = rewrite_imports(text, source, mapping.moved(source), mapping)
        if rewritten != text:
            import_texts[mapping.moved(source)] = rewritten

    tracked = tracked_files(repo)
    for path in to_move:
        target = mapping.moved(path)
        (repo / target).parent.mkdir(parents=True, exist_ok=True)
        if path in tracked:
            git(repo, "mv", "--", path, target)
        else:
            os.replace(repo / path, repo / target)
    for item in moves:
        remove_empty_folders(repo, item.old)
    for path, text in import_texts.items():
        write_text(repo, path, text)

    after_files = listed_files(repo)
    text_changed = []
    for path in after_files:
        if not in_path_text(path):
            continue
        text = read_text(repo, path)
        if text is None:
            continue
        rewritten = rewrite_path_text(text, mapping)
        if rewritten != text:
            write_text(repo, path, rewritten)
            text_changed.append(path)

    if pending is not None:
        shrunk = shrink_pending(pending, moves, after_files)
        if shrunk != pending:
            write_text(repo, PENDING, "".join(shrunk))
    unit_tests = repo / UNIT_TEST_FILES
    if unit_tests.is_file():
        old_list = unit_tests.read_text(encoding="utf-8")
        listed = moved_unit_test_list(old_list, mapping)
        if listed != old_list:
            unit_tests.write_text(listed, encoding="utf-8")

    changed_zig = sorted({*import_texts, *(path for path in text_changed if path.endswith(".zig"))})
    if fmt:
        zig_fmt(repo, changed_zig)

    after_graph = graph_of(repo, listed_files(repo))
    difference = graph_difference(before_graph, after_graph, mapping)
    if difference:
        print("The import graph after the move is not the graph before it, moved:", file=sys.stderr)
        for line in difference:
            print(f"  {line}", file=sys.stderr)
        return 1

    if not to_move and not import_texts and not text_changed:
        print("nothing to move: every file is in place and every path already names it")
    for item in moves:
        if item.old in to_move:
            print(f"moved 1 file from {item.old} to {item.new}")
            continue
        count = sum(1 for path in to_move if path.startswith(item.old + "/"))
        if count:
            print(f"moved {count} {'file' if count == 1 else 'files'} from {item.old}/ to {item.new}/")
    for path in kept:
        print(f"kept on the host: {path}")
    if import_texts:
        print(f"rewrote imports in {len(import_texts)} files")
    if text_changed:
        print(f"rewrote path text in {len(text_changed)} files")
    print(f"graph check: the same graph under the move ({len(after_graph[1])} import edges)")
    if strings:
        print("Zig strings that name a moved folder by its path relative to src/; fix them by hand:")
        for line in strings:
            print(f"  {line}")
    hits = other_hits(repo, listed_files(repo), moves, mapping)
    if hits:
        print("Other lines that name a moved folder; fix them by hand:")
        for hit in hits:
            print(f"  {hit}")
    return 0


def verify_graph(repo: pathlib.Path, base: str, moves: list[Move]) -> int:
    """Checks that the working tree's graph is commit `base`'s, moved."""
    repo = repo.resolve()
    now = listed_files(repo)
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        archive = subprocess.run(["git", "archive", "--format=tar", base, "src"], cwd=repo, check=True, capture_output=True).stdout
        with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
            tar.extractall(root, filter="data")
        before_files = [path.relative_to(root).as_posix() for path in root.rglob("*") if path.is_file()]
        # A file of a moved folder that the host keeps is still at its old place.
        still_there = set(now)
        kept = tuple(
            path
            for path in before_files
            if path in still_there and any(path.startswith(item.old + "/") for item in moves)
        )
        mapping = Mapping(moves, kept)
        mapping.after = {mapping.moved(path) for path in before_files}
        before_graph = graph_of(root, before_files)
    base_doors = subprocess.run(["git", "show", f"{base}:{IMPORT_GRAPH}"], cwd=repo, capture_output=True, text=True)
    try:
        doors_before = doors_in(base_doors.stdout if base_doors.returncode == 0 else None)
        doors_now = doors_in(read_text(repo, IMPORT_GRAPH))
    except DoorsUnreadable as error:
        print(str(error), file=sys.stderr)
        return 1
    after_graph = graph_of(repo, now)
    difference = graph_difference(before_graph, after_graph, mapping)
    if difference:
        print(f"The import graph is not {base}'s graph, moved:", file=sys.stderr)
        for line in difference:
            print(f"  {line}", file=sys.stderr)
        return 1
    changes = owner_changes(before_files, mapping, doors_before, doors_now)
    if changes:
        print(f"A file changed the module that owns it since {base}, moved:", file=sys.stderr)
        for line in changes:
            print(f"  {line}", file=sys.stderr)
        return 1
    print(f"same graph as {base}, moved: {len(after_graph[0])} files, {len(after_graph[1])} import edges")
    return 0


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:  # type: ignore[override]
        raise SystemExit(usage(message))


def main(argv: list[str] | None = None) -> int:
    parser = Parser(description=__doc__.splitlines()[0], add_help=True)
    parser.add_argument("--repo", type=pathlib.Path, default=pathlib.Path("."), help="repository root (default: .)")
    parser.add_argument("--no-fmt", action="store_true", help="do not run zig fmt on the changed files")
    parser.add_argument("--verify-graph", metavar="BASE", help="check the working tree against commit BASE, moved")
    parser.add_argument(
        "--allow-src-relative-strings",
        action="store_true",
        help="go on when a Zig string names a moved folder by its path relative to src/, and list it",
    )
    parser.add_argument("moves", nargs="*", metavar="OLD=NEW")
    try:
        args = parser.parse_args(argv)
    except SystemExit as stop:
        return int(stop.code or 0)
    moves = parse_moves(args.moves)
    if isinstance(moves, str):
        return usage(moves)
    if args.verify_graph:
        return verify_graph(args.repo, args.verify_graph, moves)
    return move(args.repo, moves, fmt=not args.no_fmt, allow_src_relative_strings=args.allow_src_relative_strings)


if __name__ == "__main__":
    sys.exit(main())
