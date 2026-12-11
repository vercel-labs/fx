from __future__ import annotations

import contextlib
import hashlib
import inspect
import io
import json
import pathlib
import re
import tempfile
import unittest

from scripts.pgso import pipeline, stale
from scripts.pgso.model import PgsoError

PGSO = pathlib.Path(__file__).resolve().parents[1]


def mismatch(name: str, kind: str = "control flow", which: str = "hash") -> str:
    return f"warning: /tmp/fx.bc: function {kind} change detected ({which} mismatch) {name} Hash = 1234"


LINUX_JOB = "Stale-profile PGSO candidate (Linux arm64)"
RETURN_PATH = "warning: /tmp/fx.bc: Profile in core.loop partially ignored, possibly due to the lack of a return path."


class StaleProfileUseTests(unittest.TestCase):
    def test_mismatched_records_within_the_share_pass_and_are_recorded(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=100)
        check("\n".join([mismatch("core.b"), mismatch("core.a", "basic block count", "counter"), RETURN_PATH, ""]))
        self.assertEqual(("core.a", "core.b"), check.mismatched)

    def test_the_line_llvm_writes_counts_as_a_mismatch(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=15512)
        check(
            "warning: /home/runner/work/_temp/fx-pgso-stale/candidate/fx.opt-size.bc: function control flow change detected"
            " (hash mismatch) core.shared.text_utils.SecretSpans.nextBefore Hash = 925191747010082791 up to 19387263 count discarded"
        )
        self.assertEqual(("core.shared.text_utils.SecretSpans.nextBefore",), check.mismatched)

    def test_a_mismatch_line_with_other_text_after_it_is_strict_stderr(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=100)
        with self.assertRaisesRegex(PgsoError, "unexpected stderr"):
            check(mismatch("core.a") + " up to 12 count discarded and more")

    def test_a_share_past_the_limit_fails(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=10)
        too_many = int(10 * stale.MAX_STALE_MISMATCH_SHARE) + 1
        with self.assertRaisesRegex(PgsoError, f"{too_many} of 10 profiled functions no longer match"):
            check("\n".join(mismatch(f"core.f{index}") for index in range(too_many)))

    def test_exactly_the_limit_passes(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=100)
        check("\n".join(mismatch(f"core.f{index}") for index in range(int(100 * stale.MAX_STALE_MISMATCH_SHARE))))

    def test_any_other_stderr_is_judged_by_the_strict_rule(self) -> None:
        check = stale.StaleProfileUse(profiled_functions=100)
        with self.assertRaisesRegex(PgsoError, "profile use wrote unexpected stderr: error: something broke"):
            check(mismatch("core.a") + "\nerror: something broke")
        many_return_paths = "\n".join(RETURN_PATH.replace("core.loop", f"core.loop{index}") for index in range(pipeline.MAX_RETURN_PATH_WARNINGS + 1))
        with self.assertRaisesRegex(PgsoError, "lost part of their profile"):
            check(many_return_paths)

    def test_an_empty_profile_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "no functions"):
            stale.StaleProfileUse(profiled_functions=0)("")


class NightlyPathTests(unittest.TestCase):
    def test_apply_profile_keeps_the_strict_rule_by_default(self) -> None:
        # None means the strict rule, looked up when profile use ends.
        self.assertIsNone(inspect.signature(pipeline.apply_profile).parameters["stderr_check"].default)
        self.assertIn("(stderr_check or check_profile_use_stderr)(profile_use.stderr)", inspect.getsource(pipeline.apply_profile))

    def test_only_the_stale_mode_passes_another_stderr_rule(self) -> None:
        scripts = PGSO.parent
        passing = sorted(
            str(path.relative_to(scripts))
            for path in scripts.glob("**/*.py")
            if "stderr_check=" in path.read_text(encoding="utf-8") and path.name != "test_stale.py"
        )
        self.assertEqual(["pgso/stale.py"], passing)


def night_artifact(root: pathlib.Path, *, target: str = "aarch64-linux", status: str = "passed", profile_sha256: str | None = None) -> pathlib.Path:
    (root / "profiles").mkdir(parents=True)
    (root / "logs").mkdir()
    profile = b"profile bytes"
    (root / "profiles" / "merged.profdata").write_bytes(profile)
    for name in stale.night_lists(target):
        (root / "logs" / name).write_text("core.main\n", encoding="utf-8")
    manifest = {
        "status": status,
        "stage": "candidate-complete",
        "evidence": {
            "identity": {"target": target, "source_sha": "a" * 40, "update_channel": "stable"},
            "profile": {"sha256": profile_sha256 or hashlib.sha256(profile).hexdigest()},
        },
    }
    (root / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
    return root


class LoadNightProfileTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name) / "night"

    def test_a_passed_artifact_for_the_target_loads(self) -> None:
        night = stale.load_night_profile(night_artifact(self.root), "aarch64-linux")
        self.assertEqual("a" * 40, night.source_sha)
        self.assertEqual("stable", night.update_channel)
        self.assertEqual({"startup-exempt.txt", "startup-order.txt", "no-merge-functions.txt", "cold-rodata-exclude.txt"}, set(night.lists))

    def test_a_macos_night_has_no_startup_lists(self) -> None:
        # macOS trains no startup scenarios, so its night writes no startup
        # lists, and the nightly applies its profile without them.
        night = stale.load_night_profile(night_artifact(self.root, target="aarch64-macos"), "aarch64-macos")
        self.assertEqual({"no-merge-functions.txt", "cold-rodata-exclude.txt"}, set(night.lists))
        self.assertFalse(stale.has_startup_lists("aarch64-macos"))
        self.assertTrue(stale.has_startup_lists("aarch64-linux"))

    def test_another_target_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "for 'x86_64-linux', not 'aarch64-linux'"):
            stale.load_night_profile(night_artifact(self.root, target="x86_64-linux"), "aarch64-linux")

    def test_a_failed_night_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "did not pass"):
            stale.load_night_profile(night_artifact(self.root, status="failed"), "aarch64-linux")

    def test_a_profile_that_does_not_match_its_manifest_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "does not match its manifest"):
            stale.load_night_profile(night_artifact(self.root, profile_sha256="0" * 64), "aarch64-linux")

    def test_a_missing_list_is_refused(self) -> None:
        night_artifact(self.root)
        (self.root / "logs" / "startup-order.txt").unlink()
        with self.assertRaises(PgsoError):
            stale.load_night_profile(self.root, "aarch64-linux")


class FindNightProfileTests(unittest.TestCase):
    def api(self, aggregate: dict[int, str], artifacts: dict[int, list[dict]]):
        def answer(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                # The run list is bounded by per_page, so one page is read.
                self.assertIsNone(key)
                return {"workflow_runs": [{"id": run, "head_sha": f"{run}" * 4} for run in aggregate]}
            run = int(path.split("/runs/")[1].split("/")[0])
            # A release dry run's jobs and artifacts are read page by page.
            self.assertEqual("jobs" if "/jobs" in path else "artifacts", key)
            if "/jobs" in path:
                return {"jobs": [
                    {"name": "build-linux-aarch64 / Aggregate release eligibility", "conclusion": aggregate[run]},
                    {"name": "build-macos-arm64 / Aggregate release eligibility", "conclusion": "success"},
                ]}
            return {"artifacts": artifacts.get(run, [])}

        return answer

    def test_the_newest_run_whose_linux_qualification_passed_is_chosen(self) -> None:
        api = self.api(
            {3: "failure", 2: "success", 1: "success"},
            {2: [
                {"name": "pgso-linux-arm64-candidate-abc-attempt-1", "expired": False, "created_at": "2026-12-10T09:00:00Z"},
                {"name": "pgso-linux-arm64-candidate-abc-attempt-2", "expired": False, "created_at": "2026-12-10T11:00:00Z"},
                {"name": "pgso-linux-arm64-candidate-abc-attempt-3", "expired": True, "created_at": "2026-12-10T12:00:00Z"},
                {"name": "pgso-linux-arm64-seed-abc-attempt-2", "expired": False, "created_at": "2026-12-10T13:00:00Z"},
            ]},
        )
        self.assertEqual(
            {"run_id": 2, "head_sha": "2222", "artifact": "pgso-linux-arm64-candidate-abc-attempt-2"},
            stale.find_night_profile("o/r", "aarch64-linux", api),
        )

    def test_no_qualified_night_is_an_error(self) -> None:
        with self.assertRaisesRegex(PgsoError, "no qualified nightly profile"):
            stale.find_night_profile("o/r", "aarch64-linux", self.api({1: "failure"}, {}))
        with self.assertRaisesRegex(PgsoError, "no nightly qualification for target"):
            stale.find_night_profile("o/r", "riscv64-linux", self.api({}, {}))


class AlreadyCheckedTests(unittest.TestCase):
    WORKFLOW = PGSO.parents[1] / ".github" / "workflows" / "pgso-stale-linux-arm64.yml"

    def api(self, runs: dict[int, dict[str, str]]):
        def answer(path: str, key: str | None = None) -> object:
            if "/workflows/" in path:
                self.assertIn("event=schedule&head_sha=abc&status=completed", path)
                return {"workflow_runs": [{"id": run} for run in runs]}
            self.assertEqual("jobs", key)
            run = int(path.split("/runs/")[1].split("/")[0])
            return {"jobs": [{"name": name, "conclusion": conclusion} for name, conclusion in runs[run].items()]}

        return answer

    def checked(self, runs: dict[int, dict[str, str]], run_id: int = 99, target: str = "aarch64-linux") -> bool:
        return stale.already_checked("o/r", "abc", run_id, target, api=self.api(runs))

    def test_a_run_that_built_and_reported_counts(self) -> None:
        for result in ("success", "failure"):
            self.assertTrue(self.checked({1: {stale.TARGETS["aarch64-linux"].candidate_job: result, stale.STALE_REPORT_JOB: "success"}}))

    def test_a_run_that_ended_before_it_built_and_reported_does_not_count(self) -> None:
        # The decision failed, so nothing ran; the candidate was cancelled or
        # skipped; or the report failed, so no issue names the result.
        for jobs in (
            {"Decide whether this commit needs a check": "failure", stale.TARGETS["aarch64-linux"].candidate_job: "skipped", stale.STALE_REPORT_JOB: "skipped"},
            {stale.TARGETS["aarch64-linux"].candidate_job: "cancelled", stale.STALE_REPORT_JOB: "success"},
            {stale.TARGETS["aarch64-linux"].candidate_job: "failure", stale.STALE_REPORT_JOB: "failure"},
            {},
        ):
            self.assertFalse(self.checked({1: jobs}), jobs)

    def test_each_target_reads_its_own_workflow_and_job(self) -> None:
        macos = stale.TARGETS["aarch64-macos"]
        paths = []

        def answer(path: str, key: str | None = None) -> object:
            paths.append(path)
            if "/workflows/" in path:
                return {"workflow_runs": [{"id": 1}]}
            return {"jobs": [{"name": macos.candidate_job, "conclusion": "success"}, {"name": stale.STALE_REPORT_JOB, "conclusion": "success"}]}

        self.assertTrue(stale.already_checked("o/r", "abc", 99, "aarch64-macos", api=answer))
        self.assertIn("/workflows/pgso-stale-macos-arm64.yml/", paths[0])
        # A Linux check of the same commit does not count for macOS.
        self.assertFalse(self.checked({1: {LINUX_JOB: "success", stale.STALE_REPORT_JOB: "success"}}, target="aarch64-macos"))

    def test_the_current_run_does_not_count_itself(self) -> None:
        self.assertFalse(self.checked({99: {stale.TARGETS["aarch64-linux"].candidate_job: "success", stale.STALE_REPORT_JOB: "success"}}))

    def test_an_answer_that_cannot_be_read_means_check_again(self) -> None:
        def failing(path: str, key: str | None = None) -> object:
            raise PgsoError("gh api failed with status 502")

        self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=failing))
        self.assertFalse(stale.already_checked("o/r", "abc", 99, "aarch64-linux", api=lambda path, key=None: {"unexpected": []}))

    def test_the_command_prints_only_the_answer(self) -> None:
        original = stale._gh_api
        stdout = io.StringIO()

        def failing(path: str, key: str | None = None) -> object:
            raise PgsoError("gh api failed")

        stale.already_checked.__defaults__ = (failing,)
        try:
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(0, stale.main(["already-checked", "--repo", "o/r", "--sha", "abc", "--run-id", "99"]))
        finally:
            stale.already_checked.__defaults__ = (original,)
        self.assertEqual("false\n", stdout.getvalue())

    def test_the_workflow_decides_with_it_and_runs_when_it_fails(self) -> None:
        text = self.WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('python3 -m scripts.pgso.stale already-checked --repo "$GITHUB_REPOSITORY" --sha "$GITHUB_SHA" --run-id "$GITHUB_RUN_ID" --target aarch64-linux) || checked=false', text)
        self.assertEqual(stale.TARGETS["aarch64-linux"].candidate_job, re.search(r"stale-candidate:\n    name: (.+)\n", text).group(1))
        self.assertEqual(stale.STALE_REPORT_JOB, re.search(r"report:\n    name: (.+)\n", text).group(1))

    def test_each_target_has_its_workflow_with_the_names_it_reads(self) -> None:
        for target, check in stale.TARGETS.items():
            text = (self.WORKFLOW.parent / check.workflow).read_text(encoding="utf-8")
            self.assertEqual(check.candidate_job, re.search(r"stale-candidate:\n    name: (.+)\n", text).group(1), target)
            self.assertEqual(stale.STALE_REPORT_JOB, re.search(r"report:\n    name: (.+)\n", text).group(1), target)
            calls = {}
            for call in text.split("python3 -m scripts.pgso.stale ")[1:]:
                command, rest = re.split(r"\s", call, maxsplit=1)
                calls[command] = rest.split("\n      - ")[0]
            self.assertEqual({"already-checked", "find-profile", "candidate", "report"}, set(calls), target)
            for command, call in calls.items():
                self.assertIn(f"--target {target}", call, (target, command))


class GhApiTests(unittest.TestCase):
    def test_every_page_of_a_listing_is_joined(self) -> None:
        pages = json.dumps([{"total_count": 3, "jobs": [{"id": 1}, {"id": 2}]}, {"total_count": 3, "jobs": [{"id": 3}]}])
        calls = []

        def run_gh(args, stdin):
            calls.append(list(args))
            return pages

        original = stale.release_dry_run.run_gh
        stale.release_dry_run.run_gh = run_gh
        try:
            self.assertEqual({"jobs": [{"id": 1}, {"id": 2}, {"id": 3}]}, stale._gh_api("repos/o/r/actions/runs/1/jobs", key="jobs"))
        finally:
            stale.release_dry_run.run_gh = original
        self.assertEqual([["api", "--paginate", "--slurp", "repos/o/r/actions/runs/1/jobs"]], calls)


TITLE = stale.TARGETS["aarch64-linux"].issue_title


class ReportTests(unittest.TestCase):
    def test_each_target_reports_on_its_own_issue(self) -> None:
        titles = [check.issue_title for check in stale.TARGETS.values()]
        self.assertEqual(len(titles), len(set(titles)))
        calls = []

        def gh(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": 7, "title": TITLE}])
            return ""

        # A macOS pass leaves the Linux issue open.
        self.assertEqual("nothing to report", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-macos", gh=gh))
        self.assertNotIn(["issue", "close", "7", "--repo", "o/r"], calls)
        stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-macos", gh=gh)
        self.assertIn(["issue", "create", "--repo", "o/r", "--title", stale.TARGETS["aarch64-macos"].issue_title, "--body-file", "-"], calls)

    def gh(self, open_issues: list[int]):
        calls: list[list[str]] = []

        def run(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": number, "title": TITLE} for number in open_issues]
                                  + [{"number": 99, "title": TITLE + " (old)"}])
            return ""

        return run, calls

    def test_a_failure_opens_the_issue_or_comments_on_it(self) -> None:
        gh, calls = self.gh([])
        self.assertEqual("opened an issue", stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))
        self.assertIn(["issue", "create", "--repo", "o/r", "--title", TITLE, "--body-file", "-"], calls)
        gh, calls = self.gh([7])
        self.assertEqual("commented on #7", stale.report("failure", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))

    def test_a_pass_closes_the_open_issue(self) -> None:
        gh, calls = self.gh([7])
        self.assertEqual("closed #7", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))
        self.assertIn(["issue", "close", "7", "--repo", "o/r"], calls)
        gh, _ = self.gh([])
        self.assertEqual("nothing to report", stale.report("success", repo="o/r", run_url="u", commit="c", target="aarch64-linux", gh=gh))


if __name__ == "__main__":
    unittest.main()
