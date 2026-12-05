"""How every repository script reads Zig source as text.

Zig reads a file's bytes and ends a line only at a line feed. So a script
reads the bytes, decodes them as UTF-8 with each byte that is not UTF-8 held
as a surrogate, as os.fsdecode and scripts/zig_facts.py hold it, and cuts
lines only at a line feed. read_text() would decode with the locale's
encoding and turn a lone carriage return into a line feed, and
str.splitlines() also breaks at U+2028, U+0085, a form feed, and others, so
either would number the lines after one unlike Zig.
"""

from __future__ import annotations

from pathlib import Path


def decode(data: bytes) -> str:
    """The text of Zig source `data`, each byte that is not UTF-8 kept as a
    surrogate, so it encodes back to the same byte."""
    return data.decode("utf-8", "surrogateescape")


def read(path: Path) -> str:
    """The text of the Zig file `path`, as `decode` gives it."""
    return decode(path.read_bytes())


def lines(text: str) -> list[str]:
    """The lines of Zig source `text`, cut only at a line feed, as Zig counts
    them. A carriage return before a line feed stays at its line's end."""
    return text.split("\n")
