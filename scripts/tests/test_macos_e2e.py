from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import tempfile
import unittest
from unittest import mock

from scripts import macos_e2e
from scripts.macos_e2e import ISSUE_TITLE, last_tested_commit, preview, read_failed_units, report, should_run
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.test_pgso_concurrency import concurrency, top_level_triggers
from scripts.tests.workflow_text import WORKFLOWS, has_line, workflow_job, workflow_jobs, workflow_step

WORKFLOW_PATH = WORKFLOWS / "nightly.yml"

PASSED = {
    "gate": {"result": "success", "outputs": {"run": "true"}},
    "build": {"result": "success", "outputs": {}},
    "e2e": {"result": "success", "outputs": {}},
}
FAILED_E2E = {**PASSED, "e2e": {"result": "failure", "outputs": {}}}
SKIPPED = {
    "gate": {"result": "success", "outputs": {"run": "false"}},
    "build": {"result": "skipped", "outputs": {}},
    "e2e": {"result": "skipped", "outputs": {}},
}
RUN_URL = "https://github.com/vercel-labs/fx/actions/runs/7"
COMMIT = "a" * 40


def workflow() -> str:
    return WORKFLOW_PATH.read_text(encoding="utf-8")


def fake_gh(
    open_issues: list[dict[str, object]],
    runs: list[dict[str, object]] | None = None,
    jobs_by_run: dict[int, list[dict[str, object]]] | None = None,
):
    calls: list[tuple[list[str], str | None]] = []

    def gh(args, stdin):
        calls.append((list(args), stdin))
        if list(args[:2]) == ["issue", "list"]:
            return json.dumps(open_issues)
        if list(args[:2]) == ["run", "list"]:
            return json.dumps(runs or [])
        if args and args[0] == "api":
            path = args[-1]
            for run_id, job_list in (jobs_by_run or {}).items():
                if f"/runs/{run_id}/jobs" in path:
                    return json.dumps([{"jobs": job_list}])
            return json.dumps([{"jobs": [{"name": macos_e2e.BUILD_JOB, "conclusion": "success"}]}])
        return ""

    return gh, calls


class GateTests(unittest.TestCase):
    def test_a_schedule_skips_the_commit_the_last_finished_run_tested(self) -> None:
        runs = [{"databaseId": 5, "headSha": COMMIT, "conclusion": "failure"}]
        self.assertFalse(should_run("schedule", COMMIT, runs, current_run_id=9))
        runs = [{"databaseId": 5, "headSha": COMMIT, "conclusion": "success"}]
        self.assertFalse(should_run("schedule", COMMIT, runs, current_run_id=9))

    def test_a_schedule_runs_a_new_commit(self) -> None:
        runs = [{"databaseId": 5, "headSha": "b" * 40, "conclusion": "success"}]
        self.assertTrue(should_run("schedule", COMMIT, runs, current_run_id=9))
        self.assertTrue(should_run("schedule", COMMIT, [], current_run_id=9))

    def test_a_cancelled_or_timed_out_run_did_not_test_its_commit(self) -> None:
        runs = [
            {"databaseId": 8, "headSha": COMMIT, "conclusion": "cancelled"},
            {"databaseId": 7, "headSha": COMMIT, "conclusion": "timed_out"},
            {"databaseId": 6, "headSha": "b" * 40, "conclusion": "success"},
        ]
        self.assertEqual("b" * 40, last_tested_commit(runs, current_run_id=9))
        self.assertTrue(should_run("schedule", COMMIT, runs, current_run_id=9))

    def test_the_current_run_is_not_its_own_last_run(self) -> None:
        runs = [
            {"databaseId": 9, "headSha": COMMIT, "conclusion": "success"},
            {"databaseId": 6, "headSha": "b" * 40, "conclusion": "success"},
        ]
        self.assertTrue(should_run("schedule", COMMIT, runs, current_run_id=9))

    def test_a_dispatch_always_runs(self) -> None:
        runs = [{"databaseId": 5, "headSha": COMMIT, "conclusion": "success"}]
        self.assertTrue(should_run("workflow_dispatch", COMMIT, runs, current_run_id=9))

    def test_gate_reads_only_finished_main_runs_of_this_workflow(self) -> None:
        gh, calls = fake_gh(
            [],
            [
                {"databaseId": 6, "headSha": "b" * 40, "conclusion": "success"},
                {"databaseId": 5, "headSha": COMMIT, "conclusion": "success"},
            ],
            jobs_by_run={
                6: [{"name": macos_e2e.BUILD_JOB, "conclusion": "skipped"}],
                5: [{"name": macos_e2e.BUILD_JOB, "conclusion": "success"}],
            },
        )
        runs = macos_e2e.finished_runs("vercel-labs/fx", gh)
        self.assertEqual([{"databaseId": 5, "headSha": COMMIT, "conclusion": "success"}], runs)
        args = calls[0][0]
        self.assertEqual(["run", "list"], args[:2])
        for flag, value in (("--workflow", "nightly.yml"), ("--branch", "main"), ("--status", "completed")):
            self.assertEqual(value, args[args.index(flag) + 1])

    def test_gate_writes_its_decision(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            output = pathlib.Path(tmp) / "out"
            output.write_text("")
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(output)}), contextlib.redirect_stdout(io.StringIO()):
                code = macos_e2e.main(
                    ["gate", "--repo", "vercel-labs/fx", "--event", "workflow_dispatch", "--commit", COMMIT, "--run-id", "9"]
                )
            self.assertEqual(0, code)
            self.assertEqual("run=true\n", output.read_text())


class FailedUnitTests(unittest.TestCase):
    def test_reads_every_shard_list_once_and_sorted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            (folder / "failed-units-0.txt").write_text("tui-control-dir.test.ts\n")
            (folder / "failed-units-1.txt").write_text("")
            (folder / "failed-units-2.txt").write_text("tui-resume.test.ts#2/2\n\ntui-control-dir.test.ts\n")
            (folder / "other.txt").write_text("not-a-list.test.ts\n")
            self.assertEqual(["tui-control-dir.test.ts", "tui-resume.test.ts#2/2"], read_failed_units(folder))

    def test_a_missing_folder_lists_nothing(self) -> None:
        self.assertEqual([], read_failed_units(pathlib.Path("/nonexistent/fx-e2e-failed")))


class ReportTests(unittest.TestCase):
    def test_a_failure_opens_the_issue_naming_the_commit_and_the_files(self) -> None:
        gh, calls = fake_gh([])
        action = report(FAILED_E2E, ["tui-control-dir.test.ts"], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh)
        self.assertEqual("opened an issue", action)
        create, body = calls[-1]
        self.assertEqual(["issue", "create"], create[:2])
        self.assertEqual(ISSUE_TITLE, create[create.index("--title") + 1])
        self.assertIn(f"`{COMMIT}`", body)
        self.assertIn("- `tui-control-dir.test.ts`", body)
        self.assertIn("- `e2e`", body)
        self.assertIn(RUN_URL, body)

    def test_a_failure_comments_on_the_open_issue_with_the_exact_title(self) -> None:
        gh, calls = fake_gh([{"number": 4, "title": ISSUE_TITLE + " (old)"}, {"number": 3, "title": ISSUE_TITLE}])
        action = report(FAILED_E2E, [], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh)
        self.assertEqual("commented on #3", action)
        self.assertEqual(["issue", "comment", "3"], calls[-1][0][:3])
        self.assertIn("No shard named a failed file", calls[-1][1])

    def test_a_pass_closes_the_open_issue_after_a_comment(self) -> None:
        gh, calls = fake_gh([{"number": 3, "title": ISSUE_TITLE}])
        action = report(PASSED, [], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh)
        self.assertEqual("closed #3", action)
        self.assertEqual([["issue", "comment", "3"], ["issue", "close", "3"]], [call[0][:3] for call in calls[1:]])

    def test_a_skipped_run_never_calls_gh(self) -> None:
        gh, calls = fake_gh([{"number": 3, "title": ISSUE_TITLE}])
        report(SKIPPED, [], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh)
        self.assertEqual([], calls)

    def test_a_failed_gate_is_reported(self) -> None:
        needs = {**SKIPPED, "gate": {"result": "failure", "outputs": {}}}
        gh, calls = fake_gh([])
        self.assertEqual("opened an issue", report(needs, [], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh))
        self.assertIn("- `gate`", calls[-1][1])

    def test_the_issue_lookup_uses_this_workflows_title(self) -> None:
        gh, calls = fake_gh([])
        report(PASSED, [], repo="vercel-labs/fx", run_url=RUN_URL, commit=COMMIT, gh=gh)
        args = calls[0][0]
        self.assertEqual(f'"{ISSUE_TITLE}" in:title', args[args.index("--search") + 1])

    def test_a_preview_prints_the_failure_text(self) -> None:
        text = preview(FAILED_E2E, ["a.test.ts"], run_url=RUN_URL, commit=COMMIT)
        self.assertIn("- `a.test.ts`", text)
        self.assertIn(f"`{COMMIT}`", text)


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = workflow()
        self.jobs = workflow_jobs(self.workflow)

    def test_runs_on_a_schedule_and_on_request_only(self) -> None:
        self.assertEqual({"schedule", "workflow_dispatch"}, set(top_level_triggers(self.workflow)))
        self.assertIn('cron: "17 1,4,19 * * *"', self.workflow)

    def test_never_cancels_a_running_pass(self) -> None:
        group, cancel = concurrency(self.workflow)
        self.assertEqual("nightly-${{ github.ref }}-${{ github.event.schedule || 'dispatch' }}", group)
        self.assertEqual("false", cancel)

    def test_builds_once_on_linux_and_runs_every_shard_on_macos(self) -> None:
        build = workflow_job(self.workflow, "macos-e2e-build")
        e2e = workflow_job(self.workflow, "macos-e2e")
        self.assertTrue(has_line(build, "runs-on: ubuntu-24.04", "    "))
        self.assertTrue(has_line(build, "if: needs.macos-e2e-gate.outputs.run == 'true'", "    "))
        self.assertIn("zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSafe", build)
        self.assertTrue(has_line(e2e, "runs-on: macos-15", "    "))
        self.assertTrue(has_line(e2e, "needs: macos-e2e-build", "    "))
        self.assertTrue(has_line(e2e, 'FX_REQUIRE_TMUX: "1"', "      "))
        self.assertNotIn("zig build -D", e2e)

    def test_each_shard_lists_its_failed_files_and_keeps_the_list(self) -> None:
        run = workflow_step(self.workflow, "      - name: Run this shard of every E2E file\n")
        self.assertIn(
            "FX_E2E_FAILED_UNITS: ${{ runner.temp }}/fx-e2e-failed/failed-units-${{ matrix.shard.index }}.txt", run
        )
        keep = workflow_step(self.workflow, "      - name: Keep the list of failed files\n")
        self.assertTrue(has_line(keep, "if: always()"))
        self.assertIn("name: macos-e2e-failed-${{ matrix.shard.index }}-attempt-${{ github.run_attempt }}", keep)
        download = workflow_step(self.workflow, "      - name: Download the lists of failed files\n")
        self.assertIn("pattern: macos-e2e-failed-*-attempt-${{ github.run_attempt }}", download)

    def test_report_needs_every_job_and_touches_the_issue_only_on_main(self) -> None:
        report_job = workflow_job(self.workflow, "macos-e2e-report")
        self.assertTrue(has_line(report_job, "needs: [macos-e2e-gate, macos-e2e-build, macos-e2e]", "    "))
        self.assertIn("always() &&", report_job)
        self.assertIn('if [ "$GITHUB_REF" != refs/heads/main ]; then\n            args+=(--preview)', report_job)

    def test_only_report_jobs_may_write_issues(self) -> None:
        for name, body in self.jobs.items():
            if not name.startswith("macos-e2e"):
                continue
            with self.subTest(name):
                self.assertEqual(name == "macos-e2e-report", "issues: write" in body)

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_macos_e2e"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
