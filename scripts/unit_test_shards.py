"""Split fx's own unit tests into CI shards by test name.

Zig names a unit test after its file's path from src/, such as
`core.agent.runtime.assistant_stream.test.streams text` for a test in
src/core/agent/runtime/assistant_stream.zig. `zig build test-fx` takes
`-Dtest-filter` values and compiles only the tests whose names contain one of
them, so each shard compiles about a third of the tests.

The script groups the test files by folder, gives each group the filter of its
path, and keeps groups whose filters can match each other's test names in the
same shard, because a filter is a substring match and cannot be anchored. It
then deals the groups to the shards, largest first, by their number of tests.
The split comes from the source tree on every run, so a new folder needs no
list entry, and every file with a named test belongs to exactly one shard.

Usage:
  python3 -m scripts.unit_test_shards filters <index> <count>
  python3 -m scripts.unit_test_shards check <count>
"""

from __future__ import annotations

import pathlib
import re
import sys
from collections import defaultdict

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = REPO_ROOT / "src"

# A named test: `test "description"` or `test identifier`.
_NAMED_TEST = re.compile(r'^\s*test\s+(?:"|[A-Za-z_])', re.MULTILINE)


def test_files(src: pathlib.Path = SRC) -> dict[str, int]:
    """Maps each file with named tests, as its path from src/ without `.zig`,
    to its number of named tests."""
    files = {}
    for path in sorted(src.rglob("*.zig")):
        count = len(_NAMED_TEST.findall(path.read_text(encoding="utf-8", errors="replace")))
        if count:
            files[path.relative_to(src).with_suffix("").as_posix()] = count
    return files


def group_of(namespace: str) -> str:
    """The folder a file's tests are filtered by: two path parts, or three
    under core/, which holds most of fx."""
    parts = namespace.split("/")
    depth = 3 if parts[0] == "core" and len(parts) > 3 else 2
    return "/".join(parts[:depth])


def filter_of(group: str) -> str:
    return group.replace("/", ".") + "."


def test_name_prefix(namespace: str) -> str:
    return namespace.replace("/", ".") + ".test."


def plan(files: dict[str, int], count: int) -> list[list[str]]:
    """Deals the groups of `files` into `count` shards, each a sorted list of
    groups."""
    if count < 1:
        raise ValueError("the shard count must be at least 1")
    sizes: dict[str, int] = defaultdict(int)
    for namespace, tests in files.items():
        sizes[group_of(namespace)] += tests
    parent = {group: group for group in sizes}

    def root(group: str) -> str:
        while parent[group] != group:
            parent[group] = parent[parent[group]]
            group = parent[group]
        return group

    # A group whose filter matches another group's test names must share its
    # shard, or those tests would compile and run in two shards.
    for namespace in files:
        prefix = test_name_prefix(namespace)
        for group in sizes:
            if filter_of(group) in prefix:
                parent[root(group)] = root(group_of(namespace))
    clusters: dict[str, list[str]] = defaultdict(list)
    for group in sizes:
        clusters[root(group)].append(group)
    ordered = sorted(
        clusters.values(),
        key=lambda members: (-sum(sizes[g] for g in members), sorted(members)),
    )
    shards: list[list[str]] = [[] for _ in range(count)]
    totals = [0] * count
    for members in ordered:
        target = totals.index(min(totals))
        shards[target].extend(members)
        totals[target] += sum(sizes[g] for g in members)
    return [sorted(shard) for shard in shards]


def filters(files: dict[str, int], index: int, count: int) -> list[str]:
    if not 0 <= index < count:
        raise ValueError(f"the shard index must be from 0 to {count - 1}")
    return [filter_of(group) for group in plan(files, count)[index]]


def problems(files: dict[str, int], count: int) -> list[str]:
    """Lists every file whose tests no shard or more than one shard selects,
    and every shard with no tests."""
    shard_filters = [[filter_of(g) for g in shard] for shard in plan(files, count)]
    found = []
    for namespace in files:
        prefix = test_name_prefix(namespace)
        selecting = [i for i, shard in enumerate(shard_filters) if any(f in prefix for f in shard)]
        if len(selecting) != 1:
            found.append(f"src/{namespace}.zig: selected by shards {selecting}")
    for index, shard in enumerate(shard_filters):
        if not shard:
            found.append(f"shard {index} has no tests")
    return found


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "filters":
        for value in filters(test_files(), int(argv[2]), int(argv[3])):
            print(f"-Dtest-filter={value}")
        return 0
    if len(argv) == 3 and argv[1] == "check":
        found = problems(test_files(), int(argv[2]))
        for line in found:
            print(line, file=sys.stderr)
        return 1 if found else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
