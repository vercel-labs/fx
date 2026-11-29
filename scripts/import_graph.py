"""Read fx's Zig import graph and report where libfx crosses into the CLI side.

Reads every relative `@import("....zig")` under `src/`, outside comments and
multiline strings, also one that zig fmt writes over several lines or with a
trailing comma, decodes the string escapes in its path as Zig does, resolves
it against the importing file's folder, and keeps the edges whose target
exists. A named import of a module that build.zig
defines, such as @import("session_manager"), is an edge to the module's root
file. It prints one JSON document:

  files      every .zig file under src/
  edges      every [from, to] import edge between those files
  roots      the libfx roots that exist
  cli_side   the files on the CLI side
  doors      for each module with a front door: the door, the module's files,
             and the edges from outside the module that end past the door
  crossings  the first crossings: edges from a file libfx reaches through
             engine files only into a CLI-side file

The reader refuses a tree whose src/ is a symlink, holds a symlinked folder,
or holds a .zig name that is not a regular file (a symlink, pipe, or device),
and exits 2 and names it, before it reads any file: the compiler follows a
symlink, so skipping one could hide an edge, and following one could read
outside the tree. A name that does not end in .zig is never read, so the
reader lets it be, also when it is a symlink. It also exits 2 and names the
folder or file when a folder under src/ cannot be read or searched, or a .zig
file cannot be read: an edge could hide in either, and a folder that cannot
be searched shows its names but not which of them are symlinked folders.

The walk stops at the CLI side, so an engine file that libfx reaches only
through a CLI file is not walked, and cutting a crossing removes everything
libfx reached through it. tests/tla/import_rules/ImportRules.tla states the
rules these lists feed, and tests/tla/drivers/import_rules/driver.ts checks
two commits' graphs against it. scripts/zig_imports.py lists the calls it
reads for the scripts/check-*-boundary.sh checks.

Usage:
  python3 scripts/import_graph.py [<repo-root>]
"""

from __future__ import annotations

import bisect
import json
import os
import pathlib
import posixpath
import re
import stat
import sys
from collections.abc import Iterable, Iterator, Sequence
from typing import NamedTuple

LIBFX_ROOTS = ("src/napi_core_main.zig", "src/wasm_core_main.zig")
CLI_DIRECTORIES = ("src/cli/", "src/core/app/", "src/core/cli/", "src/ui/")
CLI_FILES = ("src/main.zig", "src/wasm_term_main.zig")
# Each module folder and its front door: outside code imports only the door.
DOORS = {
    "src/core/agents": "src/core/agents/agents.zig",
    "src/core/compactor": "src/core/compactor/compactor.zig",
    "src/core/indexer": "src/core/indexer/indexer.zig",
    "src/core/recovery": "src/core/recovery/recovery.zig",
    "src/core/session_manager": "src/core/session_manager/api.zig",
    "src/core/workspace_trust": "src/core/workspace_trust/workspace_trust.zig",
}
# The named imports that build.zig defines with addImport, and the root file
# of each. scripts/tests/test_import_graph.py fails when build.zig names one
# that neither list holds.
BUILD_MODULES = {
    "benchmark_exports": "src/benchmark_exports.zig",
    "file_index": "src/benchmark_exports.zig",
    "fuzz_seed": "src/fuzz_seed.zig",
    "session_manager": "src/core/session_manager/api.zig",
}
# The named imports whose module build.zig generates (build options, fuzz
# inputs, test paths) or translates from C, so no file in src/ is their root.
GENERATED_MODULES = ("build_options", "fuzz_corpus", "node_api", "test_paths")
IMPORT_PATTERN = re.compile(r'@import\s*\(\s*"((?:[^"\\\n]|\\.)+)"\s*,?\s*\)')
# The start of an @import call whose end is on a later line.
IMPORT_PREFIX = re.compile(r'@import\s*(?:\(\s*(?:"(?:[^"\\\n]|\\.)*(?:"\s*(?:,\s*)?)?)?)?')
# The escapes a Zig string literal allows; any other is a compile error.
STRING_ESCAPE = re.compile(r'\\(?:x([0-9a-fA-F]{2})|u\{([0-9a-fA-F]+)\}|([nrt\\\'"]))')
SIMPLE_ESCAPES = {"n": b"\n", "r": b"\r", "t": b"\t", "\\": b"\\", "'": b"'", '"': b'"'}
# A string or char literal, which is kept so that a // or \\ in it starts no
# comment, or a // comment or a \\ multiline string line, which is dropped.
LITERAL_OR_COMMENT = re.compile(r'("(?:[^"\\\n]|\\.)*"|\'(?:[^\'\\\n]|\\.)*\')|//[^\n]*|\\\\[^\n]*')

Edge = tuple[str, str]


def is_cli(path: str) -> bool:
    return path in CLI_FILES or path.startswith(CLI_DIRECTORIES)


def module_of(path: str) -> str | None:
    for folder in DOORS:
        if path.startswith(folder + "/"):
            return folder
    return None


def code_text(line: str) -> str:
    """The line without its `//` comment or `\\\\` multiline string."""
    return LITERAL_OR_COMMENT.sub(r"\1", line)


def literal_spans(line: str) -> tuple[list[int], list[int]]:
    """The starts and the ends of the string and char literals in `line`."""
    spans = [match.span(1) for match in LITERAL_OR_COMMENT.finditer(line) if match.group(1)]
    return [start for start, _ in spans], [end for _, end in spans]


def line_end(text: str, start: int) -> int:
    end = text.find("\n", start)
    return len(text) if end < 0 else end


def string_text(body: str) -> str | None:
    """The text of a Zig string literal whose body, between its quotes, is
    `body`, with its escapes decoded as std.zig.string_literal does, or None
    when an escape is one that Zig rejects."""
    text = bytearray()
    at = 0
    while (slash := body.find("\\", at)) >= 0:
        text += body[at:slash].encode("utf-8")
        escape = STRING_ESCAPE.match(body, slash)
        if not escape:
            return None
        byte, code_point, simple = escape.groups()
        if byte:
            text.append(int(byte, 16))
        elif code_point:
            value = int(code_point, 16)
            if value > 0x10FFFF or 0xD800 <= value <= 0xDFFF:
                return None
            text += chr(value).encode("utf-8")
        else:
            text += SIMPLE_ESCAPES[simple]
        at = escape.end()
    text += body[at:].encode("utf-8")
    # os.walk names a file that is not UTF-8 with the same surrogates.
    return text.decode("utf-8", "surrogateescape")


def read_call(text: str, code: str, at: int, end: int) -> tuple[str, int] | None:
    """The string of the @import call at `at` in `code`, the code of the line
    that ends at `end` in `text`, as written between its quotes, and the end
    of the call's last line in `text`; None when it is not a whole call."""
    match = IMPORT_PATTERN.match(code, at)
    if match:
        return match.group(1), end
    if not IMPORT_PREFIX.fullmatch(code, at):
        return None
    # The call goes on, as zig fmt writes a long one. Each next line that
    # holds code adds a token, and a call has only a few, so the call is read
    # again only a few times. A blank line only adds space between tokens,
    # or ends an open string, which the next line with code ends as well.
    call = code[at:]
    while end < len(text):
        next_end = line_end(text, end + 1)
        more = code_text(text[end + 1 : next_end])
        end = next_end
        if not more.strip():
            continue
        call += "\n" + more
        match = IMPORT_PATTERN.match(call)
        if match:
            return match.group(1), end
        if not IMPORT_PREFIX.fullmatch(call):
            return None
    return None


class ImportCall(NamedTuple):
    line: int
    last_line: int
    path: str


def import_calls(text: str) -> Iterator[ImportCall]:
    """Every whole @import call in `text`: the line of its @import, the line
    where it ends, and its path with the string escapes decoded."""
    # A comment, string, or char literal never spans lines in Zig, so only the
    # lines of an @import call need their comments dropped, once for each line.
    first, end, code = 0, -1, ""
    literal_starts: list[int] = []
    literal_ends: list[int] = []
    line, counted = 1, 0
    start = text.find("@import")
    while start >= 0:
        if start > end:
            first = text.rfind("\n", 0, start) + 1
            end = line_end(text, start)
            code = code_text(text[first:end])
            literal_starts, literal_ends = literal_spans(text[first:end])
            line += text.count("\n", counted, first)
            counted = first
        # An @import inside a string, such as "@import(", is text, not a call.
        literal = bisect.bisect_right(literal_starts, start - first) - 1
        in_literal = literal >= 0 and start - first < literal_ends[literal]
        if not in_literal and code.startswith("@import", start - first):
            call = read_call(text, code, start - first, end)
            path = string_text(call[0]) if call else None
            if path is not None:
                yield ImportCall(line, line + text.count("\n", end, call[1]), path)
        start = text.find("@import", start + 1)


def import_targets(text: str) -> Iterator[str]:
    """The paths of the calls in `text` that can be edges: a .zig file, or a
    module that build.zig names."""
    for call in import_calls(text):
        if call.path.endswith(".zig") or call.path in BUILD_MODULES:
            yield call.path


def edge_target(path: str, target: str) -> str | None:
    """The file that `path` imports with the call path `target`: a .zig path
    resolved against its folder, or a named module's root file. None for a
    module with no file in src/, such as std."""
    if target in BUILD_MODULES:
        return BUILD_MODULES[target]
    if target.endswith(".zig"):
        return posixpath.normpath(posixpath.join(posixpath.dirname(path), target))
    return None


class TreeError(Exception):
    """The tree holds something the reader refuses to read."""


def checked_path(repo_root: pathlib.Path, path: str) -> tuple[str, int]:
    """`path`, a path in `repo_root` as a caller gave it, with its `.` and `..`
    resolved, and the mode of the file or folder it names. Each component is
    checked with os.lstat before the next one, and before a `..` after it is
    resolved, so a missing or symlinked component, or a path that leaves
    `repo_root`, raises TreeError before anything under it is read."""
    if not path:
        raise TreeError("an empty path names no file or folder")
    if posixpath.isabs(path):
        raise TreeError(f"{path}: names a file or folder outside the tree")
    parts = [part for part in path.split("/") if part not in ("", ".")]
    kept: list[str] = []
    mode = stat.S_IFDIR
    for index, part in enumerate(parts):
        if part == "..":
            if not kept:
                raise TreeError(f"{path}: names a file or folder outside the tree")
            kept.pop()
            mode = stat.S_IFDIR
            continue
        kept.append(part)
        prefix = "/".join(kept)
        try:
            mode = os.lstat(repo_root / prefix).st_mode
        except FileNotFoundError:
            raise TreeError(f"{path}: no such file or folder") from None
        except OSError as error:
            raise TreeError(f"{path}: {error.strerror}") from None
        if stat.S_ISLNK(mode):
            raise TreeError(f"not a regular file or folder (a symlink, pipe, or device): {prefix}")
        if index < len(parts) - 1 and not stat.S_ISDIR(mode):
            raise TreeError(f"{path}: {prefix} is not a folder")
    if not kept:
        raise TreeError(f"{path}: names no file or folder in the tree")
    # A trailing / or /. names a folder, so a file there is refused, as POSIX
    # refuses it with ENOTDIR.
    if path.split("/")[-1] in ("", ".") and not stat.S_ISDIR(mode):
        raise TreeError(f"{path}: {'/'.join(kept)} is not a folder")
    return "/".join(kept), mode


def zig_files(repo_root: pathlib.Path, top: str = "src") -> list[str]:
    """Every .zig file in the folder `top` of `repo_root`, by its path from
    `repo_root`. Raises TreeError for a symlink, or a .zig name that is not a
    regular file, in it or on the way to it, and for a folder in it that it
    cannot read or search."""
    # os.walk follows its own top even with followlinks=False, so every
    # component of top is checked before the walk starts.
    top, mode = checked_path(repo_root, top)
    if not stat.S_ISDIR(mode):
        raise TreeError(f"{top}: not a folder")
    found: list[str] = []
    refused: list[str] = []

    def unreadable(error: OSError) -> None:
        name = os.path.relpath(error.filename, repo_root) if error.filename else top
        raise TreeError(f"{name}: {error.strerror}")

    def mode_of(path: str, shown: str) -> int:
        try:
            return os.lstat(path).st_mode
        except OSError as error:
            raise TreeError(f"{shown}: {error.strerror}") from None

    for folder, folders, names in os.walk(repo_root / top, onerror=unreadable):
        relative = pathlib.Path(folder).relative_to(repo_root).as_posix()
        # The walk lists a folder it can read but not search without the
        # kinds of its names, so a symlinked folder there would pass as a name.
        mode_of(os.path.join(folder, "."), relative)
        for name in folders:
            if stat.S_ISLNK(mode_of(os.path.join(folder, name), f"{relative}/{name}")):
                refused.append(f"{relative}/{name}")
        for name in names:
            if not name.endswith(".zig"):
                continue
            if stat.S_ISREG(mode_of(os.path.join(folder, name), f"{relative}/{name}")):
                found.append(f"{relative}/{name}")
            else:
                refused.append(f"{relative}/{name}")
    if refused:
        raise TreeError(f"not a regular file or folder (a symlink, pipe, or device): {', '.join(sorted(refused))}")
    return sorted(found)


def read_source(repo_root: pathlib.Path, path: str) -> str:
    """The text of the file `path` in `repo_root`. Raises TreeError naming it
    when it cannot be read."""
    try:
        return (repo_root / path).read_text(encoding="utf-8", errors="replace")
    except OSError as error:
        raise TreeError(f"{path}: {error.strerror}") from None


def import_edges(repo_root: pathlib.Path, files: Sequence[str]) -> list[Edge]:
    known = set(files)
    edges = set()
    for path in files:
        text = read_source(repo_root, path)
        for target in import_targets(text):
            resolved = edge_target(path, target)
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
    try:
        data = graph(repo_root)
    except TreeError as error:
        sys.stderr.write(f"{repo_root}: {error}\n")
        return 2
    json.dump(data, sys.stdout, indent=1)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
