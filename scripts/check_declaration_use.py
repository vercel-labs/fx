"""Fail CI when a Zig declaration under src/ is never used, or is `pub` but only its own file uses it.

Both are dead weight that agents copy: an unused declaration is dead code, and
a needless `pub` says that other files depend on a name that they never use
(AGENTS.md: use `pub` only for declarations used outside the file).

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
tracked Zig file, as code or in a string literal. A file the build compiles as
a root keeps its `pub` declarations, which Zig itself looks up, and so does a
file that lists declarations with std.testing.refAllDecls,
std.meta.declarations, or `.decls`, which see only `pub` ones.

A wrong finding blocks good code, while a missed one only leaves dead weight,
so every doubt counts as a use: a name declared twice is used as soon as it
occurs once more anywhere, and a name that a local variable or a field shares
is used.

Run from the repository root: python3 -m scripts.check_declaration_use
"""

from __future__ import annotations

import argparse
import re
import shutil
import sys
from collections import Counter, defaultdict
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

from scripts import zig_facts
from scripts.check_unused_imports import tracked_zig_files
from scripts.zig_imports import display

SOURCE_DIR = "src/"
WORD = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
LINKED = re.compile(r"\s*(pub\s+)?(export|extern)\b")
BUILD_ROOT = re.compile(r'b\.path\("(src/[^"]+\.zig)"\)')
LISTS_DECLS = re.compile(r"\brefAllDecls\s*\(|\bstd\.meta\.declarations\s*\(|\.decls\b")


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


def build_roots(sources: Mapping[str, str]) -> set[str]:
    """The files under src/ that the build compiles as a root: those a build*.zig file
    names with b.path, and every file directly in src/."""
    roots = {path for path in sources if path.startswith(SOURCE_DIR) and "/" not in path[len(SOURCE_DIR):]}
    for path, text in sources.items():
        if "/" not in path and path.startswith("build") and path.endswith(".zig"):
            roots.update(BUILD_ROOT.findall(text))
    return roots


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

    def unused(name: str) -> bool:
        return occurrences[name] <= len(sites[name]) and name not in strings_naming and name not in std

    roots = build_roots(sources)
    dead: list[Finding] = []
    needless: list[Finding] = []
    for path, fact in facts.items():
        if not path.startswith(SOURCE_DIR):
            continue
        lines = sources[path].split("\n")
        top_lines: set[int] = set()
        lists_decls = LISTS_DECLS.search(fact.code or "") is not None
        for first, _last, is_test, reach, name in fact.decls:
            if name is None or is_test:
                continue
            top_lines.add(first)
            if LINKED.match(lines[first - 1] if first <= len(lines) else ""):
                continue
            if unused(name):
                dead.append(Finding(path, first, name))
            elif reach and path not in roots and not lists_decls and files_naming[name] <= {path}:
                needless.append(Finding(path, first, name))
        for span in fact.fn_spans or ():
            if span.in_test or span.line in top_lines:
                continue
            if not LINKED.match(lines[span.line - 1] if span.line <= len(lines) else "") and unused(span.name):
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
