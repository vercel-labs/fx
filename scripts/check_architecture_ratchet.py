"""Hold the imports between fx's terminal screen and its engine that go the
wrong way: their count for each file may only go down.

The fx-architect v2 work separates the terminal screen from the engine. Until
the compiler enforces that, this check counts the imports that go the wrong
way, by two rules:

- tui-to-engine: a file in src/ui/ imports a file in one of TUI_ENGINE, the
  engine folders the TUI stops reading when it draws from protocol events.
- engine-to-tui: a file in one of ENGINE, the folders that become libfx or
  keep sessions and permissions, imports a file in src/ui/ or src/core/app/.

A file's count is the number of files it imports that its rule names, so a
second import of the same file adds nothing. Zig's own parser finds the
imports (scripts/zig_facts.py), so an @import in a comment or a string never
counts, and one in a test block does. A file counts as named when its path as
written or the file it really is lies in a named folder, as in
scripts/check_libfx_boundary.py.

scripts/architecture_ratchet_baseline.json holds the count of each file that
has one. The check fails when a file has more than its count there, a file
that is not there counting 0, and names each of its imports. A count below the
baseline passes, with a note to lower it. `--write` writes the counts, unless
a rule's total is above its total in the baseline, so a file that moves or
splits needs only `--write`.

Usage, from the repository root:
  python3 -m scripts.check_architecture_ratchet
  python3 -m scripts.check_architecture_ratchet --write
"""

from __future__ import annotations

import os
import pathlib
import sys
from dataclasses import dataclass

from scripts import count_baseline, zig_facts
from scripts.zig_imports import ImportPathError, display, import_path, real_path

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
BASELINE = pathlib.Path("scripts") / "architecture_ratchet_baseline.json"
WRITE_COMMAND = "python3 -m scripts.check_architecture_ratchet --write"

TUI = ("src/ui/",)
# The folders that fx-architect v2's Task 4 takes out of the TUI.
TUI_ENGINE = ("src/core/agent/", "src/core/session/", "src/core/tooling/", "src/core/permissions/", "src/core/app/")
ENGINE = (
    "src/core/agent/",
    "src/core/session/",
    "src/core/tooling/",
    "src/core/permissions/",
    "src/core/compactor/",
    "src/core/subagent/",
    "src/core/skills/",
    "src/core/mcp/",
    "src/core/session_manager/",
)
ENGINE_TUI = ("src/ui/", "src/core/app/")


@dataclass(frozen=True)
class Rule:
    name: str
    sources: tuple[str, ...]
    targets: tuple[str, ...]


RULES = (Rule("tui-to-engine", TUI, TUI_ENGINE), Rule("engine-to-tui", ENGINE, ENGINE_TUI))


@dataclass(frozen=True)
class Crossing:
    """One import that goes the wrong way: the importing file, the line, and
    the imported file as written."""

    source: str
    line: int
    target: str


class CheckError(Exception):
    """A file the check cannot read, with the reason."""


def rule_of(path: str) -> Rule | None:
    """The rule whose source folders hold `path`; the folders of two rules
    never overlap."""
    return next((rule for rule in RULES if path.startswith(rule.sources)), None)


def source_files(root: pathlib.Path) -> list[str]:
    """Every .zig file under a rule's source folders, from `root`, sorted."""
    found = set()
    for rule in RULES:
        for folder in rule.sources:
            for parent, dirs, files in os.walk(root / folder, onerror=raise_walk_error):
                dirs.sort()
                relative = pathlib.Path(parent).relative_to(root).as_posix()
                found.update(f"{relative}/{name}" for name in files if name.endswith(".zig"))
    return sorted(found)


def raise_walk_error(error: OSError) -> None:
    raise CheckError(f"cannot list {error.filename}: {error.strerror or error}")


def missing_folders(root: pathlib.Path) -> list[str]:
    """Each folder a rule names that is not a folder in `root`: a folder that
    moved would leave the rule nothing to count."""
    named = dict.fromkeys(folder for rule in RULES for folder in rule.sources + rule.targets)
    return [folder for folder in named if not (root / folder).is_dir()]


def crossings(root: pathlib.Path) -> list[Crossing]:
    """Every import that goes the wrong way, one for each importing file and
    imported file, at the first line that imports it."""
    sources = source_files(root)
    try:
        facts = zig_facts.read(root, sources)
    except zig_facts.FactsError as error:
        raise CheckError(str(error)) from None
    resolved = root.resolve()
    found = []
    for source in sources:
        if facts[source].error is not None:
            raise CheckError(f"{source}: {facts[source].error}")
        rule = rule_of(source)
        assert rule is not None
        seen = set()
        for line, name in facts[source].imports:
            try:
                target = import_path(source, name)
                real = None if target is None else real_path(resolved, target)
            except ImportPathError as error:
                raise CheckError(f"{source}:{line}: {error}") from None
            if target is None:
                continue
            key = real if real is not None else target
            if key in seen:
                continue
            if target.startswith(rule.targets) or (real is not None and real.startswith(rule.targets)):
                seen.add(key)
                found.append(Crossing(source, line, target))
    return found


def counts_of(found: list[Crossing]) -> dict[str, int]:
    counts: dict[str, int] = {}
    for crossing in found:
        counts[crossing.source] = counts.get(crossing.source, 0) + 1
    return counts


def totals(counts: dict[str, int]) -> dict[str, int]:
    """Each rule's total over `counts`. A path no rule holds counts for none."""
    return {rule.name: sum(n for path, n in counts.items() if rule_of(path) is rule) for rule in RULES}


@dataclass(frozen=True)
class Result:
    problems: list[str]
    notes: list[str]


def check(root: pathlib.Path, write: bool = False) -> Result:
    """The reasons the check fails, and the notes it prints when it passes.
    With `write`, the counts go into the baseline when no rule's total is
    above its total there."""
    gone = missing_folders(root)
    if gone:
        return Result([f"{folder} is named in the check but is not a folder in the tree" for folder in gone], [])
    found = crossings(root)
    counts = counts_of(found)
    try:
        baseline = count_baseline.read(root, BASELINE)
    except count_baseline.BaselineError as error:
        return Result([display(str(error))], [])
    now = totals(counts)
    if baseline is None:
        if write:
            count_baseline.write(root, BASELINE, counts)
            return Result([], [f"wrote {BASELINE}"])
        return Result([f"{BASELINE} is missing. Write it with: {WRITE_COMMAND}"], [])
    allowed = totals(baseline)
    summary = [f"{rule.name}: {now[rule.name]} imports, {allowed[rule.name]} in {BASELINE}" for rule in RULES]
    if write:
        grown = [rule.name for rule in RULES if now[rule.name] > allowed[rule.name]]
        if grown:
            return Result([f"not written: {name} has more imports than the baseline allows" for name in grown] + summary, [])
        if counts != baseline:
            count_baseline.write(root, BASELINE, counts)
            return Result([], [f"wrote {BASELINE}"] + summary)
        return Result([], summary)
    problems = []
    for source, count in sorted(counts.items()):
        limit = baseline.get(source, 0)
        if count <= limit:
            continue
        rule = rule_of(source)
        assert rule is not None
        problems.append(
            f"{display(source)}: {count} imports of {', '.join(rule.targets)}, {limit} allowed "
            f"({rule.name}; the fx-architect v2 work removes these imports, so add none):"
        )
        problems += [f"  {display(c.source)}:{c.line} imports {display(c.target)}" for c in found if c.source == source]
    lowered = sorted(path for path, limit in baseline.items() if counts.get(path, 0) < limit)
    notes = list(summary)
    if lowered:
        notes.append(f"{len(lowered)} files have fewer imports than {BASELINE} allows. Lower it with: {WRITE_COMMAND}")
        notes += [f"  {display(path)}: {counts.get(path, 0)} imports, {baseline[path]} allowed" for path in lowered]
    return Result(problems, notes)


def main(argv: list[str]) -> int:
    if argv not in ([], ["--write"]):
        print(__doc__.split("Usage, from the repository root:\n")[1].rstrip(), file=sys.stderr)
        return 2
    try:
        result = check(REPO_ROOT, write=argv == ["--write"])
    except CheckError as error:
        print(f"architecture ratchet: {display(str(error))}", file=sys.stderr)
        return 1
    for note in result.notes:
        print(note)
    for problem in result.problems:
        print(problem, file=sys.stderr)
    return 1 if result.problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
