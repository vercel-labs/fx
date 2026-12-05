"""Keep the sleeps in fx's Zig tests from growing.

RULES.md R7.3: a test waits on a signal, never on a sleep. Tests in src/ still
sleep in many places, so this check holds their number where it is and lets it
only go down.

It counts the sleep calls in the test code of each Zig file under src/. Test
code is each top-level test, and each top-level declaration that is not `pub`
and that only test code uses, such as a fixture or a helper. The check reads
each file in the code view of Zig's own parser (scripts/zig_facts.py), so a
comment or a string does not count, and CI keeps src/ in `zig fmt` form, so
each top-level declaration starts at the start of its line. A sleep call is a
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

import json
import pathlib
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field

from scripts import zig_facts
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
BASELINE = pathlib.Path("scripts") / "test_sleep_baseline.json"
SLEEP_CALL = re.compile(r"(?<![A-Za-z0-9_])(?:nano)?sleep(?:[A-Z][A-Za-z0-9_]*)?\s*\(")
DECLARATION = re.compile(r"\bfn\s+$")
TOP_LEVEL = re.compile(r"[A-Za-z_@]")
TEST = re.compile(r"test\b")
NAMED = re.compile(r"(pub\s+)?(?:(?:inline|noinline|export|extern|threadlocal)\s+)*(?:fn|const|var)\s+([A-Za-z_][A-Za-z0-9_]*)")
# A name after a dot is a field or a method, such as `child.wait()`, and
# never the top-level declaration of that name.
NAME = re.compile(r"(?<![.\w@])[A-Za-z_][A-Za-z0-9_]*")


@dataclass
class Part:
    """One top-level declaration: its first line and its lines."""

    first: int
    lines: list[str] = field(default_factory=list)

    def is_test(self) -> bool:
        return TEST.match(self.lines[0]) is not None

    def private_name(self) -> str | None:
        """The name it declares, unless it is `pub`, which code in other
        files can use."""
        named = NAMED.match(self.lines[0])
        return named.group(2) if named and not named.group(1) else None


def parts(code: str) -> list[Part]:
    found: list[Part] = []
    for number, line in enumerate(code.split("\n"), start=1):
        if TOP_LEVEL.match(line):
            found.append(Part(number))
        if found:
            found[-1].lines.append(line)
    return found


def test_parts(found: list[Part]) -> set[int]:
    """The index of each part that is test code: a test, or a private
    declaration that some code uses and only test code uses."""
    users: dict[str, set[int]] = defaultdict(set)
    for index, part in enumerate(found):
        for name in set(NAME.findall("\n".join(part.lines))):
            users[name].add(index)
    tests = {index for index, part in enumerate(found) if part.is_test()}
    helpers = {index: users[name] - {index} for index, part in enumerate(found) if not part.is_test() and (name := part.private_name())}
    grew = True
    while grew:
        grew = False
        for index, used_by in helpers.items():
            if index not in tests and used_by and used_by <= tests:
                tests.add(index)
                grew = True
    return tests


def sleep_lines(code: str) -> list[int]:
    """The line of each sleep call in the test code of one file's code view,
    one entry for each call."""
    found = parts(code)
    lines = []
    for index in sorted(test_parts(found)):
        for number, line in enumerate(found[index].lines, start=found[index].first):
            lines += [number for call in SLEEP_CALL.finditer(line) if not DECLARATION.search(line[: call.start()])]
    return sorted(lines)


def sleeps(root: pathlib.Path) -> dict[str, list[int]]:
    """Each Zig file under root/src with sleeps in its test code, as its
    path from root and the line of each sleep."""
    paths = sorted(path.relative_to(root).as_posix() for path in (root / "src").rglob("*.zig"))
    found = {}
    for path, facts in zig_facts.read(root, paths, code=True).items():
        if facts.error is not None:
            raise zig_facts.FactsError(f"{display(path)}: {facts.error}")
        lines = sleep_lines(facts.code) if facts.tests_start is not None and facts.code is not None else []
        if lines:
            found[path] = lines
    return dict(sorted(found.items()))


def read_baseline(root: pathlib.Path) -> dict[str, int] | None:
    path = root / BASELINE
    if not path.is_file():
        return None
    return json.loads(path.read_text(encoding="utf-8"))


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
    except zig_facts.FactsError as error:
        print(f"check_test_sleeps: {error}", file=sys.stderr)
        return 1
    for problem in problems:
        print(problem, file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
