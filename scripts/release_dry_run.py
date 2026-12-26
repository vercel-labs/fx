"""Report the nightly release dry run in one GitHub issue.

`.github/workflows/release-dry-run.yml` runs `report` as its last job, on main
only, with the result of every other job in the `NEEDS` environment variable
(the workflow's `toJSON(needs)`). A run with a failed job opens the issue
"Nightly release dry run failed", or comments on it when it is open. A
cancelled job counts too: GitHub shows a job that ran past its timeout-minutes
as cancelled, and on main nothing else cancels one but a person, since the
workflow's concurrency group never cancels a running night. A run in which
every job passed closes the open issue with a comment. A run whose jobs were
only skipped, with none failed or cancelled, changes nothing.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.zig_imports import show_error

ISSUE_TITLE = "Nightly release dry run failed"
# gh pages through this many matches; a title search finds far fewer.
ISSUE_LIST_LIMIT = 1000
GH_SECONDS = 2 * 60

GhRunner = Callable[[Sequence[str], str | None], str]


class ReleaseDryRunError(Exception):
    pass


RESULTS = ("success", "failure", "cancelled", "skipped")
NOT_FINISHED = ("failure", "cancelled")
FULL_PGSO_JOBS = frozenset({"build-linux-aarch64", "build-linux-x86_64", "build-macos-arm64"})
FAST_PGSO_JOBS = frozenset({"build-linux-aarch64-fast", "build-linux-x86_64-fast", "build-macos-arm64-fast"})


def outcome(needs: Mapping[str, Mapping[str, object]]) -> tuple[str, list[str]]:
    """Returns ("failed", IDs of jobs that failed or did not finish),
    ("passed", []), or ("incomplete", []). A job that GitHub skipped because a
    job it needs failed does not count itself; the failure is reported once,
    at its source."""
    if not needs:
        raise ReleaseDryRunError("NEEDS lists no jobs")
    results = {job: value.get("result") for job, value in needs.items()}
    for job, result in results.items():
        if result not in RESULTS:
            raise ReleaseDryRunError(f"NEEDS gives job {job!r} no known result")
    failed = sorted(job for job, result in results.items() if result in NOT_FINISHED)
    if failed:
        return "failed", failed
    inactive_jobs: frozenset[str] = frozenset()
    select = needs.get("select")
    outputs = select.get("outputs") if isinstance(select, Mapping) else None
    mode = outputs.get("pgso_mode") if isinstance(outputs, Mapping) else None
    if mode == "full" and FAST_PGSO_JOBS <= set(results):
        inactive_jobs = FAST_PGSO_JOBS
    elif mode == "fast" and FULL_PGSO_JOBS <= set(results):
        inactive_jobs = FULL_PGSO_JOBS
    if all(
        result == ("skipped" if job in inactive_jobs else "success")
        for job, result in results.items()
    ):
        return "passed", []
    return "incomplete", []


def failure_body(failed: Sequence[str], run_url: str, commit: str) -> str:
    jobs = "\n".join(f"- `{job}`" for job in failed)
    return (
        f"The nightly release dry run failed on `{commit}`.\n\n"
        f"Jobs that failed or did not finish in time:\n{jobs}\n\n"
        f"Run: {run_url}\n\n"
        "The next release run on this commit would fail the same way. "
        "Fix it on main; the next passing dry run closes this issue."
    )


def passed_body(run_url: str, commit: str) -> str:
    return f"The nightly release dry run passed on `{commit}`.\n\nRun: {run_url}"


def run_gh(args: Sequence[str], stdin: str | None) -> str:
    command = " ".join(args[:2])
    try:
        completed = child_process.run(
            ["gh", *args], timeout_s=GH_SECONDS, input=stdin, text=True, check=True
        )
    except subprocess.TimeoutExpired:
        raise ReleaseDryRunError(f"gh {command} did not finish in {GH_SECONDS} s") from None
    except OSError as error:
        raise ReleaseDryRunError(f"cannot run gh {command}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        reason = (error.stderr or "").strip()
        raise ReleaseDryRunError(
            f"gh {command} failed with status {error.returncode}" + (f": {reason}" if reason else "")
        ) from None
    return completed.stdout


def issue_number(issue: Mapping[str, object]) -> int:
    number = issue["number"]
    # bool is an int in Python, and gh never prints a number as text or a float.
    if type(number) is not int or number <= 0:
        raise ValueError
    return number


def open_issue_numbers(repo: str, gh: GhRunner, title: str = ISSUE_TITLE) -> list[int]:
    """The open issues titled exactly `title`, oldest first. The search also
    matches longer titles, so each title is compared whole."""
    listed = gh(
        [
            "issue", "list", "--repo", repo, "--state", "open",
            "--search", f'"{title}" in:title', "--json", "number,title",
            "--limit", str(ISSUE_LIST_LIMIT),
        ],
        None,
    )
    try:
        # gh prints [] when no issue matches, so empty output is a failed list.
        issues = json.loads(listed)
        if not isinstance(issues, list):
            raise TypeError
        numbers = sorted(issue_number(issue) for issue in issues if issue["title"] == title)
    except (json.JSONDecodeError, TypeError, KeyError, ValueError):
        raise ReleaseDryRunError("gh issue list did not return a list of issues") from None
    return numbers


def report(
    needs: Mapping[str, Mapping[str, object]],
    *,
    repo: str,
    run_url: str,
    commit: str,
    gh: GhRunner = run_gh,
) -> str:
    """Opens, comments on, or closes the dry run issue. Returns the action."""
    state, failed = outcome(needs)
    if state == "incomplete":
        return "nothing to report: no job failed, but the run did not pass"
    numbers = open_issue_numbers(repo, gh)
    if state == "failed":
        body = failure_body(failed, run_url, commit)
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


def parse_needs(text: str | None) -> dict[str, dict[str, object]]:
    if not text:
        raise ReleaseDryRunError("NEEDS is not set")
    try:
        needs = json.loads(text)
    except json.JSONDecodeError as error:
        raise ReleaseDryRunError(f"NEEDS is not JSON: {error.msg}") from None
    if not isinstance(needs, dict) or not all(isinstance(value, dict) for value in needs.values()):
        raise ReleaseDryRunError("NEEDS is not an object of jobs")
    return needs


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.release_dry_run")
    commands = parser.add_subparsers(dest="command", required=True)
    report_parser = commands.add_parser("report", help="open, update, or close the dry run issue")
    report_parser.add_argument("--repo", required=True)
    report_parser.add_argument("--run-url", required=True)
    report_parser.add_argument("--commit", required=True)
    args = parser.parse_args(argv)
    try:
        needs = parse_needs(os.environ.get("NEEDS"))
        print(report(needs, repo=args.repo, run_url=args.run_url, commit=args.commit))
    except ReleaseDryRunError as error:
        show_error("release_dry_run", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
