"""Tests for the weekly PGSO E2E backstop driver and workflow."""

from __future__ import annotations

import json
import pathlib
import tempfile
import unittest

from scripts.pgso import weekly_backstop
from scripts.tests.workflow_text import workflow_jobs

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "pgso-weekly-e2e.yml"
RELEASE_PATH = REPO_ROOT / ".github" / "workflows" / "release.yml"


class FakeGh:
    def __init__(self, open_issues: list[dict[str, object]] | None = None) -> None:
        self.open_issues: list[dict[str, object]] = list(open_issues or [])
        self.calls: list[tuple[tuple[str, ...], str | None]] = []
        self._next_number = max((int(i["number"]) for i in self.open_issues), default=900) + 1

    def __call__(self, args: list[str] | tuple[str, ...], stdin: str | None) -> str:
        argv = tuple(args)
        self.calls.append((argv, stdin))
        if argv[:2] == ("issue", "list"):
            return json.dumps(self.open_issues)
        if argv[:2] == ("issue", "create"):
            title = argv[argv.index("--title") + 1]
            number = self._next_number
            self._next_number += 1
            self.open_issues.append({"number": number, "title": title})
            return f"https://github.com/vercel-labs/fx/issues/{number}\n"
        if argv[:2] == ("issue", "close"):
            number = int(argv[2])
            self.open_issues = [i for i in self.open_issues if int(i["number"]) != number]
            return ""
        if argv[:2] == ("issue", "comment"):
            return ""
        raise AssertionError(f"unexpected gh call: {argv!r}")


class WeeklyBackstopResolveTests(unittest.TestCase):
    def test_select_latest_dry_run_picks_first_run_with_all_three_unexpired_candidates(self) -> None:
        sha_old = "a" * 40
        sha_new = "b" * 40
        runs = [
            {"id": 100, "conclusion": "success", "head_sha": sha_new, "html_url": "https://example/runs/100"},
            {"id": 99, "conclusion": "success", "head_sha": sha_old, "html_url": "https://example/runs/99"},
        ]
        artifacts_by_run = {
            100: [
                {"id": 1, "name": f"pgso-linux-arm64-candidate-{sha_new}-attempt-1", "expired": False},
                {"id": 2, "name": f"pgso-linux-x86_64-candidate-{sha_new}-attempt-1", "expired": True},
                {"id": 3, "name": f"pgso-candidate-{sha_new}-attempt-1", "expired": False},
            ],
            99: [
                {"id": 11, "name": f"pgso-linux-arm64-candidate-{sha_old}-attempt-1", "expired": False},
                {"id": 12, "name": f"pgso-linux-x86_64-candidate-{sha_old}-attempt-1", "expired": False},
                {"id": 13, "name": f"pgso-candidate-{sha_old}-attempt-1", "expired": False},
            ],
        }
        chosen = weekly_backstop.select_dry_run(runs, lambda run_id: artifacts_by_run[run_id])
        self.assertEqual(chosen["run_id"], 99)
        self.assertEqual(chosen["source_sha"], sha_old)
        self.assertEqual(
            chosen["artifacts"],
            {
                "aarch64-linux": 11,
                "x86_64-linux": 12,
                "aarch64-macos": 13,
            },
        )


class WeeklyBackstopVerdictTests(unittest.TestCase):
    def test_verdict_distinguishes_pgso_only_from_control_also_failed(self) -> None:
        self.assertEqual(
            weekly_backstop.classify_outcome(candidate_passed=True, control_passed=None),
            "passed",
        )
        self.assertEqual(
            weekly_backstop.classify_outcome(candidate_passed=False, control_passed=True),
            "pgso_only_failure",
        )
        self.assertEqual(
            weekly_backstop.classify_outcome(candidate_passed=False, control_passed=False),
            "control_also_failed",
        )
        self.assertEqual(
            weekly_backstop.classify_outcome(candidate_passed=False, control_passed=None),
            "control_check_error",
        )


class WeeklyBackstopReportingTests(unittest.TestCase):
    def test_opens_one_issue_only_for_pgso_only_failures_and_dedupes_per_file(self) -> None:
        gh = FakeGh()
        results = [
            {
                "target": "aarch64-linux",
                "test_file": "cli.test.ts",
                "scenario": "verify-cli",
                "verdict": "pgso_only_failure",
                "error": "candidate exited 1 while control passed",
            },
            {
                "target": "x86_64-linux",
                "test_file": "cli.test.ts",
                "scenario": "verify-cli",
                "verdict": "pgso_only_failure",
                "error": "candidate exited 1 while control passed",
            },
            {
                "target": "aarch64-macos",
                "test_file": "tui-resize.test.ts",
                "scenario": "verify-tui-resize",
                "verdict": "control_also_failed",
                "error": "both candidate and control timed out",
            },
            {
                "target": "aarch64-linux",
                "test_file": "toolbox.test.ts",
                "scenario": "verify-toolbox",
                "verdict": "passed",
                "error": None,
            },
        ]
        actions = weekly_backstop.report_issues(
            results,
            repo="vercel-labs/fx",
            run_url="https://github.com/vercel-labs/fx/actions/runs/123",
            dry_run_url="https://github.com/vercel-labs/fx/actions/runs/100",
            source_sha="c" * 40,
            gh=gh,
        )
        created = [c for c in gh.calls if c[0][:2] == ("issue", "create")]
        self.assertEqual(len(created), 1)
        self.assertEqual(
            created[0][0][created[0][0].index("--title") + 1],
            weekly_backstop.issue_title_for_file("cli.test.ts"),
        )
        self.assertIn("aarch64-linux", created[0][1] or "")
        self.assertIn("x86_64-linux", created[0][1] or "")
        self.assertEqual(actions["opened"], ["cli.test.ts"])
        self.assertEqual(actions["ignored_control_failures"], ["tui-resize.test.ts"])

        # Second run with same PGSO-only failure comments instead of creating a duplicate.
        actions2 = weekly_backstop.report_issues(
            results,
            repo="vercel-labs/fx",
            run_url="https://github.com/vercel-labs/fx/actions/runs/124",
            dry_run_url="https://github.com/vercel-labs/fx/actions/runs/101",
            source_sha="d" * 40,
            gh=gh,
        )
        created2 = [c for c in gh.calls if c[0][:2] == ("issue", "create")]
        self.assertEqual(len(created2), 1)
        self.assertEqual(actions2["commented"], ["cli.test.ts"])

        # Third run where cli.test.ts passes closes the open issue.
        passing = [
            {
                "target": "aarch64-linux",
                "test_file": "cli.test.ts",
                "scenario": "verify-cli",
                "verdict": "passed",
                "error": None,
            },
            {
                "target": "x86_64-linux",
                "test_file": "cli.test.ts",
                "scenario": "verify-cli",
                "verdict": "passed",
                "error": None,
            },
        ]
        actions3 = weekly_backstop.report_issues(
            passing,
            repo="vercel-labs/fx",
            run_url="https://github.com/vercel-labs/fx/actions/runs/125",
            dry_run_url="https://github.com/vercel-labs/fx/actions/runs/102",
            source_sha="e" * 40,
            gh=gh,
        )
        self.assertEqual(actions3["closed"], ["cli.test.ts"])
        self.assertEqual(gh.open_issues, [])


class WeeklyBackstopWorkflowTests(unittest.TestCase):
    def test_workflow_is_scheduled_non_blocking_and_not_called_by_release(self) -> None:
        self.assertTrue(WORKFLOW_PATH.is_file(), f"missing {WORKFLOW_PATH}")
        text = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertIn("schedule:", text)
        self.assertIn("workflow_dispatch:", text)
        self.assertNotIn("pull_request:", text)
        self.assertNotIn("merge_group:", text)
        self.assertNotIn("pgso-weekly-e2e.yml", RELEASE_PATH.read_text(encoding="utf-8"))
        jobs = workflow_jobs(text)
        self.assertIn("resolve", jobs)
        self.assertIn("report", jobs)
        for name, job in jobs.items():
            self.assertIn("timeout-minutes:", job, f"{name} missing timeout-minutes")


if __name__ == "__main__":
    unittest.main()
