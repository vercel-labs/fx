"""Split fx's own unit tests into CI shards by test name.

Zig names a unit test after its file's path from src/, such as
`core.agent.runtime.assistant_stream.test.streams text` for a test in
src/libfx/agent/runtime/assistant_stream.zig. `zig build test-fx` takes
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
in another build are listed in OUTSIDE_FX_TESTS, and the files of a named
module folder with its own test build in OUTSIDE_FX_TEST_FOLDERS.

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
BUILD_ZIG = REPO_ROOT / "build.zig"
CI_YML = REPO_ROOT / ".github" / "workflows" / "ci.yml"
IMPORTS_FILE = "unit_test_files.zig"

# Builds that are separate from fx's own test binary and that CI shard 0's
# `zig build test` runs unconditionally (`test_step.dependOn(...)` in build.zig).
TEST_STEP_BUILDS: dict[str, tuple[str, tuple[str, ...]]] = {
    "zig build test-session-manager": (
        "libfx/session_manager/api.zig",
        (
            'root_source_file = b.path("src/libfx/session_manager/api.zig")',
            "const session_manager_tests = b.addTest(.{ .root_module = session_manager_test_modules.session_manager });",
            "const run_session_manager_tests = b.addRunArtifact(session_manager_tests);",
            "test_step.dependOn(&run_session_manager_tests.step);",
        ),
    ),
    "zig build test-session-manager (hooks)": (
        "libfx/session_manager/api.zig",
        (
            'root_source_file = b.path("src/libfx/session_manager/api.zig")',
            "const session_manager_hook_tests = b.addTest(.{ .root_module = session_manager_hook_test_modules.session_manager });",
            "const run_session_manager_hook_tests = b.addRunArtifact(session_manager_hook_tests);",
            "test_step.dependOn(&run_session_manager_hook_tests.step);",
        ),
    ),
    "zig build test-session-manager (storage)": (
        "core/session_storage/session_storage.zig",
        (
            'root_source_file = b.path("src/core/session_storage/session_storage.zig")',
            "const session_storage_tests = b.addTest(.{ .root_module = session_manager_test_modules.session_storage });",
            "const run_session_storage_tests = b.addRunArtifact(session_storage_tests);",
            "test_step.dependOn(&run_session_storage_tests.step);",
        ),
    ),
    "zig build test-session-manager (storage, hooks)": (
        "core/session_storage/session_storage.zig",
        (
            'root_source_file = b.path("src/core/session_storage/session_storage.zig")',
            "const session_storage_hook_tests = b.addTest(.{ .root_module = session_manager_hook_test_modules.session_storage });",
            "const run_session_storage_hook_tests = b.addRunArtifact(session_storage_hook_tests);",
            "test_step.dependOn(&run_session_storage_hook_tests.step);",
        ),
    ),
    "its own module in zig build test": (
        "fuzz_seed.zig",
        (
            'root_source_file = b.path("src/fuzz_seed.zig")',
            "test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fuzz_seed })).step);",
        ),
    ),
    "zig build test-shared": (
        "core/shared/shared.zig",
        (
            'root_source_file = b.path("src/core/shared/shared.zig")',
            "const shared_tests_all = b.addTest(.{ .root_module = shared_test_module });",
            "const run_shared_tests_all = b.addRunArtifact(shared_tests_all);",
            "test_step.dependOn(&run_shared_tests_all.step);",
        ),
    ),
    "zig build test-hooks": (
        "hooks/hooks.zig",
        (
            'root_source_file = b.path("src/hooks/hooks.zig")',
            "const hooks_tests_all = b.addTest(.{ .root_module = hooks_test_module });",
            "const run_hooks_tests_all = b.addRunArtifact(hooks_tests_all);",
            "test_step.dependOn(&run_hooks_tests_all.step);",
        ),
    ),
    "zig build test-flight-recorder-lab": (
        "core/flight_recorder/lab.zig",
        (
            '.root_source_file = b.path("src/core/flight_recorder/lab.zig")',
            "const flight_recorder_lab_tests = b.addTest(.{ .root_module = flight_recorder_lab.root_module, });",
            "const run_flight_recorder_lab_tests = b.addRunArtifact(flight_recorder_lab_tests);",
            "test_step.dependOn(&run_flight_recorder_lab_tests.step);",
        ),
    ),
}

# Files with named tests that fx's own test binary does not build, each with
# the build that runs them.
OUTSIDE_FX_TESTS = {
    "libfx/session_manager/api": "zig build test-session-manager",
    "libfx/session_manager/catalog": "zig build test-session-manager",
    "libfx/session_manager/fold": "zig build test-session-manager",
    "libfx/session_manager/lock_record": "zig build test-session-manager",
    "libfx/session_manager/log": "zig build test-session-manager",
    "libfx/session_manager/schema": "zig build test-session-manager",
    "libfx/session_manager/session": "zig build test-session-manager",
    "libfx/session_manager/trace": "zig build test-session-manager (hooks)",
    "core/session_storage/lock_wait": "zig build test-session-manager (storage)",
    "core/session_storage/storage": "zig build test-session-manager (storage)",
    "core/session_storage/storage_fault": "zig build test-session-manager (storage, hooks)",
    "fuzz_seed": "its own module in zig build test",
    "core/flight_recorder/lab": "zig build test-flight-recorder-lab",
    "core/flight_recorder/lab_script": "zig build test-flight-recorder-lab",
}

# Named module folders whose files' tests run in the module's own test build,
# each with that build. Every file with named tests under the folder belongs
# to it, so a new file there needs no list entry.
OUTSIDE_FX_TEST_FOLDERS = {
    "core/shared/": "zig build test-shared",
    "hooks/": "zig build test-hooks",
}


def outside_build(namespace: str) -> str | None:
    """The build that runs the tests of `namespace`, a path from src/ without
    `.zig`, when fx's own test binary does not."""
    if namespace in OUTSIDE_FX_TESTS:
        return OUTSIDE_FX_TESTS[namespace]
    for folder, build_name in OUTSIDE_FX_TEST_FOLDERS.items():
        if namespace.startswith(folder):
            return build_name
    return None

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
        if outside_build(namespace) is not None:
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


_ZIG_IMPORT = re.compile(r'@import\("([^"]+\.zig)"\)')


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
    seen: set[pathlib.Path] = set()
    queue = [root_path]
    reachable: set[str] = set()
    while queue:
        current = queue.pop()
        if current in seen or not current.is_file():
            continue
        seen.add(current)
        try:
            reachable.add(current.relative_to(src_resolved).as_posix())
        except ValueError:
            continue
        code = _without_comments(current.read_text(encoding="utf-8", errors="replace"), _ZIG_COMMENT)
        for rel in _ZIG_IMPORT.findall(code):
            target = (current.parent / rel).resolve()
            if target not in seen and target.is_file():
                queue.append(target)
    return reachable


def outside_problems(
    outside: dict[str, str] = OUTSIDE_FX_TESTS,
    *,
    folders: dict[str, str] = OUTSIDE_FX_TEST_FOLDERS,
    src: pathlib.Path = SRC,
    build_zig_text: str | None = None,
    ci_yml_text: str | None = None,
) -> list[str]:
    """Proves every OUTSIDE_FX_TESTS entry, and every file with named tests in
    an OUTSIDE_FX_TEST_FOLDERS folder, names a real build that CI shard 0's
    `zig build test` runs and that reaches that file."""
    build_text = BUILD_ZIG.read_text(encoding="utf-8") if build_zig_text is None else build_zig_text
    ci_text = CI_YML.read_text(encoding="utf-8") if ci_yml_text is None else ci_yml_text
    normalized_build = " ".join(_without_comments(build_text, _ZIG_COMMENT).split())
    ci_text = _without_comments(ci_text, _YAML_COMMENT)
    found: list[str] = []

    if (
        not _has_snippet(ci_text, 'if [ "$UNIT_SHARD" = 0 ]; then')
        or not _has_snippet(ci_text, 'step="test"')
        or not _has_snippet(ci_text, 'zig build "$step"')
    ):
        found.append(".github/workflows/ci.yml does not run `zig build test` on shard 0")
        return found

    build_reachable: dict[str, set[str]] = {}
    build_errors: dict[str, str] = {}
    for build_name, (root_rel, snippets) in TEST_STEP_BUILDS.items():
        missing = [" ".join(snippet.split()) for snippet in snippets if not _has_snippet(normalized_build, snippet)]
        if missing:
            build_errors[build_name] = f"build.zig does not wire {build_name!r} into test_step (missing {missing[0]!r})"
        else:
            build_reachable[build_name] = _reachable_zig_files(src, root_rel)

    entries = dict(outside)
    for folder, build_name in folders.items():
        for path in sorted((src / folder).glob("*.zig")):
            namespace = path.relative_to(src).with_suffix("").as_posix()
            if namespace not in entries and _named_tests(path):
                entries[namespace] = build_name
    for namespace, build_name in entries.items():
        path = src / f"{namespace}.zig"
        if not path.is_file():
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which is missing")
            continue
        if not _named_tests(path):
            found.append(f"OUTSIDE_FX_TESTS names src/{namespace}.zig, which has no named tests")
            continue
        if build_name not in TEST_STEP_BUILDS:
            found.append(
                f"OUTSIDE_FX_TESTS[src/{namespace}.zig] names {build_name!r}, which is not a CI shard-0 test_step build"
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
        found = imports_problems(SRC, files) + outside_problems() + problems(files, int(argv[2]), names)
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
