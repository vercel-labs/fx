"""Rerun a failed `pr.yml` push run on `main` once automatically.

Triggered by `.github/workflows/main-ci-rerun.yml` on `workflow_run: completed`
for `.github/workflows/pr.yml`. Only a failed attempt-1 `push` run on `main` in
the same repository is eligible: `pull_request`, `merge_group`, cancelled runs,
and attempt >= 2 never trigger a rerun.

Before calling `gh run rerun <id> --failed`, the script re-fetches the live run
and checks recent `pr.yml` push runs on `main`:
- If the run is no longer completed/failure/attempt 1 (for example, someone
  already started a manual rerun), it exits 0 without rerunning.
- If a newer `pr.yml` push run on `main` already passed (`success`), or is
  already waiting in the single pending concurrency slot of `pr-refs/heads/main`
  (`queued`, `waiting`, `pending`, `requested`), it skips the rerun so an older
  attempt 2 can never evict a newer pending push or waste runners behind a newer
  green commit.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.zig_imports import display, show_error

PR_WORKFLOW_PATH = ".github/workflows/pr.yml"
TARGET_BRANCH = "main"
GH_TIMEOUT_SECONDS = 60
RECENT_RUNS_LIMIT = 20
PENDING_STATUSES = frozenset({"queued", "waiting", "pending", "requested"})

GhRunner = Callable[[Sequence[str]], tuple[int, str, str]]


class MainCiRerunError(Exception):
    pass


def _run_gh(args: Sequence[str]) -> tuple[int, str, str]:
    try:
        completed = child_process.run(
            ["gh", *args],
            timeout_s=GH_TIMEOUT_SECONDS,
            text=True,
            check=False,
        )
    except subprocess.TimeoutExpired:
        raise MainCiRerunError(f"gh did not finish in {GH_TIMEOUT_SECONDS} s") from None
    except OSError as error:
        raise MainCiRerunError(f"cannot run gh: {error.strerror or error}") from None
    return completed.returncode, completed.stdout, completed.stderr


def _repo_full_name(value: object) -> str | None:
    if isinstance(value, Mapping):
        name = value.get("full_name")
        if isinstance(name, str) and name:
            return name
    return None


def _run_order_key(run: Mapping[str, object]) -> tuple[int, int]:
    run_number = run.get("run_number")
    run_id = run.get("id")
    return (
        run_number if isinstance(run_number, int) else 0,
        run_id if isinstance(run_id, int) else 0,
    )


def eligible_for_rerun(run: Mapping[str, object], *, repo: str, branch: str = TARGET_BRANCH) -> tuple[bool, str]:
    """Return `(eligible, reason)` for one `workflow_run` object."""
    if run.get("path") != PR_WORKFLOW_PATH:
        return False, f"workflow path is {run.get('path')!r}, not {PR_WORKFLOW_PATH!r}"
    if run.get("event") != "push":
        return False, f"event is {run.get('event')!r}, not 'push'"
    if run.get("head_branch") != branch:
        return False, f"branch is {run.get('head_branch')!r}, not {branch!r}"
    if run.get("status") != "completed":
        return False, f"status is {run.get('status')!r}, not 'completed'"
    if run.get("conclusion") != "failure":
        return False, f"conclusion is {run.get('conclusion')!r}, not 'failure'"
    attempt = run.get("run_attempt")
    if type(attempt) is not int or attempt != 1:
        return False, f"run_attempt is {attempt!r}, not 1"
    if _repo_full_name(run.get("repository")) != repo:
        return False, f"repository is {_repo_full_name(run.get('repository'))!r}, not {repo!r}"
    if _repo_full_name(run.get("head_repository")) != repo:
        return False, f"head_repository is {_repo_full_name(run.get('head_repository'))!r}, not {repo!r}"
    if type(run.get("id")) is not int:
        return False, "run id is missing"
    return True, "eligible failed attempt-1 push run on main"


def newer_run_supersedes(
    target_run: Mapping[str, object],
    recent_runs: Sequence[Mapping[str, object]],
    *,
    repo: str,
    branch: str = TARGET_BRANCH,
) -> str | None:
    """Return a reason to skip rerunning `target_run` if a newer `pr.yml` push
    run on `main` already succeeded or is already waiting in the single pending
    concurrency slot (which rerunning an older run would evict)."""
    target_key = _run_order_key(target_run)
    for other in recent_runs:
        if not isinstance(other, Mapping):
            continue
        if other.get("id") == target_run.get("id"):
            continue
        if (
            other.get("path") != PR_WORKFLOW_PATH
            or other.get("event") != "push"
            or other.get("head_branch") != branch
            or _repo_full_name(other.get("head_repository")) != repo
        ):
            continue
        if _run_order_key(other) <= target_key:
            continue
        other_id = other.get("id")
        other_sha = str(other.get("head_sha") or "")[:10]
        other_status = other.get("status")
        other_conclusion = other.get("conclusion")
        if other_status == "completed" and other_conclusion == "success":
            return f"newer main push run {other_id} ({other_sha}) already succeeded"
        if other_status in PENDING_STATUSES:
            return (
                f"newer main push run {other_id} ({other_sha}) is already {other_status}; "
                "skipping rerun so attempt 2 does not evict it from pr-refs/heads/main"
            )
    return None


def _gh_json(gh: GhRunner, api_path: str) -> dict[str, object]:
    code, stdout, stderr = gh(["api", api_path])
    if code != 0:
        raise MainCiRerunError(f"gh api {api_path} exited {code}: {(stderr or stdout).strip()}")
    try:
        data = json.loads(stdout)
    except json.JSONDecodeError as error:
        raise MainCiRerunError(f"gh api {api_path} returned invalid JSON: {error}") from None
    if not isinstance(data, dict):
        raise MainCiRerunError(f"gh api {api_path} returned non-object JSON")
    return data


def rerun_failed_once(
    *,
    repo: str,
    run_id: int,
    branch: str = TARGET_BRANCH,
    gh: GhRunner = _run_gh,
) -> tuple[str, str]:
    """Re-verify `run_id` live and invoke `gh run rerun <id> --failed` once.

    Returns `(action, reason)` where `action` is `"rerun"` or `"skipped"`.
    """
    live_run = _gh_json(gh, f"repos/{repo}/actions/runs/{run_id}")
    ok, reason = eligible_for_rerun(live_run, repo=repo, branch=branch)
    if not ok:
        return "skipped", f"run {run_id} is not eligible: {reason}"

    recent_payload = _gh_json(
        gh,
        f"repos/{repo}/actions/workflows/pr.yml/runs?branch={branch}&event=push&per_page={RECENT_RUNS_LIMIT}",
    )
    raw_runs = recent_payload.get("workflow_runs")
    if not isinstance(raw_runs, list):
        raise MainCiRerunError("recent workflow runs response missing workflow_runs list")
    supersede_reason = newer_run_supersedes(live_run, raw_runs, repo=repo, branch=branch)
    if supersede_reason is not None:
        return "skipped", f"run {run_id} skipped: {supersede_reason}"

    code, stdout, stderr = gh(["run", "rerun", str(run_id), "--repo", repo, "--failed"])
    if code != 0:
        detail = (stderr or stdout).strip()
        if "cannot be rerun" in detail.lower() or "already running" in detail.lower():
            return "skipped", f"run {run_id} could not be rerun ({detail})"
        raise MainCiRerunError(f"gh run rerun {run_id} --failed exited {code}: {detail}")

    sha = str(live_run.get("head_sha") or "")[:10]
    return "rerun", f"triggered attempt 2 (--failed) for pr.yml push run {run_id} on {branch} ({sha})"


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.main_ci_rerun")
    parser.add_argument("--repo", default=os.environ.get("REPO", ""))
    parser.add_argument("--run-id", type=int, default=int(os.environ["RUN_ID"]) if os.environ.get("RUN_ID") else None)
    parser.add_argument("--branch", default=TARGET_BRANCH)
    args = parser.parse_args(argv)
    if not args.repo or args.run_id is None:
        print("main_ci_rerun: --repo and --run-id are required", file=sys.stderr)
        return 2
    try:
        action, reason = rerun_failed_once(repo=args.repo, run_id=args.run_id, branch=args.branch)
    except MainCiRerunError as error:
        show_error("main_ci_rerun", error)
        return 1
    print(f"main_ci_rerun [{action}]: {display(reason)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
