from __future__ import annotations

import contextlib
import dataclasses
import io
import json
import os
import pathlib
import tempfile
import threading
import types
import unittest
from unittest import mock

from scripts.pgso import linux, macos, runner
from scripts.pgso.model import PgsoError
from scripts.pgso.pipeline import PipelinePaths
from scripts.pgso.profile_supplement import MappedProfile, ProfileSupplement
from scripts.pgso.qualify import (
    BENCHMARK_PLANS,
    MAXIMUM_REGRESSION,
    STARTUP_COMMANDS,
    BenchmarkPair,
    EvidenceRecorder,
    ProfileLinkedBenchmark,
    _read_hyperfine_samples,
    _round_runs,
    build_benchmark_pair,
    build_external_o2_control,
    build_profile_linked_benchmarks,
    compare_samples,
    heavy_workload_samples,
    heavy_workload_maximum_regression,
    measure_alternating,
    measure_heavy_workloads,
    measure_startup,
    measurement_payload,
    percentile,
    profile_linked_benchmark_evidence,
    relink_profile_linked_benchmarks,
    select_benchmark_plans,
    select_startup_commands,
)
from scripts.pgso.runner import CommandResult


class PgsoQualificationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(
            prefix="fx-pgso-qualify-"
        )
        self.root = pathlib.Path(self.temporary_directory.name)

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def fake_startup_runner(
        self,
        *,
        hyperfine: pathlib.Path,
        control: pathlib.Path,
        candidate: pathlib.Path,
        candidate_seconds=lambda export_path: 0.9,
        control_times=None,
        round_cpu=None,
        probe_seconds: float = 0.0015,
    ):
        calls: list[tuple[str, ...]] = []

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            calls.append(command)
            if command[0] != str(hyperfine):
                return CommandResult(command, 0, "output\n", "", 0.01)
            if command == (str(hyperfine), "--version"):
                return CommandResult(command, 0, "hyperfine 1.20.0\n", "", probe_seconds)

            export_path = pathlib.Path(
                command[command.index("--export-json") + 1]
            )
            runs = int(command[command.index("--runs") + 1])
            results = []
            for index, argument in enumerate(command):
                if argument != "--command-name":
                    continue
                label = command[index + 1]
                binary = command[index + 2].split(" ", 1)[0]
                if label == "control":
                    self.assertEqual(str(self.measured_copy("control", control)), binary)
                    times = (
                        list(control_times(export_path, runs))
                        if control_times is not None
                        else [1.0] * runs
                    )
                else:
                    self.assertEqual("candidate", label)
                    self.assertEqual(str(self.measured_copy("candidate", candidate)), binary)
                    times = [candidate_seconds(export_path)] * runs
                entry: dict[str, object] = {"command": label, "times": times}
                if round_cpu is not None:
                    user_s, sys_s = round_cpu(export_path, label)
                    entry["user"] = user_s
                    entry["system"] = sys_s
                results.append(entry)
            export_path.parent.mkdir(parents=True, exist_ok=True)
            export_path.write_text(json.dumps({"results": results}))
            return CommandResult(command, 0, "", "", 0.01)

        return calls, fake_run

    def measured_copy(self, label: str, binary: pathlib.Path) -> pathlib.Path:
        return self.root / "measurements" / "binaries" / label / binary.name

    def write_hyperfine_export(self, results) -> pathlib.Path:
        path = self.root / "hyperfine.json"
        path.write_text(json.dumps({"results": results}))
        return path

    def test_percentile_uses_nearest_rank(self) -> None:
        samples = tuple(float(value) for value in range(1, 101))

        self.assertEqual(50.0, percentile(samples, 0.50))
        self.assertEqual(95.0, percentile(samples, 0.95))

    def test_production_plans_cover_four_startup_and_six_heavy_workloads(self) -> None:
        # fx doctor waits on network checks, so it is not a startup command.
        self.assertEqual(
            ("help", "version", "status", "sessions"),
            tuple(name for name, _argv in STARTUP_COMMANDS),
        )
        workload_names = tuple(
            workload.name
            for plan in BENCHMARK_PLANS
            for workload in plan.workloads
        )
        self.assertEqual(
            (
                "file-index-100k",
                "ui-activity",
                "approval-transcript",
                "approval-diff",
                "approval-combined",
                "approval-payload",
            ),
            workload_names,
        )
        self.assertEqual(
            ("file_index", "ui_activity", "approval_review"),
            tuple(plan.selector for plan in BENCHMARK_PLANS),
        )
        self.assertEqual(
            (
                "file-index-bench",
                "ui-activity-progress-bench",
                "approval-review-bench",
            ),
            tuple(plan.profile_module for plan in BENCHMARK_PLANS),
        )
        self.assertTrue(all(plan.function_prefixes for plan in BENCHMARK_PLANS))
        ui_plan = next(plan for plan in BENCHMARK_PLANS if plan.selector == "ui_activity")
        self.assertIn("core.agent.presentation.inline_render.", ui_plan.function_prefixes)
        self.assertIn("core.shared.link_rows.", ui_plan.function_prefixes)

    def test_benchmark_plan_function_prefixes_match_existing_source_modules(self) -> None:
        repo_src = pathlib.Path(__file__).resolve().parents[3] / "src"
        missing: list[str] = []
        for plan in BENCHMARK_PLANS:
            for prefix in plan.function_prefixes:
                self.assertTrue(prefix.endswith("."), f"{plan.selector}: {prefix}")
                rel = prefix.rstrip(".").replace(".", "/")
                zig_file = repo_src / f"{rel}.zig"
                zig_dir = repo_src / rel
                has_dir = zig_dir.is_dir() and any(zig_dir.glob("*.zig"))
                if not zig_file.is_file() and not has_dir:
                    missing.append(f"{plan.selector}:{prefix}")
        self.assertEqual([], missing, f"stale benchmark function_prefixes: {missing}")
        approval_plan = next(
            plan for plan in BENCHMARK_PLANS if plan.selector == "approval_review"
        )
        self.assertIn("core.terminal.engine.", approval_plan.function_prefixes)
        self.assertNotIn("core.terminal.vt_emulator.", approval_plan.function_prefixes)

    def test_startup_selection_returns_only_the_assigned_command(self) -> None:
        selected = select_startup_commands(("sessions",))

        self.assertEqual((("sessions", ("sessions", "--json")),), selected)

    def test_startup_selection_rejects_an_unknown_command(self) -> None:
        with self.assertRaisesRegex(PgsoError, "unknown startup command: missing"):
            select_startup_commands(("missing",))

    def test_heavy_selection_keeps_only_the_assigned_workload(self) -> None:
        selected = select_benchmark_plans(("approval-diff",))

        self.assertEqual(1, len(selected))
        self.assertEqual("approval_review", selected[0].selector)
        self.assertEqual(("approval-diff",), tuple(item.name for item in selected[0].workloads))

    def test_heavy_selection_rejects_duplicate_assignments(self) -> None:
        with self.assertRaisesRegex(PgsoError, "duplicate heavy workload"):
            select_benchmark_plans(("ui-activity", "ui-activity"))

    def test_comparison_requires_fifty_samples_per_artifact(self) -> None:
        with self.assertRaisesRegex(PgsoError, "at least 50"):
            compare_samples((1.0,) * 49, (1.0,) * 50)

    def test_comparison_accepts_the_boundary_and_rejects_either_regression(self) -> None:
        boundary = compare_samples((10.0,) * 50, (11.0,) * 50)
        self.assertTrue(boundary.passed)

        p50_regression = compare_samples((10.0,) * 50, (11.01,) * 50)
        self.assertFalse(p50_regression.passed)

        p95_candidate = (10.0,) * 47 + (20.0,) * 3
        p95_regression = compare_samples((10.0,) * 50, p95_candidate)
        self.assertFalse(p95_regression.passed)

    def test_measurement_alternates_ab_and_ba_order(self) -> None:
        order: list[tuple[str, int]] = []

        def sample_runner(label, binary, argv, sample_index):
            order.append((label, sample_index))
            return 1.0 if label == "control" else 0.9

        result = measure_alternating(
            name="startup-help",
            control_binary=self.root / "control",
            candidate_binary=self.root / "candidate",
            argv=("help",),
            samples=50,
            sample_runner=sample_runner,
        )

        self.assertEqual(
            [
                ("control", 0),
                ("candidate", 0),
                ("candidate", 1),
                ("control", 1),
            ],
            order[:4],
        )
        self.assertEqual(0, result.control_failures)
        self.assertEqual(0, result.candidate_failures)
        self.assertTrue(result.passed)
        self.assertIsNotNone(result.comparison)

    def test_measurement_counts_failures_without_replacement(self) -> None:
        def sample_runner(label, binary, argv, sample_index):
            if label == "candidate" and sample_index == 3:
                raise PgsoError("candidate failed")
            return 1.0

        result = measure_alternating(
            name="startup-help",
            control_binary=self.root / "control",
            candidate_binary=self.root / "candidate",
            argv=("help",),
            samples=50,
            sample_runner=sample_runner,
        )

        self.assertEqual(0, result.control_failures)
        self.assertEqual(1, result.candidate_failures)
        self.assertFalse(result.passed)
        self.assertIsNone(result.comparison)
        self.assertEqual(49, len(result.candidate_samples))

    def test_startup_measurement_executes_immutable_artifacts_directly(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        canonical = self.root / "zig-out" / "bin" / "fx"
        for path, contents in (
            (control, b"control"),
            (candidate, b"candidate"),
            (hyperfine, b"hyperfine"),
            (canonical, b"canonical"),
        ):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(contents)

        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )

        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
            )

        self.assertTrue(all(result.passed for result in results))
        self.assertEqual(b"canonical", canonical.read_bytes())
        control_copy = self.measured_copy("control", control)
        candidate_copy = self.measured_copy("candidate", candidate)
        fx_calls = [command for command in calls if command[0] != str(hyperfine)]
        self.assertEqual(
            [
                (str(control_copy), "help"),
                (str(candidate_copy), "help"),
            ],
            fx_calls[:2],
        )
        self.assertEqual((b"control", b"candidate"), (control_copy.read_bytes(), candidate_copy.read_bytes()))
        self.assertEqual((b"control", b"candidate"), (control.read_bytes(), candidate.read_bytes()))
        self.assertNotIn(str(canonical), {command[0] for command in calls})

    def test_startup_measurement_refuses_a_copy_that_differs_from_its_artifact(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        def truncated_copy(source, destination, read_what, write_what):
            pathlib.Path(destination).write_bytes(b"exec")

        with (
            mock.patch("scripts.pgso.qualify.copy_executable", side_effect=truncated_copy),
            mock.patch("scripts.pgso.qualify.run_checked") as run,
            self.assertRaisesRegex(PgsoError, "does not match"),
        ):
            measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
            )
        run.assert_not_called()

    def test_startup_measurement_runs_only_the_assigned_command(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )

        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("sessions",),
            )

        self.assertEqual(("startup-sessions",), tuple(item.name for item in results))
        self.assertEqual(
            100,
            sum(
                command[0] == str(hyperfine) and "--export-json" in command
                for command in calls
            ),
        )
        self.assertEqual(1, calls.count((str(hyperfine), "--version")))
        self.assertIsNone(results[0].first_attempt)

    def measure_one_startup_command(self, candidate_seconds, **options):
        self.progress = io.StringIO()
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
            candidate_seconds=candidate_seconds,
        )
        with (
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
            contextlib.redirect_stdout(self.progress),
        ):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("help",),
                **options,
            )
        exports = [
            pathlib.Path(command[command.index("--export-json") + 1])
            for command in calls
            if command[0] == str(hyperfine) and "--export-json" in command
        ]
        return results[0], exports

    def test_startup_speed_failure_is_measured_again_and_the_second_attempt_decides(
        self,
    ) -> None:
        retry_logs = self.root / "measurements" / "logs" / "retry"

        result, exports = self.measure_one_startup_command(
            lambda export_path: 0.9 if export_path.parent == retry_logs else 1.2
        )

        self.assertTrue(result.passed)
        self.assertTrue(result.comparison.passed)
        self.assertEqual(1_000, len(result.candidate_samples))
        self.assertAlmostEqual(-0.1, result.comparison.p50_change)
        self.assertFalse(result.first_attempt.passed)
        self.assertAlmostEqual(0.2, result.first_attempt.p50_change)
        self.assertEqual(200, len(exports))
        self.assertEqual(100, sum(path.parent == retry_logs for path in exports))
        payload = json.loads(json.dumps(measurement_payload((result,))))
        self.assertFalse(payload[0]["first_attempt"]["passed"])
        self.assertIn(
            "measuring again after a speed failure: startup-help (p50 +20.0%, p95 +20.0%)",
            self.progress.getvalue(),
        )

    def test_startup_measurement_without_retries_measures_a_speed_failure_once(
        self,
    ) -> None:
        result, exports = self.measure_one_startup_command(
            lambda export_path: 1.2, retry_speed_failures=False
        )

        self.assertFalse(result.passed)
        self.assertIsNone(result.first_attempt)
        self.assertEqual(100, len(exports))
        self.assertEqual("", self.progress.getvalue())

    def test_startup_regression_that_repeats_fails_after_one_retry(self) -> None:
        result, exports = self.measure_one_startup_command(lambda export_path: 1.2)

        self.assertFalse(result.passed)
        self.assertFalse(result.first_attempt.passed)
        self.assertAlmostEqual(0.2, result.comparison.p50_change)
        self.assertEqual(200, len(exports))

    def test_startup_measurement_uses_one_thousand_samples_in_balanced_blocks(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )
        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
            )

        hyperfine_calls = [
            command
            for command in calls
            if command[0] == str(hyperfine) and "--export-json" in command
        ]
        # 100 rounds for each of the four startup commands.
        self.assertEqual(400, len(hyperfine_calls))
        for command_start in range(0, len(hyperfine_calls), 100):
            command_rounds = hyperfine_calls[command_start : command_start + 100]
            for round_index, command in enumerate(command_rounds):
                self.assertIn("--shell=none", command)
                self.assertEqual("10", command[command.index("--warmup") + 1])
                self.assertEqual("10", command[command.index("--runs") + 1])
                expected_order = (
                    ["control", "candidate"]
                    if round_index % 2 == 0
                    else ["candidate", "control"]
                )
                self.assertEqual(
                    expected_order,
                    [
                        command[index + 1]
                        for index, value in enumerate(command)
                        if value == "--command-name"
                    ],
                )
        self.assertTrue(all(result.requested_samples == 1_000 for result in results))
        self.assertTrue(all(len(result.control_samples) == 1_000 for result in results))
        self.assertTrue(all(len(result.candidate_samples) == 1_000 for result in results))

    def test_startup_measurement_caps_large_campaign_blocks_at_ten_runs(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )
        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=1_000,
                timeout_s=10,
                command_names=("status",),
            )

        hyperfine_calls = [
            command
            for command in calls
            if command[0] == str(hyperfine) and "--export-json" in command
        ]
        self.assertEqual(100, len(hyperfine_calls))
        self.assertTrue(
            all(command[command.index("--runs") + 1] == "10" for command in hyperfine_calls)
        )
        for round_index, command in enumerate(hyperfine_calls):
            expected_order = (
                ["control", "candidate"]
                if round_index % 2 == 0
                else ["candidate", "control"]
            )
            self.assertEqual(
                expected_order,
                [
                    command[index + 1]
                    for index, value in enumerate(command)
                    if value == "--command-name"
                ],
            )
        self.assertEqual((1_000,), tuple(result.requested_samples for result in results))
        self.assertEqual((1_000,), tuple(len(result.control_samples) for result in results))
        self.assertEqual((1_000,), tuple(len(result.candidate_samples) for result in results))

    def test_startup_measurement_disables_external_keychain_reads(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        _, base_runner = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )
        environments: list[dict[str, str]] = []

        def fake_run(argv, **kwargs):
            environments.append(kwargs["env"])
            return base_runner(argv, **kwargs)

        with (
            mock.patch.dict(
                os.environ,
                {
                    "FX_DISABLE_KEYCHAIN": "0",
                    "AI_GATEWAY_API_KEY": "must-not-leak",
                    "FX_E2E_REAL_API": "1",
                },
            ),
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
        ):
            measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
            )

        self.assertTrue(environments)
        self.assertTrue(
            all(environment["FX_DISABLE_KEYCHAIN"] == "1" for environment in environments)
        )
        self.assertTrue(
            all("AI_GATEWAY_API_KEY" not in environment for environment in environments)
        )
        self.assertTrue(
            all("FX_E2E_REAL_API" not in environment for environment in environments)
        )

    def test_startup_measurement_rejects_a_truncated_hyperfine_round(self) -> None:
        path = self.write_hyperfine_export(
            [
                {"command": "control", "times": [1.0] * 50},
                {"command": "candidate", "times": [0.9] * 49},
            ]
        )

        with self.assertRaisesRegex(
            PgsoError,
            "Hyperfine round returned 49 candidate samples; expected 50",
        ):
            _read_hyperfine_samples(path, expected_samples=50)

    def test_startup_measurement_refuses_a_hyperfine_export_that_is_not_utf_8(self) -> None:
        path = self.write_hyperfine_export([])
        path.write_bytes(b"\xff{}")

        with self.assertRaisesRegex(PgsoError, "could not read Hyperfine export: "):
            _read_hyperfine_samples(path, expected_samples=50)

    def test_startup_measurement_rejects_duplicate_hyperfine_labels(self) -> None:
        path = self.write_hyperfine_export(
            [
                {"command": "control", "times": [1.0] * 50},
                {"command": "control", "times": [0.9] * 50},
            ]
        )

        with self.assertRaisesRegex(
            PgsoError,
            "Hyperfine round contains duplicate label: control",
        ):
            _read_hyperfine_samples(path, expected_samples=50)

    def test_startup_measurement_rejects_nonpositive_hyperfine_time(self) -> None:
        path = self.write_hyperfine_export(
            [
                {"command": "control", "times": [0.0] + [1.0] * 49},
                {"command": "candidate", "times": [0.9] * 50},
            ]
        )

        with self.assertRaisesRegex(
            PgsoError,
            "Hyperfine control sample 0 must be finite and positive",
        ):
            _read_hyperfine_samples(path, expected_samples=50)

    def test_startup_measurement_preserves_hyperfine_diagnostics(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        _, base_runner = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )

        def fake_run(argv, **kwargs):
            command = tuple(str(argument) for argument in argv)
            if command[0] == str(hyperfine) and "--export-json" in command:
                self.assertFalse(kwargs["require_empty_stderr"])
            return base_runner(argv, **kwargs)

        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
            )

        self.assertTrue(all(result.passed for result in results))

    def test_fresh_copy_fsyncs_the_copied_binary_and_logs_flush_errors_without_failing(self) -> None:
        from scripts.pgso import qualify

        binary = self.root / "source" / "fx"
        binary.parent.mkdir(parents=True, exist_ok=True)
        binary.write_bytes(b"executable")
        binary.chmod(0o755)
        directory = self.root / "copies" / "candidate"

        real_fsync = os.fsync
        synced_inodes: list[int] = []

        def tracking_fsync(fd: int) -> None:
            synced_inodes.append(os.fstat(fd).st_ino)
            real_fsync(fd)

        with mock.patch("scripts.pgso.qualify.os.fsync", side_effect=tracking_fsync):
            copy = qualify._fresh_copy(binary, directory)

        self.assertEqual([copy.stat().st_ino], synced_inodes)

        progress = io.StringIO()
        with (
            mock.patch(
                "scripts.pgso.qualify.os.fsync",
                side_effect=OSError(5, "Input/output error"),
            ),
            contextlib.redirect_stdout(progress),
        ):
            kept = qualify._fresh_copy(binary, directory)
        self.assertEqual(copy, kept)
        self.assertEqual(b"executable", kept.read_bytes())
        self.assertIn("could not flush startup copy:", progress.getvalue())
        self.assertIn("Input/output error", progress.getvalue())

        # An fsync error during measure_startup does not fail qualification.
        control = self.root / "control-fsync" / "fx"
        candidate = self.root / "candidate-fsync" / "fx"
        hyperfine = self.root / "tools-fsync" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        _, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
        )
        startup_progress = io.StringIO()
        with (
            mock.patch("scripts.pgso.qualify.os.fsync", side_effect=OSError(5, "Input/output error")),
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
            contextlib.redirect_stdout(startup_progress),
        ):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("help",),
            )
        self.assertTrue(results[0].passed)
        self.assertIn("could not flush startup copy:", startup_progress.getvalue())

    def test_startup_measurement_records_diagnostics_in_payload_and_failure_message(self) -> None:
        import statistics
        from scripts.pgso.qualify import require_measurements_passed

        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        calls, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
            control_times=lambda _export, runs: [0.004 if i % 2 == 0 else 0.006 for i in range(runs)],
            candidate_seconds=lambda _export: 0.007,
            round_cpu=lambda _export, label: (0.0001, 0.0048) if label == "control" else (0.00005, 0.0062),
            probe_seconds=0.00809,
        )
        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("sessions",),
                retry_speed_failures=False,
            )

        self.assertIn((str(hyperfine), "--version"), calls)
        result = results[0]
        self.assertFalse(result.passed)
        self.assertIsNotNone(result.diagnostics)
        expected_cv = statistics.stdev(result.control_samples) / statistics.fmean(result.control_samples)
        self.assertAlmostEqual(expected_cv, result.diagnostics.control_cv)
        self.assertAlmostEqual(0.0001, result.diagnostics.control_user_median)
        self.assertAlmostEqual(0.0048, result.diagnostics.control_sys_median)
        self.assertAlmostEqual(0.00005, result.diagnostics.candidate_user_median)
        self.assertAlmostEqual(0.0062, result.diagnostics.candidate_sys_median)
        self.assertAlmostEqual(8.09, result.diagnostics.hyperfine_version_ms)

        payload = json.loads(json.dumps(measurement_payload(results)))[0]
        self.assertAlmostEqual(expected_cv, payload["diagnostics"]["control_cv"])
        self.assertAlmostEqual(0.0048, payload["diagnostics"]["control_sys_median"])
        self.assertAlmostEqual(0.0062, payload["diagnostics"]["candidate_sys_median"])
        self.assertAlmostEqual(8.09, payload["diagnostics"]["hyperfine_version_ms"])

        with self.assertRaises(PgsoError) as raised:
            require_measurements_passed("startup", results)
        message = str(raised.exception)
        self.assertIn("startup qualification failed: startup-sessions", message)
        self.assertIn("control user/sys=0.100/4.800ms", message)
        self.assertIn("candidate user/sys=0.050/6.200ms", message)
        self.assertIn(f"control cv={expected_cv:.3f}", message)
        self.assertIn("hyperfine --version=8.09ms", message)

    def test_startup_retry_preserves_first_attempt_diagnostics(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        retry_logs = self.root / "measurements" / "logs" / "retry"

        _, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
            candidate_seconds=lambda export_path: 0.9 if export_path.parent == retry_logs else 1.2,
            round_cpu=lambda export_path, label: (
                (0.0002, 0.0001)
                if export_path.parent == retry_logs
                else ((0.0001, 0.0040) if label == "control" else (0.0001, 0.0060))
            ),
            probe_seconds=0.0025,
        )
        with mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("help",),
            )

        result = results[0]
        self.assertTrue(result.passed)
        self.assertIsNotNone(result.diagnostics)
        self.assertIsNotNone(result.first_attempt_diagnostics)
        self.assertAlmostEqual(0.0001, result.diagnostics.candidate_sys_median)
        self.assertAlmostEqual(0.0060, result.first_attempt_diagnostics.candidate_sys_median)
        payload = json.loads(json.dumps(measurement_payload(results)))[0]
        self.assertAlmostEqual(0.0060, payload["first_attempt_diagnostics"]["candidate_sys_median"])

    def test_runner_probe_failure_does_not_fail_or_change_retry_behavior(self) -> None:
        control = self.root / "control" / "fx"
        candidate = self.root / "candidate" / "fx"
        hyperfine = self.root / "tools" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")

        for case_name, probe_error in (
            ("non-zero exit", PgsoError("command failed with exit code 1: hyperfine")),
            ("stderr output", PgsoError("command produced unexpected stderr: hyperfine")),
            ("timeout", PgsoError("command timed out after 5s: hyperfine")),
        ):
            with self.subTest(case=case_name):
                retry_logs = self.root / f"m-{case_name.replace(' ', '-')}" / "logs" / "retry"
                probe_timeouts: list[float] = []
                _, base_run = self.fake_startup_runner(
                    hyperfine=hyperfine,
                    control=control,
                    candidate=candidate,
                    candidate_seconds=lambda export_path, rl=retry_logs: 0.9 if export_path.parent == rl else 1.2,
                )

                def fake_run(argv, **kwargs):
                    command = tuple(str(arg) for arg in argv)
                    if command == (str(hyperfine), "--version"):
                        probe_timeouts.append(kwargs["timeout_s"])
                        raise probe_error
                    # Map measured_copy paths under this subTest's output_dir.
                    if command[0] == str(hyperfine):
                        export_path = pathlib.Path(command[command.index("--export-json") + 1])
                        runs = int(command[command.index("--runs") + 1])
                        res = []
                        for idx, arg in enumerate(command):
                            if arg != "--command-name":
                                continue
                            lbl = command[idx + 1]
                            times = [1.0] * runs if lbl == "control" else [0.9 if export_path.parent == retry_logs else 1.2] * runs
                            res.append({"command": lbl, "times": times})
                        export_path.parent.mkdir(parents=True, exist_ok=True)
                        export_path.write_text(json.dumps({"results": res}))
                        return CommandResult(command, 0, "", "", 0.01)
                    return CommandResult(command, 0, "output\n", "", 0.01)

                progress = io.StringIO()
                with (
                    mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
                    contextlib.redirect_stdout(progress),
                ):
                    results = measure_startup(
                        repo_root=self.root,
                        control_binary=control,
                        candidate_binary=candidate,
                        hyperfine_binary=hyperfine,
                        output_dir=self.root / f"m-{case_name.replace(' ', '-')}",
                        samples=50,
                        timeout_s=30,
                        command_names=("help",),
                    )
                result = results[0]
                self.assertTrue(result.passed)
                self.assertIsNotNone(result.first_attempt)
                self.assertFalse(result.first_attempt.passed)
                self.assertIsNotNone(result.diagnostics)
                self.assertIsNone(result.diagnostics.hyperfine_version_ms)
                self.assertEqual([5.0], probe_timeouts)
                self.assertIn("runner probe failed:", progress.getvalue())

    def test_malformed_user_or_system_and_uncomputable_cv_become_none_without_failing(self) -> None:
        from scripts.pgso import qualify

        for field, bad_value in (("user", -0.1), ("system", True), ("user", float("nan")), ("system", "bad")):
            path = self.write_hyperfine_export(
                [
                    {"command": "control", "times": [1.0] * 50, field: bad_value},
                    {"command": "candidate", "times": [0.9] * 50, "user": 0.1, "system": 0.2},
                ]
            )
            progress = io.StringIO()
            with self.subTest(field=field, bad_value=bad_value):
                with contextlib.redirect_stdout(progress):
                    samples, user_times, sys_times = qualify._read_hyperfine_round(
                        path, expected_samples=50
                    )
                self.assertEqual((1.0,) * 50, samples["control"])
                self.assertEqual((0.9,) * 50, samples["candidate"])
                if field == "user":
                    self.assertIsNone(user_times["control"])
                else:
                    self.assertIsNone(sys_times["control"])
                self.assertAlmostEqual(0.1, user_times["candidate"])
                self.assertAlmostEqual(0.2, sys_times["candidate"])
                self.assertIn(f"ignoring malformed Hyperfine control {field} time", progress.getvalue())

        # _control_cv returns None instead of raising on empty or non-positive samples.
        for bad_samples in ((), (0.0, 0.0), (-1.0, 1.0), (float("nan"), 1.0)):
            with self.subTest(bad_samples=bad_samples):
                progress = io.StringIO()
                with contextlib.redirect_stdout(progress):
                    self.assertIsNone(qualify._control_cv(bad_samples))
                self.assertIn("could not compute control cv", progress.getvalue())

        # End-to-end measure_startup with malformed user/system fields keeps the
        # exact same pass/fail and comparison while setting malformed medians to None.
        control = self.root / "control-malformed" / "fx"
        candidate = self.root / "candidate-malformed" / "fx"
        hyperfine = self.root / "tools-malformed" / "hyperfine"
        for path in (control, candidate, hyperfine):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        _, fake_run = self.fake_startup_runner(
            hyperfine=hyperfine,
            control=control,
            candidate=candidate,
            round_cpu=lambda _export, label: (-0.5, "bad") if label == "control" else (0.0002, 0.0003),
        )
        progress = io.StringIO()
        with (
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
            contextlib.redirect_stdout(progress),
        ):
            results = measure_startup(
                repo_root=self.root,
                control_binary=control,
                candidate_binary=candidate,
                hyperfine_binary=hyperfine,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                command_names=("help",),
            )
        result = results[0]
        self.assertTrue(result.passed)
        self.assertAlmostEqual(-0.1, result.comparison.p50_change)
        self.assertIsNone(result.diagnostics.control_user_median)
        self.assertIsNone(result.diagnostics.control_sys_median)
        self.assertAlmostEqual(0.0002, result.diagnostics.candidate_user_median)
        self.assertAlmostEqual(0.0003, result.diagnostics.candidate_sys_median)
        self.assertIn("ignoring malformed Hyperfine control user time", progress.getvalue())
        self.assertIn("ignoring malformed Hyperfine control system time", progress.getvalue())

    def test_heavy_measurement_uses_the_prebuilt_profiled_pair(self) -> None:
        control = self.root / "heavy" / "control"
        candidate = self.root / "heavy" / "candidate"
        for path in (control, candidate):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        pair = BenchmarkPair(
            selector="file_index",
            control_binary=control,
            candidate_binary=candidate,
            bitcode_sha256="b" * 64,
            merged_raw_profiles=1,
        )
        calls: list[tuple[str, ...]] = []

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            calls.append(command)
            elapsed = 1.0 if command[0] == str(control) else 0.9
            return CommandResult(command, 0, "measured\n", "", elapsed)

        with (
            mock.patch(
                "scripts.pgso.qualify.build_benchmark_pair",
                side_effect=AssertionError("must use immutable prebuilt pair"),
            ),
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
        ):
            results = measure_heavy_workloads(
                toolchain=None,
                repo_root=self.root,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                workload_names=("file-index-100k",),
                prebuilt_pairs={"file_index": pair},
            )

        self.assertEqual(("file-index-100k",), tuple(item.name for item in results))
        self.assertEqual(100, len(calls))
        self.assertEqual(str(control), calls[0][0])
        self.assertEqual(str(candidate), calls[1][0])
        self.assertTrue(results[0].passed)

    def fake_ui_activity_runner(self, hyperfine, seconds):
        """A `run_checked` fake whose Hyperfine times run `index` of `label` in
        an attempt as `seconds(label, retry, index)`."""
        calls: list[tuple[str, ...]] = []
        runs_so_far: dict[tuple[str, bool], int] = {}

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            calls.append(command)
            if command[0] != str(hyperfine):
                return CommandResult(command, 0, "measured\n", "", 1.0)
            export_path = pathlib.Path(command[command.index("--export-json") + 1])
            retry = "retry" in export_path.parts
            runs = int(command[command.index("--runs") + 1])
            results = []
            for index, value in enumerate(command):
                if value != "--command-name":
                    continue
                label = command[index + 1]
                first = runs_so_far.get((label, retry), 0)
                runs_so_far[(label, retry)] = first + runs
                results.append(
                    {
                        "command": label,
                        "times": [seconds(label, retry, first + run) for run in range(runs)],
                    }
                )
            export_path.write_text(json.dumps({"results": results}))
            return CommandResult(command, 0, "", "", 1.0)

        return calls, fake_run

    def ui_activity_hyperfine(self) -> pathlib.Path:
        hyperfine = self.root / "tools" / "hyperfine"
        hyperfine.parent.mkdir(parents=True, exist_ok=True)
        hyperfine.write_bytes(b"executable")
        return hyperfine

    def test_ui_activity_measures_one_thousand_samples_in_balanced_rounds(self) -> None:
        hyperfine = self.ui_activity_hyperfine()
        calls, fake_run = self.fake_ui_activity_runner(
            hyperfine,
            lambda label, _retry, _index: 1.0 if label == "control" else 0.9,
        )

        result, _ = self.measure_one_heavy_workload(
            fake_run, "ui-activity", "ui_activity", hyperfine
        )

        hyperfine_calls = [command for command in calls if command[0] == str(hyperfine)]
        self.assertEqual(100, len(hyperfine_calls))
        for round_index, command in enumerate(hyperfine_calls):
            # The benchmark's own output must reach the round log, so a
            # failed round shows why it failed.
            self.assertIn("--output=inherit", command)
            self.assertEqual("10", command[command.index("--runs") + 1])
            self.assertEqual("0", command[command.index("--warmup") + 1])
            self.assertEqual(
                (
                    ("control", "candidate")
                    if round_index % 2 == 0
                    else ("candidate", "control")
                ),
                tuple(
                    command[index + 1]
                    for index, value in enumerate(command)
                    if value == "--command-name"
                ),
            )
        self.assertEqual(1_000, result.requested_samples)
        self.assertEqual(1_000, len(result.control_samples))
        self.assertEqual(1_000, len(result.candidate_samples))
        self.assertTrue(result.passed)

    def test_a_few_slow_moments_do_not_fail_ui_activity(self) -> None:
        # Observed on macOS runners: three slow runs of 50 set the candidate's
        # p95, so a candidate as fast as its control failed both attempts.
        hyperfine = self.ui_activity_hyperfine()
        _, fake_run = self.fake_ui_activity_runner(
            hyperfine,
            lambda label, _retry, index: 1.5 if label == "candidate" and index < 3 else 1.0,
        )

        result, _ = self.measure_one_heavy_workload(
            fake_run, "ui-activity", "ui_activity", hyperfine
        )

        self.assertTrue(result.passed)
        self.assertIsNone(result.first_attempt)
        self.assertAlmostEqual(0.0, result.comparison.p95_change)

    def test_a_slow_tail_still_fails_ui_activity(self) -> None:
        # One run in ten 50% slower leaves the median alone and must still fail.
        hyperfine = self.ui_activity_hyperfine()
        _, fake_run = self.fake_ui_activity_runner(
            hyperfine,
            lambda label, _retry, index: 1.5 if label == "candidate" and index % 10 == 0 else 1.0,
        )

        result, _ = self.measure_one_heavy_workload(
            fake_run, "ui-activity", "ui_activity", hyperfine
        )

        self.assertFalse(result.passed)
        self.assertFalse(result.first_attempt.passed)
        self.assertAlmostEqual(0.0, result.comparison.p50_change)
        self.assertAlmostEqual(0.5, result.comparison.p95_change)

    def measure_one_heavy_workload(self, fake_run, workload, selector, hyperfine=None):
        self.progress = io.StringIO()
        control = self.root / "heavy" / "control"
        candidate = self.root / "heavy" / "candidate"
        for path in (control, candidate):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        pair = BenchmarkPair(
            selector=selector,
            control_binary=control,
            candidate_binary=candidate,
            bitcode_sha256="b" * 64,
            merged_raw_profiles=1,
        )
        with (
            mock.patch("scripts.pgso.qualify.run_checked", side_effect=fake_run),
            contextlib.redirect_stdout(self.progress),
        ):
            results = measure_heavy_workloads(
                toolchain=None,
                repo_root=self.root,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                workload_names=(workload,),
                prebuilt_pairs={selector: pair},
                hyperfine_binary=hyperfine,
            )
        return results[0], control

    def test_heavy_speed_failure_is_measured_again_into_its_own_logs(self) -> None:
        retry_logs = self.root / "measurements" / "logs" / "file-index-100k" / "retry"
        log_dirs: list[pathlib.Path] = []
        control: list[pathlib.Path] = []

        def fake_run(argv, **kwargs):
            command = tuple(str(argument) for argument in argv)
            log_dirs.append(kwargs["log_path"].parent)
            if command[0] == str(control[0]):
                elapsed = 1.0
            else:
                elapsed = 0.9 if kwargs["log_path"].parent == retry_logs else 1.3
            return CommandResult(command, 0, "measured\n", "", elapsed)

        control.append(self.root / "heavy" / "control")
        result, _ = self.measure_one_heavy_workload(
            fake_run, "file-index-100k", "file_index"
        )

        self.assertTrue(result.passed)
        self.assertAlmostEqual(0.3, result.first_attempt.p50_change)
        self.assertEqual(200, len(log_dirs))
        self.assertEqual(100, log_dirs.count(retry_logs))

    def test_heavy_execution_failure_is_not_measured_again(self) -> None:
        calls: list[tuple[str, ...]] = []

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            calls.append(command)
            if command[0].endswith("candidate"):
                raise PgsoError("candidate crashed")
            return CommandResult(command, 0, "measured\n", "", 1.0)

        result, _ = self.measure_one_heavy_workload(
            fake_run, "file-index-100k", "file_index"
        )

        self.assertFalse(result.passed)
        self.assertIsNone(result.comparison)
        self.assertIsNone(result.first_attempt)
        self.assertEqual(50, result.candidate_failures)
        self.assertEqual(100, len(calls))

    def test_microbenchmark_regression_that_repeats_fails_after_one_retry(self) -> None:
        hyperfine = self.ui_activity_hyperfine()
        calls, fake_run = self.fake_ui_activity_runner(
            hyperfine,
            lambda label, _retry, _index: 1.0 if label == "control" else 1.2,
        )

        result, _ = self.measure_one_heavy_workload(
            fake_run, "ui-activity", "ui_activity", hyperfine
        )

        exports = [
            pathlib.Path(command[command.index("--export-json") + 1])
            for command in calls
            if command[0] == str(hyperfine)
        ]
        retry_logs = self.root / "measurements" / "logs" / "ui-activity" / "retry" / "logs"
        self.assertFalse(result.passed)
        self.assertFalse(result.first_attempt.passed)
        self.assertEqual(200, len(exports))
        self.assertEqual(100, sum(path.parent == retry_logs for path in exports))

    def test_a_heavy_floor_above_fifty_applies_without_hyperfine_too(self) -> None:
        plans = tuple(
            dataclasses.replace(plan, minimum_samples=60)
            if plan.selector == "file_index"
            else plan
            for plan in BENCHMARK_PLANS
        )
        calls: list[tuple[str, ...]] = []

        def fake_run(argv, **_kwargs):
            command = tuple(str(argument) for argument in argv)
            calls.append(command)
            return CommandResult(command, 0, "measured\n", "", 1.0)

        with mock.patch("scripts.pgso.qualify.BENCHMARK_PLANS", plans):
            result, _ = self.measure_one_heavy_workload(
                fake_run, "file-index-100k", "file_index"
            )

        self.assertEqual(60, result.requested_samples)
        self.assertEqual(120, len(calls))

    def test_round_runs_split_any_count_into_blocks_of_at_most_ten(self) -> None:
        self.assertEqual((10,) * 100, _round_runs(1_000))
        self.assertEqual((5,) * 10, _round_runs(50))
        uneven = _round_runs(1_005)
        self.assertEqual(101, len(uneven))
        self.assertEqual(1_005, sum(uneven))
        self.assertEqual({9, 10}, set(uneven))

    def test_heavy_workload_samples_come_from_the_plan(self) -> None:
        self.assertEqual(50, heavy_workload_samples("file-index-100k"))
        self.assertEqual(1_000, heavy_workload_samples("ui-activity"))
        with self.assertRaisesRegex(PgsoError, r"unknown heavy workload: 'x\\x1b'"):
            heavy_workload_samples("x\x1b")

    def test_only_file_index_allows_fifteen_percent_regression(self) -> None:
        # The v0.0.19 release measured file-index-100k 11% slower
        # than its control on Linux x86_64. Only that workload has 15%.
        self.assertEqual(0.15, heavy_workload_maximum_regression("file-index-100k"))
        self.assertEqual(MAXIMUM_REGRESSION, heavy_workload_maximum_regression("ui-activity"))
        self.assertEqual(MAXIMUM_REGRESSION, heavy_workload_maximum_regression("startup-help"))

        def eleven_percent_slower(label, binary, argv, sample_index):
            return 1.0 if label == "control" else 1.11

        def sixteen_percent_slower(label, binary, argv, sample_index):
            return 1.0 if label == "control" else 1.16

        def measure(name, runner):
            return measure_alternating(
                name=name,
                control_binary=self.root / "control",
                candidate_binary=self.root / "candidate",
                argv=("100000", "500"),
                samples=50,
                sample_runner=runner,
            )

        self.assertTrue(measure("file-index-100k", eleven_percent_slower).passed)
        self.assertFalse(measure("file-index-100k", sixteen_percent_slower).passed)
        self.assertFalse(measure("approval-combined", eleven_percent_slower).passed)

    def test_ui_activity_measurement_requires_hyperfine(self) -> None:
        control = self.root / "heavy" / "control"
        candidate = self.root / "heavy" / "candidate"
        for path in (control, candidate):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"executable")
        pair = BenchmarkPair(
            selector="ui_activity",
            control_binary=control,
            candidate_binary=candidate,
            bitcode_sha256="b" * 64,
            merged_raw_profiles=1,
        )

        with self.assertRaisesRegex(
            PgsoError,
            "microbenchmark measurement requires Hyperfine: ui_activity",
        ):
            measure_heavy_workloads(
                toolchain=None,
                repo_root=self.root,
                output_dir=self.root / "measurements",
                samples=50,
                timeout_s=10,
                workload_names=("ui-activity",),
                prebuilt_pairs={"ui_activity": pair},
            )

    def build_fake_external_control(
        self, platform: object, target: str, tool_names: tuple[str, ...]
    ) -> tuple[pathlib.Path, list[str]]:
        tools = self.root / "tools"
        tools.mkdir()
        actions = self.root / "actions.log"

        def fake(name: str) -> pathlib.Path:
            path = tools / name
            path.write_text(
                "#!/usr/bin/env python3\n"
                "import pathlib, sys\n"
                f"with open({str(actions)!r}, 'a') as stream:\n"
                f"    stream.write({name!r} + ' ' + ' '.join(sys.argv[1:]) + '\\n')\n"
                "if '-o' in sys.argv:\n"
                "    pathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_bytes(b'artifact')\n",
                encoding="utf-8",
            )
            path.chmod(0o755)
            return path

        toolchain = types.SimpleNamespace(
            opt=fake("opt"),
            llc=fake("llc"),
            zig=fake("zig"),
            target=target,
            platform=platform,
            tools=types.SimpleNamespace(**{name: fake(name) for name in tool_names}),
        )
        paths = PipelinePaths.create(self.root / "run", selector="ui_activity")

        binary = build_external_o2_control(toolchain, paths)

        self.assertEqual(paths.root / "external-control" / paths.binary_name, binary)
        return binary, actions.read_text(encoding="utf-8").splitlines()

    def test_external_control_is_optimized_linked_and_stripped_with_platform_tools(self) -> None:
        binary, lines = self.build_fake_external_control(macos, "aarch64-macos", ("strip",))

        self.assertEqual(["opt", "llc", "zig", "strip"], [line.split()[0] for line in lines])
        self.assertIn("-Wl,-dead_strip", lines[2].split())
        self.assertEqual(f"strip -S -x {binary}", lines[3])

    def test_linux_external_control_is_stripped_by_its_link(self) -> None:
        _, lines = self.build_fake_external_control(linux, "aarch64-linux", ())

        self.assertEqual(["opt", "llc", "zig"], [line.split()[0] for line in lines])
        link = lines[2].split()
        self.assertIn("-Wl,--gc-sections", link)
        self.assertIn("-s", link)

    def test_benchmark_pair_uses_the_external_control_for_minimum_macos(self) -> None:
        plan = BENCHMARK_PLANS[0]
        output = self.root / "pair"
        external = self.root / "fixtures" / "external-control"
        candidate = self.root / "fixtures" / "candidate"
        raw_profile = self.root / "fixtures" / "training.profraw"
        for path in (external, candidate, raw_profile):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"evidence")

        with (
            mock.patch(
                "scripts.pgso.qualify.build_control",
                side_effect=AssertionError("ordinary control build is wasteful"),
                create=True,
            ),
            mock.patch("scripts.pgso.qualify.emit_bitcode", return_value="b" * 64),
            mock.patch(
                "scripts.pgso.qualify.build_external_o2_control",
                return_value=external,
            ),
            mock.patch.object(
                macos,
                "read_control_identity",
                return_value={"minimum_macos": "15.0"},
            ) as read_identity,
            mock.patch(
                "scripts.pgso.qualify.build_instrumented",
                return_value=(raw_profile,),
            ) as instrument,
            mock.patch("scripts.pgso.qualify.merge_profile_batch", return_value=1),
            mock.patch("scripts.pgso.qualify.apply_profile") as apply,
            mock.patch(
                "scripts.pgso.qualify.link_candidate",
                return_value=candidate,
            ) as link,
        ):
            pair = build_benchmark_pair(
                types.SimpleNamespace(platform=macos, target=macos.TARGET), self.root, output, plan,
            )

        self.assertEqual(external, pair.control_binary)
        self.assertEqual(external, read_identity.call_args.args[1])
        self.assertEqual({"minimum_macos": "15.0"}, instrument.call_args.args[2])
        # The supplement build keeps the benchmark profile-use flags and the
        # default code generation.
        self.assertNotIn("production_flags", apply.call_args.kwargs)
        self.assertNotIn("production_flags", link.call_args.kwargs)

    def test_build_benchmark_pair_uses_shared_global_cache_when_provided(self) -> None:
        plan = BENCHMARK_PLANS[0]
        output = self.root / "bench-shared-pair"
        shared_global = self.root / "production-global"
        external = output / "external-control" / plan.profile_module
        candidate = output / "candidate" / plan.profile_module
        raw_profile = output / "profiles" / "raw" / "training-1.profraw"
        seen_global_caches: list[pathlib.Path] = []

        def fake_emit(_toolchain, _spec, paths, **_kwargs):
            seen_global_caches.append(paths.global_cache)
            paths.bitcode.write_bytes(b"BC\xc0\xde")
            return "a" * 64

        with (
            mock.patch("scripts.pgso.qualify.emit_bitcode", side_effect=fake_emit),
            mock.patch("scripts.pgso.qualify.build_external_o2_control", return_value=external),
            mock.patch.object(macos, "read_control_identity", return_value={"minimum_macos": "15.0"}),
            mock.patch("scripts.pgso.qualify.build_instrumented", return_value=(raw_profile,)),
            mock.patch("scripts.pgso.qualify.merge_profile_batch", return_value=1),
            mock.patch("scripts.pgso.qualify.apply_profile"),
            mock.patch("scripts.pgso.qualify.link_candidate", return_value=candidate),
        ):
            build_benchmark_pair(
                types.SimpleNamespace(platform=macos, target=macos.TARGET),
                self.root,
                output,
                plan,
                global_cache=shared_global,
            )

        self.assertEqual(
            [shared_global.resolve(), shared_global.resolve()],
            seen_global_caches,
        )

    @mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "1"})
    def test_builds_all_profile_linked_benchmarks_before_candidate_link(self) -> None:
        paths = PipelinePaths.create(self.root / "run")
        paths.merged_profile.write_bytes(b"production profile")
        built_selectors: list[str] = []
        supplement_events: list[str] = []

        def fake_build(_toolchain, _repo_root, output_dir, plan, *, global_cache=None):
            self.assertEqual(paths.global_cache, global_cache)
            built_selectors.append(plan.selector)
            control = output_dir / "external-control" / plan.profile_module
            candidate = output_dir / "candidate" / plan.profile_module
            profile = output_dir / "profiles" / "merged.profdata"
            ir = output_dir / "ir" / "profile-use.ll"
            for path in (control, candidate, profile, ir):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"evidence")
            return BenchmarkPair(
                selector=plan.selector,
                control_binary=control,
                candidate_binary=candidate,
                bitcode_sha256="b" * 64,
                merged_raw_profiles=1,
                merged_profile=profile,
                profile_use_ir=ir,
            )

        def fake_create(_toolchain, **kwargs):
            supplement_events.append(f"create:{kwargs['output_text'].stem}")
            output_text = kwargs["output_text"]
            output_text.write_text("supplement\n")
            return ProfileSupplement(
                text="supplement\n",
                function_names=("fx;core.output.diff.compute",),
                total_counter_value=8,
            )

        def fake_merge(_toolchain, **kwargs):
            supplement_events.append(
                f"merge:{kwargs['supplement_text'].stem}"
            )

        with (
            mock.patch(
                "scripts.pgso.qualify.build_benchmark_pair",
                side_effect=fake_build,
            ),
            mock.patch(
                "scripts.pgso.qualify.create_profile_supplement",
                side_effect=fake_create,
            ),
            mock.patch(
                "scripts.pgso.qualify.merge_profile_supplement",
                side_effect=fake_merge,
            ) as merge,
        ):
            linked = build_profile_linked_benchmarks(
                object(),
                self.root,
                paths,
            )

        self.assertEqual(
            tuple(plan.selector for plan in BENCHMARK_PLANS),
            tuple(linked),
        )
        self.assertEqual(
            tuple(plan.selector for plan in BENCHMARK_PLANS),
            tuple(built_selectors),
        )
        self.assertEqual(len(BENCHMARK_PLANS), merge.call_count)
        self.assertEqual(
            [
                *(f"create:{plan.selector}" for plan in BENCHMARK_PLANS),
                *(f"merge:{plan.selector}" for plan in BENCHMARK_PLANS),
            ],
            supplement_events,
        )

        def fake_map(_toolchain, **kwargs):
            kwargs["output_text"].write_text("mapped text\n")
            kwargs["output_profile"].write_bytes(b"mapped profile")
            return MappedProfile(
                text="mapped text\n",
                compatible_function_names=("core.output.diff.compute",),
                total_counter_value=16,
            )

        def fake_link(_toolchain, pair_paths, **_kwargs):
            pair_paths.profile_use_ir.write_text("profile-use IR\n")
            return pair_paths.candidate_binary

        with (
            mock.patch(
                "scripts.pgso.qualify.create_mapped_benchmark_profile",
                side_effect=fake_map,
            ),
            mock.patch("scripts.pgso.qualify.apply_profile") as apply,
            mock.patch(
                "scripts.pgso.qualify.link_candidate",
                side_effect=fake_link,
            ) as link,
        ):
            linked = relink_profile_linked_benchmarks(
                object(),
                paths,
                linked,
            )

        # The measured candidates build with the production flags.
        self.assertEqual(len(BENCHMARK_PLANS), apply.call_count)
        self.assertEqual(len(BENCHMARK_PLANS), link.call_count)
        for call in (*apply.call_args_list, *link.call_args_list):
            self.assertIs(True, call.kwargs["production_flags"])

        with mock.patch(
            "scripts.pgso.qualify.verify_supplement_functions",
            return_value={"core.output.diff.compute": "speed"},
        ):
            evidence = profile_linked_benchmark_evidence(
                linked,
                "production IR",
            )
        self.assertEqual(tuple(linked), tuple(evidence))
        self.assertTrue(
            all(
                item["functions"]
                == {"core.output.diff.compute": "speed"}
                for item in evidence.values()
            )
        )

    def test_profile_linked_benchmark_verifies_renumbered_generic_names_per_ir(self) -> None:
        paths = PipelinePaths.create(self.root / "run")
        linked: dict[str, ProfileLinkedBenchmark] = {}
        expected_bench_ir_names: dict[str, tuple[str, ...]] = {}
        expected_prod_names: dict[str, tuple[str, ...]] = {}
        for index, plan in enumerate(BENCHMARK_PLANS):
            pair_paths = PipelinePaths.create(
                paths.root / "heavy" / plan.selector,
                selector=plan.selector,
            )
            pair_paths.profile_use_ir.write_text(f"benchmark IR {plan.selector}\n")
            pair_paths.merged_profile.write_bytes(b"bench-profile")
            pair_paths.control_binary.parent.mkdir(parents=True, exist_ok=True)
            pair_paths.control_binary.write_bytes(b"control")
            pair_paths.candidate_binary.write_bytes(b"candidate")
            bench_name = f"{plan.function_prefixes[0]}isSubsequence__func_{700 + index}"
            prod_name = f"{plan.function_prefixes[0]}isSubsequence__func_{7100 + index}"
            expected_bench_ir_names[plan.selector] = (bench_name,)
            expected_prod_names[plan.selector] = (prod_name,)
            supplement_path = paths.profiles / f"supplement-{plan.selector}.proftext"
            supplement_path.write_text("supplement\n")
            linked[plan.selector] = ProfileLinkedBenchmark(
                pair=BenchmarkPair(
                    selector=plan.selector,
                    control_binary=pair_paths.control_binary,
                    candidate_binary=pair_paths.candidate_binary,
                    bitcode_sha256="b" * 64,
                    merged_raw_profiles=1,
                    merged_profile=pair_paths.merged_profile,
                    profile_use_ir=pair_paths.profile_use_ir,
                ),
                supplement_path=supplement_path,
                supplement=ProfileSupplement(
                    text="supplement\n",
                    function_names=(f"fx;{prod_name}",),
                    source_function_names=(f"{plan.profile_module};{bench_name}",),
                    total_counter_value=42,
                ),
            )

        seen_calls: list[tuple[str, tuple[str, ...], str]] = []

        def fake_verify(
            ir_text: str,
            names: object,
            *,
            production_module: str = "fx",
        ) -> dict[str, str]:
            name_tuple = tuple(names)  # type: ignore[arg-type]
            seen_calls.append((ir_text, name_tuple, production_module))
            return {
                name.removeprefix(f"{production_module};"): "speed"
                for name in name_tuple
            }

        def fake_map(_toolchain: object, **kwargs: object) -> MappedProfile:
            kwargs["output_text"].write_text("mapped\n")  # type: ignore[attr-defined]
            kwargs["output_profile"].write_bytes(b"mapped")  # type: ignore[attr-defined]
            dest = str(kwargs["destination_module"])
            for plan in BENCHMARK_PLANS:
                if plan.profile_module == dest:
                    return MappedProfile(
                        text="mapped\n",
                        compatible_function_names=expected_bench_ir_names[plan.selector],
                        total_counter_value=42,
                    )
            raise AssertionError(f"unexpected destination_module: {dest}")

        paths.merged_profile.write_bytes(b"prod-profile")
        with (
            mock.patch(
                "scripts.pgso.qualify.create_mapped_benchmark_profile",
                side_effect=fake_map,
            ),
            mock.patch("scripts.pgso.qualify.apply_profile"),
            mock.patch(
                "scripts.pgso.qualify.link_candidate",
                side_effect=lambda _tc, pp, **_k: pp.candidate_binary,
            ),
            mock.patch(
                "scripts.pgso.qualify.verify_supplement_functions",
                side_effect=fake_verify,
            ),
        ):
            relinked = relink_profile_linked_benchmarks(
                object(),
                paths,
                linked,
            )

        self.assertEqual(
            {
                (
                    f"benchmark IR {plan.selector}\n",
                    (f"{plan.profile_module};{expected_bench_ir_names[plan.selector][0]}",),
                    plan.profile_module,
                )
                for plan in BENCHMARK_PLANS
            },
            set(seen_calls),
        )

        seen_calls.clear()
        with mock.patch(
            "scripts.pgso.qualify.verify_supplement_functions",
            side_effect=fake_verify,
        ):
            evidence = profile_linked_benchmark_evidence(
                relinked,
                "production IR",
            )

        expected_evidence_calls: list[tuple[str, tuple[str, ...], str]] = []
        for plan in BENCHMARK_PLANS:
            expected_evidence_calls.append(
                (
                    "production IR",
                    (f"fx;{expected_prod_names[plan.selector][0]}",),
                    "fx",
                )
            )
            expected_evidence_calls.append(
                (
                    f"benchmark IR {plan.selector}\n",
                    (f"{plan.profile_module};{expected_bench_ir_names[plan.selector][0]}",),
                    plan.profile_module,
                )
            )
        self.assertEqual(expected_evidence_calls, seen_calls)
        for plan in BENCHMARK_PLANS:
            self.assertEqual(
                {expected_prod_names[plan.selector][0]: "speed"},
                evidence[plan.selector]["functions"],
            )

    def test_evidence_recorder_is_fail_closed_and_writes_atomically(self) -> None:
        manifest = self.root / "manifest.json"
        recorder = EvidenceRecorder(
            manifest,
            command="all",
            configuration={"target": "aarch64-macos", "samples": 50},
        )
        recorder.stage("validate", "passed", {"source_sha": "a" * 40})
        recorder.fail("profile-use", PgsoError("optimizer warning"))

        payload = json.loads(manifest.read_text())
        self.assertEqual(1, payload["schema_version"])
        self.assertEqual("failed", payload["status"])
        self.assertEqual("profile-use", payload["stage"])
        self.assertFalse(payload["eligible"])
        self.assertEqual("optimizer warning", payload["error"])
        self.assertFalse(any(self.root.glob(".manifest.json.*.tmp")))

    def test_evidence_recorder_streams_stage_lifecycle_and_duration(self) -> None:
        stdout = io.StringIO()

        with contextlib.redirect_stdout(stdout):
            recorder = EvidenceRecorder(
                self.root / "manifest.json",
                command="all",
                configuration={"target": "aarch64-macos", "samples": 50},
            )
            recorder.stage("validate", "running")
            recorder.stage("validate", "passed")
            recorder.stage("profile-use", "running")
            recorder.fail("profile-use", PgsoError("optimizer warning"))

        output = stdout.getvalue()
        self.assertIn("[pgso] stage started: validate", output)
        self.assertRegex(
            output,
            r"\[pgso\] stage passed in \d+\.\d{3}s: validate",
        )
        self.assertIn("[pgso] stage started: profile-use", output)
        self.assertRegex(
            output,
            (
                r"\[pgso\] stage failed in \d+\.\d{3}s: "
                r"profile-use: optimizer warning"
            ),
        )
        payload = json.loads((self.root / "manifest.json").read_text())
        passed_stage = payload["stages"][1]
        failed_stage = payload["stages"][3]
        self.assertIn("elapsed_seconds", passed_stage)
        self.assertIn("elapsed_seconds", failed_stage)
        self.assertGreaterEqual(passed_stage["elapsed_seconds"], 0)
        self.assertGreaterEqual(failed_stage["elapsed_seconds"], 0)

    def test_evidence_recorder_cannot_mark_incomplete_work_eligible(self) -> None:
        recorder = EvidenceRecorder(
            self.root / "manifest.json",
            command="all",
            configuration={"target": "aarch64-macos", "samples": 50},
        )
        with self.assertRaisesRegex(PgsoError, "required evidence"):
            recorder.complete()

    @mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "3"})
    def test_concurrent_benchmarks_merge_in_plan_order_after_all_supplements(self) -> None:
        paths = PipelinePaths.create(self.root / "parallel")
        selectors = [plan.selector for plan in BENCHMARK_PLANS]
        barrier = threading.Barrier(len(selectors), timeout=5)
        ready = {name: threading.Event() for name in selectors}
        ready[selectors[-1]].set()
        events = []

        def build(_toolchain, _repo_root, output_dir, plan, *, global_cache=None):
            self.assertEqual(paths.global_cache, global_cache)
            barrier.wait()
            return types.SimpleNamespace(merged_profile=output_dir / "profile", profile_use_ir=output_dir / "ir")

        def prepare(_toolchain, **kwargs):
            name = kwargs["output_text"].stem
            self.assertTrue(ready[name].wait(5))
            events.append(f"create:{name}")
            index = selectors.index(name)
            if index > 0:
                ready[selectors[index - 1]].set()
            return ProfileSupplement(text="supplement", function_names=(name,), total_counter_value=8)

        def merge(_toolchain, **kwargs):
            events.append(f"merge:{kwargs['supplement_text'].stem}")

        with (
            mock.patch("scripts.pgso.qualify.build_benchmark_pair", side_effect=build),
            mock.patch("scripts.pgso.qualify.create_profile_supplement", side_effect=prepare),
            mock.patch("scripts.pgso.qualify.merge_profile_supplement", side_effect=merge),
        ):
            linked = build_profile_linked_benchmarks(object(), self.root, paths)
        self.assertEqual(selectors, list(linked))
        self.assertEqual(
            [*(f"create:{name}" for name in reversed(selectors)), *(f"merge:{name}" for name in selectors)],
            events,
        )

    def test_relink_profile_linked_benchmarks_runs_concurrently_and_preserves_plan_order(self) -> None:
        paths = PipelinePaths.create(self.root / "relink-conc")
        paths.merged_profile.write_bytes(b"production profile")
        linked_in: dict[str, ProfileLinkedBenchmark] = {}
        for plan in BENCHMARK_PLANS:
            pair_root = paths.root / "heavy" / plan.selector
            pair_paths = PipelinePaths.create(pair_root, selector=plan.selector)
            pair_paths.merged_profile.write_bytes(b"bench")
            linked_in[plan.selector] = ProfileLinkedBenchmark(
                pair=BenchmarkPair(
                    selector=plan.selector,
                    control_binary=pair_root / "external-control" / plan.profile_module,
                    candidate_binary=pair_paths.candidate_binary,
                    bitcode_sha256="b" * 64,
                    merged_raw_profiles=1,
                    merged_profile=pair_paths.merged_profile,
                    profile_use_ir=pair_paths.profile_use_ir,
                ),
                supplement_path=paths.profiles / "supplements" / f"{plan.selector}.proftext",
                supplement=ProfileSupplement(
                    text="supplement\n",
                    function_names=("fx;core.output.diff.compute",),
                    total_counter_value=8,
                ),
            )

        barrier = threading.Barrier(len(BENCHMARK_PLANS), timeout=5)

        def fake_map(_toolchain, **kwargs):
            barrier.wait()
            kwargs["output_text"].write_text("mapped\n")
            kwargs["output_profile"].write_bytes(b"mapped")
            return MappedProfile(text="mapped\n", compatible_function_names=("core.output.diff.compute",), total_counter_value=16)

        def fake_apply(_tc, pair_paths, _sha, **_kwargs):
            pair_paths.profile_use_ir.write_text("ir\n")

        with (
            mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "3"}),
            mock.patch("scripts.pgso.qualify.create_mapped_benchmark_profile", side_effect=fake_map),
            mock.patch("scripts.pgso.qualify.apply_profile", side_effect=fake_apply),
            mock.patch("scripts.pgso.qualify.link_candidate", side_effect=lambda _tc, pp, **_k: pp.candidate_binary),
            mock.patch("scripts.pgso.qualify.verify_supplement_functions", return_value={"core.output.diff.compute": "speed"}),
        ):
            relinked = relink_profile_linked_benchmarks(object(), paths, linked_in)

        self.assertEqual(tuple(plan.selector for plan in BENCHMARK_PLANS), tuple(relinked))

    def test_build_profile_linked_benchmarks_cancels_siblings_and_skips_merge_on_failure(self) -> None:
        paths = PipelinePaths.create(self.root / "bench-fail")
        started = threading.Barrier(2, timeout=5)
        cancelled = threading.Event()

        def build(_toolchain, _repo_root, _output_dir, plan, *, global_cache=None):
            self.assertEqual(paths.global_cache, global_cache)
            self.assertIn(plan.selector, ("file_index", "ui_activity"))
            started.wait()
            if plan.selector == "ui_activity":
                raise PgsoError("benchmark build failed")
            self.assertTrue(runner._worker_cancel_event().wait(5))
            cancelled.set()
            raise runner.PipelineCancelled("cancelled")

        with (
            mock.patch.dict(os.environ, {"PGSO_BUILD_WORKERS": "2"}),
            mock.patch("scripts.pgso.qualify.build_benchmark_pair", side_effect=build),
            mock.patch("scripts.pgso.qualify.merge_profile_supplement") as merge,
            self.assertRaisesRegex(PgsoError, "benchmark build failed"),
        ):
            build_profile_linked_benchmarks(object(), self.root, paths)
        self.assertTrue(cancelled.is_set())
        merge.assert_not_called()

    def test_cancelled_sample_stops_measurement_loop_immediately(self) -> None:
        from scripts.pgso.qualify import MINIMUM_SAMPLES, measure_alternating

        calls = 0

        def sample_runner(label: str, _binary: pathlib.Path, _argv: tuple[str, ...], index: int) -> float:
            nonlocal calls
            calls += 1
            raise runner.PipelineCancelled(f"cancelled at {label}[{index}]")

        with self.assertRaisesRegex(runner.PipelineCancelled, "cancelled at control\\[0\\]"):
            measure_alternating(
                name="cancel-check",
                control_binary=self.root / "control",
                candidate_binary=self.root / "candidate",
                argv=("--version",),
                samples=MINIMUM_SAMPLES,
                sample_runner=sample_runner,
            )
        self.assertEqual(1, calls)

    def test_interactive_first_frame_runs_uses_whole_balanced_cycles_with_unchanged_limit(self) -> None:
        from scripts.pgso.qualify import (
            INTERACTIVE_ASK_ROUNDS,
            INTERACTIVE_FIRST_FRAME_RUNS,
            MAXIMUM_REGRESSION,
        )

        self.assertEqual(30, INTERACTIVE_FIRST_FRAME_RUNS)
        self.assertEqual(0, INTERACTIVE_FIRST_FRAME_RUNS % 3)
        self.assertEqual(30, INTERACTIVE_ASK_ROUNDS)
        self.assertEqual(0, INTERACTIVE_ASK_ROUNDS % 3)
        self.assertEqual(0.10, MAXIMUM_REGRESSION)

    def test_measure_ask_case_runs_arms_in_predecessor_balanced_order(self) -> None:
        import collections
        from scripts.pgso.qualify import _measure_ask_case

        ctrl = self.root / "ctrl"
        aa = self.root / "aa"
        cand = self.root / "cand"
        for p in (ctrl, aa, cand):
            p.write_bytes(b"bin")
        seen: list[str] = []
        by_path = {str(ctrl): "control", str(aa): "aa", str(cand): "candidate"}

        def fake_time(argv, **_kwargs):
            seen.append(by_path[argv[-1]])
            return 0.05

        with mock.patch("scripts.pgso.qualify._time_interactive_command", side_effect=fake_time):
            res, aa_rec = _measure_ask_case(
                repo_root=self.root,
                name="ask-streaming-tools",
                script="./streaming-tools.ts",
                control_binary=ctrl,
                aa_control_binary=aa,
                candidate_binary=cand,
                work_dir=self.root / "work",
                bun="bun",
                rounds=6,
                warmup=1,
                retry_speed_failures=False,
            )

        self.assertTrue(res.passed)
        self.assertEqual(6, aa_rec["samples"])
        self.assertEqual(3 + 18, len(seen), seen)
        warmup_seq, measured_seq = seen[:3], seen[3:]
        self.assertEqual({"control": 1, "aa": 1, "candidate": 1}, dict(collections.Counter(warmup_seq)))
        self.assertEqual({"control": 6, "aa": 6, "candidate": 6}, dict(collections.Counter(measured_seq)))
        pairs = collections.Counter(zip((warmup_seq[-1], *measured_seq[:-1]), measured_seq))
        expected = {(p, c): 2 for p in ("control", "aa", "candidate") for c in ("control", "aa", "candidate")}
        self.assertEqual(expected, dict(pairs))


if __name__ == "__main__":
    unittest.main()
