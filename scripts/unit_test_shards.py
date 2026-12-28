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
with `imports` before each shard builds. `check` fails when the copy in git
leaves out a file with named tests, which a filtered local run would skip,
names a file that is gone, which breaks every test build, or a file without
named tests, or imports anything outside its list, since the module boundary
checks skip this file. Files whose tests run
in another build are listed in OUTSIDE_FX_TESTS. `check` also fails on a byte
in src/ that Python's str.splitlines() takes as a line break and Zig does
not, such as U+2028.

The script groups the test files by folder, gives each group the filter of its
path, and keeps groups whose filters can match each other's test names in the
same shard, because a filter is a substring match and cannot be anchored. It
then deals the groups out, costliest first, by test count and measured run
time (WEIGHTS). The split comes from the source tree on every run, so a new
folder needs no list entry, and every named test belongs to exactly one shard.

Usage:
  python3 -m scripts.unit_test_shards filters <index> <count>
  python3 -m scripts.unit_test_shards check <count>
  python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig
  python3 -m scripts.unit_test_shards time <test-binary>...
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
import time
from collections import defaultdict
from collections.abc import Iterable, Mapping

from scripts import child_process, zig_facts, zig_text
from scripts.named_modules import module_of, present
from scripts.zig_imports import WHITESPACE, display, show_error, string_value

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = REPO_ROOT / "src"
BUILD_ZIG = REPO_ROOT / "build.zig"
PR_YML = REPO_ROOT / ".github" / "workflows" / "pr.yml"
NIGHTLY_YML = REPO_ROOT / ".github" / "workflows" / "nightly.yml"
IMPORTS_FILE = "unit_test_files.zig"
# The run seconds of each group whose tests ran for MIN_LISTED_RUN_SECONDS or
# more; a group it does not list runs in about no time. A few slow tests decide
# a shard's run time, so a split by test count alone left one shard running for
# ten minutes and another for one. `check` fails on a listed group that the
# tree no longer has. `time` writes the file: it runs shard test binaries, each
# built with `zig build install-test -Doptimize=ReleaseSafe` and a shard's
# filters, outside the build runner, which then prints each test's name as it
# starts.
WEIGHTS = REPO_ROOT / "scripts" / "unit_test_weights.json"

# The compile time each test adds to its shard, in seconds: on CI's 4 CPUs,
# shards of 3499, 7486, and 11240 tests compiled in 6, 11, and 14 minutes.
COMPILE_SECONDS_PER_TEST = 0.06
# The weights file lists a group whose tests ran this many seconds or more.
MIN_LISTED_RUN_SECONDS = 5.0

# Builds that are separate from fx's own test binary and that `zig build test`
# runs unconditionally (`test_step.dependOn(...)` in build.zig). CI runs them in
# the unit job's "other builds" entry, through `zig build test-other`, which
# build.zig makes from every build of `test` that `test-fx` lacks.
TEST_STEP_BUILDS: dict[str, tuple[str, tuple[str, ...]]] = {
    "zig build test-session-manager": (
        "core/session_manager/api.zig",
        (
            'root_source_file = b.path("src/core/session_manager/api.zig")',
            "const session_manager_tests = b.addTest(.{ .root_module = session_manager });",
            "const run_session_manager_tests = runTests(b, session_manager_tests);",
            "test_step.dependOn(&run_session_manager_tests.step);",
        ),
    ),
    "zig build test-session-manager (hooks)": (
        "core/session_manager/api.zig",
        (
            'root_source_file = b.path("src/core/session_manager/api.zig")',
            "const session_manager_hook_tests = b.addTest(.{ .root_module = sessionManagerModule(b, target, optimize, null, true, fuzz_corpora), });",
            "const run_session_manager_hook_tests = runTests(b, session_manager_hook_tests);",
            "test_step.dependOn(&run_session_manager_hook_tests.step);",
        ),
    ),
    "its own module in zig build test": (
        "fuzz_seed.zig",
        (
            'root_source_file = b.path("src/fuzz_seed.zig")',
            "test_step.dependOn(&runTests(b, b.addTest(.{ .root_module = fuzz_seed })).step);",
        ),
    ),
    "its own testing_permissions module in zig build test": (
        "core/shared/testing_permissions.zig",
        (
            'root_source_file = b.path("src/core/shared/testing_permissions.zig")',
            "test_step.dependOn(&runTests(b, b.addTest(.{ .root_module = testing_permissions })).step);",
        ),
    ),
    "the protocol module's own tests in zig build test": (
        "protocol/protocol.zig",
        (
            'root_source_file = b.path("src/protocol/protocol.zig")',
            'const protocol_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/protocol/protocol.zig"),',
            "test_step.dependOn(&runTests(b, protocol_tests).step);",
        ),
    ),
    "the libfx hooks module's own tests in zig build test": (
        "libfx/hooks/hooks.zig",
        (
            'root_source_file = b.path("src/libfx/hooks/hooks.zig")',
            'const libfx_hooks_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/libfx/hooks/hooks.zig"),',
            "test_step.dependOn(&runTests(b, libfx_hooks_tests).step);",
        ),
    ),
    "zig build test-flight-recorder-lab": (
        "core/flight_recorder/lab.zig",
        (
            '.root_source_file = b.path("src/core/flight_recorder/lab.zig")',
            "const flight_recorder_lab_tests = b.addTest(.{ .root_module = flight_recorder_lab.root_module, });",
            "const run_flight_recorder_lab_tests = runTests(b, flight_recorder_lab_tests);",
            "test_step.dependOn(&run_flight_recorder_lab_tests.step);",
        ),
    ),
}

# How build.zig makes `test-other`: every dependency of `test` that `test-fx`
# does not have, in a call that build() defers so that it runs after the last
# build joins `test`, and that fails when `test-fx` runs a build `test` lacks.
TEST_OTHER_SNIPPETS = (
    'const test_other_step = b.step("test-other",',
    "defer addTestOtherStep(test_step, test_fx_step, test_other_step);",
    "for (test_step.dependencies.items) |dependency| {",
    "if (std.mem.findScalar(*std.Build.Step, test_fx_step.dependencies.items, dependency) == null) test_other_step.dependOn(dependency);",
    "for (test_fx_step.dependencies.items) |dependency| {",
    "if (std.mem.findScalar(*std.Build.Step, test_step.dependencies.items, dependency) == null) {",
)

# Files with named tests that fx's own test binary does not build, each with
# the build that runs them. The files of a named module come from
# scripts/named_modules.py instead (module_tests).
OUTSIDE_FX_TESTS = {
    "core/session_manager/api": "zig build test-session-manager",
    "core/session_manager/catalog": "zig build test-session-manager",
    "core/session_manager/fold": "zig build test-session-manager",
    "core/session_manager/lock_wait": "zig build test-session-manager",
    "core/session_manager/log": "zig build test-session-manager",
    "core/session_manager/recent": "zig build test-session-manager",
    "core/session_manager/schema": "zig build test-session-manager",
    "core/session_manager/session": "zig build test-session-manager",
    "core/session_manager/storage": "zig build test-session-manager",
    "core/session_manager/storage_fault": "zig build test-session-manager (hooks)",
    "core/session_manager/testing_allocator": "zig build test-session-manager",
    "core/session_manager/testing_corpus": "zig build test-session-manager",
    "core/session_manager/trace": "zig build test-session-manager (hooks)",
    "fuzz_seed": "its own module in zig build test",
    "core/shared/testing_permissions": "its own testing_permissions module in zig build test",
    "core/flight_recorder/lab": "zig build test-flight-recorder-lab",
    "core/flight_recorder/lab_script": "zig build test-flight-recorder-lab",
}

# A named test: `test "description"` or `test identifier`, at a line's start
# after spaces or tabs. A description that is not closed on its line names no
# test, and the indent before `test` stays on its line: one that crossed lines
# would rescan every blank line after each line start, which is quadratic. The
# pattern starts with the line feed before the line, so the regex engine jumps
# from line feed to line feed; with `^` in its place it tries every byte, which
# is three times slower. The first line of a file reads as every other line
# does, through a line feed put in front of the file.
_NAMED_TEST = re.compile(rf'\n[ \t]*test{WHITESPACE}+(?:"((?:[^"\\\n]|\\.)*)"|([A-Za-z_][A-Za-z0-9_]*))')
# What the pattern reads first after its line feed. A file that starts with
# none of them holds no test on its first line, so it is searched as it is,
# without a copy of its text.
_TEST_LINE_STARTS = (" ", "\t", "t")


def _named_tests(path: pathlib.Path) -> list[str]:
    return _named_tests_in(zig_text.read(path))


def _named_tests_in(text: str) -> list[str]:
    """The name of each named test in Zig source `text`, as Zig names the
    test: a description with its escapes decoded (`zig_imports.string_value`),
    which may be empty, or an identifier. The name is what a shard's filter
    matches, so `problems` checks the one Zig compiles."""
    searched = "\n" + text if text[:1] in _TEST_LINE_STARTS else text
    # A description without a backslash holds no escape, so it is its own text.
    return [string_value(described) if "\\" in described else described or identifier for described, identifier in _NAMED_TEST.findall(searched)]


# The characters that Python's str.splitlines() takes as a line break and Zig
# accepts in a comment or a string. Every Python script here reads src/
# through scripts/zig_text.py, which cuts lines only at a line feed. `check`
# keeps these out of src/ anyway, for the readers outside these scripts that
# break lines at some of them too, such as JavaScript (U+2028 and U+2029),
# editors, and review tools, and would number the lines after them unlike
# Zig. Zig itself rejects the others that str.splitlines() breaks at, a
# vertical tab, a form feed, and \x1c to \x1e, anywhere, and a carriage
# return in a comment or a string.
_NOT_ZIG_LINE_BREAKS = {
    "\u0085": "a next line character (U+0085)",
    "\u2028": "a line separator (U+2028)",
    "\u2029": "a paragraph separator (U+2029)",
}
# Zig also takes a carriage return between tokens as white space, where
# read_text() would make it a line feed.
_LONE_CARRIAGE_RETURN = re.compile(r"\r(?!\n)")


def _line_breaks(shown: str, text: str) -> list[str]:
    """Names each place in the file `shown`, whose text is `text`, that holds
    a character Python takes as a line break and Zig does not, by its line as
    Zig counts lines."""
    places = []
    # The three characters are beyond ASCII, so most files need no search
    # for them; a carriage return needs one fast search in each file.
    if not text.isascii():
        places += [(at, name) for needle, name in _NOT_ZIG_LINE_BREAKS.items() if needle in text for at in _offsets(text, needle)]
    if "\r" in text:
        places += [(match.start(), "a carriage return that no line feed follows") for match in _LONE_CARRIAGE_RETURN.finditer(text)]
    found = []
    line, counted = 1, 0
    # Each line is counted from the place before, so many places in one file
    # cost one pass over it.
    for at, name in sorted(places):
        line += text.count("\n", counted, at)
        counted = at
        found.append(
            f"{shown}:{line}: holds {name}, which Python takes as a line break and Zig does not, "
            "so a reader of src/ that used str.splitlines() or read_text() would misnumber the lines after it; remove it"
        )
    return found


def _offsets(text: str, needle: str) -> list[int]:
    """Each place `needle` starts in `text`."""
    places = []
    at = text.find(needle)
    while at != -1:
        places.append(at)
        at = text.find(needle, at + 1)
    return places


def _file_tests(path: pathlib.Path, shown: str, line_breaks: list[str] | None) -> list[str]:
    """The named tests of the file `path`, read once; with `line_breaks`, it
    also adds the file's places that Python and Zig count as lines unlike.
    Its own function, so the text does not outlive the file."""
    text = zig_text.read(path)
    if line_breaks is not None:
        line_breaks += _line_breaks(shown, text)
    return _named_tests_in(text)


def test_names(src: pathlib.Path = SRC, line_breaks: list[str] | None = None) -> dict[str, list[str]]:
    """Maps each file with named tests in fx's own test binary, as its path
    from src/ without `.zig`, to its test descriptions. With `line_breaks`, it
    also adds to that list each place in any .zig file of src/ that holds a
    character Python takes as a line break and Zig does not, in the same one
    read of each file."""
    names = {}
    modules = _modules_in(src)
    for path in sorted(src.rglob("*.zig")):
        namespace = path.relative_to(src).with_suffix("").as_posix()
        shown = f"src/{path.relative_to(src).as_posix()}"
        if namespace in OUTSIDE_FX_TESTS or module_of(shown, modules) is not None:
            if line_breaks is not None:
                line_breaks += _line_breaks(shown, zig_text.read(path))
            continue
        found = _file_tests(path, shown, line_breaks)
        if found:
            names[namespace] = found
    return names


def _modules_in(src: pathlib.Path):
    """The named modules whose front door `src`, a tree's src/, holds."""
    return present(lambda door: door.startswith("src/") and (src / door[len("src/") :]).is_file())


def module_tests(src: pathlib.Path = SRC) -> dict[str, str]:
    """Each file with named tests in the folder of a named module, as its
    path from src/ without `.zig`, with the build in TEST_STEP_BUILDS whose
    root is the module's door, which runs its tests. A module without such a
    build gets a name that is none, so outside_problems names it."""
    found = {}
    for module in _modules_in(src):
        door = module.door[len("src/") :]
        build = next((name for name, (root, _) in TEST_STEP_BUILDS.items() if root == door), f"no build: none in TEST_STEP_BUILDS has the root {door}")
        for path in sorted((src / module.folder[len("src/") :]).rglob("*.zig")):
            if _named_tests(path):
                found[path.relative_to(src).with_suffix("").as_posix()] = build
    return found


# A line of a door's top-level `test {` block that imports a file, as
# scripts/arch-move.py writes it for a file it moves into the module.
_DOOR_TEST_IMPORT = re.compile(r'^[ \t]*_ = @import\("([^"]+)"\);[ \t]*$')


def module_door_problems(src: pathlib.Path = SRC) -> list[str]:
    """Each file with named tests in a named module's folder that the door's
    top-level `test {` block does not import. Zig runs a file's tests only
    when a test reaches it, so a file the door merely exports runs none,
    and fx's own test list leaves these files out (test_names)."""
    found = []
    for module in _modules_in(src):
        folder = src / module.folder[len("src/") :]
        door = src / module.door[len("src/") :]
        lines = zig_text.lines(zig_text.read(door))
        start = next((n for n, line in enumerate(lines) if line == "test {"), None)
        block: list[str] = []
        if start is not None:
            end = next((n for n in range(start + 1, len(lines)) if lines[n] == "}"), len(lines))
            block = lines[start + 1 : end]
        tested = {(door.parent / match.group(1)).resolve() for line in block if (match := _DOOR_TEST_IMPORT.match(line)) is not None}
        for path in sorted(folder.rglob("*.zig")):
            if path != door and _named_tests(path) and path.resolve() not in tested:
                relative = path.relative_to(door.parent).as_posix()
                found.append(
                    f"src/{path.relative_to(src).as_posix()} has named tests, but the `test {{` block of {module.door} "
                    f'does not import it, so the module\'s test build skips them: add `_ = @import("{relative}");` to it'
                )
    return found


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


def plan(
    files: dict[str, int],
    count: int,
    run_seconds: Mapping[str, float] | None = None,
    *,
    compile_seconds_per_test: float = COMPILE_SECONDS_PER_TEST,
) -> list[list[str]]:
    """Deals the groups of `files` into `count` shards, each a sorted list of
    groups, by each group's cost: its tests' compile time and, from
    `run_seconds`, its tests' run time."""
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
    measured = run_seconds or {}

    def cost(members: list[str]) -> float:
        return sum(sizes[g] * compile_seconds_per_test + measured.get(g, 0.0) for g in members)

    ordered = sorted(clusters.values(), key=lambda members: (-cost(members), sorted(members)))
    shards: list[list[str]] = [[] for _ in range(count)]
    totals = [0.0] * count
    for members in ordered:
        target = totals.index(min(totals))
        shards[target].extend(members)
        totals[target] += cost(members)
    return [sorted(shard) for shard in shards]


def parse_splits(raw_splits: Iterable[str]) -> dict[str, int]:
    """Parse `--split <group>:<parts>` arguments into a map of group to parts."""
    parsed: dict[str, int] = {}
    for item in raw_splits:
        group, sep, raw_parts = item.rpartition(":")
        if not sep or not group or not re.fullmatch(r"[0-9]+", raw_parts):
            raise ValueError(f"split must be <group>:<parts> with parts >= 2, not {error_preview(item)}")
        parts = int(raw_parts)
        if parts < 2:
            raise ValueError(f"split parts for {group} must be at least 2, not {parts}")
        if group in parsed:
            raise ValueError(f"group {group} is split more than once")
        parsed[group] = parts
    return parsed


def split_group_filters(names: Mapping[str, list[str]], group: str, parts: int) -> list[list[str]]:
    """Split every named test of `group` across `parts` exact-name filter
    shards, keeping any test whose name is a substring of another in the same
    sub-shard so every test matches exactly one shard."""
    if parts < 2:
        raise ValueError(f"split parts for {group} must be at least 2")
    full_names = [
        test_name_prefix(namespace) + description
        for namespace in sorted(names)
        if group_of(namespace) == group
        for description in names[namespace]
    ]
    if not full_names:
        raise ValueError(f"split group {group} has no named unit tests")
    # Deduplicate while keeping source order.
    unique_names = list(dict.fromkeys(full_names))
    parent = list(range(len(unique_names)))

    def root(i: int) -> int:
        while parent[i] != i:
            parent[i] = parent[parent[i]]
            i = parent[i]
        return i

    for i, a in enumerate(unique_names):
        for j, b in enumerate(unique_names):
            if i != j and a in b:
                parent[root(j)] = root(i)

    clusters_by_root: dict[int, list[str]] = defaultdict(list)
    cluster_order: list[int] = []
    for i, name in enumerate(unique_names):
        r = root(i)
        if r not in clusters_by_root:
            cluster_order.append(r)
        clusters_by_root[r].append(name)

    if len(cluster_order) < parts:
        raise ValueError(f"split group {group} has only {len(cluster_order)} independent test cluster(s) for {parts} parts")

    shards: list[list[str]] = [[] for _ in range(parts)]
    for idx, r in enumerate(cluster_order):
        members = clusters_by_root[r]
        # Keep only minimal filters in the cluster (drop names already matched
        # by a shorter filter in the same cluster).
        minimal = [name for name in members if not any(other != name and other in name for other in members)]
        shards[idx % parts].extend(minimal)
    return shards


def filter_plan(
    names: Mapping[str, list[str]],
    count: int,
    run_seconds: Mapping[str, float] | None = None,
    splits: Mapping[str, int] | None = None,
) -> list[list[str]]:
    """Return the filter list for each of `count` shards. Groups named in
    `splits` (`group -> parts`) are split by exact test name into dedicated
    sub-shards, and all remaining groups are balanced across the rest."""
    if not splits:
        files = {namespace: len(found) for namespace, found in names.items()}
        return [[filter_of(group) for group in shard] for shard in plan(files, count, run_seconds)]
    split_total = sum(splits.values())
    rest_count = count - split_total
    if rest_count < 1:
        raise ValueError(f"shard count {count} must exceed the {split_total} split sub-shard(s)")
    rest_files = {namespace: len(found) for namespace, found in names.items() if group_of(namespace) not in splits}
    if not rest_files:
        raise ValueError("no unsplit groups remain for the non-split shards")
    rest_shards = [[filter_of(group) for group in shard] for shard in plan(rest_files, rest_count, run_seconds)]
    split_shards: list[list[str]] = []
    for group in sorted(splits):
        split_shards.extend(split_group_filters(names, group, splits[group]))
    return rest_shards + split_shards


def filters(
    files: dict[str, int],
    index: int,
    count: int,
    run_seconds: Mapping[str, float] | None = None,
    *,
    names: Mapping[str, list[str]] | None = None,
    splits: Mapping[str, int] | None = None,
    compile_seconds_per_test: float = COMPILE_SECONDS_PER_TEST,
) -> list[str]:
    if count < 1:
        raise ValueError("the shard count must be at least 1")
    if not 0 <= index < count:
        raise ValueError(f"the shard index must be from 0 to {count - 1}")
    if splits:
        if names is None:
            raise ValueError("test names are required when splitting a group")
        return filter_plan(names, count, run_seconds, splits)[index]
    return [filter_of(group) for group in plan(files, count, run_seconds, compile_seconds_per_test=compile_seconds_per_test)[index]]


def read_weights(path: pathlib.Path = WEIGHTS) -> dict[str, float]:
    """The measured run seconds of each listed group."""
    value = json.loads(path.read_text(encoding="utf-8"))
    groups = value.get("run_seconds") if isinstance(value, dict) else None
    if not isinstance(groups, dict) or not all(isinstance(k, str) and isinstance(v, (int, float)) and not isinstance(v, bool) for k, v in groups.items()):
        raise ValueError(f"{path.name} must hold run_seconds, a map of each group to its seconds")
    return {group: float(seconds) for group, seconds in groups.items()}


def weights_problems(files: dict[str, int], run_seconds: Mapping[str, float]) -> list[str]:
    """Each listed group the tree no longer has, and each time that is not
    positive."""
    groups = {group_of(namespace) for namespace in files}
    found = [
        f"scripts/{WEIGHTS.name} lists {group}, which no unit test file is in: remove it, or run `time` again"
        for group in sorted(set(run_seconds) - groups)
    ]
    found += [f"scripts/{WEIGHTS.name} gives {group} {seconds} seconds, not a positive number" for group, seconds in sorted(run_seconds.items()) if not seconds > 0]
    return found


# A test's line as the test runner prints it outside the build runner: its
# number and the test count, then its name and `...`, before the test runs.
_TEST_START = re.compile(rb"(?:^|\n)(\d+)/\d+ ")
_TEST_LINE = re.compile(r"(?m)^(\d+)/\d+ (.+?)\.\.\.")


def test_seconds(chunks: Iterable[tuple[float, bytes]], end: float) -> dict[str, float]:
    """Each test's run time from a test binary's output: its chunks of bytes,
    each with the time it arrived, and the time the binary ended. A test runs
    from its line's start until the next test's line, or the end."""
    starts: dict[int, float] = {}
    output = bytearray()
    for at, chunk in chunks:
        # The end of the output before the chunk joins a line split across
        # chunks; a start found there again keeps its first time.
        for found in _TEST_START.finditer(bytes(output[-64:]) + chunk):
            starts.setdefault(int(found.group(1)), at)
        output += chunk
    names = {int(number): name for number, name in _TEST_LINE.findall(output.decode("utf-8", "replace"))}
    order = sorted(starts)
    return {
        names.get(number, f"#{number}"): (starts[order[index + 1]] if index + 1 < len(order) else end) - starts[number]
        for index, number in enumerate(order)
    }


def group_seconds(seconds: Mapping[str, float], files: Iterable[str]) -> dict[str, float]:
    """The run seconds of each group, from each test's run seconds; a name
    that no test file starts is left out."""
    prefixes = sorted(((test_name_prefix(namespace), group_of(namespace)) for namespace in files), key=lambda item: -len(item[0]))
    totals: dict[str, float] = defaultdict(float)
    for name, value in seconds.items():
        group = next((group for prefix, group in prefixes if name.startswith(prefix)), None)
        if group is not None:
            totals[group] += value
    return dict(totals)


def weights_text(totals: Mapping[str, float]) -> str:
    """The weights file for the run seconds `totals`: each group that ran for
    MIN_LISTED_RUN_SECONDS or more, to the tenth of a second."""
    listed = {group: round(seconds, 1) for group, seconds in sorted(totals.items()) if seconds >= MIN_LISTED_RUN_SECONDS}
    return json.dumps({"run_seconds": listed}, indent=2) + "\n"


# The longest one shard's test binary may run; the slowest ran about 14
# minutes on 8 CPUs.
TIME_LIMIT_SECONDS = 3600


def time_binary(binary: str) -> dict[str, float]:
    """Runs one test binary as the build runner would, without TMUX and with
    TMUX_TMPDIR in the cache folder (build_test_env.zig), and gives each
    test's run seconds. A binary that fails or runs past TIME_LIMIT_SECONDS
    gives no times."""
    environment = {name: value for name, value in os.environ.items() if name not in ("TMUX", "TMUX_PANE")}
    environment["TMUX_TMPDIR"] = ".zig-cache"
    chunks: list[tuple[float, bytes]] = []
    with child_process.started([binary], cwd=REPO_ROOT, env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as child:
        began = time.monotonic()
        child.read("stdout", lambda chunk: chunks.append((time.monotonic() - began, bytes(chunk))))
        ended = child.wait(TIME_LIMIT_SECONDS)
        child.finish()
        status = child.process.returncode
    if not ended or status != 0:
        raise RuntimeError(f"{binary} {'ran past its time limit' if not ended else f'failed with exit status {status}'}, so its times are not written")
    return test_seconds(chunks, time.monotonic() - began)


def problems(
    files: dict[str, int],
    count: int,
    names: dict[str, list[str]] | None = None,
    run_seconds: Mapping[str, float] | None = None,
    splits: Mapping[str, int] | None = None,
) -> list[str]:
    """Lists every test that no shard or more than one shard selects, and every
    shard with no tests, in the plan that `run_seconds` weighs. Without
    `names`, it checks each file's test name prefix only."""
    if splits:
        if names is None:
            raise ValueError("test names are required when checking split shards")
        shard_filters = filter_plan(names, count, run_seconds, splits)
    else:
        shard_filters = [[filter_of(g) for g in shard] for shard in plan(files, count, run_seconds)]
    non_empty = [(i, shard) for i, shard in enumerate(shard_filters) if shard]
    found = []
    for namespace in files:
        prefix = test_name_prefix(namespace)
        for description in (names or {}).get(namespace, [""]):
            name = prefix + description
            selecting = [i for i, shard in non_empty if any(f in name for f in shard)]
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
    """Lists what is wrong with src/unit_test_files.zig, the one answer every
    caller reads, `check` and the PGSO unit test shards alike: an import that
    is not one of its list lines, a file with named tests that it leaves out,
    or a listed file that is gone or has no named tests. Zig reads the imports
    in any order, so their order is not checked.
    The module boundary checks skip this file, so it may import only files
    with tests of their own. `files` is `test_files(src)` when the caller has
    it already."""
    path = src / IMPORTS_FILE
    if not path.is_file():
        return [f"src/{IMPORTS_FILE} is missing"]
    # The file keeps its bytes, so a line that is not UTF-8 is named, not a crash.
    text = zig_text.read(path)
    fix = f"run python3 -m scripts.unit_test_shards imports > src/{IMPORTS_FILE}"
    listed = _IMPORT_LINE.findall(text)
    found = []
    bad_lines = [number for number, line in enumerate(zig_text.lines(text), 1) if not _ALLOWED_LINE.match(line)]
    if bad_lines or len(_ANY_IMPORT.findall(text)) != len(listed):
        where = f" (line {bad_lines[0]})" if bad_lines else ""
        found.append(f"src/{IMPORTS_FILE} has an import or a line outside its list{where}: {fix}")
    test_paths = {f"{namespace}.zig" for namespace in (test_files(src) if files is None else files)}
    for name in listed:
        if not (src / name).is_file():
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which is gone: {fix}")
        elif name not in test_paths:
            found.append(f"src/{IMPORTS_FILE} imports src/{name}, which has no named tests: {fix}")
    # A filtered local `zig build test-fx` compiles only the files this list
    # reaches, so a file it leaves out has tests that run in CI alone.
    left_out = sorted(test_paths - set(listed))
    if left_out:
        found.append(f"src/{IMPORTS_FILE} leaves out {len(left_out)} file(s) with named tests, such as src/{left_out[0]}: {fix}")
    return found


# A string on one line, which a comment marker may sit inside, or a Zig `//`
# line comment. An unclosed string runs to the line's end: a closed-only
# pattern would retry from each quote inside it, which is quadratic.
_DOUBLE_QUOTED = r'"(?:[^"\\\n]|\\.?)*(?:"|$)'
_ZIG_CHAR_LITERAL = r"'(?:[^'\\\n]|\\.?)*(?:'|$)"
_YAML_SINGLE_QUOTED = r"'(?:[^'\n]|'')*'"
_ZIG_COMMENT = re.compile(rf"({_ZIG_CHAR_LITERAL}|{_DOUBLE_QUOTED})|//[^\n]*", re.M)
# A YAML or shell `#` comment starts after a space or at a line's start.
_YAML_COMMENT = re.compile(rf"({_YAML_SINGLE_QUOTED}|{_DOUBLE_QUOTED})|(?<!\S)#[^\n]*", re.M)


def _without_comments(text: str, comment: re.Pattern[str]) -> str:
    """`text` with each comment removed, except a marker inside a string."""
    return comment.sub(lambda match: match.group(1) or "", text)


def _has_snippet(text: str, snippet: str) -> bool:
    """Whether `snippet`, with its spaces collapsed, starts at a word boundary in
    `text`. A longer name that ends with it, such as
    `session_manager_test_step.dependOn(...)` or `mystep="test"`, does not count."""
    pattern = r"(?<![A-Za-z0-9_])" + re.escape(" ".join(snippet.split()))
    return re.search(pattern, text) is not None


def _reachable_zig_files(src: pathlib.Path, root_rel: str) -> set[str]:
    root_path = (src / root_rel).resolve()
    if not root_path.is_file():
        return set()
    src_resolved = src.resolve()
    seen: set[pathlib.Path] = {root_path}
    level = [root_path]
    reachable: set[str] = set()
    # Breadth first, one level of files in each run of Zig's parser, so
    # space, comments, and zig fmt's trailing comma inside the call never
    # hide an import.
    while level:
        facts = zig_facts.read(src_resolved, [str(path) for path in level])
        following = []
        for current in level:
            try:
                reachable.add(current.relative_to(src_resolved).as_posix())
            except ValueError:
                continue
            # A file Zig cannot parse imports nothing it can follow; the
            # build reports it.
            for _, rel in facts[str(current)].imports:
                if not rel.endswith(".zig"):
                    continue
                try:
                    target = (current.parent / rel).resolve()
                    found = target not in seen and target.is_file()
                except (OSError, RuntimeError, ValueError):
                    # A path with a NUL or a lone surrogate names no file, and
                    # Zig rejects it too; a link loop leads to none.
                    continue
                if found:
                    seen.add(target)
                    following.append(target)
        level = following
    return reachable


# The unit job's branch for the other builds, up to its `fi`.
_OTHER_BRANCH = re.compile(r'(?<![A-Za-z0-9_])if \[ "\$UNIT_SHARD" = other \]; then\n(?P<body>.*?)\n[ \t]*fi(?![A-Za-z0-9_])', re.S)
# pr.yml's unit job, up to the next job, and its matrix entry for the other
# builds, so removing the entry, which drops their builds from CI, fails.
_UNIT_JOB = re.compile(r"^  (?:unit|zig_mode):\n(?P<body>(?:(?:    [^\n]*)?\n)*)", re.M)
_OTHER_ENTRY = re.compile(
    r'^[ \t]*- (?:shard: other[ \t]*\n[ \t]+label: "other builds"|\{shard: other, label: "other builds"\})[ \t]*$',
    re.M,
)
_WORKFLOW_JOB = re.compile(r"^  (?P<id>[A-Za-z0-9_-]+):\n(?P<body>(?:(?:    [^\n]*)?\n)*)", re.M)


def outside_problems(
    outside: dict[str, str] | None = None,
    *,
    src: pathlib.Path = SRC,
    build_zig_text: str | None = None,
    ci_yml_text: str | None = None,
) -> list[str]:
    """Proves every OUTSIDE_FX_TESTS entry names a real build that `zig build
    test` runs and that reaches that file, and that CI runs those builds:
    pr.yml's unit job has its `other` matrix entry, whose branch runs `zig build
    test-other`, and build.zig makes that step from every build of `test` that
    `test-fx` lacks. By default it proves OUTSIDE_FX_TESTS and module_tests."""
    if outside is None:
        outside = OUTSIDE_FX_TESTS | module_tests(src)
    build_text = zig_text.read(BUILD_ZIG) if build_zig_text is None else build_zig_text
    ci_text = PR_YML.read_text(encoding="utf-8") if ci_yml_text is None else ci_yml_text
    normalized_build = " ".join(_without_comments(build_text, _ZIG_COMMENT).split())
    ci_text = _without_comments(ci_text, _YAML_COMMENT)
    found: list[str] = []

    branch = _OTHER_BRANCH.search(ci_text)
    if branch is None or not any(step == "test-other" for step, _ in unit_test_commands(branch.group("body"))):
        found.append(".github/workflows/pr.yml does not run `zig build test-other` on the unit job's other builds")
        return found
    job = _UNIT_JOB.search(ci_text)
    if job is None or _OTHER_ENTRY.search(job.group("body")) is None:
        found.append('.github/workflows/pr.yml has no `- shard: other` entry, labeled "other builds", in the unit job\'s matrix')
        return found
    if not all(_has_snippet(normalized_build, snippet) for snippet in TEST_OTHER_SNIPPETS):
        found.append("build.zig does not make `test-other` from every build of `test` that `test-fx` lacks")
        return found

    build_reachable: dict[str, set[str]] = {}
    build_errors: dict[str, str] = {}
    for build_name, (root_rel, snippets) in TEST_STEP_BUILDS.items():
        missing = [" ".join(snippet.split()) for snippet in snippets if not _has_snippet(normalized_build, snippet)]
        if missing:
            build_errors[build_name] = f"build.zig does not wire {build_name!r} into test_step (missing {missing[0]!r})"
        else:
            build_reachable[build_name] = _reachable_zig_files(src, root_rel)

    for namespace, build_name in outside.items():
        path = src / f"{namespace}.zig"
        if not path.is_file():
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which is missing")
            continue
        if not _named_tests(path):
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which has no named tests")
            continue
        if build_name not in TEST_STEP_BUILDS:
            found.append(
                f"OUTSIDE_FX_TESTS[src/{namespace}.zig] names {build_name!r}, which is not a test_step build"
            )
            continue
        if build_name in build_errors:
            found.append(f"OUTSIDE_FX_TESTS[src/{namespace}.zig]: {build_errors[build_name]}")
            continue
        if f"{namespace}.zig" not in build_reachable[build_name]:
            found.append(
                f"OUTSIDE_FX_TESTS[src/{namespace}.zig] is not reachable from {TEST_STEP_BUILDS[build_name][0]} in {build_name!r}"
            )
    return found


# A `zig build` command at the start of a line or after `timeout <limit>`, so
# a message that names one, such as a `printf`, is none.
_ZIG_BUILD_COMMAND = re.compile(r"^[ \t]*(?:timeout \S+ )?zig build (?P<args>[^\n]*)", re.M)
# The steps that run unit tests: a shard's `"$step"` and the other builds'.
UNIT_TEST_STEPS = ('"$step"', "test-other")
_TEST_TIMEOUT = re.compile(r"--test-timeout[ =](\S+)")


def unit_test_commands(text: str) -> list[tuple[str, str]]:
    """The step and the whole command of each `zig build` command in `text`
    that runs a unit test step, wherever the step sits among its arguments,
    as in `zig build -Doptimize=ReleaseSafe test-other`."""
    found: list[tuple[str, str]] = []
    for match in _ZIG_BUILD_COMMAND.finditer(text):
        steps = [arg for arg in match.group("args").split() if arg in UNIT_TEST_STEPS]
        if steps:
            found.append((steps[0], match.group(0).strip()))
    return found


def timeout_problems(workflows: dict[str, str] | None = None) -> list[str]:
    """Proves that in each workflow job every unit test command, the shards' and
    the other builds', passes `--test-timeout` with one value, so a test that
    hangs in any of them is named and stopped while the rest run."""
    if workflows is None:
        workflows = {path.relative_to(REPO_ROOT).as_posix(): path.read_text(encoding="utf-8") for path in (PR_YML, NIGHTLY_YML)}
    found: list[str] = []
    for name, text in workflows.items():
        clean = _without_comments(text, _YAML_COMMENT)
        jobs = [(m.group("id"), m.group("body")) for m in _WORKFLOW_JOB.finditer(clean)] if "\njobs:" in clean or clean.startswith("jobs:") else []
        scopes = [(f"{name} ({job_id})", body) for job_id, body in jobs] if jobs else [(name, clean)]
        any_commands = False
        for scope_name, body in scopes:
            commands = [command for _, command in unit_test_commands(body)]
            if not commands:
                continue
            any_commands = True
            values: set[str] = set()
            for command in commands:
                timeout = _TEST_TIMEOUT.search(command)
                if timeout is None:
                    found.append(f"{scope_name}: `{command}` passes no --test-timeout")
                else:
                    values.add(timeout.group(1))
            if len(values) > 1:
                found.append(f"{scope_name}: its unit test commands pass different --test-timeout values ({', '.join(sorted(values))})")
        if not any_commands:
            found.append(f'{name} runs no unit test command (`zig build "$step"` or `zig build test-other`)')
    return found


MAX_SHARD_DIGITS = 4
MAX_SHARD_ERROR_PREVIEW = 40


def error_preview(text: str) -> str:
    """Truncate long raw CLI input for error messages."""
    if len(text) <= MAX_SHARD_ERROR_PREVIEW:
        return text
    return f"{text[:MAX_SHARD_ERROR_PREVIEW - 3]}..."


def usage_error(argv: list[str]) -> str | None:
    """Why the shard index or count in `argv` is not usable, if it is not."""
    numbers = argv[2:]
    if not all(re.fullmatch(r"-?[0-9]+", value) for value in numbers):
        return f"the shard index and count must be whole numbers, not {error_preview(' '.join(numbers))}"
    if any(len(value.removeprefix("-")) > MAX_SHARD_DIGITS for value in numbers):
        return (
            f"the shard index and count must be at most {MAX_SHARD_DIGITS} digits, "
            f"not {error_preview(' '.join(numbers))}"
        )
    count = int(numbers[-1])
    if count < 1:
        return "the shard count must be at least 1"
    if len(numbers) == 2 and not 0 <= int(numbers[0]) < count:
        return f"the shard index must be from 0 to {count - 1}"
    return None


def _extract_splits(argv: list[str]) -> tuple[list[str], list[str]] | tuple[None, None]:
    """Split `argv` into positional args and `--split <group>:<parts>` values.
    Returns (None, None) on a dangling `--split`."""
    positional: list[str] = []
    raw_splits: list[str] = []
    i = 0
    while i < len(argv):
        if argv[i] == "--split":
            if i + 1 >= len(argv):
                return None, None
            raw_splits.append(argv[i + 1])
            i += 2
        elif argv[i].startswith("--split="):
            raw_splits.append(argv[i].split("=", 1)[1])
            i += 1
        else:
            positional.append(argv[i])
            i += 1
    return positional, raw_splits


def main(argv: list[str]) -> int:
    positional, raw_splits = _extract_splits(argv)
    if positional is None or raw_splits is None:
        print("error: --split requires a <group>:<parts> argument", file=sys.stderr)
        print(__doc__, file=sys.stderr)
        return 2
    if (len(positional) == 4 and positional[1] == "filters") or (len(positional) == 3 and positional[1] == "check"):
        problem = usage_error(positional)
        if problem is not None:
            print(f"error: {display(problem)}", file=sys.stderr)
            print(__doc__, file=sys.stderr)
            return 2
    elif raw_splits:
        print(__doc__, file=sys.stderr)
        return 2
    return run(positional, raw_splits)


def run(argv: list[str], raw_splits: list[str] | None = None) -> int:
    try:
        splits = parse_splits(raw_splits or ())
    except ValueError as error:
        print(f"error: {display(str(error))}", file=sys.stderr)
        print(__doc__, file=sys.stderr)
        return 2
    if len(argv) == 4 and argv[1] == "filters":
        names = test_names() if splits else None
        files = {namespace: len(found) for namespace, found in names.items()} if names is not None else test_files()
        try:
            values = filters(files, int(argv[2]), int(argv[3]), read_weights(), names=names, splits=splits or None)
        except ValueError as error:
            print(f"error: {display(str(error))}", file=sys.stderr)
            return 2
        for value in values:
            print(f"-Dtest-filter={value}")
        return 0
    if len(argv) == 3 and argv[1] == "check":
        line_breaks: list[str] = []
        names = test_names(SRC, line_breaks)
        files = {namespace: len(found) for namespace, found in names.items()}
        try:
            outside = outside_problems()
        except zig_facts.FactsError as error:
            show_error("error", error)
            return 2
        run_seconds = read_weights()
        try:
            shard_problems = problems(files, int(argv[2]), names, run_seconds, splits=splits or None)
        except ValueError as error:
            print(f"error: {display(str(error))}", file=sys.stderr)
            return 2
        found = line_breaks + imports_problems(SRC, files) + outside + module_door_problems(SRC) + timeout_problems() + weights_problems(files, run_seconds) + shard_problems
        # A problem names paths and imports from the repository.
        for line in found:
            print(display(line), file=sys.stderr)
        return 1 if found else 0
    if len(argv) == 2 and argv[1] == "imports":
        sys.stdout.write(imports_text(test_files()))
        return 0
    if len(argv) >= 3 and argv[1] == "time":
        files = test_files()
        seconds: dict[str, float] = {}
        for binary in argv[2:]:
            try:
                seconds.update(time_binary(binary))
            except (OSError, RuntimeError) as error:
                show_error("error", error)
                return 1
        WEIGHTS.write_text(weights_text(group_seconds(seconds, files)), encoding="utf-8")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
