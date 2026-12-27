"""Tests for scripts/pgso/parallel.py and scripts/pgso/parallel_native.py."""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import pathlib
import select
import signal
import sys
import tempfile
import threading
import time
import types
import unittest
from unittest import mock

from scripts import child_process
from scripts.pgso import distributed, parallel, parallel_native
from scripts.pgso.model import PgsoError
from scripts.pgso.runner import PipelineCancelled, cancellation_guard

FAKE_SHA = "a" * 40
OTHER_SHA = "b" * 40


def _fake_toolchain(
    target: str = "x86_64-linux",
    *,
    zig_version: str = "0.17.1",
    llvm_version: str = "22.1.8",
) -> types.SimpleNamespace:
    return types.SimpleNamespace(
        target=target,
        host_arch="x86_64" if target == "x86_64-linux" else "arm64",
        zig_version=zig_version,
        llvm_version=llvm_version,
        platform=mock.Mock(check_host=mock.Mock(return_value=None)),
    )


def _write_json(path: pathlib.Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def _write_driver_manifest(
    root: pathlib.Path,
    *,
    target: str = "x86_64-linux",
    source_sha: str = FAKE_SHA,
    status: str = "passed",
    update_channel: str = "stable",
    zig_version: str = "0.17.1",
    llvm_version: str = "22.1.8",
) -> pathlib.Path:
    path = root / "driver" / "manifest.json"
    _write_json(
        path,
        {
            "schema_version": 1,
            "kind": "driver",
            "status": status,
            "target": target,
            "source_sha": source_sha,
            "update_channel": update_channel,
            "zig_version": zig_version,
            "llvm_version": llvm_version,
            "elapsed_seconds": 1.2,
            "log": str(root / "logs" / "driver.log"),
        },
    )
    return path


def _write_unit_shard_manifest(
    root: pathlib.Path,
    index: int,
    *,
    count: int = 5,
    target: str = "x86_64-linux",
    source_sha: str = FAKE_SHA,
    status: str = "passed",
    update_channel: str = "stable",
    zig_version: str = "0.17.1",
    llvm_version: str = "22.1.8",
    passed_count: int = 100,
    failed_count: int = 0,
) -> pathlib.Path:
    path = root / parallel_native.unit_shard_dir_name(index, count) / "manifest.json"
    _write_json(
        path,
        {
            "schema_version": 1,
            "kind": "unit-shard",
            "status": status,
            "shard_index": index,
            "shard_count": count,
            "shard": f"{index}/{count}",
            "target": target,
            "source_sha": source_sha,
            "update_channel": update_channel,
            "zig_version": zig_version,
            "llvm_version": llvm_version,
            "summary": {"shard": f"{index}/{count}", "tests": {"passed": passed_count, "skipped": 0, "failed": failed_count}},
            "elapsed_seconds": 5.0,
            "log": str(root / "logs" / f"unit-{index}.log"),
        },
    )
    return path


class ParallelCliTests(unittest.TestCase):
    def test_qualify_parses_required_and_optional_flags(self) -> None:
        args = parallel.parse_args(
            [
                "--target",
                "aarch64-macos",
                "--output-dir",
                "/tmp/out",
                "--llvm-bin",
                "/opt/llvm/bin",
                "--hyperfine",
                "/opt/bin/hyperfine",
                "--bun",
                "/opt/bin/bun",
                "--zig",
                "/opt/bin/zig",
                "--workers",
                "12",
                "--retry",
            ]
        )
        self.assertEqual("qualify", args.mode)
        self.assertEqual("aarch64-macos", args.target)
        self.assertEqual(pathlib.Path("/tmp/out"), args.output_dir)
        self.assertEqual("/opt/llvm/bin", args.llvm_bin)
        self.assertEqual("/opt/bin/hyperfine", args.hyperfine)
        self.assertEqual("/opt/bin/bun", args.bun)
        self.assertEqual("/opt/bin/zig", args.zig)
        self.assertEqual(12, args.workers)
        self.assertTrue(args.retry)
        self.assertIsNone(args.native_tests_dir)

    def test_workers_must_be_1_to_32(self) -> None:
        base = ["--target", "x86_64-linux", "--output-dir", "/tmp/out", "--llvm-bin", "/llvm"]
        for valid in ("1", "8", "16", "17", "24", "32"):
            parsed = parallel.parse_args([*base, "--workers", valid])
            self.assertEqual(int(valid), parsed.workers)
        for bad in ("0", "-1", "33", "32000", "abc", "True", "False"):
            with (
                self.subTest(bad=bad),
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                parallel.parse_args([*base, "--workers", bad])

    def test_rejects_removed_or_skip_flags(self) -> None:
        base = ["--target", "x86_64-linux", "--output-dir", "/tmp/out", "--llvm-bin", "/llvm"]
        for removed in (
            ["--update-channel", "dev"],
            ["--samples", "10"],
            ["--corpus", "/tmp/c.json"],
            ["--weights", "/tmp/w.json"],
            ["--timeout-seconds", "60"],
            ["--native-tests", "skip"],
            ["--skip-native-tests"],
            ["--unit-test-shards", "3"],
        ):
            with (
                self.subTest(flag=removed),
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                parallel.parse_args([*base, *removed])

    def test_external_measurements_require_a_run_id_and_never_authorize_a_release(self) -> None:
        base = ["--target", "x86_64-linux", "--output-dir", "/tmp/out", "--llvm-bin", "/llvm"]
        where = ["--measurements-dir", "/tmp/incoming"]
        run = ["--measurement-run-id", "test-1"]
        args = parallel.parse_args([*base, *where, *run])
        self.assertEqual(pathlib.Path("/tmp/incoming"), args.measurements_dir)
        self.assertEqual("test-1", args.measurement_run_id)
        for missing in (where, run):
            with self.subTest(args=missing), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                parallel.parse_args([*base, *missing])
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(
            os.environ, {"PGSO_RELEASE_BUILD": "1", "FX_GOOGLE_OAUTH_CLIENT_SECRET": "test"},
        ):
            args.output_dir = pathlib.Path(tmp) / "out"
            with self.assertRaisesRegex(PgsoError, "diagnostic"):
                parallel.run_parallel_qualification(args)
            self.assertFalse((args.output_dir / "seed").exists())

    def test_native_tests_subcommand_validates_target_and_5_shards(self) -> None:
        parsed = parallel.parse_args(
            [
                "native-tests",
                "--target",
                "x86_64-linux",
                "--output-dir",
                "/tmp/native",
                "--llvm-bin",
                "/llvm",
                "--only",
                "unit-shard",
                "--shard",
                "3/5",
                "--workers",
                "2",
            ]
        )
        self.assertEqual("native-tests", parsed.mode)
        self.assertEqual("unit-shard", parsed.only)
        self.assertEqual((3, 5), parsed.shard)

        for bad_args in (
            ["native-tests", "--target", "aarch64-macos", "--output-dir", "/tmp/n", "--llvm-bin", "/llvm", "--only", "unit-shard", "--shard", "1/5"],
            ["native-tests", "--target", "x86_64-linux", "--output-dir", "/tmp/n", "--llvm-bin", "/llvm", "--only", "unit-shard"],
            ["native-tests", "--target", "x86_64-linux", "--output-dir", "/tmp/n", "--llvm-bin", "/llvm", "--only", "unit-shard", "--shard", "1/3"],
            ["native-tests", "--target", "x86_64-linux", "--output-dir", "/tmp/n", "--llvm-bin", "/llvm", "--only", "driver", "--shard", "1/5"],
        ):
            with (
                self.subTest(bad_args=bad_args),
                contextlib.redirect_stderr(io.StringIO()),
                self.assertRaises(SystemExit),
            ):
                parallel.parse_args(bad_args)


class PlanAndIsolationTests(unittest.TestCase):
    def test_build_plans_uses_default_shard_counts_and_custom_worker_counts(self) -> None:
        default_mac = parallel.build_plans(
            target="aarch64-macos",
            workers=None,
            source_sha=FAKE_SHA,
            corpus_path=distributed.DEFAULT_CORPUS,
            weights_path=distributed.DEFAULT_WEIGHTS,
        )
        self.assertEqual(5, len(default_mac["training"]))
        self.assertEqual(7, len(default_mac["behavior"]))
        self.assertEqual(2, len(default_mac["measure"]))
        self.assertEqual(7, default_mac["workers"])

        corpus = distributed.load_corpus(distributed.DEFAULT_CORPUS, repo_root=parallel.REPO_ROOT)
        training = [scenario.name for scenario in corpus.scenarios]
        behavior = [scenario.name for scenario in corpus.candidate_scenarios]
        for count in (1, 7, 8, 9, 12, 16, 24, 32):
            with self.subTest(workers=count):
                plan = parallel.build_plans(
                    target="aarch64-macos",
                    workers=count,
                    source_sha=FAKE_SHA,
                    corpus_path=distributed.DEFAULT_CORPUS,
                    weights_path=distributed.DEFAULT_WEIGHTS,
                )
                self.assertEqual(min(count, len(training)), len(plan["training"]))
                assigned = [name for row in plan["training"] for name in row["scenarios"].split(",")]
                self.assertCountEqual(training, assigned)
                self.assertEqual(min(count, len(behavior)), len(plan["behavior"]))
                assigned_behavior = [name for row in plan["behavior"] for name in row["scenarios"].split(",")]
                self.assertCountEqual(behavior, assigned_behavior)
                self.assertEqual(2, len(plan["measure"]))
                self.assertEqual(count, plan["workers"])

    def test_long_verification_files_have_exactly_one_partitioned_plan_row(self) -> None:
        expected = distributed.load_corpus(distributed.DEFAULT_CORPUS, repo_root=parallel.REPO_ROOT)
        plan = parallel.build_plans(
            target="aarch64-macos", workers=32, source_sha=FAKE_SHA,
            corpus_path=distributed.DEFAULT_CORPUS, weights_path=distributed.DEFAULT_WEIGHTS,
        )
        # pr_ci_only_scenarios (including split-only files) are excluded from behavior scheduling
        # so the plan matches distributed.py aggregate.
        split = {r["scenarios"]: r["parts"] for r in plan["behavior"] if "parts" in r}
        self.assertEqual({}, split)
        assigned = [name for row in plan["behavior"] for name in row["scenarios"].split(",")]
        self.assertCountEqual([s.name for s in expected.candidate_scenarios], assigned)
        self.assertFalse(any("parts" in row for row in plan["training"]))

        # A split scenario inside candidate_scenarios gets its own partitioned row while a
        # split pr_ci_only scenario stays excluded.
        candidate_verify = expected.verification_scenarios[0].name
        pr_ci_only_name = expected.pr_ci_only_scenarios[0].name
        with mock.patch.object(
            parallel.behavior_parts,
            "split_counts",
            return_value={candidate_verify: 2, pr_ci_only_name: 3},
        ):
            split_plan = parallel.build_plans(
                target="aarch64-macos", workers=32, source_sha=FAKE_SHA,
                corpus_path=distributed.DEFAULT_CORPUS, weights_path=distributed.DEFAULT_WEIGHTS,
            )
        self.assertEqual(
            {candidate_verify: 2},
            {r["scenarios"]: r["parts"] for r in split_plan["behavior"] if "parts" in r},
        )
        split_assigned = [name for row in split_plan["behavior"] for name in row["scenarios"].split(",")]
        self.assertCountEqual([s.name for s in expected.candidate_scenarios], split_assigned)

        # Weight validation still requires pr_ci_only_scenarios in shard-weights.json.
        with tempfile.TemporaryDirectory() as tmp:
            weights_doc = json.loads(distributed.DEFAULT_WEIGHTS.read_text(encoding="utf-8"))
            del weights_doc["scenarios"][pr_ci_only_name]
            weights_path = pathlib.Path(tmp) / "weights.json"
            weights_path.write_text(json.dumps(weights_doc), encoding="utf-8")
            with self.assertRaisesRegex(PgsoError, pr_ci_only_name):
                parallel.build_plans(
                    target="aarch64-macos", workers=4, source_sha=FAKE_SHA,
                    corpus_path=distributed.DEFAULT_CORPUS, weights_path=weights_path,
                )

    def test_parts_share_the_pool_and_do_not_publish_an_incomplete_scenario(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            parts = []
            entered = threading.Barrier(2, timeout=3)
            peak = parallel.PeakTracker()

            def run(**kwargs):
                command, = kwargs["commands"]
                part = command[command.index("--part") + 1]
                parts.append(part)
                if part != "3/3":
                    entered.wait()
                return int(part == "2/3")

            with self.assertRaisesRegex(PgsoError, "behavior-01"):
                parallel._run_parallel_shards(
                    phase="behavior", plan=[{"id": "behavior-01", "scenarios": "verify-tui-resume", "parts": 3}],
                    phase_dir=root / "behavior", output_dir=root, logs_dir=root / "logs",
                    checkpoints=parallel.CheckpointStore(root / "checkpoints"), configured_workers=2,
                    source_sha=FAKE_SHA, target="aarch64-macos", artifact_key="candidate_sha256",
                    expected_artifact_sha256="b" * 64, retry=False, peak_tracker=peak,
                    worker_runner=run, command_for_row=lambda row, dest: ("behavior-shard", str(dest)),
                )
            self.assertIn("1/3", parts)
            self.assertIn("2/3", parts)
            self.assertEqual(2, peak.peak)
            self.assertFalse((root / "behavior/behavior-01/manifest.json").exists())
            self.assertFalse((root / "checkpoints/behavior-behavior-01.json").exists())

    def test_no_queued_part_starts_after_a_worker_failed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            worker = mock.Mock(return_value=1)
            with self.assertRaisesRegex(PgsoError, "behavior-01"):
                parallel._run_parallel_shards(
                    phase="behavior", plan=[{"id": "behavior-01", "scenarios": "verify-tui-resume", "parts": 3}],
                    phase_dir=root / "behavior", output_dir=root, logs_dir=root / "logs",
                    checkpoints=parallel.CheckpointStore(root / "checkpoints"), configured_workers=1,
                    source_sha=FAKE_SHA, target="aarch64-macos", artifact_key="candidate_sha256",
                    expected_artifact_sha256="b" * 64, retry=False, peak_tracker=parallel.PeakTracker(),
                    worker_runner=worker, command_for_row=lambda row, dest: ("behavior-shard", str(dest)),
                )
            self.assertEqual(1, worker.call_count)

    def test_finished_parts_are_one_verified_checkpoint_bound_to_the_combined_result(self) -> None:
        from scripts.pgso.tests.test_behavior_parts import (
            CANDIDATE,
            SCENARIO,
            SHARD,
            part_document,
        )

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            commands = []

            def worker(**kwargs):
                argv, = kwargs["commands"]
                commands.append((kwargs["worker_name"], argv[-1]))
                _write_json(pathlib.Path(argv[1]) / "manifest.json", part_document(int(argv[-1][0])))
                return 0

            def qualify(retry):
                parallel._run_parallel_shards(
                    phase="behavior", plan=[{"id": SHARD, "scenarios": SCENARIO, "parts": 2}],
                    phase_dir=root / "behavior", output_dir=root, logs_dir=root / "logs",
                    checkpoints=parallel.CheckpointStore(root / "checkpoints"), configured_workers=2,
                    source_sha=FAKE_SHA, target="aarch64-macos", artifact_key="candidate_sha256",
                    expected_artifact_sha256=CANDIDATE, retry=retry, peak_tracker=parallel.PeakTracker(),
                    worker_runner=worker, command_for_row=lambda row, dest: ("behavior-shard", str(dest)),
                )

            qualify(False)
            self.assertCountEqual([f"behavior-{SHARD}-part-1", f"behavior-{SHARD}-part-2"], [item[0] for item in commands])
            self.assertCountEqual(["1/2", "2/2"], [item[1] for item in commands])
            proof = root / "behavior" / SHARD / "manifest.json"
            original = json.loads(proof.read_bytes())
            self.assertEqual(2, original["combined_parts"]["count"])
            self.assertEqual(1, original["result"]["passed"])
            commands.clear()
            qualify(True)
            self.assertEqual([], commands)
            original.pop("combined_parts")
            proof.write_text(json.dumps(original))
            qualify(True)
            self.assertEqual(2, len(commands))
            self.assertIn("combined_parts", json.loads(proof.read_bytes()))

    def test_scrubbed_env_removes_secrets_and_sets_pgso_build_workers(self) -> None:
        self.assertEqual(2, parallel.build_workers_from_env({}))
        self.assertEqual(4, parallel.build_workers_from_env({"PGSO_BUILD_WORKERS": "4"}))
        with self.assertRaises(PgsoError):
            parallel.build_workers_from_env({"PGSO_BUILD_WORKERS": "0"})

        env = parallel.scrubbed_base_environment(
            pathlib.Path("/opt/llvm/bin"),
            environ={
                "PATH": "/usr/bin",
                "AI_GATEWAY_API_KEY": "secret-a",
                "AI_GATEWAY_TEST_API_KEY": "secret-b",
                "VERCEL_OIDC_TOKEN": "oidc",
                "FX_GOOGLE_OAUTH_CLIENT_SECRET": "google",
                "PGSO_RELEASE_BUILD": "1",
                "PGSO_BUILD_WORKERS": "4",
                "TMUX": "/tmp/tmux-1/default,1,0",
                "TMUX_PANE": "%1",
                "LLVM_PROFILE_FILE": "/tmp/stale.profraw",
                "FX_TRACE_LOG": "/tmp/trace.log",
                "GH_TOKEN": "fixture",
                "SSH_AUTH_SOCK": "/example/agent",
                "FX_TEST_WRITE_TOKEN": "fixture",
                "UNRELATED_ENV": "must not reach a worker",
            },
        )
        for hidden in (
            "AI_GATEWAY_API_KEY",
            "AI_GATEWAY_TEST_API_KEY",
            "VERCEL_OIDC_TOKEN",
            "FX_GOOGLE_OAUTH_CLIENT_SECRET",
            "PGSO_RELEASE_BUILD",
            "PGSO_BUILD_WORKERS",
            "TMUX",
            "TMUX_PANE",
            "LLVM_PROFILE_FILE",
            "FX_TRACE_LOG",
            "GH_TOKEN",
            "SSH_AUTH_SOCK",
            "FX_TEST_WRITE_TOKEN",
            "UNRELATED_ENV",
        ):
            self.assertNotIn(hidden, env)
        self.assertEqual("0", env["FX_SOUND"])
        self.assertEqual("stable", env["FX_E2E_BUILD_CHANNEL"])
        self.assertEqual("/opt/llvm/bin", env["FX_PGSO_LLVM_BIN"])
        self.assertEqual("/opt/llvm/bin", env["FX_PGSO_TEST_LLVM_BIN"])

    def test_resolve_release_build_requires_secret_only_for_release_builds(self) -> None:
        self.assertEqual((False, None), parallel.resolve_release_build({}))
        self.assertEqual((False, None), parallel.resolve_release_build({"FX_GOOGLE_OAUTH_CLIENT_SECRET": "ignored"}))
        self.assertEqual((False, None), parallel.resolve_release_build({"PGSO_RELEASE_BUILD": "0", "FX_GOOGLE_OAUTH_CLIENT_SECRET": "ignored"}))
        self.assertEqual(
            (True, "test-oauth-value"),
            parallel.resolve_release_build({"PGSO_RELEASE_BUILD": "1", "FX_GOOGLE_OAUTH_CLIENT_SECRET": "test-oauth-value"}),
        )
        for bad_env in (
            {"PGSO_RELEASE_BUILD": "1"},
            {"PGSO_RELEASE_BUILD": "1", "FX_GOOGLE_OAUTH_CLIENT_SECRET": "   "},
            {"PGSO_RELEASE_BUILD": "true", "FX_GOOGLE_OAUTH_CLIENT_SECRET": "val"},
        ):
            with self.subTest(bad_env=bad_env), self.assertRaises(PgsoError):
                parallel.resolve_release_build(bad_env)

    def test_private_e2e_worker_preserves_group_read_for_project_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            run = parallel._make_worker_runner(
                workers_root=root, repo_root=root, source_sha=FAKE_SHA,
                target="aarch64-macos", base_env={}, bun=None,
            )
            before = os.umask(0o077)
            try:
                with mock.patch.object(parallel, "prepared_isolated_worker", return_value=contextlib.nullcontext((root, {}))):
                    for e2e, name in ((True, "project"), (False, "native")):
                        command = (sys.executable, "-c", f"import os; os.close(os.open('{name}', os.O_CREAT, 0o640))")
                        self.assertEqual(0, run(worker_name=name, commands=[command], log_path=root / "log", install_e2e=e2e))
            finally:
                after = os.umask(before)
            self.assertEqual(0o077, after)
            self.assertEqual(0o640, (root / "project").stat().st_mode & 0o777)
            self.assertEqual(0o600, (root / "native").stat().st_mode & 0o777)
            self.assertEqual(0o600, (root / "log").stat().st_mode & 0o777)

    def test_worker_timeout_keeps_partial_output_in_the_log(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            log = root / "logs" / "unit-tests-3of5.log"
            argv = (sys.executable, "-c", "print('started', flush=True); import threading; threading.Event().wait()")
            with self.assertRaisesRegex(PgsoError, "timed out.*unit-tests-3of5.log"):
                parallel._run_to_log(argv, cwd=root, env={}, log_path=log, timeout_s=2)
            self.assertIn("\nstarted\n", log.read_text())

    def test_worker_temp_paths_fit_terminal_and_socket_limits(self) -> None:
        for target, length in (("aarch64-macos", 25), ("x86_64-linux", 7)):
            with self.subTest(target=target), contextlib.ExitStack() as stack:
                paths = set()
                for _ in range(16):
                    path = parallel.create_worker_temp_dir(target)
                    stack.callback(parallel._remove_worker_temp_dir, path)
                    self.assertEqual(path.parent, pathlib.Path("/tmp"))
                    self.assertEqual(len(str(path)), length)
                    self.assertEqual(path.stat().st_mode & 0o777, 0o700)
                    self.assertNotIn(path, paths)
                    paths.add(path)
            self.assertFalse(any(path.exists() for path in paths))

    def test_mac_uses_only_a_private_short_worker_root(self) -> None:
        with contextlib.ExitStack() as stack:
            private = parallel.create_worker_temp_dir("x86_64-linux").resolve()
            stack.callback(parallel._remove_worker_temp_dir, private)
            for invalid in ("relative", "/tmp", str(private / "overlong")):
                with (
                    self.subTest(root=invalid),
                    mock.patch.dict(os.environ, PGSO_WORKER_TMP=invalid),
                    self.assertRaises(PgsoError),
                ):
                    parallel.create_worker_temp_dir("aarch64-macos")
            if len(str(private)) <= 8:
                with mock.patch.dict(os.environ, PGSO_WORKER_TMP=str(private)):
                    private.chmod(0o755)
                    with self.assertRaises(PgsoError):
                        parallel.create_worker_temp_dir("aarch64-macos")
                    private.chmod(0o700)
                    path = parallel.create_worker_temp_dir("aarch64-macos")
                    self.assertEqual(private, path.parent)
                    self.assertLessEqual(len(str(path)), 12)
                    self.assertEqual(0o700, path.stat().st_mode & 0o777)

    def test_linux_temp_never_claims_an_existing_path(self) -> None:
        with mock.patch.object(os, "mkdir", side_effect=FileExistsError) as create:
            with self.assertRaisesRegex(PgsoError, "no free short worker temp"):
                parallel.create_worker_temp_dir("x86_64-linux")
            self.assertEqual(128, create.call_count)

    def test_worker_rejects_unverified_keychain_and_cleans_up(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp) / "worker"
            home.mkdir()
            for rc in (0, 1):
                with (
                    self.subTest(rc=rc),
                    mock.patch.dict(os.environ, PGSO_TEST_KEYCHAIN="1"),
                    mock.patch.object(child_process, "run", return_value=mock.Mock(returncode=rc, stdout="other")),
                    self.assertRaisesRegex(PgsoError, "Keychain"),
                    parallel._worker_keychain(home, True),
                ):
                    self.fail("unexpected worker start")
                self.assertEqual([home], list(home.parent.iterdir()))
                self.assertFalse((home / "Library/Keychains").is_symlink())

    def test_worker_keychain_is_private_opt_in_and_removed_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            def security(command, *, env, **kwargs):
                self.assertEqual(set(env), {"HOME", "CFFIXED_USER_HOME", "PATH", "SHELL"})
                self.assertEqual(env["HOME"], env["CFFIXED_USER_HOME"])
                self.assertNotEqual(env["HOME"], str(root))
                self.assertEqual(command[0], "/usr/bin/security")
                login = pathlib.Path(env["HOME"]) / "Library/Keychains/login.keychain-db"
                if command[1] == "create-keychain":
                    self.assertEqual(command[-1], str(login))
                    login.touch(exist_ok=False)
                return mock.Mock(returncode=0, stdout=f'    "{login}"\n')

            with (
                mock.patch.object(parallel, "_fetch_worker_checkout"),
                mock.patch.object(parallel, "_run_to_log", return_value=0),
                mock.patch.object(child_process, "run", side_effect=security) as run,
                mock.patch.dict(os.environ, PGSO_TEST_KEYCHAIN="1"),
            ):
                worker = {
                    "workers_root": root, "worker_name": "mac", "repo_root": root, "source_sha": FAKE_SHA,
                    "target": "aarch64-macos", "base_env": {}, "bun": pathlib.Path("bun"),
                }
                with parallel.prepared_isolated_worker(**worker, install_e2e=False):
                    run.assert_not_called()
                with (
                    self.assertRaisesRegex(RuntimeError, "interrupted"),
                    parallel.prepared_isolated_worker(**worker, install_e2e=True) as (_, env),
                ):
                    link = pathlib.Path(env["HOME"]) / "Library/Keychains"
                    self.assertTrue(link.is_symlink())
                    folder = link.resolve(strict=True)
                    self.assertTrue((folder / "login.keychain-db").is_file())
                    self.assertNotIn("PGSO_TEST_KEYCHAIN", env)
                    raise RuntimeError("interrupted")
                self.assertFalse(link.is_symlink())
                self.assertFalse(folder.exists())
                with mock.patch.dict(os.environ, PGSO_TEST_KEYCHAIN="0"):
                    run.reset_mock()
                    with parallel.prepared_isolated_worker(**worker, install_e2e=True):
                        run.assert_not_called()

    def test_mac_worker_has_a_private_keychain_folder_even_when_the_launcher_has_none(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fake_host = root / "service-home"
            fake_host.mkdir()
            with (
                mock.patch.object(parallel, "_fetch_worker_checkout"),
                mock.patch.object(pathlib.Path, "home", return_value=fake_host),
                parallel.prepared_isolated_worker(
                    workers_root=root, worker_name="mac", repo_root=root, source_sha=FAKE_SHA,
                    target="aarch64-macos", base_env={}, bun=None, install_e2e=False,
                ) as (_, env),
            ):
                folder = pathlib.Path(env["HOME"]) / "Library" / "Keychains"
                self.assertTrue(folder.is_dir())
                self.assertFalse(folder.is_symlink())
                self.assertEqual([], list(fake_host.iterdir()))

    def test_prepared_isolated_worker_clones_worktree_and_detached_hosts_repo_with_full_history(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            origin = root / "origin"
            origin.mkdir()
            git_env = {
                "PATH": os.environ["PATH"],
                "GIT_AUTHOR_NAME": "Test",
                "GIT_AUTHOR_EMAIL": "t@example.com",
                "GIT_COMMITTER_NAME": "Test",
                "GIT_COMMITTER_EMAIL": "t@example.com",
            }
            child_process.run(["git", "init", "-q"], cwd=str(origin), env=git_env, timeout_s=30, check=True)
            (origin / "tests" / "e2e").mkdir(parents=True)
            (origin / "tests" / "e2e" / "package.json").write_text("{}\n", encoding="utf-8")
            (origin / "README.md").write_text("v1\n", encoding="utf-8")
            child_process.run(["git", "add", "."], cwd=str(origin), env=git_env, timeout_s=30, check=True)
            child_process.run(["git", "commit", "-q", "-m", "c1"], cwd=str(origin), env=git_env, timeout_s=30, check=True)
            (origin / "README.md").write_text("v2\n", encoding="utf-8")
            child_process.run(["git", "add", "."], cwd=str(origin), env=git_env, timeout_s=30, check=True)
            child_process.run(["git", "commit", "-q", "-m", "c2"], cwd=str(origin), env=git_env, timeout_s=30, check=True)
            sha = child_process.run(
                ["git", "rev-parse", "HEAD"], cwd=str(origin), env=git_env, timeout_s=30, text=True, check=True
            ).stdout.strip()

            # 1. Detached checkout with no branches/tags (matches hosts.py snapshot).
            hosts_detached = root / "hosts-detached"
            hosts_detached.mkdir()
            child_process.run(["git", "init", "-q", "--template="], cwd=str(hosts_detached), env=git_env, timeout_s=30, check=True)
            child_process.run(
                ["git", "fetch", "--no-tags", origin.as_uri(), sha],
                cwd=str(hosts_detached),
                env=git_env,
                timeout_s=30,
                check=True,
            )
            child_process.run(
                ["git", "checkout", "--detach", "--quiet", sha],
                cwd=str(hosts_detached),
                env=git_env,
                timeout_s=30,
                check=True,
            )

            # 2. Git worktree checkout.
            worktree = root / "worktree"
            child_process.run(
                ["git", "worktree", "add", "--detach", str(worktree), sha],
                cwd=str(origin),
                env=git_env,
                timeout_s=30,
                check=True,
            )

            fake_bun = root / "bun"
            bun_marker = root / "bun.called"
            fake_bun.write_text(f"#!/bin/sh\necho \"$PWD:$*\" > {bun_marker}\n", encoding="utf-8")
            fake_bun.chmod(0o755)

            workers_root = root / "workers"
            base_env = parallel.scrubbed_base_environment(pathlib.Path("/llvm"))

            for name, source_repo in (("from-detached", hosts_detached), ("from-worktree", worktree)):
                with self.subTest(source=name):
                    seen_tmp: pathlib.Path | None = None
                    with parallel.prepared_isolated_worker(
                        workers_root=workers_root,
                        worker_name=name,
                        repo_root=source_repo,
                        source_sha=sha,
                        target="x86_64-linux",
                        base_env=base_env,
                        bun=fake_bun,
                        install_e2e=True,
                    ) as (worker_src, worker_env):
                        self.assertEqual(workers_root / name / "src", worker_src)
                        self.assertEqual("v2\n", (worker_src / "README.md").read_text(encoding="utf-8"))
                        self.assertEqual(str(workers_root / name / "home"), worker_env["HOME"])
                        self.assertEqual(str(workers_root / name / "zig-local"), worker_env["ZIG_LOCAL_CACHE_DIR"])
                        self.assertEqual(str(workers_root / name / "zig-global"), worker_env["ZIG_GLOBAL_CACHE_DIR"])
                        depth = child_process.run(
                            ["git", "rev-list", "--count", "--first-parent", "HEAD"],
                            cwd=str(worker_src),
                            env=git_env,
                            timeout_s=30,
                            text=True,
                            check=True,
                        ).stdout.strip()
                        self.assertEqual("2", depth)
                        archive = child_process.run(
                            ["git", "archive", "--format=tar", "HEAD"],
                            cwd=str(worker_src),
                            env=git_env,
                            timeout_s=30,
                            check=True,
                        )
                        self.assertGreater(len(archive.stdout), 0)
                        seen_tmp = pathlib.Path(worker_env["TEMP"])
                        self.assertTrue(seen_tmp.is_dir())
                        self.assertIn("install --frozen-lockfile", bun_marker.read_text(encoding="utf-8"))

                    assert seen_tmp is not None
                    self.assertFalse(seen_tmp.exists())
                    self.assertFalse((workers_root / name).exists())

            # _git_head_and_clean rejects shallow checkouts.
            shallow = root / "shallow"
            child_process.run(
                ["git", "clone", "--quiet", "--depth=1", origin.as_uri(), str(shallow)],
                env=git_env,
                timeout_s=30,
                check=True,
            )
            with self.assertRaisesRegex(PgsoError, "non-shallow"):
                parallel._git_head_and_clean(shallow, root / "logs")

    def test_worker_and_stage_env_cleanup_preserves_prepare_log_and_primary_error(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            workers_root = root / "workers"
            workers_root.mkdir()
            worker_dir = workers_root / "setup-fail"

            def fake_fetch(*, src: pathlib.Path, prepare_log: pathlib.Path, **_kwargs) -> None:
                (src / "tests" / "e2e").mkdir(parents=True, exist_ok=True)
                prepare_log.write_text("fetch ok\n", encoding="utf-8")

            seen_tmp: list[pathlib.Path] = []
            real_mktemp = parallel.create_worker_temp_dir

            def track_tmp(target: str) -> pathlib.Path:
                created = real_mktemp(target)
                seen_tmp.append(created)
                return created

            with (
                mock.patch.object(parallel, "create_worker_temp_dir", side_effect=track_tmp),
                mock.patch.object(parallel, "_fetch_worker_checkout", side_effect=fake_fetch),
                mock.patch.object(parallel, "_run_to_log", return_value=1),
                self.assertRaisesRegex(PgsoError, "bun install failed"),
            ):
                with parallel.prepared_isolated_worker(
                    workers_root=workers_root,
                    worker_name="setup-fail",
                    repo_root=root,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    base_env={},
                    bun=pathlib.Path("bun"),
                    install_e2e=True,
                ):
                    pass

            self.assertEqual(1, len(seen_tmp))
            self.assertFalse(seen_tmp[0].exists())
            self.assertEqual("fetch ok\n", (worker_dir / "prepare.log").read_text(encoding="utf-8"))
            for subdir in ("src", "home", "zig-local", "zig-global"):
                self.assertFalse((worker_dir / subdir).exists(), subdir)

            # Cleanup failure during an active exception attaches a note without masking it.
            real_remove = parallel.parallel_native.remove_owned_dir

            def fail_on_exit(path: pathlib.Path, owned_root: pathlib.Path) -> None:
                if path == workers_root / "boom" and path.exists():
                    raise PgsoError("busy dir")
                real_remove(path, owned_root)

            with (
                mock.patch.object(parallel, "_fetch_worker_checkout"),
                mock.patch.object(parallel.parallel_native, "remove_owned_dir", side_effect=fail_on_exit),
                self.assertRaisesRegex(RuntimeError, "primary") as caught,
            ):
                with parallel.prepared_isolated_worker(
                    workers_root=workers_root,
                    worker_name="boom",
                    repo_root=root,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    base_env={},
                    bun=None,
                    install_e2e=False,
                ):
                    raise RuntimeError("primary")
            self.assertTrue(any("busy dir" in note for note in caught.exception.__notes__))

            # _isolated_stage_env removes env_dir on exit as well as tmp_dir.
            stage_env_dir = root / "seed-env"
            with parallel._isolated_stage_env(
                env_dir=stage_env_dir,
                env_root=root,
                target="x86_64-linux",
                base_env={},
            ) as env:
                stage_tmp = pathlib.Path(env["TEMP"])
                self.assertTrue(stage_env_dir.is_dir())
                self.assertTrue(stage_tmp.is_dir())
            self.assertFalse(stage_env_dir.exists())
            self.assertFalse(stage_tmp.exists())


def _write_unit_summary(command, passed):
    argv = command.argv if isinstance(command, parallel_native.UnitTestCommand) else command
    path = pathlib.Path(argv[argv.index("--output-dir") + 1]) / "unit-summary.json"
    shard = argv[argv.index("--shard") + 1]
    _write_json(path, {"shard": shard, "tests": {"passed": passed, "skipped": 0, "failed": 0}})


class NativeTestsContractTests(unittest.TestCase):
    def test_worker_result_must_match_the_requested_unit_shard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = _write_unit_shard_manifest(pathlib.Path(tmp), 1)
            payload = json.loads(path.read_text())
            payload["summary"]["shard"] = "2/5"
            _write_json(path, payload)
            with self.assertRaisesRegex(PgsoError, "summary shard mismatch"):
                parallel_native.verify_unit_shard_manifest(
                    path, expected_index=1, expected_source_sha=FAKE_SHA,
                    expected_target="x86_64-linux", expected_zig_version="0.17.1", expected_llvm_version="22.1.8",
                )

    def test_import_and_verify_requires_driver_and_5_linux_shards(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            src = root / "incoming"
            dst = root / "dest"
            _write_driver_manifest(src, target="x86_64-linux")
            for idx in range(1, 6):
                _write_unit_shard_manifest(src, idx, target="x86_64-linux")

            combined = parallel_native.import_and_verify_native_tests(
                src,
                dst,
                expected_source_sha=FAKE_SHA,
                expected_target="x86_64-linux",
                expected_zig_version="0.17.1",
                expected_llvm_version="22.1.8",
            )
            self.assertEqual("passed", combined["status"])
            self.assertEqual("passed", combined["driver"])
            self.assertEqual([1, 2, 3, 4, 5], combined["unit_shards"])
            self.assertTrue((dst / "manifest.json").is_file())

    def test_import_rejects_missing_shard_failed_status_or_wrong_sha(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            src = root / "missing-shard"
            _write_driver_manifest(src, target="x86_64-linux")
            for idx in (1, 2, 3, 4):
                _write_unit_shard_manifest(src, idx)
            with self.assertRaisesRegex(PgsoError, "5/5"):
                parallel_native.import_and_verify_native_tests(
                    src,
                    root / "out1",
                    expected_source_sha=FAKE_SHA,
                    expected_target="x86_64-linux",
                    expected_zig_version="0.17.1",
                    expected_llvm_version="22.1.8",
                )

            bad_sha = root / "bad-sha"
            _write_driver_manifest(bad_sha, target="aarch64-macos", source_sha=OTHER_SHA)
            with self.assertRaisesRegex(PgsoError, "source_sha mismatch"):
                parallel_native.import_and_verify_native_tests(
                    bad_sha,
                    root / "out2",
                    expected_source_sha=FAKE_SHA,
                    expected_target="aarch64-macos",
                    expected_zig_version="0.17.1",
                    expected_llvm_version="22.1.8",
                )

            failed_shard = root / "failed-shard"
            _write_driver_manifest(failed_shard, target="x86_64-linux")
            for idx in range(1, 6):
                _write_unit_shard_manifest(
                    failed_shard,
                    idx,
                    status="failed" if idx == 2 else "passed",
                )
            with self.assertRaisesRegex(PgsoError, "did not pass"):
                parallel_native.import_and_verify_native_tests(
                    failed_shard,
                    root / "out3",
                    expected_source_sha=FAKE_SHA,
                    expected_target="x86_64-linux",
                    expected_zig_version="0.17.1",
                    expected_llvm_version="22.1.8",
                )

    def test_linux_unit_shard_concurrency_is_capped_at_2(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            ctx = parallel_native.NativeContext(
                repo_root=root,
                output_dir=root / "native-tests",
                target="x86_64-linux",
                source_sha=FAKE_SHA,
                toolchain=_fake_toolchain("x86_64-linux"),
                zig="zig",
                llvm_bin=root / "llvm",
            )
            lock = threading.Lock()
            active_units = 0
            peak_units = 0
            unit_entered = 0
            unit_barrier = threading.Barrier(2, timeout=5.0)
            tracker = parallel.PeakTracker()

            def fake_worker(
                *,
                worker_name: str,
                commands: list[tuple[str, ...] | parallel_native.UnitTestCommand],
                log_path: pathlib.Path,
                install_e2e: bool,
            ) -> int:
                nonlocal active_units, peak_units, unit_entered
                if worker_name.startswith("unit-tests-"):
                    with lock:
                        active_units += 1
                        peak_units = max(peak_units, active_units)
                        unit_entered += 1
                        should_wait = unit_entered <= 2
                    try:
                        if should_wait:
                            unit_barrier.wait()
                    finally:
                        with lock:
                            active_units -= 1
                    _write_unit_summary(commands[-1], 42)
                return 0

            combined = parallel_native.run_native_tests(
                ctx,
                workers=16,
                only="all",
                worker_runner=fake_worker,
                python_exe=sys.executable,
                logs_dir=root / "logs",
                peak_tracker=tracker,
            )
            self.assertEqual(2, peak_units)
            self.assertEqual([1, 2, 3, 4, 5], combined["unit_shards"])
            self.assertEqual("passed", combined["driver"])

    def test_linux_native_driver_plus_unit_peak_never_exceeds_requested_workers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            for req_workers in (1, 2):
                with self.subTest(workers=req_workers):
                    sub_root = root / f"w{req_workers}"
                    ctx = parallel_native.NativeContext(
                        repo_root=sub_root,
                        output_dir=sub_root / "native-tests",
                        target="x86_64-linux",
                        source_sha=FAKE_SHA,
                        toolchain=_fake_toolchain("x86_64-linux"),
                        zig="zig",
                        llvm_bin=sub_root / "llvm",
                    )
                    tracker = parallel.PeakTracker()

                    def fake_worker(
                        *,
                        worker_name: str,
                        commands: list[tuple[str, ...] | parallel_native.UnitTestCommand],
                        log_path: pathlib.Path,
                        install_e2e: bool,
                    ) -> int:
                        if worker_name.startswith("unit-tests-"):
                            _write_unit_summary(commands[-1], 10)
                        return 0

                    parallel_native.run_native_tests(
                        ctx,
                        workers=req_workers,
                        only="all",
                        worker_runner=fake_worker,
                        python_exe=sys.executable,
                        logs_dir=sub_root / "logs",
                        peak_tracker=tracker,
                    )
                    self.assertLessEqual(tracker.peak, req_workers)


class UnitChildLimitTests(unittest.TestCase):
    """The Linux unit-test child gets its own 022 mask and the 120-minute CI
    limit. The generated import, the driver, and the E2E workers keep theirs."""

    def run_worker(self, commands, *, install_e2e: bool) -> list:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            runs: list = []

            def fake_run_to_log(argv, *, cwd, env, log_path, timeout_s, umask=-1) -> int:
                runs.append((tuple(argv), umask, timeout_s))
                return 0

            run = parallel._make_worker_runner(
                workers_root=root, repo_root=root, source_sha=FAKE_SHA,
                target="x86_64-linux", base_env={}, bun=None,
            )
            with (
                mock.patch.object(parallel, "prepared_isolated_worker", return_value=contextlib.nullcontext((root, {}))),
                mock.patch.object(parallel, "_run_to_log", side_effect=fake_run_to_log),
            ):
                rc = run(worker_name="unit-tests-1of5", commands=commands, log_path=root / "log", install_e2e=install_e2e)
            self.assertEqual(0, rc)
            return runs

    def test_only_the_unit_child_preserves_fixture_file_modes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            run = parallel._make_worker_runner(
                workers_root=root, repo_root=root, source_sha=FAKE_SHA,
                target="x86_64-linux", base_env={}, bun=None,
            )
            def create(name, mode):
                return (sys.executable, "-c", f"import os; os.close(os.open('{name}', os.O_CREAT, {mode}))")

            commands = [
                create("imports", 0o644),
                parallel_native.UnitTestCommand(create("readable", 0o644)),
                parallel_native.UnitTestCommand(create("executable", 0o755)),
                create("driver", 0o644),
            ]
            previous = os.umask(0o077)
            try:
                with mock.patch.object(parallel, "prepared_isolated_worker", return_value=contextlib.nullcontext((root, {}))):
                    self.assertEqual(0, run(worker_name="unit-tests-3of5", commands=commands,
                                             log_path=root / "log", install_e2e=False))
            finally:
                after = os.umask(previous)
            self.assertEqual(0o077, after)
            for name, mode in (("imports", 0o600), ("readable", 0o644), ("executable", 0o755),
                               ("driver", 0o600), ("log", 0o600)):
                self.assertEqual(mode, (root / name).stat().st_mode & 0o777, name)

    def test_e2e_commands_keep_the_e2e_mask_and_shard_limit(self) -> None:
        argv = (sys.executable, "-c", "pass")

        self.assertEqual([(argv, 0o027, parallel.SHARD_TIMEOUT_S)], self.run_worker([argv], install_e2e=True))

    def test_a_unit_shard_sends_022_and_the_ci_limit_to_its_unit_child_only(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            ctx = parallel_native.NativeContext(
                repo_root=root,
                output_dir=root / "native-tests",
                target="x86_64-linux",
                source_sha=FAKE_SHA,
                toolchain=_fake_toolchain("x86_64-linux"),
                zig="zig",
                llvm_bin=root / "llvm",
            )
            seen: list = []

            def fake_worker(*, worker_name, commands, log_path, install_e2e) -> int:
                seen.append(list(commands))
                _write_unit_summary(commands[-1], 7)
                return 0

            parallel_native.run_unit_test_shard(
                ctx, 3, worker_runner=fake_worker, python_exe=sys.executable, logs_dir=root / "logs",
            )

        [commands] = seen
        import_command, child = commands
        self.assertNotIsInstance(import_command, parallel_native.UnitTestCommand)
        self.assertIsInstance(child, parallel_native.UnitTestCommand)
        self.assertIn("unit-tests", child.argv)
        calls = self.run_worker(commands, install_e2e=False)
        self.assertEqual([(import_command, -1, 3600), (child.argv, 0o022, 7200)], calls)


class OrchestrationAndCheckpointTests(unittest.TestCase):
    def _run_mocked_qualification(
        self,
        root: pathlib.Path,
        *,
        target: str = "x86_64-linux",
        workers: int = 4,
        retry: bool = False,
        fail_stage: str | None = None,
        seed_driver_barrier: threading.Barrier | None = None,
        native_tests_dir: pathlib.Path | None = None,
        measurements_dir: pathlib.Path | None = None,
    ) -> tuple[pathlib.Path, list[str], dict[str, int]]:
        out = root / "run"
        repo = root / "repo"
        repo.mkdir(parents=True, exist_ok=True)
        llvm_bin = root / "llvm" / "bin"
        llvm_bin.mkdir(parents=True, exist_ok=True)
        bun = root / "bin" / "bun"
        hyperfine = root / "bin" / "hyperfine"
        bun.parent.mkdir(parents=True, exist_ok=True)
        for exe in (bun, hyperfine):
            exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            exe.chmod(0o755)

        call_order: list[str] = []
        counts: dict[str, int] = {}
        seen_oauth: dict[str, str | None] = {}
        seen_build_workers: dict[str, str | None] = {}
        lock = threading.Lock()
        active_measure = 0
        max_measure_concurrent = 0
        train_entered = 0
        train_barrier = threading.Barrier(2, timeout=5.0)

        def record(name: str, env: dict[str, str] | None = None) -> None:
            with lock:
                call_order.append(name)
                counts[name] = counts.get(name, 0) + 1
                if env is not None:
                    seen_oauth[name] = env.get("FX_GOOGLE_OAUTH_CLIENT_SECRET")
                    seen_build_workers[name] = env.get("PGSO_BUILD_WORKERS")

        def make_binary(path: pathlib.Path, content: bytes) -> str:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
            path.chmod(0o755)
            import hashlib
            return hashlib.sha256(content).hexdigest()

        def fake_plans(*, target: str, workers: int | None, source_sha: str, **kwargs) -> dict[str, object]:
            return {
                "schema_version": 1,
                "source_sha": source_sha,
                "target": target,
                "update_channel": "stable",
                "workers": workers,
                "training": [
                    {"id": "training-01", "scenarios": "direct-help"},
                    {"id": "training-02", "scenarios": "direct-status"},
                    {"id": "training-03", "scenarios": "direct-version"},
                ],
                "behavior": [
                    {"id": "behavior-01", "scenarios": "direct-help"},
                    {"id": "behavior-02", "scenarios": "direct-status"},
                    {"id": "behavior-03", "scenarios": "direct-version"},
                ],
                "measure": [
                    {"id": "measure-01", "startup": "help", "heavy": "", "interactive": "ff-bare"},
                    {"id": "measure-02", "startup": "", "heavy": "file-index-100k", "interactive": ""},
                ],
            }

        def fake_run_to_log(
            argv,
            *,
            cwd,
            env,
            log_path,
            timeout_s,
            umask=-1,
        ) -> int:
            nonlocal active_measure, max_measure_concurrent, train_entered
            argv_list = list(argv)
            if "-m" in argv_list and argv_list[argv_list.index("-m") + 1] == "scripts.pgso":
                sub = argv_list[argv_list.index("-m") + 2]
                if sub == "build":
                    record("seed", env)
                    if seed_driver_barrier is not None:
                        seed_driver_barrier.wait(timeout=3)
                    self.assertEqual("2", env.get("PGSO_BUILD_WORKERS"))
                    if fail_stage == "seed":
                        return 1
                    seed_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                    inst_sha = make_binary(seed_out / "instrumented" / "fx", b"inst-v1")
                    ctrl_sha = make_binary(seed_out / "control" / "bin" / "fx", b"ctrl-v1")
                    make_binary(seed_out / "profiles" / "merged.profdata", b"smoke-prof-v1")
                    if target == "x86_64-linux":
                        libc = seed_out / "cache" / "global" / "libc.a"
                        digest = make_binary(libc, b"libc")
                        _write_json(seed_out / "logs" / "control-link.json", {
                            "argv": ["ld.lld", "fx_zcu.o", str(libc), "-o", "fx"],
                            "zig_object": "fx_zcu.o",
                            "inputs": {str(libc): digest},
                        })
                    _write_json(
                        seed_out / "manifest.json",
                        {
                            "schema_version": 1,
                            "status": "passed",
                            "stage": "build-complete",
                            "evidence": {
                                "identity": {
                                    "source_sha": FAKE_SHA,
                                    "target": target,
                                    "update_channel": "stable",
                                },
                                "instrumented": {"sha256": inst_sha},
                                "control": {"sha256": ctrl_sha},
                            },
                        },
                    )
                    return 0
                if sub == "unit-tests":
                    shard_spec = argv_list[argv_list.index("--shard") + 1]
                    idx = int(shard_spec.split("/")[0])
                    record(f"unit-{idx}", env)
                    if fail_stage == f"unit-{idx}":
                        return 1
                    _write_unit_summary(argv, 25)
                    return 0
                if sub == "report":
                    record("report", env)
                    return 0
            elif "-m" in argv_list and argv_list[argv_list.index("-m") + 1] == "scripts.pgso.distributed":
                sub = argv_list[argv_list.index("-m") + 2]
                if sub == "train-shard":
                    shard_id = argv_list[argv_list.index("--shard-id") + 1]
                    scenarios = argv_list[argv_list.index("--scenarios") + 1].split(",")
                    shard_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                    seed_dir = pathlib.Path(argv_list[argv_list.index("--seed-dir") + 1])
                    inst_sha = parallel.read_sha256(seed_dir / "instrumented" / "fx", "inst")
                    record(shard_id, env)
                    with lock:
                        train_entered += 1
                        wait_train = not retry and workers >= 2 and train_entered <= 2
                    if wait_train:
                        train_barrier.wait()
                    if fail_stage == shard_id:
                        return 1
                    prof_sha = make_binary(shard_out / "profile.profdata", f"prof-{shard_id}".encode())
                    _write_json(
                        shard_out / "manifest.json",
                        {
                            "schema_version": 1,
                            "status": "passed",
                            "phase": "training",
                            "shard_id": shard_id,
                            "assigned_scenarios": scenarios,
                            "artifact_sha256": inst_sha,
                            "profile_sha256": prof_sha,
                            "identity": {
                                "source_sha": FAKE_SHA,
                                "target": target,
                                "update_channel": "stable",
                            },
                        },
                    )
                    return 0
                if sub == "candidate":
                    record("candidate", env)
                    self.assertEqual("2", env.get("PGSO_BUILD_WORKERS"))
                    if fail_stage == "candidate":
                        return 1
                    cand_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                    cand_sha = make_binary(cand_out / "candidate" / "fx", b"cand-v1")
                    _write_json(
                        cand_out / "manifest.json",
                        {
                            "schema_version": 1,
                            "status": "passed",
                            "stage": "candidate-complete",
                            "evidence": {
                                "identity": {
                                    "source_sha": FAKE_SHA,
                                    "target": target,
                                    "update_channel": "stable",
                                },
                                "artifacts": {"candidate": {"sha256": cand_sha}},
                            },
                        },
                    )
                    return 0
                if sub == "behavior-shard":
                    shard_id = argv_list[argv_list.index("--shard-id") + 1]
                    scenarios = argv_list[argv_list.index("--scenarios") + 1].split(",")
                    shard_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                    cand_dir = pathlib.Path(argv_list[argv_list.index("--candidate-dir") + 1])
                    cand_sha = parallel.read_sha256(cand_dir / "candidate" / "fx", "cand")
                    record(shard_id, env)
                    if fail_stage == shard_id:
                        return 1
                    _write_json(
                        shard_out / "manifest.json",
                        {
                            "schema_version": 1,
                            "status": "passed",
                            "phase": "behavior",
                            "shard_id": shard_id,
                            "assigned_scenarios": scenarios,
                            "artifact_sha256": cand_sha,
                            "identity": {
                                "source_sha": FAKE_SHA,
                                "target": target,
                                "update_channel": "stable",
                            },
                        },
                    )
                    return 0
                if sub == "measure":
                    with lock:
                        active_measure += 1
                        max_measure_concurrent = max(max_measure_concurrent, active_measure)
                    try:
                        meas_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                        cand_dir = pathlib.Path(argv_list[argv_list.index("--candidate-dir") + 1])
                        cand_sha = parallel.read_sha256(cand_dir / "candidate" / "fx", "cand")
                        record(meas_out.name, env)
                        if fail_stage == meas_out.name:
                            return 1
                        startup = argv_list[argv_list.index("--startup") + 1]
                        heavy = argv_list[argv_list.index("--heavy") + 1]
                        interactive = argv_list[argv_list.index("--interactive") + 1] if "--interactive" in argv_list else ""
                        for kind, items in (("startup", startup), ("heavy", heavy), ("interactive", interactive)):
                            if not items:
                                continue
                            for item in items.split(","):
                                _write_json(
                                    meas_out / kind / item / "manifest.json",
                                    {
                                        "schema_version": 1,
                                        "status": "passed",
                                        "phase": kind,
                                        "shard_id": item,
                                        "artifact_sha256": cand_sha,
                                        "identity": {
                                            "source_sha": FAKE_SHA,
                                            "target": target,
                                            "update_channel": "stable",
                                        },
                                    },
                                )
                        return 0
                    finally:
                        with lock:
                            active_measure -= 1
                if sub == "aggregate":
                    record("aggregate", env)
                    agg_out = pathlib.Path(argv_list[argv_list.index("--output-dir") + 1])
                    cand_dir = pathlib.Path(argv_list[argv_list.index("--candidate-dir") + 1])
                    proofs = [
                        pathlib.Path(argv_list[argv_list.index(flag) + 1])
                        for flag in ("--startup-dir", "--heavy-dir", "--interactive-dir")
                    ]
                    eligible = all(distributed.measurements_eligible(distributed._load_documents(folder)) for folder in proofs)
                    cand_bytes = (cand_dir / "candidate" / "fx").read_bytes()
                    cand_sha = make_binary(agg_out / "candidate" / "fx", cand_bytes)
                    _write_json(
                        agg_out / "manifest.json",
                        {
                            "schema_version": 1,
                            "status": "passed",
                            "stage": "complete",
                            "eligible": eligible,
                            "evidence": {
                                "identity": {
                                    "source_sha": FAKE_SHA,
                                    "target": target,
                                    "update_channel": "stable",
                                },
                                "artifacts": {"candidate": {"sha256": cand_sha}},
                            },
                        },
                    )
                    return 0
            elif "-m" in argv_list and argv_list[argv_list.index("-m") + 1] == "unittest":
                record("driver", env)
                if seed_driver_barrier is not None:
                    seed_driver_barrier.wait(timeout=3)
                if fail_stage == "driver":
                    return 1
                return 0
            elif "-m" in argv_list and argv_list[argv_list.index("-m") + 1] == "scripts.check_stable":
                record("check_stable", env)
                return 0
            elif len(argv_list) >= 2 and argv_list[1] in ("--version", "help"):
                record(f"fx:{argv_list[1]}", env)
                return 0
            return 0

        @contextlib.contextmanager
        def fake_worker(
            *,
            workers_root,
            worker_name,
            repo_root,
            source_sha,
            target,
            base_env,
            bun,
            install_e2e,
        ):
            wdir = workers_root / worker_name
            wdir.mkdir(parents=True, exist_ok=True)
            yield wdir, dict(base_env)

        args = parallel.parse_args(
            [
                "--target",
                target,
                "--output-dir",
                str(out),
                "--llvm-bin",
                str(llvm_bin),
                "--hyperfine",
                str(hyperfine),
                "--bun",
                str(bun),
                "--workers",
                str(workers),
                *(["--retry"] if retry else []),
                *(["--native-tests-dir", str(native_tests_dir)] if native_tests_dir is not None else []),
                *(["--measurements-dir", str(measurements_dir), "--measurement-run-id", "example-1"]
                  if measurements_dir is not None else []),
            ]
        )
        with (
            mock.patch.object(parallel, "REPO_ROOT", repo),
            mock.patch.object(parallel.platforms, "for_target", return_value=mock.Mock(check_host=mock.Mock())),
            mock.patch.object(parallel.Toolchain, "discover", return_value=_fake_toolchain(target)),
            mock.patch.object(parallel, "_git_head_and_clean", return_value=FAKE_SHA),
            mock.patch.object(parallel, "build_plans", side_effect=fake_plans),
            mock.patch.object(parallel, "create_worker_temp_dir", side_effect=lambda _t: pathlib.Path(tempfile.mkdtemp(dir=root))),
            mock.patch.object(parallel, "prepared_isolated_worker", side_effect=fake_worker),
            mock.patch.object(parallel, "_run_to_log", side_effect=fake_run_to_log),
        ):
            summary = parallel.run_parallel_qualification(args)
        self.last_seen_oauth = seen_oauth
        self.last_seen_build_workers = seen_build_workers
        self.assertLessEqual(max_measure_concurrent, 1)
        return summary, call_order, counts

    def test_driver_and_seed_run_together_once_before_training(self) -> None:
        for target in parallel.SUPPORTED_TARGETS:
            with self.subTest(target=target), tempfile.TemporaryDirectory() as tmp:
                summary, order, counts = self._run_mocked_qualification(
                    pathlib.Path(tmp), target=target, workers=3, seed_driver_barrier=threading.Barrier(2),
                )
                self.assertEqual(1, counts["driver"])
                self.assertLess(order.index("driver"), order.index("training-01"))
                self.assertIn("driver_seconds", json.loads(summary.read_text())["timings"])

    def test_early_driver_failure_stops_before_training(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            with self.assertRaisesRegex(PgsoError, "driver"):
                self._run_mocked_qualification(root, target="aarch64-macos", fail_stage="driver")
            self.assertFalse((root / "run/training").exists())
            self.assertEqual("native-tests", json.loads((root / "run/failed/run.json").read_text())["stage"])

    def test_full_linux_qualification_creates_expected_outputs_and_peak_workers(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            summary_path, order, counts = self._run_mocked_qualification(root, target="x86_64-linux", workers=4)
            summary = json.loads(summary_path.read_text(encoding="utf-8"))
            self.assertEqual("passed", summary["status"])
            self.assertIs(False, summary["release_build"])
            self.assertIs(json.loads(pathlib.Path(summary["aggregate_manifest"]).read_bytes())["eligible"], True)
            self.assertIn("report", order)
            self.assertEqual("x86_64-linux", summary["target"])
            self.assertEqual(FAKE_SHA, summary["source_sha"])
            self.assertEqual("stable", summary["update_channel"])
            self.assertGreaterEqual(summary["peak_workers"], 2)
            self.assertLessEqual(summary["peak_workers"], 4)
            self.assertTrue((root / "run" / "aggregate" / "manifest.json").is_file())
            self.assertTrue((root / "run" / "aggregate" / "candidate" / "fx").is_file())

            native = json.loads((root / "run" / "native-tests" / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual("passed", native["status"])
            self.assertEqual("x86_64-linux", native["target"])
            self.assertEqual(FAKE_SHA, native["source_sha"])
            self.assertEqual("stable", native["update_channel"])
            self.assertEqual("0.17.1", native["zig_version"])
            self.assertEqual("22.1.8", native["llvm_version"])
            self.assertEqual("passed", native["driver"])
            self.assertEqual([1, 2, 3, 4, 5], native["unit_shards"])

            self.assertLess(order.index("driver"), order.index("aggregate"))
            self.assertLess(order.index("unit-5"), order.index("aggregate"))
            self.assertLess(order.index("measure-01"), order.index("measure-02"))
            self.assertEqual(1, counts["seed"])
            self.assertEqual(1, counts["candidate"])
            self.assertEqual(1, counts["aggregate"])

    def test_mac_qualification_requires_driver_and_empty_unit_shards(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            summary_path, order, _counts = self._run_mocked_qualification(root, target="aarch64-macos", workers=4)
            summary = json.loads(summary_path.read_text(encoding="utf-8"))
            self.assertEqual("aarch64-macos", summary["target"])
            native = json.loads((root / "run" / "native-tests" / "manifest.json").read_text(encoding="utf-8"))
            self.assertEqual("passed", native["driver"])
            self.assertEqual([], native["unit_shards"])
            self.assertIn("driver", order)
            self.assertFalse(any(item.startswith("unit-") for item in order))

    def test_failed_native_tests_block_aggregate_and_release_eligibility(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            with self.assertRaisesRegex(PgsoError, "unit-shard 3/5"):
                self._run_mocked_qualification(root, target="x86_64-linux", workers=3, fail_stage="unit-3")
            self.assertFalse((root / "run" / "aggregate" / "manifest.json").exists())
            self.assertFalse((root / "run" / "parallel-summary.json").exists())
            failure = json.loads((root / "run" / "failed" / "run.json").read_text(encoding="utf-8"))
            self.assertEqual("failed", failure["status"])
            self.assertEqual("native-tests", failure["stage"])

    def test_native_run_rejects_an_ineligible_aggregate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(distributed, "measurements_eligible", return_value=False):
            with self.assertRaisesRegex(PgsoError, "aggregate manifest is not eligible"):
                self._run_mocked_qualification(pathlib.Path(tmp))

    def test_external_timing_groups_are_imported_before_the_normal_aggregate(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp).resolve()
            incoming = root / "incoming"
            for group, kind, item in (
                ("measure-01", "startup", "help"),
                ("measure-01", "interactive", "ff-bare"),
                ("measure-02", "heavy", "file-index-100k"),
            ):
                name = "startup-help" if kind == "startup" else item
                identity = {"source_sha": FAKE_SHA, "target": "x86_64-linux", "update_channel": "stable"}
                digest = hashlib.sha256(b"cand-v1").hexdigest()
                _write_json(incoming / group / "host.json", {
                    **identity, "shard_id": group, "run_id": "example-1", "host_id": f"host-{group}",
                    "candidate_sha256": digest, "control_sha256": hashlib.sha256(b"ctrl-v1").hexdigest(),
                })
                _write_json(incoming / group / kind / item / "manifest.json", {
                    "schema_version": 1, "status": "passed", "phase": kind, "shard_id": name,
                    "identity": identity, "artifact_sha256": digest, "measurement": {"name": name},
                })
            summary, order, counts = self._run_mocked_qualification(root, measurements_dir=incoming)
            self.assertEqual("example-1", json.loads(summary.read_bytes())["measurement_run_id"])
            self.assertIs(json.loads((root / "run/aggregate/manifest.json").read_bytes())["eligible"], False)
            self.assertNotIn("report", order)
            self.assertEqual(1, counts["aggregate"])
            self.assertNotIn("measure-01", order)
            self.assertNotIn("measure-02", order)
            self.assertEqual(3, len(list((root / "run/proof").glob("*/*/*/manifest.json"))))
            with mock.patch.object(distributed, "measurements_eligible", return_value=True):
                with self.assertRaisesRegex(PgsoError, "imported measurements must produce an ineligible diagnostic manifest"):
                    self._run_mocked_qualification(root, retry=True, measurements_dir=incoming)
            self.assertFalse(summary.exists())
            (incoming / "measure-01/host.json").unlink()
            with self.assertRaisesRegex(PgsoError, "measurement evidence"):
                self._run_mocked_qualification(root, retry=True, measurements_dir=incoming)
            self.assertFalse(summary.exists())
            self.assertFalse((root / "run/aggregate").exists())

    def test_retry_rebuilds_a_linux_seed_missing_its_link_record_or_cached_inputs(self) -> None:
        for missing in ("logs/control-link.json", "cache/global/libc.a", None):
            with self.subTest(missing=missing), tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                with self.assertRaisesRegex(PgsoError, "candidate"):
                    self._run_mocked_qualification(root, fail_stage="candidate")
                if missing:
                    (root / "run" / "seed" / missing).unlink()
                summary, order, counts = self._run_mocked_qualification(root, retry=True)
                self.assertTrue(summary.is_file())
                self.assertEqual(int(missing is not None), counts.get("seed", 0))
                if missing:
                    self.assertLess(order.index("seed"), order.index("candidate"))

    def test_retry_reuses_completed_checkpoints_and_only_reruns_failed_shard(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            with self.assertRaisesRegex(PgsoError, "behavior-02"):
                self._run_mocked_qualification(root, target="aarch64-macos", workers=3, fail_stage="behavior-02")
            self.assertFalse((root / "run" / "aggregate" / "manifest.json").exists())

            summary_path, _order, counts = self._run_mocked_qualification(
                root,
                target="aarch64-macos",
                workers=3,
                retry=True,
                fail_stage=None,
            )
            self.assertTrue(summary_path.is_file())
            self.assertNotIn("seed", counts)
            self.assertNotIn("training-01", counts)
            self.assertNotIn("candidate", counts)
            self.assertNotIn("behavior-01", counts)
            self.assertNotIn("behavior-03", counts)
            self.assertEqual(1, counts["behavior-02"])
            self.assertEqual(1, counts["aggregate"])

    def test_release_build_relays_oauth_secret_to_seed_and_candidate_only_and_never_dry_run(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            # 1. Dry run ignores FX_GOOGLE_OAUTH_CLIENT_SECRET even if present in environment.
            with mock.patch.dict(os.environ, {"FX_GOOGLE_OAUTH_CLIENT_SECRET": "must-not-reach-dry-run"}, clear=False):
                os.environ.pop("PGSO_RELEASE_BUILD", None)
                dry_summary_path, _, _ = self._run_mocked_qualification(root / "dry", target="aarch64-macos", workers=2)
                dry_summary = json.loads(dry_summary_path.read_text(encoding="utf-8"))
                self.assertIs(False, dry_summary["release_build"])
                self.assertTrue(all(val is None for val in self.last_seen_oauth.values()), self.last_seen_oauth)

            # 2. Release build without secret fails closed before running any stage.
            with mock.patch.dict(os.environ, {"PGSO_RELEASE_BUILD": "1"}, clear=False):
                os.environ.pop("FX_GOOGLE_OAUTH_CLIENT_SECRET", None)
                with self.assertRaisesRegex(PgsoError, "FX_GOOGLE_OAUTH_CLIENT_SECRET"):
                    self._run_mocked_qualification(root / "missing-secret", target="aarch64-macos", workers=2)
                self.assertFalse((root / "missing-secret" / "run" / "seed").exists())

            # 3. Release build relays secret to seed + candidate ONLY, never tests/measure/aggregate, and records release_build=True without secret text.
            sentinel = "unit-test-only-oauth-sentinel"
            with mock.patch.dict(
                os.environ,
                {"PGSO_RELEASE_BUILD": "1", "FX_GOOGLE_OAUTH_CLIENT_SECRET": sentinel},
                clear=False,
            ):
                rel_summary_path, _, _ = self._run_mocked_qualification(root / "rel", target="x86_64-linux", workers=2)
                rel_summary_text = rel_summary_path.read_text(encoding="utf-8")
                rel_summary = json.loads(rel_summary_text)
                self.assertIs(True, rel_summary["release_build"])
                self.assertNotIn(sentinel, rel_summary_text)
                self.assertEqual(sentinel, self.last_seen_oauth["seed"])
                self.assertEqual(sentinel, self.last_seen_oauth["candidate"])
                self.assertEqual("2", self.last_seen_build_workers["seed"])
                self.assertEqual("2", self.last_seen_build_workers["candidate"])
                for non_build_step in (
                    "training-01",
                    "behavior-01",
                    "driver",
                    "unit-1",
                    "unit-5",
                    "measure-01",
                    "aggregate",
                    "report",
                ):
                    self.assertIsNone(self.last_seen_oauth[non_build_step], non_build_step)
                    self.assertIsNone(self.last_seen_build_workers[non_build_step], non_build_step)

            # 4. Production release builds refuse --retry from cache (inputs cannot be verified from disk).
            with (
                mock.patch.dict(
                    os.environ,
                    {"PGSO_RELEASE_BUILD": "1", "FX_GOOGLE_OAUTH_CLIENT_SECRET": sentinel},
                    clear=False,
                ),
                self.assertRaisesRegex(PgsoError, "production release build"),
            ):
                self._run_mocked_qualification(
                    root / "dry",
                    target="aarch64-macos",
                    workers=2,
                    retry=True,
                )

    def test_retry_refuses_an_unowned_output_directory_and_concurrent_writer(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            unrelated = root / "seed" / "original"
            unrelated.parent.mkdir()
            unrelated.write_text("keep")
            with (
                self.assertRaisesRegex(PgsoError, "not a parallel"),
                parallel.locked_output(root, retry=True, kind="qualification"),
            ):
                self.fail("unowned directory accepted")
            self.assertEqual(unrelated.read_text(), "keep")
            out = root / "new"
            with (
                parallel.locked_output(out, retry=False, kind="qualification"),
                self.assertRaisesRegex(PgsoError, "already running"),
                parallel.locked_output(out, retry=True, kind="qualification"),
            ):
                self.fail("concurrent writer accepted")
            with (
                self.assertRaisesRegex(PgsoError, "not a parallel"),
                parallel.locked_output(out, retry=True, kind="native-tests"),
            ):
                self.fail("wrong run kind accepted")
            with parallel.locked_output(out, retry=True, kind="qualification") as resumed:
                self.assertEqual(resumed, out.resolve())

    def test_nonempty_output_dir_without_retry_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            out = pathlib.Path(tmp) / "out"
            out.mkdir()
            (out / "stale.txt").write_text("stale", encoding="utf-8")
            with self.assertRaisesRegex(PgsoError, "--retry"):
                parallel._ensure_output_root(out, retry=False)

    def test_imported_native_tests_dir_passes_and_mismatched_version_blocks_aggregate(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            good_native = root / "good-native"
            _write_driver_manifest(good_native, target="x86_64-linux")
            for idx in range(1, 6):
                _write_unit_shard_manifest(good_native, idx, target="x86_64-linux")

            summary_path, order, _counts = self._run_mocked_qualification(
                root / "pass-run",
                target="x86_64-linux",
                workers=3,
                native_tests_dir=good_native,
            )
            summary = json.loads(summary_path.read_text(encoding="utf-8"))
            self.assertEqual("passed", summary["status"])
            self.assertEqual("imported", summary["native_tests"]["mode"])
            self.assertEqual([1, 2, 3, 4, 5], summary["native_tests"]["unit_shards"])
            self.assertNotIn("driver", order)
            self.assertFalse(any(item.startswith("unit-") for item in order))

            bad_native = root / "bad-native"
            _write_driver_manifest(bad_native, target="x86_64-linux", llvm_version="21.0.0")
            for idx in range(1, 6):
                _write_unit_shard_manifest(bad_native, idx, target="x86_64-linux")
            with self.assertRaisesRegex(PgsoError, "llvm_version mismatch"):
                self._run_mocked_qualification(
                    root / "fail-run",
                    target="x86_64-linux",
                    workers=3,
                    native_tests_dir=bad_native,
                )
            self.assertFalse((root / "fail-run" / "run" / "aggregate" / "manifest.json").exists())

    def test_retry_rejects_plan_or_worker_mismatch_and_invalidates_candidate_on_profile_change(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            with self.assertRaisesRegex(PgsoError, "behavior-02"):
                self._run_mocked_qualification(root, target="aarch64-macos", workers=3, fail_stage="behavior-02")

            # Changing worker count on --retry must fail closed against recomputed plan.
            with self.assertRaisesRegex(PgsoError, "worker count"):
                self._run_mocked_qualification(root, target="aarch64-macos", workers=4, retry=True)

            # Tampering with saved plans.json must fail closed against recomputed plan.
            plans_path = root / "run" / "plans.json"
            plans = json.loads(plans_path.read_text(encoding="utf-8"))
            plans["source_sha"] = OTHER_SHA
            plans_path.write_text(json.dumps(plans) + "\n", encoding="utf-8")
            with self.assertRaisesRegex(PgsoError, "saved plans do not match"):
                self._run_mocked_qualification(root, target="aarch64-macos", workers=3, retry=True)

            # Mutate upstream training profile bytes (with matching shard manifest) -> candidate must rebuild.
            plans["source_sha"] = FAKE_SHA
            plans_path.write_text(json.dumps(plans) + "\n", encoding="utf-8")
            prof = root / "run" / "training" / "training-01" / "profile.profdata"
            prof.write_bytes(b"mutated-profile-bytes")
            mpath = root / "run" / "training" / "training-01" / "manifest.json"
            mdoc = json.loads(mpath.read_text(encoding="utf-8"))
            mdoc["profile_sha256"] = hashlib.sha256(b"mutated-profile-bytes").hexdigest()
            mpath.write_text(json.dumps(mdoc) + "\n", encoding="utf-8")
            _summary, _order, counts = self._run_mocked_qualification(
                root,
                target="aarch64-macos",
                workers=3,
                retry=True,
            )
            self.assertNotIn("seed", counts)
            self.assertNotIn("training-01", counts)
            self.assertEqual(1, counts["candidate"])

    def test_native_tests_subcommand_runs_driver_and_single_unit_shard(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            root = pathlib.Path(tmp)
            repo = root / "repo"
            repo.mkdir()
            llvm_bin = root / "llvm" / "bin"
            llvm_bin.mkdir(parents=True)

            @contextlib.contextmanager
            def fake_worker(
                *,
                workers_root,
                worker_name,
                repo_root,
                source_sha,
                target,
                base_env,
                bun,
                install_e2e,
            ):
                wdir = workers_root / worker_name
                wdir.mkdir(parents=True, exist_ok=True)
                yield wdir, dict(base_env)

            def fake_run_to_log(argv, *, cwd, env, log_path, timeout_s, umask=-1) -> int:
                if "unit-tests" in argv:
                    _write_unit_summary(argv, 17)
                return 0

            with (
                mock.patch.object(parallel, "REPO_ROOT", repo),
                mock.patch.object(parallel.platforms, "for_target", return_value=mock.Mock(check_host=mock.Mock())),
                mock.patch.object(parallel.Toolchain, "discover", return_value=_fake_toolchain("x86_64-linux")),
                mock.patch.object(parallel, "_git_head_and_clean", return_value=FAKE_SHA),
                mock.patch.object(parallel, "prepared_isolated_worker", side_effect=fake_worker),
                mock.patch.object(parallel, "_run_to_log", side_effect=fake_run_to_log),
            ):
                driver_args = parallel.parse_args(
                    [
                        "native-tests",
                        "--target",
                        "x86_64-linux",
                        "--output-dir",
                        str(root / "drv"),
                        "--llvm-bin",
                        str(llvm_bin),
                        "--only",
                        "driver",
                    ]
                )
                driver_manifest = parallel.run_native_tests_command(driver_args)
                self.assertTrue(driver_manifest.is_file())
                self.assertEqual("driver", json.loads(driver_manifest.read_text(encoding="utf-8"))["kind"])

                shard_args = parallel.parse_args(
                    [
                        "native-tests",
                        "--target",
                        "x86_64-linux",
                        "--output-dir",
                        str(root / "u2"),
                        "--llvm-bin",
                        str(llvm_bin),
                        "--only",
                        "unit-shard",
                        "--shard",
                        "2/5",
                    ]
                )
                shard_manifest = parallel.run_native_tests_command(shard_args)
                self.assertTrue(shard_manifest.is_file())
                shard_doc = json.loads(shard_manifest.read_text(encoding="utf-8"))
                self.assertEqual(2, shard_doc["shard_index"])
                self.assertEqual(5, shard_doc["shard_count"])

    def test_cli_entrypoint_help_and_error_formatting(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        for argv in (["--help"], ["native-tests", "--help"]):
            res = child_process.run(
                [sys.executable, "-m", "scripts.pgso.parallel", *argv],
                cwd=str(repo_root),
                timeout_s=30,
                text=True,
                encoding="utf-8",
            )
            self.assertEqual(0, res.returncode, res.stderr)
            self.assertIn("--target", res.stdout)

        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-test-") as tmp:
            nonempty = pathlib.Path(tmp) / "occupied"
            nonempty.mkdir()
            (nonempty / "marker.txt").write_text("x", encoding="utf-8")
            fail = child_process.run(
                [
                    sys.executable,
                    "-m",
                    "scripts.pgso.parallel",
                    "--target",
                    "x86_64-linux",
                    "--output-dir",
                    str(nonempty),
                    "--llvm-bin",
                    "/nonexistent/llvm",
                ],
                cwd=str(repo_root),
                timeout_s=30,
                text=True,
                encoding="utf-8",
            )
            self.assertEqual(1, fail.returncode)
            self.assertNotIn("Traceback", fail.stderr)
            self.assertIn("Parallel PGSO failed:", fail.stderr)

    def test_cancelled_checkpoint_verification_on_retry_preserves_cached_stage_dirs(self) -> None:
        from scripts.pgso.runner import PipelineCancelled

        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-cancel-") as tmp:
            root = pathlib.Path(tmp)
            output_dir = root / "out"
            logs_dir = output_dir / "logs"
            logs_dir.mkdir(parents=True)
            checkpoints = parallel.CheckpointStore(output_dir / "checkpoints.json")

            seed_dir = output_dir / "seed"
            (seed_dir / "keep.txt").parent.mkdir(parents=True, exist_ok=True)
            (seed_dir / "keep.txt").write_text("seed-ok", encoding="utf-8")
            checkpoints.save(
                "seed",
                {
                    "source_sha": FAKE_SHA,
                    "target": "x86_64-linux",
                    "update_channel": parallel.FIXED_UPDATE_CHANNEL,
                    "release_build": False,
                },
            )
            with (
                mock.patch.object(parallel, "_verify_seed_output", side_effect=PipelineCancelled("SIGTERM")),
                mock.patch.object(parallel_native, "remove_owned_dir", wraps=parallel_native.remove_owned_dir) as rm,
                self.assertRaises(PipelineCancelled),
            ):
                parallel._run_seed(
                    output_dir=output_dir,
                    logs_dir=logs_dir,
                    checkpoints=checkpoints,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    llvm_bin=root / "llvm",
                    hyperfine=root / "hyperfine",
                    bun=root / "bun",
                    zig="zig",
                    base_env={},
                    release_env={},
                    release_build=False,
                    retry=True,
                    python_exe=sys.executable,
                )
            rm.assert_not_called()
            self.assertTrue((seed_dir / "keep.txt").is_file())

            phase_dir = output_dir / "training"
            shard_dir = phase_dir / "train-1"
            shard_dir.mkdir(parents=True)
            (shard_dir / "keep.txt").write_text("shard-ok", encoding="utf-8")
            checkpoints.save(
                "training-train-1",
                {
                    "source_sha": FAKE_SHA,
                    "target": "x86_64-linux",
                    "update_channel": parallel.FIXED_UPDATE_CHANNEL,
                    "instrumented_sha256": "1" * 64,
                },
            )
            with (
                mock.patch.object(parallel, "_verify_shard_manifest", side_effect=PipelineCancelled("SIGTERM")),
                mock.patch.object(parallel_native, "remove_owned_dir", wraps=parallel_native.remove_owned_dir) as rm,
                self.assertRaises(PipelineCancelled),
            ):
                parallel._run_parallel_shards(
                    phase="training",
                    plan=[{"id": "train-1", "scenarios": "direct-help"}],
                    phase_dir=phase_dir,
                    output_dir=output_dir,
                    logs_dir=logs_dir,
                    checkpoints=checkpoints,
                    configured_workers=1,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    artifact_key="instrumented_sha256",
                    expected_artifact_sha256="1" * 64,
                    retry=True,
                    peak_tracker=parallel.PeakTracker(),
                    worker_runner=mock.Mock(),
                    command_for_row=mock.Mock(),
                )
            rm.assert_not_called()
            self.assertTrue((shard_dir / "keep.txt").is_file())

            candidate_dir = output_dir / "candidate"
            candidate_dir.mkdir(parents=True)
            (candidate_dir / "keep.txt").write_text("cand-ok", encoding="utf-8")
            checkpoints.save(
                "candidate",
                {
                    "source_sha": FAKE_SHA,
                    "target": "x86_64-linux",
                    "update_channel": parallel.FIXED_UPDATE_CHANNEL,
                    "release_build": False,
                    "instrumented_sha256": "1" * 64,
                    "training_inputs_sha256": "2" * 64,
                },
            )
            with (
                mock.patch.object(parallel, "_training_inputs_digest", return_value="2" * 64),
                mock.patch.object(parallel, "_verify_candidate_output", side_effect=PipelineCancelled("SIGTERM")),
                mock.patch.object(parallel_native, "remove_owned_dir", wraps=parallel_native.remove_owned_dir) as rm,
                self.assertRaises(PipelineCancelled),
            ):
                parallel._run_candidate(
                    output_dir=output_dir,
                    seed_dir=seed_dir,
                    training_dir=phase_dir,
                    training_plan=[],
                    logs_dir=logs_dir,
                    checkpoints=checkpoints,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    inst_sha="1" * 64,
                    llvm_bin=root / "llvm",
                    zig="zig",
                    base_env={},
                    release_env={},
                    release_build=False,
                    retry=True,
                    python_exe=sys.executable,
                )
            rm.assert_not_called()
            self.assertTrue((candidate_dir / "keep.txt").is_file())

            measure_dir = output_dir / "measure" / "measure-1"
            measure_dir.mkdir(parents=True)
            (measure_dir / "keep.txt").write_text("measure-ok", encoding="utf-8")
            checkpoints.save(
                "measure-measure-1",
                {
                    "source_sha": FAKE_SHA,
                    "target": "x86_64-linux",
                    "update_channel": parallel.FIXED_UPDATE_CHANNEL,
                    "candidate_sha256": "3" * 64,
                },
            )
            with (
                mock.patch.object(parallel, "_verify_measure_output", side_effect=PipelineCancelled("SIGTERM")),
                mock.patch.object(parallel_native, "remove_owned_dir", wraps=parallel_native.remove_owned_dir) as rm,
                self.assertRaises(PipelineCancelled),
            ):
                parallel._run_measure(
                    output_dir=output_dir,
                    candidate_dir=candidate_dir,
                    measure_plan=[{"id": "measure-1", "startup": "help", "heavy": ""}],
                    logs_dir=logs_dir,
                    checkpoints=checkpoints,
                    source_sha=FAKE_SHA,
                    target="x86_64-linux",
                    cand_sha="3" * 64,
                    hyperfine=root / "hyperfine",
                    base_env={},
                    retry=True,
                    python_exe=sys.executable,
                )
            rm.assert_not_called()
            self.assertTrue((measure_dir / "keep.txt").is_file())

    def test_cli_entrypoints_report_pipeline_cancelled_without_traceback(self) -> None:
        from scripts.pgso import __main__ as pgso_main, addon
        from scripts.pgso.runner import PipelineCancelled

        err = io.StringIO()
        with (
            mock.patch.object(parallel, "parse_args", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, parallel.main([]))
        self.assertIn("Parallel PGSO failed: pipeline cancelled by SIGTERM", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(pgso_main, "parse_args", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, pgso_main.main([]))
        self.assertIn("PGSO failed: pipeline cancelled by SIGTERM", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(distributed, "run_plan", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, distributed.main(["plan", "--phase", "training", "--target", "x86_64-linux"]))
        self.assertIn("Distributed PGSO failed: pipeline cancelled by SIGTERM", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(addon, "_run_command", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, addon.main(["build", "--llvm-bin", "/tmp/llvm", "--output-dir", "/tmp/out"]))
        self.assertIn("pipeline cancelled by SIGTERM", err.getvalue())

        from scripts import compare_signed_macos
        from scripts.pgso import corpus as pgso_corpus, ir_cold_pre_minsize, ir_merge_similar

        err = io.StringIO()
        with (
            mock.patch.object(pgso_corpus, "load_corpus", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, pgso_corpus.main(["--manifest", "scripts/pgso/corpus.json", "--list"]))
        self.assertIn("PGSO corpus failed: pipeline cancelled by SIGTERM", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(ir_merge_similar, "merge_similar_cold", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(
                1,
                ir_merge_similar.main(["--libllvm", "/tmp/libLLVM.so", "/tmp/in.bc", "/tmp/out.bc"]),
            )
        self.assertIn("ir_merge_similar: pipeline cancelled by SIGTERM", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(ir_cold_pre_minsize, "_cmd_inspect", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(
                1,
                ir_cold_pre_minsize.main(["--libllvm", "/tmp/libLLVM.so", "inspect", "/tmp/in.bc"]),
            )
        self.assertIn("ir_cold_pre_minsize: pipeline cancelled by SIGTERM", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

        err = io.StringIO()
        with (
            mock.patch.object(compare_signed_macos, "main", side_effect=PipelineCancelled("pipeline cancelled by SIGTERM")),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(1, compare_signed_macos._run_cli())
        self.assertIn("compare_signed_macos: pipeline cancelled by SIGTERM", err.getvalue())
        self.assertNotIn("Traceback", err.getvalue())

    def test_linux_native_cancellation_cancels_queued_unit_shards(self) -> None:
        from scripts.pgso.runner import PipelineCancelled

        with tempfile.TemporaryDirectory(prefix="fx-pgso-parallel-cancel-") as tmp:
            root = pathlib.Path(tmp)
            ctx = parallel_native.NativeContext(
                repo_root=root,
                output_dir=root / "native-tests",
                target="x86_64-linux",
                source_sha=FAKE_SHA,
                toolchain=_fake_toolchain("x86_64-linux"),
                zig="zig",
                llvm_bin=root / "llvm",
            )
            shard1_started = threading.Event()
            release_shard1 = threading.Event()
            started_units: list[str] = []
            lock = threading.Lock()

            def fake_worker(
                *,
                worker_name: str,
                commands: list[tuple[str, ...] | parallel_native.UnitTestCommand],
                log_path: pathlib.Path,
                install_e2e: bool,
            ) -> int:
                if worker_name == "native-driver":
                    shard1_started.wait(timeout=5.0)
                    raise PipelineCancelled("pipeline cancelled by SIGTERM")
                with lock:
                    started_units.append(worker_name)
                if worker_name == "unit-tests-1of5":
                    shard1_started.set()
                    release_shard1.wait(timeout=0.3)
                _write_unit_summary(commands[-1], 10)
                return 0

            with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"):
                parallel_native.run_native_tests(
                    ctx,
                    workers=2,
                    only="all",
                    worker_runner=fake_worker,
                    python_exe=sys.executable,
                    logs_dir=root / "logs",
                )
            release_shard1.set()
            self.assertEqual(["unit-tests-1of5"], started_units)

    def test_run_native_tests_sigterm_to_worker_thread_cancels_promptly_without_starting_queued_shards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            ctx = parallel_native.NativeContext(
                repo_root=root,
                output_dir=root / "native-tests",
                target="x86_64-linux",
                source_sha=FAKE_SHA,
                toolchain=_fake_toolchain("x86_64-linux"),
                zig="zig",
                llvm_bin=root / "llvm",
            )
            fifo_driver = root / "driver.pid"
            fifo_shard1 = root / "shard1.pid"
            os.mkfifo(fifo_driver)
            os.mkfifo(fifo_shard1)
            fd_driver = os.open(fifo_driver, os.O_RDWR | os.O_NONBLOCK)
            fd_shard1 = os.open(fifo_shard1, os.O_RDWR | os.O_NONBLOCK)
            self.addCleanup(os.close, fd_driver)
            self.addCleanup(os.close, fd_shard1)

            started_units: list[str] = []
            worker_tids: list[int] = []
            lock = threading.Lock()
            tids_ready = threading.Event()
            signalled_at: list[float] = []

            def real_child_worker(
                *,
                worker_name: str,
                commands: list[tuple[str, ...] | parallel_native.UnitTestCommand],
                log_path: pathlib.Path,
                install_e2e: bool,
            ) -> int:
                tid = threading.get_ident()
                with lock:
                    worker_tids.append(tid)
                    if worker_name != "native-driver":
                        started_units.append(worker_name)
                    if len(worker_tids) >= 2:
                        tids_ready.set()
                fifo = fifo_driver if worker_name == "native-driver" else fifo_shard1
                if worker_name in ("native-driver", "unit-tests-1of5"):
                    return parallel._run_to_log(
                        ("sh", "-c", 'echo $$ > "$1"; exec sleep 6', "sh", str(fifo)),
                        cwd=root,
                        env=os.environ.copy(),
                        log_path=log_path,
                        timeout_s=30,
                    )
                _write_unit_summary(commands[-1], 10)
                return 0

            def trigger_worker_sigterm() -> None:
                self.assertTrue(tids_ready.wait(timeout=10.0))
                for fd in (fd_driver, fd_shard1):
                    ready, _, _ = select.select([fd], [], [], 10.0)
                    if ready:
                        os.read(fd, 64)
                with lock:
                    target_tid = worker_tids[0]
                signalled_at.append(time.monotonic())
                signal.pthread_kill(target_tid, signal.SIGTERM)

            killer = threading.Thread(target=trigger_worker_sigterm, daemon=True)
            self.addCleanup(killer.join, 5)
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"), cancellation_guard():
                    killer.start()
                    parallel_native.run_native_tests(
                        ctx,
                        workers=2,
                        only="all",
                        worker_runner=real_child_worker,
                        python_exe=sys.executable,
                        logs_dir=root / "logs",
                    )
            finished_at = time.monotonic()
            killer.join(timeout=5)
            self.assertEqual(len(signalled_at), 1)
            self.assertLess(finished_at - signalled_at[0], 2.0)
            self.assertEqual(["unit-tests-1of5"], started_units)

    def test_run_parallel_shards_sigterm_to_worker_thread_cancels_promptly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            fifos = [root / f"shard-{index}.pid" for index in range(2)]
            fds = []
            for fifo in fifos:
                os.mkfifo(fifo)
                fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
                fds.append(fd)
                self.addCleanup(os.close, fd)

            started: list[str] = []
            worker_tids: list[int] = []
            lock = threading.Lock()
            two_started = threading.Event()
            signalled_at: list[float] = []

            def worker_runner(
                *,
                worker_name: str,
                commands: Sequence[tuple[str, ...]],
                log_path: pathlib.Path,
                install_e2e: bool,
            ) -> int:
                with lock:
                    slot = len(started)
                    started.append(worker_name)
                    worker_tids.append(threading.get_ident())
                    if len(started) >= 2:
                        two_started.set()
                if slot < 2:
                    return parallel._run_to_log(
                        ("sh", "-c", 'echo $$ > "$1"; exec sleep 6', "sh", str(fifos[slot])),
                        cwd=root,
                        env=os.environ.copy(),
                        log_path=log_path,
                        timeout_s=30,
                    )
                return 0

            def trigger_worker_sigterm() -> None:
                self.assertTrue(two_started.wait(timeout=10.0))
                for fd in fds:
                    ready, _, _ = select.select([fd], [], [], 10.0)
                    if ready:
                        os.read(fd, 64)
                with lock:
                    target_tid = worker_tids[0]
                signalled_at.append(time.monotonic())
                signal.pthread_kill(target_tid, signal.SIGTERM)

            killer = threading.Thread(target=trigger_worker_sigterm, daemon=True)
            self.addCleanup(killer.join, 5)
            plan = [{"id": f"train-{index}", "scenarios": "direct-help"} for index in range(1, 5)]
            with contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaisesRegex(PipelineCancelled, "SIGTERM"), cancellation_guard():
                    killer.start()
                    parallel._run_parallel_shards(
                        phase="training",
                        plan=plan,
                        phase_dir=root / "training",
                        output_dir=root,
                        logs_dir=root / "logs",
                        checkpoints=parallel.CheckpointStore(root / "checkpoints"),
                        configured_workers=2,
                        source_sha=FAKE_SHA,
                        target="x86_64-linux",
                        artifact_key="instrumented_sha256",
                        expected_artifact_sha256="1" * 64,
                        retry=False,
                        peak_tracker=parallel.PeakTracker(),
                        worker_runner=worker_runner,
                        command_for_row=lambda row, _out: (str(row["id"]),),
                    )
            finished_at = time.monotonic()
            killer.join(timeout=5)
            self.assertEqual(len(signalled_at), 1)
            self.assertLess(finished_at - signalled_at[0], 2.0)
            self.assertEqual(len(started), 2)


if __name__ == "__main__":
    unittest.main()
