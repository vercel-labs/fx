"""Keep every `catch {}` in fx's Zig code saying why it is safe to ignore the error.

RULES.md R3.1 and R6.4: handle every error path, and a `catch {}` says why in a
comment. An empty catch with no reason hides whether the error was weighed or
forgotten, and agents copy it.

The check reads each Zig file under src/ with Zig's own parser
(scripts/zig_facts.py) and finds each `catch {}` and `catch |_| {}` outside
tests: a top-level test, or a function a test holds. Its reason is a `//`
comment line just above the expression that the catch ends, such as a
statement, a switch prong, or an argument, or on any line from that
expression's first line to the line that closes the catch. One reason covers
a run of switch prongs or arguments that each end with `catch {}` and follow
one another directly.

A `catch {}` whose error must reach the person or a recovery is a bug, not a
place for a reason. scripts/catch_reason_baseline.json holds the number of such
catches in each file until they are fixed, and lets it only go down. The check
fails when a file has more catches without a reason than the baseline allows,
and names each one's line. It also fails when the counts differ from the
baseline in any other way, so the baseline goes down as each catch is fixed.
`--write` then writes the counts, unless their total is above the baseline's
total.

Usage:
  python3 -m scripts.check_catch_reason
  python3 -m scripts.check_catch_reason --write
"""

from __future__ import annotations

import pathlib
import re
import sys

from scripts import count_baseline, zig_facts, zig_text
from scripts.zig_imports import display, show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = pathlib.Path("scripts") / "catch_reason_baseline.json"
EMPTY_CATCH = re.compile(r"\bcatch\s*(?:\|\s*_\s*\|\s*)?\{\s*\}")
STRING = re.compile(r'"(?:[^"\\\n]|\\.)*"')
# What lies between one switch prong or argument that ends with `catch {}` and the next.
LIST_STEP = re.compile(r"\s*,\s*")


def has_comment(line: str) -> bool:
    """Whether a source line holds a `//` comment outside a string literal."""
    return "//" in STRING.sub('""', line)


def in_tests(facts: zig_facts.Facts, line: int, offset: int) -> bool:
    """Whether a line, or a byte of the file, lies in a top-level test or in a function a test holds."""
    return any(first <= line <= last for first, last, _name in facts.tests) or any(
        span.in_test and span.start <= offset < span.end for span in facts.fn_spans or ()
    )


def expression_start(code: str, offset: int) -> int:
    """The byte where the expression that ends at `offset` starts, in `code`, whose
    comments, strings, and character literals are blanked: the first code after the
    nearest earlier `;`, `,`, or block end outside brackets, or after the bracket that
    holds the expression. A struct literal or a call that spans lines stays one expression."""
    depth = 0
    index = offset - 1
    while index >= 0:
        char = code[index]
        if char in ")]" or (char == "}" and depth > 0):
            depth += 1
        elif char in "([{":
            if depth == 0:
                break
            depth -= 1
        elif char in ";,}" and depth == 0:
            break
        index -= 1
    start = index + 1
    while start < offset and code[start].isspace():
        start += 1
    return start


def catches_without_reason(facts: zig_facts.Facts, source: str) -> list[int]:
    """The line of each `catch {}` outside tests in one file that has no reason."""
    if facts.code is None:
        return []
    source_lines = zig_text.lines(source)
    found = []
    explained_end = -1
    for catch in EMPTY_CATCH.finditer(facts.code):
        line = facts.code.count("\n", 0, catch.start()) + 1
        if in_tests(facts, line, catch.start()):
            continue
        last = facts.code.count("\n", 0, catch.end()) + 1
        start = expression_start(facts.code, catch.start())
        first = facts.code.count("\n", 0, start) + 1
        above = source_lines[first - 2].strip() if first >= 2 else ""
        follows_explained = explained_end >= 0 and LIST_STEP.fullmatch(facts.code, explained_end, start) is not None
        if follows_explained or above.startswith("//") or any(has_comment(text) for text in source_lines[first - 1 : last]):
            explained_end = catch.end()
        else:
            found.append(line)
    return found


def unexplained(root: pathlib.Path) -> dict[str, list[int]]:
    """Each Zig file under root/src with a `catch {}` that has no reason, as its path from
    root and the line of each."""
    paths = sorted(path.relative_to(root).as_posix() for path in (root / "src").rglob("*.zig"))
    found = {}
    for path, facts in zig_facts.read(root, paths, code=True, names=True).items():
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        lines = catches_without_reason(facts, (root / path).read_bytes().decode("utf-8", "surrogateescape"))
        if lines:
            found[path] = lines
    return dict(sorted(found.items()))


def check(root: pathlib.Path, write: bool = False) -> list[str]:
    """Each reason the counts and the baseline disagree; empty when they agree. With
    `write`, the counts go into the baseline when their total is not above its total."""
    found = unexplained(root)
    counts = {path: len(lines) for path, lines in found.items()}
    baseline = count_baseline.read(root, BASELINE)
    if baseline is None:
        if write:
            count_baseline.write(root, BASELINE, counts)
            return []
        return [f"{BASELINE} is missing. Write it with: python3 -m scripts.check_catch_reason --write"]
    total, allowed = sum(counts.values()), sum(baseline.values())
    grew = [path for path in found if counts[path] > baseline.get(path, 0)]
    if grew:
        problems = [
            "Each `catch {}` says in a comment why the error is safe to ignore (RULES.md R3.1, R6.4); "
            "an error the person or a recovery must see is handled instead:"
        ]
        problems += [f"{display(path)}: {counts[path]} without a reason, {baseline.get(path, 0)} allowed, on lines {', '.join(map(str, found[path]))}" for path in grew]
        return problems
    if counts == baseline:
        return []
    if write and total <= allowed:
        count_baseline.write(root, BASELINE, counts)
        return []
    changed = sorted(path for path in counts.keys() | baseline.keys() if counts.get(path, 0) != baseline.get(path, 0))
    return [f"{BASELINE} does not match the catches without a reason ({total} now, {allowed} in the file). Write it with: python3 -m scripts.check_catch_reason --write"] + [
        f"{display(path)}: {counts.get(path, 0)} without a reason, {baseline.get(path, 0)} in the file" for path in changed
    ]


def main(argv: list[str]) -> int:
    if argv[1:] not in ([], ["--write"]):
        print(__doc__.split("Usage:")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        problems = check(REPO_ROOT, write=argv[1:] == ["--write"])
    except (zig_facts.FactsError, count_baseline.BaselineError) as error:
        show_error("check_catch_reason", error)
        return 1
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
