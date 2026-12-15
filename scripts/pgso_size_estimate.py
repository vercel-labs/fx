"""Estimate the PGSO sizes a pull request would give, from its ReleaseSafe build.

Binary Size builds each pull request's ReleaseSafe binary, the same build the
PGSO pipeline records as its control: a qualified manifest's
`artifacts.control.size_bytes` is, byte for byte, the size Binary Size
measures for that commit. The newest release dry run on main that passed
gives each PGSO target's candidate size and the control it came from. Their
ratio, times the pull request's ReleaseSafe size, estimates the candidate the
pull request would give. Pull requests build no macOS binary, so the macOS
arm64 estimate takes its ratio against the same night's Linux arm64 control.

An estimate that leaves less than the preferred headroom under its target's
ceiling, both read from scripts/pgso, gets a warning annotation, since PGSO
would refuse that candidate. Every estimate gets a line in the step summary.
The estimate is informational: when the nightly evidence cannot be read, it
says why and exits 0. `scripts/tests/test_pgso_size_estimate.py` tests it.
"""

from __future__ import annotations

import argparse
import dataclasses
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import time
import zipfile
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.pgso import linux, macos
from scripts.pgso.model import MIB, PREFERRED_HEADROOM_MIB
from scripts.zig_imports import display

# Every gh call of one estimate shares this budget, which ends well before
# the Binary Size step's 5-minute timeout, so the step always writes its
# summary.
TOTAL_SECONDS = 4 * 60
# No fx binary or manifest is near this size; a larger number is not a size.
MAX_SIZE_BYTES = 1 << 40
# The evidence zip holds the candidate binary too; the manifest is far smaller.
MANIFEST_MAX_BYTES = 16 * MIB
SHA = re.compile(r"[0-9a-f]{40}")
NIGHTLY_WORKFLOW = "release-dry-run.yml"


@dataclasses.dataclass(frozen=True)
class Target:
    name: str
    display_name: str
    # The ReleaseSafe target a pull request measures for this estimate.
    measured: str
    ceiling_mib: float
    # The start of the target's evidence artifact name in its PGSO workflow,
    # before `<commit>-attempt-<n>`.
    evidence_prefix: str


TARGETS = (
    Target("x86_64-linux", linux.X86_64.DISPLAY_NAME, "x86_64-linux", linux.X86_64.SIZE_CEILING_MIB, "pgso-linux-x86_64-"),
    Target("aarch64-linux", linux.ARM64.DISPLAY_NAME, "aarch64-linux", linux.ARM64.SIZE_CEILING_MIB, "pgso-linux-arm64-"),
    Target("aarch64-macos", "macOS arm64", "aarch64-linux", macos.SIZE_CEILING_MIB, "pgso-evidence-macos-arm64-"),
)
TARGETS_BY_NAME = {target.name: target for target in TARGETS}


class EstimateError(Exception):
    pass


@dataclasses.dataclass(frozen=True)
class Evidence:
    source_sha: str
    candidate_bytes: int
    control_bytes: int


@dataclasses.dataclass(frozen=True)
class Finding:
    target: Target
    release_safe_bytes: int
    estimate_bytes: int
    nightly_sha: str

    @property
    def headroom_mib(self) -> float:
        return self.target.ceiling_mib - self.estimate_bytes / MIB

    @property
    def state(self) -> str:
        """"ceiling" when the estimate is over the ceiling, "headroom" when it
        leaves less than the preferred headroom, else "ok"."""
        if self.headroom_mib < 0:
            return "ceiling"
        if self.headroom_mib < PREFERRED_HEADROOM_MIB:
            return "headroom"
        return "ok"


def positive_int(value: object) -> bool:
    return type(value) is int and 0 < value <= MAX_SIZE_BYTES


def parse_manifest(manifest: Mapping[str, object], target: Target) -> Evidence:
    """The sizes a qualified manifest of `target` records."""
    try:
        evidence = manifest["evidence"]
        identity = evidence["identity"]
        artifacts = evidence["artifacts"]
        candidate = artifacts["candidate"]["size"]
        control = artifacts["control"]
        source_sha = identity["source_sha"]
        found_target = identity["target"]
    except (KeyError, TypeError):
        raise EstimateError(f"the {target.display_name} manifest lacks its identity or sizes") from None
    if not isinstance(candidate, dict) or not isinstance(control, dict):
        raise EstimateError(f"the {target.display_name} manifest lacks its identity or sizes")
    if found_target != target.name:
        raise EstimateError(f"the {target.display_name} manifest is for {display(str(found_target))}")
    if not isinstance(source_sha, str) or not SHA.fullmatch(source_sha):
        raise EstimateError(f"the {target.display_name} manifest names no commit")
    if not positive_int(candidate.get("size_bytes")) or not positive_int(control.get("size_bytes")):
        raise EstimateError(f"the {target.display_name} manifest has no candidate or control size")
    if candidate.get("preferred_headroom_met") is not True:
        raise EstimateError(f"the {target.display_name} candidate of {source_sha} did not qualify")
    return Evidence(source_sha, candidate["size_bytes"], control["size_bytes"])


def estimate(target: Target, release_safe_bytes: int, evidence: Mapping[str, Evidence]) -> Finding:
    """`evidence` maps each PGSO target name to its night's sizes."""
    candidate = evidence[target.name]
    control = evidence[target.measured]
    if candidate.source_sha != control.source_sha:
        raise EstimateError(
            f"the {target.display_name} candidate and the {target.measured} control come from different commits"
        )
    estimate_bytes = round(release_safe_bytes * candidate.candidate_bytes / control.control_bytes)
    return Finding(target, release_safe_bytes, estimate_bytes, candidate.source_sha)


def margin(finding: Finding) -> str:
    side = "under" if finding.headroom_mib >= 0 else "over"
    return f"{abs(finding.headroom_mib):.3f} MiB {side}"


def summary_line(finding: Finding) -> str:
    target = finding.target
    verdict = {
        "ok": "within the preferred headroom",
        "headroom": f"less than the {PREFERRED_HEADROOM_MIB:.3f} MiB preferred headroom, so PGSO would refuse it",
        "ceiling": "over the ceiling, so PGSO would fail",
    }[finding.state]
    return (
        f"- {target.display_name}: about {finding.estimate_bytes / MIB:.3f} MiB after PGSO, "
        f"{margin(finding)} the {target.ceiling_mib:.3f} MiB ceiling: {verdict}. "
        f"From this pull request's {target.measured} ReleaseSafe size, {finding.release_safe_bytes:,} bytes, "
        f"and the nightly of `{finding.nightly_sha[:10]}`."
    )


def annotation(finding: Finding) -> str | None:
    if finding.state == "ok":
        return None
    target = finding.target
    return (
        f"::warning title=PGSO size estimate::{target.display_name} would be about "
        f"{finding.estimate_bytes / MIB:.3f} MiB after PGSO, {margin(finding)} its "
        f"{target.ceiling_mib:.3f} MiB ceiling; PGSO needs {PREFERRED_HEADROOM_MIB:.3f} MiB. "
        "This estimate is informational; the PGSO qualification decides."
    )


Gh = Callable[[Sequence[str]], bytes]


class Deadline:
    """The end of the estimate's time budget, by the monotonic clock."""

    def __init__(self, seconds: float, clock: Callable[[], float] = time.monotonic) -> None:
        self.clock = clock
        self.seconds = seconds
        self.end = clock() + seconds

    def remaining(self) -> float:
        return self.end - self.clock()


def gh_runner(deadline: Deadline) -> Gh:
    """Runs gh, each call with what is left of `deadline`."""

    def run(args: Sequence[str]) -> bytes:
        return run_gh(args, deadline)

    return run


def run_gh(args: Sequence[str], deadline: Deadline) -> bytes:
    command = " ".join(args[:2]).split("?")[0]
    remaining = deadline.remaining()
    if remaining <= 0:
        raise EstimateError(f"the estimate ran out of its {deadline.seconds:.0f} s before gh {command}")
    try:
        completed = child_process.run(["gh", *args], timeout_s=remaining, check=True)
    except subprocess.TimeoutExpired:
        raise EstimateError(f"gh {command} did not finish within the estimate's {deadline.seconds:.0f} s") from None
    except OSError as error:
        raise EstimateError(f"cannot run gh {command}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        reason = (error.stderr or b"").decode("utf-8", "replace").strip()
        raise EstimateError(f"gh {command} failed with status {error.returncode}" + (f": {display(reason)}" if reason else "")) from None
    return completed.stdout


def gh_json(gh: Gh, path: str) -> Mapping[str, object]:
    text = gh(["api", path])
    try:
        answer = json.loads(text)
    except ValueError:
        raise EstimateError(f"gh api {path.split('?')[0]} did not return JSON") from None
    if not isinstance(answer, dict):
        raise EstimateError(f"gh api {path.split('?')[0]} did not return an object")
    return answer


def newest_passed_nightly(repo: str, gh: Gh) -> tuple[int, str, int]:
    """The run id, head commit, and attempt of the newest release dry run on
    main that passed."""
    runs = gh_json(gh, f"repos/{repo}/actions/workflows/{NIGHTLY_WORKFLOW}/runs?branch=main&status=success&per_page=1")
    listed = runs.get("workflow_runs")
    if not isinstance(listed, list) or not listed:
        raise EstimateError("no release dry run on main has passed")
    run = listed[0]
    if not isinstance(run, dict) or run.get("conclusion") != "success" or run.get("head_branch") != "main":
        raise EstimateError("the newest release dry run listed did not pass on main")
    run_id, head_sha, attempt = run.get("id"), run.get("head_sha"), run.get("run_attempt")
    if not positive_int(run_id) or not isinstance(head_sha, str) or not SHA.fullmatch(head_sha) or not positive_int(attempt):
        raise EstimateError("the newest passed release dry run has no id, commit, or attempt")
    return run_id, head_sha, attempt


def read_evidence(repo: str, run: tuple[int, str, int], target: Target, gh: Gh) -> Evidence:
    """The target's manifest from the run, from its newest attempt that
    uploaded one: a rerun of failed jobs leaves a passed job's artifact under
    the attempt it ran in."""
    run_id, head_sha, attempt = run
    for number in range(attempt, 0, -1):
        name = f"{target.evidence_prefix}{head_sha}-attempt-{number}"
        listed = gh_json(gh, f"repos/{repo}/actions/runs/{run_id}/artifacts?name={name}")
        found = listed.get("artifacts")
        if not isinstance(found, list):
            raise EstimateError(f"the artifact list of run {run_id} is not a list")
        artifacts = [item for item in found if isinstance(item, dict) and not item.get("expired")]
        if artifacts:
            break
    else:
        raise EstimateError(f"run {run_id} has no {target.display_name} evidence left")
    artifact_id = artifacts[0].get("id")
    if not positive_int(artifact_id):
        raise EstimateError(f"the {target.display_name} evidence of run {run_id} has no id")
    archive = gh(["api", f"repos/{repo}/actions/artifacts/{artifact_id}/zip"])
    try:
        with zipfile.ZipFile(io.BytesIO(archive)) as opened:
            info = opened.getinfo("manifest.json")
            if info.file_size > MANIFEST_MAX_BYTES:
                raise EstimateError(f"the {target.display_name} manifest is over {MANIFEST_MAX_BYTES // MIB} MiB")
            manifest = json.loads(opened.read(info))
    except (zipfile.BadZipFile, KeyError, ValueError):
        raise EstimateError(f"the {target.display_name} evidence of run {run_id} holds no readable manifest.json") from None
    if not isinstance(manifest, dict):
        raise EstimateError(f"the {target.display_name} manifest is not an object")
    return parse_manifest(manifest, target)


def findings(repo: str, measured: str, release_safe_bytes: int, gh: Gh) -> list[Finding]:
    targets = [target for target in TARGETS if target.measured == measured]
    if not targets:
        raise EstimateError(f"no PGSO target is estimated from {display(measured)}")
    run = newest_passed_nightly(repo, gh)
    needed = {target.name for target in targets} | {target.measured for target in targets}
    evidence = {name: read_evidence(repo, run, TARGETS_BY_NAME[name], gh) for name in sorted(needed)}
    return [estimate(target, release_safe_bytes, evidence) for target in targets]


def report(found: Sequence[Finding]) -> tuple[list[str], list[str]]:
    """The step summary's lines and the annotations to print."""
    lines = ["", "## PGSO size estimate", "", "Informational: the PGSO qualification decides.", ""]
    lines += [summary_line(finding) for finding in found]
    return lines, [text for text in (annotation(finding) for finding in found) if text]


def skipped(why: str) -> tuple[list[str], list[str]]:
    print(f"::notice title=PGSO size estimate::skipped: {why}")
    return ["", "## PGSO size estimate", "", f"Skipped: {why}."], []


def estimate_report(
    repo: str,
    measured: str,
    binary: pathlib.Path,
    gh: Gh,
    *,
    output_json: pathlib.Path | None = None,
) -> tuple[list[str], list[str]]:
    """The summary lines and annotations, or a skip with its reason. It never
    raises: the estimate is informational, so a fault in it, even a bug,
    ends in its own message and never fails the Binary Size job."""
    try:
        size = binary.stat().st_size
        if size <= 0:
            raise EstimateError("the ReleaseSafe binary is empty")
        found = findings(repo, measured, size, gh)
    except (EstimateError, OSError) as error:
        return skipped(display(str(error)))
    except Exception as error:  # noqa: BLE001: see the docstring; the message names the fault.
        return skipped(display(f"the estimate stopped on {type(error).__name__}: {error}"))
    if output_json is not None and found:
        write_ratios(output_json, measured, size, found)
    return report(found)


def write_ratios(path: pathlib.Path, measured: str, size: int, found: Sequence[Finding]) -> None:
    """Writes each target's estimate and PGSO ratio for the size attribution.
    The file is optional, so a failed write gives a notice and keeps the
    estimate."""
    payload = {
        "measured_target": measured,
        "release_safe_bytes": size,
        "nightly_sha": found[0].nightly_sha,
        "targets": {
            item.target.name: {
                "estimate_bytes": item.estimate_bytes,
                "ratio": item.estimate_bytes / size,
                "ceiling_mib": item.target.ceiling_mib,
                "state": item.state,
            }
            for item in found
        },
    }
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    except OSError as error:
        print(f"::notice title=PGSO size estimate::could not write {display(str(path))}: {display(str(error))}")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.pgso_size_estimate")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--measured-target", required=True)
    parser.add_argument("--release-safe-binary", type=pathlib.Path, required=True)
    parser.add_argument("--output-json", type=pathlib.Path, default=None)
    args = parser.parse_args(argv)
    deadline = Deadline(TOTAL_SECONDS)
    lines, annotations = estimate_report(
        args.repo,
        args.measured_target,
        args.release_safe_binary,
        gh_runner(deadline),
        output_json=args.output_json,
    )
    for text in annotations:
        print(text)
    print("\n".join(lines))
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        try:
            with open(summary_path, "a", encoding="utf-8") as summary:
                summary.write("\n".join(lines) + "\n")
        except OSError as error:
            print(f"::notice title=PGSO size estimate::could not write the step summary: {display(str(error))}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
