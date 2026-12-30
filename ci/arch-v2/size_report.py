"""Reads a pull request's size change from the `report.json` files that
.github/workflows/pr.yml (`binary-size`) already uploads, so nothing builds twice.

A target with no report, such as one whose base did not build, is unknown,
never 0. So is a report whose base is not the first parent of the merge
commit it measured, since its delta would include main's own changes.
pr.yml's `binary-size` job measures a pull request against that first parent, so such a
report comes only from an older binary-size run.
"""

from __future__ import annotations

import dataclasses
import json
import pathlib
import re
import subprocess
import time
from typing import Callable

WORKFLOW = "pr.yml"
TARGETS = ("x86_64-linux", "aarch64-linux")
BINARY_SIZE_JOBS = frozenset({
    "ReleaseSafe delta (linux-x86_64)",
    "ReleaseSafe delta (linux-aarch64)",
})
POLL_SECONDS = 30
# Each `gh` call stops at its own deadline. While the runner waits for the
# run, a call also stops at the wait's deadline, but gets at least a second.
GH_CALL_TIMEOUT_SECONDS = 2 * 60
GH_MIN_CALL_SECONDS = 1
GH_DOWNLOAD_TIMEOUT_SECONDS = 5 * 60
COMMIT = re.compile(r"[0-9a-f]{40}")


@dataclasses.dataclass(frozen=True)
class TargetSize:
    target: str
    delta_bytes: int | None  # None: unknown
    base_bytes: int | None
    head_bytes: int | None
    note: str

    def line(self) -> str:
        if self.delta_bytes is None:
            return f"{self.target}: unknown ({self.note})"
        return f"{self.target}: {self.delta_bytes:+,} bytes (base {self.base_bytes:,}, head {self.head_bytes:,})"


def artifact_name(target: str, pr_number: int) -> str:
    """The name pr.yml's binary-size job gives its evidence: binary-size-evidence-
    <os>-<arch>-<pull request number>."""
    arch, os_name = target.split("-", 1)
    return f"binary-size-evidence-{os_name}-{arch}-{pr_number}"


def read_report(target: str, path: pathlib.Path, first_parent_of: Callable[[str], str | None]) -> TargetSize:
    """The size change in one report.json. `first_parent_of` gives a commit's
    first parent, or None when it cannot be read."""
    if not path.is_file():
        return TargetSize(target, None, None, None, "no report.json, so no base to compare")
    try:
        report = json.loads(path.read_text(encoding="utf-8"))
        raw_sizes = [report[side]["size_bytes"] for side in ("base", "head", "delta")]
        base_sha = str(report["base"]["source_sha"])
        head_sha = str(report["head"]["source_sha"])
        # JSON true and false read as Python's True and False, which are ints.
        if not all(isinstance(size, int) and not isinstance(size, bool) for size in raw_sizes):
            return TargetSize(target, None, None, None, "report.json has a size that is not a number of bytes")
        base, head, delta = raw_sizes
    except (ValueError, KeyError, TypeError) as error:
        return TargetSize(target, None, None, None, f"report.json cannot be read: {error!r}")
    if COMMIT.fullmatch(base_sha) is None or COMMIT.fullmatch(head_sha) is None:
        return TargetSize(target, None, None, None, "report.json names a source_sha that is not a commit")
    if report.get("target") != target or head - base != delta:
        return TargetSize(target, None, None, None, "report.json does not match its target or sizes")
    parent = first_parent_of(head_sha)
    if parent != base_sha:
        note = (
            f"the report's {delta:+,} bytes compare base {base_sha[:12]} with merge commit {head_sha[:12]}, "
            f"whose first parent is {parent[:12] if parent else 'unknown'}, so they include main's own changes"
        )
        return TargetSize(target, None, None, None, note)
    return TargetSize(target, delta, base, head, "")


def first_parent(repo: str, sha: str) -> str | None:
    try:
        commit = gh_json(GH_CALL_TIMEOUT_SECONDS, "api", f"repos/{repo}/commits/{sha}")
        return str(commit["parents"][0]["sha"])
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, ValueError, KeyError, IndexError, TypeError):
        return None


def gh_json(timeout_seconds: float, *args: str) -> object:
    done = subprocess.run(
        ["gh", *args], check=True, capture_output=True, text=True, errors="replace", timeout=timeout_seconds
    )
    return json.loads(done.stdout)


def _binary_size_jobs_done(repo: str, run_id: int, call_seconds: float) -> bool:
    """Whether both Linux binary-size jobs in `run_id` have finished (needed
    because arch-v2 runs inside pr.yml alongside binary-size, so waiting for
    the whole pr.yml run to complete would deadlock)."""
    pages = gh_json(
        call_seconds,
        "api",
        "--paginate",
        "--slurp",
        f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100",
    )
    if not isinstance(pages, list):
        return False
    statuses = {
        job["name"]: job.get("status")
        for page in pages
        if isinstance(page, dict)
        for job in page.get("jobs", [])
        if isinstance(job, dict) and isinstance(job.get("name"), str)
    }
    return all(statuses.get(name) == "completed" for name in BINARY_SIZE_JOBS)


def find_run(repo: str, head_sha: str, wait_seconds: int) -> tuple[int | None, str]:
    """Waits for the newest PR run of `head_sha` whose Binary Size jobs finished.
    Returns its ID, or None and why there is none. A failed or slow `gh` call is
    tried again until the deadline, since GitHub's API fails now and then."""
    deadline = time.monotonic() + wait_seconds
    while True:
        call_seconds = min(GH_CALL_TIMEOUT_SECONDS, max(GH_MIN_CALL_SECONDS, deadline - time.monotonic()))
        try:
            runs = gh_json(
                call_seconds,
                "api",
                f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?head_sha={head_sha}&event=pull_request&per_page=20",
            )
            if not isinstance(runs, dict):
                raise ValueError(f"the runs reply is not an object: {type(runs).__name__}")
            found = sorted(runs.get("workflow_runs", []), key=lambda run: run["run_number"], reverse=True)
            if found and (found[0]["status"] == "completed" or _binary_size_jobs_done(repo, int(found[0]["id"]), call_seconds)):
                return int(found[0]["id"]), ""
            why = "the Binary Size run did not finish in time" if found else "no Binary Size run for this commit"
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, ValueError) as error:
            why = f"the Binary Size run cannot be read: {error!r}"
        left = deadline - time.monotonic()
        if left <= 0:
            return None, why
        time.sleep(min(POLL_SECONDS, left))


def fetch(repo: str, head_sha: str, pr_number: int, dest: pathlib.Path, wait_seconds: int) -> list[TargetSize]:
    try:
        run_id, why = find_run(repo, head_sha, wait_seconds)
    except (OSError, KeyError, TypeError) as error:
        run_id, why = None, f"the Binary Size run cannot be read: {error!r}"
    if run_id is None:
        return [TargetSize(target, None, None, None, why) for target in TARGETS]
    sizes = []
    for target in TARGETS:
        folder = dest / target
        name = artifact_name(target, pr_number)
        try:
            downloaded = subprocess.run(
                ["gh", "run", "download", str(run_id), "-R", repo, "-n", name, "-D", str(folder)],
                capture_output=True,
                text=True,
                errors="replace",
                timeout=GH_DOWNLOAD_TIMEOUT_SECONDS,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            sizes.append(TargetSize(target, None, None, None, f"{name} cannot be downloaded from run {run_id}: {error!r}"))
            continue
        if downloaded.returncode != 0:
            sizes.append(TargetSize(target, None, None, None, f"no {name} in run {run_id}: {downloaded.stderr.strip()}"))
        else:
            sizes.append(read_report(target, folder / "report.json", lambda sha: first_parent(repo, sha)))
    return sizes
