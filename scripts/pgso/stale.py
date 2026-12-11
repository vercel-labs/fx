"""Build a PGSO candidate early, from the last qualified night's profile.

The nightly release dry run qualifies a PGSO candidate with fresh profiles and
strict identity checks, so a change that breaks the pipeline (an IR outliner
or parser error, an `ir_size.py` pass, profile-use stderr, the size ceiling or
its headroom) shows up only the next night. This mode finds it within hours.
It changes nothing in the nightly or release qualification, which never call
it.

`find-profile` names the newest release dry run on main whose aggregate
qualification of the target passed, and its candidate artifact. That artifact
is the one source of the profile: `profiles/merged.profdata`, the production
profile after the benchmark supplements and the startup exemption, and the
function lists the night's candidate build wrote to `logs/`. TARGETS names
each target's nightly job and artifact; Linux arm64 and macOS arm64 have one.

`candidate` rebuilds the control and the bitcode from this checkout, applies
that profile with the night's lists, outlines, runs the `ir_size.py` passes,
links, and runs the candidate gates: the binary layout against the control, the
release-safe IR evidence, the target's size ceiling and the preferred headroom,
and the candidate's `help` and `--version`. Code changed since the night no longer
matches its profile records, and LLVM compiles those functions as unprofiled
after a hash-mismatch warning. This mode accepts such warnings for at most
MAX_STALE_MISMATCH_SHARE of the profile's functions; any other stderr from
profile use is judged by the nightly's own rule (`check_profile_use_stderr`).

`already-checked` says whether a scheduled check of a commit already built and
reported. `report` opens or comments on the target's issue when a run on main
fails, and closes it when one passes.

Usage:
  python3 -m scripts.pgso.stale find-profile --repo OWNER/NAME [--target T]
  python3 -m scripts.pgso.stale candidate --profile-dir DIR --output-dir DIR --llvm-bin DIR [--target T] [--zig ZIG]
  python3 -m scripts.pgso.stale already-checked --repo OWNER/NAME --sha SHA --run-id ID [--target T]
  python3 -m scripts.pgso.stale report --repo OWNER/NAME --result success|failure --run-url URL --commit SHA [--target T]
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import pathlib
import re
import sys
from collections.abc import Callable, Mapping, Sequence

from scripts import release_dry_run
from scripts.pgso import platforms
from scripts.pgso.model import PgsoError, copy_file, read_sha256, read_text, write_text
from scripts.pgso.pipeline import (
    ArtifactSpec,
    PipelinePaths,
    apply_profile,
    build_control,
    check_profile_use_stderr,
    emit_bitcode,
    link_candidate,
    verify_candidate,
)
from scripts.pgso.runner import emit_progress, run_checked
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]

# The share of the night's profiled functions whose records may no longer
# match this commit's code. Past it, the profile has drifted too far from the
# code for the candidate to show what the nightly would build. Measured on
# Dec 11: a profile 508 commits old had 343 of 15,512 functions mismatched
# (2.2%).
MAX_STALE_MISMATCH_SHARE = 0.10

@dataclasses.dataclass(frozen=True)
class StaleTarget:
    """Where a target's nightly qualification puts its verdict and its
    profile, and where its stale-profile check runs and reports."""

    # The aggregate job as the release dry run names it.
    aggregate_job: str
    # The night's candidate artifact name before its commit and attempt.
    artifact_prefix: str
    workflow: str
    candidate_job: str
    issue_title: str


TARGETS = {
    "aarch64-linux": StaleTarget(
        aggregate_job="build-linux-aarch64 / Aggregate release eligibility",
        artifact_prefix="pgso-linux-arm64-candidate-",
        workflow="pgso-stale-linux-arm64.yml",
        candidate_job="Stale-profile PGSO candidate (Linux arm64)",
        issue_title="Stale-profile PGSO check failed",
    ),
    "aarch64-macos": StaleTarget(
        aggregate_job="build-macos-arm64 / Aggregate release eligibility",
        artifact_prefix="pgso-candidate-",
        workflow="pgso-stale-macos-arm64.yml",
        candidate_job="Stale-profile PGSO candidate (macOS arm64)",
        issue_title="Stale-profile PGSO check failed on macOS arm64",
    ),
}
NIGHTLY_WORKFLOW = "release-dry-run.yml"
NIGHTLY_RUNS_SEARCHED = 20
STALE_REPORT_JOB = "Report the result"

# The lists the night's candidate build wrote, which its profile goes with. A
# target with startup scenarios also writes the startup lists.
STARTUP_LISTS = ("startup-exempt.txt", "startup-order.txt")
NIGHT_LISTS = ("no-merge-functions.txt", "cold-rodata-exclude.txt")


def stale_target(target: str) -> StaleTarget:
    try:
        return TARGETS[target]
    except KeyError:
        raise PgsoError(f"no nightly qualification for target {target!r}") from None


def has_startup_lists(target: str) -> bool:
    return bool(platforms.for_target(target).STARTUP_SCENARIOS)


def night_lists(target: str) -> tuple[str, ...]:
    return (STARTUP_LISTS if has_startup_lists(target) else ()) + NIGHT_LISTS

# LLVM's warning for a function whose profile record no longer fits its code:
# its control flow or its number of counters changed. The function is then
# compiled as if it had no profile.
_STALE_RECORD_WARNING = re.compile(
    r"warning: \S+: function (?:control flow|basic block count) change detected"
    r" \((?:hash|counter) mismatch\) (\S+) Hash = \d+(?: up to \d+ count discarded)?",
    re.IGNORECASE,
)
_TOTAL_FUNCTIONS = re.compile(r"(?m)^Total functions: (\d+)$")


@dataclasses.dataclass
class StaleProfileUse:
    """The stderr rule for profile use with an older commit's profile."""

    profiled_functions: int
    mismatched: tuple[str, ...] = ()

    def __call__(self, stderr: str) -> None:
        mismatched: set[str] = set()
        rest = []
        for line in stderr.splitlines():
            found = _STALE_RECORD_WARNING.fullmatch(line.strip())
            if found:
                mismatched.add(found.group(1))
            else:
                rest.append(line)
        check_profile_use_stderr("\n".join(rest))
        if self.profiled_functions <= 0:
            raise PgsoError("the night's profile has no functions")
        self.mismatched = tuple(sorted(mismatched))
        share = len(mismatched) / self.profiled_functions
        emit_progress(
            f"stale profile: {len(mismatched)} of {self.profiled_functions} profiled functions no longer match ({share:.1%})"
        )
        if share > MAX_STALE_MISMATCH_SHARE:
            raise PgsoError(
                f"{len(mismatched)} of {self.profiled_functions} profiled functions no longer match the night's profile"
                f" ({share:.1%}, limit {MAX_STALE_MISMATCH_SHARE:.0%})"
            )


def profiled_function_count(toolchain: Toolchain, profile: pathlib.Path, log_dir: pathlib.Path) -> int:
    result = run_checked(
        (str(toolchain.llvm_profdata), "show", str(profile)),
        cwd=log_dir,
        env=None,
        timeout_s=300,
        log_path=log_dir / "stale-profile-show.json",
        require_empty_stderr=True,
    )
    found = _TOTAL_FUNCTIONS.search(result.stdout)
    if found is None:
        raise PgsoError("llvm-profdata show did not report the profile's function count")
    return int(found.group(1))


@dataclasses.dataclass(frozen=True)
class NightProfile:
    profile: pathlib.Path
    lists: Mapping[str, pathlib.Path]
    source_sha: str
    update_channel: str
    profile_sha256: str


def load_night_profile(directory: pathlib.Path, target: str) -> NightProfile:
    """The night's candidate artifact, checked against its own manifest."""
    manifest_path = directory / "manifest.json"
    try:
        manifest = json.loads(read_text(manifest_path, "night's candidate manifest"))
    except json.JSONDecodeError as error:
        raise PgsoError(f"the night's candidate manifest is not JSON: {error.msg}") from None
    if not isinstance(manifest, dict) or manifest.get("status") != "passed" or manifest.get("stage") != "candidate-complete":
        raise PgsoError("the night's candidate build did not pass")
    evidence = manifest.get("evidence")
    identity = evidence.get("identity") if isinstance(evidence, dict) else None
    profile_record = evidence.get("profile") if isinstance(evidence, dict) else None
    if not isinstance(identity, dict) or not isinstance(profile_record, dict):
        raise PgsoError("the night's candidate manifest has no identity or profile")
    if identity.get("target") != target:
        raise PgsoError(f"the night's profile is for {identity.get('target')!r}, not {target!r}")
    profile = directory / "profiles" / "merged.profdata"
    profile_sha256 = read_sha256(profile, "night's profile")
    if profile_sha256 != profile_record.get("sha256"):
        raise PgsoError("the night's profile does not match its manifest")
    lists = {name: directory / "logs" / name for name in night_lists(target)}
    for name, path in lists.items():
        read_text(path, f"night's {name}")
    source_sha = identity.get("source_sha")
    update_channel = identity.get("update_channel")
    if not isinstance(source_sha, str) or not isinstance(update_channel, str):
        raise PgsoError("the night's identity has no source commit or update channel")
    return NightProfile(profile, lists, source_sha, update_channel, profile_sha256)


def run_candidate(arguments: argparse.Namespace) -> pathlib.Path:
    paths = PipelinePaths.create(arguments.output_dir)
    night = load_night_profile(arguments.profile_dir, arguments.target)
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
    spec = ArtifactSpec(repo_root=REPO_ROOT, target=arguments.target, update_channel=night.update_channel)

    control = build_control(toolchain, spec, paths)
    control_identity = toolchain.platform.read_control_identity(toolchain, control, paths.logs / "control-load-commands.json")
    bitcode_sha256 = emit_bitcode(toolchain, spec, paths)

    copy_file(night.profile, paths.merged_profile, "night's profile", "stale candidate profile")
    for name, path in night.lists.items():
        copy_file(path, paths.logs / name, f"night's {name}", f"stale candidate {name}")
    profile_use = StaleProfileUse(profiled_function_count(toolchain, paths.merged_profile, paths.logs))
    # The same lists the nightly's candidate build passes for this target.
    startup = has_startup_lists(arguments.target)
    apply_profile(
        toolchain,
        paths,
        bitcode_sha256,
        opt_size_functions=paths.startup_exempt if startup else None,
        no_outline_functions=paths.startup_order if startup else None,
        no_merge_functions=paths.no_merge_functions,
        cold_rodata_exclude_functions=paths.logs / "cold-rodata-exclude.txt",
        stderr_check=profile_use,
    )
    link_candidate(toolchain, paths)
    candidate = verify_candidate(toolchain, paths, control_identity)
    if not candidate.artifact.preferred_headroom_met:
        raise PgsoError("candidate meets the hard size ceiling but lacks 0.250 MiB preferred adoption headroom")

    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": "stale-candidate-complete",
        # A candidate from an older commit's profile is never released.
        "eligible": False,
        "evidence": {
            "bitcode_sha256": bitcode_sha256,
            "night": {"source_sha": night.source_sha, "profile_sha256": night.profile_sha256},
            "profile_use": {
                "profiled_functions": profile_use.profiled_functions,
                "mismatched_functions": len(profile_use.mismatched),
                "limit_share": MAX_STALE_MISMATCH_SHARE,
                "mismatched": list(profile_use.mismatched),
            },
            "candidate": {
                "sha256": candidate.sha256,
                "size": dataclasses.asdict(candidate.artifact),
                "version": candidate.version_output,
            },
        },
    }
    manifest = paths.root / "manifest.json"
    write_text(manifest, json.dumps(payload, indent=2, sort_keys=True) + "\n", "stale candidate manifest")
    return manifest


# Answers `gh api PATH`. With `every_page`, it reads every page and joins the
# list under `key` from each.
GhApi = Callable[..., object]


def _gh_api(path: str, *, key: str | None = None) -> object:
    every_page = key is not None
    try:
        answer = json.loads(release_dry_run.run_gh(["api", *(("--paginate", "--slurp") if every_page else ()), path], None))
    except release_dry_run.ReleaseDryRunError as error:
        raise PgsoError(str(error)) from None
    except json.JSONDecodeError:
        raise PgsoError(f"gh api {path} did not return JSON") from None
    if not every_page:
        return answer
    if not isinstance(answer, list) or not all(isinstance(page, dict) and isinstance(page.get(key), list) for page in answer):
        raise PgsoError(f"gh api {path} did not return pages of {key}")
    return {key: [item for page in answer for item in page[key]]}


def find_night_profile(repo: str, target: str, api: GhApi = _gh_api) -> dict[str, object]:
    """The newest release dry run on main whose qualification of `target`
    passed, and the name of its newest candidate artifact that has not
    expired. A release dry run has more jobs than one page lists, so its jobs
    and artifacts are read page by page."""
    nightly = stale_target(target)
    aggregate_job, artifact_prefix = nightly.aggregate_job, nightly.artifact_prefix
    runs = api(f"repos/{repo}/actions/workflows/{NIGHTLY_WORKFLOW}/runs?branch=main&status=completed&per_page={NIGHTLY_RUNS_SEARCHED}")
    for run in runs["workflow_runs"]:
        jobs = api(f"repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100", key="jobs")["jobs"]
        if not any(job["name"] == aggregate_job and job["conclusion"] == "success" for job in jobs):
            continue
        artifacts = api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?per_page=100", key="artifacts")["artifacts"]
        candidates = sorted(
            (artifact for artifact in artifacts if artifact["name"].startswith(artifact_prefix) and not artifact["expired"]),
            key=lambda artifact: artifact["created_at"],
        )
        if candidates:
            return {"run_id": run["id"], "head_sha": run["head_sha"], "artifact": candidates[-1]["name"]}
    raise PgsoError(f"no qualified nightly profile for {target} in the last {NIGHTLY_RUNS_SEARCHED} release dry runs")


def already_checked(repo: str, sha: str, run_id: int, target: str, api: GhApi = _gh_api) -> bool:
    """Whether an earlier scheduled check of `sha` built the candidate and
    reported its result. A run that ended before that, such as one whose
    decision or report failed, does not count, and an answer that cannot be
    read counts as no check, so the commit is checked again."""
    check = stale_target(target)
    try:
        runs = api(f"repos/{repo}/actions/workflows/{check.workflow}/runs?event=schedule&head_sha={sha}&status=completed&per_page=20")
        for run in runs["workflow_runs"]:
            if run["id"] == run_id:
                continue
            jobs = {job["name"]: job["conclusion"] for job in api(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100", key="jobs")["jobs"]}
            if jobs.get(check.candidate_job) in ("success", "failure") and jobs.get(STALE_REPORT_JOB) == "success":
                return True
    except (PgsoError, KeyError, TypeError) as error:
        emit_progress(f"cannot read the earlier checks of {sha}, so checking it: {error}", sink=sys.stderr)
    return False


def report(
    result: str, *, repo: str, run_url: str, commit: str, target: str, gh: release_dry_run.GhRunner = release_dry_run.run_gh
) -> str:
    """Opens or comments on the target's issue after a failure on main, and
    closes it after a pass."""
    title = stale_target(target).issue_title
    numbers = release_dry_run.open_issue_numbers(repo, gh, title=title)
    if result == "failure":
        body = (
            f"The stale-profile PGSO check failed on `{commit}`.\n\n"
            f"Run: {run_url}\n\n"
            "The nightly PGSO qualification of this commit would likely fail the same way. "
            "Fix it on main; the next passing check closes this issue."
        )
        if not numbers:
            gh(["issue", "create", "--repo", repo, "--title", title, "--body-file", "-"], body)
            return "opened an issue"
        gh(["issue", "comment", str(numbers[0]), "--repo", repo, "--body-file", "-"], body)
        return f"commented on #{numbers[0]}"
    for number in numbers:
        gh(["issue", "comment", str(number), "--repo", repo, "--body-file", "-"], f"The stale-profile PGSO check passed on `{commit}`.\n\nRun: {run_url}")
        gh(["issue", "close", str(number), "--repo", repo], None)
    return "closed " + ", ".join(f"#{number}" for number in numbers) if numbers else "nothing to report"


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.pgso.stale")
    commands = parser.add_subparsers(dest="command", required=True)
    find = commands.add_parser("find-profile", help="name the last qualified night's candidate artifact")
    find.add_argument("--repo", required=True)
    find.add_argument("--target", default="aarch64-linux")
    candidate = commands.add_parser("candidate", help="build a candidate from the night's profile")
    candidate.add_argument("--profile-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--output-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--llvm-bin", required=True)
    candidate.add_argument("--target", default="aarch64-linux")
    candidate.add_argument("--zig", default="zig")
    checked = commands.add_parser("already-checked", help="print true when a scheduled check of the commit already reported")
    checked.add_argument("--repo", required=True)
    checked.add_argument("--sha", required=True)
    checked.add_argument("--run-id", required=True, type=int)
    checked.add_argument("--target", default="aarch64-linux")
    reporter = commands.add_parser("report", help="open, update, or close the stale-profile issue")
    reporter.add_argument("--repo", required=True)
    reporter.add_argument("--result", required=True, choices=("success", "failure"))
    reporter.add_argument("--run-url", required=True)
    reporter.add_argument("--commit", required=True)
    reporter.add_argument("--target", default="aarch64-linux")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        if arguments.command == "find-profile":
            print(json.dumps(find_night_profile(arguments.repo, arguments.target)))
        elif arguments.command == "candidate":
            print(run_candidate(arguments))
        elif arguments.command == "already-checked":
            print("true" if already_checked(arguments.repo, arguments.sha, arguments.run_id, arguments.target) else "false")
        else:
            print(report(arguments.result, repo=arguments.repo, run_url=arguments.run_url, commit=arguments.commit, target=arguments.target))
    except (PgsoError, release_dry_run.ReleaseDryRunError) as error:
        show_error("pgso stale", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
