"""Fail CI when a Zig declaration under src/ is never used, or is `pub` but only its own file uses it.

Both are dead weight that agents copy: an unused declaration is dead code, and
a needless `pub` says that other files depend on a name that they never use
(docs/reference.md: use `pub` only for declarations used outside the file).

scripts/zig_facts.py reads every tracked Zig file with Zig's own parser, so a
name in a comment never counts as a use. A name inside a string literal counts
as a use from that file, because @field, @hasDecl, and std.meta.hasFn find a
declaration by a string.

Unused: a top-level declaration, or a function at any depth, outside tests,
whose name occurs nowhere but at the declarations of that name, in no string
literal, and nowhere in the Zig standard library, which can call a name such as
`format`, `jsonParse`, or a panic handler that the repository never names.
`export` and `extern` declarations stay: the linker or C uses them.

Needless `pub`: a top-level `pub` declaration whose name occurs in no other
tracked Zig file, as code or in a string literal, and nowhere in the standard
library. std finds `main`, `panic`, `std_options`, `format`, and
`jsonStringify` with @hasDecl, which sees only `pub` declarations of another
file, so dropping `pub` there would change behavior with no compile error.

Reflection finds declarations by names the source never spells out, so:
- A file that lists declarations (a `declarations(` call, as in
  std.meta.declarations under any alias, or `.decls`) keeps all of its
  declarations, and the files it imports and the files that import it keep
  their `pub` ones, which are the ones a listing sees.
- Files around a std.testing.refAllDecls call, which compiles every `pub`
  declaration of a type, keep their `pub` too.
- A name that @hasDecl, @hasField, @field, or hasFn looks up can be built in
  the call's arguments, or in the value of a const or var or the body of a
  function those arguments name. There, outside tests, every string literal
  joined with `++`, every const or var holding one string literal that the
  call joins with `++` (`prefix ++ ev`), and every std.fmt.comptimePrint
  format such as `"on{s}"` gives name parts: a declaration whose name starts with a leading part
  (`"get" ++ name` reaches `getCircle`), ends with a trailing one, or holds a
  middle one (`a ++ "Mid" ++ b`) is used and keeps its `pub`. A part holds a
  letter and only name characters, so sentences and `"_"` give none, and is at
  least 2 characters long, or 3 in the middle.

A wrong finding blocks good code, while a missed one only leaves dead weight,
so every doubt counts as a use: a name declared twice is used as soon as it
occurs once more anywhere, and a name that a local variable or a field shares
is used.

Run from the repository root: python3 -m scripts.check_declaration_use
"""

from __future__ import annotations

import argparse
import bisect
import posixpath
import re
import shutil
import sys
from collections import Counter, defaultdict
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path

from scripts import zig_facts
from scripts.check_unused_imports import tracked_zig_files
from scripts.zig_imports import display

SOURCE_DIR = "src/"
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
LINKED = re.compile(r"\s*(pub\s+)?(export|extern)\b")
PUB = re.compile(r"\s*pub\b")
LISTS_DECLS = re.compile(r"\bdeclarations\s*\(|\.decls\b")
COMPILES_DECLS = re.compile(r"\brefAllDecls\s*\(")
FINDS_BY_NAME = re.compile(r"(?:@hasDecl|@hasField|@field|\bhasFn)\s*\(")
STRING = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
MULTILINE = re.compile(r"(?m)^[ \t]*\\\\[^\n]*(?:\n[ \t]*\\\\[^\n]*)*")
PLACEHOLDER = re.compile(r"\{[^{}]*\}")
COMPTIME_FORMAT = re.compile(r"\bcomptimePrint\s*\(\s*$")
NAME_PIECE = re.compile(r"[A-Za-z0-9_]*[A-Za-z][A-Za-z0-9_]*")
JOIN_WINDOW = 64
# A one-letter part, such as the "s" of `name ++ "s"`, would make every name that
# starts or ends with that letter count as used; a short middle part would match
# almost any name.
MIN_EDGE_PART = 2
MIN_MIDDLE_PART = 3
NOT_A_FILE = {"std", "builtin", "root", "build_options"}


@dataclass(frozen=True, order=True)
class Finding:
    path: str
    line: int
    name: str


def std_names() -> set[str]:
    """Every name in the Zig standard library's source, found through `zig env`'s std_dir."""
    zig = shutil.which("zig")
    if zig is None:
        raise zig_facts.FactsError("zig is not on PATH; the check reads the standard library's names")
    env = zig_facts.zig_run([zig, "env"], zig_facts.ZIG_ENV_SECONDS)
    if env.returncode != 0:
        raise zig_facts.FactsError(zig_facts.failed("zig env", env.returncode, env.stderr))
    std_dir = zig_facts.zon_string(env.stdout.decode("utf-8", "surrogateescape"), "std_dir")
    if std_dir is None:
        raise zig_facts.FactsError("zig env names no std_dir")
    names: set[str] = set()
    for path in Path(std_dir).rglob("*.zig"):
        names.update(WORD.findall(path.read_bytes().decode("utf-8", "surrogateescape")))
    if not names:
        raise zig_facts.FactsError(f"no Zig source under std_dir {std_dir}")
    return names


@dataclass(frozen=True)
class NameParts:
    """Parts of declaration names that reflection builds: how a built name starts, ends, or
    what it holds in the middle."""

    starts: frozenset[str] = frozenset()
    ends: frozenset[str] = frozenset()
    middles: frozenset[str] = frozenset()

    def match(self, name: str) -> bool:
        return (
            any(name.startswith(part) for part in self.starts)
            or any(name.endswith(part) for part in self.ends)
            or any(part in name for part in self.middles)
        )


def in_tests(fact: zig_facts.Facts, text: str) -> Callable[[int], bool]:
    """Whether the byte at an offset of `text` lies in a test or in a function a test holds."""
    line_starts = [0] + [index + 1 for index, char in enumerate(text) if char == "\n"]
    tests = [(first, last) for first, last, _name in fact.tests]
    spans = [(span.start, span.end) for span in fact.fn_spans or () if span.in_test]

    def holds(offset: int) -> bool:
        line = bisect.bisect_right(line_starts, offset)
        return any(first <= line <= last for first, last in tests) or any(start <= offset < end for start, end in spans)

    return holds


def closing_paren(code: str, open_paren: int) -> int:
    """The offset of the parenthesis that closes the one at `open_paren` in `code`, whose
    comments, strings, and character literals are blanked."""
    depth = 0
    for index in range(open_paren, len(code)):
        if code[index] == "(":
            depth += 1
        elif code[index] == ")":
            depth -= 1
            if depth == 0:
                return index
    return len(code)


def lookup_regions(fact: zig_facts.Facts) -> tuple[list[tuple[int, int]], list[tuple[int, int]]]:
    """Where a file builds the names it looks up: the arguments of each @hasDecl, @hasField,
    @field, or hasFn call, and apart from them the value of each const or var and the body
    of each function those arguments name."""
    code = fact.code or ""
    calls: list[tuple[int, int]] = []
    named: set[str] = set()
    for call in FINDS_BY_NAME.finditer(code):
        end = closing_paren(code, call.end() - 1)
        calls.append((call.end(), end))
        named.update(WORD.findall(code[call.end() : end]))
    built = [(binding.start, binding.end) for binding in fact.bindings or () if binding.name in named]
    built.extend((span.start, span.end) for span in fact.fn_spans or () if span.name in named)
    return calls, built


def literals_in(text: str, start: int, end: int) -> list[tuple[int, int, str]]:
    """Each string literal in text[start:end] as its first byte, the byte after it, and its
    text; a multiline literal's lines are joined with newlines."""
    found = [(literal.start(), literal.end(), literal.group(1)) for literal in STRING.finditer(text, start, end)]
    for block in MULTILINE.finditer(text, text.rfind("\n", 0, start) + 1, end):
        first = block.start() + len(block.group()) - len(block.group().lstrip())
        if first >= start:
            found.append((first, block.end(), "\n".join(line.strip()[2:] for line in block.group().split("\n"))))
    return found


def sole_literal(text: str, start: int, end: int) -> str | None:
    """The text of the string literal that is all of text[start:end], or None."""
    found = literals_in(text, start, end)
    if len(found) != 1:
        return None
    first, after, value = found[0]
    return value if text[start:end].strip() == text[first:after].strip() else None


def name_parts(facts: Mapping[str, zig_facts.Facts], sources: Mapping[str, str]) -> NameParts:
    """The parts of the names files look up by a built name, outside tests: string literals
    joined with `++` in a lookup region, consts and vars whose value is a string literal
    joined with `++` in a lookup call, and the text around `{...}` in a comptimePrint
    format, when they could be part of a name."""
    starts: set[str] = set()
    ends: set[str] = set()
    middles: set[str] = set()

    def add(value: str, joined_before: bool, joined_after: bool, formatted: bool) -> None:
        pieces = PLACEHOLDER.split(value) if formatted else [value]
        if len(pieces) == 1 and not (joined_before or joined_after):
            return
        if not all(piece == "" or NAME_PIECE.fullmatch(piece) for piece in pieces):
            return
        for index, piece in enumerate(pieces):
            at_start = index == 0 and not joined_before
            at_end = index == len(pieces) - 1 and not joined_after
            if at_start and at_end:
                continue
            if (at_start or at_end) and len(piece) >= MIN_EDGE_PART:
                (starts if at_start else ends).add(piece)
            elif not (at_start or at_end) and len(piece) >= MIN_MIDDLE_PART:
                middles.add(piece)

    for path, fact in facts.items():
        calls, built = lookup_regions(fact)
        if not calls:
            continue
        text = sources[path]
        code = fact.code or ""
        in_test = in_tests(fact, text)

        def joins(first: int, after: int) -> tuple[bool, bool]:
            before = code[max(0, first - JOIN_WINDOW) : first].rstrip()
            return before.endswith("++"), code[after : after + JOIN_WINDOW].lstrip().startswith("++")

        seen: set[int] = set()
        for start, end in calls + built:
            for first, after, value in literals_in(text, start, end):
                if first in seen or in_test(first):
                    continue
                seen.add(first)
                formatted = COMPTIME_FORMAT.search(code[max(0, first - JOIN_WINDOW) : first]) is not None
                add(value, *joins(first, after), formatted)
        values: dict[str, str] = {}
        for binding in fact.bindings or ():
            value = None if in_test(binding.start) else sole_literal(text, binding.start, binding.end)
            if value is not None:
                values[binding.name] = value
        for start, end in calls:
            if in_test(start):
                continue
            for word in WORD.finditer(code, start, end):
                if word.group() in values and code[word.start() - 1 : word.start()] != ".":
                    add(values[word.group()], *joins(word.start(), word.end()), False)
    return NameParts(frozenset(starts), frozenset(ends), frozenset(middles))


def imported_files(path: str, fact: zig_facts.Facts, by_stem: Mapping[str, set[str]]) -> set[str]:
    """The tracked files `path` imports: by relative path, or by module name, as every
    tracked file with that stem, since only the build knows which one a name means."""
    files: set[str] = set()
    for _line, target in fact.imports:
        if target.endswith(".zig"):
            files.add(posixpath.normpath(posixpath.join(posixpath.dirname(path), target)))
        elif target not in NOT_A_FILE:
            files.update(by_stem.get(target, ()))
    return files


def around(listing: set[str], imports: Mapping[str, set[str]]) -> set[str]:
    """The `listing` files, the files they import, and the files that import them."""
    near = set(listing)
    for path, targets in imports.items():
        if path in listing:
            near.update(targets)
        elif targets & listing:
            near.add(path)
    return near


def find(facts: Mapping[str, zig_facts.Facts], sources: Mapping[str, str], std: set[str]) -> tuple[list[Finding], list[Finding]]:
    """The unused declarations and the needless `pub` declarations under src/.

    `facts` holds each tracked Zig file read with its names, strings, and code,
    `sources` each file's text, and `std` the standard library's names."""
    occurrences: Counter[str] = Counter()
    files_naming: defaultdict[str, set[str]] = defaultdict(set)
    sites: defaultdict[str, set[tuple[str, int]]] = defaultdict(set)
    for path, fact in facts.items():
        for name_at in fact.names or ():
            occurrences[name_at.name] += 1
            files_naming[name_at.name].add(path)
        for word in set(WORD.findall(fact.strings or "")):
            files_naming[word].add(path)
        for first, _last, is_test, _reach, name in fact.decls:
            if name is not None and not is_test:
                sites[name].add((path, first))
        for span in fact.fn_spans or ():
            if not span.in_test:
                sites[span.name].add((path, span.line))
    strings_naming = {word for fact in facts.values() for word in WORD.findall(fact.strings or "")}
    parts = name_parts(facts, sources)

    def built_by_reflection(name: str) -> bool:
        return parts.match(name)

    def unused(name: str) -> bool:
        return occurrences[name] <= len(sites[name]) and name not in strings_naming and name not in std and not built_by_reflection(name)

    by_stem: defaultdict[str, set[str]] = defaultdict(set)
    for path in facts:
        by_stem[posixpath.splitext(posixpath.basename(path))[0]].add(path)
    imports = {path: imported_files(path, fact, by_stem) for path, fact in facts.items()}
    listing = {path for path, fact in facts.items() if LISTS_DECLS.search(fact.code or "")}
    compiling = {path for path, fact in facts.items() if COMPILES_DECLS.search(fact.code or "")}
    listed = around(listing, imports)
    keeps_pub = listed | around(compiling, imports)

    dead: list[Finding] = []
    needless: list[Finding] = []
    for path, fact in facts.items():
        if not path.startswith(SOURCE_DIR):
            continue
        lines = sources[path].split("\n")
        top_lines: set[int] = set()
        for first, _last, is_test, reach, name in fact.decls:
            if name is None or is_test:
                continue
            top_lines.add(first)
            if LINKED.match(lines[first - 1] if first <= len(lines) else ""):
                continue
            if path in listing or (reach and path in listed):
                continue
            if unused(name):
                dead.append(Finding(path, first, name))
            elif reach and path not in keeps_pub and name not in std and not built_by_reflection(name) and files_naming[name] <= {path}:
                needless.append(Finding(path, first, name))
        for span in fact.fn_spans or ():
            if span.in_test or span.line in top_lines or path in listing:
                continue
            line = lines[span.line - 1] if span.line <= len(lines) else ""
            if path in listed and PUB.match(line):
                continue
            if not LINKED.match(line) and unused(span.name):
                dead.append(Finding(path, span.line, span.name))
    return sorted(set(dead)), sorted(set(needless))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.parse_args(argv)
    root = Path.cwd()
    files = tracked_zig_files(root, "*.zig")
    try:
        std = std_names()
        facts = zig_facts.read(root, files, code=True, strings=True, names=True)
    except zig_facts.FactsError as error:
        print(f"The declaration check cannot read the Zig files: {display(str(error))}", file=sys.stderr)
        return 2
    broken = sorted(path for path, fact in facts.items() if fact.error)
    if broken:
        print("Files Zig cannot parse:", file=sys.stderr)
        for path in broken:
            print(f"  {display(path)}: {display(facts[path].error or '')}", file=sys.stderr)
        return 1
    sources = {path: (root / path).read_bytes().decode("utf-8", "surrogateescape") for path in files}
    dead, needless = find(facts, sources, std)
    if dead:
        print("Declarations nothing uses; delete each one:", file=sys.stderr)
        for item in dead:
            print(f"  {display(item.path)}:{item.line:d}: {display(item.name)}", file=sys.stderr)
    if needless:
        print("pub declarations that only their own file uses; drop pub from each one:", file=sys.stderr)
        for item in needless:
            print(f"  {display(item.path)}:{item.line:d}: {display(item.name)}", file=sys.stderr)
    return 1 if dead or needless else 0


if __name__ == "__main__":
    sys.exit(main())
