"""Tests for `.github/workflows/main-ci-rerun.yml`, `scripts/main_ci_rerun.py`,
and `.github/workflows/dev.yml`'s `gate` attempt-2 waiting logic."""

from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import textwrap
import unittest
from unittest import mock

from scripts import main_ci_rerun
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.workflow_text import permissions_entries, trigger_blocks, workflow_jobs

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
RERUN_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "main-ci-rerun.yml"
DEV_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "dev.yml"
REPO = "vercel-labs/fx"
HEAD_SHA = "a" * 40


def make_run(**overrides: object) -> dict[str, object]:
    run_id = overrides.get("id", 1001)
    base: dict[str, object] = {
        "id": run_id,
        "check_suite_id": 9001,
        "run_number": 500,
        "path": ".github/workflows/pr.yml",
        "event": "push",
        "head_branch": "main",
        "head_sha": HEAD_SHA,
        "status": "completed",
        "conclusion": "failure",
        "run_attempt": 1,
        "html_url": f"https://github.com/vercel-labs/fx/actions/runs/{run_id}",
        "repository": {"full_name": REPO},
        "head_repository": {"full_name": REPO},
    }
    base.update(overrides)
    return base


def make_check_run(
    *,
    run_id: int,
    job_id: int,
    conclusion: str,
    status: str = "completed",
    name: str = "CI",
) -> dict[str, object]:
    url = f"https://github.com/{REPO}/actions/runs/{run_id}/job/{job_id}"
    return {
        "id": job_id,
        "name": name,
        "status": status,
        "conclusion": conclusion,
        "html_url": url,
        "details_url": url,
    }


def extract_dev_job_python(job_name: str) -> str:
    text = DEV_WORKFLOW.read_text(encoding="utf-8")
    job = workflow_jobs(text)[job_name]
    match = re.search(r"python3 - <<'PY'\n(.*?)\n\s+PY\b", job, re.DOTALL)
    if match is None:
        raise AssertionError(f"could not find inline python3 script in dev.yml {job_name} job")
    return textwrap.dedent(match.group(1))


def extract_dev_gate_python() -> str:
    return extract_dev_job_python("gate")


class MainCiRerunWorkflowTests(unittest.TestCase):
    def test_module_runs_in_ci(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_main_ci_rerun"))

    def test_workflow_triggers_permissions_and_filter(self) -> None:
        text = RERUN_WORKFLOW.read_text(encoding="utf-8")
        triggers = trigger_blocks(text)
        self.assertEqual(set(triggers), {"workflow_run"})
        self.assertIn('workflows: ["PR"]', triggers["workflow_run"])
        self.assertIn("types: [completed]", triggers["workflow_run"])
        self.assertIn("branches: [main]", triggers["workflow_run"])

        top_perms = permissions_entries(text, "")
        self.assertEqual(top_perms, {"contents": "read"})

        self.assertIn("group: main-ci-rerun-main", text)
        self.assertIn("cancel-in-progress: false", text)

        jobs = workflow_jobs(text)
        self.assertEqual(set(jobs), {"rerun-once"})
        job = jobs["rerun-once"]
        self.assertEqual(permissions_entries(job, "    "), {"actions": "write", "contents": "read"})
        for clause in (
            "github.event.workflow_run.path == '.github/workflows/pr.yml'",
            "github.event.workflow_run.event == 'push'",
            "github.event.workflow_run.head_branch == 'main'",
            "github.event.workflow_run.conclusion == 'failure'",
            "github.event.workflow_run.run_attempt == 1",
            "github.event.workflow_run.repository.full_name == github.repository",
            "github.event.workflow_run.head_repository.full_name == github.repository",
        ):
            self.assertIn(clause, job)
        self.assertIn("python3 -m scripts.main_ci_rerun", job)

    def test_sparse_checkout_set_imports_cleanly_in_isolation(self) -> None:
        text = RERUN_WORKFLOW.read_text(encoding="utf-8")
        match = re.search(r"sparse-checkout:\s*\|\n((?:\s+\S+\n)+)", text)
        self.assertIsNotNone(match, "sparse-checkout block missing from main-ci-rerun.yml")
        paths = [line.strip() for line in match.group(1).splitlines() if line.strip()]
        self.assertIn("scripts/main_ci_rerun.py", paths)
        self.assertIn("scripts/child_process.py", paths)
        self.assertIn("scripts/zig_imports.py", paths)

        with tempfile.TemporaryDirectory() as tmp:
            isolated = pathlib.Path(tmp)
            for rel in paths:
                src = REPO_ROOT / rel
                self.assertTrue(src.is_file(), f"missing sparse-checkout file {rel}")
                dst = isolated / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)
            env = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
            done = subprocess.run(
                [sys.executable, "-m", "scripts.main_ci_rerun", "--help"],
                cwd=isolated,
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("--run-id", done.stdout)


class MainCiRerunLogicTests(unittest.TestCase):
    def test_eligible_event_table(self) -> None:
        cases = [
            ("push main failure attempt 1", {}, True),
            ("pull_request rejected", {"event": "pull_request"}, False),
            ("merge_group rejected", {"event": "merge_group"}, False),
            ("attempt 2 rejected", {"run_attempt": 2}, False),
            ("attempt 3 rejected", {"run_attempt": 3}, False),
            ("boolean run_attempt True rejected", {"run_attempt": True}, False),
            ("boolean id True rejected", {"id": True}, False),
            ("cancelled rejected", {"conclusion": "cancelled"}, False),
            ("success rejected", {"conclusion": "success"}, False),
            ("timed_out rejected", {"conclusion": "timed_out"}, False),
            ("in_progress rejected", {"status": "in_progress"}, False),
            ("non-main branch rejected", {"head_branch": "release"}, False),
            ("other workflow rejected", {"path": ".github/workflows/nightly.yml"}, False),
            ("fork head_repository rejected", {"head_repository": {"full_name": "other/fx"}}, False),
            ("fork repository rejected", {"repository": {"full_name": "other/fx"}}, False),
        ]
        for label, overrides, expected in cases:
            with self.subTest(label=label):
                ok, _ = main_ci_rerun.eligible_for_rerun(make_run(**overrides), repo=REPO)
                self.assertEqual(ok, expected)

    def test_rerun_failed_once_invokes_gh_run_rerun_failed(self) -> None:
        target = make_run(id=2001, run_number=600)
        calls: list[list[str]] = []

        def fake_gh(args: list[str]) -> tuple[int, str, str]:
            calls.append(list(args))
            if args == ["api", f"repos/{REPO}/actions/runs/2001"]:
                return 0, json.dumps(target), ""
            if args[0] == "api" and "workflows/pr.yml/runs" in args[1]:
                return 0, json.dumps({"workflow_runs": [target]}), ""
            if args == ["run", "rerun", "2001", "--repo", REPO, "--failed"]:
                return 0, "", ""
            raise AssertionError(f"unexpected gh call: {args}")

        action, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2001, gh=fake_gh)
        self.assertEqual(action, "rerun")
        self.assertEqual(calls[-1], ["run", "rerun", "2001", "--repo", REPO, "--failed"])

    def test_skips_when_already_on_attempt_2_live(self) -> None:
        live = make_run(id=2002, run_attempt=2, status="in_progress", conclusion=None)
        calls: list[list[str]] = []

        def fake_gh(args: list[str]) -> tuple[int, str, str]:
            calls.append(list(args))
            return 0, json.dumps(live), ""

        action, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2002, gh=fake_gh)
        self.assertEqual(action, "skipped")
        self.assertEqual(len(calls), 1)

    def test_skips_when_newer_push_is_pending_or_already_green(self) -> None:
        target = make_run(id=2001, run_number=600)
        for label, newer in (
            ("newer pending push", make_run(id=2003, run_number=602, status="queued", conclusion=None)),
            ("newer waiting push", make_run(id=2004, run_number=602, status="waiting", conclusion=None)),
            ("newer green push", make_run(id=2005, run_number=602, status="completed", conclusion="success")),
        ):
            with self.subTest(label=label):
                calls: list[list[str]] = []

                def fake_gh(args: list[str], newer_run: dict[str, object] = newer) -> tuple[int, str, str]:
                    calls.append(list(args))
                    if args == ["api", f"repos/{REPO}/actions/runs/2001"]:
                        return 0, json.dumps(target), ""
                    if args[0] == "api" and "workflows/pr.yml/runs" in args[1]:
                        return 0, json.dumps({"workflow_runs": [newer_run, target]}), ""
                    raise AssertionError(f"should not call gh run rerun: {args}")

                action, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2001, gh=fake_gh)
                self.assertEqual(action, "skipped")
                self.assertEqual(len(calls), 2)

    def test_allows_rerun_when_only_one_newer_push_is_in_progress(self) -> None:
        target = make_run(id=2001, run_number=600)
        newer_running = make_run(id=2002, run_number=601, status="in_progress", conclusion=None)
        calls: list[list[str]] = []

        def fake_gh(args: list[str]) -> tuple[int, str, str]:
            calls.append(list(args))
            if args == ["api", f"repos/{REPO}/actions/runs/2001"]:
                return 0, json.dumps(target), ""
            if args[0] == "api" and "workflows/pr.yml/runs" in args[1]:
                return 0, json.dumps({"workflow_runs": [newer_running, target]}), ""
            if args == ["run", "rerun", "2001", "--repo", REPO, "--failed"]:
                return 0, "", ""
            raise AssertionError(f"unexpected gh call: {args}")

        action, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2001, gh=fake_gh)
        self.assertEqual(action, "rerun")
        self.assertEqual(calls[-1], ["run", "rerun", "2001", "--repo", REPO, "--failed"])

    def test_serialized_close_failures_prevent_older_run_evicting_newer_run(self) -> None:
        older = make_run(id=2001, run_number=600)
        newer = make_run(id=2002, run_number=601)
        state = {2001: dict(older), 2002: dict(newer)}
        reran: list[int] = []

        def fake_gh(args: list[str]) -> tuple[int, str, str]:
            if args[0] == "api" and args[1].startswith(f"repos/{REPO}/actions/runs/"):
                rid = int(args[1].rsplit("/", 1)[1])
                return 0, json.dumps(state[rid]), ""
            if args[0] == "api" and "workflows/pr.yml/runs" in args[1]:
                return 0, json.dumps({"workflow_runs": [state[2002], state[2001]]}), ""
            if args[:2] == ["run", "rerun"]:
                rid = int(args[2])
                reran.append(rid)
                state[rid]["status"] = "queued"
                state[rid]["conclusion"] = None
                state[rid]["run_attempt"] = 2
                return 0, "", ""
            raise AssertionError(f"unexpected gh call: {args}")

        action_newer, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2002, gh=fake_gh)
        action_older, _ = main_ci_rerun.rerun_failed_once(repo=REPO, run_id=2001, gh=fake_gh)
        self.assertEqual((action_newer, action_older), ("rerun", "skipped"))
        self.assertEqual(reran, [2002])

    def test_run_gh_wraps_timeout_and_oserror_as_main_ci_rerun_error(self) -> None:
        with mock.patch("scripts.main_ci_rerun.child_process.run", side_effect=subprocess.TimeoutExpired(["gh"], 60)):
            with self.assertRaisesRegex(main_ci_rerun.MainCiRerunError, "did not finish"):
                main_ci_rerun._run_gh(["api", "repos/a/b"])
        with mock.patch("scripts.main_ci_rerun.child_process.run", side_effect=OSError(2, "No such file")):
            with self.assertRaisesRegex(main_ci_rerun.MainCiRerunError, "cannot run gh"):
                main_ci_rerun._run_gh(["api", "repos/a/b"])


class DevGateAttempt2Tests(unittest.TestCase):
    def _run_dev_gate(
        self,
        run_sequence: list[dict[str, object]],
        check_runs_payload: dict[str, object],
        *,
        run_ref: str = "refs/heads/main",
        grace_seconds: str = "2.0",
    ) -> subprocess.CompletedProcess[str]:
        script = extract_dev_gate_python()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            state_file = root / "poll_index.txt"
            seq_file = root / "runs.json"
            check_runs_file = root / "check_runs.json"
            seq_file.write_text(json.dumps(run_sequence), encoding="utf-8")
            check_runs_file.write_text(json.dumps(check_runs_payload), encoding="utf-8")

            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            fake_gh.write_text(
                f"#!{sys.executable}\n"
                "import json, pathlib, sys\n"
                "args = sys.argv[1:]\n"
                "path = [a for a in args[1:] if not a.startswith('--')][0]\n"
                f"state = pathlib.Path({str(state_file)!r})\n"
                f"seq = json.loads(pathlib.Path({str(seq_file)!r}).read_text())\n"
                f"check_runs = json.loads(pathlib.Path({str(check_runs_file)!r}).read_text())\n"
                "if 'workflows/pr.yml/runs' in path:\n"
                "    idx = int(state.read_text()) if state.exists() else 0\n"
                "    state.write_text(str(idx + 1))\n"
                "    item = seq[min(idx, len(seq) - 1)]\n"
                "    print(json.dumps({'workflow_runs': [item]}))\n"
                "elif '/check-suites/' in path and '/check-runs?' in path:\n"
                "    assert 'check_name=CI' in path and 'filter=all' in path, path\n"
                "    print(json.dumps(check_runs))\n"
                "else:\n"
                "    raise SystemExit(f'unexpected path: {path}')\n",
                encoding="utf-8",
            )
            fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

            env = {
                **os.environ,
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
                "REPO": REPO,
                "HEAD_SHA": HEAD_SHA,
                "RUN_REF": run_ref,
                "DEV_GATE_POLL_SECONDS": "0.02",
                "DEV_GATE_RERUN_GRACE_SECONDS": grace_seconds,
                "DEV_GATE_TOTAL_TIMEOUT_SECONDS": "10",
            }
            return subprocess.run(
                [sys.executable, "-c", script],
                env=env,
                capture_output=True,
                text=True,
                timeout=15,
            )

    def test_gate_timeout_allows_attempt_2(self) -> None:
        gate = workflow_jobs(DEV_WORKFLOW.read_text(encoding="utf-8"))["gate"]
        self.assertIn("timeout-minutes: 130", gate)
        self.assertIn("str(120 * 60)", gate)

    def test_gate_waits_for_attempt_2_and_passes_when_attempt_2_succeeds(self) -> None:
        seq = [
            make_run(id=3001, run_attempt=1, status="completed", conclusion="failure"),
            make_run(id=3001, run_attempt=2, status="in_progress", conclusion=None),
            make_run(id=3001, run_attempt=2, status="completed", conclusion="success"),
        ]
        check_runs = {
            "check_runs": [
                make_check_run(run_id=3001, job_id=101, conclusion="failure"),
                make_check_run(run_id=3001, job_id=202, conclusion="success"),
                # Another workflow run in the same check suite must be ignored.
                make_check_run(run_id=9999, job_id=303, conclusion="failure"),
            ],
        }
        done = self._run_dev_gate(seq, check_runs)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("attempt 1 failed; waiting", done.stdout)
        self.assertIn("attempt 2 (in_progress)", done.stdout)
        self.assertIn("attempt 2 passed", done.stdout)

    def test_gate_fails_immediately_when_attempt_2_fails(self) -> None:
        seq = [
            make_run(id=3002, run_attempt=1, status="completed", conclusion="failure"),
            make_run(id=3002, run_attempt=2, status="in_progress", conclusion=None),
            make_run(id=3002, run_attempt=2, status="completed", conclusion="failure"),
        ]
        check_runs = {
            "check_runs": [
                make_check_run(run_id=3002, job_id=101, conclusion="failure"),
                make_check_run(run_id=3002, job_id=202, conclusion="failure"),
            ],
        }
        done = self._run_dev_gate(seq, check_runs)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("attempt 2 did not pass", done.stdout)

    def test_gate_fails_immediately_when_attempt_1_is_cancelled(self) -> None:
        seq = [make_run(id=3003, run_attempt=1, status="completed", conclusion="cancelled")]
        check_runs = {"check_runs": [make_check_run(run_id=3003, job_id=101, conclusion="cancelled")]}
        done = self._run_dev_gate(seq, check_runs, grace_seconds="5.0")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertNotIn("waiting up to", done.stdout)
        self.assertIn("run conclusion: cancelled", done.stdout)

    def test_gate_fails_after_grace_window_if_attempt_2_never_starts(self) -> None:
        seq = [make_run(id=3004, run_attempt=1, status="completed", conclusion="failure")]
        check_runs = {"check_runs": [make_check_run(run_id=3004, job_id=101, conclusion="failure")]}
        done = self._run_dev_gate(seq, check_runs, grace_seconds="0.05")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("attempt 1 failed; waiting", done.stdout)
        self.assertIn("attempt 1 did not pass", done.stdout)

    def test_gate_ignores_ci_check_run_from_other_workflow_in_same_check_suite(self) -> None:
        seq = [make_run(id=3006, run_attempt=1, status="completed", conclusion="success")]
        check_runs = {"check_runs": [make_check_run(run_id=9999, job_id=404, conclusion="success")]}
        done = self._run_dev_gate(seq, check_runs)
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("found 0 jobs named CI", done.stdout)

    def test_gate_stops_after_five_consecutive_jobs_api_errors(self) -> None:
        script = extract_dev_gate_python()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            jobs_calls = root / "jobs_calls.txt"
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            run_obj = make_run(id=3005, run_attempt=1, status="completed", conclusion="success")
            fake_gh.write_text(
                f"#!{sys.executable}\n"
                "import json, pathlib, sys\n"
                "args = sys.argv[1:]\n"
                "path = [a for a in args[1:] if not a.startswith('--')][0]\n"
                "if 'workflows/pr.yml/runs' in path:\n"
                f"    print(json.dumps({{'workflow_runs': [{run_obj!r}]}}))\n"
                "elif '/check-suites/' in path and '/check-runs?' in path:\n"
                f"    p = pathlib.Path({str(jobs_calls)!r})\n"
                "    p.write_text(str((int(p.read_text()) if p.exists() else 0) + 1))\n"
                "    sys.stderr.write('gh: HTTP 502\\n')\n"
                "    raise SystemExit(1)\n"
                "else:\n"
                "    raise SystemExit(f'unexpected path: {path}')\n",
                encoding="utf-8",
            )
            fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
                "REPO": REPO,
                "HEAD_SHA": HEAD_SHA,
                "RUN_REF": "refs/heads/main",
                "DEV_GATE_POLL_SECONDS": "0.01",
                "DEV_GATE_TOTAL_TIMEOUT_SECONDS": "10",
            }
            done = subprocess.run([sys.executable, "-c", script], env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn("5 consecutive jobs API errors", done.stdout)
            self.assertEqual(int(jobs_calls.read_text()), 5)

    def test_select_uses_check_runs_api_and_picks_attempt_2_green_run(self) -> None:
        script = extract_dev_job_python("select")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            repo_dir = root / "repo"
            repo_dir.mkdir()
            identity = ["-c", "user.name=Example", "-c", "user.email=example@example.com", "-c", "commit.gpgsign=false"]
            subprocess.run(["git", *identity, "init", "-q", "-b", "main"], cwd=repo_dir, check=True)
            (repo_dir / "a").write_text("a", encoding="utf-8")
            subprocess.run(["git", *identity, "add", "a"], cwd=repo_dir, check=True)
            subprocess.run(["git", *identity, "commit", "-q", "-m", "base"], cwd=repo_dir, check=True)
            base_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo_dir, check=True, capture_output=True, text=True).stdout.strip()
            (repo_dir / "b").write_text("b", encoding="utf-8")
            subprocess.run(["git", *identity, "add", "b"], cwd=repo_dir, check=True)
            subprocess.run(["git", *identity, "commit", "-q", "-m", "green"], cwd=repo_dir, check=True)
            green_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo_dir, check=True, capture_output=True, text=True).stdout.strip()
            subprocess.run(["git", "update-ref", "refs/remotes/origin/main", green_sha], cwd=repo_dir, check=True)

            run_obj = make_run(id=4001, check_suite_id=9401, head_sha=green_sha, run_attempt=2, status="completed", conclusion="success")
            check_runs = {
                "check_runs": [
                    make_check_run(run_id=4001, job_id=101, conclusion="failure"),
                    make_check_run(run_id=4001, job_id=202, conclusion="success"),
                    make_check_run(run_id=9999, job_id=303, conclusion="failure"),
                ],
            }
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            fake_gh.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "args = sys.argv[1:]\n"
                "path = [a for a in args[1:] if not a.startswith('--')][0]\n"
                "if 'workflows/pr.yml/runs' in path:\n"
                f"    print(json.dumps({{'workflow_runs': [{run_obj!r}]}}))\n"
                "elif '/check-suites/9401/check-runs?' in path:\n"
                "    assert 'check_name=CI' in path and 'filter=all' in path, path\n"
                f"    print(json.dumps({check_runs!r}))\n"
                "else:\n"
                "    raise SystemExit(f'unexpected path: {path}')\n",
                encoding="utf-8",
            )
            fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            out_file = root / "github_output"
            env = {
                **os.environ,
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
                "PYTHONPATH": str(REPO_ROOT),
                "GITHUB_OUTPUT": str(out_file),
                "REPO": REPO,
                "GATE_RESULT": "failure",
                "HEAD_SHA": green_sha,
                "CHANNEL_SHA": base_sha,
            }
            done = subprocess.run([sys.executable, "-c", script], cwd=repo_dir, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn(f"needed=true\nsha={green_sha}\n", out_file.read_text(encoding="utf-8"))

    def test_gate_ignores_boolean_run_id(self) -> None:
        seq = [
            make_run(
                id=True,
                run_attempt=1,
                status="completed",
                conclusion="success",
                html_url=f"https://github.com/{REPO}/actions/runs/True",
            ),
        ]
        check_runs = {
            "check_runs": [
                {
                    "id": 202,
                    "name": "CI",
                    "status": "completed",
                    "conclusion": "success",
                    "html_url": f"https://github.com/{REPO}/actions/runs/True/job/202",
                    "details_url": f"https://github.com/{REPO}/actions/runs/True/job/202",
                },
            ],
        }
        done = self._run_dev_gate(seq, check_runs, run_ref="refs/heads/topic")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("No pr.yml push run on main found", done.stdout)

    def test_select_ignores_boolean_run_id(self) -> None:
        script = extract_dev_job_python("select")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            repo_dir = root / "repo"
            repo_dir.mkdir()
            identity = ["-c", "user.name=Example", "-c", "user.email=example@example.com", "-c", "commit.gpgsign=false"]
            subprocess.run(["git", *identity, "init", "-q", "-b", "main"], cwd=repo_dir, check=True)
            (repo_dir / "a").write_text("a", encoding="utf-8")
            subprocess.run(["git", *identity, "add", "a"], cwd=repo_dir, check=True)
            subprocess.run(["git", *identity, "commit", "-q", "-m", "base"], cwd=repo_dir, check=True)
            base_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo_dir, check=True, capture_output=True, text=True).stdout.strip()
            (repo_dir / "b").write_text("b", encoding="utf-8")
            subprocess.run(["git", *identity, "add", "b"], cwd=repo_dir, check=True)
            subprocess.run(["git", *identity, "commit", "-q", "-m", "green"], cwd=repo_dir, check=True)
            green_sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo_dir, check=True, capture_output=True, text=True).stdout.strip()
            subprocess.run(["git", "update-ref", "refs/remotes/origin/main", green_sha], cwd=repo_dir, check=True)

            run_obj = make_run(
                id=True,
                check_suite_id=9402,
                head_sha=green_sha,
                run_attempt=1,
                status="completed",
                conclusion="success",
                html_url=f"https://github.com/{REPO}/actions/runs/True",
            )
            check_runs = {
                "check_runs": [
                    {
                        "id": 202,
                        "name": "CI",
                        "status": "completed",
                        "conclusion": "success",
                        "html_url": f"https://github.com/{REPO}/actions/runs/True/job/202",
                        "details_url": f"https://github.com/{REPO}/actions/runs/True/job/202",
                    },
                ],
            }
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            fake_gh.write_text(
                f"#!{sys.executable}\n"
                "import json, sys\n"
                "args = sys.argv[1:]\n"
                "path = [a for a in args[1:] if not a.startswith('--')][0]\n"
                "if 'workflows/pr.yml/runs' in path:\n"
                f"    print(json.dumps({{'workflow_runs': [{run_obj!r}]}}))\n"
                "elif '/check-suites/9402/check-runs?' in path:\n"
                f"    print(json.dumps({check_runs!r}))\n"
                "else:\n"
                "    raise SystemExit(f'unexpected path: {path}')\n",
                encoding="utf-8",
            )
            fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            out_file = root / "github_output"
            env = {
                **os.environ,
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
                "PYTHONPATH": str(REPO_ROOT),
                "GITHUB_OUTPUT": str(out_file),
                "REPO": REPO,
                "GATE_RESULT": "failure",
                "HEAD_SHA": green_sha,
                "CHANNEL_SHA": base_sha,
            }
            done = subprocess.run([sys.executable, "-c", script], cwd=repo_dir, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("needed=false\nsha=\n", out_file.read_text(encoding="utf-8"))


SHA_B = "b" * 40
SHA_C = "c" * 40


class DevGateSupersededTests(unittest.TestCase):
    def _run_dev_gate(
        self,
        runs_by_sha: dict[str, list[list[dict[str, object]]]],
        *,
        recent_sequence: list[list[dict[str, object]] | str] = (),
        check_runs_by_suite: dict[int, dict[str, object]] | None = None,
        run_ref: str = "refs/heads/main",
        grace_seconds: str = "0.05",
        appear_seconds: str = "1.0",
        total_seconds: str = "10",
    ) -> tuple[subprocess.CompletedProcess[str], str, dict[str, object]]:
        script = extract_dev_gate_python()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            cfg_file = root / "cfg.json"
            state_file = root / "state.json"
            out_file = root / "github_output"
            cfg_file.write_text(
                json.dumps({
                    "runs_by_sha": runs_by_sha,
                    "recent_sequence": list(recent_sequence),
                    "check_runs_by_suite": {str(k): v for k, v in (check_runs_by_suite or {}).items()},
                }),
                encoding="utf-8",
            )
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_gh = fake_bin / "gh"
            fake_gh.write_text(
                f"#!{sys.executable}\n"
                "import json, pathlib, re, sys\n"
                "from urllib.parse import parse_qs, urlsplit\n"
                "args = sys.argv[1:]\n"
                "path = [a for a in args[1:] if not a.startswith('--')][0]\n"
                f"cfg = json.loads(pathlib.Path({str(cfg_file)!r}).read_text())\n"
                f"sf = pathlib.Path({str(state_file)!r})\n"
                "state = json.loads(sf.read_text()) if sf.exists() else {'sha_idx': {}, 'recent_idx': 0, 'sha_queries': [], 'recent_calls': 0}\n"
                "if 'workflows/pr.yml/runs' in path:\n"
                "    qs = parse_qs(urlsplit(path).query)\n"
                "    if 'head_sha' in qs:\n"
                "        sha = qs['head_sha'][0]\n"
                "        state['sha_queries'].append(sha)\n"
                "        seq = cfg['runs_by_sha'].get(sha, [[]])\n"
                "        idx = state['sha_idx'].get(sha, 0)\n"
                "        state['sha_idx'][sha] = idx + 1\n"
                "        sf.write_text(json.dumps(state))\n"
                "        print(json.dumps({'workflow_runs': seq[min(idx, len(seq) - 1)]}))\n"
                "    else:\n"
                "        assert qs == {'branch': ['main'], 'event': ['push'], 'per_page': ['30']}, qs\n"
                "        idx = state['recent_idx']\n"
                "        state['recent_idx'] = idx + 1\n"
                "        state['recent_calls'] += 1\n"
                "        sf.write_text(json.dumps(state))\n"
                "        rseq = cfg['recent_sequence'] or [[]]\n"
                "        entry = rseq[min(idx, len(rseq) - 1)]\n"
                "        if entry == 'fail':\n"
                "            sys.stderr.write('gh: HTTP 502\\n')\n"
                "            raise SystemExit(1)\n"
                "        print(json.dumps({'workflow_runs': entry}))\n"
                "elif '/check-suites/' in path and '/check-runs?' in path:\n"
                "    assert 'check_name=CI' in path and 'filter=all' in path, path\n"
                "    suite = re.search(r'/check-suites/(\\d+)/check-runs', path).group(1)\n"
                "    print(json.dumps(cfg['check_runs_by_suite'].get(suite, {'check_runs': []})))\n"
                "else:\n"
                "    raise SystemExit(f'unexpected path: {path}')\n",
                encoding="utf-8",
            )
            fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
                "GITHUB_OUTPUT": str(out_file),
                "REPO": REPO,
                "HEAD_SHA": HEAD_SHA,
                "RUN_REF": run_ref,
                "DEV_GATE_POLL_SECONDS": "0.01",
                "DEV_GATE_RERUN_GRACE_SECONDS": grace_seconds,
                "DEV_GATE_APPEAR_TIMEOUT_SECONDS": appear_seconds,
                "DEV_GATE_TOTAL_TIMEOUT_SECONDS": total_seconds,
            }
            done = subprocess.run([sys.executable, "-c", script], env=env, capture_output=True, text=True, timeout=15)
            output = out_file.read_text(encoding="utf-8") if out_file.exists() else ""
            state = json.loads(state_file.read_text(encoding="utf-8")) if state_file.exists() else {}
            return done, output, state

    def test_gate_writes_head_sha_on_direct_pass(self) -> None:
        done, output, _ = self._run_dev_gate(
            {HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="success")]]},
            check_runs_by_suite={9501: {"check_runs": [make_check_run(run_id=5001, job_id=1, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={HEAD_SHA}\n", output)

    def test_gate_switches_to_newer_active_run_when_cancelled_while_pending(self) -> None:
        done, output, _ = self._run_dev_gate(
            {
                HEAD_SHA: [
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="pending", conclusion=None)],
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")],
                ],
                SHA_B: [
                    [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="in_progress", conclusion=None)],
                    [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")],
                ],
            },
            recent_sequence=[[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)]],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_B}\n", output)
        self.assertIn("switching to newer pr.yml run 5002", done.stdout)

    def test_gate_prefers_newer_in_progress_run_over_newer_pending_run(self) -> None:
        done, output, state = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")]],
            },
            recent_sequence=[[
                make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="pending", conclusion=None),
                make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="in_progress", conclusion=None),
            ]],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_B}\n", output)
        self.assertNotIn(SHA_C, state["sha_queries"])

    def test_gate_follows_chained_pending_cancellations_to_passing_run(self) -> None:
        done, output, _ = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [
                    [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)],
                    [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="cancelled")],
                ],
                SHA_C: [[make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="completed", conclusion="success")]],
            },
            recent_sequence=[
                [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)],
                [
                    make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="pending", conclusion=None),
                    make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="cancelled"),
                ],
            ],
            check_runs_by_suite={9503: {"check_runs": [make_check_run(run_id=5003, job_id=3, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_C}\n", output)

    def test_gate_switches_to_already_completed_green_newer_run(self) -> None:
        done, output, _ = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")]],
            },
            recent_sequence=[[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")]],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_B}\n", output)

    def test_gate_fails_loudly_when_superseding_run_fails_or_lacks_ci_job(self) -> None:
        for label, conclusion, check_runs, expected_msg in (
            ("CI failure", "failure", [make_check_run(run_id=5002, job_id=2, conclusion="failure")], f"did not pass for {SHA_B}"),
            ("missing CI job", "success", [], "found 0 jobs named CI"),
        ):
            with self.subTest(label=label):
                done, output, _ = self._run_dev_gate(
                    {
                        HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                        SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion=conclusion)]],
                    },
                    recent_sequence=[[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)]],
                    check_runs_by_suite={9502: {"check_runs": check_runs}},
                )
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertEqual(output, "")
                self.assertIn(expected_msg, done.stdout)

    def test_gate_fails_when_only_older_or_non_matching_runs_exist(self) -> None:
        done, output, state = self._run_dev_gate(
            {HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]]},
            recent_sequence=[[
                make_run(id=4999, run_number=99, head_sha=SHA_B, status="in_progress", conclusion=None),
                make_run(id=5002, run_number=101, head_sha=SHA_B, event="pull_request", status="in_progress", conclusion=None),
                make_run(id=5003, run_number=102, head_sha=SHA_B, head_repository={"full_name": "other/fx"}, status="in_progress", conclusion=None),
                make_run(id=5004, run_number=103, head_sha=SHA_B, head_branch="other", status="in_progress", conclusion=None),
                make_run(id=5005, run_number=104, head_sha=SHA_B, path=".github/workflows/nightly.yml", status="in_progress", conclusion=None),
                make_run(id=5006, run_number=105, head_sha="not-a-sha", status="in_progress", conclusion=None),
                make_run(id=5007, run_number=106, head_sha=SHA_B + "\n", status="in_progress", conclusion=None),
                make_run(id=True, run_number=107, head_sha=SHA_B, status="in_progress", conclusion=None),
                make_run(id=4998, run_number=True, head_sha=SHA_B, status="in_progress", conclusion=None),
            ]],
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(output, "")
        self.assertGreaterEqual(state["recent_calls"], 2)
        self.assertIn(f"newest seen matching run: run 4999 (#99, in_progress/None, sha {SHA_B}); 2/9 matching in response", done.stdout)
        self.assertIn("run conclusion: cancelled", done.stdout)

    def test_gate_waits_within_grace_window_for_delayed_superseding_run(self) -> None:
        done, output, state = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")]],
            },
            recent_sequence=[
                [],
                [make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")],
                [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)],
            ],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
            grace_seconds="2.0",
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_B}\n", output)
        self.assertEqual(state["recent_calls"], 3)
        self.assertEqual(done.stdout.count("waiting up to 2s for a superseding pr.yml push run on main"), 1, done.stdout)
        self.assertIn("switching to newer pr.yml run 5002", done.stdout)

    def test_gate_fails_immediately_when_superseding_grace_is_zero_and_logs_none(self) -> None:
        done, output, state = self._run_dev_gate(
            {HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]]},
            recent_sequence=[[]],
            grace_seconds="0",
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(output, "")
        self.assertEqual(state["recent_calls"], 1)
        self.assertNotIn("waiting up to", done.stdout)
        self.assertIn("No superseding pr.yml push run on main found after 0s for run 5001", done.stdout)
        self.assertIn("newest seen matching run: none; 0/0 matching in response", done.stdout)

    def test_gate_superseding_grace_recovers_after_transient_error(self) -> None:
        done, output, state = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="success")]],
            },
            recent_sequence=[
                [],
                "fail",
                [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)],
            ],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
            grace_seconds="2.0",
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_B}\n", output)
        self.assertEqual(state["recent_calls"], 3)

    def test_gate_superseding_grace_does_not_reset_on_transient_error(self) -> None:
        done, output, state = self._run_dev_gate(
            {HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]]},
            recent_sequence=[[], "fail"] * 20,
            grace_seconds="0.3",
            total_seconds="1.5",
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(output, "")
        self.assertGreaterEqual(state["recent_calls"], 3)
        self.assertNotIn("Timed out", done.stdout)
        self.assertRegex(done.stdout, r"No superseding pr\.yml push run on main found after \d+s for run 5001")
        self.assertIn("newest seen matching run: none; 0/0 matching in response", done.stdout)
        self.assertIn("did not pass for", done.stdout)

    def test_gate_gives_each_cancelled_run_its_own_superseding_grace_window(self) -> None:
        done, output, _ = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="cancelled")]],
                SHA_C: [[make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="completed", conclusion="success")]],
            },
            recent_sequence=[
                [],
                [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)],
                [],
                [make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="pending", conclusion=None)],
            ],
            check_runs_by_suite={9503: {"check_runs": [make_check_run(run_id=5003, job_id=3, conclusion="success")]}},
            grace_seconds="2.0",
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={SHA_C}\n", output)
        self.assertIn("pr.yml run 5001 for", done.stdout)
        self.assertIn("pr.yml run 5002 for", done.stdout)
        self.assertEqual(done.stdout.count("waiting up to 2s for a superseding pr.yml push run on main"), 2, done.stdout)

    def test_gate_does_not_switch_when_started_attempt_2_or_non_main_ref(self) -> None:
        newer = [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="pending", conclusion=None)]]
        cases = (
            (
                "observed in_progress before cancel",
                [
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="in_progress", conclusion=None)],
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")],
                ],
                {},
                "refs/heads/main",
            ),
            (
                "attempt 1 cancelled with CI job",
                [[make_run(id=5001, check_suite_id=9501, run_number=100, run_attempt=1, status="completed", conclusion="cancelled")]],
                {9501: {"check_runs": [make_check_run(run_id=5001, job_id=1, conclusion="cancelled")]}},
                "refs/heads/main",
            ),
            (
                "attempt 2 cancelled with 0 CI jobs",
                [[make_run(id=5001, check_suite_id=9501, run_number=100, run_attempt=2, status="completed", conclusion="cancelled")]],
                {},
                "refs/heads/main",
            ),
            (
                "attempt 2 cancelled after attempt 1 failed",
                [[make_run(id=5001, check_suite_id=9501, run_number=100, run_attempt=2, status="completed", conclusion="cancelled")]],
                {9501: {"check_runs": [make_check_run(run_id=5001, job_id=1, conclusion="failure")]}},
                "refs/heads/main",
            ),
            (
                "attempt 1 failure with 0 CI jobs",
                [[make_run(id=5001, check_suite_id=9501, run_number=100, run_attempt=1, status="completed", conclusion="failure")]],
                {},
                "refs/heads/main",
            ),
            (
                "non-main ref",
                [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                {},
                "refs/heads/topic",
            ),
        )
        for label, head_seq, checks, ref in cases:
            with self.subTest(label=label):
                done, output, state = self._run_dev_gate(
                    {HEAD_SHA: head_seq},
                    recent_sequence=newer,
                    check_runs_by_suite=checks,
                    run_ref=ref,
                    appear_seconds="0",
                )
                self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                self.assertEqual(output, "")
                self.assertEqual(state["recent_calls"], 0)

    def test_gate_records_in_progress_when_switching_from_recent_runs(self) -> None:
        done, output, state = self._run_dev_gate(
            {
                HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]],
                SHA_B: [[make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="completed", conclusion="cancelled")]],
                SHA_C: [[make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="completed", conclusion="success")]],
            },
            recent_sequence=[
                [make_run(id=5002, check_suite_id=9502, run_number=101, head_sha=SHA_B, status="in_progress", conclusion=None)],
                [make_run(id=5003, check_suite_id=9503, run_number=102, head_sha=SHA_C, status="completed", conclusion="success")],
            ],
            check_runs_by_suite={9503: {"check_runs": [make_check_run(run_id=5003, job_id=3, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(output, "")
        self.assertEqual(state["recent_calls"], 1)
        self.assertIn(f"did not pass for {SHA_B}", done.stdout)

    def test_gate_does_not_spin_on_stale_same_sha_filtered_read(self) -> None:
        done, output, state = self._run_dev_gate(
            {
                HEAD_SHA: [
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")],
                    # Stale filtered read returns only the old cancelled run before the newer run appears.
                    [make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")],
                    [
                        make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled"),
                        make_run(id=5002, check_suite_id=9502, run_number=101, status="completed", conclusion="success"),
                    ],
                ],
            },
            recent_sequence=[[make_run(id=5002, check_suite_id=9502, run_number=101, status="completed", conclusion="success")]],
            check_runs_by_suite={9502: {"check_runs": [make_check_run(run_id=5002, job_id=2, conclusion="success")]}},
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"sha={HEAD_SHA}\n", output)
        self.assertEqual(state["recent_calls"], 1)

    def test_gate_stops_after_five_consecutive_recent_runs_api_errors(self) -> None:
        done, output, state = self._run_dev_gate(
            {HEAD_SHA: [[make_run(id=5001, check_suite_id=9501, run_number=100, status="completed", conclusion="cancelled")]]},
            recent_sequence=["fail"],
        )
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(output, "")
        self.assertEqual(state["recent_calls"], 5)
        self.assertIn("5 consecutive recent runs API errors", done.stdout)

    def test_select_handles_superseding_gate_sha_when_origin_main_was_rewound(self) -> None:
        script = extract_dev_job_python("select")
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            origin_dir = root / "origin.git"
            seed_dir = root / "seed"
            repo_dir = root / "repo"
            identity = ["-c", "user.name=Example", "-c", "user.email=example@example.com", "-c", "commit.gpgsign=false"]

            def git(cwd: pathlib.Path, *args: str) -> str:
                return subprocess.run(["git", *identity, *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()

            def commit(cwd: pathlib.Path, name: str) -> str:
                (cwd / name).write_text(name, encoding="utf-8")
                git(cwd, "add", name)
                git(cwd, "commit", "-q", "-m", name)
                return git(cwd, "rev-parse", "HEAD")

            origin_dir.mkdir()
            git(origin_dir, "init", "-q", "--bare", "-b", "main")
            seed_dir.mkdir()
            git(seed_dir, "init", "-q", "-b", "main")
            git(seed_dir, "remote", "add", "origin", str(origin_dir))
            base = commit(seed_dir, "base")
            head = commit(seed_dir, "head")
            git(seed_dir, "push", "-q", "origin", "main")
            subprocess.run(["git", *identity, "clone", "-q", str(origin_dir), str(repo_dir)], check=True)
            git(repo_dir, "checkout", "-q", "--detach", head)

            # Advance origin/main past head after cloning so repo_dir lacks the
            # newer objects and its origin/main points at head (matching a
            # checkout rewound to github.sha by actions/checkout@v4).
            git(seed_dir, "checkout", "-q", "-b", "topic")
            topic = commit(seed_dir, "topic")
            git(seed_dir, "checkout", "-q", "main")
            git(seed_dir, "merge", "-q", "--no-ff", "-m", "merge topic", "topic")
            superseding = git(seed_dir, "rev-parse", "HEAD")
            newer = commit(seed_dir, "newer")
            git(seed_dir, "push", "-q", "origin", "main")

            cases = (
                ("newer than channel", superseding, base, 0, f"needed=true\nsha={superseding}\n"),
                ("equal to channel", superseding, superseding, 0, "needed=false\nsha=\n"),
                ("ancestor of channel", superseding, newer, 0, "needed=false\nsha=\n"),
                ("empty channel", superseding, "", 0, f"needed=true\nsha={superseding}\n"),
                ("empty gate sha fails closed", "", base, 1, ""),
                ("invalid gate sha fails closed", "main", base, 1, ""),
                ("trailing newline gate sha fails closed", superseding + "\n", base, 1, ""),
                ("off first-parent history fails closed", topic, base, 1, ""),
            )
            for label, gate_sha, channel_sha, expected_rc, expected_out in cases:
                with self.subTest(label=label):
                    git(repo_dir, "update-ref", "refs/remotes/origin/main", head)
                    out_file = root / "github_output"
                    out_file.unlink(missing_ok=True)
                    env = {
                        **os.environ,
                        "PYTHONPATH": str(REPO_ROOT),
                        "GITHUB_OUTPUT": str(out_file),
                        "REPO": REPO,
                        "GATE_RESULT": "success",
                        "GATE_SHA": gate_sha,
                        "HEAD_SHA": head,
                        "CHANNEL_SHA": channel_sha,
                    }
                    done = subprocess.run([sys.executable, "-c", script], cwd=repo_dir, env=env, capture_output=True, text=True, timeout=15)
                    self.assertEqual(done.returncode, expected_rc, done.stdout + done.stderr)
                    actual_out = out_file.read_text(encoding="utf-8") if out_file.exists() else ""
                    self.assertEqual(actual_out, expected_out)
                    self.assertEqual(git(repo_dir, "rev-parse", "HEAD"), head)

            # A broken fetch fails closed rather than falling back to a rewound origin/main.
            git(repo_dir, "update-ref", "refs/remotes/origin/main", head)
            git(repo_dir, "remote", "set-url", "origin", str(root / "missing.git"))
            out_file = root / "github_output"
            out_file.unlink(missing_ok=True)
            env = {
                **os.environ,
                "PYTHONPATH": str(REPO_ROOT),
                "GITHUB_OUTPUT": str(out_file),
                "REPO": REPO,
                "GATE_RESULT": "success",
                "GATE_SHA": superseding,
                "HEAD_SHA": head,
                "CHANNEL_SHA": base,
            }
            done = subprocess.run([sys.executable, "-c", script], cwd=repo_dir, env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertFalse(out_file.exists())


if __name__ == "__main__":
    unittest.main()
