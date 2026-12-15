"""Reads a pull request's size change from the `report.json` files that
.github/workflows/binary-size.yml already uploads, so nothing builds twice.

A target with no report, such as one whose base did not build, is unknown,
never 0. So is a report whose base is not the first parent of the merge
commit it measured: binary-size.yml compares the merge commit with the pull
request's recorded base, and when main moved since then, the delta includes
main's own changes.
"""

from __future__ import annotations

import dataclasses
import json
import pathlib
import subprocess
import time
from typing import Callable

WORKFLOW = "binary-size.yml"
TARGETS = ("x86_64-linux", "aarch64-linux")
POLL_SECONDS = 30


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
    """The name binary-size.yml gives its evidence: binary-size-evidence-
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
        base = int(report["base"]["size_bytes"])
        head = int(report["head"]["size_bytes"])
        delta = int(report["delta"]["size_bytes"])
        base_sha = str(report["base"]["source_sha"])
        head_sha = str(report["head"]["source_sha"])
    except (ValueError, KeyError, TypeError) as error:
        return TargetSize(target, None, None, None, f"report.json cannot be read: {error!r}")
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
        commit = gh_json("api", f"repos/{repo}/commits/{sha}")
        return str(commit["parents"][0]["sha"])
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, IndexError, TypeError):
        return None


def gh_json(*args: str) -> object:
    done = subprocess.run(["gh", *args], check=True, capture_output=True, text=True)
    return json.loads(done.stdout)


def find_run(repo: str, head_sha: str, wait_seconds: int) -> tuple[int | None, str]:
    """Waits for the newest finished Binary Size run of `head_sha`. Returns its
    ID, or None and why there is none."""
    deadline = time.monotonic() + wait_seconds
    while True:
        runs = gh_json(
            "api", f"repos/{repo}/actions/workflows/{WORKFLOW}/runs?head_sha={head_sha}&event=pull_request&per_page=20"
        )
        if not isinstance(runs, dict):
            raise ValueError(f"the runs reply is not an object: {type(runs).__name__}")
        found = sorted(runs.get("workflow_runs", []), key=lambda run: run["run_number"], reverse=True)
        if found and found[0]["status"] == "completed":
            return int(found[0]["id"]), ""
        if time.monotonic() >= deadline:
            why = "the Binary Size run did not finish in time" if found else "no Binary Size run for this commit"
            return None, why
        time.sleep(POLL_SECONDS)


def fetch(repo: str, head_sha: str, pr_number: int, dest: pathlib.Path, wait_seconds: int) -> list[TargetSize]:
    try:
        run_id, why = find_run(repo, head_sha, wait_seconds)
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, TypeError) as error:
        run_id, why = None, f"the Binary Size run cannot be read: {error!r}"
    if run_id is None:
        return [TargetSize(target, None, None, None, why) for target in TARGETS]
    sizes = []
    for target in TARGETS:
        folder = dest / target
        downloaded = subprocess.run(
            ["gh", "run", "download", str(run_id), "-R", repo, "-n", artifact_name(target, pr_number), "-D", str(folder)],
            capture_output=True,
            text=True,
        )
        if downloaded.returncode != 0:
            sizes.append(TargetSize(target, None, None, None, f"no {artifact_name(target, pr_number)} in run {run_id}"))
        else:
            sizes.append(read_report(target, folder / "report.json", lambda sha: first_parent(repo, sha)))
    return sizes
