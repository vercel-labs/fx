from __future__ import annotations

import contextlib
import io
import json
import os
import re
import shutil
import subprocess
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
    top_level_block,
    workflow_job,
    workflow_jobs,
    workflow_step,
)

DRY_RUN_PATH = WORKFLOWS / "release-dry-run.yml"
RELEASE_PATH = WORKFLOWS / "release.yml"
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
    any form, so a second real use still counts (R7.4)."""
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
        self.assertRegex(triggers["workflow_dispatch"], r"^    inputs:\n      external_builds:\n        description: .+\n        type: boolean\n        default: false\n$")

    def test_has_its_own_concurrency_group_and_never_cancels_a_running_night(self) -> None:
        group, cancel = concurrency(dry_run())
        release_group, _ = concurrency(release())
        self.assertEqual("stable-release", release_group)
        main = {"workflow": "Release dry run", "ref": "refs/heads/main"}
        self.assertNotEqual(release_group, render(group, main))
        self.assertNotIn("stable-release", group)
        self.assertEqual("false", cancel)
        self.assertNotIn("queue:", top_level_block(dry_run(), "concurrency"))

    def test_only_staging_jobs_can_write_draft_assets(self) -> None:
        workflow = dry_run()
        self.assertEqual({"contents": "read"}, permissions_entries(workflow, ""))
        for job, body in workflow_jobs(workflow).items():
            with self.subTest(job):
                if job in {"stage-external", "discard-staging", "receive-linux-x86_64", "receive-macos-arm64"}:
                    self.assertIn("contents: write", body)
                    self.assertNotIn("candidate/fx", body)
                    self.assertNotRegex(body, r"(packages|id-token|deployments|actions): write")
                else:
                    self.assertNotIn("environment:", body)
                    self.assertNotRegex(body, r"(contents|packages|id-token|deployments|actions): write")
        for forbidden in (
            "secrets.", "embed-google-client-secret", "git push", "git tag", "gh release",
            "action-gh-release", "npm publish", "blob.vercel-storage.com", "sign-and-notarize",
            "secrets: inherit",
        ):
            with self.subTest(forbidden):
                self.assertNotIn(forbidden, workflow)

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
        self.assertTrue(has_line(ours, "needs: [select, build-linux-aarch64, build-linux-x86_64, receive-linux-x86_64]", "    "))
        self.assertTrue(has_line(theirs, "if: needs.check-version.outputs.needed == 'true'", "    "))
        self.assertTrue(has_line(ours, "if: ${{ !cancelled() && needs.select.result == 'success' && "
                                 "needs.build-linux-aarch64.result == 'success' && (needs.build-linux-x86_64.result == 'success' "
                                 "|| needs.receive-linux-x86_64.result == 'success') }}", "    "))
        # The dry run selects and checks the source before using the release steps.
        check = "      - name: Require one evidence artifact\n"
        ours = ours.replace(check + workflow_step(ours, check), "")
        ours = ours.replace(" || needs.receive-linux-x86_64.outputs.artifact-id", "")
        # A comment above the next job header reads as the end of this body.
        # Ours checks out the picked commit; Release checks out its own.
        self.assertEqual(
            without_lines(theirs, "    needs:", "    if:", "  #", "        with:").rstrip(),
            without_lines(ours, "    needs:", "    if:", "  #", "        with:", f"          ref: {PICKED}").rstrip(),
        )

    def test_arm64_check_runs_releases_checks_before_signing(self) -> None:
        ours = workflow_job(dry_run(), "check-macos-arm64")
        theirs = workflow_job(release(), "sign-macos")
        self.assertTrue(has_line(ours, "if: ${{ !cancelled() && needs.select.result == 'success' && "
                                 "(needs.build-macos-arm64.result == 'success' || needs.receive-macos-arm64.result == 'success') }}", "    "))
        for name in ("Require native arm64 host", "Download eligible candidate", "Restore executable mode", "Confirm release eligibility"):
            with self.subTest(name):
                line = f"      - name: {name}\n"
                actual = workflow_step(ours, line).replace(" || needs.receive-macos-arm64.outputs.artifact-id", "")
                self.assertEqual(workflow_step(theirs, line), actual)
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

    def test_report_needs_every_nightly_job_and_excludes_external_runs(self) -> None:
        jobs = workflow_jobs(dry_run())
        body = jobs["report"]
        needs = re.search(r"(?m)^    needs:\n((?:      - .*\n)+)", body)
        self.assertIsNotNone(needs)
        listed = {line.strip()[2:] for line in needs.group(1).splitlines()}
        self.assertEqual(set(jobs) - {"report", "receive-macos-arm64", "receive-linux-x86_64", "confirm-external", "stage-external", "discard-staging"}, listed)
        self.assertTrue(has_line(body, "if: always() && github.ref == 'refs/heads/main' && !inputs.external_builds", "    "))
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

    def test_external_dispatch_uses_the_run_commit_and_requires_main(self) -> None:
        result, outputs = self.pick("refs/heads/main", FAKE_GREEN=GREEN_SHA, EXTERNAL_BUILDS="true", GITHUB_RUN_ATTEMPT="1")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"sha={HEAD_SHA}\n", outputs)
        result, outputs = self.pick("refs/heads/test", EXTERNAL_BUILDS="true", GITHUB_RUN_ATTEMPT="1")
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("", outputs)

    def test_an_external_rerun_cannot_reuse_earlier_inputs(self) -> None:
        result, outputs = self.pick("refs/heads/main", EXTERNAL_BUILDS="true", GITHUB_RUN_ATTEMPT="2")
        self.assertNotEqual(0, result.returncode)
        self.assertEqual("", outputs)

    def test_main_builds_the_newest_green_commit(self) -> None:
        result, outputs = self.pick("refs/heads/main", FAKE_GREEN=GREEN_SHA)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"sha={GREEN_SHA}\n", outputs)

    def test_main_builds_its_head_when_no_commit_is_green_or_the_lookup_fails(self) -> None:
        for name, env in (("none green", {}), ("lookup failed", {"FAKE_GREEN_FAIL": "1"})):
            with self.subTest(name):
                result, outputs = self.pick("refs/heads/main", **env)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertEqual(f"sha={HEAD_SHA}\n", outputs)
                self.assertIn("::warning::", result.stdout)

    def test_a_branch_builds_its_own_commit_without_a_lookup(self) -> None:
        result, outputs = self.pick("refs/heads/fazxes/x", FAKE_GREEN_FAIL="1")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"sha={HEAD_SHA}\n", outputs)
        self.assertNotIn("::warning::", result.stdout)


class CiTests(unittest.TestCase):
    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_release_dry_run"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
