from __future__ import annotations

import base64
import contextlib
import hashlib
import io
import json
import os
import pathlib
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from scripts import release_dry_run
from scripts.release_dry_run import ISSUE_TITLE, ReleaseDryRunError, outcome, report
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.test_pgso_concurrency import concurrency, render, top_level_triggers
from scripts.tests.workflow_text import (
    WORKFLOWS,
    first_code_line,
    has_line,
    permissions_entries,
    read_workflow,
    top_level_block,
    workflow_job,
    workflow_jobs,
    workflow_step,
)

REPO_ROOT = WORKFLOWS.parent.parent
DRY_RUN_PATH = WORKFLOWS / "release-dry-run.yml"
RELEASE_PATH = WORKFLOWS / "release.yml"
RELEASE_DRAFT_PATH = WORKFLOWS.parent / "release-draft" / "release.yml"
PGSO_WORKFLOWS = ("pgso-linux-arm64.yml", "pgso-linux-x86_64.yml", "pgso-macos-arm64.yml")
PICKED = "${{ needs.select.outputs.sha }}"
CHECKOUT = "uses: actions/checkout@"
PICK_STEP = "      - name: Pick main's newest green commit\n"
GREEN_SHA = "1" * 40
HEAD_SHA = "2" * 40

# A fake python3 for the pick step: it answers `python3 -m scripts.green_main
# newest` with $FAKE_GREEN, or fails when $FAKE_GREEN_FAIL is set.
FAKE_PYTHON = r"""#!/bin/sh
[ "$*" = "-m scripts.green_main newest --repo vercel-labs/fx" ] || { echo "unexpected python3 $*" >&2; exit 2; }
[ -z "${FAKE_GREEN_FAIL:-}" ] || { echo "green_main: gh api failed with status 1" >&2; exit 1; }
[ -z "${FAKE_GREEN:-}" ] || echo "$FAKE_GREEN"
"""

PASSED = {
    "build-linux-aarch64": {"result": "success", "outputs": {"artifact-id": "1"}},
    "build-macos-arm64": {"result": "success", "outputs": {}},
    "package-linux": {"result": "success", "outputs": {}},
}


def dry_run() -> str:
    return DRY_RUN_PATH.read_text(encoding="utf-8")


def release() -> str:
    return RELEASE_PATH.read_text(encoding="utf-8")


def chmod_before_version(smoke: str) -> bool:
    """Whether the Intel smoke job makes the binary runnable before it first
    runs it: the first line that names each command and is not a comment, in
    any form, so a second real use still counts (RULES M2)."""
    chmod = first_code_line(smoke, "chmod +x zig-out/bin/fx")
    version = first_code_line(smoke, "./zig-out/bin/fx --version")
    return chmod != -1 and version != -1 and chmod < version


def without_lines(text: str, *prefixes: str) -> str:
    return "".join(line for line in text.splitlines(keepends=True) if not line.startswith(prefixes))


def fake_gh(open_issues: list[dict[str, object]]):
    calls: list[tuple[list[str], str | None]] = []

    def gh(args, stdin):
        calls.append((list(args), stdin))
        if list(args[:2]) == ["issue", "list"]:
            return json.dumps(open_issues)
        return ""

    return gh, calls


class OutcomeTests(unittest.TestCase):
    def test_every_job_passing_is_a_pass(self) -> None:
        self.assertEqual(("passed", []), outcome(PASSED))

    def test_a_failed_job_is_named_and_the_jobs_it_skipped_are_not(self) -> None:
        needs = {
            **PASSED,
            "build-macos-arm64": {"result": "failure"},
            "check-macos-arm64": {"result": "skipped"},
            "build-linux-x86_64": {"result": "failure"},
        }
        self.assertEqual(("failed", ["build-linux-x86_64", "build-macos-arm64"]), outcome(needs))

    def test_a_cancelled_job_did_not_finish_and_is_reported(self) -> None:
        # GitHub shows a job that ran past its timeout-minutes as cancelled.
        self.assertEqual(("failed", ["package-linux"]), outcome({**PASSED, "package-linux": {"result": "cancelled"}}))

    def test_a_job_without_a_known_result_is_an_error(self) -> None:
        for value in ({}, {"result": None}, {"result": ""}, {"result": "neutral"}, {"result": 1}):
            with self.subTest(value):
                with self.assertRaisesRegex(ReleaseDryRunError, "no known result"):
                    outcome({**PASSED, "package-linux": value})

    def test_a_skipped_job_without_a_failure_is_incomplete_not_a_pass(self) -> None:
        self.assertEqual(("incomplete", []), outcome({**PASSED, "package-linux": {"result": "skipped"}}))

    def test_inactive_mode_build_jobs_skipped_is_a_pass(self) -> None:
        for mode, active, inactive in (
            ("full", release_dry_run.FULL_PGSO_JOBS, release_dry_run.FAST_PGSO_JOBS),
            ("fast", release_dry_run.FAST_PGSO_JOBS, release_dry_run.FULL_PGSO_JOBS),
        ):
            with self.subTest(mode=mode):
                needs = {
                    "select": {"result": "success", "outputs": {"pgso_mode": mode}},
                    "package-linux": {"result": "success", "outputs": {}},
                    **{job: {"result": "success", "outputs": {}} for job in active},
                    **{job: {"result": "skipped", "outputs": {}} for job in inactive},
                }
                self.assertEqual(("passed", []), outcome(needs))

    def test_no_jobs_is_an_error_not_a_pass(self) -> None:
        with self.assertRaises(ReleaseDryRunError):
            outcome({})


class ReportTests(unittest.TestCase):
    FAILED = {**PASSED, "build-macos-arm64": {"result": "failure"}}

    def test_a_failure_opens_the_issue_when_none_is_open(self) -> None:
        gh, calls = fake_gh([{"number": 3, "title": f"{ISSUE_TITLE} again"}])
        action = report(self.FAILED, repo="vercel-labs/fx", run_url="https://run/1", commit="abc", gh=gh)
        self.assertEqual("opened an issue", action)
        args, body = calls[-1]
        self.assertEqual(["issue", "create", "--repo", "vercel-labs/fx", "--title", ISSUE_TITLE], args[:6])
        self.assertIn("`build-macos-arm64`", body)
        self.assertIn("https://run/1", body)
        self.assertIn("`abc`", body)

    def test_a_failure_comments_on_the_open_issue_with_the_exact_title(self) -> None:
        gh, calls = fake_gh([{"number": 3, "title": f"{ISSUE_TITLE} again"}, {"number": 9, "title": ISSUE_TITLE}])
        action = report(self.FAILED, repo="r", run_url="u", commit="c", gh=gh)
        self.assertEqual("commented on #9", action)
        self.assertEqual(["issue", "comment", "9"], calls[-1][0][:3])
        self.assertNotIn("close", [args[1] for args, _ in calls])

    def test_a_pass_closes_the_open_issue_after_a_comment(self) -> None:
        gh, calls = fake_gh([{"number": 9, "title": ISSUE_TITLE}])
        action = report(PASSED, repo="r", run_url="https://run/2", commit="def", gh=gh)
        self.assertEqual("closed #9", action)
        self.assertEqual(["issue", "comment", "9"], calls[-2][0][:3])
        self.assertIn("passed on `def`", calls[-2][1])
        self.assertEqual(["issue", "close", "9", "--repo", "r"], calls[-1][0])

    def test_two_open_issues_with_the_title_get_one_comment_on_a_failure_and_both_close_on_a_pass(self) -> None:
        issues = [{"number": 12, "title": ISSUE_TITLE}, {"number": 5, "title": ISSUE_TITLE}]
        gh, calls = fake_gh(issues)
        self.assertEqual("commented on #5", report(self.FAILED, repo="r", run_url="u", commit="c", gh=gh))
        self.assertEqual(2, len(calls))
        self.assertEqual(["issue", "comment", "5"], calls[-1][0][:3])
        gh, calls = fake_gh(issues)
        self.assertEqual("closed #5, #12", report(PASSED, repo="r", run_url="u", commit="c", gh=gh))
        self.assertEqual(
            [["issue", "close", "5", "--repo", "r"], ["issue", "close", "12", "--repo", "r"]],
            [args for args, _ in calls if args[1] == "close"],
        )

    def test_the_issue_list_reads_past_the_first_hundred_matches(self) -> None:
        gh, calls = fake_gh([{"number": n, "title": f"{ISSUE_TITLE} {n}"} for n in range(1, 151)] + [{"number": 41, "title": ISSUE_TITLE}])
        self.assertEqual("commented on #41", report(self.FAILED, repo="r", run_url="u", commit="c", gh=gh))
        listed = calls[0][0]
        self.assertGreaterEqual(int(listed[listed.index("--limit") + 1]), 1000)

    def test_a_pass_with_no_open_issue_changes_nothing(self) -> None:
        gh, calls = fake_gh([])
        self.assertIn("no issue is open", report(PASSED, repo="r", run_url="u", commit="c", gh=gh))
        self.assertEqual(["list"], [args[1] for args, _ in calls])

    def test_an_incomplete_run_never_calls_gh(self) -> None:
        gh, calls = fake_gh([{"number": 9, "title": ISSUE_TITLE}])
        report({**PASSED, "package-linux": {"result": "skipped"}}, repo="r", run_url="u", commit="c", gh=gh)
        self.assertEqual([], calls)


class GhErrorTests(unittest.TestCase):
    def test_a_list_that_is_not_issues_is_an_error_not_a_traceback(self) -> None:
        for listed in (
            json.dumps([{"number": True, "title": ISSUE_TITLE}]),
            json.dumps([{"number": 3.7, "title": ISSUE_TITLE}]),
            json.dumps([{"number": "9", "title": ISSUE_TITLE}]),
            json.dumps([{"number": 0, "title": ISSUE_TITLE}]),
            "", "not json", "{}", '{"number": 1}', '["text"]', '[{"title": "x"}, {"number": 1}]', "null"):
            with self.subTest(listed):
                with self.assertRaisesRegex(ReleaseDryRunError, "gh issue list did not return"):
                    report(
                        {**PASSED, "package-linux": {"result": "failure"}},
                        repo="r", run_url="u", commit="c", gh=lambda args, stdin: listed,
                    )

    def test_a_failed_gh_names_its_subcommand(self) -> None:
        failed = subprocess.CalledProcessError(1, ["gh"], stderr="HTTP 403")
        with mock.patch.object(release_dry_run.child_process, "run", side_effect=failed):
            with self.assertRaisesRegex(ReleaseDryRunError, "^gh issue close failed with status 1: HTTP 403$"):
                release_dry_run.run_gh(["issue", "close", "9"], None)


class MainTests(unittest.TestCase):
    def run_main(self, needs: str | None) -> tuple[int, str]:
        env = {} if needs is None else {"NEEDS": needs}
        stderr = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=True), contextlib.redirect_stderr(stderr):
            with mock.patch.object(release_dry_run, "run_gh", side_effect=AssertionError("gh ran")):
                code = release_dry_run.main(["report", "--repo", "r", "--run-url", "u", "--commit", "c"])
        return code, stderr.getvalue()

    def test_missing_or_bad_needs_fails_without_calling_gh(self) -> None:
        for needs in (None, "", "not json", "[]", '{"job": "success"}'):
            with self.subTest(needs):
                code, stderr = self.run_main(needs)
                self.assertEqual(1, code)
                self.assertIn("release_dry_run: NEEDS", stderr)


class TriggerAndSafetyTests(unittest.TestCase):
    def test_runs_once_a_night_and_on_request_only(self) -> None:
        triggers = top_level_triggers(dry_run())
        self.assertEqual({"schedule", "workflow_dispatch"}, set(triggers))
        self.assertRegex(triggers["schedule"], r'^    - cron: "\d{1,2} \d{1,2} \* \* \*"\n$')
        self.assertIn("pgso_mode:", triggers["workflow_dispatch"])
        self.assertIn("default: full", triggers["workflow_dispatch"])

    def test_has_its_own_concurrency_group_and_never_cancels_a_running_night(self) -> None:
        group, cancel = concurrency(dry_run())
        release_group, _ = concurrency(release())
        self.assertEqual("stable-release", release_group)
        main = {"workflow": "Release dry run", "ref": "refs/heads/main"}
        self.assertNotEqual(release_group, render(group, main))
        self.assertNotIn("stable-release", group)
        self.assertEqual("false", cancel)
        self.assertNotIn("queue:", top_level_block(dry_run(), "concurrency"))

    def test_no_job_can_write_contents_or_use_external_inbox(self) -> None:
        workflow = dry_run()
        self.assertEqual({"contents": "read"}, permissions_entries(workflow, ""))
        for job, body in workflow_jobs(workflow).items():
            with self.subTest(job):
                self.assertNotIn("environment:", body)
                self.assertNotRegex(body, r"(contents|packages|id-token|deployments|actions): write")
        for forbidden in (
            "secrets.", "embed-google-client-secret", "git push", "git tag", "gh release",
            "action-gh-release", "npm publish", "blob.vercel-storage.com", "sign-and-notarize",
            "secrets: inherit", "external_builds", "dry-run-inbox", "release-inbox",
            "receive-pgso", "receive-dry-run", "release_inbox", "release_handoff",
            "FX_INBOX_SIGNERS", "FX_EXTERNAL_BUILDS",
        ):
            with self.subTest(forbidden):
                self.assertNotIn(forbidden, workflow)

    def test_no_workflow_retains_external_release_or_dry_run_handoff(self) -> None:
        for deleted in (
            WORKFLOWS / "receive-pgso.yml",
            WORKFLOWS / "receive-release-pgso.yml",
            REPO_ROOT / "scripts" / "release_inbox.py",
            REPO_ROOT / "scripts" / "release_handoff.py",
            REPO_ROOT / "tests" / "tla" / "release_handoff",
            REPO_ROOT / "tests" / "tla" / "drivers" / "release_handoff",
        ):
            with self.subTest(deleted=deleted.relative_to(REPO_ROOT).as_posix()):
                self.assertFalse(deleted.exists())

        targets = [
            RELEASE_PATH,
            DRY_RUN_PATH,
            WORKFLOWS / "nightly.yml",
            RELEASE_DRAFT_PATH,
        ]
        for path in targets:
            rel_path = path.relative_to(REPO_ROOT).as_posix()
            text = path.read_text(encoding="utf-8")
            with self.subTest(path=rel_path, forbidden="FX_*INBOX*"):
                self.assertNotRegex(text, r"FX_[A-Z0-9_]*INBOX[A-Z0-9_]*")
            for forbidden in (
                "external_builds", "dry-run-inbox", "release-inbox", "receive-pgso",
                "receive-release-pgso", "receive-dry-run", "release_inbox", "release_handoff",
                "FX_EXTERNAL_BUILDS", "outputs.external", "release_artifact", "draft-id",
                "stage-external", "confirm-external", "discard-staging",
                "receive-linux-x86_64", "receive-macos-arm64",
            ):
                with self.subTest(path=rel_path, forbidden=forbidden):
                    self.assertNotIn(forbidden, text)

    def test_only_the_report_job_may_write_issues(self) -> None:
        for job, body in workflow_jobs(dry_run()).items():
            with self.subTest(job):
                self.assertEqual(job == "report", "issues: write" in body)


class ReleaseParityTests(unittest.TestCase):
    def test_runs_every_pgso_workflow_release_runs(self) -> None:
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                self.assertIn(f"uses: ./.github/workflows/{name}", release())
                self.assertIn(f"uses: ./.github/workflows/{name}", dry_run())

    def test_package_linux_is_releases_job_without_the_version_check(self) -> None:
        ours = workflow_job(dry_run(), "package-linux")
        theirs = workflow_job(release(), "package-linux")
        self.assertTrue(
            has_line(ours, "needs: [select, build-linux-aarch64, build-linux-x86_64, build-linux-aarch64-fast, build-linux-x86_64-fast]", "    ")
        )
        self.assertIn("needs.check-version.outputs.needed == 'true'", theirs)
        # The dry run checks the artifact ID before using the release steps.
        check = "      - name: Require one evidence artifact\n"
        ours = ours.replace(check + workflow_step(ours, check), "")
        # Normalize the mode output reference (select vs check-version).
        theirs_norm = theirs.replace("needs.check-version.outputs.pgso_mode", "needs.select.outputs.pgso_mode")
        # A comment above the next job header reads as the end of this body.
        # Ours checks out the picked commit; Release checks out its own.
        self.assertEqual(
            without_lines(theirs_norm, "    needs:", "    if:", "  #", "        with:").rstrip(),
            without_lines(ours, "    needs:", "    if:", "  #", "        with:", f"          ref: {PICKED}").rstrip(),
        )

    def test_arm64_check_runs_releases_checks_before_signing(self) -> None:
        ours = workflow_job(dry_run(), "check-macos-arm64")
        theirs = workflow_job(release(), "sign-macos-arm64")
        self.assertTrue(has_line(ours, "needs: [select, build-macos-arm64, build-macos-arm64-fast]", "    "))
        for name in ("Require native arm64 host", "Download eligible candidate", "Restore executable mode", "Confirm release eligibility"):
            with self.subTest(name):
                line = f"      - name: {name}\n"
                expected_step = workflow_step(theirs, line).replace(
                    "needs.check-version.outputs.pgso_mode", "needs.select.outputs.pgso_mode"
                )
                self.assertEqual(expected_step, workflow_step(ours, line))
        self.assertTrue(has_line(ours, "runs-on: macos-15", "    "))
        self.assertTrue(has_line(theirs, "runs-on: macos-15", "    "))

    def test_intel_build_is_releases_build_without_signing(self) -> None:
        ours = workflow_job(dry_run(), "build-macos-x86_64")
        theirs = workflow_job(release(), "build-macos-x86_64")
        self.assertEqual(
            workflow_step(theirs, "      - name: Setup Zig\n"), workflow_step(ours, "      - name: Setup Zig\n")
        )
        build_run = re.compile(r"(?m)^        run: (zig build .*)$")
        self.assertEqual(
            build_run.search(workflow_step(theirs, "      - name: Build\n")).group(1),
            build_run.search(workflow_step(ours, "      - name: Build\n")).group(1),
        )
        timeout = re.compile(r"(?m)^    timeout-minutes: (.*)$")
        self.assertEqual(timeout.search(theirs).group(1), timeout.search(ours).group(1))
        runs_on = re.compile(r"(?m)^    runs-on: (.*)$")
        self.assertEqual(runs_on.search(theirs).group(1), runs_on.search(ours).group(1))

    def test_the_linux_built_intel_binary_runs_on_an_intel_mac(self) -> None:
        build = workflow_job(dry_run(), "build-macos-x86_64")
        smoke = workflow_job(dry_run(), "smoke-macos-x86_64")
        self.assertTrue(has_line(build, "runs-on: ubuntu-24.04", "    "))
        self.assertTrue(has_line(smoke, "runs-on: macos-15-intel", "    "))
        self.assertTrue(has_line(smoke, "needs: build-macos-x86_64", "    "))
        self.assertIn('run: test "$(uname -m)" = x86_64', smoke)
        upload = workflow_step(build, "      - name: Upload the unsigned Intel binary\n")
        download = workflow_step(smoke, "      - name: Download the unsigned Intel binary\n")
        self.assertTrue(has_line(upload, "name: unsigned-macos-x86_64"))
        self.assertTrue(has_line(download, "name: unsigned-macos-x86_64"))
        self.assertTrue(has_line(download, "path: zig-out/bin"))
        self.assertTrue(has_line(smoke, "run: chmod +x zig-out/bin/fx"))
        self.assertTrue(chmod_before_version(smoke))

    def test_a_comment_left_where_the_chmod_was_is_not_the_chmod(self) -> None:
        # The order reads each command's own line, not its first copy
        # anywhere, such as a comment.
        smoke = workflow_job(dry_run(), "smoke-macos-x86_64")
        chmod = "        run: chmod +x zig-out/bin/fx\n"
        self.assertIn(chmod, smoke)
        broken = smoke.replace(chmod, "        # run: chmod +x zig-out/bin/fx\n        run: true\n", 1) + f"      - name: Late chmod\n{chmod}"
        self.assertFalse(chmod_before_version(broken))
        self.assertFalse(chmod_before_version(smoke.replace(chmod, "        run: true\n", 1)))

    def test_each_candidate_is_smoke_tested(self) -> None:
        workflow = dry_run()
        for job, step, binary in (
            ("package-linux", "Smoke-test the candidate", '"$RUNNER_TEMP/fx-pgso/candidate/fx"'),
            ("check-macos-arm64", "Smoke-test the unsigned candidate", '"$RUNNER_TEMP/fx-pgso-aggregate/candidate/fx"'),
            ("smoke-macos-x86_64", "Smoke-test the unsigned Intel binary", "./zig-out/bin/fx"),
        ):
            with self.subTest(job):
                text = workflow_step(workflow_job(workflow, job), f"      - name: {step}\n")
                self.assertTrue(has_line(text, f"{binary} --version"))
                self.assertTrue(has_line(text, f"{binary} help >/dev/null"))

    def test_report_needs_every_nightly_job(self) -> None:
        jobs = workflow_jobs(dry_run())
        body = jobs["report"]
        needs = re.search(r"(?m)^    needs:\n((?:      - .*\n)+)", body)
        self.assertIsNotNone(needs)
        listed = {line.strip()[2:] for line in needs.group(1).splitlines()}
        self.assertEqual(set(jobs) - {"report"}, listed)
        self.assertTrue(has_line(body, "if: always() && github.ref == 'refs/heads/main'", "    "))
        self.assertIn("NEEDS: ${{ toJSON(needs) }}", body)
        self.assertIn("python3 -m scripts.release_dry_run report", body)


BENCH_PATH = WORKFLOWS / "nightly.yml"


@unittest.skipIf(shutil.which("jq") is None, "jq is not installed")
class BenchControlTests(unittest.TestCase):
    """nightly.yml's PGSO comparison takes a main control from the PGSO workflow,
    Release, or the dry run, which is now the PGSO workflows' nightly run."""

    def accepts(self, lane: str, run: dict[str, object]) -> bool:
        step = workflow_step(BENCH_PATH.read_text(encoding="utf-8"), "      - name: Resolve immutable qualified artifacts\n")
        program = re.search(r"jq -e --arg repo \"\$GITHUB_REPOSITORY\" --arg lane \"\$lane\" '(.*?)'", step, re.S)
        self.assertIsNotNone(program)
        base = {
            "status": "completed", "conclusion": "success", "head_branch": "main",
            "repository": {"full_name": "vercel-labs/fx"}, "head_repository": {"full_name": "vercel-labs/fx"},
        }
        result = subprocess.run(
            ["jq", "-e", "--arg", "repo", "vercel-labs/fx", "--arg", "lane", lane, program.group(1)],
            input=json.dumps({**base, **run}), capture_output=True, text=True, timeout=30,
        )
        return result.returncode == 0

    def test_a_nightly_dry_run_on_main_is_a_control(self) -> None:
        for event in ("schedule", "workflow_dispatch"):
            with self.subTest(event):
                self.assertTrue(self.accepts("control", {"path": ".github/workflows/release-dry-run.yml", "event": event}))

    def test_a_dry_run_is_never_a_candidate_or_a_control_off_main(self) -> None:
        dry = {"path": ".github/workflows/release-dry-run.yml", "event": "schedule"}
        self.assertFalse(self.accepts("candidate", dry))
        self.assertFalse(self.accepts("control", {**dry, "head_branch": "fazxes/x"}))
        self.assertFalse(self.accepts("control", {**dry, "event": "push"}))
        self.assertFalse(self.accepts("control", {**dry, "conclusion": "failure"}))

    def test_the_other_sources_still_work(self) -> None:
        self.assertTrue(self.accepts("candidate", {"path": ".github/workflows/pgso-macos-arm64.yml", "event": "workflow_dispatch"}))
        self.assertTrue(self.accepts("control", {"path": ".github/workflows/release.yml", "event": "push"}))
        self.assertFalse(self.accepts("candidate", {"path": ".github/workflows/release.yml", "event": "push"}))


class GreenCommitTests(unittest.TestCase):
    def test_every_build_job_waits_for_the_pick_and_builds_its_commit(self) -> None:
        jobs = workflow_jobs(dry_run())
        for name in ("build-linux-aarch64", "build-linux-x86_64", "build-macos-arm64"):
            with self.subTest(name):
                self.assertTrue(has_line(jobs[name], "needs: select", "    "))
                self.assertTrue(has_line(jobs[name], f"ref: {PICKED}", "      "))
        for name in ("package-linux", "check-macos-arm64", "build-macos-x86_64"):
            with self.subTest(name):
                self.assertIn("select", re.search(r"(?m)^    needs: (.*)$", jobs[name]).group(1))
                self.assertEqual(jobs[name].count(CHECKOUT), 1)
                self.assertTrue(has_line(jobs[name], f"ref: {PICKED}", "          "))

    def test_every_pgso_checkout_takes_the_callers_commit(self) -> None:
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                workflow = (WORKFLOWS / name).read_text(encoding="utf-8")
                call = top_level_triggers(workflow)["workflow_call"]
                self.assertRegex(call, r'      ref:\n        description: .*\n        type: string\n        default: ""\n')
                self.assertEqual(workflow.count(CHECKOUT), workflow.count("          ref: ${{ inputs.ref }}\n"))
                self.assertEqual(workflow.count(CHECKOUT), workflow.count(f"{CHECKOUT}11d5960a326750d5838078e36cf38b85af677262 # v4\n        with:\n          ref: ${{{{ inputs.ref }}}}\n"))
                # Each job checks out the caller's commit, the measure job that
                # times the candidate against its control included.
                jobs = workflow_jobs(workflow)
                self.assertIn("measure", jobs)
                for job, body in jobs.items():
                    with self.subTest(name, job=job):
                        self.assertEqual(1, body.count(CHECKOUT))
                        self.assertIn("          ref: ${{ inputs.ref }}\n", body)

    def test_release_builds_its_own_commit(self) -> None:
        self.assertNotIn("ref: ${{ needs.select", release())
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                call = re.search(rf"(?m)^    uses: \./\.github/workflows/{re.escape(name)}\n((?:      .*\n|    with:\n)*)", release())
                self.assertIsNotNone(call)
                self.assertNotIn("ref:", call.group(1))

    def test_the_report_names_the_commit_the_night_built(self) -> None:
        report = workflow_jobs(dry_run())["report"]
        self.assertTrue(has_line(report, "COMMIT: ${{ needs.select.outputs.sha || github.sha }}", "          "))
        self.assertIn('--commit "$COMMIT"', report)
        self.assertNotIn("GITHUB_SHA", report)

    def test_starts_at_two_utc(self) -> None:
        self.assertEqual('    - cron: "7 2 * * *"\n', top_level_triggers(dry_run())["schedule"].splitlines(keepends=True)[-1])

    def pick(self, ref: str, **env: str) -> tuple[subprocess.CompletedProcess[str], str]:
        import tempfile
        step = workflow_step(workflow_jobs(dry_run())["select"], PICK_STEP)
        script = re.search(r"(?ms)^        run: \|\n(.*)", step).group(1)
        script = "\n".join(line[10:] for line in script.splitlines())
        with tempfile.TemporaryDirectory() as temp:
            tools = os.path.join(temp, "tools")
            os.mkdir(tools)
            with open(os.path.join(tools, "python3"), "w", encoding="utf-8") as fake:
                fake.write(FAKE_PYTHON)
            os.chmod(os.path.join(tools, "python3"), 0o755)
            output = os.path.join(temp, "output")
            result = subprocess.run(
                ["bash", "-c", script],
                env={
                    "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "GITHUB_OUTPUT": output,
                    "GITHUB_REPOSITORY": "vercel-labs/fx", "REF": ref, "HEAD_SHA": HEAD_SHA, **env,
                },
                capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
            )
            outputs = ""
            if os.path.exists(output):
                with open(output, encoding="utf-8") as fh:
                    outputs = fh.read()
        return result, outputs

    def test_main_builds_the_newest_green_commit(self) -> None:
        result, outputs = self.pick("refs/heads/main", FAKE_GREEN=GREEN_SHA)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"pgso_mode=full\nsha={GREEN_SHA}\n", outputs)

    def test_main_builds_its_head_when_no_commit_is_green_or_the_lookup_fails(self) -> None:
        for name, env in (("none green", {}), ("lookup failed", {"FAKE_GREEN_FAIL": "1"})):
            with self.subTest(name):
                result, outputs = self.pick("refs/heads/main", **env)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(f"pgso_mode=full\nsha={HEAD_SHA}\n", outputs)
                self.assertIn("::warning::", result.stdout)

    def test_a_branch_builds_its_own_commit_without_a_lookup(self) -> None:
        result, outputs = self.pick("refs/heads/fazxes/x", FAKE_GREEN_FAIL="1")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"pgso_mode=full\nsha={HEAD_SHA}\n", outputs)
        self.assertNotIn("::warning::", result.stdout)


class HostedReleaseWorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.release_text = RELEASE_PATH.read_text(encoding="utf-8")
        self.draft_text = RELEASE_DRAFT_PATH.read_text(encoding="utf-8")
        self.jobs = read_workflow(self.release_text)["jobs"]

    def test_release_workflow_builds_all_targets_on_github_with_no_external_path(self) -> None:
        self.assertNotIn("external", self.jobs["check-version"]["outputs"])
        for job_name, pgso_workflow in (
            ("build-linux-aarch64", "./.github/workflows/pgso-linux-arm64.yml"),
            ("build-linux-x86_64", "./.github/workflows/pgso-linux-x86_64.yml"),
            ("build-macos-arm64", "./.github/workflows/pgso-macos-arm64.yml"),
        ):
            with self.subTest(job=job_name):
                job = self.jobs[job_name]
                self.assertEqual(job["needs"], "check-version")
                self.assertEqual(
                    job["if"],
                    "needs.check-version.outputs.needed == 'true' && needs.check-version.outputs.pgso_mode == 'full'",
                )
                self.assertEqual(job["uses"], pgso_workflow)
                self.assertEqual(job["with"]["embed-google-client-secret"], "true")

        for fast_job, runner in (
            ("build-linux-aarch64-fast", "ubuntu-24.04-arm"),
            ("build-linux-x86_64-fast", "ubuntu-24.04"),
            ("build-macos-arm64-fast", "macos-15"),
        ):
            with self.subTest(fast_job=fast_job):
                job = self.jobs[fast_job]
                self.assertEqual(job["needs"], "check-version")
                self.assertEqual(
                    job["if"],
                    "needs.check-version.outputs.needed == 'true' && needs.check-version.outputs.pgso_mode == 'fast'",
                )
                self.assertEqual(job["runs-on"], runner)

        # Every release archive comes only from a PGSO workflow artifact or the plain Intel build.
        package_linux = self.jobs["package-linux"]
        self.assertEqual(
            package_linux["needs"],
            ["check-version", "build-linux-aarch64", "build-linux-x86_64", "build-linux-aarch64-fast", "build-linux-x86_64-fast"],
        )
        matrix_sources = {entry["name"]: entry["artifact-id"] for entry in package_linux["strategy"]["matrix"]["include"]}
        self.assertEqual(
            matrix_sources,
            {
                "linux-aarch64": "${{ needs.build-linux-aarch64.outputs.artifact-id || needs.build-linux-aarch64-fast.outputs.artifact-id }}",
                "linux-x86_64": "${{ needs.build-linux-x86_64.outputs.artifact-id || needs.build-linux-x86_64-fast.outputs.artifact-id }}",
            },
        )
        sign_x64 = self.jobs["sign-macos-x86_64"]
        self.assertEqual(sign_x64["needs"], ["check-version", "build-macos-x86_64"])
        self.assertEqual(sign_x64["environment"], "apple-signing")
        intel_download = next(s for s in sign_x64["steps"] if s.get("name") == "Download the unsigned Intel binary")
        self.assertEqual(intel_download["with"]["name"], "unsigned-macos-x86_64")

        sign_arm64 = self.jobs["sign-macos-arm64"]
        self.assertEqual(
            sign_arm64["needs"],
            ["check-version", "build-macos-arm64", "build-macos-arm64-fast"],
        )
        self.assertEqual(sign_arm64["environment"], "apple-signing")
        arm64_download = next(s for s in sign_arm64["steps"] if s.get("name") == "Download eligible candidate")
        self.assertEqual(
            arm64_download["with"]["artifact-ids"],
            "${{ needs.build-macos-arm64.outputs.artifact-id || needs.build-macos-arm64-fast.outputs.artifact-id }}",
        )
        self.assertEqual(self.jobs["build-macos-x86_64"]["if"], "needs.check-version.outputs.needed == 'true'")
        self.assertEqual(self.jobs["release"]["environment"], "release")

    def test_release_draft_removes_external_release_path_and_sources_only_pgso_or_intel(self) -> None:
        package_linux = workflow_job(self.draft_text, "package-linux")
        self.assertIn("needs: [check-version, pgso-linux-arm64-aggregate, pgso-linux-x86_64-aggregate]", package_linux)
        self.assertIn("artifact-id: ${{ needs.pgso-linux-arm64-aggregate.outputs.artifact-id }}", package_linux)
        self.assertIn("artifact-id: ${{ needs.pgso-linux-x86_64-aggregate.outputs.artifact-id }}", package_linux)

        sign_macos = workflow_job(self.draft_text, "sign-macos")
        self.assertIn("needs: [check-version, pgso-macos-arm64-aggregate, build-macos-x86_64, package-linux]", sign_macos)
        self.assertIn("artifact-ids: ${{ needs.pgso-macos-arm64-aggregate.outputs.artifact-id }}", sign_macos)
        self.assertIn("name: unsigned-macos-x86_64", sign_macos)

        release_job = workflow_job(self.draft_text, "release")
        needs_match = re.search(r"(?m)^    needs:\s*\[([^\]]+)\]", release_job)
        self.assertIsNotNone(needs_match)
        release_needs = {item.strip() for item in needs_match.group(1).split(",")}
        self.assertTrue(
            {"check-version", "package-linux", "pgso-macos-arm64-aggregate", "sign-macos", "verify-macos-x86_64"}
            <= release_needs,
            release_needs,
        )
        self.assertNotIn("release_inbox discard", release_job)

        for entry_job in ("pgso-linux-x86_64-unit-tests", "pgso-linux-x86_64-seed", "pgso-macos-arm64-seed"):
            with self.subTest(job=entry_job):
                body = workflow_job(self.draft_text, entry_job)
                self.assertIn("(needs.check-version.result == 'success' && needs.check-version.outputs.needed == 'true')", body)


class ReleaseArtifactIsolationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.job = read_workflow(RELEASE_PATH.read_text(encoding="utf-8"))["jobs"]["release"]
        self.steps = {step["name"]: step for step in self.job["steps"] if "name" in step}

    def _run(self, script: str, cwd: pathlib.Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["bash", "-c", script], cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)

    def test_download_and_github_release_use_runner_temp_archives(self) -> None:
        self.assertIsNone(((self.job.get("defaults") or {}).get("run") or {}).get("working-directory"))
        for name in ("Guard release archives before publishing", "Create GitHub Release", "Publish to CDN", "Create git tag", "Extract changelog entry"):
            self.assertIsNone(self.steps[name].get("working-directory"), f"{name} must not set working-directory")
        with self.subTest("Download artifacts"):
            dl = self.steps["Download artifacts"]
            self.assertTrue(dl["uses"].startswith("actions/download-artifact@"))
            self.assertEqual((dl["with"]["pattern"], dl["with"]["merge-multiple"]), ("fx-*", "true"))
            self.assertEqual(dl["with"].get("path"), "${{ runner.temp }}/archives")
        with self.subTest("Create GitHub Release"):
            gh = self.steps["Create GitHub Release"]["with"]
            self.assertEqual(gh.get("working_directory"), "${{ runner.temp }}/archives")
            self.assertEqual(gh.get("body_path"), "${{ runner.temp }}/release-notes.md")
            self.assertEqual(gh["files"].split(), ["fx-*.tar.gz", "fx-*.tar.gz.sha256", "SHA256SUMS", "SHA256SUMS.sig"])

    def test_guard_release_archives_uses_runner_temp_archives(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            tools, checkout, runner_temp = root / "tools", root / "checkout", root / "runner temp"
            for folder in (tools, checkout, runner_temp / "archives", runner_temp / "manifests", runner_temp / "proofs"):
                folder.mkdir(parents=True)
            log, py_bin = root / "py.json", tools / "python3"
            py_bin.write_text(
                f"#!/bin/sh\nexec {shlex.quote(sys.executable)} -c "
                '\'import json, os, pathlib, sys; pathlib.Path(os.environ["PY_LOG"]).write_text('
                'json.dumps({"cwd": os.getcwd(), "argv": sys.argv[1:]}), encoding="utf-8")\' "$@"\n',
                encoding="utf-8",
            )
            py_bin.chmod(0o755)
            env = {**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "RUNNER_TEMP": str(runner_temp),
                   "RELEASE_VERSION": "v1.2.3", "INTEL_SHA256": "a" * 64, "GITHUB_SHA": "b" * 40, "PGSO_MODE": "full", "PY_LOG": str(log)}
            res = self._run(self.steps["Guard release archives before publishing"]["run"], checkout, env)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            call = json.loads(log.read_text(encoding="utf-8"))
            self.assertEqual(pathlib.Path(call["cwd"]).resolve(), checkout.resolve())
            argv = call["argv"]
            self.assertEqual(argv[:3], ["-m", "scripts.release_guard", "check-release"], argv)
            archives = next((argv[i + 1] if a == "--archives-dir" else a.split("=", 1)[1]
                             for i, a in enumerate(argv) if a == "--archives-dir" or a.startswith("--archives-dir=")), None)
            self.assertIsNotNone(archives, argv)
            self.assertTrue(os.path.isabs(archives), f"--archives-dir must be absolute, got {archives!r}")
            self.assertEqual(pathlib.Path(archives).resolve(), (runner_temp / "archives").resolve())

    def test_tag_and_changelog_stay_in_checkout(self) -> None:
        for name in ("Create git tag", "Extract changelog entry"):
            self.assertIsNone(self.steps[name].get("working-directory"))
            self.assertNotIn("RUNNER_TEMP/archives", self.steps[name]["run"])
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            checkout, runner_temp = root / "checkout", root / "runner temp"
            checkout.mkdir()
            (runner_temp / "archives").mkdir(parents=True)
            (checkout / "CHANGELOG.md").write_text("<!-- release:start -->\n## v1.2.3\n- Checkout note\n<!-- release:end -->\n", encoding="utf-8")
            for decoy_dir in (runner_temp, runner_temp / "archives"):
                (decoy_dir / "CHANGELOG.md").write_text("<!-- release:start -->\n## v1.2.3\n- Temp decoy\n<!-- release:end -->\n", encoding="utf-8")
            res = self._run(self.steps["Extract changelog entry"]["run"], checkout, {**os.environ, "RUNNER_TEMP": str(runner_temp)})
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual((runner_temp / "release-notes.md").read_text(encoding="utf-8"), "## v1.2.3\n- Checkout note\n")

    def test_publish_to_cdn_reads_only_runner_temp_archives(self) -> None:
        script = self.steps["Publish to CDN"]["run"]
        fake_curl = (
            "#!/usr/bin/env python3\nimport base64, json, os, pathlib, sys\na = sys.argv[1:]\n"
            "url, data = a[a.index('-X') + 2], a[a.index('--data-binary') + 1]; h = {k.lower(): v for i, x in enumerate(a) if i and a[i - 1] == '-H' for k, v in [x.split(': ', 1)]}\nassert data.startswith('@'), data\n"
            "with pathlib.Path(os.environ['UPLOAD_LOG']).open('a', encoding='utf-8') as out:\n"
            "    out.write(json.dumps({'url': url, 'b64': base64.b64encode(pathlib.Path(data[1:]).read_bytes()).decode(), 'h': h}) + '\\n')\nprint('500' if os.environ.get('FAIL_URL_SUFFIX') and url.endswith(os.environ['FAIL_URL_SUFFIX']) else '200', end='')\n"
        )
        rng = random.Random(20261227)
        targets = ("fx-linux-x86_64.tar.gz", "fx-linux-aarch64.tar.gz", "fx-macos-arm64.tar.gz", "fx-macos-x86_64.tar.gz")
        latest_url = "https://blob.vercel-storage.com/cli/latest.txt"
        with tempfile.TemporaryDirectory() as temp:
            base = pathlib.Path(temp)
            tools = base / "tools"
            tools.mkdir()
            (tools / "curl").write_text(fake_curl, encoding="utf-8")
            (tools / "curl").chmod(0o755)
            for trial in range(5):
                tag = f"{trial}-{rng.randrange(1000, 9999)}"
                rt_name = rng.choice((f"runner temp {tag}", f"rt  two spaces {tag}", f"temp-{tag} dir"))
                version = f"v{rng.randint(1, 9)}.{rng.randint(0, 20)}.{rng.randint(0, 20)}"
                checkout, runner_temp = base / f"checkout {tag}", base / rt_name
                archives = runner_temp / "archives"
                checkout.mkdir(parents=True)
                archives.mkdir(parents=True)
                base_url = f"https://blob.vercel-storage.com/cli/{version}"
                expected = {latest_url: version.encode("utf-8")}
                for name in targets:
                    real, decoy = rng.randbytes(rng.randint(24, 96)), rng.randbytes(rng.randint(24, 96))
                    decoy = decoy + b"x" if decoy == real else decoy
                    for folder, data in ((archives, real), (checkout, decoy)):
                        digest = f"{hashlib.sha256(data).hexdigest()}  {name}\n".encode("utf-8")
                        (folder / name).write_bytes(data)
                        (folder / f"{name}.sha256").write_bytes(digest)
                        if folder is archives:
                            expected[f"{base_url}/{name}"], expected[f"{base_url}/{name}.sha256"] = data, digest
                for name, data in (("SHA256SUMS", f"# {version}\n".encode()), ("SHA256SUMS.sig", rng.randbytes(64))):
                    (archives / name).write_bytes(data); (checkout / name).write_bytes(data + b"x"); expected[f"{base_url}/{name}"] = data
                (checkout / "fx-extra-decoy.tar.gz").write_bytes(rng.randbytes(32))
                log = base / f"uploads-{trial}.jsonl"
                env = {**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "RUNNER_TEMP": str(runner_temp),
                       "VERSION": version, "BLOB_READ_WRITE_TOKEN": "token", "UPLOAD_LOG": str(log)}
                with self.subTest(trial=trial, runner_temp=rt_name, version=version):
                    res = self._run(script, checkout, env)
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    rows = list(map(json.loads, log.read_text(encoding="utf-8").splitlines()))
                    urls, by_u, uploads = [e["url"] for e in rows], {e["url"]: e["h"] for e in rows}, {e["url"]: base64.b64decode(e["b64"]) for e in rows}
                    sig_u, sum_u = f"{base_url}/SHA256SUMS.sig", f"{base_url}/SHA256SUMS"
                    self.assertEqual((len(urls), urls.index(sig_u), urls.index(sum_u), urls.index(latest_url), by_u[sig_u]["x-content-type"], by_u[sum_u]["x-content-type"], by_u[sig_u]["x-cache-control-max-age"], by_u[sum_u]["x-cache-control-max-age"], by_u[latest_url]["x-cache-control-max-age"]), (11, 8, 9, 10, "application/octet-stream", "text/plain", "31536000", "31536000", "60"))
                    self.assertEqual(uploads, expected)
                    self.assertEqual((runner_temp / "latest.txt").read_bytes(), version.encode("utf-8"))
                    self.assertFalse((checkout / "latest.txt").exists())
                if trial == 0:
                    for suf, forbidden in (("/SHA256SUMS.sig", {f"{base_url}/SHA256SUMS", latest_url}), ("/latest.txt", set())):
                        log.unlink(missing_ok=True); fail = self._run(script, checkout, {**env, "FAIL_URL_SUFFIX": suf})
                        self.assertTrue(fail.returncode != 0 and not (forbidden & {json.loads(ln)["url"] for ln in (log.read_text(encoding="utf-8").splitlines() if log.exists() else [])}), suf)
                    with self.subTest("empty runner temp archives"):
                        for item in archives.iterdir():
                            item.unlink()
                        log.unlink(missing_ok=True)
                        empty = self._run(script, checkout, env)
                        rows = list(map(json.loads, log.read_text(encoding="utf-8").splitlines())) if log.exists() else []
                        self.assertEqual([r["url"] for r in rows if r["url"].startswith(f"{base_url}/")], [])
                        if empty.returncode == 0:
                            self.assertEqual({r["url"] for r in rows}, {latest_url})


class CiTests(unittest.TestCase):
    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_release_dry_run"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
