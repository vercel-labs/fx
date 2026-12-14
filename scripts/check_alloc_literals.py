"""Keep production struct literals from leaving an allocation on an error.

RULES.md R3.9: each allocation is freed on success and on error by its owner.
A struct literal whose field allocates, such as `.name = try alloc.dupe(...)`,
leaves that allocation when a later field's `try` fails, because the literal
was never made and nothing owns the first copy:

    return .{
        .name = try alloc.dupe(u8, name),
        .path = try alloc.dupe(u8, path), // fails: `name` leaks
    };

The fix makes each allocation a `const` with an `errdefer` before the
literal. This check counts such literals in the production code of each Zig
file under src/, and holds their number where it is so that it can only go
down.

A literal is any `{` whose first item is a field, `.name = ...`, so a
switch, whose items are `.name => ...`, is not one. A field
allocates when it holds a `try` call of a name that ends in `dupe...`,
`alloc...`, `create`, `clone...`, or `realloc`, as `try alloc.dupe(` or
`try types.dupeUserTurn(` does, unless it copies into an arena, which frees
all of it at once: the call's object or its first argument says `arena`, or
is a name that the same function binds with a type or value that says
`arena` or names an earlier such binding, such as `const owned =
state.arena.allocator();`, or `var kept_state: std.heap.ArenaAllocator` and
then `const kept = kept_state.allocator();`. A literal counts when a
field that allocates comes before a later field that holds any `try`. A
literal whose `{` line, or the line above it, has a comment
`// check_alloc_literals: <reason>` does not count, for an arena this check
cannot see, such as one a caller passes in. The marker counts only in a
comment, not in a string.

Test code does not count: a test, and each top-level declaration that is not
`pub` or `export` and that only test code uses, as scripts/check_test_sleeps.py
reads it. A test helper leaks only when an allocation-failure test drives it,
and such a test finds the leak itself. Each file is read in its code view from
Zig's own parser (scripts/zig_facts.py), so a comment or a string does not
count.

scripts/alloc_literal_baseline.json holds each file's count. The check fails
when a file has more such literals than its count, and names those files with
each literal's line. A file with fewer passes, with a note that `--write` can
lower the baseline, so a fix on main does not fail other pull requests.
`--write` writes the counts unless their total is above the baseline's total,
so a literal that only moved to another file needs only `--write`.

Usage:
  python3 -m scripts.check_alloc_literals
  python3 -m scripts.check_alloc_literals --write
"""

from __future__ import annotations

import bisect
import pathlib
import re
import sys
from collections.abc import Callable

from scripts import count_baseline, zig_facts, zig_text
from scripts.check_test_sleeps import parts_in_test_code
from scripts.zig_imports import display, show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = pathlib.Path("scripts") / "alloc_literal_baseline.json"
BaselineError = count_baseline.BaselineError

FIRST_FIELD = re.compile(r"\s*\.[A-Za-z_]\w*\s*=(?![=>])")
FIELD = re.compile(r"\s*\.[A-Za-z_]\w*\s*=(?![=>])(.*)\Z", re.S)
TRY_CALL = re.compile(r"\btry\s+([A-Za-z_@][\w.]*)\s*\(([^,()]*)")
ALLOCATING_NAME = re.compile(r"(?:^|\.)(?:dupe\w*|alloc\w*|create|clone\w*|realloc)$")
TRY = re.compile(r"\btry\b")
FN = re.compile(r"\bfn\b[^(]*\(")
BINDING = re.compile(r"\b(?:const|var)\s+([A-Za-z_]\w*)([^;]*);")
NAME = re.compile(r"[A-Za-z_]\w*")
MARK = re.compile(rb"//\s*check_alloc_literals:\s*\S")
OPENERS, CLOSERS = "([{", ")]}"


def matching(code: str, opener: str, closer: str) -> dict[int, int]:
    """Each `opener` in `code`, by its offset, with the offset of the
    `closer` that closes it."""
    pairs, stack = {}, []
    for match in re.finditer(re.escape(opener) + "|" + re.escape(closer), code):
        if match.group() == opener:
            stack.append(match.start())
        elif stack:
            pairs[stack.pop()] = match.start()
    return pairs


def matching_braces(code: str) -> dict[int, int]:
    """Each `{` in `code`, by its offset, with the offset of the `}` that
    closes it."""
    return matching(code, "{", "}")


def top_level_items(body: str) -> list[str]:
    """`body` cut at each comma that no bracket encloses."""
    items, depth, start = [], 0, 0
    for offset, char in enumerate(body):
        if char in OPENERS:
            depth += 1
        elif char in CLOSERS:
            depth -= 1
        elif char == "," and depth == 0:
            items.append(body[start:offset])
            start = offset + 1
    items.append(body[start:])
    return items


def function_bodies(code: str, braces: dict[int, int]) -> list[tuple[int, int]]:
    """The offsets of the `{` and `}` of each function body in `code`."""
    bodies = []
    parens = matching(code, "(", ")")
    for match in FN.finditer(code):
        closing_paren = parens.get(match.end() - 1)
        if closing_paren is None:
            continue
        offset = closing_paren + 1
        opening = code.find("{", offset)
        if opening in braces and code.find(";", offset, opening) == -1:
            bodies.append((opening, braces[opening]))
    return sorted(bodies)


def arena_names(body: str) -> set[str]:
    """The names that `body` binds with a type or value that says `arena` or
    names an earlier such binding, as `var kept_state: ArenaAllocator` and
    then `const kept = kept_state.allocator();`."""
    names: set[str] = set()
    for binding in BINDING.finditer(body):
        text = binding.group(2)
        if "arena" in text.lower() or any(name in names for name in NAME.findall(text)):
            names.add(binding.group(1))
    return names


def allocates(value: str, arenas: Callable[[], set[str]]) -> bool:
    """Whether `value` holds a `try` call that allocates outside an arena.
    `arenas` gives the function's arena names, read only when needed."""
    for call in TRY_CALL.finditer(value):
        name, first_argument = call.group(1), call.group(2).strip()
        if not ALLOCATING_NAME.search(name):
            continue
        owners = [name.rsplit(".", 1)[0] if "." in name else "", first_argument]
        if not any(owner and ("arena" in owner.lower() or owner in arenas()) for owner in owners):
            return True
    return False


def marked(source_line: str, code_line: str, strings_line: str) -> bool:
    """Whether `source_line` has the marker in a comment: its `//` is blank
    in both the code view, which blanks comments and strings, and the strings
    view, which blanks all but strings. The views blank byte for byte, so the
    lines are compared as bytes."""
    source_bytes = source_line.encode("utf-8", "surrogateescape")
    code_bytes = code_line.encode("utf-8", "surrogateescape")
    strings_bytes = strings_line.encode("utf-8", "surrogateescape")
    for mark in MARK.finditer(source_bytes):
        start = mark.start()
        if not code_bytes[start : start + 2].strip() and not strings_bytes[start : start + 2].strip():
            return True
    return False


def leaky_literals(code: str, source: str, strings: str) -> list[int]:
    """The line of the `{` of each struct literal in `code`, the code view of
    `source`, where a field that allocates comes before a later field that
    holds a `try`, unless a comment in `source` marks it. `strings` is the
    strings view of `source`."""
    lines = []
    source_lines, code_lines, strings_lines = zig_text.lines(source), zig_text.lines(code), zig_text.lines(strings)
    braces = matching_braces(code)
    newlines = [match.start() for match in re.finditer("\n", code)]
    bodies = function_bodies(code, braces)
    starts = [opening for opening, _ in bodies]
    for opening, closing in sorted(braces.items()):
        if not FIRST_FIELD.match(code, opening + 1):
            continue
        body = code[opening + 1 : closing]
        line = bisect.bisect_left(newlines, opening) + 1
        if any(marked(source_lines[number - 1], code_lines[number - 1], strings_lines[number - 1]) for number in (line - 1, line) if number >= 1):
            continue
        cache: list[set[str]] = []

        def arenas(opening: int = opening, cache: list[set[str]] = cache) -> set[str]:
            if not cache:
                names: set[str] = set()
                at = bisect.bisect_left(starts, opening) - 1
                while at >= 0:
                    start, end = bodies[at]
                    if end > opening:
                        names = arena_names(code[start:opening])
                        break
                    at -= 1
                cache.append(names)
            return cache[0]

        allocated = False
        for item in top_level_items(body):
            field = FIELD.match(item)
            if field is None:
                continue
            value = field.group(1)
            if allocated and TRY.search(value):
                lines.append(line)
                break
            allocated = allocated or allocates(value, arenas)
    return lines


def production_lines(facts: zig_facts.Facts, source: str) -> list[int]:
    """The lines of `leaky_literals` in one file, `source`, without those in
    its test code."""
    if facts.code is None:
        return []
    tests = parts_in_test_code(facts)
    firsts = [first for first, _ in tests]

    def in_test(line: int) -> bool:
        at = bisect.bisect_right(firsts, line) - 1
        return at >= 0 and line <= tests[at][1]

    strings = facts.strings if facts.strings is not None else facts.code
    return [line for line in leaky_literals(facts.code, source, strings) if not in_test(line)]


def leaks(root: pathlib.Path) -> dict[str, list[int]]:
    """Each Zig file under root/src with such literals in its production code,
    as its path from root and the line of each literal. Only a file whose
    text holds the marker needs the strings view, so only those read it."""
    paths = sorted(path.relative_to(root).as_posix() for path in (root / "src").rglob("*.zig"))
    sources = {path: zig_text.read(root / path) for path in paths}
    marked_paths = [path for path, source in sources.items() if "check_alloc_literals:" in source]
    facts_by_path = zig_facts.read(root, paths, code=True)
    facts_by_path.update(zig_facts.read(root, marked_paths, code=True, strings=True))
    found = {}
    for path in paths:
        facts = facts_by_path[path]
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        lines = production_lines(facts, sources[path])
        if lines:
            found[path] = lines
    return dict(sorted(found.items()))


def check(root: pathlib.Path, write: bool = False) -> tuple[list[str], list[str]]:
    """Each reason the check fails, and each note when it passes with a
    baseline above the counts. With `write`, the counts go into the baseline
    when their total is not above its total."""
    found = leaks(root)
    counts = {path: len(lines) for path, lines in found.items()}
    baseline = count_baseline.read(root, BASELINE)
    if baseline is None:
        if write:
            count_baseline.write(root, BASELINE, counts)
            return [], []
        return [f"{BASELINE} is missing. Write it with: python3 -m scripts.check_alloc_literals --write"], []
    total, allowed = sum(counts.values()), sum(baseline.values())
    grown = [path for path in found if counts[path] > baseline.get(path, 0)]
    if write and total <= allowed:
        if counts != baseline:
            count_baseline.write(root, BASELINE, counts)
        return [], []
    if grown:
        problems = [
            f"Some files have more struct literals in production code that leave an earlier field's allocation when a later field's `try` fails "
            f"than {BASELINE} allows. Each allocation is freed on success and on error (RULES.md R3.9): "
            "make each allocation a `const` with an `errdefer` before the literal. For an arena this check cannot see, "
            "mark the literal with `// check_alloc_literals: <reason>` on its line or the line above. "
            "A literal that only moved to another file needs: python3 -m scripts.check_alloc_literals --write"
        ]
        problems += [f"{display(path)}: {counts[path]} literals, {baseline.get(path, 0)} allowed, on lines {', '.join(map(str, found[path]))}" for path in grown]
        return problems, []
    if counts == baseline:
        return [], []
    changed = sorted(path for path in counts.keys() | baseline.keys() if counts.get(path, 0) != baseline.get(path, 0))
    notes = [f"{BASELINE} allows more struct literals than production code has ({total} now, {allowed} in the file). Lower it with: python3 -m scripts.check_alloc_literals --write"]
    notes += [f"{display(path)}: {counts.get(path, 0)} literals, {baseline.get(path, 0)} in the file" for path in changed]
    return [], notes


def main(argv: list[str], root: pathlib.Path = REPO_ROOT) -> int:
    if argv[1:] not in ([], ["--write"]):
        print(__doc__.split("Usage:")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        problems, notes = check(root, write=argv[1:] == ["--write"])
    except (zig_facts.FactsError, BaselineError) as error:
        show_error("check_alloc_literals", error)
        return 1
    for note in notes:
        print(note)
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
