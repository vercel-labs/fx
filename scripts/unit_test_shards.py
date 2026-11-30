"""Split fx's own unit tests into CI shards by test name.

Zig names a unit test after its file's path from src/, such as
`core.agent.runtime.assistant_stream.test.streams text` for a test in
src/core/agent/runtime/assistant_stream.zig. `zig build test-fx` takes
`-Dtest-filter` values and compiles only the tests whose names contain one of
them, so each shard compiles about a third of the tests.

Zig compiles a file's tests only when it reads the file, and in a filtered
build the tests that reached a file may be filtered out. So
src/unit_test_files.zig imports every file with named tests, and src/main.zig
imports it from an unnamed test, which every shard keeps. CI writes that file
with `imports` before each shard builds, so a new test file needs no update to
the copy in git; the full `zig build test` reaches every file without it.
`check` fails when the copy names a file that is gone, which breaks every
test build, or a file without named tests, or imports anything outside its
list, since the module boundary checks skip this file. Files whose tests run
in another build are listed in OUTSIDE_FX_TESTS.

The script groups the test files by folder, gives each group the filter of its
path, and keeps groups whose filters can match each other's test names in the
same shard, because a filter is a substring match and cannot be anchored. It
then deals the groups to the shards, largest first, by their number of tests.
The split comes from the source tree on every run, so a new folder needs no
list entry, and every named test belongs to exactly one shard.

Usage:
  python3 -m scripts.unit_test_shards filters <index> <count>
  python3 -m scripts.unit_test_shards check <count>
  python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig
"""

from __future__ import annotations

import pathlib
import re
import sys
from collections import defaultdict

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = REPO_ROOT / "src"
IMPORTS_FILE = "unit_test_files.zig"

# Files with named tests that fx's own test binary does not build, each with
# the build that runs them.
OUTSIDE_FX_TESTS = {
    "core/session_manager/api": "zig build test-session-manager",
    "core/session_manager/catalog": "zig build test-session-manager",
    "core/session_manager/fold": "zig build test-session-manager",
    "core/session_manager/lock_wait": "zig build test-session-manager",
    "core/session_manager/log": "zig build test-session-manager",
    "core/session_manager/schema": "zig build test-session-manager",
    "core/session_manager/session": "zig build test-session-manager",
    "core/session_manager/storage": "zig build test-session-manager",
    "core/session_manager/storage_fault": "zig build test-session-manager",
    "core/session_manager/trace": "zig build test-session-manager",
    "fuzz_seed": "its own module in zig build test",
    "core/flight_recorder/gaps_fuzz": "the fuzz targets in src/fuzz_targets.zig",
    "core/flight_recorder/reader_fuzz": "the fuzz targets in src/fuzz_targets.zig",
    "core/flight_recorder/lab": "the flight-recorder-lab program",
    "core/flight_recorder/lab_script": "the flight-recorder-lab program",
    "core/mcp/mcp_json": "nothing: no file imports it",
}

# A named test: `test "description"` or `test identifier`.
_NAMED_TEST = re.compile(r'^\s*test\s+(?:"((?:[^"\\]|\\.)*)"|([A-Za-z_][A-Za-z0-9_]*))', re.MULTILINE)


def _named_tests(path: pathlib.Path) -> list[str]:
    text = path.read_text(encoding="utf-8", errors="replace")
    return [described or identifier for described, identifier in _NAMED_TEST.findall(text)]


def test_names(src: pathlib.Path = SRC) -> dict[str, list[str]]:
    """Maps each file with named tests in fx's own test binary, as its path
    from src/ without `.zig`, to its test descriptions."""
    names = {}
    for path in sorted(src.rglob("*.zig")):
        namespace = path.relative_to(src).with_suffix("").as_posix()
        if namespace in OUTSIDE_FX_TESTS:
            continue
        found = _named_tests(path)
        if found:
            names[namespace] = found
    return names


def test_files(src: pathlib.Path = SRC) -> dict[str, int]:
    """Maps each file with named tests in fx's own test binary to its number
    of named tests."""
    return {namespace: len(found) for namespace, found in test_names(src).items()}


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
    if count < 1:
        raise ValueError("the shard count must be at least 1")
    if not 0 <= index < count:
        raise ValueError(f"the shard index must be from 0 to {count - 1}")
    return [filter_of(group) for group in plan(files, count)[index]]


def problems(files: dict[str, int], count: int, names: dict[str, list[str]] | None = None) -> list[str]:
    """Lists every test that no shard or more than one shard selects, and every
    shard with no tests. Without `names`, it checks each file's test name
    prefix only."""
    shard_filters = [[filter_of(g) for g in shard] for shard in plan(files, count)]
    found = []
    for namespace in files:
        prefix = test_name_prefix(namespace)
        for description in (names or {}).get(namespace, [""]):
            name = prefix + description
            selecting = [i for i, shard in enumerate(shard_filters) if any(f in name for f in shard)]
            if len(selecting) != 1:
                found.append(f"src/{namespace}.zig: test {name!r} is selected by shards {selecting}")
    for index, shard in enumerate(shard_filters):
        if not shard:
            found.append(f"shard {index} has no tests")
    return found


def imports_text(files: dict[str, int]) -> str:
    """The text of src/unit_test_files.zig for `files`."""
    lines = [
        "//! Written by `python3 -m scripts.unit_test_shards imports`; do not edit.",
        "//! Imports every file with named unit tests, so a test build that",
        "//! filters by name still compiles each file's tests (scripts/unit_test_shards.py).",
        "",
        "test {",
    ]
    lines += [f'    _ = @import("{namespace}.zig");' for namespace in sorted(files)]
    lines += ["}", ""]
    return "\n".join(lines)


_IMPORT_LINE = re.compile(r'^    _ = @import\("([^"]+)"\);$', re.MULTILINE)


# The @import builtin itself: Zig allows space, a line break, or a line
# comment between it and its bracket.
_ANY_IMPORT = re.compile(r'@import(?![A-Za-z0-9_])')
# The only lines imports_text writes: its header, blank lines, the test
# block, and the list lines.
_ALLOWED_LINE = re.compile(r'^(?://!.*|test \{|\}|    _ = @import\("[^"]+"\);)?$')


def imports_problems(src: pathlib.Path = SRC, files: dict[str, int] | None = None) -> list[str]:
    """Lists what is wrong with src/unit_test_files.zig: an import that is not
    one of its list lines, or a listed file that is gone or has no named tests.
    The module boundary checks skip this file, so it may import only files
    with tests of their own. `files` is `test_files(src)` when the caller has
    it already."""
    path = src / IMPORTS_FILE
    if not path.is_file():
        return [f"src/{IMPORTS_FILE} is missing"]
    text = path.read_text(encoding="utf-8")
    fix = f"run python3 -m scripts.unit_test_shards imports > src/{IMPORTS_FILE}"
    listed = _IMPORT_LINE.findall(text)
    found = []
    bad_lines = [number for number, line in enumerate(text.splitlines(), 1) if not _ALLOWED_LINE.match(line)]
    if bad_lines or len(_ANY_IMPORT.findall(text)) != len(listed):
        where = f" (line {bad_lines[0]})" if bad_lines else ""
        found.append(f"src/{IMPORTS_FILE} has an import or a line outside its list{where}: {fix}")
    test_paths = {f"{namespace}.zig" for namespace in (test_files(src) if files is None else files)}
    for name in listed:
        if not (src / name).is_file():
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which is gone: {fix}")
        elif name not in test_paths:
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which has no named tests: {fix}")
    return found


def usage_error(argv: list[str]) -> str | None:
    """Why the shard index or count in `argv` is not usable, if it is not."""
    numbers = argv[2:]
    if not all(re.fullmatch(r"-?[0-9]+", value) for value in numbers):
        return f"the shard index and count must be whole numbers, not {' '.join(numbers)}"
    count = int(numbers[-1])
    if count < 1:
        return "the shard count must be at least 1"
    if len(numbers) == 2 and not 0 <= int(numbers[0]) < count:
        return f"the shard index must be from 0 to {count - 1}"
    return None


def main(argv: list[str]) -> int:
    if (len(argv) == 4 and argv[1] == "filters") or (len(argv) == 3 and argv[1] == "check"):
        problem = usage_error(argv)
        if problem is not None:
            print(f"error: {problem}", file=sys.stderr)
            print(__doc__, file=sys.stderr)
            return 2
    return run(argv)


def run(argv: list[str]) -> int:
    if len(argv) == 4 and argv[1] == "filters":
        for value in filters(test_files(), int(argv[2]), int(argv[3])):
            print(f"-Dtest-filter={value}")
        return 0
    if len(argv) == 3 and argv[1] == "check":
        names = test_names()
        files = {namespace: len(found) for namespace, found in names.items()}
        found = imports_problems(SRC, files) + problems(files, int(argv[2]), names)
        for line in found:
            print(line, file=sys.stderr)
        return 1 if found else 0
    if len(argv) == 2 and argv[1] == "imports":
        sys.stdout.write(imports_text(test_files()))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
