from __future__ import annotations

import contextlib
import unittest
import unittest.mock
import hashlib
import json
import os
import shlex
import subprocess
import tempfile
import time

import pathlib
import dataclasses
import re

from scripts import child_process
from scripts.pgso.corpus import CONTROL_FAILED, CONTROL_PASSED, ControlCheck, Corpus, CorpusResult, CorpusRunError, Scenario, ScenarioResult, run_behavior_corpus
from scripts.pgso import linux, macos
from scripts.pgso import distributed
from scripts.pgso.corpus import load_corpus
from scripts.pgso.distributed import (
    DEFAULT_CORPUS,
    DEFAULT_WEIGHTS,
    REPO_ROOT,
    SHARD_COUNTS,
    SHARD_PHASES,
    _load_documents,
    aggregate_measurement_shards,
    aggregate_scenario_shards,
    collect_startup_profiles,
    load_shard_weights,
    matrix_payload,
    measurement_names,
    plan_shards,
    require_exact_weights,
    run_measurement_shard,
    run_plan,
    run_shard_scenarios,
    scenario_time_limit,
    select_corpus,
    shard_startup_scenarios,
    validate_seed_identity,
)
from scripts.pgso.model import BuildIdentity, PgsoError
from scripts.pgso.runner import CommandFailed, PipelineCancelled
from scripts.pgso.pipeline import GENERATION_FLAGS
from scripts.tests.sigterm import default_sigterm
from scripts.tests.workflow_text import has_line, run_script, step_end, step_index, step_or_empty, step_start, workflow_job, workflow_step


class RetriedArtifactTests(unittest.TestCase):
    def test_newest_attempt_replaces_old_failure_without_deleting_it(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            old = root / "pgso-heavy-sha-ui-attempt-9" / "manifest.json"
            new = root / "pgso-heavy-sha-ui-attempt-10" / "manifest.json"
            old.parent.mkdir()
            new.parent.mkdir()
            old.write_text('{"status":"failed"}')
            new.write_text('{"status":"passed"}')
            self.assertEqual(_load_documents(root), ({"status": "passed"},))
            self.assertEqual(old.read_text(), '{"status":"failed"}')

    def test_latest_failed_attempt_does_not_fall_back_to_old_success(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            for attempt, status in ((2, "passed"), (3, "failed")):
                directory = root / f"pgso-heavy-sha-ui-attempt-{attempt}"
                directory.mkdir()
                (directory / "manifest.json").write_text(json.dumps({"status": status}))
            self.assertEqual(_load_documents(root), ({"status": "failed"},))

    def test_retry_selection_is_independent_for_each_shard(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            for shard, attempt in (("one", 1), ("one", 2), ("two", 1)):
                directory = root / f"pgso-training-sha-{shard}-attempt-{attempt}"
                directory.mkdir()
                (directory / "manifest.json").write_text(json.dumps({"shard": shard, "attempt": attempt}))
            self.assertEqual(_load_documents(root), (
                {"shard": "one", "attempt": 2},
                {"shard": "two", "attempt": 1},
            ))

    def test_missing_latest_manifest_is_not_replaced_by_old_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            old = root / "pgso-heavy-sha-ui-attempt-1"
            old.mkdir()
            (old / "manifest.json").write_text('{"status":"passed"}')
            (root / "pgso-heavy-sha-ui-attempt-2").mkdir()
            with self.assertRaises(PgsoError):
                _load_documents(root)

    def test_malformed_latest_manifest_fails(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            for attempt, content in ((1, '{"status":"passed"}'), (2, "broken")):
                directory = root / f"pgso-heavy-sha-ui-attempt-{attempt}"
                directory.mkdir()
                (directory / "manifest.json").write_text(content)
            with self.assertRaises(PgsoError):
                _load_documents(root)

    def test_malformed_superseded_manifest_is_not_loaded(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            for attempt, content in ((1, "broken"), (2, '{"status":"passed"}')):
                directory = root / f"pgso-heavy-sha-ui-attempt-{attempt}"
                directory.mkdir()
                (directory / "manifest.json").write_text(content)
            self.assertEqual(_load_documents(root), ({"status": "passed"},))

    def test_unsuffixed_local_layout_keeps_recursive_loading(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            (root / "local" / "nested").mkdir(parents=True)
            (root / "logs").mkdir()
            (root / "local" / "nested" / "manifest.json").write_text('{"status":"passed"}')
            self.assertEqual(_load_documents(root), ({"status": "passed"},))

    def test_invalid_or_ambiguous_attempts_fail(self) -> None:
        for names in (("shard-attempt-0",), ("shard-attempt-1", "shard-attempt-01")):
            with self.subTest(names=names), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                for name in names:
                    directory = root / name
                    directory.mkdir()
                    (directory / "manifest.json").write_text('{"status":"passed"}')
                with self.assertRaises(PgsoError):
                    _load_documents(root)

    def test_latest_versioned_directory_link_is_not_followed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary) / "shards"
            root.mkdir()
            outside = pathlib.Path(temporary) / "outside"
            outside.mkdir()
            (outside / "manifest.json").write_text('{"status":"passed"}')
            (root / "pgso-heavy-sha-ui-attempt-2").symlink_to(outside, target_is_directory=True)
            with self.assertRaises(PgsoError):
                _load_documents(root)


def scenario(name: str, timeout_seconds: float) -> Scenario:
    return Scenario(
        name=name,
        argv=("{binary}", "help"),
        cwd=".",
        env_set=(),
        env_unset=(),
        timeout_seconds=timeout_seconds,
        requires_tmux=False,
        allow_keychain=False,
        test_file=None,
    )


def _job(workflow: str, job: str) -> str:
    """The text of job `job`, read only inside the `jobs:` block and up to
    the next job header, so a comment at the job header's indent does not cut
    it short before a line a check looks for."""
    return workflow_job(workflow, job)


# An upload step's `uses:` line, of a named step or an unnamed one.
UPLOAD_USES = re.compile(r"(?m)^(?:      - |        )uses: actions/upload-artifact@")


def upload_steps(job: str) -> list[str]:
    """The text of each of the job's upload steps, from its whole `uses:` line
    to the step's end, the job's last line too when it has no newline. A
    comment or a deeper copy of the line is not a step."""
    steps = []
    for found in UPLOAD_USES.finditer(job):
        line_end = job.find("\n", found.start())
        body = len(job) if line_end == -1 else line_end + 1
        steps.append(job[found.start() : step_end(job, body)])
    return steps


def first_upload_step(job: str) -> str:
    """The text of the job's first upload step, from its whole `uses:` line
    to the step's end. A step that no longer uploads raises instead of
    reading its `with:` block as an upload's."""
    steps = upload_steps(job)
    if not steps:
        raise ValueError("no upload-artifact step")
    return steps[0]


ATTEMPT_NAME = re.compile(r"(?m)^          name: .+-attempt-\$\{\{ github\.run_attempt \}\}$")


def upload_attempt_problems(job: str) -> list[str]:
    """Every upload step of `job` that could overwrite another run attempt's
    artifact: one whose name does not end in the run attempt, or that does not
    set `overwrite: true` as a whole line at its `with:` key indent. A job
    with no upload step is a problem too."""
    steps = upload_steps(job)
    if not steps:
        return ["no upload-artifact step"]
    found = []
    for index, step in enumerate(steps, 1):
        if ATTEMPT_NAME.search(step) is None:
            found.append(f"upload {index}: the name does not end in the run attempt")
        if not has_line(step, "overwrite: true", "          "):
            found.append(f"upload {index}: no overwrite: true")
    return found


COLLECT_STEP = "      - name: Collect fx crash reports\n"
# The pgso-macos-arm64.yml jobs that run fx, each with its evidence folder and
# the step that uploads it.
CRASH_REPORT_JOBS = (
    ("train", "fx-pgso-training-${{ matrix.id }}", "      - name: Upload training evidence\n"),
    ("differential", "fx-pgso-differential", "      - name: Upload differential evidence\n"),
)
UPLOAD_ARTIFACT = re.compile(r"(?m)^        uses: actions/upload-artifact@")


def crash_report_problems(workflow: str) -> list[str]:
    """Every way pgso-macos-arm64.yml, whose text is `workflow`, could lose
    the crash reports macOS wrote in a job that runs fx: no step that collects
    them into the job's evidence folder, a collection after the upload, or an
    upload that leaves the folder out."""
    found = []
    for job, output, upload_line in CRASH_REPORT_JOBS:
        job_text = workflow_job(workflow, job)
        folder = f"{output}/crash-reports"
        collect = step_or_empty(job_text, COLLECT_STEP)
        upload = step_or_empty(job_text, upload_line)
        upload_start = step_start(job_text, upload_line)
        if not collect.startswith(f'        if: always()\n        run: scripts/pgso/collect-crash-reports.sh "$RUNNER_TEMP/{folder}"\n'):
            found.append(f"{job}: no step collects the crash reports into {folder}")
        elif upload_start != -1 and upload_start < step_start(job_text, COLLECT_STEP):
            found.append(f"{job}: the crash reports are collected after the upload")
        if UPLOAD_ARTIFACT.search(upload) is None or not has_line(upload, f"${{{{ runner.temp }}}}/{folder}", "            "):
            found.append(f"{job}: the upload leaves out {folder}")
    return found


# A composite action's step ends at the next line with content at its step
# indent of four spaces or less: the next step, its comment, or a later key.
ACTION_STEP_END = re.compile(r"(?m)^ {0,4}\S")


def action_step_script(action: str, step_id: str) -> str:
    """The script of the composite action step whose whole line is
    `id: step_id` at its key indent. A deeper copy or a comment of the line
    is not the step, and a step with no `run: |` raises instead of reading
    the next step's script."""
    id_line = f"      id: {step_id}\n"
    start = step_index(action, id_line) + len(id_line)
    end = ACTION_STEP_END.search(action, start)
    return run_script(action[start : len(action) if end is None else end.start()], "      ")


class WorkflowContractTests(unittest.TestCase):
    workflows = pathlib.Path(__file__).resolve().parents[3] / ".github/workflows"

    def test_producer_uploads_scope_overwrite_to_the_run_attempt(self) -> None:
        jobs = ("benchmark-seed", "seed", "train", "candidate", "benchmark-relink", "differential", "measure", "aggregate")
        for name, extra in (
            ("pgso-macos-arm64.yml", ("unit-tests",)),
            ("pgso-linux-arm64.yml", ("unit-tests",)),
            ("pgso-linux-x86_64.yml", ("unit-tests",)),
        ):
            workflow = (self.workflows / name).read_text()
            for job in (*jobs, *extra):
                with self.subTest(workflow=name, job=job):
                    self.assertEqual([], upload_attempt_problems(_job(workflow, job)))

    def test_training_shards_upload_startup_profiles_on_all_platforms(self) -> None:
        for name in ("pgso-macos-arm64.yml", "pgso-linux-arm64.yml", "pgso-linux-x86_64.yml"):
            workflow = (self.workflows / name).read_text()
            upload = first_upload_step(_job(workflow, "train"))
            with self.subTest(workflow=name):
                self.assertIn(
                    "${{ runner.temp }}/fx-pgso-training-${{ matrix.id }}/profiles/startup\n",
                    upload,
                )

    def test_linux_artifacts_never_meet_another_platforms_artifacts(self) -> None:
        # The release runs every PGSO workflow in one run, where artifact
        # names and download patterns are shared.
        for name, prefix in (
            ("pgso-linux-arm64.yml", "pgso-linux-arm64-"),
            ("pgso-linux-x86_64.yml", "pgso-linux-x86_64-"),
        ):
            workflow = (self.workflows / name).read_text()
            names = re.findall(r"(?m)^          (?:name|pattern): (\S+)", workflow)
            with self.subTest(workflow=name):
                self.assertGreaterEqual(len(names), 12)
                for artifact in names:
                    self.assertTrue(artifact.startswith(prefix), artifact)

    def test_linux_unit_tests_are_sharded_seven_ways_with_parallel_driver_tests(self) -> None:
        for name, prefix in (
            ("pgso-linux-arm64.yml", "pgso-linux-arm64-"),
            ("pgso-linux-x86_64.yml", "pgso-linux-x86_64-"),
        ):
            workflow = (self.workflows / name).read_text()
            driver_job = _job(workflow, "driver-tests")
            unit_job = _job(workflow, "unit-tests")
            aggregate = _job(workflow, "aggregate")
            with self.subTest(workflow=name):
                self.assertIn("python3 -m unittest discover -s scripts/pgso/tests -v", driver_job)
                self.assertIn("FX_PGSO_LLVM_BIN: ${{ steps.setup.outputs.llvm-bin }}", driver_job)
                self.assertNotIn("unittest discover", unit_job)
                self.assertIn("shard: [1, 2, 3, 4, 5, 6, 7]\n", unit_job)
                self.assertIn("fail-fast: false\n", unit_job)
                self.assertIn('PGSO_BUILD_WORKERS: "2"\n', unit_job)
                self.assertIn("python3 -m scripts.unit_test_shards imports > src/unit_test_files.zig\n", unit_job)
                self.assertIn('--shard "${{ matrix.shard }}/7"', unit_job)
                self.assertIn(
                    f"name: {prefix}unit-tests-${{{{ github.sha }}}}-shard-${{{{ matrix.shard }}}}-attempt-${{{{ github.run_attempt }}}}",
                    unit_job,
                )
                self.assertIn("needs: [driver-tests, unit-tests, candidate, benchmark-relink, differential, measure]", aggregate)

    def test_macos_driver_tests_run_beside_seed_and_gate_aggregate(self) -> None:
        setup_action = (REPO_ROOT / ".github/actions/setup-pgso/action.yml").read_text()
        self.assertIn("  tmux:\n", setup_action)
        self.assertIn("runner.os == 'macOS' && inputs.tmux == 'true'", setup_action)
        self.assertIn("brew install tmux", setup_action)

        workflow = (self.workflows / "pgso-macos-arm64.yml").read_text()
        driver_tests = _job(workflow, "driver-tests")
        seed = _job(workflow, "seed")
        aggregate = _job(workflow, "aggregate")

        self.assertIsNone(re.search(r"^\s+needs:", driver_tests, re.MULTILINE))
        self.assertNotIn("unittest discover", seed)
        setup_step = workflow_step(driver_tests, "      - name: Setup pinned tools\n")
        self.assertIn('llvm: "true"', setup_step)
        self.assertIn('tmux: "true"', setup_step)
        test_step = workflow_step(driver_tests, "      - name: Test the PGSO driver\n")
        self.assertIn("python3 -m unittest discover -s scripts/pgso/tests -v", test_step)
        self.assertIn("FX_PGSO_LLVM_BIN: ${{ steps.setup.outputs.llvm-bin }}", test_step)
        self.assertIn("needs: [driver-tests, unit-tests, candidate, benchmark-relink, differential, measure]", aggregate)

        release_draft = (REPO_ROOT / ".github/release-draft/release.yml").read_text()
        draft_driver_tests = _job(release_draft, "pgso-macos-arm64-driver-tests")
        draft_seed = _job(release_draft, "pgso-macos-arm64-seed")
        draft_aggregate = _job(release_draft, "pgso-macos-arm64-aggregate")
        self.assertIn("    needs: check-version\n", draft_driver_tests)
        self.assertNotIn("pgso-macos-arm64-seed", draft_driver_tests)
        self.assertNotIn("unittest discover", draft_seed)
        draft_setup = workflow_step(draft_driver_tests, "      - name: Setup pinned tools\n")
        self.assertIn('llvm: "true"', draft_setup)
        self.assertIn('tmux: "true"', draft_setup)
        draft_test_step = workflow_step(draft_driver_tests, "      - name: Test the PGSO driver\n")
        self.assertIn("python3 -m unittest discover -s scripts/pgso/tests -v", draft_test_step)
        self.assertIn("FX_PGSO_LLVM_BIN: ${{ steps.setup.outputs.llvm-bin }}", draft_test_step)
        self.assertIn(
            "needs: [pgso-macos-arm64-driver-tests, pgso-macos-arm64-unit-tests, pgso-macos-arm64-candidate, pgso-macos-arm64-benchmark-relink, pgso-macos-arm64-differential, pgso-macos-arm64-measure]",
            draft_aggregate,
        )

    def test_workflows_enable_parallel_build_workers_where_runner_memory_allows(self) -> None:
        for name in ("pgso-linux-arm64.yml", "pgso-linux-x86_64.yml"):
            workflow = (self.workflows / name).read_text()
            with self.subTest(workflow=name):
                seed_step = workflow_step(_job(workflow, "seed"), "      - name: Build immutable seed artifacts\n")
                cand_step = workflow_step(_job(workflow, "candidate"), "      - name: Build the one production candidate\n")
                self.assertIn('PGSO_BUILD_WORKERS: "2"', seed_step)
                self.assertIn('PGSO_BUILD_WORKERS: "2"', cand_step)

        macos = (self.workflows / "pgso-macos-arm64.yml").read_text()
        self.assertNotIn('PGSO_BUILD_WORKERS: "2"', _job(macos, "seed"))
        macos_cand_step = workflow_step(_job(macos, "candidate"), "      - name: Build the one production candidate\n")
        self.assertIn('PGSO_BUILD_WORKERS: "2"', macos_cand_step)

        release_draft = (REPO_ROOT / ".github/release-draft/release.yml").read_text()
        for prefix in ("pgso-linux-arm64", "pgso-linux-x86_64"):
            with self.subTest(release_draft=prefix):
                seed_step = workflow_step(_job(release_draft, f"{prefix}-seed"), "      - name: Build immutable seed artifacts\n")
                cand_step = workflow_step(_job(release_draft, f"{prefix}-candidate"), "      - name: Build the one production candidate\n")
                self.assertIn('PGSO_BUILD_WORKERS: "2"', seed_step)
                self.assertIn('PGSO_BUILD_WORKERS: "2"', cand_step)

        self.assertNotIn('PGSO_BUILD_WORKERS: "2"', _job(release_draft, "pgso-macos-arm64-seed"))
        draft_macos_cand = workflow_step(
            _job(release_draft, "pgso-macos-arm64-candidate"),
            "      - name: Build the one production candidate\n",
        )
        self.assertIn('PGSO_BUILD_WORKERS: "2"', draft_macos_cand)

    def test_benchmarks_seed_beside_seed_and_relink_off_candidate_on_all_workflows(self) -> None:
        release_draft = (self.workflows.parent / "release-draft" / "release.yml").read_text()
        for name, prefix, target_prefix, extra_agg in (
            ("pgso-linux-arm64.yml", "pgso-linux-arm64-", "", "driver-tests, unit-tests"),
            ("pgso-linux-x86_64.yml", "pgso-linux-x86_64-", "", "driver-tests, unit-tests"),
            ("pgso-macos-arm64.yml", "pgso-", "", "driver-tests, unit-tests"),
        ):
            workflow = (self.workflows / name).read_text()
            with self.subTest(workflow=name):
                bench_seed = _job(workflow, "benchmark-seed")
                bench_relink = _job(workflow, "benchmark-relink")
                cand = _job(workflow, "candidate")
                differential = _job(workflow, "differential")
                measure = _job(workflow, "measure")
                aggregate = _job(workflow, "aggregate")

                self.assertNotIn("needs:", bench_seed)
                self.assertIn("benchmark: [file_index, ui_activity, approval_review]", bench_seed)
                self.assertIn("scripts.pgso.distributed benchmark-seed", bench_seed)
                self.assertEqual([], upload_attempt_problems(bench_seed))
                self.assertIn(
                    f"name: {prefix}benchmark-seed-${{{{ github.sha }}}}-${{{{ matrix.benchmark }}}}-attempt-${{{{ github.run_attempt }}}}",
                    bench_seed,
                )

                self.assertIn("needs: [seed, train, benchmark-seed]", cand)
                self.assertIn(f"pattern: {prefix}benchmark-seed-${{{{ github.sha }}}}-*", cand)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-seeds"', cand)
                self.assertNotIn("heavy/file_index/candidate/file-index-bench", cand)

                self.assertIn("needs: [benchmark-seed, candidate]", bench_relink)
                self.assertIn("benchmark: [file_index, ui_activity, approval_review]", bench_relink)
                self.assertIn("scripts.pgso.distributed benchmark-relink", bench_relink)
                self.assertEqual([], upload_attempt_problems(bench_relink))
                self.assertIn(
                    f"name: {prefix}benchmark-relink-${{{{ github.sha }}}}-${{{{ matrix.benchmark }}}}-attempt-${{{{ github.run_attempt }}}}",
                    bench_relink,
                )

                self.assertIn("needs: candidate", differential)
                self.assertIn("needs: [seed, candidate, benchmark-relink]", measure)
                self.assertIn(f"pattern: {prefix}benchmark-relink-${{{{ github.sha }}}}-*", measure)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-relinks"', measure)

                self.assertIn(
                    f"needs: [{extra_agg}, candidate, benchmark-relink, differential, measure]",
                    aggregate,
                )
                self.assertIn(f"pattern: {prefix}benchmark-relink-${{{{ github.sha }}}}-*", aggregate)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-relinks"', aggregate)

        # Mirror contract in .github/release-draft/release.yml for all 3 inlined targets.
        for job_prefix, art_prefix in (
            ("pgso-linux-arm64-", "pgso-linux-arm64-"),
            ("pgso-linux-x86_64-", "pgso-linux-x86_64-"),
            ("pgso-macos-arm64-", "pgso-"),
        ):
            with self.subTest(release_draft=job_prefix):
                bseed = _job(release_draft, f"{job_prefix}benchmark-seed")
                brelink = _job(release_draft, f"{job_prefix}benchmark-relink")
                cand = _job(release_draft, f"{job_prefix}candidate")
                measure = _job(release_draft, f"{job_prefix}measure")
                agg = _job(release_draft, f"{job_prefix}aggregate")

                self.assertNotIn(f"{job_prefix}seed", bseed)
                self.assertIn("benchmark: [file_index, ui_activity, approval_review]", bseed)
                self.assertIn("scripts.pgso.distributed benchmark-seed", bseed)
                self.assertIn(f"{job_prefix}benchmark-seed", cand)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-seeds"', cand)
                self.assertIn(f"needs: [{job_prefix}benchmark-seed, {job_prefix}candidate]", brelink)
                self.assertIn("scripts.pgso.distributed benchmark-relink", brelink)
                self.assertIn(f"{job_prefix}benchmark-relink", measure)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-relinks"', measure)
                self.assertIn(f"{job_prefix}benchmark-relink", agg)
                self.assertIn('--benchmarks-dir "$RUNNER_TEMP/fx-pgso-benchmark-relinks"', agg)
                self.assertIn(f"pattern: {art_prefix}benchmark-relink-${{{{ github.sha }}}}-*", agg)

    def test_linux_shards_carry_the_startup_profiles_and_the_control_link(self) -> None:
        for name in ("pgso-linux-arm64.yml", "pgso-linux-x86_64.yml"):
            workflow = (self.workflows / name).read_text()
            with self.subTest(workflow=name):
                seed = _job(workflow, "seed")
                for path in (
                    "fx-pgso-seed/logs\n",
                    "fx-pgso-seed/cache/global/o/*/crt1.o\n",
                    "fx-pgso-seed/cache/global/o/*/libc.a\n",
                    "fx-pgso-seed/cache/global/o/*/libcompiler_rt.a\n",
                ):
                    self.assertIn(path, seed)
                self.assertIn(
                    "fx-pgso-training-${{ matrix.id }}/profiles/startup\n",
                    _job(workflow, "train"),
                )
                # The recorded link names the seed's files by absolute path.
                for job in ("seed", "candidate"):
                    self.assertIn("$RUNNER_TEMP/fx-pgso-seed", _job(workflow, job))
                self.assertIn(
                    "path: ${{ runner.temp }}/fx-pgso-seed\n",
                    _job(workflow, "candidate"),
                )

    def test_fx_jobs_upload_the_crash_reports_macos_wrote(self) -> None:
        workflow = (self.workflows / "pgso-macos-arm64.yml").read_text()
        self.assertEqual([], crash_report_problems(workflow))
        folder = "fx-pgso-training-${{ matrix.id }}/crash-reports"
        collect = COLLECT_STEP + workflow_step(workflow, COLLECT_STEP)
        upload_line = CRASH_REPORT_JOBS[0][2]
        upload = upload_line + workflow_step(workflow, upload_line)
        broken = {
            f"train: no step collects the crash reports into {folder}": workflow.replace(collect, "", 1),
            "train: the crash reports are collected after the upload": workflow.replace(collect + upload, upload + collect, 1),
            f"train: the upload leaves out {folder}": workflow.replace(f"            ${{{{ runner.temp }}}}/{folder}\n", "", 1),
        }
        for problem, text in broken.items():
            with self.subTest(problem=problem):
                self.assertNotEqual(workflow, text)
                self.assertEqual([problem], crash_report_problems(text))
        # A missing or renamed upload step also reports a collection after
        # the upload.
        for job, output, upload_line in CRASH_REPORT_JOBS:
            folder = f"{output}/crash-reports"
            upload = upload_line + workflow_step(workflow, upload_line)
            no_upload = {
                "missing": workflow.replace(upload, "", 1),
                "renamed": workflow.replace(upload_line, "      - name: Upload evidence\n", 1),
            }
            for case, text in no_upload.items():
                with self.subTest(job=job, upload=case):
                    self.assertNotEqual(workflow, text)
                    self.assertEqual([f"{job}: the upload leaves out {folder}"], crash_report_problems(text))

    def test_a_comment_that_names_the_collect_step_is_not_the_step(self) -> None:
        # The step's name line must not match at the end of a longer line,
        # here a comment in a renamed step.
        workflow = (self.workflows / "pgso-macos-arm64.yml").read_text()
        renamed = workflow.replace(COLLECT_STEP, f"      - name: Collect reports\n        #{COLLECT_STEP}", 1)
        self.assertEqual(
            ["train: no step collects the crash reports into fx-pgso-training-${{ matrix.id }}/crash-reports"],
            crash_report_problems(renamed),
        )

    def test_crash_report_collection_copies_only_fx_reports(self) -> None:
        script = pathlib.Path(__file__).resolve().parents[1] / "collect-crash-reports.sh"
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp) / "home"
            dest = pathlib.Path(tmp) / "out" / "crash-reports"
            env = {**os.environ, "HOME": str(home)}

            # No report folder at all: nothing to copy, and no empty folder.
            result = subprocess.run([str(script), str(dest)], env=env, capture_output=True, text=True)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual("fx crash reports: 0\n", result.stdout)
            self.assertFalse(dest.exists())

            reports = home / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            for name in ("fx-2026-11-12-083254.ips", "fx-2026-11-12-083301.crash",
                         "fxpanicprobe-2026-11-12-083254.ips", "bun-2026-11-12-083254.ips"):
                (reports / name).write_text(name)
            result = subprocess.run([str(script), str(dest)], env=env, capture_output=True, text=True)
            self.assertEqual(0, result.returncode, result.stderr)
            self.assertEqual("fx crash reports: 2\n", result.stdout)
            self.assertEqual(
                ["fx-2026-11-12-083254.ips", "fx-2026-11-12-083301.crash"],
                sorted(path.name for path in dest.iterdir()),
            )

    def test_linux_workflows_differ_only_in_architecture(self) -> None:
        workflows = pathlib.Path(__file__).resolve().parents[3] / ".github/workflows"
        expected = (workflows / "pgso-linux-arm64.yml").read_text()
        for arm64, x86_64 in (
            ("Linux arm64 PGSO candidate", "Linux x86_64 PGSO candidate"),
            ("pgso-linux-arm64", "pgso-linux-x86_64"),
            ("runs-on: ubuntu-24.04-arm", "runs-on: ubuntu-24.04"),
            ("Require native arm64 host", "Require native x86_64 host"),
            ('test "$(uname -m)" = aarch64', 'test "$(uname -m)" = x86_64'),
            ("--target aarch64-linux", "--target x86_64-linux"),
        ):
            self.assertIn(arm64, expected)
            expected = expected.replace(arm64, x86_64)
        self.assertEqual(expected, (workflows / "pgso-linux-x86_64.yml").read_text())

    def test_a_comment_at_the_job_indent_does_not_end_the_job(self) -> None:
        # _job must not end a job at a comment at two spaces, or a check that
        # a job does not name something misses it below such a comment.
        workflow = (
            "on: push\n"
            "jobs:\n"
            "  behavior:\n"
            "    runs-on: ubuntu-latest\n"
            "  # The steps below run the scenarios.\n"
            "    steps:\n"
            "      - uses: ./.github/actions/setup-pgso\n"
            "        with:\n"
            '          llvm: "true"\n'
            "  measure:\n"
            "    runs-on: ubuntu-latest\n"
        )
        self.assertIn('          llvm: "true"', _job(workflow, "behavior"))
        self.assertNotIn("measure", _job(workflow, "behavior"))

    def test_a_step_that_no_longer_uploads_is_not_the_upload(self) -> None:
        # The `uses:` line is commented out, and only its `with:` block is
        # left; the whole job reads the next upload's step, if any.
        job = (
            "    steps:\n"
            "      - name: Upload training evidence\n"
            "        # uses: actions/upload-artifact@v4\n"
            "        with:\n"
            "          name: training-attempt-${{ github.run_attempt }}\n"
            "          overwrite: true\n"
        )
        with self.assertRaisesRegex(ValueError, "no upload-artifact step"):
            first_upload_step(job)
        real = job.replace("        # uses:", "        uses:")
        self.assertIn("          overwrite: true\n", first_upload_step(real))
        self.assertTrue(first_upload_step(real).startswith("        uses: actions/upload-artifact@v4\n"))

    def test_an_upload_on_the_last_line_without_a_newline_is_read(self) -> None:
        # A job whose last line is the `uses:` line must not raise
        # `substring not found`.
        job = "    steps:\n      - uses: actions/upload-artifact@v4"
        self.assertEqual("      - uses: actions/upload-artifact@v4", first_upload_step(job))
        self.assertEqual(["upload 1: the name does not end in the run attempt", "upload 1: no overwrite: true"], upload_attempt_problems(job))

    def test_every_upload_step_scopes_overwrite_to_the_run_attempt(self) -> None:
        # Every upload step is checked, not only the first: measure's second
        # one could overwrite another attempt's artifact.
        workflow = (pathlib.Path(__file__).resolve().parents[3] / ".github/workflows/pgso-macos-arm64.yml").read_text()
        measure = _job(workflow, "measure")
        self.assertEqual(3, len(upload_steps(measure)))
        second = upload_steps(measure)[1]
        for broken_step, problem in (
            (second.replace("          overwrite: true\n", "", 1), "upload 2: no overwrite: true"),
            (second.replace("          overwrite: true\n", "#          overwrite: true\n", 1), "upload 2: no overwrite: true"),
            (
                second.replace("          overwrite: true\n", "", 1).replace("          path: |\n", "          path: |\n            overwrite: true\n", 1),
                "upload 2: no overwrite: true",
            ),
            (second.replace("-attempt-${{ github.run_attempt }}\n", "\n", 1), "upload 2: the name does not end in the run attempt"),
        ):
            with self.subTest(problem=problem, step=broken_step):
                self.assertNotEqual(second, broken_step)
                self.assertEqual([problem], upload_attempt_problems(measure.replace(second, broken_step, 1)))

    def test_a_setup_step_is_read_only_from_its_own_whole_lines(self) -> None:
        action = (pathlib.Path(__file__).resolve().parents[3] / ".github/actions/setup-pgso/action.yml").read_text()
        real = action_step_script(action, "hyperfine")
        self.assertIn("aarch64-apple-darwin", real)
        # A deeper copy and a comment of the id line come first, and the
        # step's own script is still the one read.
        decoys = "#      id: hyperfine\n" + "  " + "      id: hyperfine\n"
        self.assertEqual(real, action_step_script(decoys + action, "hyperfine"))
        # The step lost its `run:`; the next step's script is not its own.
        start = step_index(action, "      id: hyperfine\n")
        broken = action[:start] + action[start:].replace("      run: |\n", "      # run: |\n", 1)
        with self.assertRaisesRegex(ValueError, "no step line"):
            action_step_script(broken, "hyperfine")

    def test_setup_pins_archives_for_each_runner(self) -> None:
        actions = pathlib.Path(__file__).resolve().parents[3] / ".github/actions"

        def step_script(step_id: str) -> str:
            owner = "setup-llvm" if step_id.startswith("llvm") else "setup-pgso"
            return action_step_script((actions / owner / "action.yml").read_text(), step_id)

        llvm = "llvmorg-22.1.8/LLVM-22.1.8-Linux"
        hyperfine = "v1.20.0/hyperfine-v1.20.0"
        for step_id, arch, url, digest in (
            ("llvm-linux", "ARM64", f"{llvm}-ARM64.tar.xz",
             "805efad2bb91cb4967fa569e0881d10c0f69c04461cf671cccbae19f547acc34"),
            ("llvm-linux", "X64", f"{llvm}-X64.tar.xz",
             "df0e1ecf16caf3489a272a5eea4eec9b0d82878f6477fa309504f918a0006384"),
            ("hyperfine-linux", "ARM64", f"{hyperfine}-aarch64-unknown-linux-gnu.tar.gz",
             "90875cb1db7a1d797c311174d061728361e58fc70e3b62262a00635ac3b1997c"),
            ("hyperfine-linux", "X64", f"{hyperfine}-x86_64-unknown-linux-gnu.tar.gz",
             "63ad53934062118f5b0be11785e0bb1603d4b91667d1921f2fd8df9a8712040a"),
            ("hyperfine", "ARM64", f"{hyperfine}-aarch64-apple-darwin.tar.gz",
             "8ee7067016620447c9d2d6234ec9a4680f958b7ad983549b56334668f63075b5"),
            ("llvm-linux", "X86", None, None),
            ("hyperfine-linux", "ARM", None, None),
        ):
            # A space in every path catches a missing quote in the steps and in these stubs.
            with self.subTest(step=step_id, arch=arch), tempfile.TemporaryDirectory(prefix="pgso setup ") as tmp:
                root = pathlib.Path(tmp)
                stubs = root / "bin"
                stubs.mkdir()
                calls = root / "calls.txt"
                # Each download fails on purpose, so the step stops before it
                # would unpack or link anything. LLVM and Hyperfine both go
                # through scripts/download-verified.sh, which checks the digest.
                workspace = root / "workspace"
                (workspace / "scripts").mkdir(parents=True)
                log = shlex.quote(str(calls))
                for path, body in (
                    (stubs / "sudo", "exit 0"),
                    (stubs / "curl", f'echo "curl $*" >> {log}'),
                    (stubs / "sha256sum", f'echo "sha256sum $(cat)" >> {log}; exit 1'),
                    # One line for each argument, so a split or joined argument shows.
                    (workspace / "scripts" / "download-verified.sh",
                     f'printf "%s\\n" download-verified.sh "$@" >> {log}; exit 1'),
                ):
                    path.write_text(f"#!/bin/sh\n{body}\n")
                    path.chmod(0o755)
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", step_script(step_id)],
                    env={**os.environ, "PATH": f"{stubs}:{os.environ['PATH']}",
                         "RUNNER_ARCH": arch, "RUNNER_TEMP": tmp, "GITHUB_WORKSPACE": str(workspace)},
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                )
                recorded = calls.read_text() if calls.exists() else ""
                self.assertNotEqual(0, result.returncode)
                if url is None:
                    self.assertIn(f"::error::no pinned", result.stdout)
                    self.assertIn(arch, result.stdout)
                    self.assertEqual("", recorded)
                else:
                    archive = f"{tmp}/{url.rsplit('/', 1)[1]}"
                    project = "llvm/llvm-project" if step_id.startswith("llvm") else "sharkdp/hyperfine"
                    self.assertEqual(
                        ["download-verified.sh",
                         f"https://github.com/{project}/releases/download/{url}", digest, archive],
                        recorded.splitlines(),
                    )

    def test_differential_workers_install_bun_without_llvm(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        action = (repo_root / ".github/actions/setup-pgso/action.yml").read_text()
        workflow = (
            repo_root / ".github/workflows/pgso-macos-arm64.yml"
        ).read_text()
        diff_job = _job(workflow, "differential")

        self.assertIn("  zig:\n", action)
        for runner_os in ("macOS", "Linux"):
            self.assertIn(
                f"if: runner.os == '{runner_os}' && (inputs.zig == 'true' || inputs.llvm == 'true')",
                action,
            )
        self.assertIn('          bun: "true"', diff_job)
        self.assertNotIn('          llvm: "true"', diff_job)

    def test_measure_workers_measure_candidate_built_profile_pairs(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        workflow = (
            repo_root / ".github/workflows/pgso-macos-arm64.yml"
        ).read_text()
        candidate_job = _job(workflow, "candidate")
        relink_job = _job(workflow, "benchmark-relink")
        measure_job = _job(workflow, "measure")

        self.assertIn("profiles/merged.profdata", candidate_job)
        self.assertIn("heavy/${{ matrix.benchmark }}/candidate/*-bench", relink_job)
        self.assertIn("profiles/production.profdata", relink_job)
        self.assertNotIn('          llvm: "true"', measure_job)
        self.assertNotIn("--llvm-bin", measure_job)

    def test_every_workflow_plans_its_matrices_in_python(self) -> None:
        for name, target in (
            ("pgso-macos-arm64.yml", "aarch64-macos"),
            ("pgso-linux-arm64.yml", "aarch64-linux"),
            ("pgso-linux-x86_64.yml", "x86_64-linux"),
        ):
            workflow = (self.workflows / name).read_text()
            with self.subTest(workflow=name):
                seed = _job(workflow, "seed")
                self.assertIn(f"--target {target} \\\n", seed)
                for phase in ("training", "measure"):
                    self.assertIn(
                        f'{phase}="$(python3 -m scripts.pgso.distributed plan --phase {phase} --target {target})"\n',
                        seed,
                    )
                self.assertNotIn("--maximum-shards", workflow)
                self.assertIn("fromJSON(needs.seed.outputs.training)", _job(workflow, "train"))
                self.assertIn("fromJSON(needs.seed.outputs.measure)", _job(workflow, "measure"))
                for job in ("behavior", "startup", "heavy"):
                    self.assertNotIn(f"\n  {job}:\n", workflow)

    def test_measure_jobs_upload_each_kind_where_the_aggregate_reads_it(self) -> None:
        for name, prefix in (
            ("pgso-macos-arm64.yml", "pgso-"),
            ("pgso-linux-arm64.yml", "pgso-linux-arm64-"),
            ("pgso-linux-x86_64.yml", "pgso-linux-x86_64-"),
        ):
            workflow = (self.workflows / name).read_text()
            measure = _job(workflow, "measure")
            aggregate = _job(workflow, "aggregate")
            with self.subTest(workflow=name):
                self.assertIn('--startup "${{ matrix.startup }}"', measure)
                self.assertIn('--heavy "${{ matrix.heavy }}"', measure)
                self.assertIn("--samples 50\n", measure)
                for kind in ("startup", "heavy"):
                    self.assertIn(f"if: always() && matrix.{kind} != ''\n", measure)
                    self.assertIn(
                        f"name: {prefix}{kind}-${{{{ github.sha }}}}-${{{{ matrix.id }}}}-attempt-",
                        measure,
                    )
                    self.assertIn(
                        f"fx-pgso-measure-${{{{ matrix.id }}}}/{kind}/*/manifest.json\n",
                        measure,
                    )
                    self.assertIn(f"pattern: {prefix}{kind}-${{{{ github.sha }}}}-*\n", aggregate)
                self.assertIn("candidate, benchmark-relink, differential, measure]", aggregate)


def item_weights(*pairs: tuple[str, float]) -> tuple[tuple[str, float], ...]:
    return pairs


class ShardPlanningTests(unittest.TestCase):
    def test_every_scenario_and_measurement_has_exactly_one_weight(self) -> None:
        # Normal pull request CI runs this test, so a new corpus scenario
        # without a weight fails there, not in the nightly PGSO run.
        weights = load_shard_weights(DEFAULT_WEIGHTS)
        corpus = load_corpus(DEFAULT_CORPUS, repo_root=REPO_ROOT)

        require_exact_weights(
            weights.scenarios,
            [scenario.name for scenario in (*corpus.candidate_scenarios, *corpus.pr_ci_only_scenarios)],
            "scenario",
            DEFAULT_WEIGHTS,
        )
        require_exact_weights(weights.measurements, measurement_names(), "measurement", DEFAULT_WEIGHTS)

    def test_exact_weights_reject_missing_and_stale_names(self) -> None:
        source = pathlib.Path("/tmp/given-weights.json")
        with self.assertRaisesRegex(PgsoError, "scenario without a weight in /tmp/given-weights.json: new-one"):
            require_exact_weights({"old": 1}, ["old", "new-one"], "scenario", source)
        with self.assertRaisesRegex(PgsoError, "stale measurement weight in /tmp/given-weights.json: gone"):
            require_exact_weights({"kept": 1, "gone": 2}, ["kept"], "measurement", source)

    def test_weights_file_holds_positive_whole_seconds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "weights.json"
            for document, message in (
                ({"scenarios": {"a": 1}}, "exactly scenarios and measurements"),
                ({"scenarios": {"a": 1}, "measurements": {}, "extra": {}}, "exactly scenarios"),
                ({"scenarios": {}, "measurements": {"m": 1}}, "scenarios must be a nonempty object"),
                ({"scenarios": {"a": 0}, "measurements": {"m": 1}}, "weight of a must be a positive"),
                ({"scenarios": {"a": 1.5}, "measurements": {"m": 1}}, "weight of a must be a positive"),
                ({"scenarios": {"a": True}, "measurements": {"m": 1}}, "weight of a must be a positive"),
            ):
                with self.subTest(document=document):
                    path.write_text(json.dumps(document))
                    with self.assertRaisesRegex(PgsoError, message):
                        load_shard_weights(path)

    def test_every_pgso_target_has_a_job_count_for_each_phase(self) -> None:
        targets = {platform.TARGET for platform in (macos, linux.ARM64, linux.X86_64)}

        self.assertEqual(targets, set(SHARD_COUNTS))
        for target, counts in SHARD_COUNTS.items():
            with self.subTest(target=target):
                self.assertEqual(set(SHARD_PHASES), set(counts))
                self.assertTrue(all(count > 0 for count in counts.values()))

    def test_linux_keeps_more_jobs_than_macos(self) -> None:
        # Linux runners have no wait, so fewer jobs there would only make the
        # run longer.
        for target in ("aarch64-linux", "x86_64-linux"):
            for phase in SHARD_PHASES:
                with self.subTest(target=target, phase=phase):
                    self.assertGreaterEqual(
                        SHARD_COUNTS[target][phase], SHARD_COUNTS["aarch64-macos"][phase]
                    )

    def test_plans_use_the_set_job_counts_and_cover_each_item_once(self) -> None:
        corpus = load_corpus(DEFAULT_CORPUS, repo_root=REPO_ROOT)
        for target, counts in SHARD_COUNTS.items():
            for phase, expected in (
                ("training", [scenario.name for scenario in corpus.scenarios]),
                ("behavior", [scenario.name for scenario in corpus.candidate_scenarios]),
            ):
                with self.subTest(target=target, phase=phase):
                    jobs = run_plan(phase, target, DEFAULT_CORPUS, DEFAULT_WEIGHTS)["include"]
                    assigned = [name for job in jobs for name in job["scenarios"].split(",")]
                    self.assertEqual(counts[phase], len(jobs))
                    self.assertEqual(sorted(expected), sorted(assigned))

            with self.subTest(target=target, phase="measure"):
                self.assert_measure_plan_covers_each_measurement_once(target, DEFAULT_CORPUS)

    def assert_measure_plan_covers_each_measurement_once(self, target: str, corpus_path: pathlib.Path) -> None:
        jobs = run_plan("measure", target, corpus_path, DEFAULT_WEIGHTS)["include"]
        self.assertEqual(SHARD_COUNTS[target]["measure"], len(jobs))
        startup = [name for job in jobs for name in job["startup"].split(",") if name]
        heavy = [name for job in jobs for name in job["heavy"].split(",") if name]
        self.assertEqual(sorted(("help", "version", "status", "sessions")), sorted(startup))
        self.assertEqual(
            sorted(
                (
                    "file-index-100k",
                    "ui-activity",
                    "approval-transcript",
                    "approval-diff",
                    "approval-combined",
                    "approval-payload",
                )
            ),
            sorted(heavy),
        )

    def test_measure_plan_needs_no_corpus(self) -> None:
        missing_corpus = pathlib.Path("/does/not/need/to/exist.json")

        self.assert_measure_plan_covers_each_measurement_once("aarch64-macos", missing_corpus)

    def test_plan_refuses_an_unknown_target(self) -> None:
        with self.assertRaisesRegex(PgsoError, "unsupported shard plan target: riscv64-linux"):
            run_plan("training", "riscv64-linux", DEFAULT_CORPUS, DEFAULT_WEIGHTS)

    def test_plan_fails_for_a_scenario_without_a_weight(self) -> None:
        weights = json.loads(DEFAULT_WEIGHTS.read_text())
        del weights["scenarios"]["direct-help"]
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "weights.json"
            path.write_text(json.dumps(weights))
            for phase in ("training", "behavior"):
                with self.subTest(phase=phase):
                    with self.assertRaisesRegex(PgsoError, f"without a weight in {re.escape(str(path))}: direct-help"):
                        run_plan(phase, "aarch64-macos", DEFAULT_CORPUS, path)

    def test_no_shard_exceeds_the_mean_plus_the_heaviest_item(self) -> None:
        # Greedy packing into the lightest shard bounds every shard by the
        # mean load plus the heaviest single item.
        weights = load_shard_weights(DEFAULT_WEIGHTS)
        corpus = load_corpus(DEFAULT_CORPUS, repo_root=REPO_ROOT)
        for phase, items in (
            ("training", [(s.name, weights.scenarios[s.name]) for s in corpus.scenarios]),
            ("behavior", [(s.name, weights.scenarios[s.name]) for s in corpus.candidate_scenarios]),
            ("measure", [(name, weights.measurements[name]) for name in measurement_names()]),
        ):
            for target, counts in SHARD_COUNTS.items():
                with self.subTest(target=target, phase=phase):
                    shards = plan_shards(items, maximum_shards=counts[phase], prefix=phase)
                    total = sum(weight for _name, weight in items)
                    heaviest = max(weight for _name, weight in items)
                    self.assertLessEqual(
                        max(shard.weight for shard in shards),
                        total / len(shards) + heaviest,
                    )

    def test_plan_assigns_every_item_exactly_once(self) -> None:
        items = tuple((f"scenario-{index:02d}", float(index + 1)) for index in range(36))

        shards = plan_shards(items, maximum_shards=20, prefix="training")

        assigned = [name for shard in shards for name in shard.names]
        self.assertEqual(20, len(shards))
        self.assertEqual(sorted(name for name, _weight in items), sorted(assigned))
        self.assertEqual(len(assigned), len(set(assigned)))
        self.assertTrue(all(shard.names for shard in shards))

    def test_plan_is_deterministic_and_weight_balanced(self) -> None:
        items = item_weights(
            ("slow", 100.0),
            ("medium", 50.0),
            ("quick-a", 1.0),
            ("quick-b", 1.0),
        )

        first = plan_shards(items, maximum_shards=2, prefix="verify")
        second = plan_shards(items, maximum_shards=2, prefix="verify")

        self.assertEqual(first, second)
        self.assertEqual(("slow",), first[0].names)
        self.assertEqual(("medium", "quick-a", "quick-b"), first[1].names)

    def test_plan_rejects_duplicate_or_weightless_items(self) -> None:
        with self.assertRaisesRegex(PgsoError, "duplicate names"):
            plan_shards((("a", 1.0), ("a", 2.0)), maximum_shards=2, prefix="training")
        with self.assertRaisesRegex(PgsoError, "weights must be positive"):
            plan_shards((("a", 0.0),), maximum_shards=2, prefix="training")

    def test_plan_uses_one_nonempty_shard_per_item_when_below_limit(self) -> None:
        shards = plan_shards((("one", 1.0), ("two", 1.0)), maximum_shards=20, prefix="training")

        self.assertEqual(2, len(shards))
        self.assertEqual(("one",), shards[0].names)
        self.assertEqual(("two",), shards[1].names)

    def test_matrix_payload_is_compact_and_contains_no_empty_jobs(self) -> None:
        shards = plan_shards((("one", 1.0), ("two", 2.0)), maximum_shards=20, prefix="training")

        payload = matrix_payload(shards)

        self.assertEqual(
            {
                "include": [
                    {"id": "training-01", "scenarios": "two"},
                    {"id": "training-02", "scenarios": "one"},
                ]
            },
            payload,
        )


class MeasurementShardTests(unittest.TestCase):
    def arguments(self, output: pathlib.Path, startup: str, heavy: str) -> object:
        return distributed.argparse.Namespace(output_dir=output, startup=startup, heavy=heavy)

    def test_every_assigned_measurement_runs_in_its_own_folder(self) -> None:
        calls: list[tuple[str, str, pathlib.Path]] = []

        def measure_one(_arguments, kind, name, output_dir):
            calls.append((kind, name, output_dir))
            return output_dir / "manifest.json"

        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(
            distributed, "_measure_one", measure_one
        ):
            output = pathlib.Path(tmp).resolve() / "out"
            run_measurement_shard(self.arguments(output, "help,version", "file-index-100k"))
            self.assertEqual(
                [
                    ("startup", "help", output / "startup" / "help"),
                    ("startup", "version", output / "startup" / "version"),
                    ("heavy", "file-index-100k", output / "heavy" / "file-index-100k"),
                ],
                calls,
            )

    def test_a_failed_measurement_does_not_stop_the_others_and_fails_the_job(self) -> None:
        calls: list[str] = []

        def measure_one(_arguments, kind, name, output_dir):
            calls.append(name)
            if name == "help":
                raise PgsoError("startup qualification failed: startup-help")
            return output_dir / "manifest.json"

        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(
            distributed, "_measure_one", measure_one
        ):
            output = pathlib.Path(tmp) / "out"
            with self.assertRaisesRegex(
                PgsoError, "measurement failed: startup help: startup qualification failed"
            ):
                run_measurement_shard(self.arguments(output, "help", "approval-diff"))
            self.assertEqual(["help", "approval-diff"], calls)
            failure = json.loads((output / "startup" / "help" / "failure.json").read_text())
            self.assertEqual("failed", failure["status"])
            self.assertIn("startup-help", failure["error"])

    def test_a_cancel_stops_the_shard_at_once(self) -> None:
        calls: list[str] = []

        def measure_one(_arguments, kind, name, output_dir):
            calls.append(name)
            raise PipelineCancelled("pipeline cancelled by SIGTERM")

        with tempfile.TemporaryDirectory() as tmp, unittest.mock.patch.object(
            distributed, "_measure_one", measure_one
        ):
            with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"):
                run_measurement_shard(
                    self.arguments(pathlib.Path(tmp) / "out", "help,version", "approval-diff")
                )
        self.assertEqual(["help"], calls)

    def test_a_shard_with_nothing_assigned_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(PgsoError, "no assigned measurements"):
                run_measurement_shard(self.arguments(pathlib.Path(tmp) / "out", "", ""))


class BehaviorControlCheckTests(unittest.TestCase):
    def run_failed_shard(self, check: ControlCheck | None, summary: pathlib.Path | None):
        """run_behavior_shard on a shard whose scenario `a` fails on the
        candidate, with `check` as what its control run found. Returns the
        raised error, the manifest, and the run_behavior_corpus call."""
        import argparse
        import contextlib
        import io

        identity = BuildIdentity(
            source_sha="s", target="aarch64-linux", host_arch="aarch64", zig_version="0.17.1", llvm_version="22.1.8",
            bitcode_sha256="b" * 64, corpus_sha256="c" * 64, update_channel="stable", generation_flags=(),
        )
        failed = CorpusRunError(
            "behavior corpus scenario failed: a: boom",
            CorpusResult(passed=0, skipped=0, failed=1, merged_raw_profiles=0,
                         results=(ScenarioResult(name="a", status="failed", elapsed_seconds=2.0, raw_profiles=0, error="boom"),)),
        )
        failed.control_check = check
        paths = unittest.mock.Mock(candidate_binary=pathlib.Path("/c/candidate/fx"), control_binary=pathlib.Path("/c/control/bin/fx"))
        with tempfile.TemporaryDirectory() as tmp:
            output = pathlib.Path(tmp) / "out"
            selected = Corpus(
                repo_root=pathlib.Path(tmp),
                manifest_path=pathlib.Path(tmp) / "corpus.json",
                manifest_sha256="c" * 64,
                scenarios=(scenario("a", 1800.0),),
                intentional_exclusions=(),
            )
            arguments = argparse.Namespace(
                output_dir=output, corpus=pathlib.Path(tmp) / "corpus.json", weights=pathlib.Path(tmp) / "weights.json",
                candidate_dir=pathlib.Path("/c"), bun="bun", scenarios="a", shard_id="behavior-03",
            )
            environment = {"GITHUB_STEP_SUMMARY": str(summary)} if summary is not None else {}
            stderr = io.StringIO()
            with unittest.mock.patch.object(distributed, "load_corpus"), \
                    unittest.mock.patch.object(distributed, "_require_version", return_value=pathlib.Path("/bun")), \
                    unittest.mock.patch.object(distributed, "select_corpus", return_value=selected), \
                    unittest.mock.patch.object(
                        distributed, "load_shard_weights", return_value=distributed.ShardWeights(scenarios={"a": 400}, measurements={})
                    ), \
                    unittest.mock.patch.object(distributed, "_load_candidate", return_value=(paths, {}, identity, "h" * 64)), \
                    unittest.mock.patch.object(distributed, "run_behavior_corpus", side_effect=failed) as run, \
                    unittest.mock.patch.dict(os.environ, environment, clear=False), \
                    contextlib.redirect_stderr(stderr):
                if summary is None:
                    os.environ.pop("GITHUB_STEP_SUMMARY", None)
                with self.assertRaises(CorpusRunError) as caught:
                    distributed.run_behavior_shard(arguments)
                manifest = json.loads((output / "manifest.json").read_text())
        return caught.exception, manifest, run.call_args, stderr.getvalue()

    def test_the_failed_shard_records_what_the_control_run_found(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            summary = pathlib.Path(tmp) / "summary.md"
            check = ControlCheck("a", "failed", CONTROL_FAILED, 1.5, "a failed on control")
            error, manifest, call, _stderr = self.run_failed_shard(check, summary)

            self.assertEqual(pathlib.Path("/c/control/bin/fx"), call.kwargs["control_binary"])
            self.assertEqual(pathlib.Path("/c/candidate/fx"), call.args[1])
            # The corpus the candidate runs is the one with the shard's limits.
            self.assertEqual((1200,), tuple(item.timeout_seconds for item in call.args[0].candidate_scenarios))
            # The shard fails exactly as before.
            self.assertEqual("behavior-03: behavior corpus scenario failed: a: boom", str(error))
            self.assertEqual("failed", manifest["status"])
            self.assertEqual(
                {"scenario": "a", "status": "failed", "verdict": CONTROL_FAILED, "elapsed_seconds": 1.5, "error": "a failed on control"},
                manifest["control_check"],
            )
            self.assertEqual(
                "### behavior-03: a failed on the PGSO candidate\n\n"
                f"Run once on the ReleaseSafe control: {CONTROL_FAILED}.\n",
                summary.read_text(),
            )

    def test_a_possible_pgso_fault_is_named_in_the_summary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            summary = pathlib.Path(tmp) / "summary.md"
            _error, manifest, _call, _stderr = self.run_failed_shard(ControlCheck("a", "passed", CONTROL_PASSED, 1.0), summary)

            self.assertEqual("failed", manifest["status"])
            self.assertIn(CONTROL_PASSED, summary.read_text())

    def test_a_summary_that_cannot_be_written_changes_nothing_else(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            error, manifest, _call, stderr = self.run_failed_shard(
                ControlCheck("a", "failed", CONTROL_FAILED, 1.0), pathlib.Path(tmp)
            )

            self.assertEqual("behavior-03: behavior corpus scenario failed: a: boom", str(error))
            self.assertEqual(CONTROL_FAILED, manifest["control_check"]["verdict"])
            self.assertIn("could not write the job summary", stderr)

    def test_no_control_check_leaves_the_manifest_as_it_was(self) -> None:
        _error, manifest, _call, _stderr = self.run_failed_shard(None, None)

        self.assertNotIn("control_check", manifest)

    def test_a_failed_shard_with_a_control_check_never_aggregates(self) -> None:
        _error, manifest, _call, _stderr = self.run_failed_shard(ControlCheck("a", "passed", CONTROL_PASSED, 1.0), None)
        identity = distributed.identity_from_mapping(manifest["identity"])

        with self.assertRaisesRegex(PgsoError, "behavior shard did not pass"):
            aggregate_scenario_shards(
                [manifest], phase="behavior", expected_names=("a",), expected_identity=identity, expected_artifact_sha256="h" * 64,
            )

    def test_the_control_run_takes_the_scenarios_shard_limit(self) -> None:
        import contextlib
        import io

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            candidate = root / "candidate-fx"
            candidate.write_bytes(b"candidate")
            control = root / "control-fx"
            control.write_bytes(b"control")
            control.chmod(0o755)
            corpus = Corpus(
                repo_root=root,
                manifest_path=root / "corpus.json",
                manifest_sha256="c" * 64,
                scenarios=(dataclasses.replace(scenario("a", 1800.0), env_set=(("FX_SOUND", "0"),)),),
                intentional_exclusions=(),
            )
            runs: list[tuple[str, float]] = []

            def command_runner(argv, **kwargs):
                runs.append(((root / "zig-out" / "bin" / "fx").read_bytes().decode(), kwargs["timeout_s"]))
                raise CommandFailed("a failed")

            with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(CorpusRunError) as caught:
                run_shard_scenarios(
                    "behavior-01",
                    corpus,
                    {"a": 400},
                    lambda limited: run_behavior_corpus(
                        limited, candidate, root / "out", command_runner=command_runner, control_binary=control
                    ),
                )

        # Three times the 400 s weight for the candidate and for the control.
        self.assertEqual([("candidate", 1200), ("control", 1200)], runs)
        # The shard's error keeps what the control run found.
        self.assertEqual("behavior-01: behavior corpus scenario failed: a: a failed", str(caught.exception))
        self.assertEqual(("failed", CONTROL_FAILED), (caught.exception.control_check.status, caught.exception.control_check.verdict))

    def test_every_differential_job_uploads_the_control_and_candidate_logs_and_traces(self) -> None:
        workflows = pathlib.Path(__file__).resolve().parents[3] / ".github/workflows"
        for name in ("pgso-macos-arm64.yml", "pgso-linux-arm64.yml", "pgso-linux-x86_64.yml"):
            diff_job = _job((workflows / name).read_text(), "differential")
            upload = first_upload_step(diff_job)
            with self.subTest(workflow=name):
                self.assertIn('"$RUNNER_TEMP/fx-pgso-candidate/control/bin/fx"', diff_job)
                for side in ("control", "candidate"):
                    for folder in ("logs", "traces"):
                        self.assertIn(f"fx-pgso-differential/differential/{side}/{folder}\n", upload)


class ShardTimeLimitTests(unittest.TestCase):
    def test_a_hung_scenario_fails_at_its_limit_naming_the_shard_and_scenario(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            pid_file = root / "hung.pid"
            binary = root / "candidate-fx"
            binary.write_text(f"#!/bin/sh\necho $$ > {shlex.quote(str(pid_file))}\nexec sleep 600\n")
            binary.chmod(0o755)
            hung = dataclasses.replace(scenario("hung-scenario", 1800.0), env_set=(("FX_SOUND", "0"),))
            corpus = Corpus(
                repo_root=root,
                manifest_path=root / "corpus.json",
                manifest_sha256="a" * 64,
                scenarios=(hung,),
                intentional_exclusions=(),
            )
            started = time.monotonic()
            # Under `trap '' TERM` the candidate ignores the stop's SIGTERM
            # and runs on until the SIGKILL after the grace.
            with unittest.mock.patch.object(distributed, "SCENARIO_TIME_LIMIT_FLOOR_SECONDS", 1), \
                    unittest.mock.patch.object(distributed, "SCENARIO_TIME_LIMIT_FACTOR", 1), \
                    default_sigterm(), \
                    self.assertRaises(CorpusRunError) as caught:
                run_shard_scenarios(
                    "behavior-03",
                    corpus,
                    {"hung-scenario": 1},
                    lambda limited: run_behavior_corpus(limited, binary, root / "out"),
                )
            elapsed = time.monotonic() - started

            # It failed at its 1 s limit, not at its 1800 s corpus timeout.
            self.assertLess(elapsed, 60)
            # And its stop did not wait out the grace before a SIGKILL.
            self.assertLess(elapsed, child_process.STOP_GRACE_SECONDS)
            error = caught.exception
            self.assertEqual(
                "behavior-03: behavior corpus scenario failed: hung-scenario: "
                "command timed out after 1 seconds: " + str(root / "zig-out" / "bin" / "fx"),
                str(error),
            )
            self.assertIn(
                "hung-scenario has a time limit of 1 s in behavior-03: 1 times its 1 s "
                "in scripts/pgso/shard-weights.json",
                "\n".join(error.__notes__),
            )
            self.assertEqual((0, 0, 1), (error.result.passed, error.result.skipped, error.result.failed))
            self.assertEqual("failed", error.result.results[0].status)
            # The hung process ended with its scenario.
            with self.assertRaises(ProcessLookupError):
                os.kill(int(pid_file.read_text()), 0)

    def test_each_scenario_runs_with_its_limit_as_its_timeout(self) -> None:
        corpus = Corpus(
            repo_root=pathlib.Path("/tmp/repo"),
            manifest_path=pathlib.Path("/tmp/repo/scripts/pgso/corpus.json"),
            manifest_sha256="c" * 64,
            scenarios=(scenario("quick", 1800.0), scenario("long", 1800.0)),
            intentional_exclusions=(),
            verification_scenarios=(scenario("capped", 1000.0),),
        )
        seen: dict[str, float] = {}

        def run(limited: Corpus) -> CorpusResult:
            seen.update((item.name, item.timeout_seconds) for item in limited.candidate_scenarios)
            return CorpusResult(passed=3, skipped=0, failed=0, merged_raw_profiles=0, results=())

        run_shard_scenarios("behavior-01", corpus, {"quick": 5, "long": 400, "capped": 900}, run)

        # The floor, three times the weight, and the corpus timeout as the ceiling.
        self.assertEqual({"quick": 120, "long": 1200, "capped": 1000}, seen)

    def test_a_scenario_without_a_weight_fails_before_any_runs(self) -> None:
        corpus = Corpus(
            repo_root=pathlib.Path("/tmp/repo"),
            manifest_path=pathlib.Path("/tmp/repo/scripts/pgso/corpus.json"),
            manifest_sha256="c" * 64,
            scenarios=(scenario("weighed", 1800.0), scenario("unweighed", 1800.0)),
            intentional_exclusions=(),
        )
        runs: list[Corpus] = []
        with self.assertRaisesRegex(PgsoError, "training-02: scenario without a weight .*: unweighed"):
            run_shard_scenarios("training-02", corpus, {"weighed": 1}, runs.append)
        self.assertEqual([], runs)

    def test_no_corpus_scenario_gets_longer_than_its_corpus_timeout(self) -> None:
        weights = load_shard_weights(DEFAULT_WEIGHTS).scenarios
        corpus = load_corpus(DEFAULT_CORPUS, repo_root=REPO_ROOT)
        for item in corpus.candidate_scenarios:
            with self.subTest(scenario=item.name):
                limit = scenario_time_limit(item, weights[item.name])
                self.assertLessEqual(limit, item.timeout_seconds)
                self.assertGreaterEqual(limit, min(item.timeout_seconds, 3 * weights[item.name], 120))

    def test_both_scenario_shards_run_under_the_limits(self) -> None:
        import inspect

        for shard in (distributed.run_training_shard, distributed.run_behavior_shard):
            with self.subTest(shard=shard.__name__):
                self.assertIn("run_shard_scenarios(", inspect.getsource(shard))


class CorpusSelectionTests(unittest.TestCase):
    def make_corpus(self) -> Corpus:
        return Corpus(
            repo_root=pathlib.Path("/tmp/repo"),
            manifest_path=pathlib.Path("/tmp/repo/scripts/pgso/corpus.json"),
            manifest_sha256="c" * 64,
            scenarios=(scenario("train-a", 1.0), scenario("train-b", 2.0)),
            intentional_exclusions=(),
            verification_scenarios=(scenario("verify-only", 3.0),),
        )

    def test_select_training_rejects_names_outside_training_set(self) -> None:
        with self.assertRaisesRegex(PgsoError, "unknown training scenario"):
            select_corpus(self.make_corpus(), "training", ("verify-only",))

    def test_select_behavior_can_mix_training_and_verification_scenarios(self) -> None:
        selected = select_corpus(
            self.make_corpus(),
            "behavior",
            ("verify-only", "train-a"),
        )

        self.assertEqual(
            ("train-a", "verify-only"),
            tuple(item.name for item in selected.candidate_scenarios),
        )

    def test_select_rejects_duplicate_assignments(self) -> None:
        with self.assertRaisesRegex(PgsoError, "duplicate assigned scenario"):
            select_corpus(
                self.make_corpus(),
                "training",
                ("train-a", "train-a"),
            )


class ShardAggregationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.identity = BuildIdentity(
            source_sha="a" * 40,
            target="aarch64-macos",
            host_arch="arm64",
            zig_version="0.17.0",
            llvm_version="22.1.8",
            bitcode_sha256="b" * 64,
            corpus_sha256="c" * 64,
            update_channel="stable",
            generation_flags=GENERATION_FLAGS,
        )

    def shard(self, shard_id: str, names: tuple[str, ...]) -> dict[str, object]:
        return {
            "schema_version": 1,
            "status": "passed",
            "phase": "training",
            "shard_id": shard_id,
            "identity": dataclasses.asdict(self.identity),
            "artifact_sha256": "d" * 64,
            "assigned_scenarios": list(names),
            "result": {
                "passed": len(names),
                "skipped": 0,
                "failed": 0,
                "merged_raw_profiles": len(names),
                "results": [
                    {
                        "name": name,
                        "status": "passed",
                        "elapsed_seconds": 1.0,
                        "raw_profiles": 1,
                        "error": None,
                    }
                    for name in names
                ],
            },
        }

    def test_aggregate_requires_exactly_once_passing_coverage(self) -> None:
        result = aggregate_scenario_shards(
            (self.shard("training-01", ("one",)), self.shard("training-02", ("two",))),
            phase="training",
            expected_names=("one", "two"),
            expected_identity=self.identity,
            expected_artifact_sha256="d" * 64,
        )

        self.assertEqual(2, result["passed"])
        self.assertEqual(2, result["merged_raw_profiles"])
        self.assertEqual(["one", "two"], [item["name"] for item in result["results"]])

    def test_aggregate_rejects_duplicate_scenario_across_shards(self) -> None:
        with self.assertRaisesRegex(PgsoError, "duplicate training scenario"):
            aggregate_scenario_shards(
                (self.shard("training-01", ("one",)), self.shard("training-02", ("one",))),
                phase="training",
                expected_names=("one",),
                expected_identity=self.identity,
                expected_artifact_sha256="d" * 64,
            )

    def test_aggregate_rejects_missing_scenario(self) -> None:
        with self.assertRaisesRegex(PgsoError, "missing training scenario: two"):
            aggregate_scenario_shards(
                (self.shard("training-01", ("one",)),),
                phase="training",
                expected_names=("one", "two"),
                expected_identity=self.identity,
                expected_artifact_sha256="d" * 64,
            )

    def test_aggregate_rejects_identity_mismatch(self) -> None:
        shard = self.shard("training-01", ("one",))
        identity = dict(shard["identity"])
        identity["source_sha"] = "f" * 40
        shard["identity"] = identity

        with self.assertRaisesRegex(PgsoError, "identity mismatch: source_sha"):
            aggregate_scenario_shards(
                (shard,),
                phase="training",
                expected_names=("one",),
                expected_identity=self.identity,
                expected_artifact_sha256="d" * 64,
            )

    def test_aggregate_rejects_artifact_hash_mismatch(self) -> None:
        shard = self.shard("training-01", ("one",))
        shard["artifact_sha256"] = "e" * 64

        with self.assertRaisesRegex(PgsoError, "training artifact hash mismatch"):
            aggregate_scenario_shards(
                (shard,),
                phase="training",
                expected_names=("one",),
                expected_identity=self.identity,
                expected_artifact_sha256="d" * 64,
            )

    def test_aggregate_rejects_a_failed_shard_manifest(self) -> None:
        shard = self.shard("training-01", ("one",))
        shard["status"] = "failed"

        with self.assertRaisesRegex(PgsoError, "training shard did not pass"):
            aggregate_scenario_shards(
                (shard,),
                phase="training",
                expected_names=("one",),
                expected_identity=self.identity,
                expected_artifact_sha256="d" * 64,
            )

    def test_seed_identity_requires_the_pinned_production_contract(self) -> None:
        validate_seed_identity(self.identity)

        with self.assertRaisesRegex(PgsoError, "stable update channel"):
            validate_seed_identity(dataclasses.replace(self.identity, update_channel="dev"))
        with self.assertRaisesRegex(PgsoError, "profile generation flags"):
            validate_seed_identity(
                dataclasses.replace(self.identity, generation_flags=("--different",))
            )

    def measurement(self, name: str, passed: bool = True) -> dict[str, object]:
        return {
            "schema_version": 1,
            "status": "passed" if passed else "failed",
            "phase": "startup",
            "shard_id": name,
            "identity": dataclasses.asdict(self.identity),
            "artifact_sha256": "e" * 64,
            "measurement": {
                "name": name,
                "argv": ["help"],
                "requested_samples": 1_000,
                "control_samples": [1.0] * 1_000,
                "candidate_samples": [0.9] * 1_000,
                "control_failures": 0,
                "candidate_failures": 0,
                "errors": [],
                "comparison": {
                    "control_samples": [1.0] * 1_000,
                    "candidate_samples": [0.9] * 1_000,
                    "control_p50": 1.0,
                    "control_p95": 1.0,
                    "candidate_p50": 0.9,
                    "candidate_p95": 0.9,
                    "p50_change": -0.1,
                    "p95_change": -0.1,
                    "passed": passed,
                },
                "passed": passed,
            },
        }

    def test_empty_measurements_cannot_qualify(self) -> None:
        self.assertFalse(distributed.measurements_eligible([]))

    def test_one_imported_measurement_makes_the_entire_aggregate_diagnostic(self) -> None:
        from scripts.pgso.__main__ import load_read_only_manifest

        for imported in (None, "startup", "heavy", "interactive"):
            with self.subTest(imported=imported), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                fx = root / "fx"
                fx.write_bytes(b"candidate")
                fx.chmod(0o755)
                output = root / "out"
                args = distributed._parser().parse_args([
                    "aggregate", "--output-dir", str(output), "--candidate-dir", str(root),
                    "--behavior-dir", str(root / "behavior"), "--startup-dir", str(root / "startup"),
                    "--heavy-dir", str(root / "heavy"), "--interactive-dir", str(root / "interactive"),
                ])
                evidence = {
                    "profile": {"sha256": "a" * 64, "supplements": {p.selector: {} for p in distributed.BENCHMARK_PLANS}},
                    "training": {}, "artifacts": {}, "runtime": {},
                }
                candidate = (unittest.mock.Mock(candidate_binary=fx), evidence, self.identity, hashlib.sha256(b"candidate").hexdigest())
                for phase in ("behavior", "startup", "heavy"):
                    (root / phase).mkdir()
                    row = {"diagnostic_run_id": "example-1"} if phase == imported else {}
                    (root / phase / "manifest.json").write_text(json.dumps(row))
                    if phase == imported:
                        (root / phase / "native").mkdir()
                        (root / phase / "native/manifest.json").write_text("{}")
                (root / "interactive").mkdir()
                for idx, wname in enumerate(distributed.INTERACTIVE_WORKLOADS):
                    d = root / "interactive" / wname
                    d.mkdir()
                    row: dict[str, object] = {
                        "shard_id": wname,
                        "aa_noise": {"samples": 20, "p50_change": 0.0, "p95_change": 0.0},
                    }
                    if imported == "interactive" and idx == 0:
                        row["diagnostic_run_id"] = "example-1"
                    (d / "manifest.json").write_text(json.dumps(row))
                with (unittest.mock.patch.object(distributed, "_load_candidate", return_value=candidate),
                      unittest.mock.patch.object(distributed, "aggregate_scenario_shards", return_value={}),
                      unittest.mock.patch.object(distributed, "aggregate_measurement_shards", return_value=[]) as check):
                    manifest = json.loads(distributed.run_aggregate(args).read_bytes())
                self.assertEqual(3, check.call_count)
                self.assertIs(manifest["eligible"], imported is None)
                if imported:
                    with self.assertRaisesRegex(PgsoError, "not eligible"):
                        load_read_only_manifest(output)
                else:
                    self.assertEqual(manifest, load_read_only_manifest(output))

    def test_measurement_aggregate_requires_all_passing_gates(self) -> None:
        measurements = aggregate_measurement_shards(
            (self.measurement("startup-help"), self.measurement("startup-sessions")),
            phase="startup",
            expected_names=("startup-help", "startup-sessions"),
            expected_identity=self.identity,
            expected_artifact_sha256="e" * 64,
        )

        self.assertEqual(
            ["startup-help", "startup-sessions"],
            [item["name"] for item in measurements],
        )

    def test_interactive_measurement_plan_and_aggregation_enforces_exact_sample_counts(self) -> None:
        plan = distributed.run_plan("measure", "aarch64-macos", distributed.DEFAULT_CORPUS, distributed.DEFAULT_WEIGHTS)
        planned_interactive = [
            name
            for row in plan["include"]
            for name in (row["interactive"].split(",") if row["interactive"] else ())
        ]
        self.assertEqual(set(distributed.INTERACTIVE_WORKLOADS), set(planned_interactive))

        def interactive_doc(name: str, samples: int, passed: bool = True) -> dict[str, object]:
            return {
                "schema_version": 1,
                "status": "passed" if passed else "failed",
                "phase": "interactive",
                "shard_id": name,
                "identity": dataclasses.asdict(self.identity),
                "artifact_sha256": "e" * 64,
                "aa_noise": {"samples": samples, "p50_change": 0.0, "p95_change": 0.0},
                "measurement": {
                    "name": name,
                    "argv": [],
                    "requested_samples": samples,
                    "control_samples": [0.01] * samples,
                    "candidate_samples": [0.01] * samples,
                    "control_failures": 0,
                    "candidate_failures": 0,
                    "errors": [],
                    "comparison": {"p50_change": 0.0, "p95_change": 0.0, "passed": passed},
                    "passed": passed,
                },
            }

        docs = tuple(
            interactive_doc(name, distributed.interactive_workload_samples(name))
            for name in distributed.INTERACTIVE_WORKLOADS
        )
        agg = aggregate_measurement_shards(
            docs,
            phase="interactive",
            expected_names=distributed.INTERACTIVE_WORKLOADS,
            expected_identity=self.identity,
            expected_artifact_sha256="e" * 64,
        )
        self.assertEqual(list(distributed.INTERACTIVE_WORKLOADS), [item["name"] for item in agg])

        # Old 10-round ask evidence must be rejected now that INTERACTIVE_ASK_ROUNDS = 30.
        bad_docs = tuple(
            interactive_doc(name, 10 if name == "ask-streaming-tools" else distributed.interactive_workload_samples(name))
            for name in distributed.INTERACTIVE_WORKLOADS
        )
        with self.assertRaisesRegex(PgsoError, "requires exactly 30 samples: ask-streaming-tools"):
            aggregate_measurement_shards(
                bad_docs,
                phase="interactive",
                expected_names=distributed.INTERACTIVE_WORKLOADS,
                expected_identity=self.identity,
                expected_artifact_sha256="e" * 64,
            )

    def test_measurement_aggregate_rejects_failed_gate(self) -> None:
        with self.assertRaisesRegex(PgsoError, "startup measurement shard did not pass"):
            aggregate_measurement_shards(
                (self.measurement("startup-help", passed=False),),
                phase="startup",
                expected_names=("startup-help",),
                expected_identity=self.identity,
                expected_artifact_sha256="e" * 64,
            )

    def test_heavy_aggregate_requires_production_profile_linkage(self) -> None:
        document = self.measurement("file-index-100k")
        document["phase"] = "heavy"
        measurement = dict(document["measurement"])
        measurement["requested_samples"] = 50
        measurement["control_samples"] = [1.0] * 50
        measurement["candidate_samples"] = [0.9] * 50
        document["measurement"] = measurement
        linkage = {
            "production_profile_sha256": "p" * 64,
            "benchmark_profile_sha256": "b" * 64,
            "supplement_sha256": "s" * 64,
            "selector": "file_index",
        }
        document["profile_linkage"] = linkage

        result = aggregate_measurement_shards(
            (document,),
            phase="heavy",
            expected_names=("file-index-100k",),
            expected_identity=self.identity,
            expected_artifact_sha256="e" * 64,
            expected_profile_linkage={"file-index-100k": linkage},
        )

        self.assertEqual("file-index-100k", result[0]["name"])

        document["profile_linkage"] = {**linkage, "supplement_sha256": "x" * 64}
        with self.assertRaisesRegex(PgsoError, "profile linkage mismatch"):
            aggregate_measurement_shards(
                (document,),
                phase="heavy",
                expected_names=("file-index-100k",),
                expected_identity=self.identity,
                expected_artifact_sha256="e" * 64,
                expected_profile_linkage={"file-index-100k": linkage},
            )

    def test_heavy_aggregate_requires_each_workload_s_own_sample_count(self) -> None:
        document = self.measurement("ui-activity")
        document["phase"] = "heavy"
        measurement = dict(document["measurement"])
        measurement["argv"] = []
        document["measurement"] = measurement

        result = aggregate_measurement_shards(
            (document,),
            phase="heavy",
            expected_names=("ui-activity",),
            expected_identity=self.identity,
            expected_artifact_sha256="e" * 64,
        )
        self.assertEqual("ui-activity", result[0]["name"])

        measurement["requested_samples"] = 50
        measurement["control_samples"] = [1.0] * 50
        measurement["candidate_samples"] = [0.9] * 50
        with self.assertRaisesRegex(PgsoError, "requires exactly 1000 samples: ui-activity"):
            aggregate_measurement_shards(
                (document,),
                phase="heavy",
                expected_names=("ui-activity",),
                expected_identity=self.identity,
                expected_artifact_sha256="e" * 64,
            )

    def test_measurement_aggregate_rejects_truncated_samples(self) -> None:
        document = self.measurement("startup-help")
        measurement = dict(document["measurement"])
        measurement["candidate_samples"] = [0.9] * 999
        document["measurement"] = measurement

        with self.assertRaisesRegex(PgsoError, "requires exactly 1000 samples"):
            aggregate_measurement_shards(
                (document,),
                phase="startup",
                expected_names=("startup-help",),
                expected_identity=self.identity,
                expected_artifact_sha256="e" * 64,
            )


class StartupProfileShardTests(unittest.TestCase):
    def test_each_shard_keeps_only_the_startup_scenarios_it_runs(self) -> None:
        self.assertEqual(
            ("direct-help", "direct-status"),
            shard_startup_scenarios(
                linux.STARTUP_SCENARIOS,
                ("tui-resize", "direct-status", "direct-help"),
            ),
        )
        self.assertEqual((), shard_startup_scenarios(linux.STARTUP_SCENARIOS, ("tui-resize",)))
        self.assertEqual(("direct-help",), shard_startup_scenarios(macos.STARTUP_SCENARIOS, ("direct-help",)))

    def write_shard(
        self,
        root: pathlib.Path,
        shard: str,
        profiles: dict[str, bytes],
        recorded: dict[str, str] | None = None,
    ) -> tuple[pathlib.Path, dict[str, object]]:
        directory = root / f"pgso-linux-arm64-training-sha-{shard}-attempt-1"
        (directory / "profiles" / "startup").mkdir(parents=True)
        for name, content in profiles.items():
            (directory / "profiles" / "startup" / f"{name}.profdata").write_bytes(content)
        if recorded is None:
            recorded = {
                name: hashlib.sha256(content).hexdigest()
                for name, content in profiles.items()
            }
        manifest = directory / "manifest.json"
        document: dict[str, object] = {"startup_profiles": recorded}
        manifest.write_text(json.dumps(document))
        return manifest, document

    def test_candidate_collects_every_startup_profile_from_the_shards(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            one = self.write_shard(root, "one", {"direct-help": b"help", "direct-version": b"version"})
            two = self.write_shard(root, "two", {"direct-status": b"status"})
            three = self.write_shard(root, "three", {})
            destination = root / "candidate" / "profiles" / "startup"
            hashes = collect_startup_profiles(
                (one[0], two[0], three[0]),
                (one[1], two[1], three[1]),
                ("direct-help", "direct-version", "direct-status"),
                destination,
            )
            self.assertEqual(
                ["direct-help", "direct-version", "direct-status"],
                list(hashes),
            )
            self.assertEqual(hashlib.sha256(b"status").hexdigest(), hashes["direct-status"])
            self.assertEqual(b"help", (destination / "direct-help.profdata").read_bytes())

    def test_shards_without_startup_scenarios_collect_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = pathlib.Path(temporary)
            manifest = root / "manifest.json"
            self.assertEqual(
                {},
                collect_startup_profiles((manifest,), ({},), (), root / "out"),
            )

    def test_candidate_rejects_missing_duplicate_unexpected_or_changed_profiles(self) -> None:
        cases = (
            ("missing startup profile: direct-version", [{"direct-help": b"help"}], None),
            ("duplicate startup profile: direct-help",
             [{"direct-help": b"help", "direct-version": b"v"}, {"direct-help": b"help"}], None),
            ("unexpected startup profile: direct-doctor",
             [{"direct-help": b"help", "direct-version": b"v", "direct-doctor": b"d"}], None),
            ("direct-help startup profile hash mismatch",
             [{"direct-help": b"changed", "direct-version": b"v"}],
             {"direct-help": hashlib.sha256(b"help").hexdigest(),
              "direct-version": hashlib.sha256(b"v").hexdigest()}),
        )
        for message, shards, recorded in cases:
            with self.subTest(message=message), tempfile.TemporaryDirectory() as temporary:
                root = pathlib.Path(temporary)
                written = [
                    self.write_shard(root, f"shard-{index}", profiles, recorded)
                    for index, profiles in enumerate(shards)
                ]
                with self.assertRaisesRegex(PgsoError, message):
                    collect_startup_profiles(
                        [manifest for manifest, _ in written],
                        [document for _, document in written],
                        ("direct-help", "direct-version"),
                        root / "out",
                    )



class ReadJsonTests(unittest.TestCase):
    def test_a_file_that_is_not_utf_8_is_a_pgso_error(self) -> None:
        from scripts.pgso import distributed as distributed_module

        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "manifest.json"
            path.write_bytes(b"\xff\xfe{}")
            with self.assertRaises(PgsoError) as raised:
                distributed_module._read_json(path, "seed manifest")
        self.assertIn("could not read seed manifest: ", str(raised.exception))


class DistributedBenchmarkSplitTests(unittest.TestCase):
    def test_parser_accepts_benchmark_seed_and_benchmark_relink_and_benchmarks_dir(self) -> None:
        from scripts.pgso import distributed as distributed_module

        parser = distributed_module._parser()
        seed_args = parser.parse_args([
            "benchmark-seed",
            "--selector", "file_index",
            "--output-dir", "/tmp/bseed",
            "--llvm-bin", "/tmp/llvm/bin",
        ])
        self.assertEqual("benchmark-seed", seed_args.command)
        self.assertEqual("file_index", seed_args.selector)

        relink_args = parser.parse_args([
            "benchmark-relink",
            "--selector", "file_index",
            "--benchmark-dir", "/tmp/bseed",
            "--candidate-dir", "/tmp/cand",
            "--output-dir", "/tmp/brelink",
            "--llvm-bin", "/tmp/llvm/bin",
        ])
        self.assertEqual("benchmark-relink", relink_args.command)
        self.assertEqual("file_index", relink_args.selector)

        cand_args = parser.parse_args([
            "candidate",
            "--seed-dir", "/tmp/seed",
            "--shards-dir", "/tmp/shards",
            "--benchmarks-dir", "/tmp/bseeds",
            "--output-dir", "/tmp/cand",
            "--llvm-bin", "/tmp/llvm/bin",
        ])
        self.assertEqual(pathlib.Path("/tmp/bseeds"), cand_args.benchmarks_dir)

        measure_args = parser.parse_args([
            "measure",
            "--candidate-dir", "/tmp/cand",
            "--benchmarks-dir", "/tmp/brelinks",
            "--output-dir", "/tmp/meas",
            "--heavy", "file-index",
        ])
        self.assertEqual(pathlib.Path("/tmp/brelinks"), measure_args.benchmarks_dir)

        agg_args = parser.parse_args([
            "aggregate",
            "--candidate-dir", "/tmp/cand",
            "--benchmarks-dir", "/tmp/brelinks",
            "--behavior-dir", "/tmp/beh",
            "--startup-dir", "/tmp/start",
            "--heavy-dir", "/tmp/heavy",
            "--interactive-dir", "/tmp/interactive",
            "--output-dir", "/tmp/agg",
        ])
        self.assertEqual(pathlib.Path("/tmp/brelinks"), agg_args.benchmarks_dir)

    def test_aggregate_merges_relinked_benchmarks_and_fails_closed_on_missing_or_mismatched(self) -> None:
        from scripts.pgso import distributed as distributed_module
        from scripts.pgso.qualify import BENCHMARK_PLANS

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            identity = BuildIdentity(
                source_sha="a" * 40,
                target="x86_64-linux",
                host_arch="x86_64",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                bitcode_sha256="c" * 64,
                corpus_sha256="b" * 64,
                update_channel="stable",
                generation_flags=distributed_module.GENERATION_FLAGS,
            )
            cand_hash = "e" * 64
            prod_prof_hash = "f" * 64
            cand_supplements = {}
            relink_root = root / "relinks"
            for idx, plan in enumerate(BENCHMARK_PLANS):
                ctrl_hash = f"{idx + 1}" * 64
                bench_prof_hash = f"{idx + 4}" * 64
                supp_hash = f"{idx + 7}" * 64
                cand_bin_hash = f"{chr(ord('a') + idx)}" * 64
                cand_prof_hash = f"{chr(ord('d') + idx)}" * 64
                mapped_hash = f"{chr(ord('g') + idx)}" * 64
                bc_hash = f"{idx}" * 64
                fn_name = f"fx;bench.{plan.selector}.hot"
                cand_supplements[plan.selector] = {
                    "profile_module": plan.profile_module,
                    "bitcode_sha256": bc_hash,
                    "merged_raw_profiles": 2,
                    "benchmark_profile_sha256": bench_prof_hash,
                    "control_sha256": ctrl_hash,
                    "supplement_sha256": supp_hash,
                    "normalized_counter_total": 1000,
                    "functions": {fn_name: "speed"},
                    "supplement_function_names": [fn_name],
                }
                art_dir = relink_root / f"pgso-linux-x86_64-benchmark-relink-{identity.source_sha}-{plan.selector}-attempt-1"
                art_dir.mkdir(parents=True)
                (art_dir / "manifest.json").write_text(
                    json.dumps({
                        "schema_version": 1,
                        "status": "passed",
                        "stage": "benchmark-relink-complete",
                        "selector": plan.selector,
                        "profile_module": plan.profile_module,
                        "identity": dataclasses.asdict(identity),
                        "artifact_sha256": cand_hash,
                        "production_profile_sha256": prod_prof_hash,
                        "bitcode_sha256": bc_hash,
                        "merged_raw_profiles": 2,
                        "benchmark_profile_sha256": bench_prof_hash,
                        "candidate_profile_sha256": cand_prof_hash,
                        "mapped_profile_sha256": mapped_hash,
                        "mapped_compatible_functions": 10,
                        "mapped_counter_total": 5000,
                        "control_sha256": ctrl_hash,
                        "candidate_sha256": cand_bin_hash,
                        "supplement_sha256": supp_hash,
                        "normalized_counter_total": 1000,
                        "benchmark_functions": {fn_name: "speed"},
                        "cold_pre_minsize": {
                            "applied": True,
                            "fallback": False,
                            "attempts": 2,
                            "marked_cold": 50,
                        },
                    }),
                    encoding="utf-8",
                )

            merged, cpm = distributed_module._merge_relinked_benchmark_supplements(
                cand_supplements,
                relink_root,
                expected_identity=identity,
                expected_candidate_sha256=cand_hash,
                expected_production_profile_sha256=prod_prof_hash,
            )
            self.assertEqual(set(p.selector for p in BENCHMARK_PLANS), set(merged))
            self.assertEqual("a" * 64, merged["file_index"]["candidate_sha256"])
            self.assertEqual({"fx;bench.file_index.hot": "speed"}, merged["file_index"]["benchmark_functions"])
            self.assertIn("file_index", cpm)

            # Tampered candidate artifact hash must fail closed.
            bad_manifest = next(relink_root.glob("*file_index*/manifest.json"))
            bad_doc = json.loads(bad_manifest.read_text())
            bad_doc["artifact_sha256"] = "0" * 64
            bad_manifest.write_text(json.dumps(bad_doc))
            with self.assertRaisesRegex(PgsoError, "artifact"):
                distributed_module._merge_relinked_benchmark_supplements(
                    cand_supplements,
                    relink_root,
                    expected_identity=identity,
                    expected_candidate_sha256=cand_hash,
                    expected_production_profile_sha256=prod_prof_hash,
                )

            # Missing benchmark relink manifest must fail closed.
            bad_manifest.unlink()
            with self.assertRaisesRegex(PgsoError, "missing|file_index"):
                distributed_module._merge_relinked_benchmark_supplements(
                    cand_supplements,
                    relink_root,
                    expected_identity=identity,
                    expected_candidate_sha256=cand_hash,
                    expected_production_profile_sha256=prod_prof_hash,
                )

    def test_benchmark_seed_and_relink_end_to_end_round_trip(self) -> None:
        from unittest import mock
        from scripts.pgso import distributed as distributed_module
        from scripts.pgso.pipeline import PipelinePaths
        from scripts.pgso.profile_supplement import MappedProfile
        from scripts.pgso.qualify import BENCHMARK_PLANS, BenchmarkPair

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            source_sha = "a" * 40
            identity = BuildIdentity(
                source_sha=source_sha,
                target="x86_64-linux",
                host_arch="x86_64",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                bitcode_sha256="c" * 64,
                corpus_sha256="b" * 64,
                update_channel="stable",
                generation_flags=distributed_module.GENERATION_FLAGS,
            )
            fake_tc = mock.Mock(
                target="x86_64-linux",
                host_arch="x86_64",
                zig_version="0.17.1",
                llvm_version="22.1.8",
            )

            def fake_build_pair(_tc, _repo, output_root, plan):
                pp = PipelinePaths.create(output_root, selector=plan.selector)
                pp.bitcode.write_bytes(f"BC\xc0\xde{plan.selector}".encode())
                ctrl = pp.root / "external-control" / plan.profile_module
                ctrl.parent.mkdir(parents=True, exist_ok=True)
                ctrl.write_bytes(f"ctrl-{plan.selector}".encode())
                ctrl.chmod(0o755)
                pp.merged_profile.write_bytes(f"prof-{plan.selector}".encode())
                pp.profile_use_ir.write_text(f"; ir {plan.selector}\n", encoding="utf-8")
                pp.candidate_binary.write_bytes(f"cand0-{plan.selector}".encode())
                pp.candidate_binary.chmod(0o755)
                return BenchmarkPair(
                    selector=plan.selector,
                    control_binary=ctrl,
                    candidate_binary=pp.candidate_binary,
                    bitcode_sha256=hashlib.sha256(pp.bitcode.read_bytes()).hexdigest(),
                    merged_raw_profiles=2,
                    merged_profile=pp.merged_profile,
                    profile_use_ir=pp.profile_use_ir,
                )

            seeds_root = root / "seeds"
            with (
                mock.patch.object(distributed_module.Toolchain, "discover", return_value=fake_tc),
                mock.patch.object(distributed_module, "_checkout_sha", return_value=source_sha),
                mock.patch.object(distributed_module, "build_benchmark_pair", side_effect=fake_build_pair),
            ):
                for plan in BENCHMARK_PLANS:
                    art = seeds_root / f"pgso-linux-x86_64-benchmark-seed-{source_sha}-{plan.selector}-attempt-1"
                    args = distributed_module._parser().parse_args([
                        "benchmark-seed",
                        "--selector", plan.selector,
                        "--target", "x86_64-linux",
                        "--output-dir", str(art),
                        "--llvm-bin", "/tmp/llvm/bin",
                    ])
                    distributed_module.run_benchmark_seed(args)

            loaded_seeds = distributed_module._load_benchmark_seeds(seeds_root, identity)
            self.assertEqual([p.selector for p in BENCHMARK_PLANS], list(loaded_seeds))

            # Build a minimal candidate folder matching candidate --benchmarks-dir output.
            cand_dir = root / "candidate"
            cand_paths = PipelinePaths.create(cand_dir)
            cand_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            cand_paths.control_binary.write_bytes(b"fx-ctrl")
            cand_paths.candidate_binary.write_bytes(b"fx-cand")
            cand_paths.merged_profile.write_bytes(b"fx-merged-prof")
            supp_dir = cand_paths.profiles / "supplements"
            supp_dir.mkdir(parents=True, exist_ok=True)
            cand_supplements = {}
            for plan in BENCHMARK_PLANS:
                pair = loaded_seeds[plan.selector]
                sp = supp_dir / f"{plan.selector}.proftext"
                sp.write_text(f":ir\nfx;hot.{plan.selector}\n", encoding="utf-8")
                fn = f"fx;hot.{plan.selector}"
                cand_supplements[plan.selector] = {
                    "profile_module": plan.profile_module,
                    "bitcode_sha256": pair.bitcode_sha256,
                    "merged_raw_profiles": pair.merged_raw_profiles,
                    "benchmark_profile_sha256": hashlib.sha256(pair.merged_profile.read_bytes()).hexdigest(),
                    "control_sha256": hashlib.sha256(pair.control_binary.read_bytes()).hexdigest(),
                    "supplement_sha256": hashlib.sha256(sp.read_bytes()).hexdigest(),
                    "normalized_counter_total": 1000,
                    "functions": {f"hot.{plan.selector}": "speed"},
                    "supplement_function_names": [fn],
                }
            cand_hash = hashlib.sha256(cand_paths.candidate_binary.read_bytes()).hexdigest()
            (cand_dir / "manifest.json").write_text(
                json.dumps({
                    "schema_version": 1,
                    "status": "passed",
                    "stage": "candidate-complete",
                    "eligible": False,
                    "evidence": {
                        "identity": dataclasses.asdict(identity),
                        "artifacts": {
                            "control": {"sha256": hashlib.sha256(b"fx-ctrl").hexdigest()},
                            "candidate": {"sha256": cand_hash},
                        },
                        "profile": {
                            "sha256": hashlib.sha256(b"fx-merged-prof").hexdigest(),
                            "supplements": cand_supplements,
                        },
                    },
                }),
                encoding="utf-8",
            )

            def fake_relink_one(
                _tc,
                _prod_paths,
                plan,
                linked_in,
                *,
                pair_root,
                require_production_bitcode=True,
            ):
                self.assertFalse(require_production_bitcode)
                pp = PipelinePaths.open(pair_root, selector=plan.selector)
                pp.candidate_binary.write_bytes(f"relinked-{plan.selector}".encode())
                pp.candidate_binary.chmod(0o755)
                pp.profile_use_ir.write_text(f"; relinked ir {plan.selector}\n", encoding="utf-8")
                mtxt = pp.profiles / "production.proftext"
                mprof = pp.profiles / "production.profdata"
                mtxt.write_text(":ir\n", encoding="utf-8")
                mprof.write_bytes(f"mapped-{plan.selector}".encode())
                (pp.logs / "cold-pre-minsize.json").write_text(
                    json.dumps({"applied": True, "fallback": False, "attempts": 2, "marked_cold": 40}),
                    encoding="utf-8",
                )
                return dataclasses.replace(
                    linked_in,
                    pair=dataclasses.replace(
                        linked_in.pair,
                        candidate_binary=pp.candidate_binary,
                        profile_use_ir=pp.profile_use_ir,
                        candidate_profile=mprof,
                    ),
                    mapped_profile_text=mtxt,
                    mapped_profile=MappedProfile(
                        text=":ir\n",
                        compatible_function_names=(f"hot.{plan.selector}",),
                        total_counter_value=5000,
                    ),
                )

            relinks_root = root / "relinks"
            with (
                mock.patch.object(distributed_module.Toolchain, "discover", return_value=fake_tc),
                mock.patch.object(distributed_module, "_validate_checkout"),
                mock.patch.object(distributed_module, "relink_profile_linked_benchmark", side_effect=fake_relink_one),
                mock.patch.object(
                    distributed_module,
                    "verify_supplement_functions",
                    side_effect=lambda _ir, names, **_kw: {n.split(";", 1)[1]: "speed" for n in names},
                ),
            ):
                for plan in BENCHMARK_PLANS:
                    art = relinks_root / f"pgso-linux-x86_64-benchmark-relink-{source_sha}-{plan.selector}-attempt-1"
                    args = distributed_module._parser().parse_args([
                        "benchmark-relink",
                        "--selector", plan.selector,
                        "--benchmark-dir", str(seeds_root),
                        "--candidate-dir", str(cand_dir),
                        "--output-dir", str(art),
                        "--llvm-bin", "/tmp/llvm/bin",
                    ])
                    distributed_module.run_benchmark_relink(args)

            # Verify _load_prebuilt_benchmark_pairs loads and hash-checks all 3 relinked benchmarks.
            cand_evidence = json.loads((cand_dir / "manifest.json").read_text())["evidence"]
            pairs, merged_supp = distributed_module._load_prebuilt_benchmark_pairs(
                cand_paths,
                cand_evidence,
                benchmarks_dir=relinks_root,
                expected_identity=identity,
                expected_candidate_sha256=cand_hash,
            )
            self.assertEqual([p.selector for p in BENCHMARK_PLANS], list(pairs))
            for plan in BENCHMARK_PLANS:
                self.assertEqual(
                    hashlib.sha256(f"relinked-{plan.selector}".encode()).hexdigest(),
                    merged_supp[plan.selector]["candidate_sha256"],
                )

            # Verify run_aggregate populates cold_pre_minsize['benchmarks'] (matching inline schema).
            beh_dir = root / "beh"
            beh_dir.mkdir()
            (beh_dir / "manifest.json").write_text(json.dumps({"schema_version": 1}), encoding="utf-8")
            st_dir = root / "startup"
            st_dir.mkdir()
            (st_dir / "manifest.json").write_text(json.dumps({"schema_version": 1}), encoding="utf-8")
            hv_dir = root / "heavy"
            hv_dir.mkdir()
            (hv_dir / "manifest.json").write_text(json.dumps({"schema_version": 1}), encoding="utf-8")
            inter_dir = root / "interactive"
            inter_dir.mkdir()
            for wname in distributed_module.INTERACTIVE_WORKLOADS:
                wd = inter_dir / wname
                wd.mkdir()
                (wd / "manifest.json").write_text(
                    json.dumps({"schema_version": 1, "shard_id": wname, "aa_noise": {"samples": 20, "p50_change": 0.0, "p95_change": 0.0}}),
                    encoding="utf-8",
                )
            cand_doc = json.loads((cand_dir / "manifest.json").read_text())
            cand_doc["evidence"]["artifacts"]["cold_pre_minsize"] = {
                "fx": {"applied": True, "fallback": False, "attempts": 3, "marked_cold": 100},
                "benchmarks": {},
                "any_fallback": False,
                "fallbacks": [],
            }
            cand_doc["evidence"]["artifacts"]["control"]["size"] = {"size_bytes": 100}
            cand_doc["evidence"]["artifacts"]["candidate"]["size"] = {"size_bytes": 90, "preferred_headroom_met": True}
            cand_doc["evidence"]["training"] = {"passed": True, "scenarios": []}
            (cand_dir / "manifest.json").write_text(json.dumps(cand_doc), encoding="utf-8")

            agg_out = root / "aggregate"
            agg_args = distributed_module._parser().parse_args([
                "aggregate",
                "--candidate-dir", str(cand_dir),
                "--benchmarks-dir", str(relinks_root),
                "--behavior-dir", str(beh_dir),
                "--startup-dir", str(st_dir),
                "--heavy-dir", str(hv_dir),
                "--interactive-dir", str(inter_dir),
                "--output-dir", str(agg_out),
            ])
            fake_corpus = mock.Mock(
                scenarios=(),
                candidate_scenarios=(),
                intentional_exclusions=(),
                manifest_sha256=identity.corpus_sha256,
            )
            with (
                mock.patch.object(distributed_module, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed_module, "_load_candidate", return_value=(cand_paths, cand_doc["evidence"], identity, cand_hash)),
                mock.patch.object(distributed_module, "aggregate_scenario_shards", return_value={"passed": True, "scenarios": []}),
                mock.patch.object(distributed_module, "aggregate_measurement_shards", return_value=[]),
                mock.patch.object(distributed_module, "measurements_eligible", return_value=True),
            ):
                distributed_module.run_aggregate(agg_args)
            agg_manifest = json.loads((agg_out / "manifest.json").read_text())
            agg_cpm = agg_manifest["evidence"]["artifacts"]["cold_pre_minsize"]
            self.assertNotIn("heavy", agg_cpm)
            self.assertEqual(
                sorted(p.selector for p in BENCHMARK_PLANS),
                sorted(agg_cpm["benchmarks"].keys()),
            )
            self.assertFalse(agg_cpm["any_fallback"])
            self.assertEqual([], agg_cpm["fallbacks"])

    def test_renumbered_generic_supplement_passes_relink_merge_and_load_end_to_end(self) -> None:
        from unittest import mock
        from scripts.pgso import distributed as distributed_module
        from scripts.pgso.model import BuildIdentity, PgsoError
        from scripts.pgso.pipeline import PipelinePaths
        from scripts.pgso.profile_supplement import MappedProfile
        from scripts.pgso.qualify import BENCHMARK_PLANS

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            source_sha = "b" * 40
            identity = BuildIdentity(
                source_sha=source_sha,
                target="x86_64-linux",
                host_arch="x86_64",
                update_channel="stable",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                corpus_sha256="c" * 64,
                bitcode_sha256="d" * 64,
                generation_flags=(),
            )
            fake_tc = mock.Mock(
                zig_version=identity.zig_version,
                llvm_version=identity.llvm_version,
                target=identity.target,
                host_arch=identity.host_arch,
            )
            cand_dir = root / "candidate"
            cand_paths = PipelinePaths.create(cand_dir)
            cand_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            cand_paths.control_binary.write_bytes(b"fx-ctrl")
            cand_paths.control_binary.chmod(0o755)
            cand_paths.candidate_binary.write_bytes(b"fx-cand")
            cand_paths.candidate_binary.chmod(0o755)
            cand_paths.merged_profile.write_bytes(b"fx-merged-prof")
            (cand_paths.profiles / "supplements").mkdir(parents=True, exist_ok=True)
            cand_hash = hashlib.sha256(b"fx-cand").hexdigest()
            prod_prof_hash = hashlib.sha256(b"fx-merged-prof").hexdigest()

            seeds_root = root / "seeds"
            cand_supplements = {}
            expected_bench_fns: dict[str, str] = {}
            for plan in BENCHMARK_PLANS:
                art_dir = seeds_root / f"pgso-linux-x86_64-benchmark-seed-{source_sha}-{plan.selector}-attempt-1"
                pp = PipelinePaths.create(art_dir / "heavy" / plan.selector, selector=plan.selector)
                pp.bitcode.write_bytes(f"bc-{plan.selector}".encode())
                ctrl = pp.root / "external-control" / plan.profile_module
                ctrl.parent.mkdir(parents=True, exist_ok=True)
                ctrl.write_bytes(f"ctrl-{plan.selector}".encode())
                ctrl.chmod(0o755)
                pp.merged_profile.write_bytes(f"prof-{plan.selector}".encode())
                pp.profile_use_ir.write_text(f"; ir {plan.selector}\n", encoding="utf-8")
                (art_dir / "manifest.json").write_text(
                    json.dumps({
                        "schema_version": 1,
                        "status": "passed",
                        "stage": "benchmark-seed-complete",
                        "selector": plan.selector,
                        "profile_module": plan.profile_module,
                        "identity": dataclasses.asdict(identity),
                        "bitcode_sha256": hashlib.sha256(pp.bitcode.read_bytes()).hexdigest(),
                        "control_sha256": hashlib.sha256(ctrl.read_bytes()).hexdigest(),
                        "benchmark_profile_sha256": hashlib.sha256(pp.merged_profile.read_bytes()).hexdigest(),
                        "profile_use_ir_sha256": hashlib.sha256(pp.profile_use_ir.read_bytes()).hexdigest(),
                        "merged_raw_profiles": 2,
                    }),
                    encoding="utf-8",
                )
                supp_file = cand_paths.profiles / "supplements" / f"{plan.selector}.proftext"
                supp_file.write_text(":ir\n", encoding="utf-8")
                if plan.selector == "file_index":
                    fx_fn = "core.workspace.file_index.alignBest__func_7227"
                    bench_fn = "core.workspace.file_index.alignBest__func_822"
                else:
                    fx_fn = f"hot.{plan.selector}"
                    bench_fn = f"hot.{plan.selector}"
                expected_bench_fns[plan.selector] = bench_fn
                cand_supplements[plan.selector] = {
                    "profile_module": plan.profile_module,
                    "bitcode_sha256": hashlib.sha256(pp.bitcode.read_bytes()).hexdigest(),
                    "merged_raw_profiles": 2,
                    "benchmark_profile_sha256": hashlib.sha256(pp.merged_profile.read_bytes()).hexdigest(),
                    "control_sha256": hashlib.sha256(ctrl.read_bytes()).hexdigest(),
                    "supplement_sha256": hashlib.sha256(b":ir\n").hexdigest(),
                    "normalized_counter_total": 1000,
                    "functions": {fx_fn: "speed"},
                    "supplement_function_names": [f"fx;{fx_fn}"],
                    "supplement_source_function_names": [f"{plan.profile_module};{bench_fn}"],
                }
            cand_evidence = {
                "identity": dataclasses.asdict(identity),
                "artifacts": {
                    "control": {"sha256": hashlib.sha256(b"fx-ctrl").hexdigest()},
                    "candidate": {"sha256": cand_hash},
                },
                "profile": {
                    "sha256": prod_prof_hash,
                    "supplements": cand_supplements,
                },
            }
            (cand_dir / "manifest.json").write_text(
                json.dumps({"schema_version": 1, "status": "passed", "stage": "candidate-complete", "evidence": cand_evidence}),
                encoding="utf-8",
            )

            def fake_relink_one(_tc, _prod_paths, plan, linked_in, *, pair_root, require_production_bitcode=True):
                self.assertFalse(require_production_bitcode)
                pp = PipelinePaths.open(pair_root, selector=plan.selector)
                pp.candidate_binary.write_bytes(f"relinked-{plan.selector}".encode())
                pp.candidate_binary.chmod(0o755)
                pp.profile_use_ir.write_text(f"; relinked ir {plan.selector}\n", encoding="utf-8")
                mtxt = pp.profiles / "production.proftext"
                mprof = pp.profiles / "production.profdata"
                mtxt.write_text(":ir\n", encoding="utf-8")
                mprof.write_bytes(f"mapped-{plan.selector}".encode())
                return dataclasses.replace(
                    linked_in,
                    pair=dataclasses.replace(
                        linked_in.pair,
                        candidate_binary=pp.candidate_binary,
                        profile_use_ir=pp.profile_use_ir,
                        candidate_profile=mprof,
                    ),
                    mapped_profile_text=mtxt,
                    mapped_profile=MappedProfile(
                        text=":ir\n",
                        compatible_function_names=(expected_bench_fns[plan.selector],),
                        total_counter_value=5000,
                    ),
                )

            relinks_root = root / "relinks"
            fake_corpus = mock.Mock(
                scenarios=(),
                candidate_scenarios=(),
                intentional_exclusions=(),
                manifest_sha256=identity.corpus_sha256,
            )
            with (
                mock.patch.object(distributed_module, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed_module, "_load_candidate", return_value=(cand_paths, cand_evidence, identity, cand_hash)),
                mock.patch.object(distributed_module.Toolchain, "discover", return_value=fake_tc),
                mock.patch.object(distributed_module, "_validate_checkout"),
                mock.patch.object(distributed_module, "relink_profile_linked_benchmark", side_effect=fake_relink_one),
                mock.patch.object(
                    distributed_module,
                    "verify_supplement_functions",
                    side_effect=lambda _ir, names, **_kw: {n.split(";", 1)[1]: "speed" for n in names},
                ),
            ):
                for plan in BENCHMARK_PLANS:
                    art = relinks_root / f"pgso-linux-x86_64-benchmark-relink-{source_sha}-{plan.selector}-attempt-1"
                    args = distributed_module._parser().parse_args([
                        "benchmark-relink",
                        "--selector", plan.selector,
                        "--benchmark-dir", str(seeds_root),
                        "--candidate-dir", str(cand_dir),
                        "--output-dir", str(art),
                        "--llvm-bin", "/tmp/llvm/bin",
                    ])
                    distributed_module.run_benchmark_relink(args)

            loaded_seeds = distributed_module._load_benchmark_seeds(seeds_root, identity)
            for plan in BENCHMARK_PLANS:
                self.assertIsNotNone(loaded_seeds[plan.selector].bitcode)
                self.assertTrue(loaded_seeds[plan.selector].bitcode.is_file())

            merged, _cpm = distributed_module._merge_relinked_benchmark_supplements(
                cand_supplements,
                relinks_root,
                expected_identity=identity,
                expected_candidate_sha256=cand_hash,
                expected_production_profile_sha256=prod_prof_hash,
            )
            self.assertEqual(
                {"core.workspace.file_index.alignBest__func_7227": "speed"},
                merged["file_index"]["functions"],
            )
            self.assertEqual(
                {"core.workspace.file_index.alignBest__func_822": "speed"},
                merged["file_index"]["benchmark_functions"],
            )
            self.assertEqual(
                ["fx;core.workspace.file_index.alignBest__func_7227"],
                merged["file_index"]["supplement_function_names"],
            )
            self.assertEqual(
                ["file-index-bench;core.workspace.file_index.alignBest__func_822"],
                merged["file_index"]["supplement_source_function_names"],
            )

            pairs, loaded_supp = distributed_module._load_prebuilt_benchmark_pairs(
                cand_paths,
                cand_evidence,
                benchmarks_dir=relinks_root,
                expected_identity=identity,
                expected_candidate_sha256=cand_hash,
            )
            self.assertEqual(sorted(p.selector for p in BENCHMARK_PLANS), sorted(pairs))
            self.assertEqual(merged["file_index"], loaded_supp["file_index"])

            # Tampered benchmark function name must still fail closed.
            fi_manifest = relinks_root / f"pgso-linux-x86_64-benchmark-relink-{source_sha}-file_index-attempt-1" / "manifest.json"
            fi_doc = json.loads(fi_manifest.read_text(encoding="utf-8"))
            fi_doc["benchmark_functions"] = {"core.workspace.file_index.alignBest__func_999": "speed"}
            fi_manifest.write_text(json.dumps(fi_doc), encoding="utf-8")
            with self.assertRaisesRegex(PgsoError, "benchmark candidate functions are invalid: file_index"):
                distributed_module._merge_relinked_benchmark_supplements(
                    cand_supplements,
                    relinks_root,
                    expected_identity=identity,
                    expected_candidate_sha256=cand_hash,
                    expected_production_profile_sha256=prod_prof_hash,
                )


class DifferentialAndRefreshRegressionTests(unittest.TestCase):
    def _write_candidate_without_relinked_benchmarks(
        self,
        root: pathlib.Path,
        identity: object,
    ) -> tuple[pathlib.Path, str, str, dict[str, object]]:
        import dataclasses
        from scripts.pgso.pipeline import PipelinePaths
        from scripts.pgso.qualify import BENCHMARK_PLANS

        cand_dir = root / "candidate"
        paths = PipelinePaths.create(cand_dir)
        paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
        paths.control_binary.write_bytes(b"control")
        paths.control_binary.chmod(0o755)
        paths.candidate_binary.write_bytes(b"candidate")
        paths.candidate_binary.chmod(0o755)
        paths.merged_profile.write_bytes(b"profile")
        ctrl_sha = hashlib.sha256(b"control").hexdigest()
        cand_sha = hashlib.sha256(b"candidate").hexdigest()
        prof_sha = hashlib.sha256(b"profile").hexdigest()
        # Matches profile_linked_benchmark_fx_evidence when benchmarks relink separately.
        supplements = {
            plan.selector: {
                "profile_module": plan.profile_module,
                "functions": {"f": "speed"},
            }
            for plan in BENCHMARK_PLANS
        }
        evidence: dict[str, object] = {
            "identity": dataclasses.asdict(identity),
            "runtime": {},
            "training": {"passed": 1, "failed": 0, "skipped": 0, "merged_raw_profiles": 1, "results": []},
            "artifacts": {
                "control": {"sha256": ctrl_sha, "size_bytes": 7},
                "candidate": {"sha256": cand_sha, "size": {"size_bytes": 9, "preferred_headroom_met": True}},
            },
            "profile": {"sha256": prof_sha, "size_bytes": 7, "supplements": supplements},
        }
        (cand_dir / "manifest.json").write_text(
            json.dumps({
                "schema_version": 1,
                "status": "passed",
                "stage": "candidate-complete",
                "eligible": False,
                "evidence": evidence,
            }),
            encoding="utf-8",
        )
        return cand_dir, ctrl_sha, cand_sha, evidence

    def test_run_differential_shard_does_not_require_relinked_benchmarks(self) -> None:
        from unittest import mock
        from scripts.pgso.differential import DifferentialResult, ScenarioDiffResult
        from scripts.pgso.model import BuildIdentity

        identity = BuildIdentity(
            source_sha="a" * 40,
            target="aarch64-linux",
            host_arch="aarch64",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            bitcode_sha256="b" * 64,
            corpus_sha256="c" * 64,
            update_channel="stable",
            generation_flags=(),
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            cand_dir, ctrl_sha, cand_sha, _evidence = self._write_candidate_without_relinked_benchmarks(root, identity)
            out_dir = root / "diff-out"
            args = distributed._parser().parse_args([
                "differential",
                "--candidate-dir", str(cand_dir),
                "--output-dir", str(out_dir),
            ])
            fake_corpus = mock.Mock(manifest_sha256=identity.corpus_sha256)
            diff_result = DifferentialResult(
                status="passed",
                passed=1,
                failed=0,
                results=(ScenarioDiffResult("direct-help", "passed", 0.1, 0.1, ()),),
            )
            with (
                mock.patch.object(distributed, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed, "_validate_checkout"),
                mock.patch.object(distributed, "_require_version", return_value=pathlib.Path("/usr/bin/bun")),
                mock.patch.object(distributed, "run_differential_corpus", return_value=diff_result) as run_diff,
            ):
                manifest_path = distributed.run_differential_shard(args)
            run_diff.assert_called_once()
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual("passed", manifest["status"])
            self.assertEqual("differential", manifest["phase"])
            self.assertEqual(ctrl_sha, manifest["control_sha256"])
            self.assertEqual(cand_sha, manifest["artifact_sha256"])

    def test_run_aggregate_accepts_candidate_scenarios_in_differential_with_behavior_dir(self) -> None:
        import dataclasses
        from unittest import mock
        from scripts.pgso.model import BuildIdentity
        from scripts.pgso.pipeline import PipelinePaths

        identity = BuildIdentity(
            source_sha="a" * 40,
            target="aarch64-linux",
            host_arch="aarch64",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            bitcode_sha256="b" * 64,
            corpus_sha256="c" * 64,
            update_channel="stable",
            generation_flags=(),
        )
        train = mock.Mock()
        train.name = "direct-help"
        verify = mock.Mock()
        verify.name = "verify-toolbox"
        fake_corpus = mock.Mock(
            manifest_path=pathlib.Path("scripts/pgso/corpus.json"),
            manifest_sha256=identity.corpus_sha256,
            intentional_exclusions=(),
            scenarios=(train,),
            verification_scenarios=(verify,),
            candidate_scenarios=(train, verify),
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            cand_dir, ctrl_sha, cand_sha, evidence = self._write_candidate_without_relinked_benchmarks(root, identity)
            cand_paths = PipelinePaths.open(cand_dir)
            beh_dir = root / "behavior"
            diff_dir = root / "diff"
            st_dir = root / "startup"
            hv_dir = root / "heavy"
            for folder in (beh_dir, diff_dir, st_dir, hv_dir):
                folder.mkdir()
            beh_manifest = {
                "schema_version": 1,
                "status": "passed",
                "phase": "behavior",
                "shard_id": "behavior-01",
                "identity": dataclasses.asdict(identity),
                "artifact_sha256": cand_sha,
                "assigned_scenarios": ["direct-help", "verify-toolbox"],
                "result": {
                    "passed": 2,
                    "failed": 0,
                    "skipped": 0,
                    "merged_raw_profiles": 0,
                    "results": [
                        {"name": "direct-help", "status": "passed", "elapsed_seconds": 0.1, "raw_profiles": 0, "error": None},
                        {"name": "verify-toolbox", "status": "passed", "elapsed_seconds": 0.2, "raw_profiles": 0, "error": None},
                    ],
                },
            }
            (beh_dir / "manifest.json").write_text(json.dumps(beh_manifest), encoding="utf-8")
            (st_dir / "manifest.json").write_text("{}", encoding="utf-8")
            (hv_dir / "manifest.json").write_text("{}", encoding="utf-8")

            def make_diff(names: tuple[str, ...]) -> dict[str, object]:
                return {
                    "schema_version": 1,
                    "status": "passed",
                    "phase": "differential",
                    "identity": dataclasses.asdict(identity),
                    "control_sha256": ctrl_sha,
                    "artifact_sha256": cand_sha,
                    "passed": len(names),
                    "failed": 0,
                    "results": [
                        {"name": name, "status": "passed", "control_elapsed_seconds": 0.1, "candidate_elapsed_seconds": 0.1, "mismatches": 0, "error": None}
                        for name in names
                    ],
                }

            (diff_dir / "manifest.json").write_text(json.dumps(make_diff(("direct-help", "verify-toolbox"))), encoding="utf-8")
            inter_dir = root / "interactive"
            inter_dir.mkdir()
            for wname in distributed.INTERACTIVE_WORKLOADS:
                wd = inter_dir / wname
                wd.mkdir()
                (wd / "manifest.json").write_text(
                    json.dumps({"schema_version": 1, "shard_id": wname, "aa_noise": {"samples": 20, "p50_change": 0.0, "p95_change": 0.0}}),
                    encoding="utf-8",
                )
            out_dir = root / "agg-ok"
            args = distributed._parser().parse_args([
                "aggregate",
                "--candidate-dir", str(cand_dir),
                "--behavior-dir", str(beh_dir),
                "--differential-dir", str(diff_dir),
                "--startup-dir", str(st_dir),
                "--heavy-dir", str(hv_dir),
                "--interactive-dir", str(inter_dir),
                "--output-dir", str(out_dir),
            ])
            with (
                mock.patch.object(distributed, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed, "_load_candidate", return_value=(cand_paths, evidence, identity, cand_sha)),
                mock.patch.object(distributed, "aggregate_measurement_shards", return_value=[]),
            ):
                manifest_path = distributed.run_aggregate(args)
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual("passed", manifest["status"])
            self.assertEqual(2, manifest["evidence"]["differential"]["passed"])
            self.assertEqual(2, manifest["evidence"]["corpus"]["candidate"]["passed"])
            self.assertEqual(set(distributed.INTERACTIVE_WORKLOADS), set(manifest["evidence"]["aa_noise"]["interactive"].keys()))

            # Missing the verification scenario in differential must still fail closed.
            (diff_dir / "manifest.json").write_text(json.dumps(make_diff(("direct-help",))), encoding="utf-8")
            args_missing = distributed._parser().parse_args([
                "aggregate",
                "--candidate-dir", str(cand_dir),
                "--behavior-dir", str(beh_dir),
                "--differential-dir", str(diff_dir),
                "--startup-dir", str(st_dir),
                "--heavy-dir", str(hv_dir),
                "--interactive-dir", str(inter_dir),
                "--output-dir", str(root / "agg-missing"),
            ])
            with (
                mock.patch.object(distributed, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed, "_load_candidate", return_value=(cand_paths, evidence, identity, cand_sha)),
                mock.patch.object(distributed, "aggregate_measurement_shards", return_value=[]),
                self.assertRaisesRegex(PgsoError, "differential scenarios"),
            ):
                distributed.run_aggregate(args_missing)

    def test_nightly_macos_stale_refresh_uploads_startup_lists(self) -> None:
        workflow = (REPO_ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
        for job_id in ("pgso-stale-linux-arm64-refresh", "pgso-stale-macos-arm64-refresh"):
            upload = first_upload_step(_job(workflow, job_id))
            with self.subTest(job=job_id):
                self.assertIn("fx-pgso-refresh/logs/startup-exempt.txt\n", upload)
                self.assertIn("fx-pgso-refresh/logs/startup-order.txt\n", upload)

    def test_no_merge_passes_allowed_functions_from_production_proftext_when_present(self) -> None:
        from unittest import mock
        from scripts.pgso import __main__ as pgso_main
        from scripts.pgso.model import BuildIdentity
        from scripts.pgso.pipeline import PipelinePaths

        proftext = (
            ":ir\n\n"
            "fx;shared_fn\n"
            "# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n5\n\n"
            "fx;startup_cold\n"
            "# Func Hash:\n2\n# Num Counters:\n1\n# Counter Values:\n1\n"
        )

        class _Stop(Exception):
            pass

        for write_proftext in (True, False):
            with self.subTest(caller="distributed", write_proftext=write_proftext), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                seed_paths = PipelinePaths.create(root / "seed")
                seed_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
                seed_paths.control_binary.write_bytes(b"ctrl")
                seed_paths.merged_profile.write_bytes(b"prof")
                seed_paths.bitcode.write_bytes(b"BC\xc0\xde")
                bench_prof = root / "bench.profdata"
                bench_prof.write_bytes(b"bench")
                shards_dir = root / "shards"
                shards_dir.mkdir()
                shard_prof = shards_dir / "profile.profdata"
                shard_prof.write_bytes(b"shard")
                shard_doc = {"profile_sha256": hashlib.sha256(b"shard").hexdigest()}
                shard_manifest = shards_dir / "manifest.json"
                shard_manifest.write_text(json.dumps(shard_doc), encoding="utf-8")

                identity = BuildIdentity(
                    source_sha="a" * 40,
                    target="aarch64-linux",
                    host_arch="aarch64",
                    zig_version="0.17.1",
                    llvm_version="22.1.8",
                    bitcode_sha256=hashlib.sha256(b"BC\xc0\xde").hexdigest(),
                    corpus_sha256="c" * 64,
                    update_channel="stable",
                    generation_flags=(),
                )
                seed_evidence = {"instrumented": {"sha256": "d" * 64}}
                fake_tc = mock.Mock(
                    target="aarch64-linux",
                    platform=mock.Mock(
                        STARTUP_SCENARIOS=("direct-help",),
                        STARTUP_EXCLUDE_SCENARIOS=("direct-help",),
                    ),
                )
                fake_corpus = mock.Mock(scenarios=(), manifest_sha256=identity.corpus_sha256)
                linked = {"file_index": mock.Mock(pair=mock.Mock(merged_profile=bench_prof))}
                captured: list[dict[str, object]] = []

                def fake_exempt(_tc, paths, *_args, **_kwargs):
                    if write_proftext:
                        (paths.logs / "production.proftext").write_text(proftext, encoding="utf-8")
                    return {}

                def fake_no_merge(_tc, _paths, **kwargs):
                    captured.append(kwargs)
                    raise _Stop()

                args = distributed._parser().parse_args([
                    "candidate",
                    "--seed-dir", str(root / "seed"),
                    "--shards-dir", str(shards_dir),
                    "--output-dir", str(root / "out"),
                    "--llvm-bin", "/tmp/llvm/bin",
                ])
                with (
                    mock.patch.object(distributed, "load_corpus", return_value=fake_corpus),
                    mock.patch.object(distributed, "_load_seed", return_value=(seed_paths, seed_evidence, identity)),
                    mock.patch.object(distributed.Toolchain, "discover", return_value=fake_tc),
                    mock.patch.object(distributed, "_validate_toolchain"),
                    mock.patch.object(distributed, "aggregate_scenario_shards", return_value={}),
                    mock.patch.object(distributed, "merge_profile_batch", return_value=1),
                    mock.patch.object(distributed, "collect_startup_profiles", return_value={}),
                    mock.patch.object(distributed, "build_profile_linked_benchmarks", return_value=linked),
                    mock.patch.object(distributed, "exempt_cold_startup_functions", side_effect=fake_exempt),
                    mock.patch.object(distributed, "collect_no_merge_functions", side_effect=fake_no_merge),
                    self.assertRaises(_Stop),
                ):
                    distributed.run_candidate(args)
                self.assertEqual(1, len(captured))
                if write_proftext:
                    self.assertEqual({"shared_fn", "startup_cold"}, captured[0]["allowed_functions"])
                else:
                    self.assertNotIn("allowed_functions", captured[0])

            with self.subTest(caller="__main__", write_proftext=write_proftext), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                control = root / "ctrl"
                control.write_bytes(b"ctrl")
                bench_prof = root / "bench.profdata"
                bench_prof.write_bytes(b"bench")
                corpus_path = root / "corpus.json"
                corpus_path.write_text("{}", encoding="utf-8")
                llvm_bin = root / "llvm"
                llvm_bin.mkdir()
                fake_tc = mock.Mock(
                    target="aarch64-macos",
                    host_arch="arm64",
                    zig_version="0.17.1",
                    llvm_version="22.1.8",
                    platform=mock.Mock(
                        STARTUP_SCENARIOS=("direct-help",),
                        STARTUP_EXCLUDE_SCENARIOS=("direct-help",),
                        read_control_identity=mock.Mock(return_value={}),
                    ),
                )
                fake_corpus = mock.Mock(manifest_sha256="c" * 64)
                linked = {"file_index": mock.Mock(pair=mock.Mock(merged_profile=bench_prof))}
                captured = []

                def fake_exempt(_tc, paths, *_args, **_kwargs):
                    if write_proftext:
                        (paths.logs / "production.proftext").write_text(proftext, encoding="utf-8")
                    return {}

                def fake_no_merge(_tc, _paths, **kwargs):
                    captured.append(kwargs)
                    raise _Stop()

                def fake_merge(_tc, _raw, merged, _log):
                    merged.write_bytes(b"merged")
                    return 1

                def fake_corpus_run(_corpus, _bin, _raw, _merged, **_kwargs):
                    return mock.Mock(merged_raw_profiles=1)

                args = pgso_main.parse_args([
                    "train",
                    "--llvm-bin", str(llvm_bin),
                    "--output-dir", str(root / "out"),
                    "--target", "aarch64-macos",
                    "--corpus", str(corpus_path),
                ])
                with contextlib.ExitStack() as stack:
                    for cm in (
                        mock.patch.object(pgso_main, "build_workers", return_value=1),
                        mock.patch.object(pgso_main.Toolchain, "discover", return_value=fake_tc),
                        mock.patch.object(pgso_main, "_runtime_versions", return_value=(pathlib.Path("bun"), pathlib.Path("hyperfine"), {})),
                        mock.patch.object(pgso_main, "load_corpus", return_value=fake_corpus),
                        mock.patch.object(pgso_main, "_git_output", side_effect=["a" * 40, ""]),
                        mock.patch.object(pgso_main, "build_control_and_bitcode", return_value=(control, "b" * 64)),
                        mock.patch.object(pgso_main, "emit_bitcode", return_value="b" * 64),
                        mock.patch.object(pgso_main, "build_instrumented", return_value=()),
                        mock.patch.object(pgso_main, "merge_profile_batch", side_effect=fake_merge),
                        mock.patch.object(pgso_main, "read_sha256", return_value="e" * 64),
                        mock.patch.object(pgso_main, "profile_evidence", return_value={}),
                        mock.patch.object(pgso_main, "run_corpus", side_effect=fake_corpus_run),
                        mock.patch.object(pgso_main, "_profile_summary", return_value="summary"),
                        mock.patch.object(pgso_main.dataclasses, "asdict", return_value={}),
                        mock.patch.object(pgso_main, "build_profile_linked_benchmarks", return_value=linked),
                        mock.patch.object(pgso_main, "exempt_cold_startup_functions", side_effect=fake_exempt),
                        mock.patch.object(pgso_main, "collect_no_merge_functions", side_effect=fake_no_merge),
                    ):
                        stack.enter_context(cm)
                    with self.assertRaises(_Stop):
                        pgso_main.run_command(args)
                self.assertEqual(1, len(captured))
                if write_proftext:
                    self.assertEqual({"shared_fn", "startup_cold"}, captured[0]["allowed_functions"])
                else:
                    self.assertNotIn("allowed_functions", captured[0])

    def test_distributed_candidate_and_heavy_relink_cold_pre_minsize_callers(self) -> None:
        from unittest import mock
        from scripts.pgso import pipeline, qualify
        from scripts.pgso.model import BuildIdentity
        from scripts.pgso.pipeline import PipelinePaths

        class _Stop(Exception):
            pass

        # 1. Full distributed mode (distributed.py:2003): selector="fx" must keep cold-pre-minsize off.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            seed_paths = PipelinePaths.create(root / "seed")
            seed_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            seed_paths.control_binary.write_bytes(b"ctrl")
            seed_paths.merged_profile.write_bytes(b"prof")
            seed_paths.bitcode.write_bytes(b"BC\xc0\xde")
            bench_prof = root / "bench.profdata"
            bench_prof.write_bytes(b"bench")
            shards_dir = root / "shards"
            shards_dir.mkdir()
            (shards_dir / "profile.profdata").write_bytes(b"shard")
            (shards_dir / "manifest.json").write_text(
                json.dumps({"profile_sha256": hashlib.sha256(b"shard").hexdigest()}),
                encoding="utf-8",
            )
            identity = BuildIdentity(
                source_sha="a" * 40,
                target="aarch64-linux",
                host_arch="aarch64",
                zig_version="0.17.1",
                llvm_version="22.1.8",
                bitcode_sha256=hashlib.sha256(b"BC\xc0\xde").hexdigest(),
                corpus_sha256="c" * 64,
                update_channel="stable",
                generation_flags=(),
            )
            seed_evidence = {"instrumented": {"sha256": "d" * 64}, "control": {"sha256": "e" * 64}}
            fake_tc = mock.Mock(
                target="aarch64-linux",
                platform=mock.Mock(
                    STARTUP_SCENARIOS=("direct-help",),
                    STARTUP_EXCLUDE_SCENARIOS=("direct-help",),
                    control_identity_from_evidence=mock.Mock(return_value={"arch": "aarch64"}),
                ),
            )
            fake_corpus = mock.Mock(scenarios=(), manifest_sha256=identity.corpus_sha256)
            linked = {"file_index": mock.Mock(pair=mock.Mock(merged_profile=bench_prof))}
            seen_fx: list[tuple[str, bool]] = []

            def fake_apply(_tc, paths, _sha, **kwargs):
                explicit = kwargs.get("enable_cold_pre_minsize")
                effective = (
                    pipeline.cold_pre_minsize_enabled(paths.selector)
                    if explicit is None
                    else explicit
                )
                seen_fx.append((paths.selector, bool(effective)))
                raise _Stop()

            args = distributed._parser().parse_args([
                "candidate",
                "--seed-dir", str(root / "seed"),
                "--shards-dir", str(shards_dir),
                "--output-dir", str(root / "out"),
                "--llvm-bin", "/tmp/llvm/bin",
            ])
            with (
                mock.patch.object(distributed, "load_corpus", return_value=fake_corpus),
                mock.patch.object(distributed, "_load_seed", return_value=(seed_paths, seed_evidence, identity)),
                mock.patch.object(distributed.Toolchain, "discover", return_value=fake_tc),
                mock.patch.object(distributed, "_validate_toolchain"),
                mock.patch.object(distributed, "aggregate_scenario_shards", return_value={}),
                mock.patch.object(distributed, "merge_profile_batch", return_value=1),
                mock.patch.object(distributed, "collect_startup_profiles", return_value={}),
                mock.patch.object(distributed, "build_profile_linked_benchmarks", return_value=linked),
                mock.patch.object(distributed, "exempt_cold_startup_functions", return_value={}),
                mock.patch.object(distributed, "collect_no_merge_functions", return_value=None),
                mock.patch.object(distributed, "collect_cold_rodata_exclude_functions", return_value=None),
                mock.patch.object(distributed, "apply_profile", side_effect=fake_apply),
                self.assertRaises(_Stop),
            ):
                distributed.run_candidate(args)
            self.assertEqual([("fx", False)], seen_fx)

        # 2. Heavy benchmark relink (qualify.py:1111): selector="ui_activity" must keep cold-pre-minsize on.
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            prod_paths = PipelinePaths.create(root / "prod")
            prod_paths.merged_profile.write_bytes(b"prod-prof")
            pair_paths = PipelinePaths.create(root / "prod/heavy/ui_activity", selector="ui_activity")
            pair_paths.bitcode.write_bytes(b"BC\xc0\xde")
            plan = next(p for p in qualify.BENCHMARK_PLANS if p.selector == "ui_activity")
            pair = qualify.BenchmarkPair(
                selector=plan.selector,
                control_binary=pair_paths.control_binary,
                candidate_binary=pair_paths.candidate_binary,
                bitcode_sha256=hashlib.sha256(b"BC\xc0\xde").hexdigest(),
                merged_raw_profiles=1,
                merged_profile=pair_paths.merged_profile,
                profile_use_ir=pair_paths.profile_use_ir,
                candidate_profile=pair_paths.merged_profile,
                bitcode=pair_paths.bitcode,
            )
            supp_path = root / "supp.proftext"
            supp_path.write_text("", encoding="utf-8")
            supp = qualify.ProfileSupplement(
                text="",
                function_names=("fx;ui.activity.step",),
                total_counter_value=10,
                source_function_names=(f"{plan.profile_module};ui.activity.step",),
            )
            linked_bench = qualify.ProfileLinkedBenchmark(pair=pair, supplement_path=supp_path, supplement=supp)
            seen_heavy: list[tuple[str, bool]] = []

            def fake_heavy_apply(_tc, paths, _sha, **kwargs):
                explicit = kwargs.get("enable_cold_pre_minsize")
                effective = (
                    pipeline.cold_pre_minsize_enabled(paths.selector)
                    if explicit is None
                    else explicit
                )
                seen_heavy.append((paths.selector, bool(effective)))
                raise _Stop()

            mapped = mock.Mock(compatible_function_names=("ui.activity.step",))
            with (
                mock.patch.object(qualify, "create_mapped_benchmark_profile", return_value=mapped),
                mock.patch.object(qualify, "apply_profile", side_effect=fake_heavy_apply),
                self.assertRaises(_Stop),
            ):
                qualify.relink_profile_linked_benchmark(mock.Mock(), prod_paths, plan, linked_bench)
            self.assertEqual([("ui_activity", True)], seen_heavy)


if __name__ == "__main__":
    unittest.main()
