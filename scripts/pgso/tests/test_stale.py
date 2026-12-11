from __future__ import annotations

import hashlib
import inspect
import json
import pathlib
import tempfile
import unittest

from scripts.pgso import pipeline, stale
from scripts.pgso.model import PgsoError

PGSO = pathlib.Path(__file__).resolve().parents[1]


def mismatch(name: str, kind: str = "control flow", which: str = "hash") -> str:
    return f"warning: /tmp/fx.bc: function {kind} change detected ({which} mismatch) {name} Hash = 1234"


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
        passing = sorted(path.name for path in PGSO.glob("*.py") if "stderr_check=" in path.read_text(encoding="utf-8"))
        self.assertEqual(["stale.py"], passing)


def night_artifact(root: pathlib.Path, *, target: str = "aarch64-linux", status: str = "passed", profile_sha256: str | None = None) -> pathlib.Path:
    (root / "profiles").mkdir(parents=True)
    (root / "logs").mkdir()
    profile = b"profile bytes"
    (root / "profiles" / "merged.profdata").write_bytes(profile)
    for name in stale.NIGHT_LISTS:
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
        self.assertEqual(set(stale.NIGHT_LISTS), set(night.lists))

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


class ReportTests(unittest.TestCase):
    def gh(self, open_issues: list[int]):
        calls: list[list[str]] = []

        def run(args, stdin):
            calls.append(list(args))
            if args[:2] == ["issue", "list"]:
                return json.dumps([{"number": number, "title": stale.STALE_ISSUE_TITLE} for number in open_issues]
                                  + [{"number": 99, "title": stale.STALE_ISSUE_TITLE + " (old)"}])
            return ""

        return run, calls

    def test_a_failure_opens_the_issue_or_comments_on_it(self) -> None:
        gh, calls = self.gh([])
        self.assertEqual("opened an issue", stale.report("failure", repo="o/r", run_url="u", commit="c", gh=gh))
        self.assertIn(["issue", "create", "--repo", "o/r", "--title", stale.STALE_ISSUE_TITLE, "--body-file", "-"], calls)
        gh, calls = self.gh([7])
        self.assertEqual("commented on #7", stale.report("failure", repo="o/r", run_url="u", commit="c", gh=gh))

    def test_a_pass_closes_the_open_issue(self) -> None:
        gh, calls = self.gh([7])
        self.assertEqual("closed #7", stale.report("success", repo="o/r", run_url="u", commit="c", gh=gh))
        self.assertIn(["issue", "close", "7", "--repo", "o/r"], calls)
        gh, _ = self.gh([])
        self.assertEqual("nothing to report", stale.report("success", repo="o/r", run_url="u", commit="c", gh=gh))


if __name__ == "__main__":
    unittest.main()
