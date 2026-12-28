"""Decide and report the scheduled full macOS E2E run.

`.github/workflows/nightly.yml` (`macos-e2e`) runs every root `tests/e2e/*.test.ts` file
on macOS for main's newest commit. Its first job runs `gate`: a scheduled run
whose commit the last finished run already tested does nothing, and a
dispatch always runs. Its last job runs `report` with the result of the build
and the E2E shards in the `NEEDS` environment variable and the files the
shards still failed after their retry in `--failed-dir`. On main, a run with a
failed or unfinished job opens the issue "Scheduled macOS E2E failed", or
comments on it when it is open, naming the commit and the failed files; a run
in which every job passed closes it. A run that only skipped changes nothing.
`release_dry_run` owns the outcome rule and the issue lookup.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import sys
from collections.abc import Mapping, Sequence

from scripts import release_dry_run
from scripts.release_dry_run import GhRunner, ReleaseDryRunError, outcome, parse_needs, run_gh
from scripts.zig_imports import show_error

ISSUE_TITLE = "Scheduled macOS E2E failed"
WORKFLOW = "nightly.yml"
BUILD_JOB = "Build fx for macOS arm64"
# The newest finished run is among the newest runs; nightly.yml also runs
# sub-daily PGSO schedules that skip macOS E2E, so check enough recent runs.
RUN_LIST_LIMIT = 40
FINISHED = ("success", "failure")
# Each shard writes the units it still failed to a file named like this.
FAILED_LIST_GLOB = "failed-units-*.txt"


def last_tested_commit(runs: Sequence[Mapping[str, object]], current_run_id: int) -> str | None:
    """The commit of the newest run, other than this one, that finished with a
    pass or a failure. A cancelled or timed-out run did not test its commit."""
    for run in runs:
        if run.get("databaseId") == current_run_id:
            continue
        if run.get("conclusion") in FINISHED and isinstance(run.get("headSha"), str):
            return run["headSha"]  # type: ignore[return-value]
    return None


def should_run(event: str, commit: str, runs: Sequence[Mapping[str, object]], current_run_id: int) -> bool:
    if event != "schedule":
        return True
    return last_tested_commit(runs, current_run_id) != commit


def _run_tested_macos_e2e(repo: str, run_id: int, gh: GhRunner) -> bool:
    """Whether `run_id` actually ran macOS E2E (not a sub-daily nightly run
    that skipped it): its macOS E2E build job finished with success or failure."""
    listed = gh(
        ["api", "--paginate", "--slurp", f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100"],
        None,
    )
    try:
        pages = json.loads(listed)
        if not isinstance(pages, list):
            raise TypeError
        jobs = [job for page in pages if isinstance(page, dict) for job in page.get("jobs", []) if isinstance(job, dict)]
    except (json.JSONDecodeError, TypeError):
        raise ReleaseDryRunError("gh api did not return a list of jobs") from None
    return any(job.get("name") == BUILD_JOB and job.get("conclusion") in FINISHED for job in jobs)


def finished_runs(repo: str, gh: GhRunner) -> list[dict[str, object]]:
    listed = gh(
        [
            "run", "list", "--repo", repo, "--workflow", WORKFLOW, "--branch", "main",
            "--status", "completed", "--json", "databaseId,headSha,conclusion",
            "--limit", str(RUN_LIST_LIMIT),
        ],
        None,
    )
    try:
        runs = json.loads(listed)
        if not isinstance(runs, list) or not all(isinstance(run, dict) for run in runs):
            raise TypeError
    except (json.JSONDecodeError, TypeError):
        raise ReleaseDryRunError("gh run list did not return a list of runs") from None
    tested: list[dict[str, object]] = []
    for run in runs:
        run_id = run.get("databaseId")
        if run.get("conclusion") in FINISHED and isinstance(run_id, int) and _run_tested_macos_e2e(repo, run_id, gh):
            tested.append(run)
            # Two tested runs are enough even if current_run_id appears first.
            if len(tested) >= 2:
                break
    return tested


def read_failed_units(folder: pathlib.Path) -> list[str]:
    """Every unit the shards listed, once each, sorted."""
    units: set[str] = set()
    for path in sorted(folder.glob(FAILED_LIST_GLOB)):
        units.update(line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip())
    return sorted(units)


def failure_body(failed_jobs: Sequence[str], failed_units: Sequence[str], run_url: str, commit: str) -> str:
    jobs = "\n".join(f"- `{job}`" for job in failed_jobs)
    if failed_units:
        files = "Files that failed on macOS after their retry:\n" + "\n".join(f"- `{unit}`" for unit in failed_units)
    else:
        files = "No shard named a failed file, so a job failed before its tests or did not finish in time."
    return (
        f"The scheduled macOS E2E run failed on `{commit}`.\n\n"
        f"{files}\n\n"
        f"Jobs that failed or did not finish in time:\n{jobs}\n\n"
        f"Run: {run_url}\n\n"
        "Fix it on main; the next passing run closes this issue."
    )


def passed_body(run_url: str, commit: str) -> str:
    return f"The scheduled macOS E2E run passed on `{commit}`.\n\nRun: {run_url}"


def report(
    needs: Mapping[str, Mapping[str, object]],
    failed_units: Sequence[str],
    *,
    repo: str,
    run_url: str,
    commit: str,
    gh: GhRunner = run_gh,
) -> str:
    """Opens, comments on, or closes the issue. Returns the action."""
    state, failed_jobs = outcome(needs)
    if state == "incomplete":
        return "nothing to report: no job failed, but the run did not pass"
    numbers = release_dry_run.open_issue_numbers(repo, gh, ISSUE_TITLE)
    if state == "failed":
        body = failure_body(failed_jobs, failed_units, run_url, commit)
        if not numbers:
            gh(["issue", "create", "--repo", repo, "--title", ISSUE_TITLE, "--body-file", "-"], body)
            return "opened an issue"
        gh(["issue", "comment", str(numbers[0]), "--repo", repo, "--body-file", "-"], body)
        return f"commented on #{numbers[0]}"
    if not numbers:
        return "nothing to report: the run passed and no issue is open"
    for number in numbers:
        gh(["issue", "comment", str(number), "--repo", repo, "--body-file", "-"], passed_body(run_url, commit))
        gh(["issue", "close", str(number), "--repo", repo], None)
    return "closed " + ", ".join(f"#{number}" for number in numbers)


def preview(needs: Mapping[str, Mapping[str, object]], failed_units: Sequence[str], *, run_url: str, commit: str) -> str:
    """What `report` would post, for a run off main, which never touches the issue."""
    state, failed_jobs = outcome(needs)
    if state == "failed":
        return failure_body(failed_jobs, failed_units, run_url, commit)
    if state == "passed":
        return passed_body(run_url, commit)
    return "nothing to report: no job failed, but the run did not pass"


def write_output(name: str, value: str) -> None:
    path = os.environ.get("GITHUB_OUTPUT")
    if not path:
        raise ReleaseDryRunError("GITHUB_OUTPUT is not set")
    with open(path, "a", encoding="utf-8") as output:
        output.write(f"{name}={value}\n")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.macos_e2e")
    commands = parser.add_subparsers(dest="command", required=True)
    gate_parser = commands.add_parser("gate", help="decide whether this run tests a new commit")
    gate_parser.add_argument("--repo", required=True)
    gate_parser.add_argument("--event", required=True)
    gate_parser.add_argument("--commit", required=True)
    gate_parser.add_argument("--run-id", required=True, type=int)
    report_parser = commands.add_parser("report", help="open, update, or close the issue")
    report_parser.add_argument("--repo", required=True)
    report_parser.add_argument("--run-url", required=True)
    report_parser.add_argument("--commit", required=True)
    report_parser.add_argument("--failed-dir", required=True, type=pathlib.Path)
    report_parser.add_argument("--preview", action="store_true", help="print the issue text instead of posting it")
    args = parser.parse_args(argv)
    try:
        if args.command == "gate":
            runs = finished_runs(args.repo, run_gh) if args.event == "schedule" else []
            run = should_run(args.event, args.commit, runs, args.run_id)
            print(f"{'runs' if run else 'skips'}: {args.event} on {args.commit}")
            write_output("run", "true" if run else "false")
        else:
            needs = parse_needs(os.environ.get("NEEDS"))
            failed_units = read_failed_units(args.failed_dir)
            if args.preview:
                print(preview(needs, failed_units, run_url=args.run_url, commit=args.commit))
            else:
                print(report(needs, failed_units, repo=args.repo, run_url=args.run_url, commit=args.commit))
    except ReleaseDryRunError as error:
        show_error("macos_e2e", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
