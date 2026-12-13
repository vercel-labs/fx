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
`try types.dupeUserTurn(` does, and neither the name nor its first argument
says `arena`, since an arena frees all of it at once. A literal counts when a
field that allocates comes before a later field that holds any `try`.

Test code does not count: a test, and each top-level declaration that is not
`pub` or `export` and that only test code uses, as scripts/check_test_sleeps.py
reads it. A test helper leaks only when an allocation-failure test drives it,
and such a test finds the leak itself. Each file is read in its code view from
Zig's own parser (scripts/zig_facts.py), so a comment or a string does not
count.

scripts/alloc_literal_baseline.json holds each file's count. The check fails
when the total is above the baseline's total, and names the files that grew,
with each literal's line. It also fails when the counts differ from the
baseline in any other way, so the baseline goes down as each literal is fixed.
`--write` then writes the counts, unless their total is above the baseline's
total.

Usage:
  python3 -m scripts.check_alloc_literals
  python3 -m scripts.check_alloc_literals --write
"""

from __future__ import annotations

import bisect
import pathlib
import re
import sys

from scripts import count_baseline, zig_facts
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
OPENERS, CLOSERS = "([{", ")]}"


def matching_braces(code: str) -> dict[int, int]:
    """Each `{` in `code`, by its offset, with the offset of the `}` that
    closes it."""
    pairs, stack = {}, []
    for offset, char in enumerate(code):
        if char == "{":
            stack.append(offset)
        elif char == "}" and stack:
            pairs[stack.pop()] = offset
    return pairs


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


def allocates(value: str) -> bool:
    for call in TRY_CALL.finditer(value):
        name, first_argument = call.group(1), call.group(2)
        if ALLOCATING_NAME.search(name) and "arena" not in name.lower() and "arena" not in first_argument.lower():
            return True
    return False


def leaky_literals(code: str) -> list[int]:
    """The line of the `{` of each struct literal in `code` where a field that
    allocates comes before a later field that holds a `try`."""
    lines = []
    for opening, closing in sorted(matching_braces(code).items()):
        body = code[opening + 1 : closing]
        if not FIRST_FIELD.match(body):
            continue
        allocated = False
        for item in top_level_items(body):
            field = FIELD.match(item)
            if field is None:
                continue
            value = field.group(1)
            if allocated and TRY.search(value):
                lines.append(code.count("\n", 0, opening) + 1)
                break
            allocated = allocated or allocates(value)
    return lines


def production_lines(facts: zig_facts.Facts) -> list[int]:
    """The lines of `leaky_literals` in one file, without those in its test
    code."""
    if facts.code is None:
        return []
    tests = parts_in_test_code(facts)
    firsts = [first for first, _ in tests]

    def in_test(line: int) -> bool:
        at = bisect.bisect_right(firsts, line) - 1
        return at >= 0 and line <= tests[at][1]

    return [line for line in leaky_literals(facts.code) if not in_test(line)]


def leaks(root: pathlib.Path) -> dict[str, list[int]]:
    """Each Zig file under root/src with such literals in its production code,
    as its path from root and the line of each literal."""
    paths = sorted(path.relative_to(root).as_posix() for path in (root / "src").rglob("*.zig"))
    found = {}
    for path, facts in zig_facts.read(root, paths, code=True).items():
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        lines = production_lines(facts)
        if lines:
            found[path] = lines
    return dict(sorted(found.items()))


def check(root: pathlib.Path, write: bool = False) -> list[str]:
    """Each reason the counts and the baseline disagree; empty when they
    agree. With `write`, the counts go into the baseline when their total is
    not above its total."""
    found = leaks(root)
    counts = {path: len(lines) for path, lines in found.items()}
    baseline = count_baseline.read(root, BASELINE)
    if baseline is None:
        if write:
            count_baseline.write(root, BASELINE, counts)
            return []
        return [f"{BASELINE} is missing. Write it with: python3 -m scripts.check_alloc_literals --write"]
    total, allowed = sum(counts.values()), sum(baseline.values())
    if total > allowed:
        problems = [
            f"{total} struct literals in production code leave an earlier field's allocation when a later field's `try` fails, "
            f"and {BASELINE} allows {allowed}. Each allocation is freed on success and on error (RULES.md R3.9): "
            "make each allocation a `const` with an `errdefer` before the literal."
        ]
        for path, lines in found.items():
            if counts[path] > baseline.get(path, 0):
                problems.append(f"{display(path)}: {counts[path]} literals, {baseline.get(path, 0)} allowed, on lines {', '.join(map(str, lines))}")
        return problems
    if counts == baseline:
        return []
    if write:
        count_baseline.write(root, BASELINE, counts)
        return []
    changed = sorted(path for path in counts.keys() | baseline.keys() if counts.get(path, 0) != baseline.get(path, 0))
    return [f"{BASELINE} does not match the struct literals in production code ({total} now, {allowed} in the file). Write it with: python3 -m scripts.check_alloc_literals --write"] + [
        f"{display(path)}: {counts.get(path, 0)} literals, {baseline.get(path, 0)} in the file" for path in changed
    ]


def main(argv: list[str], root: pathlib.Path = REPO_ROOT) -> int:
    if argv[1:] not in ([], ["--write"]):
        print(__doc__.split("Usage:")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        problems = check(root, write=argv[1:] == ["--write"])
    except (zig_facts.FactsError, BaselineError) as error:
        show_error("check_alloc_literals", error)
        return 1
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
