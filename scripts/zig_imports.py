"""The one reader of Zig imports that every repository script uses.

It finds each @import the way Zig reads the source. It reads each file from
start to end as Zig's tokenizer does, so a comment, a string, a char literal,
or a multiline string is read whole wherever it starts and an @import inside
one never counts, while space or comments may sit between @import, its
bracket, and its path. An import inside a test block or a comptime branch
counts too. A path's string escapes are decoded as Zig decodes them.

The libfx boundary check, the unit test shards, and the unused import check
import it, and scripts/zig-imports.sh runs it for the module boundary checks:

    python3 scripts/zig_imports.py -- FILE...

prints each import of each file on one line as path:line:@import("target"),
where line is the line of its @import and target is the decoded path. A file
it cannot read, or one that is not UTF-8, stops it with exit status 2.
"""

from __future__ import annotations

import re
import sys
import unicodedata

# What Zig allows between two tokens: space and line comments. A comment runs
# to the end of its line, so the import below can't end one early and match
# text inside it. Two gaps never sit side by side, as in `{GAP},?{GAP}`: a run
# of space could then be split between them in every way, which is quadratic.
# Only a space, a tab, a carriage return, or a line feed, as Zig's tokenizer
# reads white space: Zig rejects any other, such as a form feed or a no-break
# space.
GAP = r"(?:[ \t\r\n]|//[^\n]*(?![^\n]))*"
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
    surrogate, stays as written, so the path names no file."""

    def escape_bytes(match: re.Match[str]) -> bytes:
        escape = match.group(1)
        if escape[0] == "x" and len(escape) == 3:
            return bytes([int(escape[1:], 16)])
        if escape[0] == "u" and len(escape) > 1:
            code_point = int(escape[2:-1], 16)
            if code_point <= 0x10FFFF and not 0xD800 <= code_point <= 0xDFFF:
                return chr(code_point).encode("utf-8")
            return match.group(0).encode("utf-8")
        return SIMPLE_ESCAPES.get(escape, match.group(0)).encode("utf-8")

    out = bytearray()
    written = 0
    for match in ESCAPE.finditer(literal):
        out += literal[written : match.start()].encode("utf-8")
        out += escape_bytes(match)
        written = match.end()
    out += literal[written:].encode("utf-8")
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


def listed(path: str) -> str:
    """`path` as one line of the list prints it: a quote, a backslash, or a
    control character, which no file name in the repository holds, is written
    as a Zig escape, `\\xNN` below U+0080 and `\\u{NN}` from there, so the
    line stays one line and its quotes close it."""

    def shown(char: str) -> str:
        if char not in '"\\' and unicodedata.category(char) != "Cc":
            return char
        code = ord(char)
        return f"\\x{code:02x}" if code < 0x80 else f"\\u{{{code:x}}}"

    return "".join(shown(char) for char in path)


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


def main(argv: list[str] | None = None) -> int:
    # Every argument is a file name, never an option, so a name such as `-` is
    # read as a file too.
    paths = sys.argv[1:] if argv is None else argv
    if paths[:1] == ["--"]:
        paths = paths[1:]
    out = sys.stdout.buffer
    for path in paths:
        try:
            with open(path, encoding="utf-8", newline="") as file:
                text = file.read()
        except UnicodeDecodeError:
            print(f"zig-imports: cannot read {display(path)}: it is not UTF-8", file=sys.stderr)
            return 2
        except OSError as error:
            print(f"zig-imports: cannot read {display(path)}: {display(error.strerror or str(error))}", file=sys.stderr)
            return 2
        for line, target in import_paths(text):
            # A name or a decoded path that is not UTF-8 goes out as its bytes.
            out.write(f'{path}:{line}:@import("{listed(target)}")\n'.encode("utf-8", "surrogateescape"))
    out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
