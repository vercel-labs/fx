"""List the @import calls of Zig files as the import graph reader reads them.

For each .zig file at or under each path, prints one line for each @import
call that scripts/import_graph.py reads: also a call that zig fmt writes over
several lines, one with comments between its tokens, or one with string
escapes in its path, but never an @import in a comment or a multiline string.

  <file>:<line>:@import("<path>")

<line> is the line of the call's @import, and <path> is its path with the
escapes decoded, so a check matches these lines with the patterns it would
use on the source. The scripts/check-*-boundary.sh checks read their imports
here.

With --edges, each line is

  <file>:<line>:<last line>:<target>

where <last line> is the line where the call ends, and <target> is the file
the call imports, as the import graph reader resolves an edge, or the module
name for a module with no file, such as std.

A folder is given relative to the current folder; a file may be given either
way. The list exits 2 and names the path when a path does not exist, is a
symlink or a .zig name that is not a regular file, or holds an import path
with a quote, a backslash, or a control character, which a line cannot show.

Usage:
  python3 scripts/zig_imports.py [--edges] <path>...
"""

from __future__ import annotations

import json
import os
import pathlib
import posixpath
import stat
import sys
from collections.abc import Sequence

# Run as a script, so its own folder, scripts/, is on the import path.
import import_graph as reader


def files_at(path: str) -> list[str]:
    """The .zig files at or under `path`: the file itself, or each .zig file
    in the folder. Raises reader.TreeError for what the reader refuses."""
    normal = posixpath.normpath(path)
    try:
        mode = os.lstat(normal).st_mode
    except FileNotFoundError:
        raise reader.TreeError(f"{path}: no such file or folder") from None
    except OSError as error:
        raise reader.TreeError(f"{path}: {error.strerror}") from None
    if stat.S_ISREG(mode):
        return [normal]
    if not stat.S_ISDIR(mode):
        raise reader.TreeError(f"not a regular file or folder (a symlink, pipe, or device): {path}")
    if posixpath.isabs(normal) or normal == ".." or normal.startswith("../"):
        raise reader.TreeError(f"{path}: a folder must be inside the current folder")
    return reader.zig_files(pathlib.Path(), normal)


def shown_whole(path: str) -> bool:
    """Whether a line shows `path` as it is, with no quote, backslash, control
    character, or byte that is not UTF-8 in it."""
    return not any(char in '"\\' or ord(char) < 0x20 or ord(char) == 0x7F or 0xD800 <= ord(char) <= 0xDFFF for char in path)


def import_lines(files: Sequence[str], edges: bool) -> list[str]:
    lines = []
    for path in files:
        try:
            text = pathlib.Path(path).read_text(encoding="utf-8", errors="replace")
        except OSError as error:
            raise reader.TreeError(f"{path}: {error.strerror}") from None
        for call in reader.import_calls(text):
            if not shown_whole(call.path):
                raise reader.TreeError(f"{path}:{call.line}: an import path that a line cannot show: {json.dumps(call.path)}")
            if edges:
                lines.append(f"{path}:{call.line}:{call.last_line}:{reader.edge_target(path, call.path) or call.path}")
            else:
                lines.append(f'{path}:{call.line}:@import("{call.path}")')
    return lines


def main(argv: Sequence[str] | None = None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    edges = args[:1] == ["--edges"]
    paths = args[1:] if edges else args
    if not paths or any(path.startswith("-") for path in paths):
        sys.stderr.write(__doc__)
        return 2
    try:
        files = list(dict.fromkeys(file for path in paths for file in files_at(path)))
        lines = import_lines(files, edges)
    except reader.TreeError as error:
        sys.stderr.write(f"{error}\n")
        return 2
    sys.stdout.write("".join(f"{line}\n" for line in lines))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
