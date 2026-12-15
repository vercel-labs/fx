from __future__ import annotations

import contextlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
import zipfile

from scripts import pgso_size_estimate as estimator
from scripts.pgso import linux, macos
from scripts.pgso.model import MIB, PREFERRED_HEADROOM_MIB
from scripts.pgso_size_estimate import EstimateError, Evidence, TARGETS_BY_NAME, estimate, parse_manifest
from scripts.tests.workflow_text import (
    comment_out,
    has_line,
    permissions_entries,
    step_index,
    step_start,
    workflow_job,
    workflow_jobs,
    workflow_step,
)

ESTIMATE_STEP = "      - name: Estimate the PGSO size\n"


def estimate_step(workflow: str) -> str:
    """The text of the PGSO size estimate step, up to the next step, named or
    not, or the end of its job."""
    return workflow_step(workflow, ESTIMATE_STEP)


def permissions_grant_actions_read(text: str, indent: str) -> bool | None:
    """Whether the `permissions:` key at `indent` in `text` lets a job read
    Actions artifacts, or None when `text` has no such key. The key is read
    with permissions_entries, which raises on a block YAML refuses. Its block
    must set `actions: read` or `actions: write`, which GitHub counts as read
    too, and a one-line value grants it only as `read-all` or `write-all`."""
    entries = permissions_entries(text, indent)
    if entries is None:
        return None
    if "" in entries:
        return entries[""] in ("read-all", "write-all")
    return entries.get("actions") in ("read", "write")


def estimate_job_reads_actions(workflow: str) -> bool:
    """Whether the job that runs the PGSO size estimate may read Actions
    artifacts. As GitHub reads it, the job's own `permissions:` block, when it
    has one, replaces the workflow's, so the workflow's block counts only for
    a job with none. A comment, the same line under another key, or the
    permission of another job does not count."""
    jobs = [body for body in workflow_jobs(workflow).values() if step_start(body, ESTIMATE_STEP) != -1]
    if len(jobs) != 1:
        raise AssertionError(f"expected one job with the estimate step, found {len(jobs)}")
    own = permissions_grant_actions_read(jobs[0], "    ")
    if own is not None:
        return own
    return permissions_grant_actions_read(workflow, "") is True

REPO = "vercel-labs/fx"
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
RUN_ID = 48504235007
RUN_SHA = "9d2a01d509b7af3d6a741724ef3d0457126a0ca7"
NIGHT_SHA = "1" * 40

# The Dec 10, 2026 nightly: each control is the ReleaseSafe size Binary Size
# measured for that commit, byte for byte.
NIGHT = {
    "aarch64-macos": (8_038_080, 15_058_000),
    "aarch64-linux": (8_065_920, 15_216_696),
    "x86_64-linux": (10_827_680, 18_115_008),
}


def manifest(target: str, *, sha: str = NIGHT_SHA, met: object = True, **changes: object) -> dict[str, object]:
    candidate, control = NIGHT[target]
    record: dict[str, object] = {
        "evidence": {
            "identity": {"source_sha": sha, "target": target},
            "artifacts": {
                "candidate": {"size": {"size_bytes": candidate, "preferred_headroom_met": met}},
                "control": {"size_bytes": control},
            },
        }
    }
    for path, value in changes.items():
        node = record
        *parents, last = path.split("__")
        for key in parents:
            node = node[key]
        node[last] = value
    return record


def zipped(content: dict[str, object] | bytes, name: str = "manifest.json") -> bytes:
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        archive.writestr(name, content if isinstance(content, bytes) else json.dumps(content))
        archive.writestr("candidate/fx", b"\0" * 64)
    return buffer.getvalue()


def night_evidence(**changes: Evidence) -> dict[str, Evidence]:
    evidence = {name: Evidence(NIGHT_SHA, *sizes) for name, sizes in NIGHT.items()}
    evidence.update(changes)
    return evidence


class TargetTests(unittest.TestCase):
    def test_the_ceilings_and_headroom_are_the_pgso_pipelines(self) -> None:
        self.assertEqual(TARGETS_BY_NAME["aarch64-macos"].ceiling_mib, macos.SIZE_CEILING_MIB)
        self.assertEqual(TARGETS_BY_NAME["aarch64-linux"].ceiling_mib, linux.ARM64.SIZE_CEILING_MIB)
        self.assertEqual(TARGETS_BY_NAME["x86_64-linux"].ceiling_mib, linux.X86_64.SIZE_CEILING_MIB)
        self.assertEqual(PREFERRED_HEADROOM_MIB, 0.250)

    def test_macos_is_estimated_from_the_linux_arm64_build(self) -> None:
        # Pull requests build no macOS binary.
        self.assertEqual(TARGETS_BY_NAME["aarch64-macos"].measured, "aarch64-linux")
        self.assertEqual(TARGETS_BY_NAME["x86_64-linux"].measured, "x86_64-linux")

    def test_each_evidence_prefix_is_the_name_its_pgso_workflow_uploads(self) -> None:
        for target, workflow in (
            ("aarch64-macos", "pgso-macos-arm64.yml"),
            ("aarch64-linux", "pgso-linux-arm64.yml"),
            ("x86_64-linux", "pgso-linux-x86_64.yml"),
        ):
            with self.subTest(target):
                text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
                name = TARGETS_BY_NAME[target].evidence_prefix + "${{ github.sha }}-attempt-${{ github.run_attempt }}"
                self.assertRegex(text, rf"(?m)^          name: {re.escape(name)}\n          overwrite: true\n          path: \$\{{\{{ runner\.temp \}}\}}/fx-pgso-aggregate$")


class EstimateTests(unittest.TestCase):
    def test_the_nights_own_release_safe_size_gives_back_its_candidate(self) -> None:
        for name in ("aarch64-linux", "x86_64-linux"):
            with self.subTest(name):
                finding = estimate(TARGETS_BY_NAME[name], NIGHT[name][1], night_evidence())
                self.assertEqual(finding.estimate_bytes, NIGHT[name][0])
                self.assertEqual(finding.state, "ok")
        # macOS takes the Linux arm64 build of the same commit.
        finding = estimate(TARGETS_BY_NAME["aarch64-macos"], NIGHT["aarch64-linux"][1], night_evidence())
        self.assertEqual(finding.estimate_bytes, NIGHT["aarch64-macos"][0])

    def test_a_build_that_leaves_too_little_headroom_or_breaks_the_ceiling_is_flagged(self) -> None:
        macos_target = TARGETS_BY_NAME["aarch64-macos"]
        ratio = NIGHT["aarch64-macos"][0] / NIGHT["aarch64-linux"][1]
        edge = (macos_target.ceiling_mib - PREFERRED_HEADROOM_MIB) * MIB / ratio
        cases = {
            "just within the headroom": (int(edge) - 2, "ok"),
            "just past the headroom": (int(edge) + 2, "headroom"),
            "past the ceiling": (int(macos_target.ceiling_mib * MIB / ratio) + 2, "ceiling"),
        }
        for name, (size, state) in cases.items():
            with self.subTest(name):
                finding = estimate(macos_target, size, night_evidence())
                self.assertEqual(finding.state, state)
                annotation = estimator.annotation(finding)
                if state == "ok":
                    self.assertIsNone(annotation)
                else:
                    self.assertTrue(annotation.startswith("::warning title=PGSO size estimate::macOS arm64 "), annotation)
                    self.assertIn("8.750 MiB ceiling", annotation)
                    self.assertIn("informational", annotation)

    def test_a_candidate_and_control_from_different_commits_are_refused(self) -> None:
        evidence = night_evidence(**{"aarch64-linux": Evidence("2" * 40, *NIGHT["aarch64-linux"])})
        with self.assertRaises(EstimateError):
            estimate(TARGETS_BY_NAME["aarch64-macos"], 15_000_000, evidence)

    def test_the_summary_names_the_estimate_the_ceiling_and_the_nightly(self) -> None:
        finding = estimate(TARGETS_BY_NAME["aarch64-linux"], 15_216_696, night_evidence())
        line = estimator.summary_line(finding)
        self.assertIn("Linux arm64: about 7.692 MiB after PGSO", line)
        self.assertIn("9.000 MiB ceiling", line)
        self.assertIn("15,216,696 bytes", line)
        self.assertIn(f"`{NIGHT_SHA[:10]}`", line)


class WordingTests(unittest.TestCase):
    def test_an_estimate_over_the_ceiling_says_over(self) -> None:
        target = TARGETS_BY_NAME["aarch64-macos"]
        ratio = NIGHT["aarch64-macos"][0] / NIGHT["aarch64-linux"][1]
        finding = estimate(target, int((target.ceiling_mib + 0.066) * MIB / ratio), night_evidence())
        self.assertEqual(finding.state, "ceiling")
        annotation = estimator.annotation(finding)
        self.assertIn("0.066 MiB over its 8.750 MiB ceiling", annotation)
        self.assertNotIn("-0.", annotation)
        line = estimator.summary_line(finding)
        self.assertIn("0.066 MiB over the 8.750 MiB ceiling", line)
        self.assertNotIn("-0.", line)

    def test_an_estimate_under_the_ceiling_says_under(self) -> None:
        finding = estimate(TARGETS_BY_NAME["aarch64-linux"], NIGHT["aarch64-linux"][1], night_evidence())
        self.assertIn("1.308 MiB under the 9.000 MiB ceiling", estimator.summary_line(finding))


class ManifestTests(unittest.TestCase):
    def test_reads_a_qualified_manifest(self) -> None:
        self.assertEqual(
            parse_manifest(manifest("aarch64-macos"), TARGETS_BY_NAME["aarch64-macos"]),
            Evidence(NIGHT_SHA, *NIGHT["aarch64-macos"]),
        )

    def test_refuses_a_manifest_it_cannot_trust(self) -> None:
        cases = {
            "another target": manifest("aarch64-linux"),
            "no commit": manifest("aarch64-macos", sha="main"),
            "a candidate that did not qualify": manifest("aarch64-macos", met=False),
            "no headroom verdict": manifest("aarch64-macos", met=None),
            "a zero control": manifest("aarch64-macos", evidence__artifacts__control={"size_bytes": 0}),
            "a size as text": manifest("aarch64-macos", evidence__artifacts__control={"size_bytes": "15058000"}),
            "a size as a boolean": manifest("aarch64-macos", evidence__artifacts__control={"size_bytes": True}),
            "no artifacts": manifest("aarch64-macos", evidence__artifacts=None),
            "a candidate that is a list": manifest("aarch64-macos", evidence__artifacts__candidate={"size": []}),
            "a candidate size of 10**400": manifest(
                "aarch64-macos", evidence__artifacts__candidate={"size": {"size_bytes": 10**400, "preferred_headroom_met": True}}
            ),
            "a control size past any binary": manifest("aarch64-macos", evidence__artifacts__control={"size_bytes": (1 << 40) + 1}),
            "nothing": {},
        }
        for name, record in cases.items():
            with self.subTest(name):
                with self.assertRaises(EstimateError):
                    parse_manifest(record, TARGETS_BY_NAME["aarch64-macos"])


def fake_gh(answers: dict[str, object]):
    calls: list[str] = []

    def gh(args):
        self_path = args[1]
        calls.append(self_path)
        if self_path not in answers:
            raise EstimateError(f"gh api failed with status 1: no answer for {self_path}")
        answer = answers[self_path]
        return answer if isinstance(answer, bytes) else json.dumps(answer).encode()

    return gh, calls


def nightly_answers(attempt: int = 1, *, evidence_attempt: int = 1, **zips: bytes) -> dict[str, object]:
    runs = f"repos/{REPO}/actions/workflows/release-dry-run.yml/runs?branch=main&status=success&per_page=1"
    answers: dict[str, object] = {
        runs: {"workflow_runs": [{"id": RUN_ID, "head_sha": RUN_SHA, "run_attempt": attempt, "conclusion": "success", "head_branch": "main"}]},
    }
    for index, (name, target) in enumerate(TARGETS_BY_NAME.items(), start=1):
        for number in range(1, attempt + 1):
            artifact = f"{target.evidence_prefix}{RUN_SHA}-attempt-{number}"
            found = number == evidence_attempt
            answers[f"repos/{REPO}/actions/runs/{RUN_ID}/artifacts?name={artifact}"] = {
                "artifacts": [{"id": 100 + index, "name": artifact, "expired": False}] if found else []
            }
        answers[f"repos/{REPO}/actions/artifacts/{100 + index}/zip"] = zips.get(name.replace("-", "_"), zipped(manifest(name)))
    return answers


class LookupTests(unittest.TestCase):
    def test_estimates_from_the_newest_passed_nightly(self) -> None:
        gh, calls = fake_gh(nightly_answers())
        found = estimator.findings(REPO, "aarch64-linux", 16_900_000, gh)
        self.assertEqual([finding.target.name for finding in found], ["aarch64-linux", "aarch64-macos"])
        self.assertEqual([finding.state for finding in found], ["ok", "headroom"])
        # One run lookup, then one artifact lookup and one download for each
        # of the two manifests.
        self.assertEqual(len(calls), 5)

    def test_a_rerun_finds_the_evidence_its_first_attempt_uploaded(self) -> None:
        gh, calls = fake_gh(nightly_answers(attempt=2, evidence_attempt=1))
        found = estimator.findings(REPO, "x86_64-linux", 18_115_008, gh)
        self.assertEqual(found[0].estimate_bytes, NIGHT["x86_64-linux"][0])
        self.assertIn(f"-attempt-2", calls[1])
        self.assertIn(f"-attempt-1", calls[2])

    def test_missing_or_broken_evidence_is_an_estimate_error(self) -> None:
        cases = {
            "no passed nightly": {f"repos/{REPO}/actions/workflows/release-dry-run.yml/runs?branch=main&status=success&per_page=1": {"workflow_runs": []}},
            "expired evidence": {
                **nightly_answers(),
                f"repos/{REPO}/actions/runs/{RUN_ID}/artifacts?name=pgso-linux-x86_64-{RUN_SHA}-attempt-1": {
                    "artifacts": [{"id": 103, "expired": True}]
                },
            },
            "a zip without a manifest": nightly_answers(x86_64_linux=zipped(manifest("x86_64-linux"), name="other.json")),
            "a zip that is not a zip": nightly_answers(x86_64_linux=b"not a zip"),
            "a manifest that is not JSON": nightly_answers(x86_64_linux=zipped(b"{")),
            "a manifest that did not qualify": nightly_answers(x86_64_linux=zipped(manifest("x86_64-linux", met=False))),
            "a manifest with a 5000-digit number": nightly_answers(
                x86_64_linux=zipped(json.dumps(manifest("x86_64-linux")).replace("18115008", "9" * 5000).encode())
            ),
            "an artifact list that is not a list": {
                **nightly_answers(),
                f"repos/{REPO}/actions/runs/{RUN_ID}/artifacts?name=pgso-linux-x86_64-{RUN_SHA}-attempt-1": {"artifacts": 5},
            },
            "a run list answer with a 5000-digit id": {
                f"repos/{REPO}/actions/workflows/release-dry-run.yml/runs?branch=main&status=success&per_page=1": b'{"workflow_runs": [{"id": ' + b"9" * 5000 + b"}]}"
            },
            "a failed gh": {},
        }
        for name, answers in cases.items():
            with self.subTest(name):
                gh, _ = fake_gh(answers)
                with self.assertRaises(EstimateError):
                    estimator.findings(REPO, "x86_64-linux", 18_115_008, gh)

    def test_an_unknown_target_is_an_estimate_error(self) -> None:
        gh, calls = fake_gh(nightly_answers())
        with self.assertRaises(EstimateError):
            estimator.findings(REPO, "aarch64-macos", 15_000_000, gh)
        self.assertEqual(calls, [])


FAKE_GH = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
answers = json.loads(pathlib.Path(os.environ["FAKE_GH_ANSWERS"]).read_text())
path = sys.argv[2]
if sys.argv[1] != "api" or path not in answers:
    print(f"gh: HTTP 404 for {path}", file=sys.stderr)
    raise SystemExit(1)
answer = answers[path]
if isinstance(answer, dict) and "file" in answer:
    sys.stdout.buffer.write(pathlib.Path(answer["file"]).read_bytes())
else:
    sys.stdout.write(json.dumps(answer))
'''


class FaultTests(unittest.TestCase):
    def test_any_fault_in_the_estimate_ends_in_its_own_message(self) -> None:
        for fault in (TypeError("bad type"), ValueError("bad value"), OverflowError("too big"), KeyError("k"), RuntimeError("bug")):
            with self.subTest(type(fault).__name__):
                def gh(args, fault=fault):
                    raise fault
                with tempfile.NamedTemporaryFile() as binary:
                    binary.write(b"\0")
                    binary.flush()
                    out = io.StringIO()
                    with unittest.mock.patch("sys.stdout", out):
                        lines, annotations = estimator.estimate_report(REPO, "x86_64-linux", pathlib.Path(binary.name), gh)
                self.assertEqual(annotations, [])
                self.assertTrue(lines[-1].startswith("Skipped: the estimate stopped on " + type(fault).__name__), lines)
                self.assertIn("::notice title=PGSO size estimate::skipped: the estimate stopped on", out.getvalue())


class DeadlineTests(unittest.TestCase):
    def setUp(self) -> None:
        self.now = 1000.0
        self.deadline = estimator.Deadline(estimator.TOTAL_SECONDS, clock=lambda: self.now)
        self.timeouts: list[float] = []

        def fake_run(argv, *, timeout_s, check):
            self.timeouts.append(timeout_s)
            return subprocess.CompletedProcess(argv, 0, b"{}", b"")

        patcher = unittest.mock.patch.object(estimator.child_process, "run", fake_run)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_every_call_gets_only_what_is_left_of_one_budget(self) -> None:
        gh = estimator.gh_runner(self.deadline)
        gh(["api", "a"])
        self.now += 70
        gh(["api", "b"])
        self.now += 100
        gh(["api", "c"])
        self.assertEqual(self.timeouts, [estimator.TOTAL_SECONDS, estimator.TOTAL_SECONDS - 70, estimator.TOTAL_SECONDS - 170])

    def test_no_call_starts_after_the_budget_ends(self) -> None:
        gh = estimator.gh_runner(self.deadline)
        self.now += estimator.TOTAL_SECONDS
        with self.assertRaises(EstimateError) as raised:
            gh(["api", "late"])
        self.assertIn("ran out of its 240 s", str(raised.exception))
        self.assertEqual(self.timeouts, [])

    def test_the_budget_ends_before_the_step_timeout(self) -> None:
        step = workflow_step((WORKFLOWS / "binary-size.yml").read_text(encoding="utf-8"), "      - name: Estimate the PGSO size\n")
        minutes = int(re.search(r"(?m)^        timeout-minutes: ([0-9]+)$", step).group(1))
        # The rest of the step (Python start, the summary) needs well under a minute.
        self.assertLessEqual(estimator.TOTAL_SECONDS, minutes * 60 - 60)


class CommandTests(unittest.TestCase):
    """The command as Binary Size runs it, with gh answered by a fake."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        (self.root / "gh").write_text(FAKE_GH, encoding="utf-8")
        (self.root / "gh").chmod(0o755)
        self.summary = self.root / "summary.md"
        self.binary = self.root / "head-fx"

    def run_command(self, answers: dict[str, object], size: int, summary: pathlib.Path | None = None) -> subprocess.CompletedProcess[str]:
        stored: dict[str, object] = {}
        for path, answer in answers.items():
            if isinstance(answer, bytes):
                file = self.root / f"answer-{len(stored)}.zip"
                file.write_bytes(answer)
                answer = {"file": str(file)}
            stored[path] = answer
        (self.root / "answers.json").write_text(json.dumps(stored), encoding="utf-8")
        with self.binary.open("wb") as binary:
            binary.truncate(size)
        return subprocess.run(
            [sys.executable, "-m", "scripts.pgso_size_estimate", "--repo", REPO,
             "--measured-target", "aarch64-linux", "--release-safe-binary", str(self.binary)],
            cwd=REPO_ROOT,
            env={**os.environ, "PATH": f"{self.root}{os.pathsep}{os.environ['PATH']}",
                 "FAKE_GH_ANSWERS": str(self.root / "answers.json"), "GITHUB_STEP_SUMMARY": str(summary or self.summary)},
            capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL,
        )

    def test_a_build_near_the_macos_ceiling_warns_and_still_passes(self) -> None:
        result = self.run_command(nightly_answers(), 16_900_000)
        self.assertEqual(result.returncode, 0, result.stderr)
        warnings = [line for line in result.stdout.splitlines() if line.startswith("::warning")]
        self.assertEqual(len(warnings), 1)
        self.assertIn("macOS arm64 would be about 8.514 MiB after PGSO", warnings[0])
        summary = self.summary.read_text(encoding="utf-8")
        self.assertIn("## PGSO size estimate", summary)
        self.assertIn("- Linux arm64: about 8.543 MiB", summary)
        self.assertIn("- macOS arm64: about 8.514 MiB", summary)

    def test_a_build_well_within_warns_nothing(self) -> None:
        result = self.run_command(nightly_answers(), 15_216_696)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("::warning", result.stdout)
        self.assertIn("within the preferred headroom", self.summary.read_text(encoding="utf-8"))

    def test_an_artifact_list_that_is_not_a_list_skips_and_passes(self) -> None:
        answers = {
            **nightly_answers(),
            f"repos/{REPO}/actions/runs/{RUN_ID}/artifacts?name=pgso-linux-arm64-{RUN_SHA}-attempt-1": {"artifacts": 5},
        }
        result = self.run_command(answers, 15_216_696)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("::notice title=PGSO size estimate::skipped: the artifact list of run", result.stdout)

    def test_an_unwritable_summary_gives_a_notice_and_passes(self) -> None:
        result = self.run_command(nightly_answers(), 15_216_696, summary=self.root / "missing" / "summary.md")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertIn("::notice title=PGSO size estimate::could not write the step summary", result.stdout)
        self.assertIn("- macOS arm64: about", result.stdout)

    def test_unreadable_evidence_skips_with_a_notice_and_passes(self) -> None:
        result = self.run_command({}, 15_216_696)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::notice title=PGSO size estimate::skipped: gh api repos/vercel-labs/fx/actions/workflows/release-dry-run.yml/runs failed with status 1", result.stdout)
        self.assertNotIn("::warning", result.stdout)
        self.assertIn("Skipped:", self.summary.read_text(encoding="utf-8"))


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = (WORKFLOWS / "binary-size.yml").read_text(encoding="utf-8")
        self.step = estimate_step(self.workflow)

    def test_the_estimate_runs_on_pull_requests_and_never_fails_the_job(self) -> None:
        self.assertTrue(
            has_line(
                self.step,
                "if: ${{ !cancelled() && matrix.os == 'linux' && github.event_name == 'pull_request' }}",
            )
        )
        self.assertTrue(has_line(self.step, "continue-on-error: true"))
        self.assertTrue(has_line(self.step, "GH_TOKEN: ${{ github.token }}"))
        self.assertIn('--release-safe-binary "$RUNNER_TEMP/fx-binary-size-evidence/head-fx"', self.step)
        self.assertIn('--measured-target "$TARGET"', self.step)
        self.assertTrue(estimate_job_reads_actions(self.workflow))

    def test_a_commented_out_permission_does_not_let_the_estimate_read_actions(self) -> None:
        # The deep review of #6122: any `actions: read` before the macos job
        # counted, a comment too.
        broken = comment_out(self.workflow, "actions: read")
        self.assertIn("actions: read", workflow_job(broken, "compare"))
        self.assertFalse(estimate_job_reads_actions(broken))

    def test_actions_read_under_another_key_is_no_permission(self) -> None:
        # The deep review of #6161: `actions: read` under the job's `env:`
        # counted. A commented-out block is checked beside it.
        job = workflow_job(self.workflow, "compare")
        for moved in ("    env:\n      actions: read\n", "    # permissions:\n      # actions: read\n"):
            with self.subTest(moved=moved):
                start = self.workflow.index(job)
                body = comment_out(job, "actions: read").replace("    steps:\n", f"{moved}    steps:\n", 1)
                broken = self.workflow[:start] + body + self.workflow[start + len(job) :]
                self.assertIn(moved, workflow_job(broken, "compare"))
                self.assertFalse(estimate_job_reads_actions(broken))

    def test_the_jobs_own_permissions_replace_the_workflows(self) -> None:
        # GitHub gives a job with its own `permissions:` only those, and a job
        # with none the workflow's.
        step = f"    steps:\n{ESTIMATE_STEP}        run: x\n"
        cases = {
            "permissions:\n  actions: read\njobs:\n  compare:\n    permissions:\n      contents: read\n": False,
            "permissions:\n  actions: read\njobs:\n  compare:\n": True,
            "permissions:\n  contents: read\njobs:\n  compare:\n": False,
            "permissions: # all\n  # actions: read\n  actions: read\njobs:\n  compare:\n": True,
            "jobs:\n  compare:\n    permissions: read-all # wide\n": True,
            # The gate of #6193: GitHub counts write as read, a tab may come
            # before a comment, and a line YAML does not read as the job's
            # key must not hand the job the workflow's permissions.
            "jobs:\n  compare:\n    permissions:\n      actions: write\n": True,
            "jobs:\n  compare:\n    permissions: read-all\t# wide\n": True,
            "jobs:\n  compare:\n    permissions: read-all#wide\n": False,
            "jobs:\n  compare:\n    permissions:\n      actions: write#x\n": False,
            "jobs:\n  compare:\n    permissions:\t\n      actions: read\n": True,
            "jobs:\n  compare:\n    permissions: {}\n": False,
            "jobs:\n  compare:\n": False,
        }
        for head, expected in cases.items():
            with self.subTest(head=head):
                self.assertEqual(expected, estimate_job_reads_actions(head + step))

    def test_a_permissions_block_yaml_refuses_raises(self) -> None:
        # The deep review of #6384: this reader was a copy of the shared one,
        # so a key twice, which YAML refuses, read as its first value. A line
        # YAML does not read as the job's key, which granted nothing, raises
        # with the shared reader too.
        step = f"    steps:\n{ESTIMATE_STEP}        run: x\n"
        for head, message in (
            ("jobs:\n  compare:\n    permissions:\n      actions: read\n      actions: none\n", "appears twice"),
            ("permissions:\n  actions: read\n  actions: none\njobs:\n  compare:\n", "appears twice"),
            ("permissions:\n  actions: read\npermissions: {}\njobs:\n  compare:\n", "a second permissions: key"),
            ("permissions:\n  actions: read\njobs:\n  compare:\n    permissions:#x\n      actions: read\n", "not a whole permissions: header"),
            ("jobs:\n  compare:\n    permissions: read-all\n      actions: none\n", "under a one-line value"),
        ):
            with self.subTest(head=head), self.assertRaisesRegex(AssertionError, message):
                estimate_job_reads_actions(head + step)

    def test_the_estimate_step_ends_at_the_next_step(self) -> None:
        # The deep review of #6161: the step was read up to the next named
        # step, so an unnamed step's key below it counted as the estimate's.
        unnamed = "      - run: echo next\n        continue-on-error: true\n"
        broken = comment_out(self.workflow, "continue-on-error: true").replace(
            "\n      - name: Upload macOS binaries", f"\n{unnamed}      - name: Upload macOS binaries", 1
        )
        self.assertIn(unnamed, broken)
        self.assertFalse(has_line(estimate_step(broken), "continue-on-error: true"))

    def test_the_estimate_comes_after_the_measurement_and_leaves_it_unchanged(self) -> None:
        self.assertLess(
            step_index(self.workflow, "      - name: Report Linux binary size\n"),
            step_index(self.workflow, "      - name: Estimate the PGSO size\n"),
        )
        action = (REPO_ROOT / ".github" / "actions" / "binary-size-report" / "action.yml").read_text(encoding="utf-8")
        self.assertIn("--warning-bytes 16384", action)
        self.assertEqual(estimator.__name__ in action, False)

    def test_output_json_writes_ratio_and_estimate(self) -> None:
        gh, _ = fake_gh(nightly_answers())
        with tempfile.TemporaryDirectory(prefix="fx-pgso-est-json-") as tmp:
            root = pathlib.Path(tmp)
            binary = root / "fx"
            binary.write_bytes(b"\0" * 16_000_000)
            out_json = root / "estimate.json"
            lines, _ = estimator.estimate_report(REPO, "aarch64-linux", binary, gh, output_json=out_json)
            self.assertTrue(any("Linux arm64" in line for line in lines))
            payload = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual("aarch64-linux", payload["measured_target"])
            self.assertEqual(NIGHT_SHA, payload["nightly_sha"])
            self.assertIn("aarch64-linux", payload["targets"])
            self.assertGreater(payload["targets"]["aarch64-linux"]["ratio"], 0.4)

    def test_an_unwritable_output_json_keeps_the_estimate(self) -> None:
        # The deep review of #6341: a failed write of the optional file
        # replaced the whole estimate with a skip.
        gh, _ = fake_gh(nightly_answers())
        with tempfile.TemporaryDirectory(prefix="fx-pgso-est-json-") as tmp:
            root = pathlib.Path(tmp)
            binary = root / "fx"
            with binary.open("wb") as stream:
                stream.truncate(16_900_000)
            out_json = root / "estimate.json"
            out_json.mkdir()
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                lines, annotations = estimator.estimate_report(REPO, "aarch64-linux", binary, gh, output_json=out_json)
            self.assertFalse(any(line.startswith("Skipped:") for line in lines), lines)
            self.assertIn("- macOS arm64: about 8.514 MiB", "\n".join(lines))
            self.assertEqual(1, len(annotations))
            self.assertIn("::notice title=PGSO size estimate::could not write", printed.getvalue())

    def test_binary_size_runs_this_test(self) -> None:
        self.assertIn("scripts.tests.test_pgso_size_estimate", self.workflow)


if __name__ == "__main__":
    unittest.main()
