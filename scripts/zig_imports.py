"""The one reader of Zig imports that every repository script uses.

It finds each @import the way Zig reads the source. It reads each file from
start to end as Zig's tokenizer does, so a comment, a string, a char literal,
or a multiline string is read whole wherever it starts and an @import inside
one never counts, while space or comments may sit between @import, its
bracket, and its path. An import inside a test block or a comptime branch
counts too. A path's string escapes are decoded as Zig decodes them.

It also holds the one rule for the file an import path names
(`import_path`, `real_path`), so every check reads a path as its exact bytes
and applies its rule to the same file Zig reads.

The module boundary checks (scripts/check_boundaries.py), the libfx boundary
check, the unit test shards, and the unused import check import it.
"""

from __future__ import annotations

import posixpath
import re
from pathlib import Path

# The white space Zig's tokenizer reads: a space, a tab, a carriage return, or
# a line feed. Zig rejects any other, such as a form feed or a no-break space.
# Every repository script that reads Zig tokens takes it from here.
WHITESPACE = r"[ \t\r\n]"
# What Zig allows between two tokens: white space and line comments. A comment
# runs to the end of its line, so the import below can't end one early and
# match text inside it. Two gaps never sit side by side, as in
# `{GAP},?{GAP}`: a run of space could then be split between them in every
# way, which is quadratic.
GAP = rf"(?:{WHITESPACE}|//[^\n]*(?![^\n]))*"
STRING = r'"(?:[^"\\\n]|\\.)*"'
# A string, char literal, or quoted name that is not closed on its line runs
# to the line's end, where Zig reports it, so the next line is read as code. A
# closed-only pattern would retry from each quote inside it, which is
# quadratic on a long line.
OPEN_STRING = r'"(?:[^"\\\n]|\\.?)*(?:"|$)'
OPEN_CHAR = r"'(?:[^'\\\n]|\\.?)*(?:'|$)"
# One step of reading Zig source, tried in this order at each position: an
# import call, or one whole token that may hold the text of one (a comment, a
# multiline string line, a string, a char literal, a quoted name, any other
# builtin), or a run of text that can't start any of them. No string, char
# literal, or comment runs past its line.
SOURCE = re.compile(
    rf"""
    (?P<import>@import(?![A-Za-z0-9_]){GAP}\({GAP}(?P<path>{STRING}){GAP}(?:,{GAP})?\))
    | //[^\n]*
    | \\\\[^\n]*
    | {OPEN_STRING}
    | {OPEN_CHAR}
    | @{OPEN_STRING}
    | @[A-Za-z_][A-Za-z0-9_]*
    | [^"'/\\@]+
    | .
    """,
    re.VERBOSE | re.MULTILINE,
)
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


def import_paths(text: str) -> list[tuple[int, str]]:
    """Each (line, path) of an @import("path") in Zig source `text`, path decoded."""
    found = []
    line = 1
    counted = 0
    for match in SOURCE.finditer(text):
        if match.group("import") is None:
            continue
        line += text.count("\n", counted, match.start())
        counted = match.start()
        found.append((line, string_value(match.group("path")[1:-1])))
    return found


def display(text: str) -> str:
    """`text` made safe to print to a terminal: a decoded import path and a
    path from the repository are outside text, so their control bytes and the
    bytes that are not UTF-8 are written as \\xNN and cannot drive it. This is
    the rule of `display` in `.fx/skills/zig/scripts/zig_source.py`."""
    out = []
    for ch in text:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            out.append(f"\\x{o - 0xDC00:02x}")
        elif o < 0x20 or 0x7F <= o < 0xA0:
            out.append(f"\\x{o:02x}")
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
