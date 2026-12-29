"""Tests for PGSO differential checks (corpus, unit-test aggregation, and workflows)."""

from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import sys
import tempfile
import unittest

from scripts.pgso import corpus as pgso_corpus
from scripts.pgso import differential, distributed
from scripts.pgso.model import BuildIdentity, PgsoError
from scripts.tests.workflow_text import WORKFLOWS, workflow_job

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
RELEASE_DRAFT_PATH = REPO_ROOT / ".github" / "release-draft" / "release.yml"


def _make_fake_corpus(root: pathlib.Path) -> pgso_corpus.Corpus:
    scenarios = (
        pgso_corpus.Scenario(
            name="direct-help",
            argv=("{binary}", "help"),
            cwd=".",
            env_set=(("FX_TEST_SKIP_ONBOARDING", "1"),),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file=None,
        ),
        pgso_corpus.Scenario(
            name="direct-status",
            argv=("{binary}", "status", "--json"),
            cwd=".",
            env_set=(("FX_TEST_SKIP_ONBOARDING", "1"),),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file=None,
        ),
    )
    return pgso_corpus.Corpus(
        repo_root=root,
        manifest_path=root / "corpus.json",
        manifest_sha256="a" * 64,
        scenarios=scenarios,
        intentional_exclusions=(),
        verification_scenarios=(),
    )


class DifferentialTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-pgso-diff-test-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def write_exec(self, name: str, body: str) -> pathlib.Path:
        path = self.root / name
        path.write_text(f"#!{sys.executable}\n{body}\n", encoding="utf-8")
        path.chmod(0o755)
        return path

    def test_workload_snapshot_normalization_keeps_semantics_and_strips_ephemeral_tokens(self) -> None:
        snap_a = {
            "workload": "session-resume-compaction",
            "error": None,
            "invocations": [
                {
                    "args": ["ask", "--json", "hello"],
                    "code": 0,
                    "stdout": json.dumps({
                        "session_id": "ses_aaaa1111bbbb2222",
                        "output": "OK from /tmp/fx-pgso-a/workspace on http://127.0.0.1:41234",
                        "ts": 1700000001,
                    }),
                    "stderr": "",
                }
            ],
            "events": [],
            "roots": [
                {
                    "prefix": "session",
                    "root_path": "/tmp/fx-pgso-a",
                    "settings": '{"auto_upgrade":false}\n',
                    "sessions": [
                        {
                            "id": "ses_aaaa1111bbbb2222",
                            "files": {
                                "log.jsonl": '{"kind":"turn","session_id":"ses_aaaa1111bbbb2222","ts":1700000001,"text":"hello"}\n'
                            },
                        }
                    ],
                    "workspace_files": {"out.txt": {"size": 3, "sha256": "x", "text": "OK\n"}},
                }
            ],
        }
        snap_b = {
            "workload": "session-resume-compaction",
            "error": None,
            "invocations": [
                {
                    "args": ["ask", "--json", "hello"],
                    "code": 0,
                    "stdout": json.dumps({
                        "session_id": "ses_cccc3333dddd4444",
                        "output": "OK from /tmp/fx-pgso-b/workspace on http://127.0.0.1:59876",
                        "ts": 1700000999,
                    }),
                    "stderr": "",
                }
            ],
            "events": [],
            "roots": [
                {
                    "prefix": "session",
                    "root_path": "/tmp/fx-pgso-b",
                    "settings": '{"auto_upgrade":false}\n',
                    "sessions": [
                        {
                            "id": "ses_cccc3333dddd4444",
                            "files": {
                                "log.jsonl": '{"kind":"turn","session_id":"ses_cccc3333dddd4444","ts":1700000999,"text":"hello"}\n'
                            },
                        }
                    ],
                    "workspace_files": {"out.txt": {"size": 3, "sha256": "x", "text": "OK\n"}},
                }
            ],
        }
        norm_a = differential.normalize_workload_snapshot(snap_a)
        norm_b = differential.normalize_workload_snapshot(snap_b)
        self.assertEqual([], differential.diff_values(norm_a, norm_b))

        # Mutate one saved session record text -> caught immediately.
        snap_b["roots"][0]["sessions"][0]["files"]["log.jsonl"] = (
            '{"kind":"turn","session_id":"ses_cccc3333dddd4444","ts":1700000999,"text":"corrupted"}\n'
        )
        mismatches = differential.diff_values(norm_a, differential.normalize_workload_snapshot(snap_b))
        self.assertEqual(1, len(mismatches))
        self.assertIn("sessions[0].files.log.jsonl[0].text", mismatches[0].path)

    def test_workload_snapshot_normalizes_root_paths_in_json_object_keys(self) -> None:
        def snap(root: str, model: str) -> dict[str, object]:
            return {
                "workload": "tui-first-frame",
                "error": None,
                "invocations": [],
                "events": [],
                "roots": [
                    {
                        "prefix": "tui-first-frame-pop",
                        "root_path": root,
                        "settings": json.dumps({
                            "auto_upgrade": False,
                            "workspaces": {
                                f"{root}/workspace": {"effort": "medium", "model": model},
                            },
                        }) + "\n",
                        "sessions": [],
                        "workspace_files": {},
                    }
                ],
            }

        norm_a = differential.normalize_workload_snapshot(snap("/tmp/fx-pgso-tui-first-frame-pop-Aa11Bb", "openai/gpt-5.4"))
        norm_b = differential.normalize_workload_snapshot(snap("/tmp/fx-pgso-tui-first-frame-pop-Zz99Yy", "openai/gpt-5.4"))
        self.assertEqual([], differential.diff_values(norm_a, norm_b))
        self.assertIn("<ROOT_0>/workspace", norm_a["roots"][0]["settings"]["json"]["workspaces"])

        # Real differences under the normalized workspace key must still fail.
        norm_diff = differential.normalize_workload_snapshot(snap("/tmp/fx-pgso-tui-first-frame-pop-Zz99Yy", "openai/gpt-5.3"))
        mismatches = differential.diff_values(norm_a, norm_diff)
        self.assertEqual(1, len(mismatches))
        self.assertIn("<ROOT_0>/workspace.model", mismatches[0].path)

    def test_corpus_differential_passes_when_control_and_candidate_match(self) -> None:
        corpus = _make_fake_corpus(self.root)
        body = (
            "import json, os, sys\n"
            "if sys.argv[1] == 'help':\n"
            "    print('Usage: fx [command]')\n"
            "else:\n"
            "    print(json.dumps({'ok': True, 'home': os.environ['HOME'], 'ts': 123}))\n"
        )
        ctrl = self.write_exec("ctrl", body)
        cand = self.write_exec("cand", body)
        res = differential.run_differential_corpus(corpus, ctrl, cand, self.root / "out")
        self.assertEqual("passed", res.status)
        self.assertEqual(2, res.passed)
        self.assertEqual(0, res.failed)
        self.assertTrue((self.root / "out" / "diff" / "direct-help.json").is_file())
        self.assertTrue((self.root / "out" / "diff" / "direct-status.json").is_file())

    def test_corpus_differential_catches_silent_output_exit_code_and_saved_file_mismatches(self) -> None:
        corpus = _make_fake_corpus(self.root)
        ctrl = self.write_exec(
            "ctrl",
            "import json, sys\n"
            "if sys.argv[1] == 'help':\n"
            "    print('Usage: fx [command]\\nvalue=11')\n"
            "else:\n"
            "    print(json.dumps({'ok': True}))\n",
        )
        cand = self.write_exec(
            "cand",
            "import json, sys\n"
            "if sys.argv[1] == 'help':\n"
            "    print('Usage: fx [command]\\nvalue=99')\n"
            "else:\n"
            "    print(json.dumps({'ok': False}))\n"
            "    sys.exit(2)\n",
        )
        summary_file = self.root / "step-summary.md"
        old = os.environ.get("GITHUB_STEP_SUMMARY")
        os.environ["GITHUB_STEP_SUMMARY"] = str(summary_file)
        try:
            with self.assertRaisesRegex(PgsoError, "differential check failed on 2/2"):
                differential.run_differential_corpus(corpus, ctrl, cand, self.root / "out-fail")
        finally:
            if old is None:
                os.environ.pop("GITHUB_STEP_SUMMARY", None)
            else:
                os.environ["GITHUB_STEP_SUMMARY"] = old

        help_doc = json.loads((self.root / "out-fail" / "diff" / "direct-help.json").read_text(encoding="utf-8"))
        self.assertEqual("failed", help_doc["status"])
        self.assertEqual("$.stdout", help_doc["mismatches"][0]["path"])
        self.assertIn("-value=11", help_doc["mismatches"][0]["diff"])
        self.assertIn("+value=99", help_doc["mismatches"][0]["diff"])
        status_doc = json.loads((self.root / "out-fail" / "diff" / "direct-status.json").read_text(encoding="utf-8"))
        self.assertTrue(any(m["path"] == "$.exit_code" for m in status_doc["mismatches"]))
        self.assertIn("direct-help", summary_file.read_text(encoding="utf-8"))

    def test_aggregate_differential_and_unit_tests_validation(self) -> None:
        identity = BuildIdentity(
            source_sha="1" * 40,
            target="aarch64-macos",
            host_arch="arm64",
            zig_version="0.17.1",
            llvm_version="22.1.8",
            bitcode_sha256="2" * 64,
            corpus_sha256="3" * 64,
            update_channel="stable",
            generation_flags=(),
        )
        good_diff = {
            "schema_version": 1,
            "status": "passed",
            "phase": "differential",
            "identity": dataclasses.asdict(identity),
            "control_sha256": "4" * 64,
            "artifact_sha256": "5" * 64,
            "passed": 2,
            "failed": 0,
            "results": [
                {"name": "direct-help", "status": "passed", "mismatches": 0},
                {"name": "direct-status", "status": "passed", "mismatches": 0},
            ],
        }
        agg = distributed.aggregate_differential_manifest(
            [good_diff],
            expected_names=("direct-help", "direct-status"),
            expected_identity=identity,
            expected_control_sha256="4" * 64,
            expected_artifact_sha256="5" * 64,
        )
        self.assertEqual("passed", agg["status"])

        with self.assertRaisesRegex(PgsoError, "candidate SHA-256 mismatch"):
            distributed.aggregate_differential_manifest(
                [{**good_diff, "artifact_sha256": "9" * 64}],
                expected_names=("direct-help", "direct-status"),
                expected_identity=identity,
                expected_control_sha256="4" * 64,
                expected_artifact_sha256="5" * 64,
            )

        unit_id = {
            "source_sha": "1" * 40,
            "target": "aarch64-macos",
            "host_arch": "arm64",
            "zig_version": "0.17.1",
            "llvm_version": "22.1.8",
            "update_channel": "stable",
        }
        unit_docs = [
            {
                "schema_version": 1,
                "phase": "unit_tests",
                "target": "aarch64-macos",
                "identity": unit_id,
                "shard": f"{i}/7",
                "status": "passed",
                "passed": 100,
                "skipped": 0,
                "failed": 0,
                "mismatches": 0,
            }
            for i in range(1, 8)
        ]
        u_agg = distributed.aggregate_unit_test_shards(
            unit_docs, expected_target="aarch64-macos", expected_identity=identity
        )
        self.assertEqual(700, u_agg["passed"])
        with self.assertRaisesRegex(PgsoError, "missing unit-tests shards"):
            distributed.aggregate_unit_test_shards(
                unit_docs[:6], expected_target="aarch64-macos", expected_identity=identity
            )
        # Reject 1/1 shard count spoof, missing mismatches, and mismatched source_sha.
        with self.assertRaisesRegex(PgsoError, "count 1 != expected 7"):
            distributed.aggregate_unit_test_shards(
                [{**unit_docs[0], "shard": "1/1"}], expected_target="aarch64-macos", expected_identity=identity
            )
        with self.assertRaisesRegex(PgsoError, "missing or nonzero integer mismatches"):
            doc_no_mm = dict(unit_docs[0])
            doc_no_mm.pop("mismatches")
            distributed.aggregate_unit_test_shards(
                [doc_no_mm, *unit_docs[1:]], expected_target="aarch64-macos", expected_identity=identity
            )
        with self.assertRaisesRegex(PgsoError, "identity.source_sha"):
            distributed.aggregate_unit_test_shards(
                [{**unit_docs[0], "identity": {**unit_id, "source_sha": "9" * 40}}, *unit_docs[1:]],
                expected_target="aarch64-macos",
                expected_identity=identity,
            )

    def test_same_mtime_sessions_canonicalize_and_direct_home_hashes_binary_and_rejects_unreadable(self) -> None:
        # Two sessions in reversed filesystem order with different random UUIDs normalize identically.
        s_alpha = {
            "id": "aaaa1111-1111-4111-8111-111111111111",
            "files": {"log.jsonl": '{"session_id":"aaaa1111-1111-4111-8111-111111111111","text":"alpha"}\n'},
        }
        s_beta = {
            "id": "bbbb2222-2222-4222-8222-222222222222",
            "files": {"log.jsonl": '{"session_id":"bbbb2222-2222-4222-8222-222222222222","text":"beta"}\n'},
        }
        s_alpha_b = {
            "id": "cccc3333-3333-4333-8333-333333333333",
            "files": {"log.jsonl": '{"session_id":"cccc3333-3333-4333-8333-333333333333","text":"alpha"}\n'},
        }
        s_beta_b = {
            "id": "dddd4444-4444-4444-8444-444444444444",
            "files": {"log.jsonl": '{"session_id":"dddd4444-4444-4444-8444-444444444444","text":"beta"}\n'},
        }
        norm_a = differential.normalize_workload_snapshot(
            {"workload": "w", "roots": [{"prefix": "r", "root_path": "/tmp/a", "sessions": [s_alpha, s_beta]}]}
        )
        norm_b = differential.normalize_workload_snapshot(
            {"workload": "w", "roots": [{"prefix": "r", "root_path": "/tmp/b", "sessions": [s_beta_b, s_alpha_b]}]}
        )
        self.assertEqual([], differential.diff_values(norm_a, norm_b))

        # TUI pane snapshot catches an off-by-one rendered line count bug while normalizing elapsed seconds.
        pane_ctrl = differential.normalize_workload_snapshot(
            {"workload": "t", "events": [{"kind": "tui_pane", "workload": "t", "label": "end", "pane": "line1\n0s (↑12 ↓5)\nline3\n"}]}
        )
        pane_same = differential.normalize_workload_snapshot(
            {"workload": "t", "events": [{"kind": "tui_pane", "workload": "t", "label": "end", "pane": "line1\n2s (↑12 ↓5)\nline3\n"}]}
        )
        pane_bug = differential.normalize_workload_snapshot(
            {"workload": "t", "events": [{"kind": "tui_pane", "workload": "t", "label": "end", "pane": "line1\n0s (↑12 ↓5)\n"}]}
        )
        self.assertEqual([], differential.diff_values(pane_ctrl, pane_same))
        self.assertTrue(any("line_count" in m.path for m in differential.diff_values(pane_ctrl, pane_bug)))

        # Non-UTF-8 files in direct .fx home are hashed with SHA-256 (not size-only).
        h1 = self.root / "home1"
        h2 = self.root / "home2"
        (h1 / ".fx").mkdir(parents=True)
        (h2 / ".fx").mkdir(parents=True)
        (h1 / ".fx" / "bin.dat").write_bytes(b"\xff\xfe\x01\x02")
        (h2 / ".fx" / "bin.dat").write_bytes(b"\xff\xfe\x03\x04")
        snap1 = differential._snapshot_direct_home(h1, roots=[str(h1)], id_map={})
        snap2 = differential._snapshot_direct_home(h2, roots=[str(h2)], id_map={})
        self.assertIn("sha256", snap1["bin.dat"])
        self.assertNotEqual(snap1["bin.dat"]["sha256"], snap2["bin.dat"]["sha256"])

        # Unreadable .fx folder raises PgsoError instead of silently returning {}.
        from scripts.pgso.tests.test_unreadable_paths import mode_holds

        h_bad = self.root / "home_unreadable"
        (h_bad / ".fx").mkdir(parents=True)
        (h_bad / ".fx" / "secret").write_text("x", encoding="utf-8")
        (h_bad / ".fx").chmod(0o000)
        try:
            if not mode_holds(lambda: list((h_bad / ".fx").iterdir())):
                self.skipTest("this user reads a mode 000 folder")
            with self.assertRaises(PgsoError):
                differential._snapshot_direct_home(h_bad, roots=[str(h_bad)], id_map={})
        finally:
            (h_bad / ".fx").chmod(0o700)

    def test_parse_bun_test_results_and_parity_check(self) -> None:
        sample = (
            "bun test v1.3.0\n"
            "\n"
            "foo.test.ts:\n"
            "(pass) alpha > first case [12.34ms]\n"
            "(skip) alpha > skipped case [0.01ms]\n"
            "(fail) alpha > broken case [5.00ms]\n"
            "\n"
            " 1 pass\n"
            " 1 skip\n"
            " 1 fail\n"
        )
        parsed = differential.parse_bun_test_results(sample)
        self.assertEqual(
            parsed,
            {
                "alpha > first case": "pass",
                "alpha > skipped case": "skip",
                "alpha > broken case": "fail",
            },
        )

    def test_verification_parity_detects_silent_skip_or_failure_divergence(self) -> None:
        ctrl = self.root / "ctrl-parity"
        cand = self.root / "cand-parity"
        scenario = pgso_corpus.Scenario(
            name="verify-sample",
            argv=("bun", "test", "./sample.test.ts"),
            cwd="tests/e2e",
            env_set=(),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file="sample.test.ts",
        )
        corpus = pgso_corpus.Corpus(
            repo_root=self.root,
            manifest_path=self.root / "corpus.json",
            manifest_sha256="b" * 64,
            scenarios=(),
            intentional_exclusions=(),
            verification_scenarios=(scenario,),
        )
        good_output = "(pass) case one [1.20ms]\n(pass) case two [2.30ms]\n 2 pass\n 0 fail\n"
        bad_output = "(pass) case one [1.20ms]\n(skip) case two [0.01ms]\n 1 pass\n 1 skip\n 0 fail\n"

        # Matching outcomes pass.
        from unittest import mock

        with mock.patch.object(
            differential,
            "_run_parity_e2e_file",
            side_effect=[
                (0, good_output, "", 0.1),
                (0, good_output, "", 0.1),
            ],
        ):
            res = differential.run_differential_corpus(corpus, ctrl, cand, self.root / "parity-ok")
        self.assertEqual(1, res.passed)
        self.assertEqual(0, res.failed)

        # Control passes both cases while candidate silently skips one: caught!
        with mock.patch.object(
            differential,
            "_run_parity_e2e_file",
            side_effect=[
                (0, good_output, "", 0.1),
                (0, bad_output, "", 0.1),
            ],
        ):
            with self.assertRaisesRegex(PgsoError, "differential check failed on 1/1"):
                differential.run_differential_corpus(corpus, ctrl, cand, self.root / "parity-diverge")
        doc = json.loads((self.root / "parity-diverge" / "diff" / "verify-sample.json").read_text(encoding="utf-8"))
        self.assertEqual("failed", doc["status"])
        self.assertTrue(any("case two" in m["path"] for m in doc["mismatches"]))

    def test_rejects_all_skipped_verification_except_darwin_only_on_non_darwin(self) -> None:
        from unittest import mock

        skipped_output = "(skip) case one [0.01ms]\n(skip) case two [0.01ms]\n 0 pass\n 2 skip\n 0 fail\n"
        regular = pgso_corpus.Scenario(
            name="verify-sample",
            argv=("bun", "test", "./sample.test.ts"),
            cwd="tests/e2e",
            env_set=(),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file="sample.test.ts",
        )
        darwin_only = dataclasses.replace(
            regular,
            name="verify-oauth-keychain-migration",
            test_file="oauth-keychain-migration.test.ts",
            allow_keychain=True,
        )
        for plat in ("linux", "darwin"):
            with self.subTest(scenario="regular", platform=plat), mock.patch.object(differential.sys, "platform", plat):
                _, _, _, err = differential._compare_parity_outcomes(
                    regular, 0, skipped_output, "", 0, skipped_output, ""
                )
                self.assertIsNotNone(err)
                self.assertIn("skipped all bun test cases", err or "")
        with mock.patch.object(differential.sys, "platform", "darwin"):
            _, _, _, err = differential._compare_parity_outcomes(
                darwin_only, 0, skipped_output, "", 0, skipped_output, ""
            )
            self.assertIsNotNone(err)
            self.assertIn("skipped all bun test cases", err or "")
        with mock.patch.object(differential.sys, "platform", "linux"):
            _, _, _, err = differential._compare_parity_outcomes(
                darwin_only, 0, skipped_output, "", 0, skipped_output, ""
            )
            self.assertIsNone(err)

    def test_rejects_missing_workload_snapshot_on_both_sides(self) -> None:
        workloads_dir = self.root / "scripts" / "pgso" / "workloads"
        workloads_dir.mkdir(parents=True)
        scenario = pgso_corpus.Scenario(
            name="workload-silent",
            argv=("bun", "run", "./silent.ts", "{binary}"),
            cwd="scripts/pgso/workloads",
            env_set=(),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file=None,
            workload_file="silent.ts",
        )
        corpus = pgso_corpus.Corpus(
            repo_root=self.root,
            manifest_path=self.root / "corpus.json",
            manifest_sha256="c" * 64,
            scenarios=(scenario,),
            intentional_exclusions=(),
        )
        ctrl = self.write_exec("ctrl-w", "pass")
        cand = self.write_exec("cand-w", "pass")
        fake_bun = self.write_exec("fake-bun", "pass")
        with self.assertRaisesRegex(PgsoError, "differential check failed on 1/1"):
            differential.run_differential_corpus(corpus, ctrl, cand, self.root / "out-missing-snap", bun=fake_bun)
        doc = json.loads((self.root / "out-missing-snap" / "diff" / "workload-silent.json").read_text(encoding="utf-8"))
        self.assertEqual("failed", doc["status"])
        self.assertIn("FX_PGSO_DIFF_OUT", doc["error"])

    def test_verification_workload_runs_snapshot_diff_while_e2e_runs_parity(self) -> None:
        from unittest import mock

        workloads_dir = self.root / "scripts" / "pgso" / "workloads"
        workloads_dir.mkdir(parents=True)
        verify_workload = pgso_corpus.Scenario(
            name="verify-workload-demo",
            argv=("bun", "run", "./demo.ts", "{binary}"),
            cwd="scripts/pgso/workloads",
            env_set=(),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file=None,
            workload_file="demo.ts",
        )
        verify_e2e = pgso_corpus.Scenario(
            name="verify-sample",
            argv=("bun", "test", "--max-concurrency", "1", "./sample.test.ts"),
            cwd="tests/e2e",
            env_set=(),
            env_unset=(),
            timeout_seconds=30.0,
            requires_tmux=False,
            allow_keychain=False,
            test_file="sample.test.ts",
        )
        corpus = pgso_corpus.Corpus(
            repo_root=self.root,
            manifest_path=self.root / "corpus.json",
            manifest_sha256="d" * 64,
            scenarios=(),
            intentional_exclusions=(),
            verification_scenarios=(verify_workload, verify_e2e),
        )
        ctrl = self.write_exec("ctrl-vw", "pass")
        cand = self.write_exec("cand-vw", "pass")
        fake_bun = self.write_exec(
            "fake-bun-vw",
            'import json, os, pathlib, sys\n'
            'out = pathlib.Path(os.environ["FX_PGSO_DIFF_OUT"])\n'
            'tag = os.environ.get("FAKE_SIDE_TAG", "same")\n'
            'out.write_text(json.dumps({"workload": "demo", "roots": [], "tag": tag}), encoding="utf-8")\n'
            'print("ok")\n',
        )
        good_e2e = "(pass) case one [1.00ms]\n 1 pass\n 0 fail\n"

        # Matching verification workload snapshot passes via _run_one_side while E2E uses _run_parity_e2e_file.
        with mock.patch.object(
            differential,
            "_run_parity_e2e_file",
            side_effect=[(0, good_e2e, "", 0.1), (0, good_e2e, "", 0.1)],
        ) as parity_mock:
            res = differential.run_differential_corpus(
                corpus, ctrl, cand, self.root / "out-vw-ok", bun=fake_bun
            )
        self.assertEqual(2, res.passed)
        self.assertEqual(0, res.failed)
        self.assertEqual(2, parity_mock.call_count)
        self.assertEqual(
            {"verify-sample"},
            {call.args[1].name for call in parity_mock.call_args_list},
        )
        doc = json.loads(
            (self.root / "out-vw-ok" / "diff" / "verify-workload-demo.json").read_text(encoding="utf-8")
        )
        self.assertEqual("workload", doc["kind"])
        self.assertEqual("passed", doc["status"])

        # include_verification=False skips both verification workload and verification E2E.
        skipped = differential.run_differential_corpus(
            corpus, ctrl, cand, self.root / "out-vw-skip", bun=fake_bun, include_verification=False
        )
        self.assertEqual(0, skipped.passed)
        self.assertEqual(0, skipped.failed)

        # Diverging snapshot on the verification workload fails with recorded mismatch.
        with mock.patch.object(
            differential,
            "_run_one_side",
            side_effect=[
                ({"scenario": "verify-workload-demo", "kind": "workload", "workload": {"tag": "a"}}, 0.1, 0, None),
                ({"scenario": "verify-workload-demo", "kind": "workload", "workload": {"tag": "b"}}, 0.1, 0, None),
            ],
        ), mock.patch.object(
            differential,
            "_run_parity_e2e_file",
            side_effect=[(0, good_e2e, "", 0.1), (0, good_e2e, "", 0.1)],
        ):
            with self.assertRaisesRegex(PgsoError, "differential check failed on 1/2"):
                differential.run_differential_corpus(
                    corpus, ctrl, cand, self.root / "out-vw-div", bun=fake_bun
                )
        div_doc = json.loads(
            (self.root / "out-vw-div" / "diff" / "verify-workload-demo.json").read_text(encoding="utf-8")
        )
        self.assertEqual("failed", div_doc["status"])
        self.assertTrue(div_doc["mismatches"])

    def test_normalize_workload_snapshot_rejects_missing_log_jsonl_but_ignores_dot_dirs(self) -> None:
        valid = {
            "workload": "w",
            "roots": [
                {
                    "prefix": "r",
                    "root_path": "/tmp/a",
                    "sessions": [
                        {"id": ".tmp", "files": {}},
                        {"id": ".trash", "files": {}},
                        {"id": "ses_1", "files": {"log.jsonl": '{"text":"ok"}\n'}},
                    ],
                }
            ],
        }
        norm = differential.normalize_workload_snapshot(valid)
        self.assertEqual(1, len(norm["roots"][0]["sessions"]))

        broken = {
            "workload": "w",
            "roots": [
                {
                    "prefix": "r",
                    "root_path": "/tmp/a",
                    "sessions": [
                        {"id": "ses_corrupt", "files": {"meta.json": "{}"}},
                    ],
                }
            ],
        }
        with self.assertRaisesRegex(PgsoError, "missing log.jsonl"):
            differential.normalize_workload_snapshot(broken)

    def test_pgso_workflows_and_release_draft_replace_behavior_with_differential(self) -> None:
        from scripts.tests.workflow_text import workflow_jobs

        for wf_name, target, has_driver_tests in (
            ("pgso-linux-arm64.yml", "aarch64-linux", True),
            ("pgso-linux-x86_64.yml", "x86_64-linux", True),
            ("pgso-macos-arm64.yml", "aarch64-macos", False),
        ):
            with self.subTest(workflow=wf_name):
                text = (WORKFLOWS / wf_name).read_text(encoding="utf-8")
                jobs = workflow_jobs(text)
                self.assertNotIn("behavior", jobs)
                unit_job = workflow_job(text, "unit-tests")
                self.assertIn("shard: [1, 2, 3, 4, 5, 6, 7]", unit_job)
                self.assertIn(f"--target {target}", unit_job)
                self.assertIn("manifest.json", unit_job)
                if has_driver_tests:
                    self.assertIn('PGSO_BUILD_WORKERS: "2"', unit_job)
                    self.assertNotIn("unittest discover", unit_job)
                    driver_job = workflow_job(text, "driver-tests")
                    self.assertIn("python3 -m unittest discover -s scripts/pgso/tests -v", driver_job)
                else:
                    self.assertNotIn('PGSO_BUILD_WORKERS: "2"', unit_job)
                diff_job = workflow_job(text, "differential")
                self.assertIn("python3 -m scripts.pgso.distributed differential", diff_job)
                if "linux" in wf_name:
                    self.assertIn("Install zsh", diff_job)
                seed_job = workflow_job(text, "seed")
                self.assertNotIn("plan --phase behavior", seed_job)
                agg_job = workflow_job(text, "aggregate")
                self.assertIn(
                    "needs: [driver-tests, unit-tests, candidate, benchmark-relink, differential, measure]",
                    agg_job,
                )
                self.assertIn("--differential-dir", agg_job)
                self.assertIn("--unit-tests-dir", agg_job)
                self.assertIn("--unit-test-shards 7", agg_job)
                self.assertNotIn("--behavior-dir", agg_job)

        draft = RELEASE_DRAFT_PATH.read_text(encoding="utf-8")
        draft_jobs = workflow_jobs(draft)
        for prefix, target, has_driver_tests in (
            ("pgso-linux-arm64", "aarch64-linux", True),
            ("pgso-linux-x86_64", "x86_64-linux", True),
            ("pgso-macos-arm64", "aarch64-macos", False),
        ):
            with self.subTest(draft_target=prefix):
                self.assertNotIn(f"{prefix}-behavior", draft_jobs)
                unit_job = workflow_job(draft, f"{prefix}-unit-tests")
                self.assertIn("shard: [1, 2, 3, 4, 5, 6, 7]", unit_job)
                self.assertIn(f"--target {target}", unit_job)
                if has_driver_tests:
                    self.assertIn('PGSO_BUILD_WORKERS: "2"', unit_job)
                    self.assertNotIn("unittest discover", unit_job)
                    driver_job = workflow_job(draft, f"{prefix}-driver-tests")
                    self.assertIn("python3 -m unittest discover -s scripts/pgso/tests -v", driver_job)
                else:
                    self.assertNotIn('PGSO_BUILD_WORKERS: "2"', unit_job)
                diff_job = workflow_job(draft, f"{prefix}-differential")
                self.assertIn("python3 -m scripts.pgso.distributed differential", diff_job)
                if "linux" in prefix:
                    self.assertIn("Install zsh", diff_job)
                seed_job = workflow_job(draft, f"{prefix}-seed")
                self.assertNotIn("plan --phase behavior", seed_job)
                agg_job = workflow_job(draft, f"{prefix}-aggregate")
                self.assertIn(
                    f"needs: [{prefix}-driver-tests, {prefix}-unit-tests, {prefix}-candidate, {prefix}-benchmark-relink, {prefix}-differential, {prefix}-measure]",
                    agg_job,
                )
                self.assertIn("--differential-dir", agg_job)
                self.assertIn("--unit-tests-dir", agg_job)
                self.assertIn("--unit-test-shards 7", agg_job)
                self.assertNotIn("--behavior-dir", agg_job)

    def test_summary_preview_cut_without_output_truncated_normalizes_tail_shift(self) -> None:
        # Exact 4096-byte preview pair from workload-markdown-long-transcript
        # (non-output-truncated shell output whose preview was cut at
        # result_store.summary_preview_bytes = 4096): 1-digit vs 2-digit
        # duration_ms shifts the tail from `module_10.zig` to `module_10.zi`.
        rows = "".join(
            f"\\u001b[36m[row {i:03d}]\\u001b[0m \\u001b[1mmodule_{i % 16:02d}.zig\\u001b[0m "
            f"https://example.com/logs/{i:03d} long_wrapped_payload_token_alpha_beta_gamma_delta_epsilon_{i:03d}\\n"
            for i in range(30)
        )
        ctrl_preview = ('{"state":"completed","exit_code":0,"duration_ms":9,"output_delta":"' + rows)[:4096]
        cand_preview = ('{"state":"completed","exit_code":0,"duration_ms":10,"output_delta":"' + rows)[:4096]
        self.assertTrue(ctrl_preview.endswith("module_10.zig"))
        self.assertTrue(cand_preview.endswith("module_10.zi"))
        self.assertNotIn('"output_truncated":true', ctrl_preview)

        for field in ("preview", "text"):
            with self.subTest(case="inline-4096-cut", field=field):
                ctrl_norm = differential.normalize_json_value({field: ctrl_preview}, id_map={})
                cand_norm = differential.normalize_json_value({field: cand_preview}, id_map={})
                self.assertEqual([], differential.diff_values(ctrl_norm, cand_norm))
                self.assertTrue(ctrl_norm[field].endswith("<TRUNCATED_TAIL>"))

        # Old output-truncated case still passes for both preview and text.
        handle_a = "fx-command-replay-0123456789ab-" + "a" * 64 + ".bin"
        handle_b = "fx-command-replay-fedcba987654-" + "b" * 64 + ".bin"
        ctrl_trunc = (
            f'{{"state":"completed","output_truncated":true,"full_output_handle":"{handle_a}",'
            f'"exit_code":0,"duration_ms":8,"output_delta":"' + rows
        )[:4096]
        cand_trunc = (
            f'{{"state":"completed","output_truncated":true,"full_output_handle":"{handle_b}",'
            f'"exit_code":0,"duration_ms":12,"output_delta":"' + rows
        )[:4096]
        for field in ("preview", "text"):
            with self.subTest(case="output-truncated-4096-cut", field=field):
                ctrl_norm = differential.normalize_json_value({field: ctrl_trunc}, id_map={})
                cand_norm = differential.normalize_json_value({field: cand_trunc}, id_map={})
                self.assertEqual([], differential.diff_values(ctrl_norm, cand_norm))
                self.assertTrue(ctrl_norm[field].endswith("<TRUNCATED_TAIL>"))

        # Multibyte UTF-8 preview cut just below 4096 bytes on a UTF-8 boundary.
        utf8_body = "─" * 1400
        ctrl_utf8 = ('{"duration_ms":9,"out":"' + utf8_body).encode("utf-8")[:4096].decode("utf-8", errors="ignore")
        cand_utf8 = ('{"duration_ms":100,"out":"' + utf8_body).encode("utf-8")[:4096].decode("utf-8", errors="ignore")
        self.assertGreaterEqual(len(ctrl_utf8.encode("utf-8")), 4093)
        self.assertLessEqual(len(ctrl_utf8.encode("utf-8")), 4096)
        self.assertNotEqual(len(ctrl_utf8), len(cand_utf8))
        ctrl_norm = differential.normalize_json_value({"preview": ctrl_utf8}, id_map={})
        cand_norm = differential.normalize_json_value({"preview": cand_utf8}, id_map={})
        self.assertEqual([], differential.diff_values(ctrl_norm, cand_norm))
        self.assertTrue(ctrl_norm["preview"].endswith("<TRUNCATED_TAIL>"))

    def test_summary_preview_normalization_still_catches_real_content_differences(self) -> None:
        rows = "".join(
            f"\\u001b[36m[row {i:03d}]\\u001b[0m \\u001b[1mmodule_{i % 16:02d}.zig\\u001b[0m "
            f"https://example.com/logs/{i:03d} long_wrapped_payload_token_alpha_beta_gamma_delta_epsilon_{i:03d}\\n"
            for i in range(30)
        )
        ctrl_preview = ('{"state":"completed","exit_code":0,"duration_ms":9,"output_delta":"' + rows)[:4096]
        # Real difference inside the first 4000 bytes must still fail.
        for offset in (100, 3950):
            with self.subTest(case="diff-within-4000", offset=offset):
                mutated = ctrl_preview[:offset] + ("X" if ctrl_preview[offset] != "X" else "Y") + ctrl_preview[offset + 1:]
                ctrl_norm = differential.normalize_json_value({"preview": ctrl_preview}, id_map={})
                cand_norm = differential.normalize_json_value({"preview": mutated}, id_map={})
                mismatches = differential.diff_values(ctrl_norm, cand_norm)
                self.assertEqual(1, len(mismatches))
                self.assertEqual("$.preview", mismatches[0].path)

        # Uncut long text (>4096 bytes, e.g. assistant markdown output) must not
        # be clamped even if it contains an ephemeral token.
        long_a = '{"duration_ms":9,"body":"' + ("a" * 8000) + 'TAIL_A"}'
        long_b = '{"duration_ms":10,"body":"' + ("a" * 8000) + 'TAIL_B"}'
        ctrl_long = differential.normalize_json_value({"text": long_a}, id_map={})
        cand_long = differential.normalize_json_value({"text": long_b}, id_map={})
        self.assertFalse(ctrl_long["text"].endswith("<TRUNCATED_TAIL>"))
        self.assertEqual(1, len(differential.diff_values(ctrl_long, cand_long)))

        # Deterministic 4096-byte preview with no ephemeral tokens compares all 4096 bytes.
        det_a = "a" * 4095 + "1"
        det_b = "a" * 4095 + "2"
        ctrl_det = differential.normalize_json_value({"preview": det_a}, id_map={})
        cand_det = differential.normalize_json_value({"preview": det_b}, id_map={})
        self.assertEqual(1, len(differential.diff_values(ctrl_det, cand_det)))


if __name__ == "__main__":
    unittest.main()
