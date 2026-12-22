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

        unit_docs = [
            {"schema_version": 1, "phase": "unit_tests", "target": "aarch64-macos", "shard": f"{i}/3", "status": "passed", "passed": 100, "skipped": 0, "failed": 0, "mismatches": 0}
            for i in (1, 2, 3)
        ]
        u_agg = distributed.aggregate_unit_test_shards(unit_docs, expected_target="aarch64-macos")
        self.assertEqual(300, u_agg["passed"])
        with self.assertRaisesRegex(PgsoError, "missing unit-tests shards"):
            distributed.aggregate_unit_test_shards(unit_docs[:2], expected_target="aarch64-macos")

    def test_pgso_workflows_and_release_draft_wire_differential_and_three_unit_test_shards(self) -> None:
        for wf_name, target in (
            ("pgso-linux-arm64.yml", "aarch64-linux"),
            ("pgso-linux-x86_64.yml", "x86_64-linux"),
            ("pgso-macos-arm64.yml", "aarch64-macos"),
        ):
            with self.subTest(workflow=wf_name):
                text = (WORKFLOWS / wf_name).read_text(encoding="utf-8")
                unit_job = workflow_job(text, "unit-tests")
                self.assertIn("shard: [1, 2, 3]", unit_job)
                self.assertIn(f"--target {target}", unit_job)
                self.assertIn("manifest.json", unit_job)
                diff_job = workflow_job(text, "differential")
                self.assertIn("python3 -m scripts.pgso.distributed differential", diff_job)
                agg_job = workflow_job(text, "aggregate")
                self.assertIn("needs: [unit-tests, candidate, behavior, differential, measure]", agg_job)
                self.assertIn("--differential-dir", agg_job)
                self.assertIn("--unit-tests-dir", agg_job)

        draft = RELEASE_DRAFT_PATH.read_text(encoding="utf-8")
        for prefix, target in (
            ("pgso-linux-arm64", "aarch64-linux"),
            ("pgso-linux-x86_64", "x86_64-linux"),
            ("pgso-macos-arm64", "aarch64-macos"),
        ):
            with self.subTest(draft_target=prefix):
                unit_job = workflow_job(draft, f"{prefix}-unit-tests")
                self.assertIn("shard: [1, 2, 3]", unit_job)
                self.assertIn(f"--target {target}", unit_job)
                diff_job = workflow_job(draft, f"{prefix}-differential")
                self.assertIn("python3 -m scripts.pgso.distributed differential", diff_job)
                agg_job = workflow_job(draft, f"{prefix}-aggregate")
                self.assertIn(
                    f"needs: [{prefix}-unit-tests, {prefix}-candidate, {prefix}-behavior, {prefix}-differential, {prefix}-measure]",
                    agg_job,
                )
                self.assertIn("--differential-dir", agg_job)
                self.assertIn("--unit-tests-dir", agg_job)


if __name__ == "__main__":
    unittest.main()
