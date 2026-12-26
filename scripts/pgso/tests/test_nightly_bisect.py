from __future__ import annotations

import contextlib
import io
import json
import pathlib
import re
import sys
import tempfile
import unittest

from scripts.pgso import nightly_bisect, stale
from scripts.pgso.nightly_bisect import BAD, GOOD, SKIP
from scripts.pgso.model import PgsoError
from scripts.tests.git_env import run_git
from scripts.tests.workflow_text import run_script, step_index, trigger_blocks, workflow_jobs, workflow_step


def shas(count: int) -> list[str]:
    return [f"{index:040x}" for index in range(count)]


def run_bisect(commits: list[str], verdict, width: int) -> tuple[nightly_bisect.Plan, int, int]:
    """Runs plan rounds against `verdict(index)` until it stops. Returns the
    last plan, the rounds, and the probes."""
    results: dict[str, str] = {}
    rounds = probes = 0
    while True:
        outcome = nightly_bisect.plan(commits, results, width)
        if outcome.status != "probe":
            return outcome, rounds, probes
        if not outcome.probes or len(outcome.probes) > width:
            raise AssertionError(outcome)
        if set(outcome.probes) & set(results):
            raise AssertionError("a commit is probed twice")
        rounds += 1
        probes += len(outcome.probes)
        for sha in outcome.probes:
            results[sha] = verdict(commits.index(sha))


class PlanTests(unittest.TestCase):
    def test_every_first_bad_commit_is_found_within_the_round_bound(self) -> None:
        for size in (2, 3, 4, 7, 12, 40, 129):
            commits = shas(size)
            for width in (1, 2, 4, 7):
                # The first round also probes both ends; each round after it
                # cuts the open commits into width + 1 parts.
                bound = nightly_bisect.round_bound(size, width)
                for first_bad in range(1, size):
                    outcome, rounds, _ = run_bisect(commits, lambda index: BAD if index >= first_bad else GOOD, width)
                    self.assertEqual(("found", commits[first_bad], commits[first_bad - 1]), (outcome.status, outcome.first_bad, outcome.last_good), (size, width, first_bad))
                    self.assertLessEqual(rounds, bound, (size, width, first_bad))

    def test_the_first_round_probes_both_ends_and_spreads_the_rest(self) -> None:
        commits = shas(12)
        first = nightly_bisect.plan(commits, {}, 4)
        self.assertEqual(("probe", (commits[11], commits[0], commits[3], commits[7])), (first.status, first.probes))
        # A width of one probes the bad end first, then the good end.
        self.assertEqual((commits[11],), nightly_bisect.plan(commits, {}, 1).probes)
        self.assertEqual((commits[0],), nightly_bisect.plan(commits, {commits[11]: BAD}, 1).probes)

    def test_a_later_round_cuts_the_open_commits_into_equal_parts(self) -> None:
        commits = shas(12)
        results = {commits[0]: GOOD, commits[11]: BAD}
        self.assertEqual(tuple(commits[index] for index in (2, 4, 6, 8)), nightly_bisect.plan(commits, results, 4).probes)
        results |= {commits[4]: GOOD, commits[6]: BAD}
        self.assertEqual((commits[5],), nightly_bisect.plan(commits, results, 4).probes)

    def test_a_mode_that_does_not_see_the_failure_says_so(self) -> None:
        commits = shas(10)
        self.assertEqual("not-reproduced", run_bisect(commits, lambda index: GOOD, 4)[0].status)
        self.assertEqual("good-is-bad", run_bisect(commits, lambda index: BAD, 4)[0].status)
        self.assertEqual("endpoint-unknown", run_bisect(commits, lambda index: SKIP if index == 0 else BAD, 4)[0].status)
        self.assertEqual("endpoint-unknown", nightly_bisect.plan(commits, {commits[0]: GOOD, commits[9]: SKIP}, 4).status)

    def test_skipped_commits_are_never_probed_again_and_can_leave_suspects(self) -> None:
        commits = shas(10)
        # 5 is the first bad commit, and 3 and 4 cannot be probed.
        outcome, _, _ = run_bisect(commits, lambda index: SKIP if index in (3, 4) else (BAD if index >= 5 else GOOD), 2)
        self.assertEqual(("ambiguous", commits[2], (commits[3], commits[4], commits[5])), (outcome.status, outcome.last_good, outcome.suspects))
        # A skip after the first bad commit does not hide it.
        outcome, _, _ = run_bisect(commits, lambda index: SKIP if index == 7 else (BAD if index >= 5 else GOOD), 3)
        self.assertEqual(("found", commits[5]), (outcome.status, outcome.first_bad))

    def test_a_good_commit_after_a_bad_one_is_inconsistent_not_found(self) -> None:
        # The gate's case: 41 commits, the true first bad one is 30, and
        # commit 13 fails once by chance in round 1, while 26 passes.
        commits = shas(41)
        flaked = set()

        def verdict(index: int) -> str:
            if index == 13 and index not in flaked:
                flaked.add(index)
                return BAD
            return BAD if index >= 30 else GOOD

        outcome, rounds, _ = run_bisect(commits, verdict, 4)
        self.assertEqual("inconsistent", outcome.status)
        self.assertEqual(1, rounds)
        self.assertEqual((commits[13], commits[26]), outcome.conflicts)
        self.assertEqual(commits[13], outcome.first_bad)

    def test_every_disagreeing_verdict_is_listed(self) -> None:
        commits = shas(10)
        results = {commits[0]: GOOD, commits[9]: BAD, commits[2]: BAD, commits[4]: BAD, commits[5]: GOOD, commits[7]: GOOD, commits[8]: BAD}
        found = nightly_bisect.plan(commits, results, 4)
        self.assertEqual(("inconsistent", (commits[2], commits[4], commits[5], commits[7])), (found.status, found.conflicts))

    def test_a_range_too_long_for_the_rounds_is_refused_before_any_probe(self) -> None:
        nightly_bisect.check_rounds(shas(2000), 4)
        with self.assertRaisesRegex(PgsoError, "raise the width"):
            nightly_bisect.check_rounds(shas(2000), 1)
        with self.assertRaisesRegex(PgsoError, "width"):
            nightly_bisect.check_rounds(shas(3), 0)

    def test_bad_input_is_refused(self) -> None:
        commits = shas(4)
        for width in (0, nightly_bisect.MAX_WIDTH + 1):
            with self.assertRaisesRegex(PgsoError, "width"):
                nightly_bisect.plan(commits, {}, width)
        with self.assertRaisesRegex(PgsoError, "good commit and a bad commit"):
            nightly_bisect.plan(commits[:1], {}, 4)
        with self.assertRaisesRegex(PgsoError, "twice"):
            nightly_bisect.plan([commits[0], commits[0]], {}, 4)
        with self.assertRaisesRegex(PgsoError, "outside the range"):
            nightly_bisect.plan(commits, {"f" * 40: GOOD}, 4)
        with self.assertRaisesRegex(PgsoError, "unknown verdict"):
            nightly_bisect.plan(commits, {commits[1]: "flaky"}, 4)


class FilesTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)

    def write(self, name: str, value: object) -> None:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(value), encoding="utf-8")

    def test_results_are_read_from_every_artifact_folder(self) -> None:
        commits = shas(3)
        self.write("pgso-bisect-result-a/result.json", {"sha": commits[1], "verdict": GOOD})
        self.write("pgso-bisect-result-b/result.json", {"sha": commits[2], "verdict": BAD})
        self.assertEqual({commits[1]: GOOD, commits[2]: BAD}, nightly_bisect.read_results(self.root))

    def test_each_verdicts_reason_is_kept(self) -> None:
        self.write("a/result.json", {"sha": "1" * 40, "verdict": BAD, "reason": "the candidate failed its smoke test"})
        self.write("b/result.json", {"sha": "2" * 40, "verdict": GOOD})
        self.assertEqual(
            {"1" * 40: nightly_bisect.Verdict(BAD, "the candidate failed its smoke test"), "2" * 40: nightly_bisect.Verdict(GOOD, "")},
            nightly_bisect.read_verdicts(self.root),
        )

    def test_two_verdicts_that_disagree_make_a_skip(self) -> None:
        self.write("a/result.json", {"sha": "1" * 40, "verdict": GOOD})
        self.write("b/result.json", {"sha": "1" * 40, "verdict": BAD})
        self.assertEqual({"1" * 40: SKIP}, nightly_bisect.read_results(self.root))

    def test_a_bad_verdict_file_is_refused(self) -> None:
        self.write("a/result.json", {"sha": "1" * 40, "verdict": "maybe"})
        with self.assertRaisesRegex(PgsoError, "not a sha and a verdict"):
            nightly_bisect.read_results(self.root)

    def test_a_planned_commit_with_no_verdict_is_skip(self) -> None:
        commits = shas(10)
        self.write("plans/round-1/plan.json", {"status": "probe", "probes": [commits[9], commits[0], commits[3], commits[6]]})
        self.write("results/a/result.json", {"sha": commits[9], "verdict": BAD})
        self.write("results/b/result.json", {"sha": commits[0], "verdict": GOOD})
        self.write("results/c/result.json", {"sha": commits[3], "verdict": GOOD})
        results = nightly_bisect.with_lost_probes(nightly_bisect.read_results(self.root / "results"), nightly_bisect.read_planned(self.root / "plans"))
        self.assertEqual(SKIP, results[commits[6]])
        # The lost probe is never planned again.
        self.assertNotIn(commits[6], nightly_bisect.plan(commits, results, 4).probes)
        self.assertEqual({commits[0]: GOOD}, nightly_bisect.with_lost_probes({commits[0]: GOOD}, {commits[0]}))

    def test_the_range_must_be_commit_ids(self) -> None:
        self.write("commits.json", shas(3))
        self.assertEqual(shas(3), nightly_bisect.read_commits(self.root / "commits.json"))
        self.write("commits.json", ["main"])
        with self.assertRaisesRegex(PgsoError, "not a list of commit ids"):
            nightly_bisect.read_commits(self.root / "commits.json")


class RangeTests(unittest.TestCase):
    def git(self, line: list[str]):
        def run(args):
            if args[0] == "rev-parse":
                ref = args[2].removesuffix("^{commit}")
                return {"good": line[-1], "bad": line[0]}.get(ref, ref) + "\n"
            self.assertEqual(["rev-list", "--first-parent", "refs/remotes/origin/main", "--"], list(args))
            return "\n".join(line) + "\n"

        return run

    def test_the_range_is_the_first_parent_line_oldest_first(self) -> None:
        line = ["d" * 40, "c" * 40, "b" * 40, "a" * 40, "9" * 40]
        self.assertEqual(["a" * 40, "b" * 40, "c" * 40], nightly_bisect.first_parent_range("a" * 40, "c" * 40, self.git(line)))

    def test_a_good_commit_off_the_line_is_refused(self) -> None:
        with self.assertRaisesRegex(PgsoError, "not on the first-parent line"):
            nightly_bisect.first_parent_range("e" * 40, "bad", self.git(["c" * 40, "b" * 40]))
        with self.assertRaisesRegex(PgsoError, "the same"):
            nightly_bisect.first_parent_range("c" * 40, "bad", self.git(["c" * 40, "b" * 40]))

    def test_a_bad_commit_off_main_or_invalid_ref_is_refused(self) -> None:
        main_line = ["c" * 40, "b" * 40, "a" * 40]
        with self.assertRaisesRegex(PgsoError, "not on refs/remotes/origin/main's first-parent line"):
            nightly_bisect.first_parent_range("a" * 40, "f" * 40, self.git(main_line))
        for bad_ref in ("", "--all", "-n"):
            with self.subTest(bad_ref=bad_ref), self.assertRaisesRegex(PgsoError, "invalid"):
                nightly_bisect.first_parent_range(bad_ref, "c" * 40, self.git(main_line))
            with self.subTest(bad_ref=bad_ref), self.assertRaisesRegex(PgsoError, "invalid"):
                nightly_bisect.first_parent_range("a" * 40, bad_ref, self.git(main_line))

    def test_real_git_repo_accepts_only_main_first_parent_commits(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            repo = pathlib.Path(temp)
            run_git(repo, "init", "-b", "main")
            for key, value in (
                ("user.name", "Test"),
                ("user.email", "test@example.com"),
                ("commit.gpgsign", "false"),
            ):
                run_git(repo, "config", key, value)
            (repo / "f").write_text("1\n", encoding="utf-8")
            run_git(repo, "add", "f")
            run_git(repo, "commit", "-m", "m1")
            m1 = run_git(repo, "rev-parse", "HEAD").strip()

            (repo / "f").write_text("2\n", encoding="utf-8")
            run_git(repo, "commit", "-am", "m2")
            m2 = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "-b", "side")
            (repo / "s").write_text("s\n", encoding="utf-8")
            run_git(repo, "add", "s")
            run_git(repo, "commit", "-m", "side")
            side = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "main")
            run_git(repo, "merge", "--no-ff", "side", "-m", "m3")
            m3 = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "-b", "topic")
            (repo / "t").write_text("t\n", encoding="utf-8")
            run_git(repo, "add", "t")
            run_git(repo, "commit", "-m", "topic")
            topic = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "main")
            run_git(repo, "update-ref", "refs/remotes/origin/main", m3)
            run_git(repo, "update-ref", "refs/tags/origin/main", topic)
            run_git(repo, "update-ref", "refs/heads/origin/main", topic)

            def git(args):
                return run_git(repo, *args)

            self.assertEqual([m1, m2, m3], nightly_bisect.first_parent_range(m1, m3, git))
            for good, bad in ((m2, topic), (m2, side), (side, m3), (m3, m1)):
                with self.subTest(good=good, bad=bad), self.assertRaises(PgsoError):
                    nightly_bisect.first_parent_range(good, bad, git)


class DownloadTests(unittest.TestCase):
    def test_plans_and_verdicts_download_only_when_the_run_has_them(self) -> None:
        for names, expected in (
            ("pgso-bisect-commits\n", []),
            ("pgso-bisect-commits\npgso-bisect-result-abc\npgso-bisect-plan-round-1\npgso-bisect-evidence-abc\n", ["pgso-bisect-result-*", "pgso-bisect-plan-round-*"]),
        ):
            calls = []

            def gh(args, stdin):
                calls.append(list(args))
                return names if args[0] == "api" else ""

            with tempfile.TemporaryDirectory() as temp:
                nightly_bisect.download("o/r", "7", pathlib.Path(temp), gh)
                self.assertTrue((pathlib.Path(temp) / "results").is_dir() and (pathlib.Path(temp) / "plans").is_dir())
            self.assertEqual(["run", "download", "7", "--repo", "o/r", "--name", "pgso-bisect-commits"], calls[0][:7])
            self.assertEqual(expected, [call[call.index("--pattern") + 1] for call in calls if "--pattern" in call])


WORKFLOWS = pathlib.Path(__file__).resolve().parents[3] / ".github" / "workflows"


class ModuleNameTests(unittest.TestCase):
    def test_no_pgso_module_hides_a_standard_library_module(self) -> None:
        # scripts/pgso/ir_size.py runs as a script, so its folder comes first
        # on the import path: a scripts/pgso/bisect.py would hide the
        # standard bisect module from it and break the PGSO build.
        folder = pathlib.Path(nightly_bisect.__file__).parent
        self.assertEqual([], sorted(path.name for path in folder.glob("*.py") if path.stem in sys.stdlib_module_names))


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.dispatch = (WORKFLOWS / "pgso-bisect.yml").read_text(encoding="utf-8")
        self.round = (WORKFLOWS / "pgso-bisect-round.yml").read_text(encoding="utf-8")

    def test_the_dispatch_chains_every_round_then_reports(self) -> None:
        self.assertEqual(nightly_bisect.ROUNDS, self.dispatch.count("uses: ./.github/workflows/pgso-bisect-round.yml"))
        self.assertIn("  round-1:\n    needs: prepare\n", self.dispatch)
        for number in range(2, nightly_bisect.ROUNDS + 1):
            self.assertIn(f"  round-{number}:\n    needs: [prepare, round-{number - 1}]\n", self.dispatch)
            self.assertIn(f"      round: {number}\n", self.dispatch)
        self.assertIn(f"    needs: [prepare, round-{nightly_bisect.ROUNDS}]\n    if: {RUN_WHILE_PREPARED}\n", self.dispatch)

    def test_a_failed_round_does_not_end_the_bisect_but_a_cancel_does(self) -> None:
        # Each round and the report run when the range was found and the run
        # is not cancelled, whatever the round before them did.
        self.assertIn(f"  round-1:\n    needs: prepare\n    if: {RUN_WHILE_PREPARED}\n", self.dispatch)
        for number in range(2, nightly_bisect.ROUNDS + 1):
            self.assertIn(f"  round-{number}:\n    needs: [prepare, round-{number - 1}]\n    if: {RUN_WHILE_PREPARED}\n", self.dispatch)
        self.assertEqual(nightly_bisect.ROUNDS + 1, self.dispatch.count(f"    if: {RUN_WHILE_PREPARED}\n"))
        self.assertNotIn("always()", self.dispatch)
        self.assertNotIn(f"round-{nightly_bisect.ROUNDS + 1}:", self.dispatch)

    def test_it_runs_only_on_request(self) -> None:
        self.assertEqual(["workflow_dispatch"], list(trigger_blocks(self.dispatch)))
        self.assertEqual(["workflow_call"], list(trigger_blocks(self.round)))

    def test_the_trigger_read_sees_every_form_of_on(self) -> None:
        # The triggers are not only the text between `\non:\n` and
        # `\npermissions:`. A trigger that only a whole-line read sees as one
        # is refused instead of dropped.
        self.assertEqual(["workflow_dispatch", "push"], list(trigger_blocks("on: # manual\n  workflow_dispatch:\n  push: # main\n    branches: [main]\njobs:\n")))
        for bad in ("on: [workflow_dispatch, push]\n", "on:\n  workflow_dispatch:\n  push:#main\n", "on:\n  - push\n", 'on:\n  "push":\n', "on:\n"):
            with self.subTest(bad=bad), self.assertRaises(AssertionError):
                trigger_blocks(bad + "jobs:\n")

    def test_the_artifacts_have_the_names_the_planner_reads(self) -> None:
        self.assertIn(f"name: {nightly_bisect.COMMITS_ARTIFACT}\n", self.dispatch)
        self.assertIn(f"name: {nightly_bisect.RESULT_PREFIX}${{{{ matrix.sha }}}}\n", self.round)
        self.assertIn(f"name: {nightly_bisect.PLAN_PREFIX}${{{{ inputs.round }}}}\n", self.round)
        self.assertIn('--plans "$RUNNER_TEMP/bisect/plans"', self.round)
        self.assertIn('--plans "$RUNNER_TEMP/bisect/plans"', self.dispatch)

    def test_each_probe_writes_its_verdict_with_the_planner(self) -> None:
        self.assertIn("python3 -m scripts.pgso.nightly_bisect verdict --sha", self.round)
        self.assertIn(f"name: {nightly_bisect.EVIDENCE_PREFIX}${{{{ matrix.sha }}}}\n", self.round)
        # The build and the scenario write their exit status as their last
        # act, so a step stopped by its time limit leaves none.
        for step in ("build", "scenario"):
            self.assertIn(f'printf \'%s\\n\' "$status" > "$RUNNER_TEMP/{step}.status"\n          exit "$status"', self.round)
            self.assertIn(f'--{step}-status "$RUNNER_TEMP/{step}.status"', self.round)
        self.assertIn("    needs: plan\n    if: needs.plan.outputs.status == 'probe'\n", self.round)
        self.assertIn("      max-parallel: ${{ inputs.width }}\n", self.round)

    def test_prepare_refreshes_origin_main_before_listing_commits(self) -> None:
        fetch_cmd = 'timeout 60 git fetch --no-tags origin "+refs/heads/main:refs/remotes/origin/main"'
        for text, job_name in (
            (self.dispatch, "prepare"),
            ((WORKFLOWS.parent / "release-draft" / "release.yml").read_text(encoding="utf-8"), "bisect-prepare"),
        ):
            with self.subTest(job=job_name):
                job = workflow_jobs(text)[job_name]
                checkout_line = "      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4\n"
                list_line = "      - name: List the first-parent commits from good to bad\n"
                self.assertLess(step_index(job, checkout_line), step_index(job, list_line))
                script = run_script(workflow_step(job, list_line), "        ")
                lines = [line.strip() for line in script.splitlines()]
                self.assertIn("set -euo pipefail", lines)
                fetch_idx = lines.index(fetch_cmd)
                commits_idx = next(
                    i for i, line in enumerate(lines) if line.startswith("python3 -m scripts.pgso.nightly_bisect commits ")
                )
                self.assertLess(fetch_idx, commits_idx)


RUN_WHILE_PREPARED = "${{ !cancelled() && needs.prepare.result == 'success' }}"


def verdict(**changes) -> nightly_bisect.Verdict:
    steps = dict(
        mode="stale-candidate", ready=True, setup="success", deps="skipped", night="success",
        build="success", build_status="0", build_log="", smoke="success", scenario="skipped", scenario_status=None, scenario_log="",
    )
    return nightly_bisect.probe_verdict(**(steps | changes))


class VerdictTests(unittest.TestCase):
    def test_a_probe_that_passes_is_good(self) -> None:
        self.assertEqual(GOOD, verdict().verdict)
        self.assertEqual(GOOD, verdict(mode="single-scenario", deps="success", scenario="success", scenario_status="0").verdict)

    def test_a_step_stopped_before_it_ended_is_skip(self) -> None:
        # A cancelled build, or one its 90-minute limit stopped before it
        # wrote its status, says nothing about the commit.
        for changes in ({"build": "cancelled", "build_status": None}, {"build": "failure", "build_status": None}, {"smoke": "cancelled"}):
            self.assertEqual(SKIP, verdict(**changes).verdict, changes)
        for changes in ({"scenario": "cancelled"}, {"scenario": "failure", "scenario_status": None}):
            self.assertEqual(SKIP, verdict(mode="single-scenario", deps="success", **changes).verdict, changes)
        self.assertIn("did not finish", verdict(build="failure", build_status=None).reason)

    def test_what_did_not_install_or_cannot_be_judged_is_skip(self) -> None:
        self.assertEqual("the commit predates the stale-profile path", verdict(ready=False).reason)
        for changes in ({"setup": "failure"}, {"night": "failure"}, {"mode": "single-scenario", "deps": "failure"}):
            self.assertEqual(SKIP, verdict(**changes).verdict, changes)
        # A commit older than the current share rule prints the old words.
        self.assertEqual(SKIP, verdict(build="failure", build_status="1", build_log="pgso stale: 2,000 of 15,000 profiled functions no longer match the night's profile").verdict)
        self.assertEqual(SKIP, verdict(mode="single-scenario", deps="success", scenario="failure", scenario_status="1", scenario_log="error: unknown behavior scenario: x").verdict)

    def test_the_share_error_stale_prints_is_skip(self) -> None:
        # The real error from the stale-profile check, not a copy of its words.
        drifted = stale.StaleRecords(frozenset(), frozenset(f"f{index}" for index in range(11)), frozenset())
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()), self.assertRaises(PgsoError) as raised:
            drifted.check_share(100)
        found = verdict(build="failure", build_status="1", build_log=f"[pgso] command started: profile use\npgso stale: {raised.exception}\n")
        self.assertEqual((SKIP, "the code drifted past the stale-profile limit"), (found.verdict, found.reason))

    def test_a_failed_build_is_bad_and_says_why_even_for_a_network_error(self) -> None:
        # A network error inside the build cannot be told apart from a real
        # failure, so it stays bad, with the line a person needs to see.
        network = verdict(build="failure", build_status="1", build_log="[pgso] command started: zig build\nerror: unable to connect to ziglang.org: ConnectionTimedOut\n")
        self.assertEqual(BAD, network.verdict)
        self.assertIn("error: unable to connect to ziglang.org: ConnectionTimedOut", network.reason)
        ceiling = verdict(build="failure", build_status="1", build_log="[pgso] command passed\npgso stale: artifact size 8.340004 MiB exceeds 8.000 MiB ceiling\n")
        self.assertEqual("the candidate build or its gates failed: pgso stale: artifact size 8.340004 MiB exceeds 8.000 MiB ceiling", ceiling.reason)
        self.assertEqual(BAD, verdict(smoke="failure").verdict)
        failed = verdict(mode="single-scenario", deps="success", scenario="failure", scenario_status="1", scenario_log="tui-resume.test.ts: 1 fail\n")
        self.assertEqual((BAD, "the scenario failed: tui-resume.test.ts: 1 fail"), (failed.verdict, failed.reason))

    def test_the_command_reads_the_status_files_and_writes_the_verdict(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "build.log").write_text("pgso stale: artifact size 8.3 MiB exceeds 8.000 MiB ceiling\n")
            (root / "build.status").write_text("1\n")
            argv = ["verdict", "--sha", "a" * 40, "--mode", "stale-candidate", "--ready", "true", "--setup", "success", "--night", "success",
                    "--build", "failure", "--smoke", "skipped", "--build-status", str(root / "build.status"), "--build-log", str(root / "build.log"),
                    "--scenario-status", str(root / "scenario.status"), "--scenario-log", str(root / "scenario.log"), "--output", str(root / "verdict" / "result.json")]
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(0, nightly_bisect.main(argv))
            record = json.loads((root / "verdict" / "result.json").read_text())
            self.assertEqual(("a" * 40, BAD), (record["sha"], record["verdict"]))
            self.assertIn("exceeds 8.000 MiB ceiling", record["reason"])
            # With no status file, the build was stopped: skip.
            (root / "build.status").unlink()
            with contextlib.redirect_stdout(io.StringIO()):
                nightly_bisect.main(argv)
            self.assertEqual(SKIP, json.loads((root / "verdict" / "result.json").read_text())["verdict"])


class ReportTests(unittest.TestCase):
    def gh(self, answer: str):
        def run(args, stdin):
            self.assertEqual(["api", f"repos/o/r/commits/{shas(4)[2]}/pulls"], list(args))
            return answer

        return run

    def test_a_found_commit_names_the_pull_request_that_merged_it(self) -> None:
        commits = shas(4)
        results = {commits[0]: GOOD, commits[1]: GOOD, commits[2]: BAD, commits[3]: BAD}
        pulls = json.dumps([{"number": 12, "title": "Break it", "html_url": "https://example.com/12", "merged_at": "2026-12-11T00:00:00Z"}])
        found, text = nightly_bisect.report(commits, results, 4, "o/r", self.gh(pulls))
        self.assertTrue(found)
        self.assertIn(f"First bad commit: `{commits[2]}`", text)
        self.assertIn("Merged by: #12 Break it (https://example.com/12)", text)
        self.assertIn("Probes: 2 good, 2 bad, 0 skip.", text)

    def test_the_first_bad_line_names_the_reason_and_the_evidence(self) -> None:
        commits = shas(4)
        results = {commits[0]: GOOD, commits[1]: GOOD, commits[2]: BAD, commits[3]: BAD}
        reasons = {commits[2]: "the candidate build or its gates failed: pgso stale: artifact size 8.3 MiB exceeds 8.000 MiB ceiling", commits[1]: "passed"}
        _, text = nightly_bisect.report(commits, results, 4, "o/r", self.gh("[]"), reasons=reasons)
        self.assertIn(
            f"First bad commit: `{commits[2]}`: bad, the candidate build or its gates failed: pgso stale: artifact size 8.3 MiB exceeds"
            f" 8.000 MiB ceiling (evidence: `pgso-bisect-evidence-{commits[2]}`)",
            text,
        )
        self.assertIn(f"Last good commit: `{commits[1]}`: good, passed (evidence: `pgso-bisect-evidence-{commits[1]}`)", text)

    def test_an_inconsistent_bisect_lists_the_disagreeing_verdicts_and_fails(self) -> None:
        commits = shas(41)
        results = {commits[0]: GOOD, commits[40]: BAD, commits[13]: BAD, commits[26]: GOOD}
        reasons = {commits[13]: "the candidate failed its smoke test", commits[26]: "passed"}
        found, text = nightly_bisect.report(commits, results, 4, "o/r", self.gh("[]"), reasons=reasons)
        self.assertFalse(found)
        self.assertIn("## PGSO bisect: inconsistent", text)
        self.assertIn(f"- `{commits[13]}`: bad, the candidate failed its smoke test (evidence: `pgso-bisect-evidence-{commits[13]}`)", text)
        self.assertIn(f"- `{commits[26]}`: good, passed", text)
        self.assertNotIn("First bad commit", text)
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "commits.json").write_text(json.dumps(commits))
            for sha in results:
                (root / "results" / sha).mkdir(parents=True)
                (root / "results" / sha / "result.json").write_text(json.dumps({"sha": sha, "verdict": results[sha], "reason": reasons.get(sha, "")}))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                status = nightly_bisect.main(["report", "--commits", str(root / "commits.json"), "--results", str(root / "results"), "--width", "4", "--repo", "o/r"])
            self.assertEqual(1, status)
            self.assertIn("the candidate failed its smoke test", out.getvalue())

    def test_an_unfinished_or_unreproduced_bisect_is_not_found(self) -> None:
        commits = shas(4)
        found, text = nightly_bisect.report(commits, {commits[3]: GOOD}, 4, "o/r", self.gh("[]"))
        self.assertFalse(found)
        self.assertIn("does not see the failure", text)
        found, text = nightly_bisect.report(commits, {}, 4, "o/r", self.gh("[]"))
        self.assertFalse(found)
        self.assertIn("rounds ran out", text)


if __name__ == "__main__":
    unittest.main()
