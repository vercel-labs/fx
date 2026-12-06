"""Keep the sleeps in fx's Zig tests from growing.

RULES.md R7.3: a test waits on a signal, never on a sleep. Tests in src/ still
sleep in many places, so this check holds their number where it is and lets it
only go down.

It counts the sleep calls in the test code of each Zig file under src/. Test
code is each top-level test, and each top-level declaration that is not `pub`
or `export` and that only test code uses, such as a fixture or a helper.
Zig's own parser (scripts/zig_facts.py) gives the declarations and the uses of their names, so
a field, a method, or an enum value with the same name is not a use, and the
check reads each file in its code view, so a comment or a string does not
count. A sleep call is a
call of `sleep`, of `nanosleep`, or of a name that starts with `sleep` and a
capital letter, such as `io.sleep(...)` or `sleepBlocking(...)`; a function's
own declaration is not a call.

scripts/test_sleep_baseline.json holds each file's count. The check fails when
the total is above the baseline's total, and names the files that grew, with
each sleep's line. It also fails when the counts differ from the baseline in
any other way, so the baseline goes down as each sleep goes. `--write` then
writes the counts, unless their total is above the baseline's total, so moving
or renaming a test file needs only `--write`. A sleep that a test must have,
such as a fake server that answers late on purpose, needs its file's count
raised in the baseline by hand, with the reason in the pull request.

Usage:
  python3 -m scripts.check_test_sleeps
  python3 -m scripts.check_test_sleeps --write
"""

from __future__ import annotations

import bisect
import json
import pathlib
import re
import sys
from collections import defaultdict

from scripts import zig_facts, zig_text
from scripts.zig_imports import display, show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = pathlib.Path("scripts") / "test_sleep_baseline.json"
SLEEP_CALL = re.compile(r"(?<![A-Za-z0-9_])(?:nano)?sleep(?:[A-Z][A-Za-z0-9_]*)?\s*\(")
DECLARATION = re.compile(r"\bfn\s+$")


def parts_in_test_code(facts: zig_facts.Facts) -> list[tuple[int, int]]:
    """The first and last lines of each top-level declaration in one file that
    is test code: a test, or a declaration that is not `pub` or `export` and
    that some code uses and only test code uses. A use is a reference Zig's parser
    reads, so a field, a method, or an enum value of the same name is not one."""
    decls = facts.decls
    first_lines = [first for first, _, _, _, _ in decls]
    users: dict[str, set[int]] = defaultdict(set)
    for line, name in facts.uses:
        at = bisect.bisect_right(first_lines, line) - 1
        if at >= 0 and line <= decls[at][1]:
            users[name].add(at)
    tests = {index for index, (_, _, is_test, _, _) in enumerate(decls) if is_test}
    helpers = {index: users[name] - {index} for index, (_, _, is_test, public, name) in enumerate(decls) if not is_test and not public and name is not None}
    grew = True
    while grew:
        grew = False
        for index, used_by in helpers.items():
            if index not in tests and used_by and used_by <= tests:
                tests.add(index)
                grew = True
    return [(decls[index][0], decls[index][1]) for index in sorted(tests)]


def sleep_lines(facts: zig_facts.Facts) -> list[int]:
    """The line of each sleep call in the test code of one file, one entry
    for each call."""
    if facts.code is None:
        return []
    code_lines = zig_text.lines(facts.code)
    lines = []
    for first, last in parts_in_test_code(facts):
        for number in range(first, last + 1):
            line = code_lines[number - 1]
            lines += [number for call in SLEEP_CALL.finditer(line) if not DECLARATION.search(line[: call.start()])]
    return lines


def sleeps(root: pathlib.Path) -> dict[str, list[int]]:
    """Each Zig file under root/src with sleeps in its test code, as its
    path from root and the line of each sleep."""
    paths = sorted(path.relative_to(root).as_posix() for path in (root / "src").rglob("*.zig"))
    found = {}
    for path, facts in zig_facts.read(root, paths, code=True).items():
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        lines = sleep_lines(facts) if facts.tests_start is not None else []
        if lines:
            found[path] = lines
    return dict(sorted(found.items()))


class BaselineError(Exception):
    """The baseline cannot be read, or holds something other than a count of
    0 or more for each file."""


def read_baseline(root: pathlib.Path) -> dict[str, int] | None:
    path = root / BASELINE
    if not path.is_file():
        return None
    try:
        counts = json.loads(path.read_text(encoding="utf-8"))
    # ValueError covers JSONDecodeError and a count with more digits than
    # Python turns into an int; RecursionError, nesting deeper than the
    # parser goes.
    except (OSError, ValueError, RecursionError) as error:
        raise BaselineError(f"cannot read {BASELINE}: {error}") from None
    if not isinstance(counts, dict) or not all(isinstance(count, int) and not isinstance(count, bool) and count >= 0 for count in counts.values()):
        raise BaselineError(f"{BASELINE} must hold an object with a count of 0 or more for each file")
    return counts


def write_baseline(root: pathlib.Path, counts: dict[str, int]) -> None:
    (root / BASELINE).write_text(json.dumps(counts, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def check(root: pathlib.Path, write: bool = False) -> list[str]:
    """Each reason the counts and the baseline disagree; empty when they
    agree. With `write`, the counts go into the baseline when their total is
    not above its total."""
    found = sleeps(root)
    counts = {path: len(lines) for path, lines in found.items()}
    baseline = read_baseline(root)
    if baseline is None:
        if write:
            write_baseline(root, counts)
            return []
        return [f"{BASELINE} is missing. Write it with: python3 -m scripts.check_test_sleeps --write"]
    total, allowed = sum(counts.values()), sum(baseline.values())
    if total > allowed:
        problems = [
            f"Zig tests sleep {total} times, and {BASELINE} allows {allowed}. "
            "A test waits on the event the code emits, never on time (RULES.md R7.3): "
            "wait on a signal instead of a sleep."
        ]
        for path, lines in found.items():
            if counts[path] > baseline.get(path, 0):
                problems.append(f"{display(path)}: {counts[path]} sleeps, {baseline.get(path, 0)} allowed, on lines {', '.join(map(str, lines))}")
        return problems
    if counts == baseline:
        return []
    if write:
        write_baseline(root, counts)
        return []
    changed = sorted(path for path in counts.keys() | baseline.keys() if counts.get(path, 0) != baseline.get(path, 0))
    return [f"{BASELINE} does not match the sleeps in Zig tests ({total} now, {allowed} in the file). Write it with: python3 -m scripts.check_test_sleeps --write"] + [
        f"{display(path)}: {counts.get(path, 0)} sleeps, {baseline.get(path, 0)} in the file" for path in changed
    ]


def main(argv: list[str]) -> int:
    if argv[1:] not in ([], ["--write"]):
        print(__doc__.split("Usage:")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        problems = check(REPO_ROOT, write=argv[1:] == ["--write"])
    except (zig_facts.FactsError, BaselineError) as error:
        show_error("check_test_sleeps", error)
        return 1
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
