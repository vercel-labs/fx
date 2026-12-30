from __future__ import annotations

import json
import io
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr
from unittest import mock

from scripts import unit_test_shards as shards
from scripts import zig_facts, zig_text
from scripts.tests.test_ci_modules import LIST, runs_module
from scripts.tests.workflow_text import (
    header_line,
    run_script,
    step_or_empty,
    step_start,
    top_level_block,
    workflow_files,
    workflow_job,
    workflow_job_span,
    workflow_step,
)

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def fake_src(root: pathlib.Path, files: dict[str, int]) -> pathlib.Path:
    """Writes `files`, each a path from src/ without `.zig` and its number of
    named tests, under root/src."""
    src = root / "src"
    for namespace, count in files.items():
        path = src / f"{namespace}.zig"
        path.parent.mkdir(parents=True, exist_ok=True)
        tests = "".join(f'test "case {i}" {{}}\n' for i in range(count))
        path.write_text("const std = @import(\"std\");\ntest {}\n" + tests, encoding="utf-8")
    return src


def unit_cache_keys(workflow: str) -> list[str]:
    """Every literal pr-unit-* or ci-unit-* Zig cache key in `workflow`, quoted
    or not, with or without a trailing comment; keys built from an expression
    are left out."""
    keys = []
    for value in re.findall(r"(?m)^[ \t]+cache-key:[ \t]*(.+?)[ \t]*$", workflow):
        value = re.sub(r"[ \t]+#.*$", "", value).strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if value.startswith(("pr-unit-", "ci-unit-")) and "${{" not in value:
            keys.append(value)
    return keys


def unsaved_unit_cache_keys(folder: pathlib.Path, saved: set[str]) -> list[tuple[str, str]]:
    """Each workflow in `folder`, `*.yml` or `*.yaml`, with a literal unit cache
    key that main does not save, as (file name, key)."""
    return [
        (workflow.name, key)
        for workflow in workflow_files(folder)
        for key in unit_cache_keys(workflow.read_text(encoding="utf-8"))
        if key not in saved
    ]


def selecting_shards(filters_by_shard: list[list[str]], namespace: str) -> list[int]:
    name = shards.test_name_prefix(namespace) + "a description"
    return [i for i, filters in enumerate(filters_by_shard) if any(f in name for f in filters)]


NON_HOOK_BUILD = "zig build test-session-manager"
HOOK_BUILD = "zig build test-session-manager (hooks)"
CI_MESSAGE = ".github/workflows/pr.yml does not run `zig build test-other` on the unit job's other builds"
BUILD_MESSAGE = "build.zig does not make `test-other` from every build of `test` that `test-fx` lacks"
# The unit job's matrix entry for the other builds, which every fixture
# ci.yml that should pass holds.
CI_UNIT_MATRIX = '  zig_mode:\n    strategy:\n      matrix:\n        include:\n          - shard: other\n            label: "other builds"\n'
CI_TEST_OTHER = CI_UNIT_MATRIX + 'if [ "$UNIT_SHARD" = other ]; then\n  zig build test-other -Doptimize=ReleaseSafe\nfi\n'
# How build.zig makes `test-other`, which every fixture build.zig holds.
TEST_OTHER_BUILD_ZIG = "\n".join(shards.TEST_OTHER_SNIPPETS)
SESSION_BUILD_LINES = (
    'root_source_file = b.path("src/core/session_manager/api.zig")',
    "const session_manager_tests = b.addTest(.{ .root_module = session_manager });",
    "const run_session_manager_tests = runTests(b, session_manager_tests);",
    "test_step.dependOn(&run_session_manager_tests.step);",
)
SESSION_BUILD_ZIG = "\n".join(SESSION_BUILD_LINES) + "\n" + TEST_OTHER_BUILD_ZIG
HOOK_BUILD_ZIG = "\n".join(
    (
        'root_source_file = b.path("src/core/session_manager/api.zig")',
        "const session_manager_hook_tests = b.addTest(.{",
        "    .root_module = sessionManagerModule(b, target, optimize, null, true, fuzz_corpora),",
        "});",
        "const run_session_manager_hook_tests = runTests(b, session_manager_hook_tests);",
        "test_step.dependOn(&run_session_manager_hook_tests.step);",
    )
)


def write_zig(src: pathlib.Path, rel: str, text: str) -> None:
    path = src / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def session_manager_src(root: pathlib.Path) -> pathlib.Path:
    """A src/ whose session manager API imports its storage, fault, and trace
    files, each with one test, as the hook build compiles them."""
    src = root / "src"
    write_zig(
        src,
        "core/session_manager/api.zig",
        'const storage = @import("storage.zig");\nconst faults = @import("storage_fault.zig");\n'
        'const trace = @import("trace.zig");\ntest "api" {}\n',
    )
    for name in ("storage", "storage_fault", "trace"):
        write_zig(src, f"core/session_manager/{name}.zig", f'test "{name}" {{}}\n')
    return src


IMPORTS_WRITE = "python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig"
SHARD_BUILD = 'zig build "$step"'
SHARD_FILTERS = '"${filters[@]}"'
# The unit test job. Other jobs, such as the macOS compile, write the imports
# file too, so the checks read only this one.
UNIT_JOB = "unit"
UNIT_TEST_STEP = "      - name: Test\n"
LIVE_JOB = "e2e_acp_live"
SHARD_CHECK = "python3 -m scripts.unit_test_shards check"


def with_line_commented(ci: str, needle: str) -> str:
    """`ci` with the one line that holds `needle` commented out."""
    lines = [line for line in ci.splitlines(keepends=True) if needle in line]
    if len(lines) != 1:
        raise AssertionError(f"expected one line with {needle!r}, found {len(lines)}")
    return ci.replace(lines[0], "# " + lines[0])


def with_unit_job_line_commented(ci: str, needle: str) -> str:
    """`ci` with the one line of the unit test job that holds `needle`
    commented out."""
    start, end = workflow_job_span(ci, UNIT_JOB)
    job = ci[start:end]
    lines = [line for line in job.splitlines(keepends=True) if needle in line]
    if len(lines) != 1:
        raise AssertionError(f"expected one line with {needle!r} in {UNIT_JOB}, found {len(lines)}")
    return ci[:start] + job.replace(lines[0], "# " + lines[0]) + ci[end:]


def without_yaml_comments(ci: str) -> str:
    """`ci` with `#` comments removed, and the spaces they leave at a line's end too."""
    return re.sub(r"[ \t]+$", "", shards._without_comments(ci, shards._YAML_COMMENT), flags=re.M)


def live_section(ci: str) -> str:
    """The e2e_acp_live job's text, with `#` comments removed, up to its first `zig build`."""
    live = workflow_job(without_yaml_comments(ci), LIVE_JOB)
    return live[: live.index("zig build")]


def shard_build(step: str) -> re.Match[str] | None:
    """The shard build line in `step`, from `zig build "$step"` to the line's
    end, or None when `step` has none."""
    return re.search(r"(?<![A-Za-z0-9_])" + re.escape(SHARD_BUILD) + r"[^\n]*", step)


def passes_shard_filters(build: re.Match[str] | None) -> bool:
    """Whether the shard build line `build` passes the shard's filters. Without
    them every shard runs every test."""
    return build is not None and SHARD_FILTERS in build.group(0).split()


def unit_test_step(ci: str) -> str:
    """The unit test job's text from its Test step to the job's end, with `#`
    comments removed; empty when the job has no Test step."""
    job = workflow_job(without_yaml_comments(ci), UNIT_JOB)
    start = step_start(job, UNIT_TEST_STEP)
    return job[start:] if start != -1 else ""


def write_and_build_offsets(ci: str) -> tuple[int, int]:
    """The offsets of the imports write and the shard build in the unit test
    job's Test step, with `#` comments removed; -1 for one that is missing."""
    test_step = unit_test_step(ci)
    build = shard_build(test_step)
    return test_step.find(IMPORTS_WRITE), (build.start() if build else -1)


def shard_run_problems(ci: str, listed: str) -> list[str]:
    """What the CI workflow `ci` lacks to run every unit shard and the check,
    with `#` comments removed, when it runs the test modules in the list
    `listed`. An empty list means it has all of them."""
    found = []
    if not runs_module(ci, listed, "scripts.tests.test_unit_test_shards"):
        found.append("does not run scripts.tests.test_unit_test_shards")
    test_step = unit_test_step(ci)
    if not test_step:
        found.append(f"the {UNIT_JOB} job has no Test step")
    elif not passes_shard_filters(shard_build(test_step)):
        found.append(f"does not pass {SHARD_FILTERS} to the shard build")
    ci = without_yaml_comments(ci)
    if SHARD_CHECK not in ci:
        found.append(f"does not run {SHARD_CHECK!r}")
    match = re.search(r"UNIT_SHARD_COUNT: (\d+)", ci)
    count = int(match.group(1)) if match else None
    if count is None:
        found.append("does not set UNIT_SHARD_COUNT")
    elif count < 1:
        # The plan deals fx's own tests into at least one shard; with none, a
        # matrix of only the other builds would match and run none of them.
        found.append(f"UNIT_SHARD_COUNT is {count}, not at least 1")
    else:
        unit_body = workflow_job(ci, UNIT_JOB)
        indexes = re.findall(r"^          - (?:shard: (\d+)|\{shard: (\d+),)", unit_body, re.MULTILINE)
        found_indexes = [a or b for a, b in indexes]
        if found_indexes != [str(i) for i in range(count)]:
            found.append(f"runs shards {found_indexes}, not every one of {count}")
    return found


MACOS_YML = REPO_ROOT / ".github" / "workflows" / "pr.yml"
MACOS_UNIT_JOB = "macos-unit"
MACOS_UNIT_BUILD_JOB = "macos-unit-build"
MACOS_BUILD_FILTERS = 'python3 -m scripts.ci_unit_bundle build-filters --shard "$UNIT_SHARD" --count "$UNIT_SHARD_COUNT"'
MACOS_RUN_CMD = "python3 -m scripts.ci_unit_bundle run-sharded"
MACOS_SIGNING = "python3 -m unittest scripts.tests.test_macos_signing scripts.tests.test_signed_macos"
MACOS_BUILD_STEP = "      - name: Cross-compile macOS arm64 unit test shard\n"
MACOS_RUN_STEP = "      - name: Run unit tests\n"
MACOS_SIGNING_STEP = "      - name: Test signing and release routing\n"
MACOS_SIGNING_GATE = "        if: matrix.shard == 0\n"


def macos_unit_shards(workflow: str) -> list[tuple[int, str]]:
    """Each (index, label) of the macOS unit job's matrix, in order."""
    job = workflow_job(without_yaml_comments(workflow), MACOS_UNIT_JOB)
    return [(int(index), label) for index, label in re.findall(r'(?m)^          - shard: (\d+)\n            label: "([^"]*)"$', job)]


def macos_unit_build_shards(workflow: str) -> list[tuple[int, str]]:
    """Each (index, label) of the Linux cross-compile macOS unit build matrix, in order."""
    job = workflow_job(without_yaml_comments(workflow), MACOS_UNIT_BUILD_JOB)
    return [(int(index), label) for index, label in re.findall(r'(?m)^          - \{shard: (\d+), label: "([^"]*)"\}$', job)]


def macos_unit_problems(workflow: str) -> list[str]:
    """What the macOS cross-compile + runner unit jobs lack, with `#` comments
    removed. An empty list means they satisfy every invariant."""
    clean = without_yaml_comments(workflow)
    job = workflow_job(clean, MACOS_UNIT_JOB)
    build_job = workflow_job(clean, MACOS_UNIT_BUILD_JOB)
    found = []
    entries = macos_unit_shards(workflow)
    count = len(entries)
    if count < 2 or entries != [(i, f"{i + 1}/{count}") for i in range(count)]:
        found.append(f"the unit matrix is {entries}, not shards 0 to n-1 labeled 1/n to n/n")
    build_entries = macos_unit_build_shards(workflow)
    build_count = len(build_entries)
    if build_count < 2 or build_entries != [(i, f"{i + 1}/{build_count}") for i in range(build_count)]:
        found.append(f"the build matrix is {build_entries}, not shards 0 to n-1 labeled 1/n to n/n")
    if "      UNIT_SHARD: ${{ matrix.shard }}\n" not in job:
        found.append("does not take UNIT_SHARD from the matrix")
    if "      UNIT_SHARD_COUNT: ${{ strategy.job-total }}\n" not in job:
        found.append("does not take UNIT_SHARD_COUNT from the matrix's size")
    if MACOS_BUILD_FILTERS not in build_job:
        found.append(f"does not run {MACOS_BUILD_FILTERS!r}")
    bstart = step_start(build_job, MACOS_BUILD_STEP)
    brun = build_job[bstart:] if bstart != -1 else ""
    write = brun.find(IMPORTS_WRITE)
    bundle_pos = brun.find("zig build install-test-bundle ")
    fx_pos = brun.find("zig build install-test-bundle-fx ")
    if write == -1 or bundle_pos == -1 or fx_pos == -1 or write > bundle_pos or write > fx_pos:
        found.append("does not write the imports file before the shard build")
    if f" {SHARD_FILTERS}" not in brun or "-Dportable-test-paths=true" not in brun:
        found.append(f"does not pass {SHARD_FILTERS} and -Dportable-test-paths=true to the shard build")
    if 'if [ "$UNIT_SHARD" = 0 ]; then' not in brun:
        found.append("does not build `install-test-bundle` on shard 0")
    rstart = step_start(job, MACOS_RUN_STEP)
    rrun = job[rstart:] if rstart != -1 else ""
    if MACOS_RUN_CMD not in rrun or f"--build-count {build_count}" not in rrun or "--timeout 600" not in rrun:
        found.append("does not run the sharded bundle runner with matching build-count and timeout")
    signing = job.count(MACOS_SIGNING)
    signing_step = step_or_empty(job, MACOS_SIGNING_STEP)
    if signing != 1 or not signing_step.startswith(MACOS_SIGNING_GATE + "        run: "):
        found.append("does not run the signing tests once, on shard 0")
    return found


TSAN_JOB = "tsan"
TSAN_RUN_STEP = "      - name: Run the unit tests\n"
TSAN_SUMMARY_STEP = "      - name: Summarize races\n"
# The ThreadSanitizer shards take their filters from the same command as macOS's.
TSAN_FILTERS = 'python3 -m scripts.unit_test_shards filters "$UNIT_SHARD" "$UNIT_SHARD_COUNT"'
TSAN_OTHER_ENTRY = ("other", "other builds")


def tsan_shard_count(workflow: str) -> int | None:
    """The UNIT_SHARD_COUNT that the ThreadSanitizer job's `env` sets,
    with `#` comments removed, or None when it sets none."""
    job = workflow_job(without_yaml_comments(workflow), TSAN_JOB)
    count = re.search(r"(?m)^      UNIT_SHARD_COUNT: (\d+)$", job)
    return int(count.group(1)) if count else None


def tsan_matrix(workflow: str) -> list[tuple[str, str]]:
    """Each (shard, label) of the ThreadSanitizer job's matrix, in order."""
    job = workflow_job(without_yaml_comments(workflow), TSAN_JOB)
    flow = re.findall(r'(?m)^          - \{shard: (\S+), label: "([^"]*)"\}$', job)
    if flow:
        return flow
    return re.findall(r'(?m)^          - (?:shard|id): (\S+)\n            label: "([^"]*)"$', job)


def tsan_unit_problems(workflow: str) -> list[str]:
    """What the ThreadSanitizer workflow lacks to run every unit test once: fx's
    own in UNIT_SHARD_COUNT shards by the plan the CI unit shards follow, and
    the other builds in a job of their own, with `#` comments removed. An empty
    list means it has all of them."""
    job = workflow_job(without_yaml_comments(workflow), TSAN_JOB)
    found = []
    count = tsan_shard_count(workflow)
    entries = tsan_matrix(workflow)
    if count is None:
        found.append("does not set UNIT_SHARD_COUNT in the workflow's env")
    elif count < 1:
        # The plan deals fx's own tests into at least one shard; with none, a
        # matrix of only the other builds would match and run none of them.
        found.append(f"UNIT_SHARD_COUNT is {count}, not at least 1")
    elif entries != [(str(i), f"{i + 1}/{count}") for i in range(count)] + [TSAN_OTHER_ENTRY]:
        found.append(f"the matrix is {entries}, not shards 0 to {count - 1} labeled 1/{count} to {count}/{count}, then other")
    if "      UNIT_SHARD: ${{ matrix.shard }}\n" not in job:
        found.append("does not take UNIT_SHARD from the matrix")
    run = step_or_empty(job, TSAN_RUN_STEP)
    branch = shards._OTHER_BRANCH.search(run)
    if branch is None or not any(step == "test-other" for step, _ in shards.unit_test_commands(branch.group("body"))):
        found.append("does not run `zig build test-other` in the other builds' branch")
    if TSAN_FILTERS not in run:
        found.append(f"does not run {TSAN_FILTERS!r}")
    # `test-fx` runs only fx's own tests, which the shards split; `test` would
    # run the other builds again in every shard.
    if not shards._has_snippet(run, 'step="test-fx"'):
        found.append('does not build step="test-fx" in the shards')
    build = shard_build(run)
    write = run.find(IMPORTS_WRITE)
    if write == -1 or build is None or write > build.start():
        found.append("does not write the imports file before the shard build")
    if not passes_shard_filters(build):
        found.append(f"does not pass {SHARD_FILTERS} to the shard build")
    return found


def tsan_summary_script(workflow: str) -> str:
    """The script of the ThreadSanitizer job's Summarize races step, with the
    matrix label that GitHub fills in set to 1/4."""
    step = workflow_step(workflow_job(workflow, TSAN_JOB), TSAN_SUMMARY_STEP)
    script = run_script(step, "        ").replace("${{ matrix.label }}", "1/4")
    if "${{" in script:
        raise AssertionError("the Summarize races step uses an expression the test does not fill in")
    return script


class UnitTestShardTests(unittest.TestCase):
    def test_the_real_tree_puts_every_test_file_in_one_shard(self) -> None:
        files = shards.test_files()
        self.assertGreater(len(files), 100)
        for count in (2, 3, 4):
            with self.subTest(count=count):
                self.assertEqual([], shards.problems(files, count))

    def test_the_real_shards_are_balanced(self) -> None:
        files = shards.test_files()
        run_seconds = shards.read_weights()
        sizes: dict[str, int] = {}
        for namespace, count in files.items():
            group = shards.group_of(namespace)
            sizes[group] = sizes.get(group, 0) + count
        cost = lambda shard: sum(sizes[g] * shards.COMPILE_SECONDS_PER_TEST + run_seconds.get(g, 0.0) for g in shard)
        plan = shards.plan(files, 3, run_seconds)
        totals = [cost(shard) for shard in plan]
        # The slowest group alone can outweigh a third of the run time, so a
        # shard costs at most that group or an even share, and a little more.
        even = sum(totals) / 3
        largest = max(cost([g]) for g in sizes)
        self.assertLess(max(totals), max(largest, even) * 1.15, totals)

    def test_a_slow_group_takes_a_shard_of_its_own_and_the_rest_share_by_count(self) -> None:
        files = {f"core/x/g{i}/file": 100 for i in range(6)}
        by_count = shards.plan(files, 3)
        self.assertEqual([2, 2, 2], [len(shard) for shard in by_count])
        weighted = shards.plan(files, 3, {"core/x/g0": 1000.0})
        self.assertIn(["core/x/g0"], weighted)
        self.assertEqual([1, 2, 3], sorted(len(shard) for shard in weighted))
        # A listed group the tree does not have weighs nothing.
        self.assertEqual(by_count, shards.plan(files, 3, {"core/gone": 1000.0}))

    def test_the_weights_name_only_groups_the_tree_has_and_positive_times(self) -> None:
        files = {"core/x/g0/file": 3, "ui/view": 2}
        self.assertEqual([], shards.weights_problems(files, {"core/x/g0": 12.5, "ui/view": 5.0}))
        found = shards.weights_problems(files, {"core/x/gone": 7.0, "ui/view": 0.0})
        self.assertEqual(2, len(found), found)
        self.assertIn("lists core/x/gone, which no unit test file is in", found[0])
        self.assertIn("gives ui/view 0.0 seconds, not a positive number", found[1])
        self.assertEqual([], shards.weights_problems(shards.test_files(), shards.read_weights()))

    def test_a_weights_file_must_map_groups_to_seconds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "unit_test_weights.json"
            for text in ('{"run_seconds": {"ui/view": "5"}}', '{"run_seconds": [1]}', '{"ui/view": 5}', '{"run_seconds": {"ui/view": true}}'):
                with self.subTest(text=text):
                    path.write_text(text, encoding="utf-8")
                    with self.assertRaisesRegex(ValueError, "must hold run_seconds"):
                        shards.read_weights(path)
            path.write_text('{"run_seconds": {"ui/view": 5}}', encoding="utf-8")
            self.assertEqual({"ui/view": 5.0}, shards.read_weights(path))

    def test_each_test_runs_from_its_line_until_the_next_one(self) -> None:
        chunks = [
            (0.0, b"1/3 core.a.test.first..."),
            (1.0, b"OK\n2/3 core.a"),
            (1.5, b".test.second...a line the test printed\n"),
            (3.5, b"OK\n3/3 ui.view.test.third..."),
            (3.75, b"OK\n"),
        ]
        self.assertEqual({"core.a.test.first": 1.0, "core.a.test.second": 2.5, "ui.view.test.third": 0.5}, shards.test_seconds(chunks, 4.0))
        # A test number split between two chunks counts from the chunk that ends it.
        split = [(0.0, b"1/2 a.test.x...OK\n"), (2.0, b"2"), (3.0, b"/2 a.test.y...OK\n")]
        self.assertEqual({"a.test.x": 3.0, "a.test.y": 1.0}, shards.test_seconds(split, 4.0))

    def test_test_times_add_up_by_group_and_only_slow_groups_are_listed(self) -> None:
        files = ["core/x/g0/file", "core/x/g0/other", "ui/view"]
        seconds = {"core.x.g0.file.test.a": 3.0, "core.x.g0.other.test.b": 2.25, "ui.view.test.c": 4.9, "gone.test.d": 9.0}
        totals = shards.group_seconds(seconds, files)
        self.assertEqual({"core/x/g0": 5.25, "ui/view": 4.9}, totals)
        self.assertEqual({"run_seconds": {"core/x/g0": 5.2}}, json.loads(shards.weights_text(totals)))

    def test_the_filters_command_uses_the_weights_file(self) -> None:
        files = shards.test_files()
        for index in range(3):
            printed = subprocess.run(
                [sys.executable, "-m", "scripts.unit_test_shards", "filters", str(index), "3"], cwd=REPO_ROOT, capture_output=True, text=True, check=True
            ).stdout.split()
            self.assertEqual([f"-Dtest-filter={value}" for value in shards.filters(files, index, 3, shards.read_weights())], printed)

    def test_named_tests_are_counted_and_unnamed_ones_are_not(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            src.mkdir()
            (src / "a.zig").write_text('test {}\ntest "x" {}\n    test "y" {}\ntest decl_name {}\n', encoding="utf-8")
            (src / "b.zig").write_text("test {}\nconst t = \"test\";\n", encoding="utf-8")
            self.assertEqual({"a": 3}, shards.test_files(src))

    def test_only_the_white_space_zig_reads_separates_test_from_its_name(self) -> None:
        # Python's \s also takes a form feed, a vertical tab, and a no-break
        # space, which Zig rejects (scripts/zig_imports.py WHITESPACE).
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "a.zig"
            path.write_text('test\x0c"ff" {}\ntest\x0b"vt" {}\ntest\u00a0"nbsp" {}\ntest\t"tab" {}\ntest\r\n"crlf" {}\n', encoding="utf-8")
            self.assertEqual(["tab", "crlf"], shards._named_tests(path))

    def test_an_unclosed_test_name_ends_at_its_line(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "a.zig"
            path.write_text('test "abc\nconst x = 1;\ntest "real" {}\ntest "a\\\ntest "b" {}\n', encoding="utf-8")
            self.assertEqual(["real", "b"], shards._named_tests(path))

    def test_a_named_test_counts_only_at_a_line_start(self) -> None:
        # The reader jumps from line feed to line feed, so the first line,
        # a test right after another on the next line, and a name on the line
        # after `test` each need their own case.
        cases = {
            'test "a" {}\n': ["a"],
            '  test b {}\n\ttest "c" {}\n': ["b", "c"],
            'test "a"\ntest "b"\n': ["a", "b"],
            'test\n"c" {}\n': ["c"],
            'test\ntest "y"': ["test"],
            '// test "no"\nx; test "no" {}\nattest "no"\ntesting "no"\ntest {}\n': [],
            "": [],
        }
        for text, names in cases.items():
            with self.subTest(text=text):
                self.assertEqual(names, shards._named_tests_in(text))

    def test_an_empty_name_on_the_first_line_is_a_name_as_on_any_line(self) -> None:
        # The first line uses the same pattern as any line, so `test "" {}`
        # there reads as an empty name, not None, and problems() does not
        # raise TypeError.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "a.zig").write_text('test "" {}\n', encoding="utf-8")
            names = shards.test_names(src)
            self.assertEqual({"a": [""]}, names)
            self.assertEqual([], shards.problems({"a": 1}, 1, names))
        self.assertEqual(["", "", "x"], shards._named_tests_in('test "" {}\ntest "" {}\ntest x {}\n'))

    def test_a_description_is_checked_as_zig_names_it_with_its_escapes_decoded(self) -> None:
        # Kept as written, with `\x2e` for each dot, a description would hide
        # a test that another folder's filter also selects, so it would
        # compile and run in two shards.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "core" / "one").mkdir(parents=True)
            (src / "core" / "two").mkdir()
            (src / "core" / "one" / "a.zig").write_text('test "x core\\x2etwo\\x2e y" {}\n', encoding="utf-8")
            (src / "core" / "two" / "b.zig").write_text('test "b" {}\n', encoding="utf-8")
            names = shards.test_names(src)
        self.assertEqual(["x core.two. y"], names["core/one/a"])
        found = shards.problems({namespace: len(tests) for namespace, tests in names.items()}, 2, names)
        self.assertEqual(1, len(found), found)
        self.assertIn("test 'core.one.a.test.x core.two. y' is selected by shards [0, 1]", found[0])
        self.assertEqual(['a"b', "c\\", "\u00e9\t"], shards._named_tests_in('test "a\\"b" {}\ntest "c\\\\" {}\ntest "\\u{e9}\\t" {}\n'))

    def test_the_planner_names_the_tests_zig_parses(self) -> None:
        # Zig's own parser (scripts/zig_facts.py) reads each file, and the
        # planner must name the same top-level tests in the same order, as
        # Zig names them: a description with its escapes decoded, or an
        # identifier. Zig runs only in this test; the planner reads with its
        # one pattern.
        corpus = {
            "empty_first.zig": 'test "" {}\n',
            "empty_later.zig": 'const a = 1;\ntest "" {}\ntest "" {}\n',
            "identifier.zig": 'fn f() void {}\ntest f {}\ntest "x" {}\n',
            "decl.zig": "const Foo = struct {};\ntest Foo {}\n",
            "escapes.zig": 'test "a\\"b" {}\ntest "c\\\\" {}\ntest "core\\x2eone\\x2e\\u{e9}\\t\\n" {}\n',
            "crlf.zig": 'test "a" {}\r\ntest "b" {}\r\n',
            "crlf_before_name.zig": 'test\r\n"a" {}\n',
            "cr_before_name.zig": 'test\r"a" {}\n',
            "name_on_next_line.zig": 'test\n"a" {}\n',
            "unnamed.zig": 'test {}\ntest "a" {}\n',
            "indented.zig": '  test "a" {}\n\ttest b {}\n',
            "tab_first.zig": '\ttest "a" {}\n',
            "comment_first.zig": '//! a file\ntest "a" {}\n',
            "in_comment_and_string.zig": '// test "no" {}\nconst s =\n    \\\\test "no" {}\n;\ntest "yes" {}\n',
            "no_last_line_feed.zig": 'test "end" {}',
            "not_ascii.zig": 'test "caf\u00e9 \u2192" {}\n',
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for name, source in corpus.items():
                (root / name).write_bytes(source.encode())
            facts = zig_facts.read(root, list(corpus))
        for name, source in corpus.items():
            with self.subTest(file=name):
                self.assertIsNone(facts[name].error)
                parsed = [token for _, _, token in facts[name].tests if token is not None]
                # Each file holds a named test, so the case compares names.
                self.assertTrue(parsed, f"Zig found no named test in {name}")
                self.assertEqual(parsed, shards._named_tests_in(source))

    def test_finding_named_tests_is_linear_on_blank_lines(self) -> None:
        # An indent pattern that may cross lines scans every blank line after
        # each line start, which is quadratic: seconds at this size.
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "a.zig"
            path.write_text(" \n" * 40_000 + "const x = 1;\n", encoding="utf-8")
            start = time.perf_counter()
            self.assertEqual([], shards._named_tests(path))
            elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 1.0, f"took {elapsed:.2f} s")

    def test_overlapping_filters_share_a_shard(self) -> None:
        # "core.runner." is a substring of "core.runner.vercel.stream.test.",
        # and "main." of "core.runner.runner_main.test.", so they must share
        # a shard.
        files = {
            "core/runner/journal": 50,
            "core/runner/vercel/stream": 50,
            "main": 40,
            "core/runner/runner_main": 40,
            "ui/footer/composer": 45,
            "core/app/app": 45,
        }
        with tempfile.TemporaryDirectory() as tmp:
            found = shards.test_files(fake_src(pathlib.Path(tmp), files))
        plan = shards.plan(found, 3)
        shard_of = {group: i for i, shard in enumerate(plan) for group in shard}

        def shard(namespace: str) -> int:
            return shard_of[shards.group_of(namespace)]

        self.assertEqual(shard("core/runner/journal"), shard("core/runner/vercel/stream"))
        self.assertEqual(shard("main"), shard("core/runner/runner_main"))
        filters_by_shard = [[shards.filter_of(g) for g in shard] for shard in plan]
        for namespace in files:
            with self.subTest(namespace):
                self.assertEqual(1, len(selecting_shards(filters_by_shard, namespace)))

    def test_a_new_folder_lands_in_one_shard_without_a_list_entry(self) -> None:
        files = {f"core/area{i}/file": 10 + i for i in range(9)} | {"tools/new_tool/run": 7}
        with tempfile.TemporaryDirectory() as tmp:
            found = shards.test_files(fake_src(pathlib.Path(tmp), files))
        self.assertEqual([], shards.problems(found, 3))
        filters_by_shard = [shards.filters(found, i, 3) for i in range(3)]
        self.assertEqual(1, len(selecting_shards(filters_by_shard, "tools/new_tool/run")))

    def test_the_plan_is_the_same_every_time(self) -> None:
        files = shards.test_files()
        self.assertEqual(shards.plan(files, 3), shards.plan(dict(reversed(list(files.items()))), 3))

    def test_a_shard_with_no_tests_is_a_problem(self) -> None:
        self.assertIn("shard 1 has no tests", shards.problems({"core/one/file": 5}, 2))

    def test_bad_counts_and_indexes_are_refused(self) -> None:
        files = {"core/one/file": 5, "core/two/file": 5}
        with self.assertRaises(ValueError):
            shards.plan(files, 0)
        with self.assertRaises(ValueError):
            shards.filters(files, 2, 2)
        with self.assertRaises(ValueError):
            shards.filters(files, -1, 2)

    def test_a_zero_shard_count_is_refused_with_a_clear_message(self) -> None:
        with self.assertRaisesRegex(ValueError, "at least 1"):
            shards.filters({"core/one/file": 5}, 0, 0)

    def test_a_description_that_another_shard_selects_is_a_problem(self) -> None:
        files = {"core/one/file": 5, "core/two/file": 5}
        plan = shards.plan(files, 2)
        own = 0 if shards.group_of("core/one/file") in plan[0] else 1
        other_filter = shards.filter_of(plan[1 - own][0])
        names = {"core/one/file": [f"calls {other_filter}run"], "core/two/file": ["plain"]}
        found = shards.problems(files, 2, names)
        self.assertEqual(1, len(found), found)
        self.assertIn("core/one/file.zig", found[0])
        self.assertEqual([], shards.problems(files, 2, {"core/one/file": ["plain"], "core/two/file": ["plain"]}))

    def test_the_imports_file_lists_every_test_file_and_no_gone_one(self) -> None:
        files = {"core/one/file": 5, "tools/two/run": 3}
        with tempfile.TemporaryDirectory() as tmp:
            src = fake_src(pathlib.Path(tmp), files)
            found = shards.test_files(src)
            self.assertIn("is missing", shards.imports_problems(src)[0])
            (src / shards.IMPORTS_FILE).write_text(shards.imports_text(found), encoding="utf-8")
            self.assertEqual([], shards.imports_problems(src))
            # A filtered local test build compiles only the files the list
            # reaches, so a new test file must join it.
            (src / "core/three").mkdir()
            (src / "core/three/new.zig").write_text('test "new" {}\n', encoding="utf-8")
            found = shards.imports_problems(src)
            self.assertEqual(1, len(found), found)
            self.assertIn("leaves out 1 file(s) with named tests, such as src/core/three/new.zig", found[0])
            (src / shards.IMPORTS_FILE).write_text(shards.imports_text(shards.test_files(src)), encoding="utf-8")
            self.assertEqual([], shards.imports_problems(src))
            # A listed file that is gone breaks every test build.
            (src / "tools/two/run.zig").unlink()
            found = shards.imports_problems(src)
            self.assertEqual(1, len(found), found)
            self.assertIn("tools/two/run.zig", found[0])
        self.assertIn('    _ = @import("core/one/file.zig");\n', shards.imports_text({"core/one/file": 1}))

    def test_a_complete_imports_file_in_another_order_is_accepted(self) -> None:
        # Zig reads the imports in any order, so a complete list is right in
        # any order; an order rule would only let two green pull requests
        # that each add a line break main.
        with tempfile.TemporaryDirectory() as tmp:
            src = fake_src(pathlib.Path(tmp), {"core/one/file": 5, "tools/two/run": 3})
            written = shards.imports_text(shards.test_files(src))
            first, second = '    _ = @import("core/one/file.zig");\n', '    _ = @import("tools/two/run.zig");\n'
            (src / shards.IMPORTS_FILE).write_text(written.replace(first + second, second + first), encoding="utf-8")
            self.assertEqual([], shards.imports_problems(src))

    def test_a_list_that_leaves_out_several_files_counts_them_and_names_the_first(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = fake_src(pathlib.Path(tmp), {"core/one/file": 1, "zeta/last": 1, "beta/middle": 1})
            (src / shards.IMPORTS_FILE).write_text(shards.imports_text({"core/one/file": 1}), encoding="utf-8")
            found = shards.imports_problems(src)
            self.assertEqual(1, len(found), found)
            self.assertIn("leaves out 2 file(s) with named tests, such as src/beta/middle.zig", found[0])

    def test_the_imports_file_may_only_import_test_files(self) -> None:
        # The module boundary checks skip this file, so it must not import a
        # module's inner file unless that file has tests of its own.
        files = {"core/one/file": 5, "core/two/inner": 0}
        with tempfile.TemporaryDirectory() as tmp:
            src = fake_src(pathlib.Path(tmp), files)
            path = src / shards.IMPORTS_FILE
            listed = shards.imports_text(shards.test_files(src))
            path.write_text(listed, encoding="utf-8")
            self.assertEqual([], shards.imports_problems(src))
            path.write_text(listed.replace("}\n", '    _ = @import("core/two/inner.zig");\n}\n'), encoding="utf-8")
            found = shards.imports_problems(src)
            self.assertEqual(1, len(found), found)
            self.assertIn("core/two/inner.zig, which has no named tests", found[0])
            # The list ends on line 7, so an extra line at the end is line 8.
            helper_first = listed.replace("test {\n", "pub fn helper() void {}\ntest {\n")
            for text, where in (
                (listed + 'const inner = @import("core/two/inner.zig");\n', " (line 8)"),
                (listed + 'const inner = @import ("core/two/inner.zig");\n', " (line 8)"),
                (listed + 'const inner = @import\n    ("core/two/inner.zig");\n', " (line 8)"),
                # zig fmt keeps a line comment between @import and its bracket.
                (listed + 'pub const inner = @import // comment\n    ("core/two/inner.zig");\n', " (line 8)"),
                (listed + "pub fn helper() void {}\n", " (line 8)"),
                # Of several bad lines, the first one is named.
                (helper_first + 'const inner = @import("core/two/inner.zig");\n', " (line 5)"),
                # A header line may hold any text, so only the count of
                # @import tokens catches this one, and no line is named.
                (listed + '//! @import("core/two/inner.zig")\n', ""),
            ):
                with self.subTest(text):
                    path.write_text(text, encoding="utf-8")
                    found = shards.imports_problems(src)
                    self.assertEqual(1, len(found), found)
                    self.assertIn(f"outside its list{where}: ", found[0])

    def test_a_line_outside_the_imports_list_is_named_by_its_line_as_zig_counts_lines(self) -> None:
        # str.splitlines() breaks the header line at U+2028, but the bad line
        # after it is line 3, as Zig counts, not line 2.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / shards.IMPORTS_FILE).write_text("//! a\u2028b\ntest {\nconst x = 1;\n}\n", encoding="utf-8")
            found = shards.imports_problems(src, {})
        self.assertEqual(1, len(found), found)
        self.assertIn("outside its list (line 3): ", found[0])

    def test_each_unit_shard_writes_the_imports_file_before_it_builds(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        write, build = write_and_build_offsets(ci)
        self.assertNotEqual(-1, write)
        self.assertNotEqual(-1, build)
        self.assertLess(write, build)

    def test_a_commented_out_write_or_build_line_does_not_count(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        for line in (IMPORTS_WRITE, SHARD_BUILD):
            with self.subTest(line=line):
                write, build = write_and_build_offsets(with_unit_job_line_commented(ci, line))
                self.assertEqual(-1, write if line == IMPORTS_WRITE else build)

    def test_another_job_that_writes_the_imports_file_does_not_count(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        self.assertGreater(ci.count(IMPORTS_WRITE), 1)
        write, _ = write_and_build_offsets(with_unit_job_line_commented(ci, IMPORTS_WRITE))
        self.assertEqual(-1, write)
        later = f"jobs:\n  {UNIT_JOB}:\n{UNIT_TEST_STEP}        run: {SHARD_BUILD}\n  other:\n        run: {IMPORTS_WRITE}\n"
        self.assertEqual(-1, write_and_build_offsets(later)[0])

    def test_a_longer_name_before_the_shard_build_does_not_count(self) -> None:
        ci = f"jobs:\n  {UNIT_JOB}:\n{UNIT_TEST_STEP}        run: {IMPORTS_WRITE}\n        run: my{SHARD_BUILD}\n"
        write, build = write_and_build_offsets(ci)
        self.assertNotEqual(-1, write)
        self.assertEqual(-1, build)

    def test_a_trailing_comment_after_a_test_step_anchor_still_counts(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        for anchor in (f"  {UNIT_JOB}:\n", UNIT_TEST_STEP):
            with self.subTest(anchor=anchor):
                write, build = write_and_build_offsets(ci.replace(anchor, anchor[:-1] + "  # note\n", 1))
                self.assertNotEqual(-1, write)
                self.assertLess(write, build)

    def test_the_real_imports_file_names_no_gone_file_and_skips_other_builds(self) -> None:
        self.assertEqual([], shards.imports_problems())
        text = zig_text.read(REPO_ROOT / "src" / shards.IMPORTS_FILE)
        for namespace in shards.OUTSIDE_FX_TESTS:
            with self.subTest(namespace):
                # A stale entry would hide a file's tests from every shard.
                path = REPO_ROOT / "src" / f"{namespace}.zig"
                self.assertTrue(path.is_file())
                self.assertTrue(shards._named_tests(path))
                self.assertNotIn(f'@import("{namespace}.zig")', text)
        main = zig_text.read(REPO_ROOT / "src" / "main.zig")
        self.assertRegex(main, r'(?m)^test \{\n(?:    .*\n)*?    _ = @import\("unit_test_files\.zig"\);')

    def test_the_command_prints_build_options_and_checks_the_tree(self) -> None:
        printed = subprocess.run(
            [sys.executable, "-m", "scripts.unit_test_shards", "filters", "0", "3"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.splitlines()
        self.assertTrue(printed)
        for line in printed:
            self.assertRegex(line, r"^-Dtest-filter=[A-Za-z0-9_.]+\.$")
        check = subprocess.run(
            [sys.executable, "-m", "scripts.unit_test_shards", "check", "3"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(0, check.returncode, check.stderr)

    def test_every_unit_cache_key_names_a_shard_main_saves(self) -> None:
        saved = {
            "pr-unit-ReleaseSafe-0",
            "pr-unit-ReleaseSafe-other",
            "pr-unit-linux-arm64-ReleaseSafe-0",
            "pr-unit-linux-arm64-ReleaseSafe-other",
            "ci-unit-ReleaseSafe-0",
        }
        self.assertEqual([], unsaved_unit_cache_keys(REPO_ROOT / ".github" / "workflows", saved))
        # Numeric shards 0..7 share the -0 cache and only shard 0 (plus shard
        # other where present) saves it, so 8 shards never race or duplicate.
        ci = without_yaml_comments(shards.PR_YML.read_text(encoding="utf-8"))
        for job_name, expected_key, expected_if in (
            ("unit", "pr-unit-ReleaseSafe-${{ matrix.shard == 'other' && 'other' || '0' }}", "matrix.shard == 0 || matrix.shard == 'other'"),
            ("linux-arm64-unit", "pr-unit-linux-arm64-ReleaseSafe-${{ matrix.shard == 'other' && 'other' || '0' }}", "matrix.shard == 0 || matrix.shard == 'other'"),
            ("macos-unit-build", "pr-macos-unit-build-ReleaseSafe-0", "matrix.shard == 0"),
        ):
            with self.subTest(job=job_name):
                job = workflow_job(ci, job_name)
                self.assertIn(f"cache-key: {expected_key}\n", job)
                self.assertIn(f"if: {expected_if}\n        uses: ./.github/actions/save-zig-cache\n", job)
        # Quotes or a trailing comment must not hide a key.
        for written in ('"ci-unit-ReleaseSafe"', "'ci-unit-ReleaseSafe'", "ci-unit-ReleaseSafe  # old"):
            with self.subTest(written=written):
                self.assertEqual(["ci-unit-ReleaseSafe"], unit_cache_keys(f"        with:\n          cache-key: {written}\n"))
        self.assertEqual(["pr-unit-ReleaseSafe-1"], unit_cache_keys("        with:\n          cache-key: pr-unit-ReleaseSafe-1\n"))
        self.assertEqual([], unit_cache_keys("          cache-key: ci-unit-ReleaseSafe-${{ matrix.shard }}\n"))

    def test_reading_unit_cache_keys_is_linear_on_blank_lines(self) -> None:
        # An indent that may cross lines retries every later blank line from
        # each line start, which is quadratic: seconds at this size.
        workflow = " \n" * 40_000 + "        with:\n          cache-key: ci-unit-ReleaseSafe\n"
        start = time.perf_counter()
        self.assertEqual(["ci-unit-ReleaseSafe"], unit_cache_keys(workflow))
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")

    def test_a_yaml_workflow_is_checked_for_unit_cache_keys_too(self) -> None:
        # GitHub runs .yaml workflows as well, so the key check reads them.
        with tempfile.TemporaryDirectory() as folder:
            root = pathlib.Path(folder)
            (root / "old.yaml").write_text("        with:\n          cache-key: ci-unit-ReleaseSafe\n", encoding="utf-8")
            (root / "good.yml").write_text("        with:\n          cache-key: ci-unit-ReleaseSafe-0\n", encoding="utf-8")
            self.assertEqual(
                [("old.yaml", "ci-unit-ReleaseSafe")],
                unsaved_unit_cache_keys(root, {"ci-unit-ReleaseSafe-0"}),
            )

    def test_bad_arguments_are_a_usage_error(self) -> None:
        for args in (["filters", "0", "0"], ["filters", "abc", "3"], ["filters", "3", "3"], ["filters", "-1", "3"], ["check", "0"], ["check", "x"]):
            with self.subTest(args):
                result = subprocess.run(
                    [sys.executable, "-m", "scripts.unit_test_shards", *args],
                    cwd=REPO_ROOT,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(2, result.returncode, result.stderr)
                self.assertNotIn("Traceback", result.stderr)
                self.assertIn("error:", result.stderr)
                self.assertEqual("", result.stdout)

    def test_the_imports_file_may_not_import_a_file_built_elsewhere(self) -> None:
        namespace = "core/session_manager/api"
        self.assertIn(namespace, shards.OUTSIDE_FX_TESTS)
        with tempfile.TemporaryDirectory() as tmp:
            src = fake_src(pathlib.Path(tmp), {"core/one/file": 5, namespace: 3})
            listed = shards.imports_text(shards.test_files(src))
            self.assertNotIn(namespace, listed)
            path = src / shards.IMPORTS_FILE
            path.write_text(listed.replace("}\n", f'    _ = @import("{namespace}.zig");\n}}\n'), encoding="utf-8")
            found = shards.imports_problems(src)
            self.assertEqual(1, len(found), found)
            self.assertIn(f"{namespace}.zig, which has no named tests", found[0])

    def test_ci_runs_each_shard_and_the_check(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        self.assertEqual([], shard_run_problems(ci, LIST.read_text(encoding="utf-8")))

    def test_a_commented_out_ci_line_does_not_run_the_shards_or_the_check(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        listed = LIST.read_text(encoding="utf-8")
        for needle in ("'NR % 4 == part % 4' scripts/tests/ci_modules.txt", SHARD_CHECK):
            with self.subTest(needle=needle):
                broken = with_line_commented(ci, needle)
                self.assertNotEqual([], shard_run_problems(broken, listed))
        with self.subTest(needle='- {shard: 1, label: "2/8"}'):
            broken = with_unit_job_line_commented(ci, '- {shard: 1, label: "2/8"}')
            self.assertNotEqual([], shard_run_problems(broken, listed))
        # This module's line in the list, commented out.
        self.assertNotEqual([], shard_run_problems(ci, with_line_commented(listed, "scripts.tests.test_unit_test_shards")))
        with self.subTest(dropped=SHARD_FILTERS):
            start, end = workflow_job_span(ci, UNIT_JOB)
            unfiltered = ci[:start] + ci[start:end].replace(f" {SHARD_FILTERS}", "", 1) + ci[end:]
            self.assertNotEqual(ci, unfiltered)
            self.assertNotEqual([], shard_run_problems(unfiltered, listed))

    def test_a_unit_job_without_its_test_step_is_a_problem(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        listed = LIST.read_text(encoding="utf-8")
        start, end = workflow_job_span(ci, UNIT_JOB)
        renamed = ci[:start] + ci[start:end].replace(UNIT_TEST_STEP, "      - name: Unit tests\n", 1) + ci[end:]
        for name, broken in (("commented", with_unit_job_line_commented(ci, UNIT_TEST_STEP)), ("renamed", renamed)):
            with self.subTest(name):
                self.assertNotEqual(ci, broken)
                self.assertIn(f"the {UNIT_JOB} job has no Test step", shard_run_problems(broken, listed))

    def test_a_deeper_test_step_line_does_not_stand_for_a_renamed_test_step(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        listed = LIST.read_text(encoding="utf-8")
        start, end = workflow_job_span(ci, UNIT_JOB)
        for decoy in ("  " + UNIT_TEST_STEP, "    " + UNIT_TEST_STEP):
            with self.subTest(decoy=decoy):
                job = ci[start:end].replace(UNIT_TEST_STEP, decoy + "      - name: Unit tests\n", 1)
                broken = ci[:start] + job + ci[end:]
                self.assertNotEqual(ci, broken)
                self.assertIn(f"the {UNIT_JOB} job has no Test step", shard_run_problems(broken, listed))

    def test_a_trailing_comment_on_a_shard_line_still_counts(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        listed = LIST.read_text(encoding="utf-8")
        self.assertEqual([], shard_run_problems(ci.replace('          - {shard: 0, label: "1/8"}\n', '          - {shard: 0, label: "1/8"} # first\n', 1), listed))

    def test_a_zero_ci_shard_count_is_a_problem(self) -> None:
        ci = shards.PR_YML.read_text(encoding="utf-8")
        listed = LIST.read_text(encoding="utf-8")
        self.assertEqual(1, ci.count("  UNIT_SHARD_COUNT: 8\n"))
        zero = ci.replace("  UNIT_SHARD_COUNT: 8\n", "  UNIT_SHARD_COUNT: 0\n", 1)
        start, end = workflow_job_span(zero, UNIT_JOB)
        unit_body = zero[start:end]
        for index in range(8):
            shard = f'          - {{shard: {index}, label: "{index + 1}/8"}}\n'
            self.assertEqual(1, unit_body.count(shard), shard)
            unit_body = unit_body.replace(shard, "")
        only_other = zero[:start] + unit_body + zero[end:]
        for name, broken in (("only the other builds", only_other), ("beside the real matrix", zero)):
            with self.subTest(name):
                self.assertEqual(["UNIT_SHARD_COUNT is 0, not at least 1"], shard_run_problems(broken, listed))

    def test_macos_runs_the_unit_shards_by_the_linux_rules(self) -> None:
        self.assertEqual([], macos_unit_problems(MACOS_YML.read_text(encoding="utf-8")))

    def test_every_test_is_in_exactly_one_macos_shard(self) -> None:
        # The name-level proof that `unit_test_shards check` gives Linux's
        # count, for the count of the macOS matrix.
        entries = macos_unit_shards(MACOS_YML.read_text(encoding="utf-8"))
        self.assertEqual([(0, "1/2"), (1, "2/2")], entries)
        count = len(entries)
        names = shards.test_names()
        files = {namespace: len(found) for namespace, found in names.items()}
        run_seconds = shards.read_weights()
        self.assertEqual([], shards.problems(files, count, names, run_seconds))

        def selected_tests(shard_count: int) -> set[str]:
            shard_filters = [shards.filters(files, shard, shard_count, run_seconds) for shard in range(shard_count)]
            covered: list[str] = []
            for namespace, descriptions in names.items():
                prefix = shards.test_name_prefix(namespace)
                for description in descriptions:
                    full = prefix + description
                    hits = [index for index, flts in enumerate(shard_filters) if any(f in full for f in flts)]
                    self.assertEqual(1, len(hits), f"{full} matched shards {hits} for count={shard_count}")
                    covered.append(full)
            return set(covered)

        # The 2 macOS shards cover the exact same union of tests as 4 shards.
        two_shard_union = selected_tests(2)
        four_shard_union = selected_tests(4)
        self.assertEqual(four_shard_union, two_shard_union)
        self.assertEqual(sum(files.values()), len(two_shard_union))

    def test_a_broken_macos_shard_line_is_found(self) -> None:
        workflow = MACOS_YML.read_text(encoding="utf-8")
        start, end = workflow_job_span(workflow, MACOS_UNIT_JOB)
        job = workflow[start:end]
        for needle in (
            "- shard: 1\n",
            "UNIT_SHARD_COUNT: ${{ strategy.job-total }}",
            "if: matrix.shard == 0",
            MACOS_RUN_CMD,
        ):
            with self.subTest(needle=needle):
                broken = workflow[:start] + with_line_commented(job, needle) + workflow[end:]
                self.assertNotEqual([], macos_unit_problems(broken))
        relabeled = workflow[:start] + job.replace('label: "2/2"', 'label: "2/4"', 1) + workflow[end:]
        self.assertNotEqual(workflow, relabeled)
        self.assertNotEqual([], macos_unit_problems(relabeled))

        bstart, bend = workflow_job_span(workflow, MACOS_UNIT_BUILD_JOB)
        bjob = workflow[bstart:bend]
        for needle in (
            IMPORTS_WRITE,
            MACOS_BUILD_FILTERS,
            'if [ "$UNIT_SHARD" = 0 ]; then',
        ):
            with self.subTest(build_needle=needle):
                broken = workflow[:bstart] + with_line_commented(bjob, needle) + workflow[bend:]
                self.assertNotEqual([], macos_unit_problems(broken))
        with self.subTest(dropped=SHARD_FILTERS):
            unfiltered = workflow[:bstart] + bjob.replace(f" {SHARD_FILTERS}", "") + workflow[bend:]
            self.assertNotEqual(workflow, unfiltered)
            self.assertNotEqual([], macos_unit_problems(unfiltered))

    def test_a_deeper_run_step_line_does_not_stand_for_a_renamed_macos_run_step(self) -> None:
        workflow = MACOS_YML.read_text(encoding="utf-8")
        start, end = workflow_job_span(workflow, MACOS_UNIT_BUILD_JOB)
        for decoy in ("  " + MACOS_BUILD_STEP, "    " + MACOS_BUILD_STEP):
            with self.subTest(decoy=decoy):
                job = workflow[start:end].replace(MACOS_BUILD_STEP, decoy + "      - name: Build shard\n", 1)
                broken = workflow[:start] + job + workflow[end:]
                self.assertNotEqual(workflow, broken)
                self.assertIn("does not write the imports file before the shard build", macos_unit_problems(broken))

    def test_a_deeper_signing_step_line_does_not_stand_for_a_signing_step_on_every_shard(self) -> None:
        workflow = MACOS_YML.read_text(encoding="utf-8")
        start, end = workflow_job_span(workflow, MACOS_UNIT_JOB)
        decoy = "  " + MACOS_SIGNING_STEP + MACOS_SIGNING_GATE + "        run: echo\n"
        job = workflow[start:end].replace(MACOS_SIGNING_STEP + MACOS_SIGNING_GATE, decoy + MACOS_SIGNING_STEP, 1)
        broken = workflow[:start] + job + workflow[end:]
        self.assertNotEqual(workflow, broken)
        self.assertIn("does not run the signing tests once, on shard 0", macos_unit_problems(broken))

    def test_the_macos_check_requires_every_unit_shard(self) -> None:
        summary = workflow_job(without_yaml_comments(MACOS_YML.read_text(encoding="utf-8")), "ci")
        self.assertIn("      - macos-unit\n", summary)
        self.assertIn("python3 -m scripts.ci_gate", summary)

    def test_a_commented_out_live_cache_key_does_not_count(self) -> None:
        ci = (
            f"jobs:\n  {LIVE_JOB}:\n    steps:\n      - uses: ./.github/actions/setup-zig\n"
            "        with:\n          cache-key: pr-build-ReleaseSafe\n      - run: zig build\n"
        )
        commented = ci.replace("          cache-key: pr-build-ReleaseSafe\n", "          # cache-key: pr-build-ReleaseSafe\n", 1)
        self.assertIn("cache-key: pr-build-ReleaseSafe\n", live_section(ci))
        self.assertNotIn("cache-key: pr-build-ReleaseSafe\n", live_section(commented))

    def test_the_live_section_is_read_only_from_the_live_job(self) -> None:
        job = (
            f"  {LIVE_JOB}:\n    steps:\n      - uses: ./.github/actions/setup-zig\n        with:\n"
            "          cache-key: ci-build-ReleaseSafe\n      - run: zig build\n"
        )
        with self.subTest("a decoy under on:"):
            workflow = f"on:\n  {LIVE_JOB}:\n    cache-key: decoy\n    zig build\njobs:\n{job}"
            self.assertIn("cache-key: ci-build-ReleaseSafe\n", live_section(workflow))
            self.assertNotIn("decoy", live_section(workflow))
        with self.subTest("a decoy under a later top-level key"):
            # With the job gone, a decoy that holds the key must not stand in for it.
            workflow = f"jobs:\n  other:\n    steps:\n      - run: zig build\nenv:\n  {LIVE_JOB}:\n    cache-key: ci-build-ReleaseSafe\n    zig build\n"
            with self.assertRaises(AssertionError):
                live_section(workflow)

    def test_valid_outside_entry_passes_build_proof(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = root / "src"
            (src / "core/session_manager").mkdir(parents=True)
            (src / "core/session_manager/api.zig").write_text(
                'const storage = @import("storage.zig");\ntest "api" {}\n',
                encoding="utf-8",
            )
            (src / "core/session_manager/storage.zig").write_text(
                'test "storage" {}\n',
                encoding="utf-8",
            )
            build_zig = "\n".join(
                [
                    'root_source_file = b.path("src/core/session_manager/api.zig")',
                    "const session_manager_tests = b.addTest(.{ .root_module = session_manager });",
                    "const run_session_manager_tests = runTests(b, session_manager_tests);",
                    "test_step.dependOn(&run_session_manager_tests.step);",
                    TEST_OTHER_BUILD_ZIG,
                ]
            )
            ci_yml = CI_TEST_OTHER
            self.assertEqual(
                [],
                shards.outside_problems(
                    {"core/session_manager/storage": "zig build test-session-manager"},
                    src=src,
                    build_zig_text=build_zig,
                    ci_yml_text=ci_yml,
                ),
            )

    def test_outside_entry_without_real_test_step_build_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = fake_src(root, {"core/mcp/mcp_json": 3})
            build_zig = zig_text.read(REPO_ROOT / "build.zig")
            ci_yml = shards.PR_YML.read_text(encoding="utf-8")
            found = shards.outside_problems(
                {"core/mcp/mcp_json": "nothing: no file imports it"},
                src=src,
                build_zig_text=build_zig,
                ci_yml_text=ci_yml,
            )
            self.assertEqual(1, len(found), found)
            self.assertIn("core/mcp/mcp_json", found[0])
            self.assertIn("nothing: no file imports it", found[0])

    def test_check_prints_its_problems_safely(self) -> None:
        # A listed import comes from the repository, so its control bytes print
        # as \xNN and cannot drive the terminal.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / shards.IMPORTS_FILE).write_text(shards.imports_text({"missing\x1b]52;c;aGk=\x07": 1}), encoding="utf-8")
            stderr = io.StringIO()
            with mock.patch.object(shards, "SRC", src), mock.patch.object(shards, "outside_problems", return_value=[]), \
                    redirect_stderr(stderr):
                status = shards.run(["unit_test_shards", "check", "3"])
        self.assertEqual(1, status)
        self.assertNotIn("\x1b", stderr.getvalue())
        self.assertNotIn("\x07", stderr.getvalue())
        self.assertIn("imports src/missing\\x1b]52;c;aGk=\\x07.zig, which is gone", stderr.getvalue())

    def test_a_list_line_that_is_not_utf8_is_checked_and_printed_safely(self) -> None:
        # The list file keeps its bytes, so check names the line instead of crashing.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / shards.IMPORTS_FILE).write_bytes(shards.imports_text({"missing\udcff": 1}).encode("utf-8", "surrogateescape"))
            stderr = io.StringIO()
            with mock.patch.object(shards, "SRC", src), mock.patch.object(shards, "outside_problems", return_value=[]), \
                    redirect_stderr(stderr):
                status = shards.run(["unit_test_shards", "check", "3"])
        self.assertEqual(1, status)
        self.assertNotIn("\udcff", stderr.getvalue())
        self.assertIn("imports src/missing\\xff.zig, which is gone", stderr.getvalue())

    def test_each_character_python_takes_as_a_line_break_and_zig_does_not_is_refused_on_its_line(self) -> None:
        # With one of these in a comment or string, the scripts that read
        # src/ line by line count lines unlike Zig.
        names = {
            "\u0085": "a next line character (U+0085)",
            "\u2028": "a line separator (U+2028)",
            "\u2029": "a paragraph separator (U+2029)",
            "\r": "a carriage return that no line feed follows",
        }
        for odd, name in names.items():
            with self.subTest(odd=repr(odd)), tempfile.TemporaryDirectory() as tmp:
                src = pathlib.Path(tmp)
                (src / "core").mkdir()
                (src / "core" / "a.zig").write_bytes(f'const a = 1;\n// a note{odd}here\ntest "x" {{}}\nconst s = "\u00e9{odd}";\n'.encode())
                (src / "b.zig").write_bytes('// caf\u00e9\r\ntest "y" {}\r\n'.encode())
                found: list[str] = []
                names_found = shards.test_names(src, found)
                self.assertEqual({"core/a": ["x"], "b": ["y"]}, names_found)
                tail = "which Python takes as a line break and Zig does not, so a reader of src/ that used str.splitlines() or read_text() would misnumber the lines after it; remove it"
                self.assertEqual([f"src/core/a.zig:2: holds {name}, {tail}", f"src/core/a.zig:4: holds {name}, {tail}"], found)

    def test_a_carriage_return_between_tokens_is_refused_where_zig_reads_white_space(self) -> None:
        # Zig reads a lone carriage return between tokens as white space, so
        # this file holds a test that a reader of lines starts in the middle
        # of its line.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "a.zig").write_bytes(b'const a = 1;\rtest "x" {}\n')
            found: list[str] = []
            shards.test_names(src, found)
        self.assertEqual(1, len(found), found)
        self.assertTrue(found[0].startswith("src/a.zig:1: holds a carriage return that no line feed follows, "), found[0])

    def test_a_carriage_return_at_the_end_or_before_a_crlf_is_refused_on_its_line(self) -> None:
        # Only the carriage return that no line feed follows counts, at the
        # end of a file too.
        cases = {
            b'test "x" {}\r': [1],
            b'test "x" {}\r\r\ntest "y" {}\n': [1],
            b'const a = 1;\n\r\r\n': [2],
            b'test "x" {}\r\n': [],
        }
        for data, lines in cases.items():
            with self.subTest(data=data), tempfile.TemporaryDirectory() as tmp:
                src = pathlib.Path(tmp)
                (src / "a.zig").write_bytes(data)
                found: list[str] = []
                shards.test_names(src, found)
                self.assertEqual(lines, [int(place.split(":")[1]) for place in found], found)

    def test_a_file_whose_tests_run_in_another_build_is_checked_for_line_breaks_too(self) -> None:
        # The files in OUTSIDE_FX_TESTS are left out of the shards, not out
        # of the check.
        self.assertIn("fuzz_seed", shards.OUTSIDE_FX_TESTS)
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "fuzz_seed.zig").write_text('// a\u2028b\ntest "x" {}\n', encoding="utf-8")
            found: list[str] = []
            names = shards.test_names(src, found)
        self.assertEqual({}, names)
        self.assertEqual(1, len(found), found)
        self.assertTrue(found[0].startswith("src/fuzz_seed.zig:1: holds a line separator (U+2028), "), found[0])

    def test_many_places_in_one_file_are_named_in_one_pass(self) -> None:
        # Each line is counted in one pass, not from the start of the file,
        # where 160,000 places in one file would take 31 s.
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "a.zig").write_bytes(("// a\u2028b\n" * 100_000).encode())
            found: list[str] = []
            start = time.perf_counter()
            shards.test_names(src, found)
            elapsed = time.perf_counter() - start
        self.assertEqual(100_000, len(found))
        self.assertTrue(found[-1].startswith("src/a.zig:100000: holds a line separator (U+2028), "), found[-1])
        self.assertLess(elapsed, 5.0, f"took {elapsed:.2f} s")

    def test_zig_itself_refuses_the_other_characters_python_takes_as_a_line_break(self) -> None:
        # So `check` leaves them to Zig: a vertical tab, a form feed, and
        # \x1c to \x1e anywhere, and a carriage return in a comment or a
        # string, fail the build.
        with tempfile.TemporaryDirectory() as tmp:
            source = pathlib.Path(tmp) / "a.zig"
            for odd in ("\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\r"):
                for text in (f"// a{odd}b\nconst x = 1;\n", f'const s = "a{odd}b";\n', f"const s =\n    \\\\a{odd}b\n;\n"):
                    with self.subTest(odd=repr(odd), text=text):
                        source.write_bytes(text.encode())
                        self.assertNotEqual(0, subprocess.run(["zig", "ast-check", str(source)], capture_output=True).returncode)
            for odd in ("\x0b", "\x0c", "\x1c", "\x1d", "\x1e"):
                with self.subTest(odd=repr(odd), between_tokens=True):
                    source.write_bytes(f"const x ={odd}1;\n".encode())
                    self.assertNotEqual(0, subprocess.run(["zig", "ast-check", str(source)], capture_output=True).returncode)

    def test_check_fails_on_a_byte_python_takes_as_a_line_break(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp)
            (src / "a.zig").write_text('// one\u2028line\ntest "x" {}\n', encoding="utf-8")
            (src / shards.IMPORTS_FILE).write_text(shards.imports_text({"a": 1}), encoding="utf-8")
            stderr = io.StringIO()
            with mock.patch.object(shards, "SRC", src), mock.patch.object(shards, "outside_problems", return_value=[]), \
                    redirect_stderr(stderr):
                status = shards.run(["unit_test_shards", "check", "1"])
        self.assertEqual(1, status, stderr.getvalue())
        self.assertIn("src/a.zig:1: holds a line separator (U+2028), which Python takes as a line break and Zig does not", stderr.getvalue())

    def test_a_usage_error_prints_its_arguments_safely(self) -> None:
        stderr = io.StringIO()
        with redirect_stderr(stderr):
            status = shards.main(["unit_test_shards", "check", "\x1b[2J\x07"])
        self.assertEqual(2, status)
        self.assertNotIn("\x1b", stderr.getvalue())
        self.assertIn("error: the shard index and count must be whole numbers, not \\x1b[2J\\x07", stderr.getvalue())

    def test_main_outside_list_with_unreached_entries_fails(self) -> None:
        main_outside = {
            "core/mcp/mcp_json": "nothing: no file imports it",
            "core/flight_recorder/gaps_fuzz": "the fuzz targets in src/fuzz_targets.zig",
            "core/flight_recorder/reader_fuzz": "the fuzz targets in src/fuzz_targets.zig",
            "core/flight_recorder/lab": "the flight-recorder-lab program",
            "core/flight_recorder/lab_script": "the flight-recorder-lab program",
        }
        found = shards.outside_problems(main_outside)
        self.assertEqual(5, len(found), found)

    def test_the_real_tree_passes_the_outside_proof(self) -> None:
        self.assertEqual([], shards.outside_problems())

    def test_ci_must_run_zig_build_test_other(self) -> None:
        for ci_yml in ("zig build test-other\n", 'if [ "$UNIT_SHARD" = other ]; then\n  zig build test-fx\nfi\n', 'if [ "$UNIT_SHARD" = 0 ]; then\n  step="test"\nfi\nzig build "$step"\n'):
            with self.subTest(ci_yml=ci_yml), tempfile.TemporaryDirectory() as tmp:
                src = session_manager_src(pathlib.Path(tmp))
                found = shards.outside_problems(
                    {"core/session_manager/storage": NON_HOOK_BUILD},
                    src=src,
                    build_zig_text=SESSION_BUILD_ZIG,
                    ci_yml_text=ci_yml,
                )
                self.assertEqual([CI_MESSAGE], found)

    def test_commented_out_ci_lines_do_not_count(self) -> None:
        commented = (
            '# if [ "$UNIT_SHARD" = other ]; then\n  zig build test-other\nfi\n',
            'if [ "$UNIT_SHARD" = other ]; then\n  # zig build test-other\nfi\n',
        )
        for ci_yml in commented:
            with self.subTest(ci_yml=ci_yml):
                found = shards.outside_problems({}, build_zig_text=SESSION_BUILD_ZIG, ci_yml_text=ci_yml)
                self.assertEqual([CI_MESSAGE], found)

    def test_a_hash_inside_a_quoted_string_does_not_hide_the_check(self) -> None:
        ci_yml = CI_UNIT_MATRIX + 'echo "# not a comment"; if [ "$UNIT_SHARD" = other ]; then\n  zig build test-other\nfi\n'
        found = shards.outside_problems({}, build_zig_text=SESSION_BUILD_ZIG, ci_yml_text=ci_yml)
        self.assertEqual([], found)

    def test_a_hash_inside_a_single_quoted_string_does_not_hide_the_check(self) -> None:
        ci_yml = CI_UNIT_MATRIX + 'if [ "$UNIT_SHARD" = other ]; then\n  echo \'a # b\'\n  zig build test-other\nfi\n'
        found = shards.outside_problems({}, build_zig_text=SESSION_BUILD_ZIG, ci_yml_text=ci_yml)
        self.assertEqual([], found)

    def test_a_longer_name_does_not_satisfy_the_ci_check(self) -> None:
        for ci_yml in (
            'if [ "$UNIT_SHARD" = other ]; then\n  myzig build test-other\nfi\n',
            'myif [ "$UNIT_SHARD" = other ]; then\n  zig build test-other\nfi\n',
            'elif [ "$UNIT_SHARD" = other ]; then\n  zig build test-other\nfi\n',
        ):
            with self.subTest(ci_yml=ci_yml):
                found = shards.outside_problems({}, build_zig_text=SESSION_BUILD_ZIG, ci_yml_text=ci_yml)
                self.assertEqual([CI_MESSAGE], found)

    def test_build_zig_must_make_test_other_from_the_builds_test_fx_lacks(self) -> None:
        for line in shards.TEST_OTHER_SNIPPETS:
            with self.subTest(line=line):
                found = shards.outside_problems({}, build_zig_text=SESSION_BUILD_ZIG.replace(line, "// " + line), ci_yml_text=CI_TEST_OTHER)
                self.assertEqual([BUILD_MESSAGE], found)
        found = shards.outside_problems({}, build_zig_text="\n".join(SESSION_BUILD_LINES), ci_yml_text=CI_TEST_OTHER)
        self.assertEqual([BUILD_MESSAGE], found)

    def test_a_missing_build_zig_snippet_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            build_zig = SESSION_BUILD_ZIG.replace("const session_manager_tests = ", "const other = ")
            found = shards.outside_problems(
                {"core/session_manager/storage": NON_HOOK_BUILD},
                src=src,
                build_zig_text=build_zig,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(1, len(found), found)
        self.assertIn("does not wire 'zig build test-session-manager' into test_step (missing 'const session_manager_tests", found[0])

    def test_a_commented_out_build_zig_snippet_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            for line in SESSION_BUILD_LINES:
                with self.subTest(line=line):
                    build_zig = SESSION_BUILD_ZIG.replace(line, "// " + line)
                    found = shards.outside_problems(
                        {"core/session_manager/storage": NON_HOOK_BUILD},
                        src=src,
                        build_zig_text=build_zig,
                        ci_yml_text=CI_TEST_OTHER,
                    )
                    self.assertEqual(1, len(found), found)
                    self.assertIn("does not wire 'zig build test-session-manager'", found[0])

    def test_a_missing_outside_file_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            found = shards.outside_problems(
                {"core/session_manager/gone": NON_HOOK_BUILD},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(["OUTSIDE_FX_TESTS names src/core/session_manager/gone.zig, which is missing"], found)

    def test_an_outside_file_without_named_tests_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            write_zig(src, "core/session_manager/storage.zig", "const x = 1;\n")
            found = shards.outside_problems(
                {"core/session_manager/storage": NON_HOOK_BUILD},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(["OUTSIDE_FX_TESTS names src/core/session_manager/storage.zig, which has no named tests"], found)

    def test_an_unreachable_outside_file_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            write_zig(src, "core/session_manager/api.zig", 'test "api" {}\n')
            found = shards.outside_problems(
                {"core/session_manager/storage": NON_HOOK_BUILD},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(
            [
                "OUTSIDE_FX_TESTS[src/core/session_manager/storage.zig] is not reachable from "
                "core/session_manager/api.zig in 'zig build test-session-manager'"
            ],
            found,
        )

    def test_an_outside_entry_naming_an_unknown_build_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            found = shards.outside_problems(
                {"core/session_manager/storage": "zig build nothing"},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(
            ["OUTSIDE_FX_TESTS[src/core/session_manager/storage.zig] names 'zig build nothing', which is not a test_step build"],
            found,
        )

    def test_a_file_only_the_hook_build_reaches_passes_with_the_hook_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            found = shards.outside_problems(
                {"core/session_manager/storage_fault": HOOK_BUILD, "core/session_manager/trace": HOOK_BUILD},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG + "\n" + HOOK_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual([], found)

    def test_a_file_only_the_hook_build_reaches_fails_without_the_hook_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = session_manager_src(pathlib.Path(tmp))
            found = shards.outside_problems(
                {"core/session_manager/storage_fault": HOOK_BUILD},
                src=src,
                build_zig_text=SESSION_BUILD_ZIG,
                ci_yml_text=CI_TEST_OTHER,
            )
        self.assertEqual(1, len(found), found)
        self.assertIn("does not wire 'zig build test-session-manager (hooks)' into test_step", found[0])

    def test_removing_the_real_hook_test_step_line_fails_for_hook_only_files(self) -> None:
        # The non-hook line `session_manager_test_step.dependOn(&run_session_manager_hook_tests.step);`
        # contains the hook snippet, so a removed `test_step` line must still fail.
        build_zig = zig_text.read(REPO_ROOT / "build.zig")
        hook_step = "    test_step.dependOn(&run_session_manager_hook_tests.step);\n"
        self.assertEqual(1, build_zig.count(hook_step))
        changed = {
            "removed": build_zig.replace(hook_step, ""),
            "commented out": build_zig.replace(hook_step, "    // test_step.dependOn(&run_session_manager_hook_tests.step);\n"),
        }
        for label, text in changed.items():
            with self.subTest(label):
                found = shards.outside_problems(build_zig_text=text)
                self.assertEqual(2, len(found), found)
                for message in found:
                    self.assertIn(f"does not wire '{HOOK_BUILD}' into test_step", message)

    def test_reachable_files_follow_an_import_cycle_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const b = @import("b.zig");\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'const a = @import("a.zig");\ntest "b" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "core/b.zig"}, reachable)

    def test_a_commented_out_import_is_not_reachable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", '// const b = @import("b.zig");\n//  @import("c.zig")\nconst d = 1; // @import("d.zig")\ntest "a" {}\n')
            for name in ("b", "c", "d"):
                write_zig(src, f"core/{name}.zig", f'test "{name}" {{}}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig"}, reachable)

    def test_an_import_that_leaves_src_is_not_reachable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            src = root / "src"
            write_zig(root, "outside.zig", 'test "outside" {}\n')
            write_zig(src, "b.zig", 'test "b" {}\n')
            write_zig(src, "core/a.zig", 'const o = @import("../../outside.zig");\nconst b = @import("../b.zig");\ntest "a" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "b.zig"}, reachable)

    def test_a_zig_fmt_wrapped_import_is_reachable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const b = @import(\n    "b.zig",\n);\nconst c = @import( // c\n    "c.zig"\n);\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            write_zig(src, "core/c.zig", 'test "c" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "core/b.zig", "core/c.zig"}, reachable)

    def test_an_import_inside_a_string_is_not_reachable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const doc =\n    \\\\const b = @import("b.zig");\n;\nconst s = "@import(\\"c.zig\\")";\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            write_zig(src, "core/c.zig", 'test "c" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig"}, reachable)

    def test_an_escaped_import_path_is_followed_and_a_non_zig_one_is_not(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const b = @import("\\x62.zig");\nconst d = @embedFile("data.txt");\nconst e = @import("data.txt");\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            write_zig(src, "core/data.txt", "data\n")
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "core/b.zig"}, reachable)

    def test_an_import_path_that_names_no_file_is_skipped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const n = @import("b\\x00.zig");\nconst b = @import("b.zig");\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "core/b.zig"}, reachable)

    def test_a_file_zig_rejects_leads_to_no_file(self) -> None:
        # Zig rejects an import path with an escape that is no code point, or
        # a file it cannot parse, so none of that file's imports is followed;
        # the build reports the file.
        for text in (
            'const s = @import("\\u{D800}.zig");\nconst b = @import("b.zig");\ntest "a" {}\n',
            'const u = @import("\\u{110000}.zig");\nconst b = @import("b.zig");\ntest "a" {}\n',
            '"\\\nconst b = @import("b.zig");\n',
        ):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as tmp:
                src = pathlib.Path(tmp) / "src"
                write_zig(src, "core/a.zig", text)
                write_zig(src, "core/b.zig", 'test "b" {}\n')
                self.assertEqual({"core/a.zig"}, shards._reachable_zig_files(src, "core/a.zig"))

    def test_a_double_slash_inside_a_string_does_not_hide_an_import(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const url = "http://example.test/x"; const b = @import("b.zig");\ntest "a" {}\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig", "core/b.zig"}, reachable)

    def test_a_char_literal_quote_does_not_hide_a_comment_marker(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", 'const q = \'"\'; // @import("dead.zig")\ntest "a" {}\n')
            write_zig(src, "core/dead.zig", 'test "dead" {}\n')
            reachable = shards._reachable_zig_files(src, "core/a.zig")
        self.assertEqual({"core/a.zig"}, reachable)

    def test_following_imports_is_linear_on_unclosed_quotes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "src"
            write_zig(src, "core/a.zig", '"\\' * 50_000 + '\nconst b = @import("b.zig");\n')
            write_zig(src, "core/b.zig", 'test "b" {}\n')
            start = time.perf_counter()
            reachable = shards._reachable_zig_files(src, "core/a.zig")
            elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 2.0, f"took {elapsed:.2f} s")
        # Zig cannot parse the file, so it leads nowhere.
        self.assertEqual({"core/a.zig"}, reachable)

    def test_comment_stripping_is_linear_on_unclosed_quotes(self) -> None:
        # Each input is one line of 50,000 unclosed quote pairs. A pattern that
        # retries from every quote in the line takes seconds, so one generous
        # bound catches that without flaking on a busy CI runner.
        cases = {
            "unclosed double quotes": '"\\' * 50_000 + "\n",
            "a single quote before each double quote": "'\"\\" * 50_000 + "\n",
        }
        for label, text in cases.items():
            for name, pattern in (("zig", shards._ZIG_COMMENT), ("yaml", shards._YAML_COMMENT)):
                with self.subTest(label=label, pattern=name):
                    start = time.perf_counter()
                    shards._without_comments(text, pattern)
                    elapsed = time.perf_counter() - start
                    self.assertLess(elapsed, 2.0, f"{name} on {label} took {elapsed:.2f} s")

    def test_cli_rejects_oversized_and_long_arguments_without_traceback(self) -> None:
        cases = [
            (["check", "9" * 5000], {}),
            (["check", "9" * 5000], {"PYTHONINTMAXSTRDIGITS": "0"}),
            (["filters", "0", "9" * 5000], {}),
            (["filters", "-" + "9" * 5000, "3"], {}),
            (["check", "10000"], {}),
            (["check", "9" * 4300 + "a"], {}),
        ]
        for args, extra_env in cases:
            with self.subTest(args=(args[0], len(args[-1]), extra_env)):
                env = dict(os.environ, **extra_env)
                cli = subprocess.run(
                    [sys.executable, "-m", "scripts.unit_test_shards", *args],
                    cwd=REPO_ROOT,
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=5,
                    check=False,
                )
                self.assertEqual(2, cli.returncode, cli.stdout + cli.stderr)
                self.assertNotIn("Traceback", cli.stderr)
                self.assertIn("error:", cli.stderr)
                self.assertLess(len(cli.stderr), 2048)

    def test_problems_fails_fast_when_shard_count_far_exceeds_groups(self) -> None:
        # Synthetic large test set matching real-repo scale (150 groups x 120 tests = 18,000 tests)
        # so scanning 9,999 shards takes >10 s if empty shards are visited per test,
        # and <1 s when only non-empty shards are scanned.
        names = {f"core/g{i}/mod": [f"case {j}" for j in range(120)] for i in range(150)}
        files = {ns: len(tests) for ns, tests in names.items()}
        start = time.perf_counter()
        found = shards.problems(files, 9999, names)
        elapsed = time.perf_counter() - start
        self.assertLess(elapsed, 5.0, f"problems(count=9999) took {elapsed:.2f} s")
        self.assertEqual(9999 - 150, len(found))
        self.assertEqual("shard 150 has no tests", found[0])



class UnitTestTimeoutTests(unittest.TestCase):
    """Every unit test command in a workflow passes one --test-timeout, so a
    hung test is named and stopped wherever it runs."""

    SHARDS = '          timeout "${T}s" zig build "$step" -Doptimize=ReleaseSafe "${filters[@]}" --summary all --test-timeout 300s\n'
    OTHER = '          timeout "${T}s" zig build test-other -Doptimize=ReleaseSafe --summary all --test-timeout 300s\n'

    def test_the_workflows_pass_one_timeout_to_every_unit_test_command(self) -> None:
        self.assertEqual([], shards.timeout_problems())
        ci = shards._without_comments(shards.PR_YML.read_text(encoding="utf-8"), shards._YAML_COMMENT)
        self.assertIn('"$step"', {step for step, _ in shards.unit_test_commands(ci)})
        self.assertIn("test-other", {step for step, _ in shards.unit_test_commands(ci)})

    def test_the_other_builds_without_a_timeout_fail(self) -> None:
        other = self.OTHER.replace(" --test-timeout 300s", "")
        found = shards.timeout_problems({"ci.yml": other + self.SHARDS})
        self.assertEqual(1, len(found))
        self.assertIn("zig build test-other", found[0])
        self.assertIn("passes no --test-timeout", found[0])

    def test_the_real_ci_yml_without_the_other_builds_timeout_fails(self) -> None:
        text = shards.PR_YML.read_text(encoding="utf-8")
        line = next(line for line in text.splitlines() if "zig build test-other" in line and "--test-timeout" in line)
        found = shards.timeout_problems({"pr.yml": text.replace(line, line.replace(" --test-timeout 300s", ""), 1)})
        self.assertEqual(1, len(found))
        self.assertIn("zig build test-other", found[0])

    def test_the_real_tsan_yml_runs_both_steps_and_fails_without_a_shard_timeout(self) -> None:
        text = shards.NIGHTLY_YML.read_text(encoding="utf-8")
        tsan = shards._without_comments(text, shards._YAML_COMMENT)
        self.assertEqual(['"$step"', "test-other"], sorted(step for step, _ in shards.unit_test_commands(tsan)))
        line = next(line for line in text.splitlines() if 'zig build "$step"' in line and "--test-timeout" in line)
        found = shards.timeout_problems({"nightly.yml": text.replace(line, line.replace(" --test-timeout 300s", ""), 1)})
        self.assertEqual(1, len(found))
        self.assertIn('zig build "$step"', found[0])

    def test_a_shard_command_without_a_timeout_fails(self) -> None:
        found = shards.timeout_problems({"ci.yml": self.OTHER + self.SHARDS.replace(" --test-timeout 300s", "")})
        self.assertEqual(1, len(found))
        self.assertIn('zig build "$step"', found[0])

    def test_two_timeouts_in_one_workflow_fail(self) -> None:
        found = shards.timeout_problems({"ci.yml": self.OTHER.replace("300s", "600s") + self.SHARDS})
        self.assertEqual(["ci.yml: its unit test commands pass different --test-timeout values (300s, 600s)"], found)

    def test_each_workflow_keeps_its_own_timeout(self) -> None:
        macos = '          zig build "$step" -Doptimize=ReleaseSafe "${filters[@]}" --summary all --test-timeout 10m\n'
        self.assertEqual([], shards.timeout_problems({"ci.yml": self.OTHER + self.SHARDS, "macos.yml": macos}))

    def test_a_timeout_in_a_comment_does_not_count(self) -> None:
        other = self.OTHER.replace(" --test-timeout 300s", "  # --test-timeout 300s")
        found = shards.timeout_problems({"ci.yml": other + self.SHARDS})
        self.assertEqual(1, len(found))
        self.assertIn("passes no --test-timeout", found[0])

    def test_a_message_that_names_the_command_is_no_command(self) -> None:
        message = "          printf 'Unit test builds: zig build test-other\\n'\n"
        self.assertEqual([], shards.timeout_problems({"ci.yml": message + self.OTHER + self.SHARDS}))

    def test_a_workflow_with_no_unit_test_command_fails(self) -> None:
        found = shards.timeout_problems({"ci.yml": "jobs: {}\n"})
        self.assertEqual(['ci.yml runs no unit test command (`zig build "$step"` or `zig build test-other`)'], found)



class OtherBuildsCiTests(unittest.TestCase):
    """pr.yml must run `zig build test-other` itself, in the `other` branch of
    the unit job, whose matrix keeps the `other` entry."""

    CI = shards.PR_YML.read_text(encoding="utf-8")
    OTHER_LINE = next(line for line in CI.splitlines() if "zig build test-other " in line and "timeout" in line)
    MATRIX_MESSAGE = '.github/workflows/pr.yml has no `- shard: other` entry, labeled "other builds", in the unit job\'s matrix'

    def outside(self, ci_yml: str) -> list[str]:
        return shards.outside_problems({}, ci_yml_text=ci_yml)

    def test_the_real_ci_yml_passes(self) -> None:
        self.assertEqual([], self.outside(self.CI))

    def test_another_step_in_the_other_branch_fails_though_its_message_names_test_other(self) -> None:
        for step in ("test-fx", "test-session-manager"):
            with self.subTest(step=step):
                ci_yml = self.CI.replace(self.OTHER_LINE, self.OTHER_LINE.replace("zig build test-other", f"zig build {step}"))
                self.assertIn("zig build test-other", ci_yml)
                self.assertEqual([CI_MESSAGE], self.outside(ci_yml))

    def test_a_branch_where_only_a_message_names_test_other_fails(self) -> None:
        ci_yml = CI_UNIT_MATRIX + 'if [ "$UNIT_SHARD" = other ]; then\n  printf \'zig build test-other\\n\'\n  zig build test-fx\nfi\n'
        self.assertEqual([CI_MESSAGE], self.outside(ci_yml))

    def test_test_other_outside_the_branch_fails(self) -> None:
        ci_yml = CI_UNIT_MATRIX + 'if [ "$UNIT_SHARD" = other ]; then\n  exit 0\nfi\nzig build test-other\n'
        self.assertEqual([CI_MESSAGE], self.outside(ci_yml))

    def test_the_step_may_come_after_options(self) -> None:
        ci_yml = CI_UNIT_MATRIX + 'if [ "$UNIT_SHARD" = other ]; then\n  timeout "${T}s" zig build -Doptimize=ReleaseSafe test-other\nfi\n'
        self.assertEqual([], self.outside(ci_yml))

    def test_removing_the_other_matrix_entry_fails(self) -> None:
        entry = '          - {shard: other, label: "other builds"}\n'
        start, end = workflow_job_span(self.CI, UNIT_JOB)
        unit_body = self.CI[start:end]
        self.assertIn(entry, unit_body)
        self.assertEqual([self.MATRIX_MESSAGE], self.outside(self.CI[:start] + unit_body.replace(entry, "", 1) + self.CI[end:]))
        self.assertEqual([self.MATRIX_MESSAGE], self.outside(self.CI[:start] + unit_body.replace(entry, entry.replace("other builds", "other"), 1) + self.CI[end:]))
        self.assertEqual([self.MATRIX_MESSAGE], self.outside(self.CI[:start] + unit_body.replace(entry, "          # - {shard: other, label: \"other builds\"}\n", 1) + self.CI[end:]))

    def test_the_other_entry_must_be_in_the_unit_job(self) -> None:
        entry = '          - {shard: other, label: "other builds"}\n'
        start, end = workflow_job_span(self.CI, UNIT_JOB)
        moved = self.CI[:start] + self.CI[start:end].replace(entry, "", 1) + self.CI[end:] + "  elsewhere:\n    strategy:\n      matrix:\n        include:\n" + entry
        self.assertEqual([self.MATRIX_MESSAGE], self.outside(moved))

    def test_the_timeout_guard_reads_the_step_after_options(self) -> None:
        line = '          timeout "${T}s" zig build -Doptimize=ReleaseSafe test-other --summary all\n'
        shard = '          timeout "${T}s" zig build "$step" -Doptimize=ReleaseSafe --test-timeout 300s\n'
        found = shards.timeout_problems({"ci.yml": line + shard})
        self.assertEqual(1, len(found), found)
        self.assertIn("zig build -Doptimize=ReleaseSafe test-other", found[0])
        self.assertEqual([], shards.timeout_problems({"ci.yml": line.replace(" --summary all", " --test-timeout 300s") + shard}))

    def test_build_zig_must_defer_test_other(self) -> None:
        build_zig = shards.BUILD_ZIG.read_text(encoding="utf-8")
        call = "defer addTestOtherStep(test_step, test_fx_step, test_other_step);"
        self.assertIn(call, build_zig)
        found = shards.outside_problems({}, build_zig_text=build_zig.replace(call, call.removeprefix("defer ")), ci_yml_text=self.CI)
        self.assertEqual([BUILD_MESSAGE], found)


class TsanWorkflowTests(unittest.TestCase):
    """The ThreadSanitizer job in pr.yml runs every unit test once, in 13
    shards (splitting ui/resize_tests across 4) and in the other builds, and
    its Summarize races step writes the whole summary whatever the log holds."""

    TSAN = "jobs:\n  tsan:\n" + workflow_job(shards.PR_YML.read_text(encoding="utf-8"), TSAN_JOB)
    SHELLS = (("bash", "-e"), ("bash", "--noprofile", "--norc", "-eo", "pipefail"))
    CUT_REPORT = "==================\nWARNING: ThreadSanitizer: data race (pid=7)\n  Write of size 8 at 0x7b0400000010 by thread T1:\n"

    def test_the_real_tsan_yml_runs_every_shard_and_the_other_builds(self) -> None:
        self.assertEqual([], tsan_unit_problems(self.TSAN))
        self.assertEqual(13, tsan_shard_count(self.TSAN))

    def test_every_test_is_in_exactly_one_tsan_shard(self) -> None:
        count = tsan_shard_count(self.TSAN)
        assert count is not None
        names = shards.test_names()
        files = {namespace: len(found) for namespace, found in names.items()}
        splits = shards.parse_splits(["ui/resize_tests:4"])
        self.assertEqual([], shards.problems(files, count, names, shards.read_weights(), splits))
        groups = len({shards.group_of(namespace) for namespace in files})
        found = shards.problems(files, groups + 1, names, shards.read_weights())
        self.assertIn(f"shard {groups} has no tests", found)

    def test_a_missing_tsan_shard_line_is_found(self) -> None:
        cases = {
            '{shard: 1, label: "2/13"}': "the matrix is",
            '{shard: other, label: "other builds"}': "the matrix is",
            "UNIT_SHARD_COUNT: 13": "does not set UNIT_SHARD_COUNT",
            "UNIT_SHARD: ${{ matrix.shard }}": "does not take UNIT_SHARD from the matrix",
            "zig build test-other -Doptimize": "does not run `zig build test-other`",
            TSAN_FILTERS: f"does not run {TSAN_FILTERS!r}",
            'step="test-fx"': 'does not build step="test-fx"',
            IMPORTS_WRITE: "does not write the imports file before the shard build",
            SHARD_BUILD: f"does not pass {SHARD_FILTERS} to the shard build",
        }
        for needle, message in cases.items():
            with self.subTest(needle=needle):
                found = tsan_unit_problems(with_line_commented(self.TSAN, needle))
                self.assertTrue(any(message in line for line in found), found)

    def replaced(self, text: str, old: str, new: str) -> str:
        """`text` with its one copy of `old` replaced by `new`."""
        self.assertEqual(1, text.count(old), old)
        return text.replace(old, new)

    def without_tsan_shards(self, text: str) -> str:
        """`text` with the numbered shards removed from the matrix, so
        only the other builds stay."""
        for index in range(13):
            text = self.replaced(text, f'          - {{shard: {index}, label: "{index + 1}/13"}}\n', "")
        self.assertEqual([TSAN_OTHER_ENTRY], tsan_matrix(text))
        return text

    def test_a_changed_tsan_shard_line_is_found(self) -> None:
        build = next(line for line in self.TSAN.splitlines(keepends=True) if SHARD_BUILD in line)
        write = next(line for line in self.TSAN.splitlines(keepends=True) if IMPORTS_WRITE in line)
        cases = {
            "a count the matrix does not match": (self.replaced(self.TSAN, "UNIT_SHARD_COUNT: 13", "UNIT_SHARD_COUNT: 14"), "the matrix is"),
            "no shards and only the other builds": (
                self.replaced(self.without_tsan_shards(self.TSAN), "UNIT_SHARD_COUNT: 13", "UNIT_SHARD_COUNT: 0"),
                "UNIT_SHARD_COUNT is 0, not at least 1",
            ),
            "no shards beside the real matrix": (self.replaced(self.TSAN, "UNIT_SHARD_COUNT: 13", "UNIT_SHARD_COUNT: 0"), "UNIT_SHARD_COUNT is 0, not at least 1"),
            "a label for another count": (self.replaced(self.TSAN, 'label: "2/13"', 'label: "2/12"'), "the matrix is"),
            "the other builds labeled another way": (self.replaced(self.TSAN, 'label: "other builds"', 'label: "other"'), "the matrix is"),
            "another step in the other builds' branch": (
                self.replaced(self.TSAN, "zig build test-other -Doptimize", "zig build test-fx -Doptimize"),
                "does not run `zig build test-other`",
            ),
            "every build in each shard": (self.replaced(self.TSAN, 'step="test-fx"', 'step="test"'), 'does not build step="test-fx"'),
            "no filters": (self.replaced(self.TSAN, f" {SHARD_FILTERS}", ""), f"does not pass {SHARD_FILTERS} to the shard build"),
            "the imports file written after the build": (
                self.replaced(self.replaced(self.TSAN, write, ""), build, build + write),
                "does not write the imports file before the shard build",
            ),
            "a renamed run step": (self.replaced(self.TSAN, TSAN_RUN_STEP, "      - name: Unit tests\n"), "does not write the imports file before the shard build"),
        }
        for name, (broken, message) in cases.items():
            with self.subTest(name):
                found = tsan_unit_problems(broken)
                self.assertTrue(any(message in line for line in found), found)

    def summarize(self, log: str | None, shell: tuple[str, ...]) -> tuple[subprocess.CompletedProcess[str], str]:
        """Runs the real Summarize races script in `shell`, after a test step
        that failed, beside a tsan.log that holds `log`, or none; returns the
        run and the summary it wrote."""
        script = tsan_summary_script(self.TSAN)
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            if log is not None:
                (folder / "tsan.log").write_text(log, encoding="utf-8")
            (folder / "step.sh").write_text(script, encoding="utf-8")
            summary = folder / "summary.md"
            env = {"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C", "TESTS_OUTCOME": "failure", "GITHUB_STEP_SUMMARY": str(summary)}
            result = subprocess.run([*shell, "step.sh"], cwd=folder, env=env, capture_output=True, text=True, timeout=60)
            return result, summary.read_text(encoding="utf-8") if summary.exists() else ""

    def test_a_report_cut_before_its_summary_line_still_writes_the_whole_summary(self) -> None:
        # Under pipefail the grep for SUMMARY lines, which finds none, must
        # not fail the step before it writes the build summary.
        for shell in self.SHELLS:
            with self.subTest(shell=" ".join(shell)):
                result, summary = self.summarize(self.CUT_REPORT, shell)
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn("Reports: 1\n", summary)
                self.assertTrue(summary.endswith("| Reports | Race |\n|---|---|\n\n```\nno build summary\n```\n"), summary)

    def test_whole_reports_are_counted_by_their_summary_lines(self) -> None:
        race = "data race src/core/a.zig:10 in core.a.f"
        other = "data race src/ui/b.zig:20 in ui.b.g"
        report = lambda line: f"WARNING: ThreadSanitizer: data race (pid=7)\nSUMMARY: ThreadSanitizer: {line} (test+0x1234)\n"
        log = report(race) + report(other) + report(race) + "Build Summary: 25/25 steps succeeded\n"
        for shell in self.SHELLS:
            with self.subTest(shell=" ".join(shell)):
                result, summary = self.summarize(log, shell)
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn("::warning title=Unit tests with ThreadSanitizer (1/4)::The unit test step ended with failure", result.stdout)
                self.assertIn(f"Reports: 3\n\n| Reports | Race |\n|---|---|\n| 2 | `{race}` |\n| 1 | `{other}` |\n", summary)
                self.assertIn("```\nBuild Summary: 25/25 steps succeeded\n```\n", summary)

    def test_a_missing_log_still_writes_the_summary(self) -> None:
        for shell in self.SHELLS:
            with self.subTest(shell=" ".join(shell)):
                result, summary = self.summarize(None, shell)
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertIn("Reports: 0\n", summary)
                self.assertTrue(summary.endswith("```\nno build summary\n```\n"), summary)


class NamedModuleTestsTest(unittest.TestCase):
    """The files in a named module's folder (scripts/named_modules.py) run in
    the module's own test build, never in fx's: Zig takes a file
    into one module only, so src/unit_test_files.zig must leave them out,
    and the outside proof must find each one reached from the door."""

    DOOR = 'pub const codec = @import("codec.zig");\n\ntest {\n    _ = @import("codec.zig");\n}\n'

    def tree(self, root: pathlib.Path, door: str | None) -> pathlib.Path:
        src = fake_src(root, {"core/one/file": 2, "protocol/codec": 3})
        if door is not None:
            (src / "protocol" / "protocol.zig").write_text(door, encoding="utf-8")
        return src

    def test_a_file_in_a_named_modules_folder_leaves_fx_tests(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = self.tree(pathlib.Path(tmp), self.DOOR)
            self.assertEqual(["core/one/file"], sorted(shards.test_names(src)))
            self.assertNotIn("protocol/", shards.imports_text(shards.test_files(src)))
            self.assertEqual({"protocol/codec": "the protocol module's own tests in zig build test"}, shards.module_tests(src))

    def test_without_its_door_the_folder_is_no_module(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = self.tree(pathlib.Path(tmp), None)
            self.assertEqual(["core/one/file", "protocol/codec"], sorted(shards.test_names(src)))
            self.assertEqual({}, shards.module_tests(src))

    def test_a_module_file_its_door_does_not_reach_fails_the_outside_proof(self) -> None:
        for door, found in (
            (self.DOOR, []),
            ("test {}\n", ["OUTSIDE_FX_TESTS[src/protocol/codec.zig] is not reachable from protocol/protocol.zig in \"the protocol module's own tests in zig build test\""]),
        ):
            with self.subTest(door=door), tempfile.TemporaryDirectory() as tmp:
                src = self.tree(pathlib.Path(tmp), door)
                self.assertEqual(found, shards.outside_problems(shards.module_tests(src), src=src))

    def test_a_module_file_the_doors_test_block_does_not_import_fails_check(self) -> None:
        # An export alone reaches the file, but
        # the module's test build then runs none of its tests.
        missing = "src/protocol/codec.zig has named tests, but the `test {` block of src/protocol/protocol.zig does not import it"
        for door, found in (
            (self.DOOR, []),
            ('pub const codec = @import("codec.zig");\n\ntest {}\n', [missing]),
            ('pub const codec = @import("codec.zig");\n\ntest {\n    _ = codec;\n}\n', [missing]),
            ('pub const codec = @import("codec.zig");\n', [missing]),
            ('// _ = @import("codec.zig");\ntest {\n}\n', [missing]),
        ):
            with self.subTest(door=door), tempfile.TemporaryDirectory() as tmp:
                src = self.tree(pathlib.Path(tmp), door)
                problems = shards.module_door_problems(src)
                self.assertEqual(len(found), len(problems), problems)
                for needle, problem in zip(found, problems):
                    self.assertIn(needle, problem)
        with tempfile.TemporaryDirectory() as tmp:
            src = self.tree(pathlib.Path(tmp), 'test {\n    _ = @import("wire/inner.zig");\n    _ = @import("codec.zig");\n}\n')
            (src / "protocol" / "wire").mkdir()
            (src / "protocol" / "wire" / "inner.zig").write_text('test "inner" {}\n', encoding="utf-8")
            self.assertEqual([], shards.module_door_problems(src))
        self.assertEqual([], shards.module_door_problems())

    def test_check_runs_the_door_proof(self) -> None:
        with mock.patch.object(shards, "module_door_problems", return_value=["planted door problem"]), redirect_stderr(io.StringIO()) as err:
            self.assertEqual(1, shards.run(["unit_test_shards", "check", "3"]))
        self.assertIn("planted door problem", err.getvalue())

    def test_the_outside_proof_takes_the_module_files_by_default(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(shards.OUTSIDE_FX_TESTS, clear=True):
            src = self.tree(pathlib.Path(tmp), "test {}\n")
            found = shards.outside_problems(src=src)
            self.assertEqual(1, len(found), found)
            self.assertIn("src/protocol/codec.zig] is not reachable from protocol/protocol.zig", found[0])

    def test_a_module_without_a_test_build_fails_the_outside_proof(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(shards.TEST_STEP_BUILDS, clear=True):
            src = self.tree(pathlib.Path(tmp), self.DOOR)
            found = shards.outside_problems(shards.module_tests(src), src=src, build_zig_text=zig_text.read(REPO_ROOT / "build.zig"))
            self.assertEqual(["OUTSIDE_FX_TESTS[src/protocol/codec.zig] names 'no build: none in TEST_STEP_BUILDS has the root protocol/protocol.zig', which is not a test_step build"], found)

    def test_the_real_protocol_files_are_proved_in_the_protocol_build(self) -> None:
        tests = shards.module_tests()
        self.assertEqual("the protocol module's own tests in zig build test", tests.get("protocol/spec/schemas"))
        self.assertTrue(all(namespace.startswith("protocol/") for namespace in tests), tests)
        self.assertFalse(set(tests) & set(shards.test_names()))


class SplitGroupShardTests(unittest.TestCase):
    def test_overlapping_test_names_stay_in_one_sub_shard_with_no_duplication(self) -> None:
        names = {
            "ui/resize_tests": [
                "a dropped prefix preserves physical rows",
                "a dropped prefix preserves physical rows control",
                "case alpha",
                "case beta",
                "case gamma",
                "case delta",
            ],
            "core/cli/surface": ["cli help", "cli version"],
            "core/auth/store": ["saves token"],
        }
        files = {ns: len(ts) for ns, ts in names.items()}
        self.assertEqual([], shards.problems(files, 5, names, {}, splits={"ui/resize_tests": 3}))
        plan_filters = shards.filter_plan(names, 5, {}, {"ui/resize_tests": 3})
        self.assertEqual(5, len(plan_filters))
        # The shorter name matches both overlapping tests, so the redundant longer
        # filter is omitted and both tests run in the same sub-shard.
        resize_shards = plan_filters[2:]
        matching = [
            idx
            for idx, flt in enumerate(resize_shards)
            if any(f in "ui.resize_tests.test.a dropped prefix preserves physical rows control" for f in flt)
        ]
        self.assertEqual(1, len(matching))

    def test_invalid_split_arguments_fail_with_usage_error(self) -> None:
        for bad in (
            ["unit_test_shards", "filters", "0", "4", "--split"],
            ["unit_test_shards", "filters", "0", "4", "--split", "ui/resize_tests"],
            ["unit_test_shards", "filters", "0", "4", "--split", "ui/resize_tests:1"],
            ["unit_test_shards", "filters", "0", "4", "--split", "ui/resize_tests:4"],
            ["unit_test_shards", "filters", "0", "6", "--split", "ui/resize_tests:2", "--split", "ui/resize_tests:2"],
        ):
            with self.subTest(bad=bad), redirect_stderr(io.StringIO()):
                self.assertEqual(2, shards.main(bad))

    def test_the_real_tsan_split_runs_the_exact_same_tests_as_unsplit_shards(self) -> None:
        names = shards.test_names()
        files = {ns: len(ts) for ns, ts in names.items()}
        weights = shards.read_weights()
        splits = {"ui/resize_tests": 4}
        self.assertEqual([], shards.problems(files, 13, names, weights, splits=splits))

        all_tests = {shards.test_name_prefix(ns) + desc for ns, ts in names.items() for desc in ts}
        unsplit = shards.filter_plan(names, 8, weights)
        split = shards.filter_plan(names, 13, weights, splits)

        def collect(shard_filters: list[list[str]]) -> list[str]:
            found = []
            for flt in shard_filters:
                found.extend(t for t in all_tests if any(f in t for f in flt))
            return found

        before = collect(unsplit)
        after = collect(split)
        self.assertEqual(len(all_tests), len(before))
        self.assertEqual(len(all_tests), len(after))
        self.assertEqual(set(before), set(after))

    def test_pr_and_nightly_tsan_jobs_match_the_13_shard_resize_split(self) -> None:
        for rel in (".github/workflows/pr.yml", ".github/workflows/nightly.yml"):
            with self.subTest(rel=rel):
                job = workflow_job(without_yaml_comments((REPO_ROOT / rel).read_text(encoding="utf-8")), "tsan")
                self.assertIn("UNIT_SHARD_COUNT: 13", job)
                self.assertIn(
                    'python3 -m scripts.unit_test_shards filters "$UNIT_SHARD" "$UNIT_SHARD_COUNT" --split ui/resize_tests:4 > "$filters_file"',
                    job,
                )
                for idx in range(13):
                    self.assertIn(f'"{idx + 1}/13"', job)
                self.assertIn('"other builds"', job)


if __name__ == "__main__":
    unittest.main()
