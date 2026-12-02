"""Fail CI when a Zig file under src/ keeps an import that it never uses.

An unused import is dead code. Zig reads a declaration only when something
names it, so the import does nothing, but it still says that the file depends
on another module, and so it hides the real shape of the code.

The check looks at each top-level private import of the form
`const name = @import("...");`, with any `.field` after the call. The import
is unused when no other token in its file names it as code. It reads each file
from start to end as Zig's tokenizer does, so a name inside a comment, a
string, a char literal, or a multiline string never counts, and `@"name"`
counts as the name. Two kinds of token can share the name without using the
import, and neither counts: a field or a label (`name:`), and a member or an
enum literal (`.name`). Zig lets no parameter, capture, or local reuse a
top-level name, so no other token can share it.

Only that one form is checked. A `pub` import is skipped, because another
file may use it. So is an import inside a function, a test, or a struct, an
import with a type (`const name: T = @import(...)`), and an import whose
value goes on past its `.field`s, such as `@import("a").f()` or
`if (c) struct {} else @import("a")`. Zig already refuses an unused local
constant.

Run from the repository root: python3 -m scripts.check_unused_imports
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

ROOT_DIR = "src"

STRING = r'"(?:[^"\\\n]|\\.)*"'
# One step of reading Zig source, tried in this order at each position.
TOKEN = re.compile(
    rf"""
    (?P<comment>//[^\n]*)
    | (?P<multiline>\\\\[^\n]*)
    | (?P<quoted>@{STRING})
    | (?P<string>{STRING})
    | (?P<char>'(?:[^'\\\n]|\\.)*')
    | (?P<builtin>@[A-Za-z_][A-Za-z0-9_]*)
    | (?P<number>[0-9][A-Za-z0-9_]*)
    | (?P<ident>[A-Za-z_][A-Za-z0-9_]*)
    | (?P<space>\s+)
    | (?P<punct>.)
    """,
    re.VERBOSE | re.DOTALL,
)


@dataclass(frozen=True)
class Token:
    kind: str
    text: str
    line: int


@dataclass(frozen=True)
class UnusedImport:
    path: str
    line: int
    name: str


def tokens(source: str) -> list[Token]:
    """The code tokens of `source`, with no space or comments. A string is one
    token, so no name inside it is read."""
    out: list[Token] = []
    line = 1
    for match in TOKEN.finditer(source):
        kind = match.lastgroup or "punct"
        text = match.group()
        if kind == "quoted":
            out.append(Token("ident", text[2:-1], line))
        elif kind in ("ident", "builtin", "punct", "string"):
            out.append(Token(kind, text, line))
        line += text.count("\n")
    return out


def top_level_imports(toks: list[Token]) -> list[int]:
    """The index of the name of each private top-level
    `const name = @import("...")` that ends at its `;`."""
    found: list[int] = []
    depth = 0
    for i, tok in enumerate(toks):
        if tok.kind == "punct" and tok.text in "{(":
            depth += 1
            continue
        if tok.kind == "punct" and tok.text in "})":
            depth -= 1
            continue
        if depth != 0 or tok.kind != "ident" or tok.text != "const":
            continue
        if i > 0 and toks[i - 1].kind == "ident" and toks[i - 1].text == "pub":
            continue
        head = toks[i + 1 : i + 7]
        if len(head) < 6:
            continue
        name, eq, call, open_paren, path, close_paren = head
        if not (
            name.kind == "ident"
            and eq.text == "="
            and call.text == "@import"
            and open_paren.text == "("
            and path.kind == "string"
            and close_paren.text == ")"
        ):
            continue
        end = i + 7
        while end + 1 < len(toks) and toks[end].text == "." and toks[end + 1].kind == "ident":
            end += 2
        if end < len(toks) and toks[end].text == ";":
            found.append(i + 1)
    return found


def is_use(toks: list[Token], i: int) -> bool:
    """Whether the name at `i` refers to a top-level declaration."""
    if i > 0 and toks[i - 1].text == ".":
        # `a..name` is a range, so the name is used. `.name` is a member or an
        # enum literal.
        return i > 1 and toks[i - 2].text == "."
    if i > 1 and toks[i - 1].text == ":" and toks[i - 2].text in ("break", "continue"):
        # `break :name` names a label.
        return False
    if i > 0 and toks[i - 1].text == "[":
        # `[name:0]u8` is an array length with a sentinel.
        return True
    # `name:` declares a field or a label.
    return not (i + 1 < len(toks) and toks[i + 1].text == ":")


def unused_in(path: str, source: str) -> list[UnusedImport]:
    toks = tokens(source)
    unused: list[UnusedImport] = []
    for decl in top_level_imports(toks):
        name = toks[decl]
        used = any(
            j != decl and tok.kind == "ident" and tok.text == name.text and is_use(toks, j)
            for j, tok in enumerate(toks)
        )
        if not used:
            unused.append(UnusedImport(path, name.line, name.text))
    return unused


def tracked_zig_files(root: Path) -> list[str]:
    listed = subprocess.run(
        ["git", "ls-files", "-z", "--", f"{ROOT_DIR}/*.zig"],
        cwd=root,
        check=True,
        capture_output=True,
    ).stdout.decode("utf-8")
    return sorted(path for path in listed.split("\0") if path)


def unused_imports(root: Path, files: list[str]) -> list[UnusedImport]:
    found: list[UnusedImport] = []
    for path in files:
        found.extend(unused_in(path, (root / path).read_text(encoding="utf-8")))
    return found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.parse_args(argv)
    root = Path.cwd()
    found = unused_imports(root, tracked_zig_files(root))
    if not found:
        return 0
    print("Unused imports; delete each line:", file=sys.stderr)
    for item in found:
        print(f"  {item.path}:{item.line}: {item.name}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
