"""Find the first main commit that breaks the PGSO pipeline.

A nightly PGSO failure names a range of main commits: those after the last
night that passed. `.github/workflows/pgso-bisect.yml` probes commits of that
range in rounds, each probe one job, until one commit is bad and the commit
before it is good. This module plans the rounds and does no probing itself:
given the range and the verdicts so far, `plan` names the commits to probe
next, or the answer.

A probe builds the commit's candidate with the stale-profile path
(`scripts/pgso/stale.py`) and the profile of a qualified night, and in the
`single-scenario` mode then runs one named behavior scenario against it. A
probe is good when that passes, bad when it fails, and skip when it cannot
say: the commit predates the stale-profile path, a tool would not install, or
the code drifted too far from the night's profile. The bisect never qualifies
a release.

Usage:
  python3 -m scripts.pgso.nightly_bisect commits --good SHA --bad SHA --width N --output FILE
  python3 -m scripts.pgso.nightly_bisect plan --commits FILE --results DIR --width N [--plans DIR]
  python3 -m scripts.pgso.nightly_bisect download --repo OWNER/NAME --run-id ID --dir DIR
  python3 -m scripts.pgso.nightly_bisect verdict --sha SHA --mode MODE --ready true|false [--STEP OUTCOME ...] --build-status FILE --build-log FILE --scenario-status FILE --scenario-log FILE --output FILE
  python3 -m scripts.pgso.nightly_bisect scenario --repo-root DIR --binary FILE --name NAME --output-dir DIR [--bun BUN]
  python3 -m scripts.pgso.nightly_bisect report --commits FILE --results DIR --width N --repo OWNER/NAME [--plans DIR]
"""

from __future__ import annotations

import argparse
import dataclasses
import fnmatch
import json
import math
import os
import pathlib
import re
import subprocess
import sys
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process, release_dry_run
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso.model import PgsoError, make_folder, path_error, present, read_text, resolved, write_text
from scripts.pgso.runner import PipelineCancelled
from scripts.pgso.stale import DRIFT_MESSAGE
from scripts.zig_imports import show_error

GOOD = "good"
BAD = "bad"
SKIP = "skip"
VERDICTS = (GOOD, BAD, SKIP)

# The most probes one round runs side by side.
MAX_WIDTH = 16
# The rounds `.github/workflows/pgso-bisect.yml` runs.
ROUNDS = 10

_SHA = re.compile(r"[0-9a-f]{40}")


@dataclasses.dataclass(frozen=True)
class Plan:
    """What the next round does.

    `status` is one of:
    - `probe`: run the commits in `probes`.
    - `found`: `first_bad` is the first bad commit; `last_good` is good.
    - `ambiguous`: no commit is left to probe, and skipped commits hide which
      commit of `suspects` is the first bad one.
    - `not-reproduced`: the bad commit probed good, so this mode does not see
      the failure.
    - `good-is-bad`: the good commit probed bad, so this mode fails before
      the range starts.
    - `endpoint-unknown`: the good or the bad commit probed skip.
    - `inconsistent`: a commit probed good after a commit that probed bad, so
      one of them is flaky; `conflicts` lists every verdict that disagrees.
    """

    status: str
    probes: tuple[str, ...] = ()
    first_bad: str | None = None
    last_good: str | None = None
    suspects: tuple[str, ...] = ()
    conflicts: tuple[str, ...] = ()

    def to_json(self) -> dict[str, object]:
        return dataclasses.asdict(self) | {"probes": list(self.probes), "suspects": list(self.suspects), "conflicts": list(self.conflicts)}


def _spread(candidates: Sequence[int], count: int) -> list[int]:
    """`count` items of `candidates`, evenly spaced, that cut it into
    `count + 1` parts as equal as they can be."""
    count = min(count, len(candidates))
    return [candidates[(part * (len(candidates) + 1)) // (count + 1) - 1] for part in range(1, count + 1)]


def plan(commits: Sequence[str], results: Mapping[str, str], width: int) -> Plan:
    """The next round for the range `commits`, oldest first: the good commit,
    then each first-parent commit after it, ending with the bad commit.

    The first round probes the two ends too, so a mode that does not see the
    failure says so instead of naming the bad commit. A good commit after a
    bad one means a probe is flaky, so the search stops as `inconsistent`
    rather than blame either."""
    if not 1 <= width <= MAX_WIDTH:
        raise PgsoError(f"the width must be from 1 to {MAX_WIDTH}, not {width}")
    if len(commits) < 2:
        raise PgsoError("the range needs a good commit and a bad commit")
    if len(set(commits)) != len(commits):
        raise PgsoError("the range lists a commit twice")
    unknown = sorted(set(results) - set(commits))
    if unknown:
        raise PgsoError("a verdict names a commit outside the range: " + ", ".join(unknown))
    bad_values = sorted({verdict for verdict in results.values() if verdict not in VERDICTS})
    if bad_values:
        raise PgsoError("unknown verdict: " + ", ".join(bad_values))

    good, bad = commits[0], commits[-1]
    if results.get(bad) == GOOD:
        return Plan("not-reproduced")
    if results.get(good) == BAD:
        return Plan("good-is-bad")
    if results.get(good) == SKIP or results.get(bad) == SKIP:
        return Plan("endpoint-unknown")

    # The bad end first: it shows whether this mode sees the failure at all.
    ends = [commit for commit in (bad, good) if commit not in results][:width]
    first_bad = min(index for index, commit in enumerate(commits) if commit == bad or results.get(commit) == BAD)
    last_good = max(index for index in range(first_bad) if index == 0 or results.get(commits[index]) == GOOD)
    later_good = [index for index in range(first_bad + 1, len(commits)) if results.get(commits[index]) == GOOD]
    if later_good:
        # Every bad verdict before the last good one, and every good verdict
        # after the first bad one.
        conflicts = tuple(
            commit
            for index, commit in enumerate(commits)
            if (results.get(commit) == BAD and index < later_good[-1]) or (results.get(commit) == GOOD and index > first_bad)
        )
        return Plan("inconsistent", first_bad=commits[first_bad], last_good=commits[last_good], conflicts=conflicts)
    open_indexes = [index for index in range(last_good + 1, first_bad) if commits[index] not in results]
    if ends:
        inner = _spread(open_indexes, width - len(ends)) if width > len(ends) else []
        return Plan("probe", probes=tuple(ends) + tuple(commits[index] for index in inner))
    if open_indexes:
        return Plan("probe", probes=tuple(commits[index] for index in _spread(open_indexes, width)))
    suspects = tuple(commits[last_good + 1 : first_bad + 1])
    if len(suspects) == 1:
        return Plan("found", first_bad=suspects[0], last_good=commits[last_good])
    return Plan("ambiguous", last_good=commits[last_good], suspects=suspects)


def round_bound(commit_count: int, width: int) -> int:
    """The most rounds `plan` takes for a range of `commit_count` commits when
    no probe skips: the rounds that probe the ends, then one round for each
    cut of the open commits into `width + 1` parts, and one to spare."""
    return math.ceil(2 / width) + math.ceil(math.log(max(commit_count - 1, 1), width + 1)) + 1


def _json_files_under(root: pathlib.Path, what: str) -> list[pathlib.Path]:
    """The `*.json` files in `root` and every folder under it, in order. A
    folder that cannot be listed is PgsoError; a root that is not there has
    none."""

    def stop(error: OSError) -> None:
        raise error

    try:
        if not present(root):
            return []
        found = []
        for folder, _folders, files in os.walk(root, onerror=stop):
            found += [pathlib.Path(folder) / name for name in files if fnmatch.fnmatchcase(name, "*.json")]
        return sorted(found)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(root, error)}") from error


def _read_json(path: pathlib.Path, what: str) -> object:
    try:
        return json.loads(read_text(path, what))
    except json.JSONDecodeError as error:
        raise PgsoError(f"the {what} {path} is not JSON: {error.msg}") from None


@dataclasses.dataclass(frozen=True)
class Verdict:
    verdict: str
    reason: str = ""


def read_verdicts(directory: pathlib.Path) -> dict[str, Verdict]:
    """Every probe's verdict and its reason under `directory`, one
    `{"sha", "verdict", "reason"}` JSON file each. Two files that disagree
    about one commit make it skip."""
    verdicts: dict[str, Verdict] = {}
    for path in _json_files_under(directory, "verdict folder"):
        record = _read_json(path, "verdict")
        if not isinstance(record, dict) or not isinstance(record.get("sha"), str) or record.get("verdict") not in VERDICTS:
            raise PgsoError(f"the verdict {path} is not a sha and a verdict")
        reason = record.get("reason")
        found = Verdict(record["verdict"], reason if isinstance(reason, str) else "")
        earlier = verdicts.get(record["sha"])
        if earlier is not None and earlier.verdict != found.verdict:
            found = Verdict(SKIP, f"two probes disagreed: {earlier.verdict} ({earlier.reason}), {found.verdict} ({found.reason})")
        verdicts[record["sha"]] = found
    return verdicts


def read_results(directory: pathlib.Path) -> dict[str, str]:
    """Every probe's verdict under `directory`, without its reason."""
    return {sha: found.verdict for sha, found in read_verdicts(directory).items()}


def read_planned(directory: pathlib.Path) -> set[str]:
    """Every commit an earlier round's plan, one JSON file each under
    `directory`, named to probe."""
    planned: set[str] = set()
    for path in _json_files_under(directory, "plan folder"):
        record = _read_json(path, "plan")
        probes = record.get("probes") if isinstance(record, dict) else None
        if not isinstance(probes, list) or not all(isinstance(sha, str) for sha in probes):
            raise PgsoError(f"the plan {path} has no list of probes")
        planned.update(probes)
    return planned


LOST_PROBE = "the probe's job ended without a verdict"


def with_lost_probes(results: Mapping[str, str], planned: set[str]) -> dict[str, str]:
    """`results`, with every planned commit that has no verdict, such as one
    whose job was lost or timed out before it wrote one, as skip, so no round
    probes it again."""
    return {sha: SKIP for sha in planned} | dict(results)


# What a probe's job reports of each step: GitHub's step outcome (success,
# failure, cancelled, or skipped, empty when the step never ran), and for the
# build and the scenario, the exit status their own script wrote last, which
# is missing when the step was stopped by its time limit or a cancel.
# A commit older than the current share rule says it with these words.
LEGACY_DRIFT_MESSAGE = "profiled functions no longer match the night's profile"
DRIFT_MESSAGES = (DRIFT_MESSAGE, LEGACY_DRIFT_MESSAGE)
UNKNOWN_SCENARIO = "unknown behavior scenario"


def _last_error(log: str) -> str:
    lines = [line.strip() for line in log.splitlines() if line.strip()]
    named = [line for line in lines if line.startswith("pgso ") or "error" in line.lower()]
    found = (named or lines or ["no output"])[-1]
    return found if len(found) <= 300 else found[:297] + "..."


def probe_verdict(
    *,
    mode: str,
    ready: bool,
    setup: str,
    deps: str,
    night: str,
    build: str,
    build_status: str | None,
    build_log: str,
    smoke: str,
    scenario: str,
    scenario_status: str | None,
    scenario_log: str,
) -> Verdict:
    """A probe's verdict from its steps. Skip when the probe cannot say:
    the commit predates the stale-profile path, a tool or the profile did not
    install, a step was stopped before it ended, the code drifted past the
    stale-profile limit, or the commit's corpus lacks the scenario. Bad when
    the build, a gate, the smoke test, or the scenario failed, with the line
    that says why: a network error inside the build cannot be told apart
    from a real one, so it stays bad with its reason shown."""
    if not ready:
        return Verdict(SKIP, "the commit predates the stale-profile path")
    if setup != "success" or night != "success" or (mode == "single-scenario" and deps != "success"):
        return Verdict(SKIP, "a tool, a dependency, or the night's profile did not install")
    if build == "cancelled" or build_status is None:
        return Verdict(SKIP, "the candidate build did not finish: it was cancelled or ran past its time limit")
    if build_status != "0":
        if any(message in build_log for message in DRIFT_MESSAGES):
            return Verdict(SKIP, "the code drifted past the stale-profile limit")
        return Verdict(BAD, f"the candidate build or its gates failed: {_last_error(build_log)}")
    if smoke == "cancelled":
        return Verdict(SKIP, "the smoke test did not finish")
    if smoke != "success":
        return Verdict(BAD, "the candidate failed its smoke test")
    if mode == "single-scenario":
        if scenario == "cancelled" or scenario_status is None:
            return Verdict(SKIP, "the scenario did not finish: it was cancelled or ran past its time limit")
        if scenario_status != "0":
            if UNKNOWN_SCENARIO in scenario_log:
                return Verdict(SKIP, "the commit's corpus has no such scenario")
            return Verdict(BAD, f"the scenario failed: {_last_error(scenario_log)}")
    return Verdict(GOOD, "passed")


def read_commits(path: pathlib.Path) -> list[str]:
    commits = _read_json(path, "range")
    if not isinstance(commits, list) or not all(isinstance(sha, str) and _SHA.fullmatch(sha) for sha in commits):
        raise PgsoError(f"the range {path} is not a list of commit ids")
    return commits


Git = Callable[[Sequence[str]], str]


def _git(args: Sequence[str]) -> str:
    try:
        return child_process.run(git_command(os.curdir, *args), timeout_s=120, text=True, check=True, env=clean_git_environment()).stdout
    except subprocess.CalledProcessError as error:
        raise PgsoError(f"git {' '.join(args[:2])} failed: {(error.stderr or '').strip()}") from None
    except (OSError, subprocess.TimeoutExpired) as error:
        raise PgsoError(f"cannot run git {' '.join(args[:2])}: {error}") from None


def check_rounds(commits: Sequence[str], width: int) -> None:
    if not 1 <= width <= MAX_WIDTH:
        raise PgsoError(f"the width must be from 1 to {MAX_WIDTH}, not {width}")
    needed = round_bound(len(commits), width)
    if needed > ROUNDS:
        raise PgsoError(f"{len(commits) - 1} commits can take {needed} rounds at width {width}, past the {ROUNDS} the workflow runs; raise the width")


MAIN_REF = "refs/remotes/origin/main"


def first_parent_range(good: str, bad: str, git: Git = _git) -> list[str]:
    """The good commit, then each commit on main's first-parent line after it
    through the bad commit, oldest first. Both commits must lie on `MAIN_REF`'s
    first-parent line."""
    for label, ref in (("good", good), ("bad", bad)):
        if not ref or ref.startswith("-"):
            raise PgsoError(f"the {label} commit ref is invalid")
    good_sha, bad_sha = (git(["rev-parse", "--verify", f"{ref}^{{commit}}"]).strip() for ref in (good, bad))
    if good_sha == bad_sha:
        raise PgsoError("the good and the bad commit are the same")
    main_line = git(["rev-list", "--first-parent", MAIN_REF, "--"]).split()
    if bad_sha not in main_line:
        raise PgsoError(f"{bad_sha} is not on {MAIN_REF}'s first-parent line")
    line = main_line[main_line.index(bad_sha) :]
    if good_sha not in line:
        raise PgsoError(f"{good_sha} is not on the first-parent line of {bad_sha}")
    return [good_sha, *reversed(line[: line.index(good_sha)])]


def run_scenario(repo_root: pathlib.Path, binary: pathlib.Path, name: str, output_dir: pathlib.Path, bun: str) -> None:
    """Runs one behavior scenario of `repo_root`'s corpus against `binary`,
    with the runner the nightly behavior shards use."""
    from scripts.pgso.corpus import load_corpus, run_behavior_corpus
    from scripts.pgso.distributed import select_corpus

    corpus = load_corpus(repo_root / "scripts" / "pgso" / "corpus.json", repo_root=repo_root)
    run_behavior_corpus(select_corpus(corpus, "behavior", (name,)), binary, output_dir, bun=bun)


COMMITS_ARTIFACT = "pgso-bisect-commits"
RESULT_PREFIX = "pgso-bisect-result-"
PLAN_PREFIX = "pgso-bisect-plan-round-"


def download(repo: str, run_id: str, directory: pathlib.Path, gh: release_dry_run.GhRunner = release_dry_run.run_gh) -> None:
    """Downloads a bisect run's range to `directory/commits.json`, its earlier
    rounds' plans to `directory/plans`, and its verdicts so far to
    `directory/results`. A round before any probe has neither, so those
    folders stay empty."""
    for folder in ("results", "plans"):
        make_folder(directory / folder, f"bisect {folder} folder")
    gh(["run", "download", run_id, "--repo", repo, "--name", COMMITS_ARTIFACT, "--dir", str(directory)], None)
    names = gh(["api", "--paginate", f"repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100", "--jq", ".artifacts[].name"], None).split()
    for prefix, folder in ((RESULT_PREFIX, "results"), (PLAN_PREFIX, "plans")):
        if any(name.startswith(prefix) for name in names):
            gh(["run", "download", run_id, "--repo", repo, "--pattern", f"{prefix}*", "--dir", str(directory / folder)], None)


def _pull_request(repo: str, sha: str, gh: release_dry_run.GhRunner) -> str:
    try:
        pulls = json.loads(gh(["api", f"repos/{repo}/commits/{sha}/pulls"], None))
    except (release_dry_run.ReleaseDryRunError, json.JSONDecodeError):
        return "unknown (the pull request lookup failed)"
    merged = [pull for pull in pulls if isinstance(pull, dict) and pull.get("merged_at")] if isinstance(pulls, list) else []
    if not merged:
        return "none found"
    pull = merged[0]
    return f"#{pull.get('number')} {pull.get('title', '')} ({pull.get('html_url', '')})"


_ENDS = {
    "not-reproduced": "The bad commit probed good: this mode does not see the failure.",
    "good-is-bad": "The good commit probed bad: this mode fails before the range starts.",
    "endpoint-unknown": "The good or the bad commit probed skip, so the range cannot be checked.",
}


EVIDENCE_PREFIX = "pgso-bisect-evidence-"


def _verdict_line(sha: str, results: Mapping[str, str], reasons: Mapping[str, str]) -> str:
    reason = reasons.get(sha) or (LOST_PROBE if results.get(sha) == SKIP else "")
    return f"`{sha}`: {results.get(sha, 'not probed')}" + (f", {reason}" if reason else "") + f" (evidence: `{EVIDENCE_PREFIX}{sha}`)"


def report(
    commits: Sequence[str],
    results: Mapping[str, str],
    width: int,
    repo: str,
    gh: release_dry_run.GhRunner = release_dry_run.run_gh,
    reasons: Mapping[str, str] | None = None,
) -> tuple[bool, str]:
    """The outcome as Markdown, and whether the bisect found the commit."""
    reasons = reasons or {}
    outcome = plan(commits, results, width)
    probed = ", ".join(f"{sum(1 for verdict in results.values() if verdict == kind)} {kind}" for kind in VERDICTS)
    lines = [
        f"## PGSO bisect: {outcome.status}",
        "",
        f"Range: `{commits[0]}` (good) to `{commits[-1]}` (bad), {len(commits) - 1} commits. Probes: {probed}.",
        "",
    ]
    if outcome.status == "found":
        lines += [
            f"First bad commit: {_verdict_line(outcome.first_bad, results, reasons)}",
            f"Merged by: {_pull_request(repo, outcome.first_bad, gh)}",
            f"Last good commit: {_verdict_line(outcome.last_good, results, reasons)}",
        ]
    elif outcome.status == "inconsistent":
        lines += [
            "A commit probed good after a commit that probed bad, so a probe is flaky and no commit is blamed. The verdicts that disagree:",
            *(f"- {_verdict_line(sha, results, reasons)}" for sha in outcome.conflicts),
        ]
    elif outcome.status == "ambiguous":
        lines += [
            "Skipped probes hide which of these commits is the first bad one:",
            *(f"- {_verdict_line(sha, results, reasons)}" for sha in outcome.suspects),
        ]
    elif outcome.status == "probe":
        lines += ["The rounds ran out before the bisect ended. Still to probe:", *(f"- `{sha}`" for sha in outcome.probes)]
    else:
        lines.append(_ENDS[outcome.status])
    return outcome.status == "found", "\n".join(lines) + "\n"


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.pgso.nightly_bisect")
    commands = parser.add_subparsers(dest="command", required=True)
    span = commands.add_parser("commits", help="write the range from the good to the bad commit")
    span.add_argument("--good", required=True)
    span.add_argument("--bad", required=True)
    span.add_argument("--width", required=True, type=int)
    span.add_argument("--output", required=True, type=pathlib.Path)
    planner = commands.add_parser("plan", help="print the next round as JSON")
    planner.add_argument("--commits", required=True, type=pathlib.Path)
    planner.add_argument("--results", required=True, type=pathlib.Path)
    planner.add_argument("--width", required=True, type=int)
    planner.add_argument("--plans", type=pathlib.Path, help="earlier rounds' plans; a planned commit with no verdict is skip")
    scenario = commands.add_parser("scenario", help="run one behavior scenario against a binary")
    scenario.add_argument("--repo-root", required=True, type=pathlib.Path)
    scenario.add_argument("--binary", required=True, type=pathlib.Path)
    scenario.add_argument("--name", required=True)
    scenario.add_argument("--output-dir", required=True, type=pathlib.Path)
    scenario.add_argument("--bun", default="bun")
    fetch = commands.add_parser("download", help="download the run's range, plans, and verdicts")
    fetch.add_argument("--repo", required=True)
    fetch.add_argument("--run-id", required=True)
    fetch.add_argument("--dir", required=True, type=pathlib.Path)
    judge = commands.add_parser("verdict", help="write a probe's verdict from its steps")
    judge.add_argument("--sha", required=True)
    judge.add_argument("--mode", required=True, choices=("stale-candidate", "single-scenario"))
    judge.add_argument("--ready", required=True, choices=("true", "false"))
    for step in ("setup", "deps", "night", "build", "smoke", "scenario"):
        judge.add_argument(f"--{step}", default="", help=f"the {step} step's outcome")
    judge.add_argument("--build-status", required=True, type=pathlib.Path, help="the file the build step writes its exit status to")
    judge.add_argument("--build-log", required=True, type=pathlib.Path)
    judge.add_argument("--scenario-status", required=True, type=pathlib.Path)
    judge.add_argument("--scenario-log", required=True, type=pathlib.Path)
    judge.add_argument("--output", required=True, type=pathlib.Path)
    reporter = commands.add_parser("report", help="print the outcome as Markdown; fail unless the commit was found")
    reporter.add_argument("--commits", required=True, type=pathlib.Path)
    reporter.add_argument("--results", required=True, type=pathlib.Path)
    reporter.add_argument("--width", required=True, type=int)
    reporter.add_argument("--plans", type=pathlib.Path, help="earlier rounds' plans; a planned commit with no verdict is skip")
    reporter.add_argument("--repo", required=True)
    return parser


def _optional_text(path: pathlib.Path, what: str) -> str | None:
    return read_text(path, what, errors="replace") if present(path) else None


def write_verdict(arguments: argparse.Namespace) -> Verdict:
    build_status = _optional_text(arguments.build_status, "build status")
    scenario_status = _optional_text(arguments.scenario_status, "scenario status")
    found = probe_verdict(
        mode=arguments.mode,
        ready=arguments.ready == "true",
        setup=arguments.setup,
        deps=arguments.deps,
        night=arguments.night,
        build=arguments.build,
        build_status=None if build_status is None else build_status.strip(),
        build_log=_optional_text(arguments.build_log, "build log") or "",
        smoke=arguments.smoke,
        scenario=arguments.scenario,
        scenario_status=None if scenario_status is None else scenario_status.strip(),
        scenario_log=_optional_text(arguments.scenario_log, "scenario log") or "",
    )
    make_folder(arguments.output.parent, "verdict folder")
    write_text(arguments.output, json.dumps({"sha": arguments.sha, "verdict": found.verdict, "reason": found.reason}) + "\n", "verdict")
    return found


def _verdicts(arguments: argparse.Namespace) -> dict[str, str]:
    results = read_results(arguments.results)
    return with_lost_probes(results, read_planned(arguments.plans)) if arguments.plans else results


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        if arguments.command == "commits":
            commits = first_parent_range(arguments.good, arguments.bad)
            check_rounds(commits, arguments.width)
            write_text(arguments.output, json.dumps(commits) + "\n", "bisect range")
            print(f"{len(commits) - 1} commits after {commits[0]}")
        elif arguments.command == "plan":
            outcome = plan(read_commits(arguments.commits), _verdicts(arguments), arguments.width)
            print(json.dumps(outcome.to_json(), sort_keys=True))
        elif arguments.command == "verdict":
            found = write_verdict(arguments)
            print(f"{arguments.sha} is {found.verdict}: {found.reason}")
        elif arguments.command == "download":
            download(arguments.repo, arguments.run_id, arguments.dir)
        elif arguments.command == "scenario":
            run_scenario(
                resolved(arguments.repo_root, "scenario repository"),
                resolved(arguments.binary, "candidate binary"),
                arguments.name,
                arguments.output_dir,
                arguments.bun,
            )
        else:
            reasons = {sha: verdict.reason for sha, verdict in read_verdicts(arguments.results).items()}
            found, text = report(read_commits(arguments.commits), _verdicts(arguments), arguments.width, arguments.repo, reasons=reasons)
            print(text, end="")
            return 0 if found else 1
    except (PgsoError, PipelineCancelled, release_dry_run.ReleaseDryRunError) as error:
        show_error("pgso bisect", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
