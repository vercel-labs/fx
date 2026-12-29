from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import re
import shutil
import signal
import socket
import stat
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts.pgso.corpus import (
    CONTROL_FAILED,
    CONTROL_PASSED,
    Corpus,
    CorpusRunError,
    Scenario,
    load_corpus,
    run_behavior_corpus,
    run_corpus,
)
from scripts.pgso import corpus as corpus_module
from scripts.pgso.model import PgsoError
from scripts.pgso.runner import CommandFailed, CommandResult, PipelineCancelled
from scripts.tests import process_state
from scripts.tests.workflow_text import workflow_job, workflow_job_span


def job_timeout_minutes(workflow: str, job: str) -> int:
    """The `timeout-minutes:` of job `job` itself: its whole line at the job's
    key indent. A comment, or a step's own timeout, is not the job's, and a
    `#` glued to the digits makes the value a string, as YAML reads it."""
    found = re.search(r"(?m)^    timeout-minutes: ([0-9]+)(?:[ \t]+(?:#.*)?)?$", workflow_job(workflow, job))
    if found is None:
        raise AssertionError(f"job {job} has no timeout-minutes")
    return int(found.group(1))


TRAINING_WORKLOADS = (
    "streaming-tools.ts",
    "file-search-edits.ts",
    "markdown-long-transcript.ts",
    "session-resume-compaction.ts",
    "mcp-stdio-http.ts",
    "acp-session.ts",
    "tui-render-resize.ts",
    "permissions-prompts.ts",
    "cli-config-errors.ts",
    "auth-providers.ts",
    "gateway-errors-vision.ts",
    "session-recovery-fork.ts",
    "tui-first-frame.ts",
)

TRAINING_E2E_TESTS: tuple[str, ...] = ()

VERIFICATION_E2E_TESTS = (
    "file-tool-paths.test.ts",
    "web-fetch-fake-network.test.ts",
    "web-search-fake-gateway.test.ts",
    "toolbox.test.ts",
    "review-model-override.test.ts",
    "oauth-keychain-migration.test.ts",
    "mcp-subagent-bridge.test.ts",
    "subagent-authority-memory.test.ts",
    "compaction-policy.test.ts",
    "poisoned-repository.test.ts",
    "agent-profile-escalation.test.ts",
    "control-file-permissions.test.ts",
    "tui-theme-hold.test.ts",
    "tui-terminal-replies-composer.test.ts",
    "session-usage-sync.test.ts",
    "model-catalog-cache.test.ts",
)

PR_CI_ONLY_E2E_TESTS = (
    "cli.test.ts",
    "ask-presentation.test.ts",
    "config-persistence.test.ts",
    "prompt-history.test.ts",
    "auth-refresh.test.ts",
    "host-managed-auth.test.ts",
    "file-tool-permissions.test.ts",
    "gateway-stream-lifecycle.test.ts",
    "subagent-retry-budget.test.ts",
    "session-title.test.ts",
    "vision-route-fake-gateway.test.ts",
    "acp.test.ts",
    "mcp-http.test.ts",
    "mcp-legacy-remote.test.ts",
    "mcp-stdio.test.ts",
    "mcp-auth.test.ts",
    "session-recovery.test.ts",
    "tui-startup.test.ts",
    "permission-errors.test.ts",
    "tui-resize.test.ts",
    "tui-render-stress.test.ts",
    "tui-full-transcript-brutal.test.ts",
    "tui-resume-brutal.test.ts",
    "tui-permissions.test.ts",
    "tui-interrupt-recovery.test.ts",
    "tui-terminal-tool.test.ts",
    "tui-native-clear-recovery.test.ts",
    "network-chaos-sandbox.test.ts",
    "network-recovery-rsi.test.ts",
    "tui-network-recovery-rsi.test.ts",
    "tui-gateway-stream-lifecycle.test.ts",
    "tui-tool-story.test.ts",
    "slack-install.test.ts",
    "auto-mode-reliability.test.ts",
    "sessions.test.ts",
    "configured-providers.test.ts",
    "mcp-verbs.test.ts",
    "tui-auth-source-selection.test.ts",
    "tui-compaction-activity.test.ts",
    "tui-transcript-window.test.ts",
    "tui-full-detail.test.ts",
    "provider-compaction.test.ts",
    "tui-composer-edit-contracts.test.ts",
    "tui-permissions-panel.test.ts",
    "tui-effort-menu.test.ts",
    "tui-usage.test.ts",
    "tui-decision-prompts.test.ts",
    "tui-deferred-shell-run.test.ts",
    "tui-deferred-shell-run-fuzz.test.ts",
    "tui-control-dir.test.ts",
    "tui-file-picker.test.ts",
    "tui-host-instances.test.ts",
    "tui-input-line-delete.test.ts",
    "tui-input-navigation.test.ts",
    "tui-host-switch.test.ts",
    "tui-mcp-deny-rules.test.ts",
    "tui-mcp-http-many-servers.test.ts",
    "tui-render-replay.test.ts",
    "tui-resume.test.ts",
    "tui-resume-open.test.ts",
    "tui-resume-history-fill.test.ts",
    "tui-shell-history.test.ts",
    "tui-program-resume.test.ts",
    "tui-rex-resume-rule.test.ts",
    "tui-rex-session-rename.test.ts",
    "tui-slash-commands.test.ts",
    "tui-slash-extra.test.ts",
    "tui-slash-menu.test.ts",
    "tui-status-session.test.ts",
    "ultrafast-fake-gateway.test.ts",
    "web-fetch-permission-progress.test.ts",
    "web-search-permission-progress.test.ts",
    "yolo-permission-mode.test.ts",
    "doctor.test.ts",
    "theme-cli.test.ts",
    "tui-custom-connection-errors.test.ts",
    "mcp-shared.test.ts",
    "google-provider.test.ts",
    "google-sign-in.test.ts",
    "tui-slow-terminal.test.ts",
    "login-per-team.test.ts",
    "gateway-endpoint.test.ts",
    "tui-wait-wakeups.test.ts",
    "tui-cache-warming-stop.test.ts",
    "imitated-turn.test.ts",
    "imitated-turn-providers.test.ts",
    "tui-imitated-turn.test.ts",
    "gateway-replay.test.ts",
    "subagent-failure-diagnostics.test.ts",
    "tui-subagent-failure-diagnostics.test.ts",
    "shell-action-repair.test.ts",
    "cloud-files.test.ts",
    "tui-deferred-shell-interact-fuzz.test.ts",
    "read-file-zero-size-and-cap-fuzz.test.ts",
    "tui-subagent-wait-card-fuzz.test.ts",
    "tui-subagent-typing-gate-fuzz.test.ts",
    "tui-subagent-retry-row-fuzz.test.ts",
    "tty-output-preserve.test.ts",
    "tty-output-preserve-fuzz.test.ts",
    "tui-mail-yield-shell-wait.test.ts",
    "shell-plain-output.test.ts",
    "shell-plain-output-fuzz.test.ts",
)

EXCLUDED_E2E_TESTS = (
    "ci-shards.test.ts",
    "context-limits-live.test.ts",
    "file-wait-helpers.test.ts",
    "hooks-ask.test.ts",
    "hooks-cli.test.ts",
    "notifications.test.ts",
    "preloaded-libraries.test.ts",
    "process-alive.test.ts",
    "pty-hangup.test.ts",
    "real-path-corpus.test.ts",
    "runner.test.ts",
    "sandbox-provider.test.ts",
    "tmux-helpers.test.ts",
    "trace-report.test.ts",
    "tui-agent.test.ts",
    "tui-command-permissions.test.ts",
    "tui-direct-write-audit.test.ts",
    "tui-hooks.test.ts",
    "tui-intercom.test.ts",
    "tui-keybindings.test.ts",
    "tui-monitor.test.ts",
    "tui-performance.test.ts",
    "tui-render-lab.test.ts",
    "tui-render-live-stress.test.ts",
    "web-fetch-live.test.ts",
    "web-search-live.test.ts",
)


class PgsoCorpusTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary_directory = tempfile.TemporaryDirectory(
            prefix="fx-pgso-corpus-"
        )
        self.root = pathlib.Path(self.temporary_directory.name)
        (self.root / "tests" / "e2e").mkdir(parents=True)
        for test_file in (
            "notifications.test.ts",
            "tui-agent.test.ts",
            "tui-command-permissions.test.ts",
        ):
            (self.root / "tests" / "e2e" / test_file).write_text("test")
        self.manifest_path = self.root / "corpus.json"

    def tearDown(self) -> None:
        self.temporary_directory.cleanup()

    def direct_scenarios(self) -> list[dict[str, object]]:
        commands = (
            ("direct-help", ("help",)),
            ("direct-version", ("--version",)),
            ("direct-status", ("status", "--json")),
            ("direct-doctor", ("doctor", "--all", "--json")),
            ("direct-sessions", ("sessions", "--json")),
        )
        return [
            {
                "name": name,
                "argv": ["{binary}", *arguments],
                "cwd": ".",
                "env_set": {"FX_SOUND": "0"},
                "env_unset": [],
                "timeout_seconds": 30,
                "requires_tmux": False,
            }
            for name, arguments in commands
        ]

    def manifest(self) -> dict[str, object]:
        return {
            "version": 1,
            "intentional_exclusions": {
                "notifications.test.ts": "sound-related",
                "tui-agent.test.ts": "requires a real model credential",
                "tui-command-permissions.test.ts": "contains a sound scenario",
            },
            "scenarios": self.direct_scenarios(),
            "verification_scenarios": [],
        }

    def write_manifest(self, payload: dict[str, object]) -> pathlib.Path:
        self.manifest_path.write_text(json.dumps(payload))
        return self.manifest_path

    def e2e_scenario(self, test_file: str) -> dict[str, object]:
        return {
            "name": f"e2e-{test_file.removesuffix('.test.ts')}",
            "argv": ["bun", "test", "--max-concurrency", "1", f"./{test_file}"],
            "cwd": "tests/e2e",
            "env_set": {"FX_SOUND": "0"},
            "env_unset": ["AI_GATEWAY_API_KEY", "VERCEL_OIDC_TOKEN"],
            "timeout_seconds": 60,
            "requires_tmux": True,
            "test_file": test_file,
        }

    def workload_scenario(
        self,
        workload_file: str,
        *,
        requires_tmux: bool = False,
        profile_runs: int = 1,
    ) -> dict[str, object]:
        return {
            "name": f"workload-{workload_file.removesuffix('.ts')}",
            "argv": ["bun", "run", f"./{workload_file}", "{binary}"],
            "cwd": "scripts/pgso/workloads",
            "env_set": {"FX_SOUND": "0"},
            "env_unset": ["AI_GATEWAY_API_KEY", "VERCEL_OIDC_TOKEN"],
            "timeout_seconds": 180,
            "requires_tmux": requires_tmux,
            "workload_file": workload_file,
            "profile_runs": profile_runs,
        }

    def create_workload_file(self, workload_file: str) -> pathlib.Path:
        workloads_dir = self.root / "scripts" / "pgso" / "workloads"
        workloads_dir.mkdir(parents=True, exist_ok=True)
        path = workloads_dir / workload_file
        path.write_text("console.log('ok');\n", encoding="utf-8")
        return path

    def test_load_rejects_duplicate_names(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(dict(scenarios[0]))

        with self.assertRaisesRegex(PgsoError, "duplicate scenario name"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_separates_training_and_verification_scenarios(self) -> None:
        test_file = "new-feature.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        verification = payload["verification_scenarios"]
        assert isinstance(verification, list)
        verification.append(self.e2e_scenario(test_file))

        corpus = load_corpus(self.write_manifest(payload), repo_root=self.root)

        self.assertEqual(5, len(corpus.scenarios))
        self.assertEqual(
            ("e2e-new-feature",),
            tuple(scenario.name for scenario in corpus.verification_scenarios),
        )
        self.assertEqual(6, len(corpus.candidate_scenarios))

    def test_load_rejects_duplicate_test_files_across_phases(self) -> None:
        test_file = "shared.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        verification = payload["verification_scenarios"]
        assert isinstance(scenarios, list)
        assert isinstance(verification, list)
        scenarios.append(self.e2e_scenario(test_file))
        duplicate = self.e2e_scenario(test_file)
        duplicate["name"] = "e2e-shared-verification"
        verification.append(duplicate)

        with self.assertRaisesRegex(PgsoError, "duplicate corpus test file"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_unclassified_e2e_files(self) -> None:
        test_file = "forgotten-feature.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")

        with self.assertRaisesRegex(
            PgsoError,
            "unclassified E2E test file: forgotten-feature.test.ts",
        ):
            load_corpus(self.write_manifest(self.manifest()), repo_root=self.root)

    def test_load_rejects_stale_exclusions(self) -> None:
        payload = self.manifest()
        exclusions = payload["intentional_exclusions"]
        assert isinstance(exclusions, dict)
        exclusions["removed.test.ts"] = "removed from the suite"

        with self.assertRaisesRegex(
            PgsoError,
            "excluded E2E test file does not exist: removed.test.ts",
        ):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_multiple_classifications(self) -> None:
        test_file = "classified-twice.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        exclusions = payload["intentional_exclusions"]
        assert isinstance(scenarios, list)
        assert isinstance(exclusions, dict)
        scenarios.append(self.e2e_scenario(test_file))
        exclusions[test_file] = "also excluded"

        with self.assertRaisesRegex(PgsoError, "multiple corpus classifications"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_path_traversal(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[0]["cwd"] = "../outside"

        with self.assertRaisesRegex(PgsoError, "cwd escapes repository"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_a_missing_test_file(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.e2e_scenario("missing.test.ts"))

        with self.assertRaisesRegex(PgsoError, "test file does not exist"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_binds_each_test_file_to_its_exact_bun_command(self) -> None:
        test_file = "cli.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenario = self.e2e_scenario(test_file)
        scenario["argv"] = ["bun", "test", "./different.test.ts"]
        scenarios.append(scenario)

        with self.assertRaisesRegex(PgsoError, "test command mismatch"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_e2e_scenario_applies_global_dev_experiment_filter_and_direct_does_not(self) -> None:
        test_file = "mixed.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.e2e_scenario(test_file))

        corpus = load_corpus(self.write_manifest(payload), repo_root=self.root)

        self.assertEqual(
            (str(self.root / "fx"), "help"),
            corpus_module._scenario_argv(corpus.scenarios[0], self.root / "fx", "bun"),
        )
        self.assertEqual(
            (
                "bun",
                "test",
                "--max-concurrency",
                "1",
                "-t",
                corpus_module.DEV_EXPERIMENT_TEST_FILTER,
                "./mixed.test.ts",
            ),
            corpus_module._scenario_argv(corpus.scenarios[-1], self.root / "fx", "bun"),
        )

    def test_load_rejects_an_empty_command_or_nonpositive_timeout(self) -> None:
        # JSON's NaN and Infinity are refused too.
        cases = (("argv", []), ("timeout_seconds", 0), ("timeout_seconds", float("nan")), ("timeout_seconds", float("inf")))
        for field, value in cases:
            with self.subTest(field=field, value=value):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[0][field] = value
                with self.assertRaises(PgsoError):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_invalid_profile_runs(self) -> None:
        for value in (True, 0, 101, 1.5):
            with self.subTest(value=value):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[-1]["profile_runs"] = value
                with self.assertRaisesRegex(PgsoError, "profile_runs"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_invalid_expected_exit(self) -> None:
        for value in (True, -1, 256, 1.5, "1"):
            with self.subTest(value=value):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[-1]["expected_exit"] = value
                with self.assertRaisesRegex(PgsoError, "expected_exit"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_expected_exit_for_e2e_scenarios(self) -> None:
        test_file = "expected-exit.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenario = self.e2e_scenario(test_file)
        scenario["expected_exit"] = 1
        scenarios.append(scenario)

        with self.assertRaisesRegex(PgsoError, "expected_exit"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_direct_scenario_passes_its_expected_exit_to_the_runner(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[-1]["expected_exit"] = 1
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        self.assertEqual(1, loaded.scenarios[-1].expected_exit)
        self.assertEqual(0, loaded.scenarios[0].expected_exit)
        corpus = self.make_corpus(loaded.scenarios[-1])

        result, calls, _, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual((1,), calls[0]["allowed_returncodes"])

    def test_load_rejects_profile_runs_for_e2e_scenarios(self) -> None:
        test_file = "profile-repeat.test.ts"
        (self.root / "tests" / "e2e" / test_file).write_text("test")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenario = self.e2e_scenario(test_file)
        scenario["profile_runs"] = 2
        scenarios.append(scenario)

        with self.assertRaisesRegex(PgsoError, "profile_runs"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_sound_and_nondeterministic_test_files(self) -> None:
        for test_file in (
            "notifications.test.ts",
            "tui-agent.test.ts",
            "tui-command-permissions.test.ts",
            "web-search-live.test.ts",
        ):
            with self.subTest(test_file=test_file):
                (self.root / "tests" / "e2e" / test_file).write_text("test")
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios.append(self.e2e_scenario(test_file))
                with self.assertRaisesRegex(PgsoError, "forbidden corpus test"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_requires_every_direct_command(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.pop()

        with self.assertRaisesRegex(PgsoError, "missing required direct command"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_environment_keys_owned_by_the_runner(self) -> None:
        for key in (
            "HOME",
            "LLVM_PROFILE_FILE",
            "TMUX",
            "TMUX_TMPDIR",
            "AI_GATEWAY_API_KEY",
            "FX_TRACE_LOG",
            "FX_TRACE_SCOPES",
        ):
            with self.subTest(key=key):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                assert isinstance(scenarios, list)
                scenarios[0]["env_set"] = {key: "unsafe"}
                with self.assertRaisesRegex(PgsoError, "reserved environment key"):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_rejects_skipped_scenarios(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[0]["skip_reason"] = "not applicable"

        with self.assertRaisesRegex(PgsoError, "cannot be skipped"):
            load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_production_manifest_classifies_every_e2e_file(self) -> None:
        repo_root = pathlib.Path(__file__).resolve().parents[3]
        corpus = load_corpus(
            repo_root / "scripts" / "pgso" / "corpus.json",
            repo_root=repo_root,
        )

        self.assertEqual(TRAINING_E2E_TESTS, corpus.training_test_files)
        self.assertEqual(TRAINING_WORKLOADS, corpus.training_workload_files)
        self.assertEqual(VERIFICATION_E2E_TESTS, corpus.verification_test_files)
        self.assertEqual(
            EXCLUDED_E2E_TESTS,
            tuple(test_file for test_file, _ in corpus.intentional_exclusions),
        )
        self.assertEqual(
            len(corpus_module.REQUIRED_DIRECT_COMMANDS)
            + len(TRAINING_WORKLOADS)
            + len(TRAINING_E2E_TESTS),
            len(corpus.scenarios),
        )
        self.assertEqual(
            len(corpus.scenarios) + len(VERIFICATION_E2E_TESTS),
            len(corpus.candidate_scenarios),
        )
        self.assertEqual(
            {
                "direct-help": 100,
                "direct-status": 100,
                "direct-sessions": 100,
            },
            {
                scenario.name: scenario.profile_runs
                for scenario in corpus.scenarios
                if scenario.name
                in ("direct-help", "direct-status", "direct-sessions")
            },
        )
        self.assertEqual(
            (),
            tuple(
                scenario.name
                for scenario in corpus.scenarios
                if scenario.allow_keychain
            ),
        )
        self.assertEqual(
            ("verify-oauth-keychain-migration",),
            tuple(
                scenario.name
                for scenario in corpus.verification_scenarios
                if scenario.allow_keychain
            ),
        )
        self.assertEqual(
            ("verify-cli", "verify-mcp-auth", "verify-oauth-keychain-migration"),
            tuple(
                sorted(
                    scenario.name
                    for scenario in corpus.weekly_backstop_scenarios
                    if scenario.allow_keychain
                )
            ),
        )
        self.assertEqual(PR_CI_ONLY_E2E_TESTS, corpus.pr_ci_only_test_files)

        discovered = tuple(
            sorted(
                path.name
                for path in (repo_root / "tests" / "e2e").glob("*.test.ts")
            )
        )
        self.assertEqual(
            discovered,
            tuple(sorted((*corpus.test_files, *corpus.pr_ci_only_test_files, *EXCLUDED_E2E_TESTS))),
        )
        discovered_workloads = tuple(
            sorted(
                path.name
                for path in (repo_root / "scripts" / "pgso" / "workloads").glob("*.ts")
            )
        )
        self.assertEqual(
            discovered_workloads,
            tuple(sorted(corpus.training_workload_files)),
        )

    def test_behavior_corpus_adds_verification_only_scenarios(self) -> None:
        training = self.make_scenario("training")
        verification = self.make_scenario("verification")
        corpus = Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=(training,),
            verification_scenarios=(verification,),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
                ("tui-command-permissions.test.ts", "contains sound"),
            ),
        )
        binary = self.root / "candidate-fx"
        binary.write_bytes(b"candidate")
        calls: list[str] = []

        def command_runner(argv, **kwargs):
            calls.append(argv[1])
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual(["training", "verification"], calls)
        self.assertEqual(2, result.passed)

    def test_training_corpus_omits_verification_only_scenarios(self) -> None:
        training = self.make_scenario("training")
        verification = self.make_scenario("verification")
        corpus = Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=(training,),
            verification_scenarios=(verification,),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
                ("tui-command-permissions.test.ts", "contains sound"),
            ),
        )

        result, calls, _, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual(["training"], [call["argv"][1] for call in calls])

    def make_scenario(
        self,
        name: str,
        *,
        requires_tmux: bool = False,
    ) -> Scenario:
        return Scenario(
            name=name,
            argv=("{binary}", name),
            cwd=".",
            env_set=(("FX_SOUND", "0"),),
            env_unset=("PGSO_UNSET_ME",),
            timeout_seconds=5,
            requires_tmux=requires_tmux,
            allow_keychain=False,
            test_file=None,
        )

    def make_corpus(self, *scenarios: Scenario) -> Corpus:
        return Corpus(
            repo_root=self.root,
            manifest_path=self.manifest_path,
            manifest_sha256="a" * 64,
            scenarios=tuple(scenarios),
            intentional_exclusions=(
                ("notifications.test.ts", "sound-related"),
                ("tui-agent.test.ts", "requires a real model credential"),
                ("tui-command-permissions.test.ts", "contains sound"),
            ),
        )

    def run_fixture(
        self,
        corpus: Corpus,
        *,
        fail_scenario: str | None = None,
        omit_profile_for: str | None = None,
        on_scenario_run=None,
        **run_options,
    ):
        output = self.root / "output"
        profile_dir = output / "profiles" / "raw"
        profile_dir.mkdir(parents=True, exist_ok=True)
        merged_profile = output / "profiles" / "merged.profdata"
        binary = self.root / "instrumented-fx"
        binary.write_bytes(b"instrumented")
        calls: list[dict[str, object]] = []
        merges: list[tuple[str, ...]] = []

        def command_runner(argv, **kwargs):
            environment = kwargs["env"]
            scenario_name = argv[1]
            calls.append(
                {
                    "argv": tuple(argv),
                    "env": dict(environment),
                    "cwd": kwargs["cwd"],
                    "allowed_returncodes": tuple(kwargs.get("allowed_returncodes", (0,))),
                }
            )
            if on_scenario_run is not None:
                on_scenario_run(environment)
            if scenario_name == fail_scenario:
                raise PgsoError(f"failed scenario: {scenario_name}")
            if scenario_name != omit_profile_for:
                pattern = environment["LLVM_PROFILE_FILE"]
                raw = pathlib.Path(
                    pattern.replace("%m", "module")
                    .replace("%p", str(len(calls)))
                    .replace("%c", "")
                )
                raw.write_bytes(scenario_name.encode())
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.25,
            )

        def profile_merger(toolchain, raw_profiles, merged, log_path):
            merges.append(tuple(path.name for path in raw_profiles))
            merged.write_bytes(b"merged")
            for raw in raw_profiles:
                raw.unlink()
            return len(raw_profiles)

        result = run_corpus(
            corpus,
            binary,
            profile_dir,
            merged_profile,
            toolchain=object(),
            command_runner=command_runner,
            profile_merger=profile_merger,
            **run_options,
        )
        return result, calls, merges, binary, merged_profile

    def test_startup_scenarios_keep_their_profiles_before_the_shared_merge(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("direct-help"),
        )
        startup_dir = self.root / "output" / "profiles" / "startup"
        kept: list[tuple[tuple[str, ...], pathlib.Path]] = []

        def keeper(_toolchain, raw_profiles, output, _log_path):
            self.assertTrue(all(raw.exists() for raw in raw_profiles))
            kept.append((tuple(raw.name for raw in raw_profiles), output))

        _, _, merges, _, _ = self.run_fixture(
            corpus,
            startup_scenarios=("direct-help",),
            startup_profile_dir=startup_dir,
            startup_profile_keeper=keeper,
        )

        self.assertEqual(1, len(kept))
        self.assertEqual(startup_dir / "direct-help.profdata", kept[0][1])
        self.assertEqual(1, len(merges))
        self.assertEqual(kept[0][0], merges[0][-len(kept[0][0]):])

    def test_training_corpus_runs_scenarios_in_parallel_and_merges_once_in_manifest_order(self) -> None:
        import threading

        names = ("s1", "s2", "s3", "s4")
        corpus = self.make_corpus(*(self.make_scenario(name) for name in names))
        barrier = threading.Barrier(len(names), timeout=5)
        release = {name: threading.Event() for name in names}
        release["s4"].set()
        completion_order: list[str] = []

        def on_run(env: dict[str, str]) -> None:
            name = pathlib.Path(env["HOME"]).name
            barrier.wait()
            self.assertTrue(release[name].wait(5))
            completion_order.append(name)
            idx = names.index(name)
            if idx > 0:
                release[names[idx - 1]].set()

        result, _calls, merges, _binary, _merged = self.run_fixture(
            corpus,
            on_scenario_run=on_run,
        )

        self.assertEqual(["s4", "s3", "s2", "s1"], completion_order)
        self.assertEqual(names, tuple(item.name for item in result.results))
        self.assertEqual(4, result.passed)
        self.assertEqual(4, result.merged_raw_profiles)
        self.assertEqual(1, len(merges))
        self.assertEqual(
            names,
            tuple(raw_name.split("-module-", 1)[0] for raw_name in merges[0]),
        )

    def test_training_corpus_parallel_failure_cancels_siblings_and_skips_merge(self) -> None:
        import threading
        from scripts.pgso import runner

        corpus = self.make_corpus(
            self.make_scenario("stay"),
            self.make_scenario("fail-fast"),
        )
        started = threading.Barrier(2, timeout=5)
        cancelled = threading.Event()

        def on_run(env: dict[str, str]) -> None:
            name = pathlib.Path(env["HOME"]).name
            started.wait()
            if name == "stay":
                self.assertTrue(runner._worker_cancel_event().wait(5))
                cancelled.set()
                raise runner.PipelineCancelled("cancelled")

        with self.assertRaises(CorpusRunError):
            self.run_fixture(
                corpus,
                fail_scenario="fail-fast",
                on_scenario_run=on_run,
            )
        self.assertTrue(cancelled.is_set())

    def test_startup_scenarios_must_be_in_the_corpus(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first"))

        with self.assertRaisesRegex(PgsoError, "startup scenarios are missing"):
            self.run_fixture(
                corpus,
                startup_scenarios=("direct-help",),
                startup_profile_dir=self.root / "startup",
            )

    def test_run_uses_a_hermetic_environment_and_owns_per_scenario_profiles(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("second"),
        )
        with mock.patch.dict(
            os.environ,
            {
                "PGSO_INHERITED": "yes",
                "PGSO_UNSET_ME": "remove",
                "TMUX": "/tmp/user-tmux,1,0",
                "TMUX_PANE": "%1",
                "FX_TRACE_LOG": "/tmp/user-fx-trace.log",
                "FX_TRACE_SCOPES": "user-scope",
            },
            clear=False,
        ):
            result, calls, merges, binary, merged = self.run_fixture(corpus)

        self.assertEqual(2, result.passed)
        self.assertEqual(0, result.skipped)
        self.assertEqual(0, result.failed)
        self.assertEqual(2, result.merged_raw_profiles)
        self.assertFalse((self.root / "zig-out" / "bin" / "fx").exists())
        self.assertTrue(merged.is_file())
        self.assertEqual(2, len(calls))
        first_call = next(call for call in calls if call["argv"][1] == "first")
        self.assertNotIn("PGSO_INHERITED", first_call["env"])
        self.assertNotIn("PGSO_UNSET_ME", first_call["env"])
        self.assertNotIn("TMUX", first_call["env"])
        self.assertNotIn("TMUX_PANE", first_call["env"])
        self.assertNotIn("FX_TRACE_LOG", first_call["env"])
        self.assertNotIn("FX_TRACE_SCOPES", first_call["env"])
        self.assertEqual("1", first_call["env"]["FX_E2E_DISABLE_DOTENV"])
        self.assertEqual(os.environ["PATH"], first_call["env"]["PATH"])
        self.assertEqual(
            str(self.root / "output" / "profiles" / "home" / "first"),
            first_call["env"]["HOME"],
        )
        self.assertEqual(
            "set-option -g history-limit 100000\n",
            (
                self.root
                / "output"
                / "profiles"
                / "home"
                / "first"
                / ".tmux.conf"
            ).read_text(),
        )
        patterns = [call["env"]["LLVM_PROFILE_FILE"] for call in calls]
        self.assertNotEqual(patterns[0], patterns[1])
        self.assertTrue(all("%m-%p-%c.profraw" in pattern for pattern in patterns))
        self.assertEqual(1, len(merges))
        self.assertEqual(
            ("first", "second"),
            tuple(name.split("-module-", 1)[0] for name in merges[0]),
        )

    def test_training_profile_runs_repeat_one_direct_scenario(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[-1]["profile_runs"] = 3
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])

        result, calls, merges, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual(0.75, result.results[0].elapsed_seconds)
        self.assertEqual(3, result.merged_raw_profiles)
        self.assertEqual(3, len(calls))
        self.assertEqual(
            (
                "direct-sessions-module-1-.profraw",
                "direct-sessions-module-2-.profraw",
                "direct-sessions-module-3-.profraw",
            ),
            merges[0],
        )

    def test_behavior_corpus_ignores_training_profile_runs(self) -> None:
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios[-1]["profile_runs"] = 3
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])
        binary = self.root / "candidate-fx"
        binary.write_bytes(b"candidate")
        calls: list[tuple[str, ...]] = []

        def command_runner(argv, **kwargs):
            calls.append(tuple(argv))
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual(1, result.passed)
        self.assertEqual(1, len(calls))

    def test_load_accepts_typed_training_workload_and_validates_contract(self) -> None:
        self.create_workload_file("demo.ts")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.workload_scenario("demo.ts", requires_tmux=True, profile_runs=2))

        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)

        self.assertEqual(("demo.ts",), loaded.training_workload_files)
        self.assertEqual("workload", loaded.scenarios[-1].kind)
        self.assertEqual("direct", loaded.scenarios[0].kind)
        self.assertEqual(2, loaded.scenarios[-1].profile_runs)
        self.assertEqual(
            ("bun", "run", "./demo.ts", str(self.root / "fx")),
            corpus_module._scenario_argv(loaded.scenarios[-1], self.root / "fx", "bun"),
        )

    def test_load_rejects_invalid_workload_definitions(self) -> None:
        self.create_workload_file("demo.ts")
        (self.root / "tests" / "e2e" / "both.test.ts").write_text("test")

        cases = (
            ("both test_file and workload_file", lambda s: s.update({"test_file": "both.test.ts"}), "cannot set both test_file and workload_file"),
            ("test.ts suffix", lambda s: s.update({"workload_file": "demo.test.ts", "argv": ["bun", "run", "./demo.test.ts", "{binary}"]}), "invalid corpus workload file"),
            ("path separator", lambda s: s.update({"workload_file": "sub/demo.ts", "argv": ["bun", "run", "./sub/demo.ts", "{binary}"]}), "invalid corpus workload file"),
            ("wrong cwd", lambda s: s.update({"cwd": "tests/e2e"}), "cwd must be scripts/pgso/workloads"),
            ("mismatched argv", lambda s: s.update({"argv": ["bun", "run", "./demo.ts"]}), "workload command mismatch"),
            ("keychain disallowed", lambda s: s.update({"allow_keychain": True}), "cannot request Keychain access"),
            ("expected_exit disallowed", lambda s: s.update({"expected_exit": 1}), "expected_exit is only supported for direct"),
            ("missing file", lambda s: s.update({"workload_file": "missing.ts", "argv": ["bun", "run", "./missing.ts", "{binary}"]}), "workload file does not exist"),
        )
        for label, mutate, pattern in cases:
            with self.subTest(case=label):
                payload = self.manifest()
                scenarios = payload["scenarios"]
                verification = payload["verification_scenarios"]
                assert isinstance(scenarios, list) and isinstance(verification, list)
                verification.append(self.e2e_scenario("both.test.ts"))
                scenario = self.workload_scenario("demo.ts")
                mutate(scenario)
                scenarios.append(scenario)
                with self.assertRaisesRegex(PgsoError, pattern):
                    load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_load_allows_verification_workload_and_rejects_pr_ci_only_duplicate_and_unclassified(self) -> None:
        self.create_workload_file("demo.ts")

        with self.subTest(case="workload in verification"):
            payload = self.manifest()
            verification = payload["verification_scenarios"]
            assert isinstance(verification, list)
            verification.append(self.workload_scenario("demo.ts"))
            loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
            self.assertEqual((), loaded.training_workload_files)
            self.assertEqual(("demo.ts",), tuple(s.workload_file for s in loaded.verification_scenarios))
            self.assertEqual("workload", loaded.verification_scenarios[0].kind)
            self.assertIn(loaded.verification_scenarios[0], loaded.candidate_scenarios)

        with self.subTest(case="verification workload rejects profile_runs > 1"):
            payload = self.manifest()
            verification = payload["verification_scenarios"]
            assert isinstance(verification, list)
            verification.append(self.workload_scenario("demo.ts", profile_runs=2))
            with self.assertRaisesRegex(PgsoError, "profile_runs is only supported"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

        with self.subTest(case="verification direct command rejects profile_runs > 1"):
            payload = self.manifest()
            verification = payload["verification_scenarios"]
            assert isinstance(verification, list)
            verification.append(
                {
                    "name": "verify-direct-version",
                    "argv": ["{binary}", "--version"],
                    "cwd": ".",
                    "requires_tmux": False,
                    "timeout_seconds": 60,
                    "profile_runs": 2,
                }
            )
            scenarios = payload["scenarios"]
            assert isinstance(scenarios, list)
            scenarios.append(self.workload_scenario("demo.ts"))
            with self.assertRaisesRegex(PgsoError, "profile_runs is only supported"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

        with self.subTest(case="workload in pr_ci_only"):
            payload = self.manifest()
            payload["pr_ci_only_scenarios"] = [self.workload_scenario("demo.ts")]
            with self.assertRaisesRegex(PgsoError, "only supported in training and verification scenarios"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

        with self.subTest(case="duplicate workload in training"):
            payload = self.manifest()
            scenarios = payload["scenarios"]
            assert isinstance(scenarios, list)
            first = self.workload_scenario("demo.ts")
            second = self.workload_scenario("demo.ts")
            second["name"] = "workload-demo-copy"
            scenarios.extend([first, second])
            with self.assertRaisesRegex(PgsoError, "duplicate corpus workload file"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

        with self.subTest(case="duplicate workload across training and verification"):
            payload = self.manifest()
            scenarios = payload["scenarios"]
            verification = payload["verification_scenarios"]
            assert isinstance(scenarios, list) and isinstance(verification, list)
            scenarios.append(self.workload_scenario("demo.ts"))
            copy = self.workload_scenario("demo.ts")
            copy["name"] = "verify-workload-demo"
            verification.append(copy)
            with self.assertRaisesRegex(PgsoError, "duplicate corpus workload file"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

        with self.subTest(case="unclassified root workload file"):
            self.create_workload_file("orphan.ts")
            payload = self.manifest()
            scenarios = payload["scenarios"]
            assert isinstance(scenarios, list)
            scenarios.append(self.workload_scenario("demo.ts"))
            with self.assertRaisesRegex(PgsoError, "unclassified PGSO workload file: orphan.ts"):
                load_corpus(self.write_manifest(payload), repo_root=self.root)

    def test_training_profile_runs_repeat_workload_with_fresh_home_per_run(self) -> None:
        self.create_workload_file("demo.ts")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.workload_scenario("demo.ts", profile_runs=3))
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])

        result, calls, merges, _, _ = self.run_fixture(corpus)

        self.assertEqual(1, result.passed)
        self.assertEqual(3, len(calls))
        self.assertEqual(3, result.merged_raw_profiles)
        homes = [call["env"]["HOME"] for call in calls]
        self.assertEqual(3, len(set(homes)))
        self.assertTrue(all(home.endswith(f"workload-demo-run-{i:03d}") for i, home in enumerate(homes, 1)))
        self.assertEqual(3, len(merges[0]))

    def test_tmux_workload_failure_is_not_retried(self) -> None:
        self.create_workload_file("tmux-demo.ts")
        payload = self.manifest()
        scenarios = payload["scenarios"]
        assert isinstance(scenarios, list)
        scenarios.append(self.workload_scenario("tmux-demo.ts", requires_tmux=True))
        loaded = load_corpus(self.write_manifest(payload), repo_root=self.root)
        corpus = self.make_corpus(loaded.scenarios[-1])
        binary = self.root / "workload-candidate-fx"
        binary.write_bytes(b"candidate")
        calls = 0

        def command_runner(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise PgsoError("workload boom")

        with mock.patch("scripts.pgso.corpus._cleanup_tmux"), self.assertRaises(CorpusRunError):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "workload-behavior-output",
                command_runner=command_runner,
            )

        self.assertEqual(1, calls)

    def test_run_cleans_the_isolated_tmux_server(self) -> None:
        marker = self.root / "tmux-cleaned"
        fake_bin = self.root / "fake-bin"
        fake_bin.mkdir()
        tmux = fake_bin / "tmux"
        tmux.write_text(
            "#!/bin/sh\nprintf '%s %s' \"$TMUX_TMPDIR\" \"$*\" > \"$PGSO_TMUX_MARKER\"\n"
        )
        tmux.chmod(0o755)
        scenario = dataclasses_replace_env(
            self.make_scenario("tui", requires_tmux=True),
            ("PGSO_TMUX_MARKER", str(marker)),
        )
        corpus = self.make_corpus(scenario)

        def start_default_server(environment) -> None:
            servers = pathlib.Path(environment["TMUX_TMPDIR"]) / f"tmux-{os.getuid()}"
            servers.mkdir(mode=0o700)
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(servers / "default"))
            listener.close()

        with mock.patch.dict(
            os.environ,
            {"PATH": f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}"},
            clear=False,
        ):
            self.run_fixture(corpus, on_scenario_run=start_default_server)

        tmux_tmp_text, stop = marker.read_text().split(" ", 1)
        tmux_tmp = pathlib.Path(tmux_tmp_text)
        self.assertEqual(pathlib.Path("/tmp"), tmux_tmp.parent)
        self.assertTrue(tmux_tmp.name.startswith("fxp-tmux-"))
        self.assertLess(len(f"{tmux_tmp}/tmux-501/default".encode()), 104)
        self.assertEqual(f"-S {tmux_tmp}/tmux-{os.getuid()}/default kill-server", stop)
        self.assertFalse(tmux_tmp.exists())

    def test_cleanup_stops_each_tmux_server_under_the_folder_by_its_socket(self) -> None:
        log = self.root / "tmux-calls"
        fake_bin = self.root / "fake-bin-sockets"
        fake_bin.mkdir()
        tmux = fake_bin / "tmux"
        tmux.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$PGSO_TMUX_LOG\"\n")
        tmux.chmod(0o755)
        tmux_dir = corpus_module._new_tmux_dir()
        servers = tmux_dir / f"tmux-{os.getuid()}"
        servers.mkdir(mode=0o700)
        sockets = []
        for name in ("default", f"fx-e2e-{os.getpid()}"):
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(servers / name))
            listener.close()
            sockets.append(servers / name)
        (servers / "notes").write_text("not a socket")
        environment = {
            "PATH": f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}",
            "PGSO_TMUX_LOG": str(log),
            "TMUX_TMPDIR": str(tmux_dir),
        }

        corpus_module._cleanup_tmux(environment, tmux_dir)

        self.assertEqual(
            [f"-S {path} kill-server" for path in sorted(sockets)],
            log.read_text().splitlines(),
        )
        self.assertFalse(tmux_dir.exists())

    def test_cleanup_never_stops_a_server_that_a_link_leads_to(self) -> None:
        # A linked tmux-* folder never leads the cleanup to the sockets of a
        # server outside the folder.
        log = self.root / "tmux-calls"
        fake_bin = self.root / "fake-bin-links"
        fake_bin.mkdir()
        tmux = fake_bin / "tmux"
        tmux.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$PGSO_TMUX_LOG\"\n")
        tmux.chmod(0o755)
        outside = pathlib.Path(tempfile.mkdtemp(prefix="fxp-out-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, outside, True)
        outside_socket = outside / "default"
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(outside_socket))
        listener.close()
        tmux_dir = corpus_module._new_tmux_dir()
        servers = tmux_dir / f"tmux-{os.getuid()}"
        servers.mkdir(mode=0o700)
        own = servers / f"fx-e2e-{os.getpid()}"
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(own))
        listener.close()
        # A linked default socket is the one a bare
        # `tmux kill-server` under TMUX_TMPDIR reaches.
        (servers / "default").symlink_to(outside_socket)
        (tmux_dir / "tmux-linked").symlink_to(outside, target_is_directory=True)
        environment = {
            "PATH": f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}",
            "PGSO_TMUX_LOG": str(log),
            "TMUX_TMPDIR": str(tmux_dir),
        }

        corpus_module._cleanup_tmux(environment, tmux_dir)

        self.assertEqual([f"-S {own} kill-server"], log.read_text().splitlines())
        self.assertFalse(tmux_dir.exists())
        self.assertTrue(outside_socket.is_socket())

    def test_tmux_e2e_retries_once_with_fresh_state_and_profiles(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("tui-retry", requires_tmux=True),
            "tui-retry.test.ts",
        )
        corpus = self.make_corpus(scenario)
        output = self.root / "retry-output"
        profile_dir = output / "profiles" / "raw"
        profile_dir.mkdir(parents=True)
        binary = self.root / "retry-instrumented-fx"
        binary.write_bytes(b"instrumented")
        calls: list[dict[str, str]] = []
        merged_profiles: list[str] = []
        cleaned_tmux_dirs: list[pathlib.Path] = []

        def command_runner(argv, **kwargs):
            environment = dict(kwargs["env"])
            calls.append(environment)
            home = pathlib.Path(environment["HOME"])
            stale = home / "failed-attempt"
            pattern = environment["LLVM_PROFILE_FILE"]
            raw = pathlib.Path(
                pattern.replace("%m", "module")
                .replace("%p", str(len(calls)))
                .replace("%c", "")
            )
            raw.write_bytes(f"attempt-{len(calls)}".encode())
            if len(calls) == 1:
                stale.write_text("stale")
                raise PgsoError("transient tmux failure")
            self.assertFalse(stale.exists())
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.25,
            )

        def profile_merger(_toolchain, raw_profiles, merged, _log_path):
            merged_profiles.extend(path.name for path in raw_profiles)
            merged.write_bytes(b"merged")
            for raw in raw_profiles:
                raw.unlink()
            return len(raw_profiles)

        def cleanup_tmux(_environment, tmux_dir):
            cleaned_tmux_dirs.append(tmux_dir)
            tmux_dir.rmdir()

        stderr = io.StringIO()
        with mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux), contextlib.redirect_stderr(stderr):
            result = run_corpus(
                corpus,
                binary,
                profile_dir,
                output / "profiles" / "merged.profdata",
                toolchain=object(),
                command_runner=command_runner,
                profile_merger=profile_merger,
            )

        self.assertEqual(1, result.passed)
        self.assertEqual(2, len(calls))
        self.assertNotEqual(calls[0]["TMUX_TMPDIR"], calls[1]["TMUX_TMPDIR"])
        self.assertEqual(2, len(cleaned_tmux_dirs))
        self.assertEqual(["tui-retry-module-2-.profraw"], merged_profiles)
        # The retry line goes to stderr through
        # emit_progress, with its prefix, and nothing else does.
        self.assertEqual("[pgso] retrying failed tmux E2E scenario after isolated state reset: tui-retry: transient tmux failure\n", stderr.getvalue())

    def test_tmux_e2e_second_failure_remains_fatal(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("tui-fails", requires_tmux=True),
            "tui-fails.test.ts",
        )
        corpus = self.make_corpus(scenario)
        binary = self.root / "failed-candidate-fx"
        binary.write_bytes(b"candidate")
        calls = 0

        def command_runner(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise PgsoError("persistent tmux failure")

        def cleanup_tmux(_environment, tmux_dir):
            tmux_dir.rmdir()

        stderr = io.StringIO()
        with (
            mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux),
            contextlib.redirect_stderr(stderr),
            self.assertRaises(CorpusRunError),
        ):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "failed-behavior-output",
                command_runner=command_runner,
            )

        self.assertEqual(2, calls)
        # The behavior corpus path writes the same one retry line as the
        # profile path, and the test keeps it off the test run's own stderr.
        self.assertEqual("[pgso] retrying failed tmux E2E scenario after isolated state reset: tui-fails: persistent tmux failure\n", stderr.getvalue())

    def retried_tmux_scenario(
        self,
        name: str,
        outcomes: list[BaseException | None],
        cleanups: list[BaseException | None],
        reset_error: BaseException | None = None,
        stderr: io.StringIO | None = None,
    ):
        """run_behavior_corpus on one tmux E2E scenario whose attempts end as
        `outcomes` say (an error to raise, or None for a pass) and whose tmux
        cleanups after them as `cleanups` say. A `reset_error` makes the
        reset before the retry raise it, and `stderr` takes the place of the
        stream the progress lines go to. Returns the result or the error, the
        stderr, and the number of attempts run."""
        scenario = dataclasses_replace_test_file(self.make_scenario(name, requires_tmux=True), f"{name}.test.ts")
        binary = self.root / f"{name}-candidate-fx"
        binary.write_bytes(b"candidate")
        attempts = iter(outcomes)
        cleanup_errors = iter(cleanups)
        ran = 0

        def command_runner(argv, **_kwargs):
            nonlocal ran
            ran += 1
            error = next(attempts)
            if error is not None:
                raise error
            return CommandResult(argv=tuple(argv), returncode=0, stdout="ok\n", stderr="", elapsed_seconds=0.25)

        def cleanup_tmux(_environment, tmux_dir):
            tmux_dir.rmdir()
            error = next(cleanup_errors)
            if error is not None:
                raise error

        stderr = io.StringIO() if stderr is None else stderr
        with contextlib.ExitStack() as patches:
            patches.enter_context(mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux))
            if reset_error is not None:
                patches.enter_context(mock.patch("scripts.pgso.corpus._reset_failed_tmux_e2e_attempt", side_effect=reset_error))
            patches.enter_context(contextlib.redirect_stderr(stderr))
            try:
                outcome = run_behavior_corpus(self.make_corpus(scenario), binary, self.root / f"{name}-output", command_runner=command_runner)
            except BaseException as error:
                outcome = error
        return outcome, stderr.getvalue(), ran

    @staticmethod
    def noted(message: str, *notes: str) -> PgsoError:
        error = PgsoError(message)
        for note in notes:
            error.add_note(note)
        return error

    def test_a_profile_merge_error_keeps_its_notes(self) -> None:
        # The "profile merge failed" error keeps the notes of the error it
        # wraps, not only str(error).
        corpus = self.make_corpus(self.make_scenario("first"))
        output = self.root / "merge-output"
        profile_dir = output / "profiles" / "raw"
        binary = self.root / "merge-fx"
        binary.write_bytes(b"instrumented")

        def command_runner(argv, **kwargs):
            raw = pathlib.Path(kwargs["env"]["LLVM_PROFILE_FILE"].replace("%m", "m").replace("%p", "1").replace("%c", ""))
            raw.write_bytes(b"profile")
            return CommandResult(argv=tuple(argv), returncode=0, stdout="", stderr="", elapsed_seconds=0.1)

        def profile_merger(*_args):
            raise self.noted("llvm-profdata merge failed", "the staged merge /tmp/x could not be removed")

        with self.assertRaises(CorpusRunError) as raised:
            run_corpus(corpus, binary, profile_dir, output / "merged.profdata", toolchain=object(), command_runner=command_runner, profile_merger=profile_merger)
        self.assertEqual("training corpus profile merge failed: llvm-profdata merge failed", str(raised.exception))
        self.assertEqual(["the staged merge /tmp/x could not be removed"], raised.exception.__notes__)
        # Passed scenario results stay passed instead of misattributing the corpus merge error.
        self.assertEqual(1, len(raised.exception.result.results))
        self.assertEqual("passed", raised.exception.result.results[0].status)
        self.assertEqual(1, raised.exception.result.results[0].raw_profiles)
        self.assertIsNone(raised.exception.result.results[0].error)
        self.assertEqual(0, raised.exception.result.merged_raw_profiles)

    def test_run_corpus_empty_scenarios_does_not_crash_on_merge(self) -> None:
        corpus = self.make_corpus()
        output = self.root / "empty-output"
        profile_dir = output / "profiles" / "raw"
        binary = self.root / "empty-fx"
        binary.write_bytes(b"instrumented")
        merges: list[object] = []

        def profile_merger(*args):
            merges.append(args)
            return 0

        result = run_corpus(
            corpus,
            binary,
            profile_dir,
            output / "merged.profdata",
            toolchain=object(),
            profile_merger=profile_merger,
        )
        self.assertEqual((), result.results)
        self.assertEqual(0, result.merged_raw_profiles)
        self.assertEqual([], merges)

    def test_run_corpus_rejects_bool_and_non_int_workers(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first"))
        output = self.root / "bad-workers-output"
        binary = self.root / "bad-workers-fx"
        binary.write_bytes(b"instrumented")
        for bad in (True, False, "4", 1.5, 0, -2):
            with self.subTest(workers=bad), self.assertRaisesRegex(
                PgsoError, "training corpus workers must be at least 1"
            ):
                run_corpus(
                    corpus,
                    binary,
                    output / "profiles" / "raw",
                    output / "merged.profdata",
                    toolchain=object(),
                    workers=bad,  # type: ignore[arg-type]
                )

    def test_parallel_failure_preserves_completed_sibling_results(self) -> None:
        import threading

        corpus = self.make_corpus(self.make_scenario("fast"), self.make_scenario("broken"))
        output = self.root / "parallel-partial"
        profile_dir = output / "profiles" / "raw"
        binary = self.root / "parallel-partial-fx"
        binary.write_bytes(b"instrumented")
        fast_done = threading.Event()

        def command_runner(argv, **kwargs):
            env = kwargs["env"]
            if "broken" in env["LLVM_PROFILE_FILE"]:
                fast_done.wait(timeout=5)
                raise PgsoError("broken scenario boom")
            raw = pathlib.Path(env["LLVM_PROFILE_FILE"].replace("%m", "m").replace("%p", "1").replace("%c", ""))
            raw.write_bytes(b"profile")
            fast_done.set()
            return CommandResult(argv=tuple(argv), returncode=0, stdout="", stderr="", elapsed_seconds=0.25)

        with self.assertRaises(CorpusRunError) as raised:
            run_corpus(
                corpus,
                binary,
                profile_dir,
                output / "merged.profdata",
                toolchain=object(),
                command_runner=command_runner,
                workers=2,
            )
        by_name = {item.name: item for item in raised.exception.result.results}
        self.assertIn("fast", by_name)
        self.assertEqual("passed", by_name["fast"].status)
        self.assertEqual(1, by_name["fast"].raw_profiles)
        self.assertIn("broken", by_name)
        self.assertEqual("failed", by_name["broken"].status)

    def test_sequential_multi_run_failure_records_elapsed_seconds(self) -> None:
        import dataclasses

        scenario = dataclasses.replace(self.make_scenario("multi"), profile_runs=2)
        corpus = self.make_corpus(scenario)
        output = self.root / "seq-elapsed"
        profile_dir = output / "profiles" / "raw"
        binary = self.root / "seq-elapsed-fx"
        binary.write_bytes(b"instrumented")
        calls = 0

        def command_runner(argv, **_kwargs):
            nonlocal calls
            calls += 1
            if calls == 1:
                return CommandResult(argv=tuple(argv), returncode=0, stdout="", stderr="", elapsed_seconds=0.42)
            raise PgsoError("second run failed")

        with self.assertRaises(CorpusRunError) as raised:
            run_corpus(
                corpus,
                binary,
                profile_dir,
                output / "merged.profdata",
                toolchain=object(),
                command_runner=command_runner,
                workers=1,
            )
        self.assertEqual(1, len(raised.exception.result.results))
        self.assertEqual("failed", raised.exception.result.results[0].status)
        self.assertAlmostEqual(0.42, raised.exception.result.results[0].elapsed_seconds)

    def test_a_failed_restore_keeps_its_notes_on_the_first_error(self) -> None:
        # A failed restore is noted with its notes, not by its message only.
        corpus = self.make_corpus(self.make_scenario("first"))
        binary = self.root / "restore-fx"
        binary.write_bytes(b"candidate")
        restore = self.noted("could not restore canonical training binary", "the old binary is at /b/.fx.pgso-backup-1")
        with mock.patch.object(corpus_module, "_restore_canonical_binary", side_effect=restore), self.assertRaises(PgsoError) as raised:
            with corpus_module._installed_training_binary(corpus, binary):
                raise PgsoError("the scenario failed")
        self.assertEqual("the scenario failed", str(raised.exception))
        self.assertEqual(["could not restore canonical training binary", "the old binary is at /b/.fx.pgso-backup-1"], raised.exception.__notes__)

    def test_a_retried_tmux_scenario_keeps_the_first_attempts_error(self) -> None:
        # The retry keeps attempt 0's error and its notes, such as a tmux
        # folder that could not be removed.
        from scripts.pgso.runner import error_with_notes

        cleanup = self.noted("could not read tmux directory: /tmp/fxp-tmux-a: Permission denied", "the tmux directory /tmp/fxp-tmux-a could not be removed")
        retry_line = (
            "[pgso] retrying failed tmux E2E scenario after isolated state reset: tui-twice: first \\x1b[2J failure\n"
            "     | the tmux cleanup also failed: could not read tmux directory: /tmp/fxp-tmux-a: Permission denied\n"
            "     | the tmux directory /tmp/fxp-tmux-a could not be removed\n"
        )
        with self.subTest(case="a retry that fails too"):
            outcome, stderr, ran = self.retried_tmux_scenario(
                "tui-twice", [PgsoError("first \x1b[2J failure"), PgsoError("second failure")], [cleanup, None]
            )
            self.assertEqual(2, ran)
            self.assertEqual(retry_line, stderr)
            self.assertIsInstance(outcome, CorpusRunError)
            self.assertEqual("behavior corpus scenario failed: tui-twice: second failure", str(outcome))
            notes = [
                "the first attempt also failed: first \x1b[2J failure",
                "the tmux cleanup also failed: could not read tmux directory: /tmp/fxp-tmux-a: Permission denied",
                "the tmux directory /tmp/fxp-tmux-a could not be removed",
            ]
            self.assertEqual(notes, outcome.__notes__)
            self.assertEqual("\n".join(["second failure", *notes]), outcome.result.results[-1].error)
            self.assertEqual("\n".join([str(outcome), *notes]), error_with_notes(outcome))
        with self.subTest(case="a retry that passes"):
            outcome, stderr, ran = self.retried_tmux_scenario("tui-twice", [PgsoError("first \x1b[2J failure"), None], [cleanup, None])
            self.assertEqual(2, ran)
            self.assertEqual(retry_line, stderr)
            self.assertEqual(1, outcome.passed)
            self.assertEqual(0, outcome.failed)
        with self.subTest(case="a reset that fails"):
            # The reset runs no retry, so no retry
            # line is printed, and its error keeps attempt 0's error and notes.
            reset = PgsoError("could not remove scenario trace: /tmp/t/first.log: Permission denied")
            outcome, stderr, ran = self.retried_tmux_scenario(
                "tui-reset", [PgsoError("first \x1b[2J failure"), None], [cleanup, None], reset_error=reset
            )
            self.assertEqual(1, ran)
            self.assertEqual("", stderr)
            self.assertIsInstance(outcome, CorpusRunError)
            self.assertEqual("behavior corpus scenario failed: tui-reset: could not remove scenario trace: /tmp/t/first.log: Permission denied", str(outcome))
            notes = [
                "the first attempt also failed: first \x1b[2J failure",
                "the tmux cleanup also failed: could not read tmux directory: /tmp/fxp-tmux-a: Permission denied",
                "the tmux directory /tmp/fxp-tmux-a could not be removed",
            ]
            self.assertEqual(notes, outcome.__notes__)
            self.assertEqual("\n".join([str(reset), *notes]), outcome.result.results[-1].error)
        with self.subTest(case="a retry line that cannot be written"):
            # A stderr that is closed, as a pipe whose reader ended, does not
            # make the error lose attempt 0's error.
            class ClosedPipe(io.StringIO):
                def write(self, _text: str) -> int:
                    raise BrokenPipeError(32, "Broken pipe")

            outcome, _stderr, ran = self.retried_tmux_scenario(
                "tui-pipe", [PgsoError("first \x1b[2J failure"), None], [cleanup, None], stderr=ClosedPipe()
            )
            self.assertEqual(1, ran)
            self.assertIsInstance(outcome, CorpusRunError)
            self.assertEqual("behavior corpus scenario failed: tui-pipe: [Errno 32] Broken pipe", str(outcome))
            notes = [
                "the first attempt also failed: first \x1b[2J failure",
                "the tmux cleanup also failed: could not read tmux directory: /tmp/fxp-tmux-a: Permission denied",
                "the tmux directory /tmp/fxp-tmux-a could not be removed",
            ]
            self.assertEqual(notes, outcome.__notes__)
            self.assertEqual("\n".join(["[Errno 32] Broken pipe", *notes]), outcome.result.results[-1].error)
        for interrupt in (KeyboardInterrupt(), SystemExit(3)):
            with self.subTest(case=type(interrupt).__name__):
                outcome, stderr, ran = self.retried_tmux_scenario("tui-stop", [interrupt, None], [None, None])
                self.assertIs(interrupt, outcome)
                self.assertEqual(1, ran)
                self.assertEqual("", stderr)

    def test_a_tmux_cleanup_note_reaches_the_corpus_error(self) -> None:
        # _cleanup_tmux notes that the tmux folder could not be removed, and
        # _run_scenarios keeps that note on the CorpusRunError it raises.
        from scripts.pgso.runner import error_with_notes

        scenario = self.make_scenario("tui-cleanup", requires_tmux=True)
        corpus = self.make_corpus(scenario)
        binary = self.root / "cleanup-candidate-fx"
        binary.write_bytes(b"candidate")

        def command_runner(*_args, **_kwargs):
            return CommandResult(argv=("bun",), returncode=0, stdout="ok\n", stderr="", elapsed_seconds=0.25)

        def cleanup_tmux(_environment, tmux_dir):
            tmux_dir.rmdir()
            error = PgsoError(f"could not read tmux directory: {tmux_dir}: Permission denied")
            error.add_note(f"the tmux directory {tmux_dir} could not be removed")
            raise error

        with mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux), self.assertRaises(CorpusRunError) as raised:
            run_behavior_corpus(corpus, binary, self.root / "cleanup-behavior-output", command_runner=command_runner)
        shown = error_with_notes(raised.exception)
        self.assertIn("behavior corpus scenario failed: tui-cleanup: could not read tmux directory:", shown)
        self.assertRegex(shown, r"\nthe tmux directory \S+ could not be removed$")
        recorded = raised.exception.result.results[-1].error
        self.assertIn("could not be removed", recorded)

    def test_a_tmux_cleanup_that_fails_after_the_scenario_failed_is_noted(self) -> None:
        from scripts.pgso.runner import error_with_notes

        scenario = self.make_scenario("tui-both", requires_tmux=True)
        corpus = self.make_corpus(scenario)
        binary = self.root / "both-candidate-fx"
        binary.write_bytes(b"candidate")

        def command_runner(*_args, **_kwargs):
            raise PgsoError("scenario boom")

        def cleanup_tmux(_environment, tmux_dir):
            tmux_dir.rmdir()
            error = PgsoError("could not read tmux directory: locked")
            error.add_note("the tmux directory locked could not be removed")
            raise error

        with mock.patch("scripts.pgso.corpus._cleanup_tmux", cleanup_tmux), self.assertRaises(CorpusRunError) as raised:
            run_behavior_corpus(corpus, binary, self.root / "both-behavior-output", command_runner=command_runner)
        self.assertEqual(
            "behavior corpus scenario failed: tui-both: scenario boom\n"
            "the tmux cleanup also failed: could not read tmux directory: locked\n"
            "the tmux directory locked could not be removed",
            error_with_notes(raised.exception),
        )

    def test_non_tmux_e2e_failure_is_not_retried(self) -> None:
        scenario = dataclasses_replace_test_file(
            self.make_scenario("plain-e2e"),
            "plain-e2e.test.ts",
        )
        corpus = self.make_corpus(scenario)
        binary = self.root / "plain-candidate-fx"
        binary.write_bytes(b"candidate")
        calls = 0

        def command_runner(*_args, **_kwargs):
            nonlocal calls
            calls += 1
            raise PgsoError("plain failure")

        with self.assertRaises(CorpusRunError):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "plain-behavior-output",
                command_runner=command_runner,
            )

        self.assertEqual(1, calls)

    def test_keychain_access_is_scoped_to_the_declared_scenario_home(self) -> None:
        host_home = self.root / "host-home"
        host_keychains = host_home / "Library" / "Keychains"
        host_keychains.mkdir(parents=True)
        scenario = dataclasses_replace_allow_keychain(
            self.make_scenario("keychain")
        )

        with mock.patch.object(pathlib.Path, "home", return_value=host_home), mock.patch(
            "scripts.pgso.corpus.sys.platform", "darwin"
        ):
            self.run_fixture(self.make_corpus(scenario))

        link = (
            self.root
            / "output"
            / "profiles"
            / "home"
            / "keychain"
            / "Library"
            / "Keychains"
        )
        self.assertTrue(link.is_symlink())
        self.assertEqual(host_keychains.resolve(), link.resolve())

    def test_keychain_scenarios_run_without_a_keychain_on_linux(self) -> None:
        host_home = self.root / "host-home"
        host_home.mkdir()
        scenario = dataclasses_replace_allow_keychain(
            self.make_scenario("keychain")
        )

        with mock.patch.object(pathlib.Path, "home", return_value=host_home), mock.patch(
            "scripts.pgso.corpus.sys.platform", "linux"
        ):
            self.run_fixture(self.make_corpus(scenario))

        scenario_home = self.root / "output" / "profiles" / "home" / "keychain"
        self.assertTrue(scenario_home.is_dir())
        self.assertFalse((scenario_home / "Library").exists())

    def test_run_stops_and_records_a_failed_scenario(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("broken"),
            self.make_scenario("never-runs"),
        )

        with self.assertRaises(CorpusRunError) as raised:
            self.run_fixture(corpus, fail_scenario="broken", workers=1)

        self.assertEqual(1, raised.exception.result.passed)
        self.assertEqual(1, raised.exception.result.failed)
        self.assertEqual(2, len(raised.exception.result.results))

    def test_run_stops_when_a_successful_scenario_writes_no_profile(self) -> None:
        corpus = self.make_corpus(self.make_scenario("missing-profile"))

        with self.assertRaisesRegex(CorpusRunError, "produced no raw profile"):
            self.run_fixture(corpus, omit_profile_for="missing-profile")

    def unlistable_profile_folder(self, profile_dir: pathlib.Path, *, once_it_has_a_profile: bool):
        """`profile_dir` cannot be listed, as with mode 000: os.scandir
        raises PermissionError and Path.glob gives nothing for it. With
        `once_it_has_a_profile`, only after a scenario wrote a raw profile."""
        real_scandir, real_glob, real_listdir = os.scandir, pathlib.Path.glob, os.listdir

        def locked(path) -> bool:
            if not (isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == profile_dir):
                return False
            return not once_it_has_a_profile or any(name.endswith(".profraw") for name in real_listdir(profile_dir))

        def scandir(path=".", *args, **kwargs):
            if locked(path):
                raise PermissionError(13, "Permission denied", os.fspath(path))
            return real_scandir(path, *args, **kwargs)

        def glob(path, *args, **kwargs):
            return iter(()) if locked(path) else real_glob(path, *args, **kwargs)

        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(os, "scandir", scandir))
        patches.enter_context(mock.patch.object(pathlib.Path, "glob", glob))
        return patches

    def test_a_raw_profile_folder_that_cannot_be_listed_is_named(self) -> None:
        # Path.glob gives no raw profiles for a profile folder it cannot list,
        # so the scenario would have "produced no raw profile".
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        profile_dir = self.root / "output" / "profiles" / "raw" / "first"
        message = f"training corpus scenario failed: first: could not read raw profile folder: {profile_dir}: Permission denied"
        for case, after in (("before the scenario", False), ("after the scenario", True)):
            with self.subTest(case=case):
                shutil.rmtree(self.root / "output", ignore_errors=True)
                profile_dir.mkdir(parents=True)
                with self.unlistable_profile_folder(profile_dir, once_it_has_a_profile=after), self.assertRaises(CorpusRunError) as raised:
                    self.run_fixture(self.make_corpus(self.make_scenario("first")))
                self.assertEqual(message, str(raised.exception))
        shutil.rmtree(self.root / "output", ignore_errors=True)
        profile_dir.mkdir(parents=True)
        profile_dir.chmod(0)
        try:
            if mode_holds(lambda: os.listdir(profile_dir)):
                with self.subTest(case="a real mode 000 folder"):
                    with self.assertRaises(CorpusRunError) as raised:
                        self.run_fixture(self.make_corpus(self.make_scenario("first")))
                    self.assertEqual(message, str(raised.exception))
        finally:
            profile_dir.chmod(0o755)

    def test_a_corpus_folder_that_cannot_be_made_is_named(self) -> None:
        # Each of run_corpus's three folders gives a PgsoError, not a raw OSError.
        corpus = self.make_corpus(self.make_scenario("first"))
        output = self.root / "output"
        blocked = self.root / "blocked"
        blocked.write_text("a file in the way", encoding="utf-8")
        with self.assertRaises(PgsoError) as raised:
            corpus_module.run_corpus(corpus, self.root / "fx", blocked / "raw", output / "merged.profdata", toolchain=object())
        self.assertEqual(f"could not create raw profile folder: {blocked / 'raw'}: Not a directory", str(raised.exception))
        for what, path, reason in (
            ("corpus log folder", output / "logs", "Not a directory"),
            ("corpus runtime home", output / "profiles" / "home", "File exists"),
        ):
            with self.subTest(what=what):
                shutil.rmtree(output, ignore_errors=True)
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("a file in the way", encoding="utf-8")
                folder = output / "logs" / "corpus" if what == "corpus log folder" else path
                with self.assertRaises(PgsoError) as raised:
                    self.run_fixture(corpus)
                self.assertEqual(f"could not create {what}: {folder}: {reason}", str(raised.exception))

    def test_a_failed_attempt_whose_profile_cannot_be_removed_is_named(self) -> None:
        # The reset before a retried tmux E2E scenario names a new raw profile
        # that it cannot remove, not a bare unlink() error.
        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds

        runtime_home = self.root / "home"
        scenario = self.make_scenario("first")
        profile_dir = self.root / "raw"
        profile_dir.mkdir()
        environment = {"LLVM_PROFILE_FILE": str(profile_dir / "first-%p.profraw")}
        profile = profile_dir / "first-1.profraw"

        def reset() -> None:
            (runtime_home / scenario.name).mkdir(parents=True, exist_ok=True)
            profile.write_bytes(b"profile")
            corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, scenario, environment, set())

        message = f"could not remove raw profile: {profile}: Permission denied"
        with self.subTest(case="a refused unlink"):
            with denied("unlink", profile), self.assertRaises(PgsoError) as raised:
                reset()
            self.assertEqual(message, str(raised.exception))
        profile.unlink()
        probe = self.root / "probe"
        probe.mkdir()
        (probe / "file").write_bytes(b"x")
        probe.chmod(0o555)
        holds = mode_holds(lambda: (probe / "file").unlink())
        probe.chmod(0o755)
        if holds:
            with self.subTest(case="a real folder that cannot be written"):
                (runtime_home / scenario.name).mkdir(parents=True, exist_ok=True)
                profile.write_bytes(b"profile")
                profile_dir.chmod(0o555)
                try:
                    with self.assertRaises(PgsoError) as raised:
                        corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, scenario, environment, set())
                finally:
                    profile_dir.chmod(0o755)
                self.assertEqual(message, str(raised.exception))
        profile.unlink(missing_ok=True)
        reset()
        self.assertFalse(profile.exists())
        self.assertFalse((runtime_home / scenario.name).exists())
        with self.assertRaises(PgsoError) as raised:
            corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, scenario, environment, set())
        self.assertEqual(f"could not remove scenario home: {runtime_home / scenario.name}: No such file or directory", str(raised.exception))

    def test_a_scenario_home_that_cannot_be_checked_is_named(self) -> None:
        # A bare is_symlink() check before the reset is a raw PermissionError
        # on Python 3.12 and 3.13 in a folder that cannot be searched; on 3.14
        # it says False and the reset would go on.
        from scripts.pgso.tests.test_unreadable_paths import denied, mode_holds

        runtime_home = self.root / "home"
        scenario = self.make_scenario("first")
        home = runtime_home / scenario.name
        home.mkdir(parents=True)
        (runtime_home / "probe").write_bytes(b"")
        message = f"could not read scenario home: {home}: Permission denied"

        def reset() -> None:
            corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, scenario, {}, set())

        with self.subTest(case="a refused lstat"):
            home.mkdir(exist_ok=True)
            with denied("lstat", home), self.assertRaises(PgsoError) as raised:
                reset()
            self.assertEqual(message, str(raised.exception))
            self.assertTrue(home.is_dir())
        for mode in (0o000, 0o444):
            home.mkdir(exist_ok=True)
            runtime_home.chmod(mode)
            try:
                if not mode_holds(lambda: (runtime_home / "probe").lstat()):
                    continue
                with self.subTest(case=f"a folder at {mode:o}"):
                    with self.assertRaises(PgsoError) as raised:
                        reset()
                    self.assertEqual(message, str(raised.exception))
            finally:
                runtime_home.chmod(0o755)
        with self.subTest(case="a linked home is refused"):
            linked = self.make_scenario("linked")
            (runtime_home / "linked").symlink_to(home)
            with self.assertRaises(PgsoError) as raised:
                corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, linked, {}, set())
            self.assertEqual(f"refusing to reset unsafe scenario home: {runtime_home / 'linked'}", str(raised.exception))
            self.assertTrue(home.is_dir())
        # A name that is not a scenario name is refused before anything is
        # read, so nothing outside runtime_home is read or removed. `..` passes
        # the parent check and would remove the folder above runtime_home.
        neighbour = self.root / "keep.txt"
        neighbour.write_text("keep")
        for name in ("..", "../outside/sub", "../../x/y", "/abs", "a\0b", "a/b", ".", "", "-a", "A", "a\nb"):
            with self.subTest(case="a name that is not a scenario name is refused before it is read", name=name):
                outside = self.make_scenario(name)
                with mock.patch.object(pathlib.Path, "lstat", side_effect=AssertionError("lstat of an unsafe home")), mock.patch.object(corpus_module.shutil, "rmtree", side_effect=AssertionError("rmtree of an unsafe home")), self.assertRaises(PgsoError) as raised:
                    corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, outside, {}, set())
                self.assertEqual(f"refusing to reset an unsafe scenario name: {name!r}", str(raised.exception))
        with self.subTest(case="'..' removes nothing beside runtime_home"):
            with self.assertRaises(PgsoError):
                corpus_module._reset_failed_tmux_e2e_attempt(runtime_home, self.make_scenario(".."), {}, set())
            self.assertEqual("keep", neighbour.read_text())
            self.assertTrue(home.is_dir())

    def test_the_raw_profile_listing_finds_what_glob_found(self) -> None:
        from scripts.pgso.model import raw_profiles

        profile_dir = self.root / "raw"
        profile_dir.mkdir()
        (profile_dir / "folder.profraw").mkdir()
        for name in ("a.profraw", ".hidden.profraw", "B.PROFRAW", "c.profraw.tmp", "line\nfeed.profraw", "d.profdata"):
            (profile_dir / name).write_bytes(b"x")
        (profile_dir / "link.profraw").symlink_to(profile_dir / "a.profraw")
        (profile_dir / "broken.profraw").symlink_to(profile_dir / "gone")
        found = set(profile_dir.glob("*.profraw"))
        self.assertEqual(6, len(found))
        self.assertEqual(found, raw_profiles(profile_dir))
        self.assertEqual(set(), raw_profiles(self.root / "missing"))

    def test_a_raw_profile_that_cannot_be_checked_is_not_called_missing(self) -> None:
        # A bare is_file() raises a raw PermissionError on Python 3.12 and
        # 3.13, and on 3.14 says the scenario produced no raw profile.
        from scripts.pgso.tests.test_unreadable_paths import denied, unsearchable_on_3_14

        raw = self.root / "output" / "profiles" / "raw" / "first" / "first-module-1-.profraw"
        message = f"training corpus scenario failed: first: could not read raw profile: {raw}: Permission denied"
        for name, patch in (
            ("is_file", lambda: denied("is_file", raw)),
            ("stat", lambda: denied("stat", raw)),
            ("3.14", lambda: unsearchable_on_3_14(raw)),
        ):
            with self.subTest(case=name):
                shutil.rmtree(self.root / "output", ignore_errors=True)
                with patch(), self.assertRaises(CorpusRunError) as raised:
                    self.run_fixture(self.make_corpus(self.make_scenario("first")))
                self.assertEqual(message, str(raised.exception))

    def test_behavior_corpus_restores_the_previous_canonical_binary(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first"))
        canonical = self.root / "zig-out" / "bin" / "fx"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"stale")
        stale_inode = canonical.stat().st_ino
        binary = self.root / "candidate-fx"
        binary.write_bytes(b"candidate")

        def command_runner(argv, **kwargs):
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        self.assertEqual(b"stale", canonical.read_bytes())
        self.assertEqual(stale_inode, canonical.stat().st_ino)

    def test_interruption_cleans_tmux_and_restores_the_canonical_binary(self) -> None:
        corpus = self.make_corpus(self.make_scenario("first", requires_tmux=True))
        canonical = self.root / "zig-out" / "bin" / "fx"
        canonical.parent.mkdir(parents=True)
        canonical.write_bytes(b"original")
        binary = self.root / "candidate-fx"
        binary.write_bytes(b"candidate")

        def interrupted_runner(*_args, **_kwargs):
            raise KeyboardInterrupt()

        with (
            # It removes the folder as the real cleanup does, so the test
            # leaves no /tmp/fxp-tmux-* behind.
            mock.patch(
                "scripts.pgso.corpus._cleanup_tmux",
                side_effect=lambda _environment, tmux_dir: shutil.rmtree(tmux_dir, ignore_errors=True),
            ) as cleanup,
            self.assertRaises(KeyboardInterrupt),
        ):
            run_behavior_corpus(
                corpus,
                binary,
                self.root / "behavior-output",
                command_runner=interrupted_runner,
            )

        cleanup.assert_called_once()
        self.assertEqual(b"original", canonical.read_bytes())

    def test_behavior_corpus_runs_the_exact_binary_without_profile_output(self) -> None:
        corpus = self.make_corpus(
            self.make_scenario("first"),
            self.make_scenario("second"),
        )
        binary = self.root / "candidate-fx"
        binary.write_bytes(b"candidate")
        calls: list[tuple[tuple[str, ...], dict[str, str]]] = []

        def command_runner(argv, **kwargs):
            calls.append((tuple(argv), dict(kwargs["env"])))
            return CommandResult(
                argv=tuple(argv),
                returncode=0,
                stdout="ok\n",
                stderr="",
                elapsed_seconds=0.2,
            )

        result = run_behavior_corpus(
            corpus,
            binary,
            self.root / "behavior-output",
            command_runner=command_runner,
        )

        canonical = self.root / "zig-out" / "bin" / "fx"
        self.assertEqual(2, result.passed)
        self.assertEqual(0, result.failed)
        self.assertEqual(0, result.merged_raw_profiles)
        self.assertTrue(all(call[0][0] == str(canonical) for call in calls))
        self.assertTrue(all("LLVM_PROFILE_FILE" not in call[1] for call in calls))
        self.assertTrue(all("FX_TRACE_SCOPES" not in call[1] for call in calls))
        self.assertEqual(
            {
                str(
                    self.root
                    / "behavior-output"
                    / "traces"
                    / "first.log"
                ),
                str(
                    self.root
                    / "behavior-output"
                    / "traces"
                    / "second.log"
                ),
            },
            {call[1]["FX_TRACE_LOG"] for call in calls},
        )
        self.assertTrue(
            all(
                call[1]["HOME"]
                == str(self.root / "behavior-output" / "home" / call[0][1])
                for call in calls
            )
        )
        self.assertEqual(
            "set-option -g history-limit 100000\n",
            (
                self.root
                / "behavior-output"
                / "home"
                / "first"
                / ".tmux.conf"
            ).read_text(),
        )

    # When a behavior scenario fails on the candidate, it runs once more on
    # the ReleaseSafe control, to tell a PGSO fault from a plain failure.

    def control_run(self, scenarios, fails_on, *, control_mode=0o755):
        """run_behavior_corpus with a candidate and a control binary, where
        `fails_on(binary, scenario)` says which runs fail: True, or an error
        to raise. Each run is told
        apart by the bytes of the binary installed at zig-out/bin/fx when it
        runs. Returns the outcome and the runs, as (binary, scenario,
        timeout) tuples."""
        candidate = self.root / "candidate-fx"
        candidate.write_bytes(b"candidate")
        control = self.root / "control-fx"
        control.write_bytes(b"control")
        control.chmod(control_mode)
        runs: list[tuple[str, str, float]] = []
        self.log_paths: list[pathlib.Path] = []

        def command_runner(argv, **kwargs):
            binary = (self.root / "zig-out" / "bin" / "fx").read_bytes().decode()
            scenario = pathlib.Path(kwargs["log_path"]).stem.split("-attempt-")[0]
            runs.append((binary, scenario, kwargs["timeout_s"]))
            self.log_paths.append(pathlib.Path(kwargs["log_path"]))
            failure = fails_on(binary, scenario)
            if isinstance(failure, BaseException):
                raise failure
            if failure:
                # A scenario that ran and failed, as run_checked reports it.
                raise CommandFailed(f"{scenario} failed on {binary}")
            return CommandResult(argv=tuple(argv), returncode=0, stdout="ok\n", stderr="", elapsed_seconds=0.25)

        with mock.patch("scripts.pgso.corpus._cleanup_tmux", lambda _environment, tmux_dir: tmux_dir.rmdir()), \
                contextlib.redirect_stderr(io.StringIO()):
            try:
                outcome = run_behavior_corpus(
                    self.make_corpus(*scenarios),
                    candidate,
                    self.root / "behavior",
                    command_runner=command_runner,
                    control_binary=control,
                )
            except BaseException as error:
                outcome = error
        return outcome, runs

    def test_a_failure_on_the_control_too_is_not_a_pgso_fault(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("first"), self.make_scenario("broken"), self.make_scenario("later")),
            lambda _binary, scenario: scenario == "broken",
        )

        self.assertIsInstance(outcome, CorpusRunError)
        # The shard fails exactly as it did without the control run.
        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual((1, 0, 1), (outcome.result.passed, outcome.result.skipped, outcome.result.failed))
        self.assertEqual(
            [("candidate", "first", 5), ("candidate", "broken", 5), ("control", "broken", 5)],
            runs,
        )
        check = outcome.control_check
        self.assertEqual(("broken", "failed", CONTROL_FAILED), (check.scenario, check.status, check.verdict))
        self.assertIn("broken failed on control", check.error)
        self.assertIn(f"broken on the ReleaseSafe control: {CONTROL_FAILED}", outcome.__notes__)
        # The control run's log and trace go to their own folder, which the
        # behavior job uploads.
        self.assertEqual(self.root / "behavior" / "control-check" / "logs" / "broken.json", self.log_paths[-1])
        self.assertEqual(self.root / "behavior" / "logs" / "broken.json", self.log_paths[-2])
        # The canonical path holds what it held before either run.
        self.assertFalse((self.root / "zig-out" / "bin" / "fx").exists())

    def test_a_pass_on_the_control_is_a_possible_pgso_fault_and_still_fails(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("miscompiled"),),
            lambda binary, _scenario: binary == "candidate",
        )

        self.assertIsInstance(outcome, CorpusRunError)
        self.assertEqual((0, 0, 1), (outcome.result.passed, outcome.result.skipped, outcome.result.failed))
        self.assertEqual("failed", outcome.result.results[0].status)
        self.assertEqual([("candidate", "miscompiled", 5), ("control", "miscompiled", 5)], runs)
        check = outcome.control_check
        self.assertEqual(("passed", CONTROL_PASSED, None), (check.status, check.verdict, check.error))

    def test_a_tmux_scenario_keeps_its_retry_and_runs_once_on_the_control(self) -> None:
        scenario = dataclasses_replace_test_file(self.make_scenario("flaky-ui", requires_tmux=True), "flaky-ui.test.ts")
        outcome, runs = self.control_run((scenario,), lambda _binary, _scenario: True)

        self.assertIsInstance(outcome, CorpusRunError)
        self.assertEqual(["candidate", "candidate", "control"], [binary for binary, _name, _limit in runs])
        self.assertEqual("failed", outcome.control_check.status)

    def test_a_control_that_cannot_run_keeps_the_candidate_failure(self) -> None:
        candidate = self.root / "candidate-fx"
        candidate.write_bytes(b"candidate")

        def command_runner(argv, **_kwargs):
            raise PgsoError("broken on candidate")

        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(CorpusRunError) as caught:
            run_behavior_corpus(
                self.make_corpus(self.make_scenario("broken")),
                candidate,
                self.root / "behavior",
                command_runner=command_runner,
                control_binary=self.root / "missing-control-fx",
            )

        self.assertEqual("behavior corpus scenario failed: broken: broken on candidate", str(caught.exception))
        self.assertEqual("not_run", caught.exception.control_check.status)
        self.assertIn("control check could not run", caught.exception.control_check.verdict)

    def test_without_a_control_binary_nothing_runs_again(self) -> None:
        candidate = self.root / "candidate-fx"
        candidate.write_bytes(b"candidate")
        runs: list[str] = []

        def command_runner(argv, **_kwargs):
            runs.append(argv[1])
            raise PgsoError("broken")

        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(CorpusRunError) as caught:
            run_behavior_corpus(self.make_corpus(self.make_scenario("broken")), candidate, self.root / "behavior", command_runner=command_runner)

        self.assertEqual(["broken"], runs)
        self.assertIsNone(caught.exception.control_check)

    def test_a_cancel_of_the_candidate_run_starts_no_control_run(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("stopped"),),
            lambda binary, _scenario: PipelineCancelled("pipeline cancelled by SIGTERM") if binary == "candidate" else False,
        )

        self.assertIsInstance(outcome, PipelineCancelled)
        self.assertIn("pipeline cancelled by SIGTERM", str(outcome))
        self.assertEqual([("candidate", "stopped", 5)], runs)

    def test_a_cancel_of_the_control_run_is_cancelled_not_a_failure(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("broken"),),
            lambda binary, _scenario: True if binary == "candidate" else PipelineCancelled("pipeline cancelled by SIGTERM"),
        )

        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual(["candidate", "control"], [binary for binary, _name, _limit in runs])
        self.assertEqual(("cancelled", "control check cancelled"), (outcome.control_check.status, outcome.control_check.verdict))

    def test_a_control_binary_that_cannot_run_is_not_run_not_a_failure(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("broken"),), lambda _binary, _scenario: True, control_mode=0o644
        )

        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual([("candidate", "broken", 5)], runs)
        self.assertEqual("not_run", outcome.control_check.status)
        self.assertIn("is not an executable file", outcome.control_check.verdict)

    def test_a_control_that_fails_to_start_is_not_run_not_a_failure(self) -> None:
        def fails_on(binary, scenario):
            if binary == "candidate":
                return True
            refused = PgsoError("could not start command: [Errno 13] Permission denied")
            refused.__cause__ = PermissionError(13, "Permission denied")
            return refused

        outcome, _runs = self.control_run((self.make_scenario("broken"),), fails_on)

        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual("not_run", outcome.control_check.status)
        self.assertIn("Permission denied", outcome.control_check.verdict)

    def test_an_unexpected_error_in_the_control_setup_keeps_the_candidate_error(self) -> None:
        real = corpus_module._run_behavior_scenarios
        calls = 0

        def setup_breaks_on_the_control(*args, **kwargs):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise ValueError("control setup broke")
            return real(*args, **kwargs)

        with mock.patch.object(corpus_module, "_run_behavior_scenarios", setup_breaks_on_the_control):
            outcome, runs = self.control_run((self.make_scenario("broken"),), lambda _binary, _scenario: True)

        self.assertIsInstance(outcome, CorpusRunError)
        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual([("candidate", "broken", 5)], runs)
        self.assertEqual("not_run", outcome.control_check.status)
        self.assertIn("control setup broke", outcome.control_check.verdict)
        self.assertIn("broken on the ReleaseSafe control: control check could not run: control setup broke", outcome.__notes__)

    def test_a_runner_fault_on_the_control_is_not_run_not_a_failure(self) -> None:
        outcome, runs = self.control_run(
            (self.make_scenario("broken"),),
            lambda binary, _scenario: True if binary == "candidate" else ValueError("runner broke"),
        )

        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual(["candidate", "control"], [binary for binary, _name, _limit in runs])
        self.assertEqual("not_run", outcome.control_check.status)
        self.assertIn("runner broke", outcome.control_check.verdict)

    def test_a_real_control_failure_whose_log_write_failed_is_a_failure(self) -> None:
        # Real binaries and the real run_checked: both exit 1, and the
        # control's log path is a folder, so its log write really fails.
        candidate = self.root / "candidate-fx"
        candidate.write_text("#!/bin/sh\nexit 1\n")
        candidate.chmod(0o755)
        control = self.root / "control-fx"
        control.write_text("#!/bin/sh\nexit 1\n")
        control.chmod(0o755)
        output = self.root / "behavior"
        (output / "control-check" / "logs" / "broken.json").mkdir(parents=True)

        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(CorpusRunError) as caught:
            run_behavior_corpus(
                self.make_corpus(self.make_scenario("broken")), candidate, output, control_binary=control
            )

        self.assertIn("behavior corpus scenario failed: broken: command failed with exit code 1", str(caught.exception))
        check = caught.exception.control_check
        self.assertEqual(("failed", CONTROL_FAILED), (check.status, check.verdict))
        self.assertIn("its log could not be written", check.error)

    def test_a_cancel_while_checking_the_control_binary_is_cancelled(self) -> None:
        real = corpus_module.checked_is_file

        def cancelled_on_the_control(path):
            if pathlib.Path(path).name == "control-fx":
                raise PipelineCancelled("pipeline cancelled by SIGINT")
            return real(path)

        with mock.patch.object(corpus_module, "checked_is_file", cancelled_on_the_control):
            outcome, runs = self.control_run((self.make_scenario("broken"),), lambda _binary, _scenario: True)

        self.assertEqual("behavior corpus scenario failed: broken: broken failed on candidate", str(outcome))
        self.assertEqual([("candidate", "broken", 5)], runs)
        self.assertEqual(("cancelled", "control check cancelled"), (outcome.control_check.status, outcome.control_check.verdict))

    def test_a_passing_corpus_never_runs_the_control(self) -> None:
        outcome, runs = self.control_run((self.make_scenario("fine"),), lambda _binary, _scenario: False)

        self.assertEqual(1, outcome.passed)
        self.assertEqual([("candidate", "fine", 5)], runs)

    def test_cancelled_tmux_scenario_is_never_retried_into_a_pass(self) -> None:
        scenario = dataclasses_replace_test_file(self.make_scenario("flaky-ui", requires_tmux=True), "flaky-ui.test.ts")
        attempts = 0

        def fails_on(binary: str, _scenario: str):
            nonlocal attempts
            if binary == "candidate":
                attempts += 1
                if attempts == 1:
                    return PipelineCancelled("pipeline cancelled by SIGTERM")
                return False
            return False

        outcome, runs = self.control_run((scenario,), fails_on)

        self.assertIsInstance(outcome, PipelineCancelled)
        self.assertEqual(1, attempts)
        self.assertEqual([("candidate", "flaky-ui", 5)], runs)


def dataclasses_replace_env(
    scenario: Scenario,
    item: tuple[str, str],
) -> Scenario:
    import dataclasses

    return dataclasses.replace(scenario, env_set=(*scenario.env_set, item))


def dataclasses_replace_allow_keychain(scenario: Scenario) -> Scenario:
    import dataclasses

    return dataclasses.replace(scenario, allow_keychain=True)


def dataclasses_replace_test_file(
    scenario: Scenario,
    test_file: str,
) -> Scenario:
    import dataclasses

    return dataclasses.replace(
        scenario,
        argv=("bun", "test", "--max-concurrency", "1", f"./{test_file}"),
        test_file=test_file,
    )


REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
CORPUS_PATH = REPO_ROOT / "scripts" / "pgso" / "corpus.json"


def default_scenario_timeout_seconds() -> float:
    return json.loads(CORPUS_PATH.read_text(encoding="utf-8"))["defaults"]["timeout_seconds"]


class PgsoBehaviorJobTimeoutTests(unittest.TestCase):
    def test_tui_resume_has_more_than_the_default_timeout(self) -> None:
        # macOS arm64 ran 139 of its 186 tests in the default 1800 s (validate-only release run 46585558237),
        # so the whole file needs about 2400 s in the weekly backstop.
        corpus = load_corpus(CORPUS_PATH, repo_root=REPO_ROOT)
        scenario = next(s for s in corpus.weekly_backstop_scenarios if s.name == "verify-tui-resume")
        self.assertGreater(scenario.timeout_seconds, default_scenario_timeout_seconds())

    def test_each_verify_job_outlasts_the_longest_scenario_and_one_more(self) -> None:
        # The differential job runs every candidate scenario (training differential + verification parity).
        corpus = load_corpus(CORPUS_PATH, repo_root=REPO_ROOT)
        longest = max(s.timeout_seconds for s in corpus.candidate_scenarios)
        needed_minutes = longest / 60
        for workflow in ("pgso-macos-arm64.yml", "pgso-linux-arm64.yml", "pgso-linux-x86_64.yml"):
            with self.subTest(workflow=workflow):
                text = (REPO_ROOT / ".github" / "workflows" / workflow).read_text(encoding="utf-8")
                self.assertGreaterEqual(job_timeout_minutes(text, "differential"), needed_minutes)

    def test_a_comment_is_not_the_jobs_timeout(self) -> None:
        # The job's timeout is not the first `timeout-minutes: ` in the job,
        # which can be in a comment.
        text = (REPO_ROOT / ".github" / "workflows" / "pgso-macos-arm64.yml").read_text(encoding="utf-8")
        real = job_timeout_minutes(text, "differential")
        start, end = workflow_job_span(text, "differential")
        job = text[start:end].replace(f"    timeout-minutes: {real}\n", "    timeout-minutes: 1\n", 1)
        broken = text[:start] + "    # timeout-minutes: 9999\n" + job + text[end:]
        diff_job = workflow_job(broken, "differential")
        self.assertIn("# timeout-minutes: 9999", diff_job)
        self.assertEqual(1, job_timeout_minutes(broken, "differential"))

    def test_a_hash_glued_to_the_digits_is_no_timeout(self) -> None:
        # YAML reads `90#note` as the string "90#note", not 90, and GitHub
        # refuses it as a timeout. YAML also reads Unicode digits as a string,
        # so `\d` must not read them as 90.
        for value in ("90#note", "90\t#note", "90 # note", "\u0669\u0660", "\uff19\uff10"):
            with self.subTest(value=value):
                workflow = f"on: push\njobs:\n  behavior:\n    timeout-minutes: {value}\n"
                if not value.startswith("90") or value == "90#note":
                    with self.assertRaisesRegex(AssertionError, "no timeout-minutes"):
                        job_timeout_minutes(workflow, "behavior")
                else:
                    self.assertEqual(90, job_timeout_minutes(workflow, "behavior"))


class PgsoTmuxCleanupTests(unittest.TestCase):
    def test_a_tmux_that_cannot_start_still_has_its_folder_removed(self) -> None:
        # A tmux that fails with an OSError other than FileNotFoundError, such
        # as EACCES, still has its /tmp/fxp-tmux-* folder removed.
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        servers = tmux_dir / f"tmux-{os.getuid()}"
        servers.mkdir(mode=0o700)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(servers / "default"))
        listener.close()
        with mock.patch.object(corpus.child_process, "run", side_effect=PermissionError(13, "Permission denied")):
            with self.assertRaises(PgsoError) as raised:
                corpus._cleanup_tmux({}, tmux_dir)
        self.assertEqual("cannot run tmux: Permission denied", str(raised.exception))
        self.assertFalse(tmux_dir.exists())

    def tmux_dir_with_a_server(self) -> tuple[pathlib.Path, pathlib.Path]:
        """A new tmux folder with one real socket at tmux-<uid>/default.
        Returns the folder and the socket."""
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        servers = tmux_dir / f"tmux-{os.getuid()}"
        servers.mkdir(mode=0o700)
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(servers / "default"))
        listener.close()
        return tmux_dir, servers / "default"

    def test_a_tmux_folder_that_is_not_there_has_no_servers(self) -> None:
        # A cleanup of a tmux folder that is already gone passes, as on main:
        # rmtree's FileNotFoundError is passed on purpose. Only a folder that
        # is there and cannot be listed is an error (the test below).
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        shutil.rmtree(tmux_dir)
        self.assertEqual([], corpus._tmux_sockets(tmux_dir))
        corpus._cleanup_tmux({}, tmux_dir)
        self.assertFalse(tmux_dir.exists())

    def tmux_dir_with_a_folder_that_goes(self, after_its_check: bool) -> tuple[pathlib.Path, pathlib.Path, contextlib.AbstractContextManager]:
        """A tmux folder with one server, and a tmux-gone folder that is
        removed when it is first checked, by is_dir() or lstat(): before the
        answer, or after it, so it is gone at its own listing. Returns the
        folder, the server's socket, and the patch that removes tmux-gone."""
        tmux_dir, default = self.tmux_dir_with_a_server()
        gone = tmux_dir / "tmux-gone"
        gone.mkdir(mode=0o700)

        def removing(real):
            def check(path, *args, **kwargs):
                if path == gone and not after_its_check:
                    shutil.rmtree(gone, ignore_errors=True)
                found = real(path, *args, **kwargs)
                if path == gone and after_its_check:
                    shutil.rmtree(gone, ignore_errors=True)
                return found

            return check

        patches = contextlib.ExitStack()
        for method in ("is_dir", "lstat"):
            patches.enter_context(mock.patch.object(pathlib.Path, method, removing(getattr(pathlib.Path, method))))
        return tmux_dir, default, patches

    def test_a_tmux_folder_that_is_gone_after_the_listing_is_skipped(self) -> None:
        from scripts.pgso import corpus

        tmux_dir, default, patch = self.tmux_dir_with_a_folder_that_goes(after_its_check=False)
        with patch:
            self.assertEqual([default], corpus._tmux_sockets(tmux_dir))
        tmux_dir, _default, patch = self.tmux_dir_with_a_folder_that_goes(after_its_check=False)
        with patch, mock.patch.object(corpus.child_process, "run") as run:
            corpus._cleanup_tmux({}, tmux_dir)
        self.assertEqual(1, run.call_count)
        self.assertFalse(tmux_dir.exists())

    def test_a_tmux_folder_that_is_gone_at_its_own_listing_is_skipped(self) -> None:
        # The folder passed its is_dir() check and was gone when it was
        # listed. On main this raised a raw FileNotFoundError.
        from scripts.pgso import corpus

        tmux_dir, default, patch = self.tmux_dir_with_a_folder_that_goes(after_its_check=True)
        with patch:
            self.assertEqual([default], corpus._tmux_sockets(tmux_dir))

    def test_a_link_to_a_target_that_cannot_be_read_is_skipped(self) -> None:
        # is_symlink() is asked before is_dir() and is_socket(), which follow a
        # link: on Python 3.12 and 3.13 a link to a target that cannot be
        # checked fails them.
        from scripts.pgso import corpus
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        tmux_dir, default = self.tmux_dir_with_a_server()
        locked = pathlib.Path(tempfile.mkdtemp(prefix="fxp-locked-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, locked, True)
        (locked / "folder").mkdir()
        (locked / "socket").write_text("x", encoding="utf-8")
        links = {tmux_dir / "tmux-linked", default.parent / "linked"}
        (tmux_dir / "tmux-linked").symlink_to(locked / "folder", target_is_directory=True)
        (default.parent / "linked").symlink_to(locked / "socket")
        real_stat = os.stat

        def stat(path, *args, follow_symlinks=True, **kwargs):
            if follow_symlinks and isinstance(path, (str, os.PathLike)) and pathlib.Path(path) in links:
                raise PermissionError(13, "Permission denied", os.fspath(path))
            return real_stat(path, *args, follow_symlinks=follow_symlinks, **kwargs)

        with self.subTest(case="a target that cannot be checked"), mock.patch.object(os, "stat", stat):
            self.assertEqual([default], corpus._tmux_sockets(tmux_dir))
        locked.chmod(0)
        self.addCleanup(locked.chmod, 0o700)
        if mode_holds(lambda: os.stat(locked / "folder")):
            with self.subTest(case="a target in a real mode 000 folder"):
                self.assertEqual([default], corpus._tmux_sockets(tmux_dir))

    @staticmethod
    def unsearchable_entry(target: pathlib.Path):
        """What Python 3.14 shows for `target` in a folder that can be read
        but not searched: lstat() raises PermissionError, and is_symlink(),
        is_dir() and is_socket() say False."""
        real_lstat = pathlib.Path.lstat

        def lstat(path, *args, **kwargs):
            if path == target:
                raise PermissionError(13, "Permission denied", str(path))
            return real_lstat(path, *args, **kwargs)

        def false(real):
            return lambda path, *args, **kwargs: False if path == target else real(path, *args, **kwargs)

        patches = contextlib.ExitStack()
        patches.enter_context(mock.patch.object(pathlib.Path, "lstat", lstat))
        for method in ("is_symlink", "is_dir", "is_socket"):
            patches.enter_context(mock.patch.object(pathlib.Path, method, false(getattr(pathlib.Path, method))))
        return patches

    def test_a_tmux_folder_that_cannot_be_searched_is_named(self) -> None:
        # With tmux_dir or tmux-<uid> at mode 0400, the names are listed, but on
        # Python 3.14 every Path predicate says False, which must not pass as
        # no server found.
        from scripts.pgso import corpus
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        tmux_dir, default = self.tmux_dir_with_a_server()
        servers = default.parent
        outer = f"could not read tmux directory: {tmux_dir}: {servers}: Permission denied"
        inner = f"could not read tmux directory: {tmux_dir}: {default}: Permission denied"
        for folder, target, message in ((tmux_dir, servers, outer), (servers, default, inner)):
            with self.subTest(folder=folder.name, case="3.14"):
                with self.unsearchable_entry(target), self.assertRaises(PgsoError) as raised:
                    corpus._tmux_sockets(tmux_dir)
                self.assertEqual(message, str(raised.exception))
            folder.chmod(0o400)
            try:
                if mode_holds(lambda: os.lstat(target)):
                    with self.subTest(folder=folder.name, case="a real mode 0400 folder"):
                        with self.assertRaises(PgsoError) as raised:
                            corpus._tmux_sockets(tmux_dir)
                        self.assertEqual(message, str(raised.exception))
            finally:
                folder.chmod(0o700)
        self.assertEqual([default], corpus._tmux_sockets(tmux_dir))

    def test_a_tmux_folder_that_cannot_be_removed_after_a_read_error_is_noted(self) -> None:
        # The first error stays the one raised, and the folder that rmtree
        # left is noted on it, not dropped.
        from scripts.pgso import corpus
        from scripts.pgso.tests.test_unreadable_paths import mode_holds, refused_chmod

        tmux_dir, default = self.tmux_dir_with_a_server()
        message = f"could not read tmux directory: {tmux_dir}: {default}: Permission denied"
        left = [f"the tmux directory {tmux_dir} could not be removed"]
        refused = mock.patch.object(corpus.shutil, "rmtree", side_effect=PermissionError(13, "Permission denied", str(tmux_dir)))
        with self.subTest(case="3.14"):
            with self.unsearchable_entry(default), refused, self.assertRaises(PgsoError) as raised:
                corpus._cleanup_tmux({}, tmux_dir)
            self.assertEqual(message, str(raised.exception))
            self.assertEqual(left, raised.exception.__notes__)
        default.parent.chmod(0o400)
        try:
            if mode_holds(lambda: os.lstat(default)):
                # Its mode cannot be given back either (`_restore_owner_access`).
                with self.subTest(case="a real mode 0400 tmux-<uid> whose mode cannot be changed"):
                    with refused_chmod(default.parent), self.assertRaises(PgsoError) as raised:
                        corpus._cleanup_tmux({}, tmux_dir)
                    self.assertEqual(message, str(raised.exception))
                    self.assertEqual(left, raised.exception.__notes__)
                    self.assertTrue(tmux_dir.exists())
        finally:
            default.parent.chmod(0o700)

    # A server under a folder that a test locked is stopped, and so is a
    # server whose socket is in a folder whose name does not start with
    # tmux-; otherwise rmtree removes its socket.

    def test_owner_access_comes_back_to_each_real_folder_and_never_through_a_link(self) -> None:
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        outside = pathlib.Path(tempfile.mkdtemp(prefix="fxp-out-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, outside, True)
        self.addCleanup(outside.chmod, 0o700)
        modes = {"tmux-1": 0o400, "zero": 0o000, "search": 0o100, "zero/inner": 0o000, "other": 0o750}
        for name in modes:
            (tmux_dir / name).mkdir()
        (tmux_dir / "file").write_text("x", encoding="utf-8")
        (tmux_dir / "link").symlink_to(outside, target_is_directory=True)
        for name, mode in sorted(modes.items(), key=lambda item: -len(item[0])):
            (tmux_dir / name).chmod(mode)
        (tmux_dir / "file").chmod(0o400)
        outside.chmod(0o500)
        tmux_dir.chmod(0o500)
        corpus._restore_owner_access(tmux_dir)
        for name, mode in {"": 0o500, **modes}.items():
            with self.subTest(folder=name or "tmux_dir"):
                self.assertEqual(mode | 0o700, stat.S_IMODE((tmux_dir / name).lstat().st_mode))
        self.assertEqual(0o400, stat.S_IMODE((tmux_dir / "file").lstat().st_mode))
        self.assertEqual(0o500, stat.S_IMODE(outside.stat().st_mode))

    def test_every_real_socket_under_the_tmux_folder_is_listed(self) -> None:
        from scripts.pgso import corpus

        tmux_dir, default = self.tmux_dir_with_a_server()
        sockets = [default, tmux_dir / "other" / "server", tmux_dir / "direct"]
        (tmux_dir / "other").mkdir()
        (tmux_dir / "other" / "nested").mkdir()
        for path in (*sockets[1:], tmux_dir / "other" / "nested" / "deeper"):
            listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            listener.bind(str(path))
            listener.close()
        (tmux_dir / "other" / "file").write_text("x", encoding="utf-8")
        self.assertEqual(sorted(sockets), corpus._tmux_sockets(tmux_dir))

    @staticmethod
    def own_tmux(socket_path: pathlib.Path, *arguments: str) -> subprocess.CompletedProcess:
        """tmux on the server of `socket_path` only, never the default one or
        the one TMUX names."""
        environment = {key: value for key, value in os.environ.items() if key not in ("TMUX", "TMUX_PANE", "TMUX_TMPDIR")}
        return subprocess.run(
            ["tmux", "-S", str(socket_path), "-f", "/dev/null", *arguments],
            env=environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15,
        )

    @staticmethod
    def alive(pid: int) -> bool:
        """Whether `pid` still runs. A zombie does not: under a subreaper,
        such as a container's init or a tool that runs this test, a stopped
        tmux server stays a zombie until the test command ends, and
        os.kill(pid, 0) still succeeds for it.
        The rule is scripts/tests/process_state.py's."""
        return process_state.running(pid)

    @staticmethod
    def is_zombie(pid: int) -> bool:
        """Whether `pid` has exited and waits to be reaped."""
        return PgsoTmuxCleanupTests.process_state(pid) == "Z"

    @staticmethod
    def process_state(pid: int) -> str | None:
        """The state letter of `pid`, or None when it is gone
        (scripts/tests/process_state.py)."""
        return process_state.process_state(pid)

    def stop_own_server(self, socket_path: pathlib.Path, pid: int) -> None:
        """Stops this test's own server if the cleanup left it, by its own
        socket. Its folder gets its mode back, and a socket that rmtree
        removed is made again by the server itself (SIGUSR1 to this test's
        own server)."""
        import time

        if not self.alive(pid):
            return
        # Only this test's own folders: for a socket directly in tmux_dir,
        # the parent's parent is /tmp itself.
        tmux_dir = next(folder for folder in socket_path.parents if folder.name.startswith("fxp-tmux-"))
        for folder in (socket_path.parent.parent, socket_path.parent):
            if (folder == tmux_dir or tmux_dir in folder.parents) and folder.exists():
                folder.chmod(0o700)
        if not socket_path.exists():
            socket_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            try:
                os.kill(pid, signal.SIGUSR1)
            except ProcessLookupError:
                return  # it ended on its own after the check above
            deadline = time.monotonic() + 3
            while not socket_path.exists() and time.monotonic() < deadline:
                time.sleep(0.05)
        self.own_tmux(socket_path, "kill-server")

    def test_stopping_an_own_server_that_ends_before_its_signal_stops_nothing(self) -> None:
        # The server can end between the check
        # that it runs and the SIGUSR1 that makes its socket again. Then the
        # signal raises ProcessLookupError, the helper returns at once, and
        # no kill-server runs on the socket that is not there.
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        socket_path = tmux_dir / "gone" / "server"
        pid = 999_999
        signals: list[tuple[int, int]] = []

        def kill(target: int, signum: int) -> None:
            signals.append((target, signum))
            raise ProcessLookupError(3, "No such process")

        with mock.patch.object(self, "alive", return_value=True), mock.patch.object(os, "kill", kill), mock.patch.object(self, "own_tmux") as own_tmux:
            self.stop_own_server(socket_path, pid)
        self.assertEqual([(pid, signal.SIGUSR1)], signals)
        own_tmux.assert_not_called()
        self.assertFalse(socket_path.exists())

    # When one folder cannot be listed, the cleanup still stops the servers
    # it finds in the other folders.

    @staticmethod
    def unlistable_entries(folder: pathlib.Path):
        """corpus._entries cannot list `folder`, as for one that stays at
        mode 000 after _restore_owner_access."""
        from scripts.pgso import corpus

        real_entries = corpus._entries

        def entries(path):
            if path == folder:
                raise PermissionError(13, "Permission denied", str(path))
            return real_entries(path)

        return mock.patch.object(corpus, "_entries", entries)

    def test_the_servers_found_are_stopped_when_one_folder_cannot_be_listed(self) -> None:
        from scripts.pgso import corpus

        log = pathlib.Path(tempfile.mkdtemp(prefix="fxp-log-", dir="/tmp")) / "tmux-calls"
        self.addCleanup(shutil.rmtree, log.parent, True)
        fake_bin = log.parent / "bin"
        fake_bin.mkdir()
        (fake_bin / "tmux").write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$PGSO_TMUX_LOG\"\n")
        (fake_bin / "tmux").chmod(0o755)
        environment = {"PATH": f"{fake_bin}{os.pathsep}{os.environ.get('PATH', '')}", "PGSO_TMUX_LOG": str(log)}
        for case in ("the folder is removed", "the folder cannot be removed"):
            with self.subTest(case=case):
                log.unlink(missing_ok=True)
                tmux_dir, default = self.tmux_dir_with_a_server()
                locked = tmux_dir / "locked"
                locked.mkdir()
                message = f"could not read tmux directory: {tmux_dir}: {locked}: Permission denied"
                patches = contextlib.ExitStack()
                patches.enter_context(self.unlistable_entries(locked))
                notes = []
                if case == "the folder cannot be removed":
                    patches.enter_context(mock.patch.object(corpus.shutil, "rmtree", side_effect=PermissionError(13, "Permission denied", str(locked))))
                    notes = [f"the tmux directory {tmux_dir} could not be removed"]
                with patches, self.assertRaises(PgsoError) as raised:
                    corpus._cleanup_tmux(environment, tmux_dir)
                self.assertEqual(message, str(raised.exception))
                self.assertEqual(notes, getattr(raised.exception, "__notes__", []))
                self.assertEqual([f"-S {default} kill-server"], log.read_text().splitlines())

    @unittest.skipUnless(shutil.which("tmux"), "needs tmux")
    def test_a_real_server_found_is_stopped_when_another_folder_stays_locked(self) -> None:
        import time

        from scripts.pgso import corpus
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        servers: dict[str, tuple[pathlib.Path, int]] = {}
        for name in ("open", "locked"):
            (tmux_dir / name).mkdir(mode=0o700)
            socket_path = tmux_dir / name / "server"
            started = self.own_tmux(socket_path, "new-session", "-d", "-s", "partial-test")
            self.assertEqual(0, started.returncode, started.stderr)
            servers[name] = (socket_path, int(self.own_tmux(socket_path, "display-message", "-p", "#{pid}").stdout))
            self.addCleanup(self.stop_own_server, *servers[name])
        locked = tmux_dir / "locked"
        # macOS: mode 000 and the user immutable flag, so the cleanup cannot
        # give the mode back. Elsewhere, or for a user that reads any file,
        # the listing of that folder is made to fail.
        really_locked = False
        if hasattr(os, "chflags") and hasattr(stat, "UF_IMMUTABLE"):
            locked.chmod(0)
            os.chflags(locked, stat.UF_IMMUTABLE)

            def unlock() -> None:
                os.chflags(locked, 0)
                locked.chmod(0o700)

            self.addCleanup(unlock)
            really_locked = mode_holds(lambda: os.listdir(locked))
        if not really_locked:
            patch = self.unlistable_entries(locked)
            patch.start()
            self.addCleanup(patch.stop)
        environment = {key: value for key, value in os.environ.items() if key not in ("TMUX", "TMUX_PANE")}
        with self.assertRaises(PgsoError) as raised:
            corpus._cleanup_tmux({**environment, "TMUX_TMPDIR": str(tmux_dir)}, tmux_dir)
        self.assertEqual(f"could not read tmux directory: {tmux_dir}: {locked}: Permission denied", str(raised.exception))
        if really_locked:
            self.assertEqual([f"the tmux directory {tmux_dir} could not be removed"], raised.exception.__notes__)
        deadline = time.monotonic() + 5
        while self.alive(servers["open"][1]) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(self.alive(servers["open"][1]))
        self.assertTrue(self.alive(servers["locked"][1]))

    def test_an_exited_process_that_is_not_reaped_is_not_alive(self) -> None:
        # alive() must not take a zombie for a running server, or the cleanup
        # test fails under a Linux subreaper.
        import time

        child = subprocess.Popen(["true"])
        try:
            deadline = time.monotonic() + 10
            while not self.is_zombie(child.pid) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(self.is_zombie(child.pid), "the child did not become a zombie")
            self.assertFalse(self.alive(child.pid))
        finally:
            child.wait()
        self.assertTrue(self.alive(os.getpid()))

    def test_a_process_reaped_after_the_signal_check_is_not_alive(self) -> None:
        # The process can be reaped between
        # os.kill(pid, 0) and the state read. Then the state cannot be read,
        # the second signal check finds no process, and
        # the process is gone, not running.
        child = subprocess.Popen(["true"])
        child.wait()
        real_kill = os.kill
        checks: list[int] = []

        def first_check_passes(pid: int, signum: int) -> None:
            checks.append(pid)
            if len(checks) > 1:
                real_kill(pid, signum)

        self.assertIsNone(self.process_state(child.pid))
        with mock.patch.object(os, "kill", first_check_passes):
            self.assertFalse(self.alive(child.pid))
        self.assertEqual([child.pid, child.pid], checks)
        self.assertNotIn(self.process_state(os.getpid()), (None, "Z"))
        self.assertTrue(self.alive(os.getpid()))

    def test_stopping_an_own_server_never_changes_a_folder_outside_the_tmux_folder(self) -> None:
        # For a socket directly in tmux_dir, the parent's parent is /tmp, and
        # the helper must not change its mode.
        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        socket_path = tmux_dir / "server"
        socket_path.write_text("", encoding="utf-8")
        changed: list[pathlib.Path] = []
        real_chmod = pathlib.Path.chmod

        def chmod(path, mode, *args, **kwargs):
            changed.append(pathlib.Path(path))
            if pathlib.Path(path) == tmux_dir:
                return real_chmod(path, mode, *args, **kwargs)
            return None

        with mock.patch.object(pathlib.Path, "chmod", chmod), mock.patch.object(self, "own_tmux"):
            self.stop_own_server(socket_path, os.getpid())
        self.assertNotIn(tmux_dir.parent, changed)
        self.assertEqual([tmux_dir], changed)

    @unittest.skipUnless(shutil.which("tmux"), "needs tmux")
    def test_the_cleanup_stops_servers_under_locked_and_other_folders(self) -> None:
        import time

        from scripts.pgso import corpus

        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        folders = {f"tmux-{os.getuid()}": 0o400, "zero": 0o000, "search": 0o100, "other": 0o700, "locked-other": 0o400}
        servers: dict[str, tuple[pathlib.Path, int]] = {}
        for name in folders:
            (tmux_dir / name).mkdir(mode=0o700)
            socket_path = tmux_dir / name / ("default" if name.startswith("tmux-") else "server")
            started = self.own_tmux(socket_path, "new-session", "-d", "-s", "cleanup-test")
            self.assertEqual(0, started.returncode, started.stderr)
            pid = int(self.own_tmux(socket_path, "display-message", "-p", "#{pid}").stdout)
            servers[name] = (socket_path, pid)
            self.addCleanup(self.stop_own_server, socket_path, pid)
        for name, mode in folders.items():
            (tmux_dir / name).chmod(mode)
        environment = {key: value for key, value in os.environ.items() if key not in ("TMUX", "TMUX_PANE")}
        corpus._cleanup_tmux({**environment, "TMUX_TMPDIR": str(tmux_dir)}, tmux_dir)
        self.assertFalse(tmux_dir.exists())
        deadline = time.monotonic() + 5
        while any(self.alive(pid) for _path, pid in servers.values()) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual([], [name for name, (_path, pid) in servers.items() if self.alive(pid)])

    def test_a_tmux_folder_that_cannot_be_listed_is_named(self) -> None:
        # Path.glob gives nothing for a tmux folder it cannot list, so the
        # cleanup cannot rely on it to find the servers there.
        from scripts.pgso import corpus
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        tmux_dir, default = self.tmux_dir_with_a_server()
        real_scandir, real_listdir = os.scandir, os.listdir

        def refused(real, target):
            def fake(path=".", *args, **kwargs):
                if isinstance(path, (str, os.PathLike)) and pathlib.Path(path) == target:
                    raise PermissionError(13, "Permission denied", os.fspath(path))
                return real(path, *args, **kwargs)

            return fake

        def unlistable(target):
            patches = contextlib.ExitStack()
            patches.enter_context(mock.patch.object(os, "scandir", refused(real_scandir, target)))
            patches.enter_context(mock.patch.object(os, "listdir", refused(real_listdir, target)))
            return patches

        top = f"could not read tmux directory: {tmux_dir}: Permission denied"
        inner = f"could not read tmux directory: {tmux_dir}: {default.parent}: Permission denied"
        for target, message in ((tmux_dir, top), (default.parent, inner)):
            with self.subTest(folder=target.name):
                with unlistable(target), self.assertRaises(PgsoError) as raised:
                    corpus._tmux_sockets(tmux_dir)
                self.assertEqual(message, str(raised.exception))
        default.parent.chmod(0)
        try:
            if mode_holds(lambda: os.listdir(default.parent)):
                with self.subTest(case="a real mode 000 folder"):
                    with self.assertRaises(PgsoError) as raised:
                        corpus._tmux_sockets(tmux_dir)
                    self.assertEqual(inner, str(raised.exception))
        finally:
            default.parent.chmod(0o700)
        tmux_dir.chmod(0)
        try:
            if mode_holds(lambda: os.listdir(tmux_dir)):
                with self.subTest(case="a real mode 000 tmux folder"):
                    with self.assertRaises(PgsoError) as raised:
                        corpus._tmux_sockets(tmux_dir)
                    self.assertEqual(top, str(raised.exception))
        finally:
            tmux_dir.chmod(0o700)
        with unlistable(tmux_dir), self.assertRaises(PgsoError) as raised:
            corpus._cleanup_tmux({}, tmux_dir)
        self.assertEqual(top, str(raised.exception))
        self.assertFalse(tmux_dir.exists())

    @unittest.skipUnless(shutil.which("tmux"), "needs tmux")
    def test_a_linked_default_socket_never_stops_the_server_it_leads_to(self) -> None:
        # With tmux-<uid>/default linked to another server's socket, a bare
        # `tmux kill-server` in the cleanup would stop that server.
        from scripts.pgso import corpus

        tmux_environment = {
            key: value for key, value in os.environ.items() if key not in ("TMUX", "TMUX_PANE", "TMUX_TMPDIR")
        }
        outside = pathlib.Path(tempfile.mkdtemp(prefix="fxp-out-", dir="/tmp"))
        self.addCleanup(shutil.rmtree, outside, True)
        outside_socket = outside / "server"

        def outside_tmux(*arguments: str) -> int:
            return subprocess.run(
                ["tmux", "-S", str(outside_socket), "-f", "/dev/null", *arguments],
                env=tmux_environment,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                timeout=15,
            ).returncode

        self.assertEqual(0, outside_tmux("new-session", "-d", "-s", "outside"))
        self.addCleanup(outside_tmux, "kill-server")
        tmux_dir = corpus._new_tmux_dir()
        self.addCleanup(shutil.rmtree, tmux_dir, True)
        servers = tmux_dir / f"tmux-{os.getuid()}"
        servers.mkdir(mode=0o700)
        (servers / "default").symlink_to(outside_socket)

        corpus._cleanup_tmux({**tmux_environment, "TMUX_TMPDIR": str(tmux_dir)}, tmux_dir)

        self.assertFalse(tmux_dir.exists())
        self.assertEqual(0, outside_tmux("has-session", "-t", "outside"))


class PgsoCorpusListErrorTests(unittest.TestCase):
    def test_a_missing_manifest_is_an_escaped_error_not_a_traceback(self) -> None:
        # load_corpus runs inside the error handling, so a missing manifest
        # does not end in a traceback that prints its path raw.
        import contextlib
        import io

        from scripts.pgso import corpus as corpus_module

        with tempfile.TemporaryDirectory() as tmp:
            manifest = pathlib.Path(tmp) / "no\x1b[2Jsuch\u202e.json"
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                self.assertEqual(1, corpus_module.main(["--manifest", str(manifest), "--list"]))
        shown = stderr.getvalue()
        self.assertIn("corpus manifest does not exist: ", shown)
        self.assertIn("no\\x1b[2Jsuch\\u202e.json", shown)
        self.assertNotIn("\x1b", shown)
        self.assertNotIn("\u202e", shown)


    def test_a_manifest_that_is_not_utf_8_is_an_error_not_a_traceback(self) -> None:
        import contextlib
        import io

        from scripts.pgso import corpus as corpus_module

        with tempfile.TemporaryDirectory() as tmp:
            manifest = pathlib.Path(tmp) / "corpus.json"
            manifest.write_bytes(b"\xff\xfe{}")
            with self.assertRaises(PgsoError) as raised:
                corpus_module.load_corpus(manifest)
            self.assertIn("could not read corpus manifest: ", str(raised.exception))
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                self.assertEqual(1, corpus_module.main(["--manifest", str(manifest), "--list"]))
        self.assertIn("could not read corpus manifest: ", stderr.getvalue())
        self.assertNotIn("Traceback", stderr.getvalue())


class PgsoCorpusListOutputTests(unittest.TestCase):
    def test_a_manifest_field_cannot_start_a_workflow_command_in_the_list(self) -> None:
        # CI prints `corpus --list` in its log, so an exclusion's reason goes
        # out escaped: a raw "##[add-mask]" or a line break before "::error::"
        # starts a workflow command.
        from scripts.pgso import corpus as corpus_module

        repo = pathlib.Path(__file__).resolve().parents[3]
        real_load = corpus_module.load_corpus
        with tempfile.TemporaryDirectory() as tmp:
            manifest = pathlib.Path(tmp) / "corpus.json"
            document = json.loads((repo / "scripts/pgso/corpus.json").read_text(encoding="utf-8"))
            document["intentional_exclusions"]["notifications.test.ts"] = "sound ##[add-mask]secret\n::error::forged\tcolumn"
            manifest.write_text(json.dumps(document), encoding="utf-8")
            stdout = io.StringIO()
            with mock.patch.object(corpus_module, "load_corpus", lambda path: real_load(path, repo_root=repo)):
                with contextlib.redirect_stdout(stdout):
                    self.assertEqual(0, corpus_module.main(["--manifest", str(manifest), "--list"]))
        shown = stdout.getvalue()
        self.assertNotIn("##[", shown)
        self.assertFalse([line for line in shown.splitlines() if line.lstrip().startswith("::")], shown)
        line = next(line for line in shown.splitlines() if line.startswith("notifications.test.ts\t"))
        self.assertEqual(["notifications.test.ts", "sound ##\\x5badd-mask]secret\\x0a::error::forged\\x09column"], line.split("\t"))

    def test_a_field_at_the_start_of_the_line_cannot_start_a_workflow_command(self) -> None:
        # An exclusion's E2E file name is the first column, so a file named
        # "::error::x.test.ts" must not start a "::" command.
        from scripts.pgso import corpus as corpus_module

        for name, shown in (
            ("::error::forged.test.ts", "\\x3a:error::forged.test.ts"),
            ("  ::warning::x.test.ts", "  \\x3a:warning::x.test.ts"),
            ("\u00a0::notice::y.test.ts", "\u00a0\\x3a:notice::y.test.ts"),
            ("a::error::z.test.ts", "a::error::z.test.ts"),
            (":one.test.ts", ":one.test.ts"),
        ):
            with self.subTest(name=name):
                self.assertEqual(f"{shown}\tharness only", corpus_module._list_line(name, "harness only"))

    def test_the_real_list_is_unchanged(self) -> None:
        # Fields without control bytes or "##[" print as they did.
        from scripts.pgso import corpus as corpus_module

        repo = pathlib.Path(__file__).resolve().parents[3]
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(0, corpus_module.main(["--manifest", str(repo / "scripts/pgso/corpus.json"), "--list"]))
        corpus = corpus_module.load_corpus(repo / "scripts/pgso/corpus.json")
        expected = [f"training\t{scenario.name}\t{corpus_module._scenario_owner(scenario)}" for scenario in corpus.scenarios]
        expected += [f"verification\t{scenario.name}\t{corpus_module._scenario_owner(scenario)}" for scenario in corpus.verification_scenarios]
        expected += [f"pr-ci-only\t{scenario.name}\t{corpus_module._scenario_owner(scenario)}" for scenario in corpus.pr_ci_only_scenarios]
        expected.append("intentional exclusions:")
        expected += [f"{test_file}\t{reason}" for test_file, reason in corpus.intentional_exclusions]
        self.assertEqual(expected, stdout.getvalue().splitlines())


    def test_workload_harness_enforces_loopback_gateway_and_no_network_guard(self) -> None:
        bun = shutil.which("bun")
        if bun is None:
            self.skipTest("bun is not installed")
        repo = pathlib.Path(__file__).resolve().parents[3]
        probe = (
            'import { startNoNetworkGuard, workloadEnv } from "./scripts/pgso/workloads/lib/harness";\n'
            'const env = workloadEnv("/tmp/fake-home");\n'
            'for (const key of ["FX_GATEWAY_BASE_URL", "FX_GATEWAY_CHAT_URL", "FX_TEST_GATEWAY_CHAT_URL", "FX_TEST_GATEWAY_MODELS_URL"]) {\n'
            '  const val = env[key];\n'
            '  if (!val || !val.startsWith("http://127.0.0.1:")) throw new Error(`missing loopback ${key}: ${val}`);\n'
            '}\n'
            'const guard = startNoNetworkGuard();\n'
            'try {\n'
            '  guard.assertNoAttempts();\n'
            '  const url = new URL(guard.proxyUrl);\n'
            '  await fetch(`http://${url.hostname}:${url.port}/connect-test`, { method: "GET" }).catch(() => {});\n'
            '  let caught = false;\n'
            '  try { guard.assertNoAttempts(); } catch (e) { caught = String(e).includes("non-loopback"); }\n'
            '  if (!caught) throw new Error("expected no-network guard to fail after proxy hit");\n'
            '} finally { guard.stop(); }\n'
        )
        result = subprocess.run([bun, "-e", probe], cwd=repo, capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr or result.stdout)

    def test_tui_first_frame_pty_script_waits_for_exit_after_pty_close(self) -> None:
        # On Linux, closing the slave PTY (during do_exit() / profile flush)
        # makes os.read(master) raise OSError(EIO) before waitpid(WNOHANG) can
        # reap the process. PTY_PICKER_SCRIPT must wait until its deadline
        # instead of immediately killing the exiting process.
        import sys

        repo = pathlib.Path(__file__).resolve().parents[3]
        source = (repo / "scripts/pgso/workloads/tui-first-frame.ts").read_text(encoding="utf-8")
        match = re.search(r"const PTY_PICKER_SCRIPT = `([\s\S]*?)`;", source)
        self.assertIsNotNone(match, "PTY_PICKER_SCRIPT not found in tui-first-frame.ts")
        assert match is not None
        # Decode the JS template-literal double-escaped backslashes (`\\r`, `\\x1b`, `\\x04`).
        pty_script = match.group(1).replace("\\\\", "\\")

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            marker = tmp_path / "exited-cleanly"
            fake_fx = tmp_path / "fake-fx"
            fake_fx.write_text(
                f"""#!{sys.executable}
import os, sys, time, tty
tty.setraw(0)
os.write(1, b"Run /help\\r\\n")
buf = b""
while True:
    ch = os.read(0, 64)
    if not ch:
        break
    buf += ch
    if b"/resume\\r" in buf:
        buf = b""
        os.write(1, b"Benchmark session 01\\r\\n")
    elif b"05" in buf:
        buf = b""
        os.write(1, b"Benchmark session 05\\r\\n")
    elif b"/model\\r" in buf:
        buf = b""
        os.write(1, b"synthetic-pgso/model-picker-catalog-probe\\r\\n")
    elif b"\\x04" in ch:
        os.close(0)
        os.close(1)
        os.close(2)
        time.sleep(0.25)
        with open({str(marker)!r}, "w", encoding="utf-8") as fh:
            fh.write("ok")
        sys.exit(0)
""",
                encoding="utf-8",
            )
            fake_fx.chmod(0o755)
            result = subprocess.run(
                [sys.executable, "-c", pty_script, str(repo), str(fake_fx), str(tmp_path), "synthetic-pgso/model-picker-catalog-probe"],
                cwd=repo,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(0, result.returncode, result.stderr or result.stdout)
            self.assertTrue(marker.exists(), "fake-fx was killed before finishing its post-PTY-close exit")


if __name__ == "__main__":
    unittest.main()
