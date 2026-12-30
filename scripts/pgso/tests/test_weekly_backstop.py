"""Tests for the weekly PGSO E2E backstop driver and workflow."""

from __future__ import annotations

import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
import zipfile

from scripts.clean_git import clean_git_environment
from scripts.pgso import weekly_backstop
from scripts.pgso.model import PgsoError
from scripts.tests.git_env import run_git
from scripts.tests.workflow_text import has_line, run_script, workflow_jobs, workflow_step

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

    def test_resolve_dry_run_uses_manifest_source_sha_instead_of_head_sha(self) -> None:
        head_sha = "a" * 40
        green_sha = "b" * 40

        def make_zip(payload: dict[str, object]) -> bytes:
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as archive:
                archive.writestr("manifest.json", json.dumps(payload))
            return buf.getvalue()

        manifest_zip = make_zip({"evidence": {"identity": {"source_sha": green_sha}}})
        artifacts = [
            {"id": 21, "name": f"pgso-linux-arm64-candidate-{head_sha}-attempt-1", "expired": False},
            {"id": 22, "name": f"pgso-linux-x86_64-candidate-{head_sha}-attempt-1", "expired": False},
            {"id": 23, "name": f"pgso-candidate-{head_sha}-attempt-1", "expired": False},
        ]

        def fake_gh(args: list[str] | tuple[str, ...], _stdin: str | None) -> str:
            path = args[1]
            if path.endswith("/runs/500"):
                return json.dumps(
                    {
                        "id": 500,
                        "path": ".github/workflows/release-dry-run.yml",
                        "event": "schedule",
                        "head_branch": "main",
                        "head_repository": {"full_name": "vercel-labs/fx"},
                        "repository": {"full_name": "vercel-labs/fx"},
                        "status": "completed",
                        "conclusion": "success",
                        "head_sha": head_sha,
                        "html_url": "https://example/runs/500",
                    }
                )
            if "/runs/500/artifacts" in path:
                return json.dumps({"artifacts": artifacts})
            raise AssertionError(f"unexpected gh call: {args!r}")

        def fake_gh_bytes(args: list[str] | tuple[str, ...]) -> bytes:
            self.assertEqual("api", args[0])
            self.assertTrue(args[1].endswith("/zip"))
            return manifest_zip

        chosen = weekly_backstop.resolve_dry_run(
            "vercel-labs/fx", run_id=500, gh=fake_gh, gh_bytes=fake_gh_bytes
        )
        self.assertEqual(green_sha, chosen["source_sha"])
        self.assertEqual(head_sha, chosen["head_sha"])

        # Mismatched source_sha across targets fails closed.
        other_zip = make_zip({"evidence": {"identity": {"source_sha": "c" * 40}}})
        with self.assertRaisesRegex(PgsoError, "built different commits"):
            weekly_backstop.resolve_dry_run(
                "vercel-labs/fx",
                run_id=500,
                gh=fake_gh,
                gh_bytes=lambda args: other_zip if "/22/" in args[1] else manifest_zip,
            )

    def test_resolve_dry_run_rejects_non_main_or_unexpected_runs(self) -> None:
        head_sha = "a" * 40
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as archive:
            archive.writestr("manifest.json", json.dumps({"evidence": {"identity": {"source_sha": head_sha}}}))
        manifest_zip = buf.getvalue()
        artifacts = [
            {"id": 21, "name": f"pgso-linux-arm64-candidate-{head_sha}-attempt-1", "expired": False},
            {"id": 22, "name": f"pgso-linux-x86_64-candidate-{head_sha}-attempt-1", "expired": False},
            {"id": 23, "name": f"pgso-candidate-{head_sha}-attempt-1", "expired": False},
        ]
        valid = {
            "id": 600,
            "path": ".github/workflows/release-dry-run.yml",
            "event": "workflow_dispatch",
            "head_branch": "main",
            "head_repository": {"full_name": "vercel-labs/fx"},
            "repository": {"full_name": "vercel-labs/fx"},
            "status": "completed",
            "conclusion": "success",
            "head_sha": head_sha,
            "html_url": "https://example/runs/600",
        }
        for invalid_id in (0, -1, True):
            with self.subTest(invalid_id=invalid_id), self.assertRaises(PgsoError):
                weekly_backstop.resolve_dry_run(
                    "vercel-labs/fx",
                    run_id=invalid_id,
                    gh=lambda *_a: self.fail("gh should not be called"),
                    gh_bytes=lambda *_a: self.fail("gh_bytes should not be called"),
                )
        for bad_payload in ("[]", '{"workflow_runs": null}', '{"workflow_runs": "bad"}'):
            with self.subTest(bad_payload=bad_payload), self.assertRaises(PgsoError):
                weekly_backstop.resolve_dry_run(
                    "vercel-labs/fx",
                    gh=lambda *_a, raw=bad_payload: raw,
                    gh_bytes=lambda *_a: self.fail("gh_bytes should not be called"),
                )
        bad_cases = (
            {"head_branch": "feature"},
            {"path": ".github/workflows/pr.yml"},
            {"event": "pull_request"},
            {"event": "push"},
            {"head_repository": {"full_name": "other/fx"}},
            {"head_repository": None},
            {"repository": {"full_name": "other/fx"}},
            {"repository": None},
            {"status": "in_progress"},
            {"conclusion": "failure"},
        )
        for override in bad_cases:
            bad = {**valid, **override}
            artifact_calls = 0

            def fake_gh(args: list[str] | tuple[str, ...], _stdin: str | None, *, run_obj: dict[str, object] = bad) -> str:
                nonlocal artifact_calls
                path = args[1]
                if path.endswith("/runs/600"):
                    return json.dumps(run_obj)
                if "workflows/release-dry-run.yml/runs" in path:
                    return json.dumps({"workflow_runs": [run_obj]})
                if "/artifacts" in path:
                    artifact_calls += 1
                    return json.dumps({"artifacts": artifacts})
                raise AssertionError(f"unexpected gh call: {args!r}")

            def fail_bytes(_args: list[str] | tuple[str, ...]) -> bytes:
                raise AssertionError("gh_bytes must not be called for rejected runs")

            with self.subTest(mode="run_id", override=override), self.assertRaises(PgsoError):
                weekly_backstop.resolve_dry_run("vercel-labs/fx", run_id=600, gh=fake_gh, gh_bytes=fail_bytes)
            with self.subTest(mode="list", override=override), self.assertRaises(PgsoError):
                weekly_backstop.resolve_dry_run("vercel-labs/fx", gh=fake_gh, gh_bytes=fail_bytes)
            self.assertEqual(artifact_calls, 0, f"fetched artifacts for rejected run {override}")

        # Mismatched id in single-run response fails closed without fetching artifacts.
        with self.assertRaises(PgsoError):
            weekly_backstop.resolve_dry_run(
                "vercel-labs/fx",
                run_id=600,
                gh=lambda args, _stdin: json.dumps({**valid, "id": 601}) if args[1].endswith("/runs/600") else self.fail(str(args)),
                gh_bytes=lambda _a: self.fail("gh_bytes must not be called"),
            )

        # List mode skips untrusted runs and selects the first valid main run.
        skipped = {**valid, "id": 601, "head_branch": "feature"}
        chosen = weekly_backstop.resolve_dry_run(
            "vercel-labs/fx",
            gh=lambda args, _stdin: (
                json.dumps({"workflow_runs": [skipped, valid]})
                if "workflows/release-dry-run.yml/runs" in args[1]
                else json.dumps({"artifacts": artifacts})
            ),
            gh_bytes=lambda _a: manifest_zip,
        )
        self.assertEqual(chosen["run_id"], 600)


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

        # Third run where only two of three targets report passed does NOT close the issue.
        partial_passing = [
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
        actions_partial = weekly_backstop.report_issues(
            partial_passing,
            repo="vercel-labs/fx",
            run_url="https://github.com/vercel-labs/fx/actions/runs/125",
            dry_run_url="https://github.com/vercel-labs/fx/actions/runs/102",
            source_sha="e" * 40,
            gh=gh,
        )
        self.assertEqual(actions_partial["closed"], [])
        self.assertEqual(len(gh.open_issues), 1)

        # Fourth run where all three targets report passed closes the open issue.
        all_passing = [
            *partial_passing,
            {
                "target": "aarch64-macos",
                "test_file": "cli.test.ts",
                "scenario": "verify-cli",
                "verdict": "passed",
                "error": None,
            },
        ]
        actions3 = weekly_backstop.report_issues(
            all_passing,
            repo="vercel-labs/fx",
            run_url="https://github.com/vercel-labs/fx/actions/runs/126",
            dry_run_url="https://github.com/vercel-labs/fx/actions/runs/103",
            source_sha="f" * 40,
            gh=gh,
        )
        self.assertEqual(actions3["closed"], ["cli.test.ts"])
        self.assertEqual(gh.open_issues, [])


class WeeklyBackstopRunAndErrorTests(unittest.TestCase):
    def test_run_backstop_shard_records_pgso_only_failure_when_candidate_fails_and_control_passes(self) -> None:
        from unittest import mock
        from scripts.pgso import corpus as pgso_corpus

        loaded = pgso_corpus.load_corpus(REPO_ROOT / "scripts/pgso/corpus.json", repo_root=REPO_ROOT)
        with tempfile.TemporaryDirectory(prefix="fx-weekly-run-") as tmp:
            root = pathlib.Path(tmp)
            cand = root / "cand"
            ctrl = root / "ctrl"
            cand.write_bytes(b"#!/bin/sh\nexit 1\n")
            ctrl.write_bytes(b"#!/bin/sh\nexit 0\n")
            cand.chmod(0o755)
            ctrl.chmod(0o755)
            fake_check = pgso_corpus.ControlCheck(
                scenario="verify-toolbox",
                status="passed",
                verdict="passes on control: possible PGSO fault",
                elapsed_seconds=1.2,
                error=None,
            )
            with (
                mock.patch.object(
                    weekly_backstop,
                    "_run_behavior_scenarios",
                    side_effect=pgso_corpus.PgsoError("candidate failed"),
                ),
                mock.patch.object(weekly_backstop, "_check_on_control", return_value=fake_check),
            ):
                out_path = weekly_backstop.run_backstop_shard(
                    loaded,
                    target="x86_64-linux",
                    shard_id="backstop-01",
                    scenario_names=("verify-toolbox",),
                    candidate_binary=cand,
                    control_binary=ctrl,
                    output_dir=root / "out",
                    bun="bun",
                )
            doc = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(len(doc["results"]), 1)
            row = doc["results"][0]
            self.assertEqual(row["verdict"], "pgso_only_failure")
            self.assertEqual(row["control_note"], "passes on control: possible PGSO fault")
            self.assertIn("candidate failed", row["error"])

    def test_main_formats_malformed_json_as_single_error_line(self) -> None:
        import contextlib
        import io

        with tempfile.TemporaryDirectory(prefix="fx-weekly-bad-json-") as tmp:
            root = pathlib.Path(tmp)
            (root / "results.json").write_text("{not valid json", encoding="utf-8")
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                rc = weekly_backstop.main(
                    [
                        "report",
                        "--results-dir",
                        str(root),
                        "--repo",
                        "vercel-labs/fx",
                        "--run-url",
                        "https://example/runs/1",
                        "--dry-run-url",
                        "https://example/runs/2",
                        "--source-sha",
                        "a" * 40,
                    ]
                )
            self.assertEqual(rc, 1)
            lines = [line for line in stderr.getvalue().splitlines() if line.strip()]
            self.assertEqual(len(lines), 1)
            self.assertTrue(lines[0].startswith("PGSO weekly backstop failed:"))


class WeeklyBackstopWorkflowTests(unittest.TestCase):
    def test_workflow_is_scheduled_non_blocking_and_not_called_by_release(self) -> None:
        self.assertTrue(WORKFLOW_PATH.is_file(), f"missing {WORKFLOW_PATH}")
        text = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertIn("schedule:", text)
        self.assertIn("workflow_dispatch:", text)
        self.assertNotIn("pull_request:", text)
        self.assertNotIn("merge_group:", text)
        self.assertIn('FX_SOUND: "0"', text)
        self.assertIn('AI_GATEWAY_API_KEY: ""', text)
        self.assertIn('VERCEL_OIDC_TOKEN: ""', text)
        self.assertNotIn("pgso-weekly-e2e.yml", RELEASE_PATH.read_text(encoding="utf-8"))
        jobs = workflow_jobs(text)
        self.assertIn("resolve", jobs)
        self.assertIn("report", jobs)
        resolve_job = jobs["resolve"]
        checkout_pos = resolve_job.find("ref: ${{ steps.resolve.outputs.source_sha }}")
        plan_pos = resolve_job.find("python3 -m scripts.pgso.weekly_backstop plan")
        self.assertGreater(checkout_pos, 0, "resolve must check out source_sha before planning shards")
        self.assertLess(checkout_pos, plan_pos)
        for name, job in jobs.items():
            self.assertIn("timeout-minutes:", job, f"{name} missing timeout-minutes")

    def test_resolve_step_accepts_only_main_first_parent_commits(self) -> None:
        text = WORKFLOW_PATH.read_text(encoding="utf-8")
        resolve_job = workflow_jobs(text)["resolve"]
        step = workflow_step(
            resolve_job,
            "      - name: Resolve latest passing release-dry-run candidate artifacts\n",
        )
        script = run_script(step, "        ")
        self.assertNotIn("${{", script, "resolve step should pass workflow values via env")
        first_checkout = workflow_step(
            resolve_job,
            "      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4\n",
        )
        self.assertTrue(has_line(first_checkout, "fetch-depth: 0"))

        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            remote = root / "remote.git"
            repo = root / "repo"
            tools = root / "tools"
            tools.mkdir()
            run_git(root, "init", "--bare", str(remote))
            run_git(root, "init", "-b", "main", str(repo))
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

            run_git(repo, "checkout", "-b", "side")
            (repo / "s").write_text("s\n", encoding="utf-8")
            run_git(repo, "add", "s")
            run_git(repo, "commit", "-m", "side")
            side = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "main")
            run_git(repo, "merge", "--no-ff", "side", "-m", "merge side")
            m2 = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "-b", "topic")
            (repo / "t").write_text("t\n", encoding="utf-8")
            run_git(repo, "add", "t")
            run_git(repo, "commit", "-m", "topic")
            topic = run_git(repo, "rev-parse", "HEAD").strip()

            run_git(repo, "checkout", "main")
            run_git(repo, "remote", "add", "origin", str(remote))
            run_git(repo, "push", "origin", "main", "topic")
            # Rewind the local tracking ref to m1 to verify fetch refreshes it,
            # and add same-named tag/branch refs to verify the remote-tracking ref is used.
            run_git(repo, "update-ref", "refs/remotes/origin/main", m1)
            run_git(repo, "update-ref", "refs/tags/origin/main", topic)
            run_git(repo, "update-ref", "refs/heads/origin/main", topic)

            (tools / "timeout").write_text("#!/bin/sh\nshift\nexec \"$@\"\n", encoding="utf-8")
            (tools / "timeout").chmod(0o755)
            (tools / "python3").write_text(
                f"#!{sys.executable}\n"
                "import os, sys\n"
                "if sys.argv[1:4] == ['-m', 'scripts.pgso.weekly_backstop', 'resolve']:\n"
                "    print(os.environ['FAKE_RESOLVE_JSON'])\n"
                "    raise SystemExit(0)\n"
                f"os.execv({sys.executable!r}, [{sys.executable!r}, *sys.argv[1:]])\n",
                encoding="utf-8",
            )
            (tools / "python3").chmod(0o755)

            def invoke(head_sha: str, source_sha: str) -> tuple[subprocess.CompletedProcess[str], str]:
                output = root / "github_output"
                output.write_text("", encoding="utf-8")
                payload = json.dumps(
                    {
                        "run_id": 700,
                        "head_sha": head_sha,
                        "source_sha": source_sha,
                        "html_url": "https://example/runs/700",
                        "artifacts": {"aarch64-linux": 1, "x86_64-linux": 2, "aarch64-macos": 3},
                    }
                )
                env = clean_git_environment(
                    PATH=f"{tools}{os.pathsep}{os.environ['PATH']}",
                    REPO="vercel-labs/fx",
                    DRY_RUN_ID="",
                    GITHUB_OUTPUT=str(output),
                    FAKE_RESOLVE_JSON=payload,
                )
                res = subprocess.run(
                    ["bash", "-e", "-c", script],
                    cwd=repo,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                return res, output.read_text(encoding="utf-8")

            ok, out = invoke(m2, m1)
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertIn(f"source_sha={m1}\n", out)

            for label, bad_head, bad_source in (
                ("unmerged topic", m2, topic),
                ("merged side parent", m2, side),
                ("non-main head", topic, m2),
                ("not a sha", m2, "main"),
            ):
                with self.subTest(label=label):
                    res, out = invoke(bad_head, bad_source)
                    self.assertNotEqual(res.returncode, 0, f"accepted {label}")
                    self.assertEqual(out, "")


if __name__ == "__main__":
    unittest.main()
