"""The one rule for the file a Zig @import path names, which every
repository script uses.

The imports themselves come from Zig's own parser (scripts/zig_facts.py).
This module holds the rule for the file an import path names (`import_path`,
`real_path`), so every check reads a path as its exact bytes and applies its
rule to the same file Zig reads, and `display`, which every check uses to
print outside text safely.

The module boundary checks (scripts/check_boundaries.py), the libfx boundary
check, the unit test shards, and the unused import check import it.
"""

from __future__ import annotations

import posixpath
import re
import sys
from pathlib import Path

# The white space Zig's tokenizer reads: a space, a tab, a carriage return, or
# a line feed. Zig rejects any other, such as a form feed or a no-break space.
# Every repository script that reads Zig tokens takes it from here.
WHITESPACE = r"[ \t\r\n]"
ESCAPE = re.compile(r"\\(x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)")
SIMPLE_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "'": "'"}


def string_value(literal: str) -> str:
    """The text of a Zig string literal's contents, with its escapes decoded as
    Zig reads them: `\\xNN` is one byte and `\\u{...}` is the UTF-8 of a code
    point. An escape Zig rejects, such as a code point past U+10FFFF or a
    surrogate, stays as written, so the path names no file. A byte of the
    source that is not UTF-8 stays the same byte."""

    def escape_bytes(match: re.Match[str]) -> bytes:
        escape = match.group(1)
        if escape[0] == "x" and len(escape) == 3:
            return bytes([int(escape[1:], 16)])
        if escape[0] == "u" and len(escape) > 1:
            code_point = int(escape[2:-1], 16)
            if code_point <= 0x10FFFF and not 0xD800 <= code_point <= 0xDFFF:
                return chr(code_point).encode("utf-8", "surrogateescape")
            return match.group(0).encode("utf-8", "surrogateescape")
        return SIMPLE_ESCAPES.get(escape, match.group(0)).encode("utf-8", "surrogateescape")

    out = bytearray()
    written = 0
    for match in ESCAPE.finditer(literal):
        out += literal[written : match.start()].encode("utf-8", "surrogateescape")
        out += escape_bytes(match)
        written = match.end()
    out += literal[written:].encode("utf-8", "surrogateescape")
    # Bytes that are not UTF-8 stay as the same bytes in a file name.
    return out.decode("utf-8", errors="surrogateescape")


def show_error(program: str, error: object) -> None:
    """Prints `program: error` on stderr, the error's text made safe as
    `display` makes it, since an error names outside text, such as a path."""
    print(f"{program}: {display(str(error))}", file=sys.stderr)


# Characters that change how a terminal lays out the text around them
# without showing themselves: the bidirectional marks, embeddings, overrides
# and isolates, which can make a name read as another, and the line and
# paragraph separators. They are written as \\uNNNN.
INVISIBLE_LAYOUT = frozenset((0x061C, 0x200E, 0x200F, *range(0x202A, 0x202F), *range(0x2066, 0x206A), 0x2028, 0x2029))


def display(text: str) -> str:
    """`text` made safe to print to a terminal: a decoded import path and a
    path from the repository are outside text, so their control bytes and the
    bytes that are not UTF-8 are written as \\xNN, and the characters that
    change the layout around them (INVISIBLE_LAYOUT) as \\uNNNN, so they
    cannot drive it or make it show other text. This is
    the rule of `display` in `.fx/skills/zig/scripts/zig_source.py`."""
    out = []
    for ch in text:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            out.append(f"\\x{o - 0xDC00:02x}")
        elif o < 0x20 or 0x7F <= o < 0xA0:
            out.append(f"\\x{o:02x}")
        elif o in INVISIBLE_LAYOUT:
            out.append(f"\\u{o:04x}")
        else:
            out.append(ch)
    return "".join(out)


class ImportPathError(ValueError):
    """An import path that names no file and no module, such as one that holds
    a NUL byte, which no file name and no module name holds."""


def import_path(source: str, target: str) -> str | None:
    """The path of the file that `target` names when the file `source` imports
    it, from the same root as `source`, or None when `target` names a module,
    such as std, and not a file. Zig reads a path from the folder of the file
    as it was imported, so `..` leaves that folder even when the file is a
    link. The path is as written, with its `.` and `..` parts resolved.
    Raises ImportPathError for a target that holds a NUL byte."""
    if "\0" in target:
        raise ImportPathError("an import path holds a NUL byte")
    if not target.endswith(".zig"):
        return None
    return posixpath.normpath(posixpath.join(posixpath.dirname(source), target))


def real_path(root: Path, path: str) -> str | None:
    """The path from `root`, which is resolved, of the file `path` really is,
    following every link, or None when it lies outside `root`. A file that is
    not there is named as written, its links followed as far as they go.
    Raises ImportPathError when the path leads into a link loop or a folder
    that cannot be searched, which every Python names its own way."""
    target = root / path
    try:
        try:
            real = target.resolve(strict=True)
        except (FileNotFoundError, NotADirectoryError):
            real = target.resolve()
    except RuntimeError:
        raise ImportPathError(f"{path} leads into a link loop") from None
    except OSError as error:
        raise ImportPathError(f"{path} cannot be resolved: {error.strerror or error}") from None
    return real.relative_to(root).as_posix() if real.is_relative_to(root) else None
