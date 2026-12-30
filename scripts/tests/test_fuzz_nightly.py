from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import posixpath
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import fuzz_nightly
from scripts.tests.imported_helpers import covered, imported_helpers, pull_request_paths, scripts_run_by, workflows_called_by
from scripts.fuzz_nightly import (
    COVERAGE_HEADER,
    DEFAULT_CHECK_ITERATIONS,
    FuzzNightlyError,
    INPUT_HEADER,
    Outcome,
    Target,
    check_debug_fuzz,
    classify,
    confirm_reproducer,
    fuzz_target,
    has_nonzero_coverage,
    issue_body,
    load_targets,
    main,
    matrix_groups,
    matrix_names,
    recover_inputs,
    report,
    run_counts,
)
from scripts import unit_test_shards, zig_facts, zig_text

# CI sets ZIG_LOCAL_CACHE_DIR to the checkout's .zig-cache (mlugg/setup-zig),
# and fuzz_nightly reads its cache from there, so each test runs without it
# and sets the folder it needs.
_environment = mock.patch.dict(os.environ)


def setUpModule() -> None:
    _environment.start()
    os.environ.pop("ZIG_LOCAL_CACHE_DIR", None)


def tearDownModule() -> None:
    _environment.stop()


TARGET = Target(
    name="sse_framing",
    module="fx",
    test="provider framing fuzzes chunk-invariant event data",
    iterations=1000,
)

CLEAN_ROUND = """\
======= FUZZING REPORT =======
Step: run test fuzz
Fuzz test: "gateway.sse.test.provider framing fuzzes chunk-invariant event data" (153f9ee4d2a0f02a)
Runs: 0 -> 4113
==============================
"""

# What Zig 0.17.1 printed, with exit status 0, for a one-iteration build of
# a registered target whose test exists: the build runner did not read the
# message that names the test before the test process exited.
EMPTY_REPORT = """\
======= FUZZING REPORT =======
Values are accumulated across multiple runs when preserving the cache.
==============================
"""

# What Zig 0.17 prints, with exit status 0, when fuzzing finds a failure.
FAILED_ROUND = (
    "error: test 'gateway.sse.test.provider framing fuzzes chunk-invariant event data' "
    "exited with code 1; input saved to '.zig-cache/f/crash'\n" + CLEAN_ROUND
)


# What Zig 0.17.1 printed with --verbose for a build that compiled its test
# binary, with the long argument lists cut ("..."). The build prints each
# command before it runs it; the compiler's commands end in --listen=- too.
COMPILED = (
    "info(verbose): /opt/zig/zig build-exe --cache-dir .zig-cache ... --name configurer ... -M@build=build.zig --listen=-\n"
    "info(verbose): git rev-parse --short=12 HEAD\n"
    "info(verbose): /opt/zig/zig test -fllvm -Osafe ... -Mroot=src/fuzz_targets.zig ... --name fuzz --zig-lib-dir /opt/zig/lib/ --listen=-\n"
)
# The line it printed next, as it started the test binary, which then hung
# on a saved input until the build's limit stopped it.
STARTED_TEST = COMPILED + (
    "info(verbose): TMUX_TMPDIR=.zig-cache ./.zig-cache/o/c7d613a6385ea2bc8f00fed55d8e6529/fuzz "
    "--cache-dir=./.zig-cache --seed=0x7418ce78 --listen=-\n"
)
# With --fuzz, the build then compiles the instrumented test binary, after the
# plain one ran (Zig 0.17.1 `lib/compiler/Maker/Fuzz.zig`), and starts it.
INSTRUMENTED_COMPILE = STARTED_TEST + (
    "info(verbose): /opt/zig/zig test -fllvm -ffuzz -Osafe ... -Mroot=src/fuzz_targets.zig ... --name fuzz "
    "--zig-lib-dir /opt/zig/lib/ --listen=-\n"
)
STARTED_INSTRUMENTED_TEST = INSTRUMENTED_COMPILE + (
    "info(verbose): TMUX_TMPDIR=.zig-cache ./.zig-cache/o/94464e8154f6e2435815ab1de543d017/fuzz "
    "--cache-dir=./.zig-cache --seed=0xb611626e --listen=-\n"
)
# What Zig 0.17.1 writes in front of each command under CLICOLOR_FORCE=1, even
# into a pipe.
COLORED_PREFIX = "\x1b[32m\x1b[1minfo\x1b[0m\x1b[2m\x1b[1m(verbose): \x1b[0m"


def write_input_file(path: pathlib.Path, payload: bytes, padding: int = 64) -> None:
    header = INPUT_HEADER.pack(0x153F9EE4D2A0F02A, 0, 0, len(payload))
    path.write_bytes(header + payload + b"\x00" * padding)


def root_imports(text: str) -> list[str]:
    """Each file a Zig source imports, in order, as one normalized path, so
    `./a.zig` and `a.zig` name the same file."""
    facts = zig_facts.read_text(text)
    if facts.error is not None:
        raise ValueError(facts.error)
    return [posixpath.normpath(path) for _, path in facts.imports]


def in_test(body: str) -> str:
    """`body` as the statements of a test block, as src/fuzz_targets.zig holds its imports."""
    return "test {\n" + body + "}\n"


def duplicate_imports(text: str) -> list[str]:
    """Each file that Zig source `text` imports more than once."""
    imports = root_imports(text)
    return sorted({path for path in imports if imports.count(path) > 1})


class FakeRunner:
    """Answers `zig build fuzz` calls from a script of outcomes. Replays fail
    when the target's corpus folder holds the bad input."""

    def __init__(self, rounds: list[Outcome], bad_input: bytes | None = None) -> None:
        self.rounds = rounds
        self.bad_input = bad_input
        self.calls: list[list[str]] = []
        self.timeouts: list[float] = []

    def __call__(self, command, cwd: pathlib.Path, timeout: float) -> Outcome:
        self.calls.append(list(command))
        self.timeouts.append(timeout)
        if any(arg.startswith("--fuzz=") for arg in command):
            return self.rounds.pop(0)
        folder = cwd / "tests" / "fuzz" / "corpus" / TARGET.name
        saved = [path.read_bytes() for path in folder.iterdir()] if folder.is_dir() else []
        saved += [pathlib.Path(path).read_bytes() for path in extra_inputs(command)]
        if self.bad_input is not None and self.bad_input in saved:
            return Outcome("error: replay failed\n", 1)
        return Outcome("", 0)


def extra_inputs(command) -> list[str]:
    """The files `command` replays as more saved inputs (`-Dfuzz-extra-input`)."""
    return [arg.removeprefix("-Dfuzz-extra-input=") for arg in command if arg.startswith("-Dfuzz-extra-input=")]


def add_runs(cache: pathlib.Path, runs: int) -> None:
    """Adds `runs` to the run count of a coverage file in `cache`, as the
    test process does while it fuzzes."""
    path = cache / "v" / "153f9ee4d2a0f02a"
    path.parent.mkdir(parents=True, exist_ok=True)
    count = COVERAGE_HEADER.unpack(path.read_bytes()[: COVERAGE_HEADER.size])[0] if path.exists() else 0
    path.write_bytes(COVERAGE_HEADER.pack(count + runs, 0, 4) + bytes(64))


class CountingRunner(FakeRunner):
    """A FakeRunner whose fuzz runs each add their entry of `runs` to a
    coverage file's run count."""

    def __init__(self, rounds: list[Outcome], runs: list[int]) -> None:
        super().__init__(rounds)
        self.runs = runs

    def __call__(self, command, cwd: pathlib.Path, timeout: float) -> Outcome:
        outcome = super().__call__(command, cwd, timeout)
        if any(arg.startswith("--fuzz=") for arg in command):
            add_runs(cwd / ".zig-cache", self.runs.pop(0))
        return outcome


class RegistryTests(unittest.TestCase):
    def test_registry_names_are_unique_and_matrix_lists_them(self) -> None:
        targets = load_targets()

        names = matrix_names(targets)

        self.assertEqual(len(names), len(set(names)))
        self.assertIn("sse_framing", names)
        self.assertEqual(["sse_framing"], matrix_names(targets, "sse_framing"))

    def test_unknown_target_is_an_error(self) -> None:
        with self.assertRaises(fuzz_nightly.FuzzNightlyError):
            matrix_names(load_targets(), "no_such_target")

    def test_matrix_groups_are_the_fewest_of_at_most_256_names_in_order(self) -> None:
        for count, sizes in ((1, [1]), (256, [256]), (257, [129, 128]), (260, [130, 130]), (513, [171, 171, 171])):
            with self.subTest(count=count):
                names = [f"t{index}" for index in range(count)]
                groups = matrix_groups(names)
                self.assertEqual(sizes, [len(group) for group in groups])
                self.assertEqual(names, [name for group in groups for name in group])
        self.assertEqual([], matrix_groups([]))

    def matrix_groups_printed(self, *args: str) -> list[dict]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(0, main(["matrix", *args]))
        # A GitHub output line: one `name=value` line.
        self.assertEqual(1, len(out.getvalue().splitlines()))
        name, _, value = out.getvalue().strip().partition("=")
        self.assertEqual("matrix", name)
        return json.loads(value)["include"]

    def test_the_matrix_lists_every_target_in_groups_github_runs(self) -> None:
        # GitHub refuses a matrix of more than 256 jobs and runs none of
        # them, as each nightly run did once the registry passed 256 targets.
        include = self.matrix_groups_printed("--only", "")
        groups = [json.loads(entry["targets"]) for entry in include]
        self.assertEqual(list(range(1, len(include) + 1)), [entry["group"] for entry in include])
        self.assertEqual([], [len(group) for group in groups if len(group) > fuzz_nightly.MAX_MATRIX_JOBS])
        self.assertEqual(matrix_names(load_targets()), [name for group in groups for name in group])

    def test_the_matrix_for_one_target_is_one_group_of_it(self) -> None:
        self.assertEqual([{"group": 1, "targets": '["sse_framing"]'}], self.matrix_groups_printed("--only", "sse_framing"))

    def test_every_target_names_one_fuzz_test_its_binary_reaches(self) -> None:
        src = fuzz_nightly.REPO_ROOT / "src"
        imported = set(root_imports(zig_text.read(src / "fuzz_targets.zig")))
        session_manager = src / "core" / "session_manager"
        sources = {path: zig_text.read(path) for path in src.rglob("*.zig")}
        for target in load_targets():
            with self.subTest(target=target.name):
                declaration = f'test "{target.test}" {{'
                files = [path for path, text in sources.items() if declaration in text]
                self.assertEqual(1, len(files), f"{target.name}: one file must declare {declaration!r}")
                body = sources[files[0]].split(declaration, 1)[1].split('\ntest "', 1)[0]
                self.assertIn("testing.fuzz(", body)
                in_session_manager = files[0].is_relative_to(session_manager)
                self.assertEqual(target.module == "session_manager", in_session_manager)
                if target.module == "fx":
                    path = files[0].relative_to(src).as_posix()
                    self.assertTrue(path in imported, f"{target.name}: src/fuzz_targets.zig must import {path}")

    def test_fuzz_root_imports_each_file_once(self) -> None:
        # The membership check above passes when a file is imported twice, so
        # a copied import line would go unseen.
        fuzz_root = zig_text.read(fuzz_nightly.REPO_ROOT / "src" / "fuzz_targets.zig")
        self.assertEqual([], duplicate_imports(fuzz_root))

    def test_a_commented_out_import_is_not_an_import(self) -> None:
        self.assertEqual(["b.zig"], root_imports(in_test('// _ = @import("a.zig");\n_ = @import("b.zig");\n')))

    def test_an_import_named_again_in_a_trailing_comment_is_imported_once(self) -> None:
        self.assertEqual([], duplicate_imports(in_test('_ = @import("a.zig"); // replaces @import("a.zig")\n')))

    def test_a_dot_slash_path_names_the_same_file(self) -> None:
        self.assertEqual(["a.zig"], duplicate_imports(in_test('_ = @import("a.zig");\n_ = @import("./a.zig");\n')))

    def test_a_multiline_import_counts(self) -> None:
        self.assertEqual(["a.zig"], duplicate_imports(in_test('_ = @import("a.zig");\n_ = @import(\n    "a.zig",\n);\n')))

    def test_every_target_filter_selects_only_its_fuzz_test(self) -> None:
        # `zig build fuzz` keeps each test whose name contains a registered
        # name, and confirm_reproducer replays raw candidates that way, so any
        # other test it keeps can fail on a harmless candidate and be blamed.
        # The test names the unit test shards read, from every file in src/.
        names = [name for path in (fuzz_nightly.REPO_ROOT / "src").rglob("*.zig") for name in unit_test_shards._named_tests(path)]
        for target in load_targets():
            with self.subTest(target=target.name):
                self.assertEqual([target.test], [name for name in names if target.test in name])


class ClassifyTests(unittest.TestCase):
    def test_clean_round_is_ok(self) -> None:
        self.assertEqual("ok", classify(Outcome(CLEAN_ROUND, 0), TARGET.test, ran=True))

    def test_a_report_that_names_the_test_is_missing_test_when_nothing_ran(self) -> None:
        # A test that skips in fuzz mode, such as with error.SkipZigTest, is
        # named in the report but runs nothing.
        self.assertEqual("missing-test", classify(Outcome(CLEAN_ROUND, 0), TARGET.test, ran=False))

    def test_failure_is_found_even_with_exit_status_zero(self) -> None:
        self.assertEqual("failure", classify(Outcome(FAILED_ROUND, 0), TARGET.test, ran=True))
        self.assertEqual("failure", classify(Outcome(FAILED_ROUND, 0), TARGET.test, ran=False))

    def test_timeout_is_a_hang(self) -> None:
        self.assertEqual("hang", classify(Outcome(CLEAN_ROUND, None), TARGET.test, ran=False))

    def test_nonzero_exit_without_a_test_failure_is_a_build_error(self) -> None:
        self.assertEqual("build-error", classify(Outcome("error: compile failed\n", 1), TARGET.test, ran=False))

    def test_round_without_the_registered_test_is_reported(self) -> None:
        self.assertEqual("missing-test", classify(Outcome("Build Summary: 1/1\n", 0), TARGET.test, ran=True))

    def test_a_report_that_names_only_other_tests_is_missing_test(self) -> None:
        other = CLEAN_ROUND.replace("provider framing fuzzes chunk-invariant event data", "another fuzz test")
        self.assertEqual("missing-test", classify(Outcome(other, 0), TARGET.test, ran=True))

    def test_a_report_with_no_entry_is_a_clean_run_only_when_the_test_ran(self) -> None:
        self.assertEqual("ok", classify(Outcome(EMPTY_REPORT, 0), TARGET.test, ran=True))
        self.assertEqual("missing-test", classify(Outcome(EMPTY_REPORT, 0), TARGET.test, ran=False))
        # Without the report's frame the run is not one that lost a message.
        self.assertEqual("missing-test", classify(Outcome("Build Summary: 1/1\n", 0), TARGET.test, ran=True))
        # A run that fails is still a failure, report or not.
        self.assertEqual("failure", classify(Outcome(FAILED_ROUND.replace(CLEAN_ROUND, EMPTY_REPORT), 0), TARGET.test, ran=True))
        self.assertEqual("build-error", classify(Outcome(EMPTY_REPORT, 1), TARGET.test, ran=True))
        # Runs of another test do not make a report of it clean.
        other = CLEAN_ROUND.replace("provider framing fuzzes chunk-invariant event data", "another fuzz test")
        self.assertEqual("missing-test", classify(Outcome(other, 0), TARGET.test, ran=True))

    def test_residual_zig_zero_exit_errors_are_not_classified_ok(self) -> None:
        failure_lines = (
            "error: test process unexpectedly exited with code 1\n",
            "error: failed to open file '.zig-cache/f/in0': AccessDenied\n",
            "error: failed to read file '.zig-cache/f/in0': InputOutput\n",
            "error: failed to create file '.zig-cache/f/crash': NoSpaceLeft\n",
            "error: failed to write file '.zig-cache/f/crash': NoSpaceLeft\n",
        )
        for line in failure_lines:
            for report_text in (CLEAN_ROUND, EMPTY_REPORT, ""):
                for ran in (True, False):
                    with self.subTest(line=line.strip(), has_report=bool(report_text), ran=ran):
                        self.assertEqual("failure", classify(Outcome(line + report_text, 0), TARGET.test, ran=ran))
        step_lines = (
            "error: step run test fuzz: failed to rerun in fuzz mode: BrokenPipe\n",
            "error: step test: failed to rebuild in fuzz mode: OutOfMemory\n",
        )
        for line in step_lines:
            for ran in (True, False):
                with self.subTest(line=line.strip(), ran=ran):
                    self.assertEqual("build-error", classify(Outcome(line + CLEAN_ROUND, 0), TARGET.test, ran=ran))
        # Failure prefix wins over step worker error; nonzero exit stays build-error.
        self.assertEqual("failure", classify(Outcome(step_lines[0] + failure_lines[0], 0), TARGET.test, ran=True))
        self.assertEqual("build-error", classify(Outcome(failure_lines[1], 1), TARGET.test, ran=True))

    def test_benign_midline_error_text_does_not_fail_clean_round(self) -> None:
        benign = (
            "info: error: test process output\n"
            "  error: failed to parse indented note\n"
            "note: error: step summary\n"
            "error: failed to reach optional cache\n"
        )
        self.assertEqual("ok", classify(Outcome(benign + CLEAN_ROUND, 0), TARGET.test, ran=True))


class RunCountTests(unittest.TestCase):
    def test_reads_the_run_count_of_each_coverage_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = pathlib.Path(tmp)
            self.assertEqual({}, run_counts(cache))
            add_runs(cache, 3)
            (cache / "v" / "short").write_bytes(b"\x01\x02")
            self.assertEqual({"153f9ee4d2a0f02a": 3}, run_counts(cache))


class RecoverInputsTests(unittest.TestCase):
    def test_reads_inputs_from_fuzzer_files_when_the_saved_crash_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            inputs = pathlib.Path(tmp) / "f"
            inputs.mkdir()
            (inputs / "crash").write_bytes(b"")
            write_input_file(inputs / "in0", b"\x4d\x00\x00\x00bad")
            write_input_file(inputs / "in1", b"\x4d\x00\x00\x00bad")
            write_input_file(inputs / "in2", b"other")
            (inputs / "d1e77c9a9250cf56").mkdir()

            self.assertEqual([b"\x4d\x00\x00\x00bad", b"other"], recover_inputs(pathlib.Path(tmp)))

    def test_a_non_empty_saved_crash_comes_first(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            inputs = pathlib.Path(tmp) / "f"
            inputs.mkdir()
            (inputs / "crash").write_bytes(b"saved")
            write_input_file(inputs / "in0", b"other")

            self.assertEqual([b"saved", b"other"], recover_inputs(pathlib.Path(tmp)))


class ConfirmReproducerTests(unittest.TestCase):
    def test_returns_the_candidate_that_fails_on_replay_and_cleans_up(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = FakeRunner([], bad_input=b"bad")

            found = confirm_reproducer(TARGET, root, [b"good", b"bad"], 60, runner)

            self.assertEqual(b"bad", found)
            self.assertEqual([], list(root.iterdir()))

    def test_keeps_corpus_folders_that_already_existed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            existing = root / "tests" / "fuzz" / "corpus"
            existing.mkdir(parents=True)

            confirm_reproducer(TARGET, root, [b"bad"], 60, FakeRunner([], bad_input=b"bad"))

            self.assertEqual([], list(existing.iterdir()))

    def test_a_candidate_is_never_in_the_source_corpus_so_a_stopped_run_leaves_none(self) -> None:
        # A candidate in tests/fuzz/corpus/<target>/ while its replay runs
        # would stay there after a kill that runs no cleanup, for every later
        # build and `zig build test` to replay.
        # What is under the corpus while the replay runs is what a kill leaves.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            corpus = root / "tests" / "fuzz" / "corpus"
            replays: list[tuple[list[pathlib.Path], list[bytes], bool]] = []

            def stopped_in_the_replay(command, cwd, timeout):
                extra = [pathlib.Path(path) for path in extra_inputs(command)]
                left = [path for path in corpus.rglob("*") if path.is_file()] if corpus.exists() else []
                replays.append((left, [path.read_bytes() for path in extra], any(path.is_relative_to(root) for path in extra)))
                if extra or left:
                    raise KeyboardInterrupt
                return Outcome("", 0)

            with self.assertRaises(KeyboardInterrupt):
                confirm_reproducer(TARGET, root, [b"bad"], 60, stopped_in_the_replay)

            # The replay without a candidate, then the candidate's: from a file
            # outside the tree, with nothing under the corpus.
            self.assertEqual([([], [], False), ([], [b"bad"], False)], replays)
            self.assertFalse(corpus.exists())

    def test_no_candidate_is_blamed_when_the_replay_already_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            def always_fails(command, cwd, timeout):
                return Outcome("", 1)

            self.assertIsNone(confirm_reproducer(TARGET, pathlib.Path(tmp), [b"bad"], 60, always_fails))


class FuzzTargetTests(unittest.TestCase):
    def test_runs_rounds_until_the_budget_is_spent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            ticks = iter([0, 0, 10, 20, 30])
            runner = CountingRunner([Outcome(CLEAN_ROUND, 0)] * 4, [1, 4113, 4113, 4113])

            result = fuzz_target(
                TARGET, root, root / "out", budget=25, runner=runner, clock=lambda: next(ticks)
            )

            self.assertEqual("ok", result["status"])
            self.assertEqual(3, result["rounds"])
            self.assertEqual("ok", json.loads((root / "out" / "result.json").read_text())["status"])

    def test_each_round_prints_and_logs_its_seconds(self) -> None:
        # A round's time is not only in the job's log times, so a round near
        # the limit shows before it passes it.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            # The deadline, the end of the build, then the end of each round.
            ticks = iter([0, 160, 172.5, 179.5, 779.5])
            runner = CountingRunner(
                [Outcome(CLEAN_ROUND, 0)] * 3 + [Outcome("", None)], [1, 4113, 4113, 4113]
            )
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                result = fuzz_target(
                    TARGET, root, root / "out", budget=900, runner=runner, clock=lambda: next(ticks)
                )

            self.assertEqual("hang", result["status"])
            self.assertEqual(3, result["rounds"])
            self.assertEqual(
                [
                    f"{TARGET.name}: build: ok",
                    f"{TARGET.name}: round 1: ok (12.5 s)",
                    f"{TARGET.name}: round 2: ok (7.0 s)",
                    f"{TARGET.name}: round 3: hang (600.0 s)",
                ],
                stdout.getvalue().splitlines(),
            )
            log = (root / "out" / "fuzz.log").read_text()
            self.assertIn("=== round 1: ok (12.5 s) ===", log)
            self.assertIn("=== round 3: hang (600.0 s) ===", log)

    def test_builds_first_so_no_round_waits_for_the_compiler(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = CountingRunner([Outcome(CLEAN_ROUND, 0)] * 2, [1, 4113])

            fuzz_target(
                TARGET, root, root / "out", budget=0, build_timeout=900, round_timeout=600,
                runner=runner, clock=lambda: 0,
            )

            self.assertIn("--fuzz=1", runner.calls[0])
            self.assertIn(f"--fuzz={TARGET.iterations}", runner.calls[1])
            self.assertEqual([900, 600], runner.timeouts)
            # The build prints its commands, so a build that runs out of time
            # says whether its test started; a round needs no such line.
            self.assertEqual("--verbose", runner.calls[0][-1])
            self.assertNotIn("--verbose", runner.calls[1])

    def test_a_build_that_ran_but_lost_its_report_goes_on_to_fuzz(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = CountingRunner([Outcome(EMPTY_REPORT, 0), Outcome(CLEAN_ROUND, 0)], [1, 4113])

            result = fuzz_target(TARGET, root, root / "out", budget=0, runner=runner, clock=lambda: 0)

            self.assertEqual("ok", result["status"])
            self.assertEqual(1, result["rounds"])
            self.assertEqual(2, len(runner.calls))

    def test_a_build_whose_test_ran_nothing_is_missing_test(self) -> None:
        # A test that skips in fuzz mode (`error.SkipZigTest`) and never runs
        # leaves the run counts as they were, here one an earlier run left.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            add_runs(root / ".zig-cache", 5)
            runner = CountingRunner([Outcome(EMPTY_REPORT, 0)], [0])

            result = fuzz_target(TARGET, root, root / "out", budget=0, runner=runner, clock=lambda: 0)

            self.assertEqual("missing-test", result["status"])
            self.assertEqual(0, result["rounds"])
            self.assertEqual(1, len(runner.calls))

    def test_a_build_that_runs_out_of_time_is_a_build_error_not_a_hang(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = FakeRunner([Outcome("", None)])

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual("build-error", result["status"])
            self.assertEqual(0, result["rounds"])
            self.assertEqual(1, len(runner.calls))

    def test_a_build_that_runs_out_of_time_while_it_compiles_is_a_build_error(self) -> None:
        # The compiler's own commands end in --listen=- too, so they do not
        # say that the test started.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = FakeRunner([Outcome(COMPILED, None)])

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual(("build-error", 0), (result["status"], result["rounds"]))

    def test_a_build_that_runs_out_of_time_in_the_instrumented_compile_is_a_build_error(self) -> None:
        # The plain test binary's line comes first, so only the last command
        # says what the build was doing when its limit stopped it.
        for output, status in ((INSTRUMENTED_COMPILE, "build-error"), (STARTED_INSTRUMENTED_TEST, "hang")):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                runner = FakeRunner([Outcome(output, None)])

                result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

                self.assertEqual((status, 0), (result["status"], result["rounds"]))

    def test_a_colored_test_line_still_says_the_test_started(self) -> None:
        # Under CLICOLOR_FORCE, Zig colors `info` and `(verbose): ` even into
        # a pipe, and a saved input that hung the replay read as build-error.
        colored = STARTED_TEST.replace("info(verbose): ", COLORED_PREFIX)
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runner = FakeRunner([Outcome(colored, None)])

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual(("hang", 0), (result["status"], result["rounds"]))

    def test_an_escape_that_is_not_sgr_hides_no_command_line(self) -> None:
        # A CSI such as ESC [ 2 K or ESC [ ? 25 l, and an ECMA-35 escape such as
        # ESC ( B or ESC 7, go whole too, so the last command still says what
        # the build was doing.
        escapes = "\x1b[2K\x1b[?25l\x1b(B\x1b7"
        for output, status in ((STARTED_TEST, "hang"), (INSTRUMENTED_COMPILE, "build-error")):
            last_start = output.rstrip("\n").rfind("\n") + 1
            hidden = output[:last_start] + escapes + output[last_start:]
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                runner = FakeRunner([Outcome(hidden, None)])

                result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

                self.assertEqual((status, 0), (result["status"], result["rounds"]))

    def build_that_hangs(self, root: pathlib.Path) -> tuple[dict, list[list[str]], str]:
        """`fuzz_target` with a build that starts its test, which then hangs
        on an input it replays until the build's limit stops it. Returns the
        result, the calls, and what it printed."""
        calls: list[list[str]] = []

        def runner(command, cwd, timeout):
            calls.append(list(command))
            return Outcome(STARTED_TEST, None)

        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)
        return result, calls, printed.getvalue()

    def test_a_saved_input_that_hangs_at_replay_in_the_build_is_a_hang(self) -> None:
        # The build's test replays the target's saved inputs first. One that
        # hangs that replay is a hang, not a build-error, which says the
        # target did not build.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            corpus = root / "tests" / "fuzz" / "corpus" / TARGET.name
            corpus.mkdir(parents=True)
            # A reproducer kept under the name the issue gives it.
            (corpus / "sse_framing-0123456789ab").write_bytes(b"\xa7hangs")

            result, calls, printed = self.build_that_hangs(root)

            self.assertEqual(("hang", 0), (result["status"], result["rounds"]))
            self.assertEqual(result, json.loads((root / "out" / "result.json").read_text()))
            self.assertIn("sse_framing: build: hang\n", printed)
            # Only the build prints its commands, so only its output can say
            # that the test started.
            self.assertIn("--verbose", calls[0])
            # A replay to confirm a reproducer would hang the same way before
            # it tried one, so none runs.
            self.assertEqual(1, len(calls))
            self.assertIsNone(result["reproducer"])

    def test_a_build_hang_with_no_corpus_folder_is_a_hang(self) -> None:
        # A target with no saved inputs has no corpus folder; its seeds can
        # still hang the replay.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)

            result, calls, printed = self.build_that_hangs(root)

            self.assertFalse((root / "tests" / "fuzz" / "corpus").exists())
            self.assertEqual(("hang", 0, None), (result["status"], result["rounds"], result["reproducer"]))
            self.assertEqual(1, len(calls))
            self.assertIn("sse_framing: build: hang\n", printed)
            body = issue_body(result, "u", "c")
            self.assertIn("one of the files in `tests/fuzz/corpus/sse_framing/` or one of the test's own seeds", body)

    def test_failure_writes_the_confirmed_reproducer(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            inputs = root / ".zig-cache" / "f"
            inputs.mkdir(parents=True)
            bad = b"\x4d\x00\x00\x00bad"
            replay = FakeRunner([], bad_input=bad)

            def runner(command, cwd, timeout):
                if "--fuzz=1" in command:
                    add_runs(cwd / ".zig-cache", 1)
                    return Outcome(CLEAN_ROUND, 0)
                if any(arg.startswith("--fuzz=") for arg in command):
                    write_input_file(inputs / "in0", bad)
                    return Outcome(FAILED_ROUND, 0)
                return replay(command, cwd, timeout)

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual("failure", result["status"])
            self.assertEqual(1, result["rounds"])
            self.assertEqual(bad, (root / "out" / result["reproducer"]).read_bytes())

    def test_a_failure_in_the_builds_iteration_writes_the_confirmed_reproducer(self) -> None:
        # The build's one iteration of fuzzing found the failure, so its input
        # is recorded as a round's would be.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            inputs = root / ".zig-cache" / "f"
            inputs.mkdir(parents=True)
            bad = b"\x4d\x00\x00\x00bad"
            replay = FakeRunner([], bad_input=bad)

            def runner(command, cwd, timeout):
                if "--fuzz=1" in command:
                    add_runs(cwd / ".zig-cache", 1)
                    write_input_file(inputs / "in0", bad)
                    return Outcome(FAILED_ROUND, 0)
                return replay(command, cwd, timeout)

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual(("failure", 0), (result["status"], result["rounds"]))
            self.assertEqual(bad, (root / "out" / result["reproducer"]).read_bytes())

    def test_a_failure_in_the_build_with_no_recorded_input_runs_no_replay(self) -> None:
        # A saved input that fails the build's replay starts no fuzzing, so
        # nothing is recorded and no replay runs to confirm one.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            calls: list[list[str]] = []

            def runner(command, cwd, timeout):
                calls.append(list(command))
                add_runs(cwd / ".zig-cache", 1)
                return Outcome(FAILED_ROUND, 0)

            result = fuzz_target(TARGET, root, root / "out", runner=runner, clock=lambda: 0)

            self.assertEqual(("failure", 0, None), (result["status"], result["rounds"], result["reproducer"]))
            self.assertEqual(1, len(calls))

    def test_stale_inputs_from_earlier_runs_are_removed_first(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            inputs = root / ".zig-cache" / "f"
            inputs.mkdir(parents=True)
            write_input_file(inputs / "in0", b"stale")
            (inputs / "crash").write_bytes(b"stale")
            corpus = inputs / "153f9ee4d2a0f02a"
            corpus.mkdir()

            fuzz_target(
                TARGET, root, root / "out", budget=0, runner=CountingRunner([Outcome(CLEAN_ROUND, 0)] * 2, [1, 4113]), clock=lambda: 0
            )

            self.assertEqual([corpus], list(inputs.iterdir()))

    def test_clears_and_recovers_inputs_in_the_zig_local_cache_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other:
            root = pathlib.Path(tmp)
            for folder, cache in ((other, pathlib.Path(other)), ("cache", root / "cache")):
                with self.subTest(folder=folder), mock.patch.dict(os.environ, {"ZIG_LOCAL_CACHE_DIR": folder}):
                    inputs = cache / "f"
                    inputs.mkdir(parents=True, exist_ok=True)
                    write_input_file(inputs / "in0", b"stale")
                    (inputs / "crash").write_bytes(b"stale")
                    # The default folder, which this build does not use, keeps its files.
                    decoy = root / ".zig-cache" / "f"
                    decoy.mkdir(parents=True, exist_ok=True)
                    write_input_file(decoy / "in0", b"decoy")
                    bad = b"\x4d\x00\x00\x00bad"
                    replay = FakeRunner([], bad_input=bad)
                    seen: list[bytes] = []

                    def runner(command, cwd, timeout, cache=cache, inputs=inputs, replay=replay, seen=seen):
                        if "--fuzz=1" in command:
                            seen.extend(sorted(path.name.encode() for path in inputs.iterdir()))
                            add_runs(cache, 1)
                            return Outcome(CLEAN_ROUND, 0)
                        if any(arg.startswith("--fuzz=") for arg in command):
                            write_input_file(inputs / "in0", bad)
                            return Outcome(FAILED_ROUND, 0)
                        return replay(command, cwd, timeout)

                    result = fuzz_target(TARGET, root, root / "out" / str(len(folder)), runner=runner, clock=lambda: 0)

                    # The stale inputs were gone before the build ran.
                    self.assertEqual([], seen)
                    self.assertEqual("failure", result["status"])
                    self.assertEqual(bad, (root / "out" / str(len(folder)) / result["reproducer"]).read_bytes())
                    self.assertEqual(["in0"], [path.name for path in decoy.iterdir()])


class ReportTests(unittest.TestCase):
    RESULT = {
        "target": "sse_framing",
        "test": TARGET.test,
        "status": "failure",
        "rounds": 2,
        "round_timeout_seconds": 600,
        "reproducer": "sse_framing-0123456789ab",
    }

    def test_body_explains_how_to_reproduce(self) -> None:
        body = issue_body(self.RESULT, "https://example.invalid/run/1", "abc123")

        self.assertIn("fails `provider framing", body)
        self.assertIn("tests/fuzz/corpus/sse_framing/", body)
        self.assertIn("zig build fuzz -Dfuzz-target=sse_framing", body)

    def test_comments_on_the_open_issue_with_the_same_title(self) -> None:
        calls: list[list[str]] = []

        def gh(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([
                    {"number": 7, "title": "Nightly fuzz failure: sse_framing_v2"},
                    {"number": 9, "title": "Nightly fuzz failure: sse_framing"},
                ])
            return ""

        action = report(self.RESULT, repo="vercel-labs/fx", run_url="u", commit="c", gh=gh)

        self.assertEqual("commented on #9", action)
        self.assertEqual(["issue", "comment", "9"], calls[-1][:3])

    def test_opens_an_issue_when_none_is_open(self) -> None:
        calls: list[list[str]] = []

        def gh(args, stdin):
            calls.append(list(args))
            return "[]" if args[:2] == ["issue", "list"] else ""

        action = report(self.RESULT, repo="vercel-labs/fx", run_url="u", commit="c", gh=gh)

        self.assertEqual("opened an issue", action)
        self.assertIn("Nightly fuzz failure: sse_framing", calls[-1])


class DebugFuzzCheckTests(unittest.TestCase):
    GOOD_DEBUG_ROUND = (
        CLEAN_ROUND
        + "Coverage: 0/25057 -> 904/25057 (3.61%)\n"
    )
    ZERO_COVERAGE_ROUND = (
        CLEAN_ROUND
        + "Coverage: 0/25057 -> 0/25057 (0.00%)\n"
    )
    MISSING_TEST_ROUND = "Build Summary: 1/1\n"

    def test_accepts_good_output_with_nonzero_coverage(self) -> None:
        calls: list[list[str]] = []

        def runner(command, cwd, timeout):
            calls.append(list(command))
            add_runs(cwd / ".zig-cache", 1000)
            return Outcome(self.GOOD_DEBUG_ROUND, 0)

        with tempfile.TemporaryDirectory() as tmp:
            status, outcome = check_debug_fuzz(TARGET, pathlib.Path(tmp), iterations=1000, runner=runner)

        self.assertEqual("ok", status)
        self.assertEqual(0, outcome.returncode)
        self.assertEqual(
            [["zig", "build", "fuzz", f"-Dfuzz-target={TARGET.name}", "--fuzz=1000", "--verbose"]],
            calls,
        )

    def test_a_debug_check_that_runs_out_of_time_while_it_compiles_is_a_build_error(self) -> None:
        # Only a run whose test started can hang on an input; one stopped in
        # the Debug compile could not build the target.
        for output, status in ((COMPILED, "build-error"), (STARTED_TEST, "hang")):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as tmp:
                status_seen, _ = check_debug_fuzz(
                    TARGET, pathlib.Path(tmp), iterations=1000, runner=lambda *_, output=output: Outcome(output, None)
                )
                self.assertEqual(status, status_seen)

    def test_reads_the_run_counts_from_the_zig_local_cache_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as other:
            root = pathlib.Path(tmp)
            # Set but empty, it names the root itself, as zig build reads it.
            for folder, cache in ((other, pathlib.Path(other)), ("cache", root / "cache"), ("", root)):
                with self.subTest(folder=folder), mock.patch.dict(os.environ, {"ZIG_LOCAL_CACHE_DIR": folder}):

                    def runner(command, cwd, timeout, cache=cache):
                        add_runs(cache, 1000)
                        return Outcome(self.GOOD_DEBUG_ROUND, 0)

                    status, _ = check_debug_fuzz(TARGET, root, iterations=1000, runner=runner)
                    self.assertEqual("ok", status)

    def test_rejects_failing_input_even_when_zig_exits_zero(self) -> None:
        outcome = Outcome(FAILED_ROUND + "Coverage: 0/25057 -> 904/25057 (3.61%)\n", 0)
        # Old workflow step only checked returncode == 0 and would pass here.
        self.assertEqual(0, outcome.returncode)

        with tempfile.TemporaryDirectory() as tmp:
            status, _ = check_debug_fuzz(TARGET, pathlib.Path(tmp), iterations=1000, runner=lambda *_: outcome)

        self.assertEqual("failure", status)

    def test_rejects_missing_fuzz_test_line_even_when_zig_exits_zero(self) -> None:
        outcome = Outcome(self.MISSING_TEST_ROUND, 0)
        # Old workflow step only checked returncode == 0 and would pass here.
        self.assertEqual(0, outcome.returncode)

        # The test ran, so only the report, which names no test, decides.
        def runner(command, cwd, timeout):
            add_runs(cwd / ".zig-cache", 1000)
            return outcome

        with tempfile.TemporaryDirectory() as tmp:
            status, _ = check_debug_fuzz(TARGET, pathlib.Path(tmp), iterations=1000, runner=runner)

        self.assertEqual("missing-test", status)

    def test_rejects_zero_or_missing_coverage_even_when_zig_exits_zero(self) -> None:
        for output in (self.ZERO_COVERAGE_ROUND, CLEAN_ROUND):
            outcome = Outcome(output, 0)
            # Old workflow step only checked returncode == 0 and would pass here.
            self.assertEqual(0, outcome.returncode)

            def runner(command, cwd, timeout):
                add_runs(cwd / ".zig-cache", 1000)
                return outcome

            with tempfile.TemporaryDirectory() as tmp:
                status, _ = check_debug_fuzz(TARGET, pathlib.Path(tmp), iterations=1000, runner=runner)

            self.assertEqual("zero-coverage", status)

    def test_rejects_non_positive_iterations(self) -> None:
        for bad in (0, -1, -5):
            with self.assertRaisesRegex(FuzzNightlyError, "iterations must be positive"):
                check_debug_fuzz(TARGET, fuzz_nightly.REPO_ROOT, iterations=bad)

    def test_has_nonzero_coverage_handles_single_zero_drop_and_suffixed_lines(self) -> None:
        self.assertTrue(has_nonzero_coverage("Coverage: 904/25057 (3.61%)\n"))
        self.assertFalse(has_nonzero_coverage("Coverage: 0/0 (0.00%)\n"))
        self.assertFalse(has_nonzero_coverage("Coverage: 1/0 (0.00%)\n"))
        self.assertFalse(has_nonzero_coverage("Coverage: 904/25057 -> 0/25057 (0.00%)\n"))
        self.assertFalse(has_nonzero_coverage("Coverage: 944/25158foo\n"))

    def test_main_check_returns_cli_exit_codes_and_forwards_output(self) -> None:
        url_target = fuzz_nightly.find_target(load_targets(), "url_policy")
        seen_commands: list[list[str]] = []

        def ok_runner(command, cwd, timeout):
            seen_commands.append(list(command))
            return Outcome(
                f'Fuzz test: "{url_target.test}"\nCoverage: 0/25158 -> 944/25158 (3.75%)',
                0,
            )

        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(fuzz_nightly, "run_process", side_effect=ok_runner),
            # The run counts before and after the run: the test ran.
            mock.patch.object(fuzz_nightly, "run_counts", side_effect=[{}, {"153f9ee4d2a0f02a": 1000}]),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            rc_ok = main(["check", "--target", "url_policy"])

        self.assertEqual(0, rc_ok)
        self.assertEqual(
            [[
                "zig",
                "build",
                "fuzz",
                "-Dfuzz-target=url_policy",
                f"--fuzz={DEFAULT_CHECK_ITERATIONS}",
                "--verbose",
            ]],
            seen_commands,
        )
        self.assertTrue(stdout.getvalue().endswith("Coverage: 0/25158 -> 944/25158 (3.75%)\n"))
        self.assertEqual("", stderr.getvalue())

        stdout = io.StringIO()
        stderr = io.StringIO()
        with (
            mock.patch.object(
                fuzz_nightly,
                "run_process",
                return_value=Outcome("Build Summary: 1/1\n", 0),
            ),
            # No run counts change, so the check reads none from this checkout.
            mock.patch.object(fuzz_nightly, "run_counts", return_value={}),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            rc_fail = main(["check", "--target", "url_policy", "--iterations", "10"])

        self.assertEqual(1, rc_fail)
        self.assertEqual("Build Summary: 1/1\n", stdout.getvalue())
        self.assertIn("error: Debug fuzz check failed (missing-test) for url_policy", stderr.getvalue())

        for bad_argv in (
            ["check", "--target", "url_policy", "--iterations", "0"],
            ["check", "--target", "no_such_target"],
        ):
            stdout = io.StringIO()
            stderr = io.StringIO()
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                rc_usage = main(bad_argv)
            self.assertEqual(2, rc_usage)
            self.assertEqual("", stdout.getvalue())
            self.assertIn("error:", stderr.getvalue())


class ToolStartTests(unittest.TestCase):
    """A tool that cannot start fails the run with FuzzNightlyError, which
    main turns into exit 2, never an OSError traceback."""

    def test_a_fuzzer_command_that_cannot_start_fails_with_the_reason(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tool = pathlib.Path(tmp) / "tool"
            tool.write_text("#!/no/such/interpreter/for/tool\n")
            tool.chmod(0o755)
            with self.assertRaises(FuzzNightlyError) as raised:
                fuzz_nightly.run_process([str(tool)], pathlib.Path(tmp), 5)
        self.assertIn(f"cannot run {tool}: ", str(raised.exception))

    def test_a_fuzzer_command_runs_without_color_even_under_clicolor_force(self) -> None:
        # Zig reads NO_COLOR before CLICOLOR_FORCE, so its commands print
        # without the escapes that would hide them from `_test_started`.
        with tempfile.TemporaryDirectory() as tmp:
            tool = pathlib.Path(tmp) / "tool"
            tool.write_text('#!/bin/sh\nprintf "NO_COLOR=%s CLICOLOR_FORCE=%s" "$NO_COLOR" "$CLICOLOR_FORCE"\n')
            tool.chmod(0o755)
            with mock.patch.dict(os.environ, {"CLICOLOR_FORCE": "1"}):
                outcome = fuzz_nightly.run_process([str(tool)], pathlib.Path(tmp), 5)
        self.assertEqual(("NO_COLOR=1 CLICOLOR_FORCE=1", 0), (outcome.output, outcome.returncode))

    def test_a_gh_that_cannot_start_fails_with_the_reason(self) -> None:
        with mock.patch.object(fuzz_nightly.child_process, "run", side_effect=PermissionError(13, "Permission denied")):
            with self.assertRaises(FuzzNightlyError) as raised:
                fuzz_nightly.run_gh(["issue", "list"], None)
        self.assertEqual("cannot run gh issue: Permission denied", str(raised.exception))


class ReportWithoutResultTests(unittest.TestCase):
    """The Fuzz workflow's "Report failure" step runs after any failed run,
    also one that stopped before it wrote result.json."""

    def test_a_run_that_wrote_no_result_is_reported_as_failed_before_fuzzing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result = fuzz_nightly.read_result(pathlib.Path(tmp), "sse_framing")
        body = issue_body(result, "https://example.invalid/run/1", "abc123")
        self.assertIn("failed before it started fuzzing", body)
        calls: list[list[str]] = []

        def gh(args, stdin):
            calls.append(list(args))
            return "[]" if args[:2] == ["issue", "list"] else ""

        report(result, repo="vercel-labs/fx", run_url="u", commit="c", gh=gh)
        self.assertEqual(["issue", "create"], calls[-1][:2])

    def test_a_gh_that_fails_gives_its_status_and_reason(self) -> None:
        failed = subprocess.CalledProcessError(1, ["gh", "issue", "list"], output="", stderr="HTTP 401: Bad credentials\n")
        with mock.patch.object(fuzz_nightly.child_process, "run", side_effect=failed):
            with self.assertRaises(FuzzNightlyError) as raised:
                fuzz_nightly.run_gh(["issue", "list"], None)
        self.assertEqual("gh issue failed with status 1: HTTP 401: Bad credentials", str(raised.exception))

    def test_a_gh_that_fails_without_a_reason_gives_its_status_alone(self) -> None:
        failed = subprocess.CalledProcessError(1, ["gh", "issue", "list"], output="", stderr=" \n")
        with mock.patch.object(fuzz_nightly.child_process, "run", side_effect=failed):
            with self.assertRaises(FuzzNightlyError) as raised:
                fuzz_nightly.run_gh(["issue", "list"], None)
        self.assertEqual("gh issue failed with status 1", str(raised.exception))


def opened_issue(result: dict) -> tuple[str, list[list[str]]]:
    """What `report` does with `result` when no issue is open: its action and
    the gh calls it made."""
    calls: list[list[str]] = []

    def gh(args, stdin):
        calls.append(list(args))
        return "[]" if args[:2] == ["issue", "list"] else ""

    return report(result, repo="vercel-labs/fx", run_url="u", commit="c", gh=gh), calls


class SetupBodyTests(unittest.TestCase):
    def test_a_run_that_wrote_no_result_points_at_the_workflow_log(self) -> None:
        # Such a run stopped before it wrote fuzz.log.
        with tempfile.TemporaryDirectory() as tmp:
            result = fuzz_nightly.read_result(pathlib.Path(tmp), "sse_framing")
        body = issue_body(result, "https://example.invalid/run/1", "abc123")
        self.assertNotIn("`fuzz.log` in the artifact", body)
        self.assertTrue(body.endswith("the workflow run's log has the output.\n"), body)


class UnreadableResultTests(unittest.TestCase):
    """A result.json that `issue_body` cannot read is reported as a run that
    did not start, as a missing one is, never a traceback that opens no issue."""

    def test_an_unreadable_result_opens_an_issue_that_says_so(self) -> None:
        cases = {
            "not JSON": b'{"target": "sse_framing", "sta',
            "not UTF-8": b'{"target": "\xff"}',
            "not an object": b'["sse_framing"]',
            "no target": json.dumps({"test": "t", "status": "failure", "rounds": 1}).encode(),
            "rounds as text": json.dumps({"target": "sse_framing", "test": "t", "status": "failure", "rounds": "1"}).encode(),
            "timeout as text": json.dumps(
                {"target": "sse_framing", "test": "t", "status": "hang", "rounds": 1, "round_timeout_seconds": "600"}
            ).encode(),
            "timeout NaN": b'{"target": "sse_framing", "test": "t", "status": "hang", "rounds": 1, "round_timeout_seconds": NaN}',
            "timeout Infinity": b'{"target": "sse_framing", "test": "t", "status": "hang", "rounds": 1, "round_timeout_seconds": Infinity}',
            "reproducer as a number": json.dumps(
                {"target": "sse_framing", "test": "t", "status": "failure", "rounds": 1, "reproducer": 5}
            ).encode(),
            # JSON's true and false load as bool,
            # which isinstance counts as int.
            "rounds as true": json.dumps({"target": "sse_framing", "test": "t", "status": "failure", "rounds": True}).encode(),
            "timeout as false": json.dumps(
                {"target": "sse_framing", "test": "t", "status": "hang", "rounds": 1, "round_timeout_seconds": False}
            ).encode(),
        }
        for case, data in cases.items():
            with self.subTest(case), tempfile.TemporaryDirectory() as tmp:
                (pathlib.Path(tmp) / "result.json").write_bytes(data)
                result = fuzz_nightly.read_result(pathlib.Path(tmp), "sse_framing")
                self.assertEqual(("sse_framing", "setup"), (result["target"], result["status"]))
                body = issue_body(result, "https://example.invalid/run/1", "abc123")
                self.assertIn("Nightly fuzzing of `sse_framing` failed before it started fuzzing.", body)
                self.assertIn("`result.json` in the artifact could not be read", body)
                action, calls = opened_issue(result)
                self.assertEqual("opened an issue", action)
                self.assertEqual(["issue", "create"], calls[-1][:2])

    def test_a_result_that_cannot_be_read_from_disk_opens_an_issue_that_says_so(self) -> None:
        # An OSError from the read, such as a permission error, does not end
        # the report with a traceback.
        with tempfile.TemporaryDirectory() as tmp:
            (pathlib.Path(tmp) / "result.json").write_text("{}")
            denied = PermissionError(13, "Permission denied")
            with mock.patch.object(pathlib.Path, "read_bytes", side_effect=denied):
                result = fuzz_nightly.read_result(pathlib.Path(tmp), "sse_framing")
        self.assertEqual(("sse_framing", "setup", True), (result["target"], result["status"], result.get("unreadable")))

    def test_a_missing_result_does_not_say_it_could_not_be_read(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result = fuzz_nightly.read_result(pathlib.Path(tmp), "sse_framing")
        self.assertNotIn("could not be read", issue_body(result, "u", "c"))


class StatusBodyTests(unittest.TestCase):
    """Each status `run` and `check` give has its own words in the issue."""

    RESULT = {"target": "url_policy", "test": "url policy fuzz", "rounds": 0, "round_timeout_seconds": 600, "reproducer": None}

    def test_zero_coverage_says_the_fuzzer_had_no_coverage(self) -> None:
        body = issue_body({**self.RESULT, "status": "zero-coverage"}, "u", "c")
        self.assertIn("Nightly fuzzing of `url_policy` ran `url policy fuzz` with no coverage, so the fuzzer had nothing to guide its search.", body)
        self.assertNotIn("failed before it started fuzzing", body)

    def test_a_build_hang_points_at_the_saved_inputs(self) -> None:
        body = issue_body({**self.RESULT, "status": "hang"}, "u", "c")
        self.assertIn(
            "Nightly fuzzing of `url_policy` found that a saved input hangs `url policy fuzz`: "
            "the build's replay of the saved inputs ran past its time limit.",
            body,
        )
        self.assertIn("one of the files in `tests/fuzz/corpus/url_policy/` or one of the test's own seeds", body)
        self.assertIn("zig build fuzz -Dfuzz-target=url_policy", body)
        self.assertIn("`fuzz.log` in the artifact has the output", body)
        self.assertNotIn("a round ran past", body)
        self.assertNotIn("none of the recovered inputs", body)

    def test_a_hang_in_a_round_reads_as_a_round_hang(self) -> None:
        body = issue_body({**self.RESULT, "status": "hang", "rounds": 3}, "u", "c")
        self.assertIn("a round ran past 600 seconds", body)

    def test_a_run_that_passed_touches_no_issue(self) -> None:
        action, calls = opened_issue({**self.RESULT, "status": "ok"})
        self.assertEqual(("nothing to report: the run passed", []), (action, calls))


class WorkflowPathTests(unittest.TestCase):
    """A change to a script that fuzz_nightly.py imports, directly or through
    another, starts both fuzz workflows on a pull request."""

    def test_each_fuzz_workflow_starts_for_every_helper_fuzz_nightly_imports(self) -> None:
        from scripts import select_checks
        repo_root = pathlib.Path(__file__).resolve().parents[2]
        helpers = imported_helpers("scripts/fuzz_nightly.py")
        self.assertIn("scripts/zig_verbose.py", helpers)
        groups = select_checks.read_groups_dir(repo_root / "scripts" / "ci_checks")
        for helper in helpers:
            with self.subTest(helper=helper):
                if any(helper == p or helper.startswith(p) for p in select_checks.EVERYTHING):
                    continue
                chosen = select_checks.select_groups([helper], groups, own_files={}, labels=set(), coverage=None)
                self.assertIn("fuzz", chosen)
                self.assertIn("fuzz-debug-search", chosen)

    def test_each_fuzz_workflow_starts_for_every_script_it_runs(self) -> None:
        for workflow in ("pr.yml", "nightly.yml"):
            with self.subTest(workflow=workflow):
                runs = scripts_run_by(workflow)
                self.assertIn("scripts/fuzz_nightly.py", runs)

    def test_every_registered_fuzz_target_has_a_ci_check_group(self) -> None:
        from scripts import select_checks
        from scripts.tests.test_select_checks import EXCLUDED_FUZZ_TARGETS, fuzz_target_coverage_problems

        repo_root = pathlib.Path(__file__).resolve().parents[2]
        groups = select_checks.read_groups_dir(repo_root / "scripts" / "ci_checks")
        fuzz_groups = {group.name.removeprefix("fuzz:") for group in groups if group.name.startswith("fuzz:")}
        registered = {target.name for target in load_targets()}
        self.assertEqual([], fuzz_target_coverage_problems(registered, fuzz_groups, EXCLUDED_FUZZ_TARGETS))

    def test_fuzz_jobs_run_in_pr_and_nightly_without_reusable_fuzz_targets(self) -> None:
        workflows = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"
        self.assertEqual(set(), workflows_called_by("pr.yml"))
        self.assertIn("python3 -m scripts.fuzz_nightly", (workflows / "pr.yml").read_text(encoding="utf-8"))
        self.assertIn("python3 -m scripts.fuzz_nightly", (workflows / "nightly.yml").read_text(encoding="utf-8"))

    def test_a_workflow_runs_the_scripts_of_each_workflow_it_calls(self) -> None:
        files = {
            "caller.yml": "on:\n  pull_request:\njobs:\n  a:\n    uses: ./.github/workflows/middle.yml # one group\n",
            "middle.yml": "on:\n  workflow_call:\njobs:\n  b:\n    uses: ./.github/workflows/called.yml\n",
            "called.yml": "on:\n  workflow_call:\njobs:\n  c:\n    runs-on: x\n    steps:\n      - run: python3 scripts/fuzz_nightly.py\n",
        }
        with tempfile.TemporaryDirectory() as folder:
            for name, text in files.items():
                pathlib.Path(folder, name).write_text(text, encoding="utf-8")
            with mock.patch("scripts.tests.imported_helpers.WORKFLOWS", pathlib.Path(folder)):
                self.assertEqual({"middle.yml", "called.yml"}, workflows_called_by("caller.yml"))
                self.assertEqual({"scripts/fuzz_nightly.py"}, scripts_run_by("caller.yml"))
                self.assertEqual(set(), workflows_called_by("called.yml"))

    def read_written(self, reader, text: str):
        with tempfile.TemporaryDirectory() as folder:
            pathlib.Path(folder, "w.yml").write_text(text, encoding="utf-8")
            with mock.patch("scripts.tests.imported_helpers.WORKFLOWS", pathlib.Path(folder)):
                return reader("w.yml")

    def test_the_workflow_readers_read_only_whole_header_lines(self) -> None:
        # These read whole header lines, so a comment after `pull_request:`,
        # `paths:`, or `jobs:`, or a comment line in the list, passes, as
        # GitHub reads it. A header that
        # YAML does not read as one, such as `pull_request:#pr`, still raises.
        job = "  fuzz:\n    runs-on: x\n    steps:\n      - run: python3 scripts/fuzz_nightly.py\n"
        commented = "on: # pr\n  pull_request: # pr\n    paths: # pr\n      - a # first\n      # - b\n      - \"c\"\n  workflow_dispatch:\n"
        self.assertEqual(["a", "c"], self.read_written(pull_request_paths, f"{commented}jobs:\n{job}"))
        for bad in ("on:\n  pull_request:#pr\n    paths:\n      - a\n", "on:\n  pull_request:\n    paths:\n      - a#pr more\n"):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                self.read_written(pull_request_paths, f"{bad}jobs:\n{job}")
        # A tab after the indent fails the read, so the list's entry never
        # drops out unseen.
        for line in ("    \t- b", "      \t- b"):
            with self.subTest(line=line), self.assertRaisesRegex(AssertionError, "a tab in the indent"):
                self.read_written(pull_request_paths, f"on:\n  pull_request:\n    paths:\n      - a\n{line}\njobs:\n{job}")
        self.assertEqual({"scripts/fuzz_nightly.py"}, self.read_written(scripts_run_by, f"on:\n  pull_request:\njobs: # every job\n{job}"))
        with self.assertRaisesRegex(AssertionError, "no top-level 'jobs'"):
            self.read_written(scripts_run_by, f"on:\n  pull_request:\njobs:#every job\n{job}")


if __name__ == "__main__":
    unittest.main()
