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
from scripts.pgso.model import PgsoError, make_folder, path_error, present, read_text, resolved, write_text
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
    """

    status: str
    probes: tuple[str, ...] = ()
    first_bad: str | None = None
    last_good: str | None = None
    suspects: tuple[str, ...] = ()

    def to_json(self) -> dict[str, object]:
        return dataclasses.asdict(self) | {"probes": list(self.probes), "suspects": list(self.suspects)}


def _spread(candidates: Sequence[int], count: int) -> list[int]:
    """`count` items of `candidates`, evenly spaced, that cut it into
    `count + 1` parts as equal as they can be."""
    count = min(count, len(candidates))
    return [candidates[(part * (len(candidates) + 1)) // (count + 1) - 1] for part in range(1, count + 1)]


def plan(commits: Sequence[str], results: Mapping[str, str], width: int) -> Plan:
    """The next round for the range `commits`, oldest first: the good commit,
    then each first-parent commit after it, ending with the bad commit.

    The first round probes the two ends too, so a mode that does not see the
    failure says so instead of naming the bad commit. A verdict that
    contradicts an earlier one, such as a good commit after the first bad
    one, is ignored: the search follows the first bad commit it knows."""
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


def read_results(directory: pathlib.Path) -> dict[str, str]:
    """Every probe's verdict under `directory`, one `{"sha", "verdict"}` JSON
    file each. Two files that disagree about one commit make it skip."""
    results: dict[str, str] = {}
    for path in _json_files_under(directory, "verdict folder"):
        record = _read_json(path, "verdict")
        if not isinstance(record, dict) or not isinstance(record.get("sha"), str) or record.get("verdict") not in VERDICTS:
            raise PgsoError(f"the verdict {path} is not a sha and a verdict")
        sha, verdict = record["sha"], record["verdict"]
        results[sha] = verdict if results.get(sha, verdict) == verdict else SKIP
    return results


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


def with_lost_probes(results: Mapping[str, str], planned: set[str]) -> dict[str, str]:
    """`results`, with every planned commit that has no verdict, such as one
    whose job was lost or timed out before it wrote one, as skip, so no round
    probes it again."""
    return {sha: SKIP for sha in planned} | dict(results)


def read_commits(path: pathlib.Path) -> list[str]:
    commits = _read_json(path, "range")
    if not isinstance(commits, list) or not all(isinstance(sha, str) and _SHA.fullmatch(sha) for sha in commits):
        raise PgsoError(f"the range {path} is not a list of commit ids")
    return commits


Git = Callable[[Sequence[str]], str]


def _git(args: Sequence[str]) -> str:
    try:
        return child_process.run(["git", *args], timeout_s=120, text=True, check=True).stdout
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


def first_parent_range(good: str, bad: str, git: Git = _git) -> list[str]:
    """The good commit, then each commit on the bad commit's first-parent line
    after it, oldest first. The good commit must be on that line, so the range
    is the main commits a nightly failure names."""
    good_sha, bad_sha = (git(["rev-parse", "--verify", f"{ref}^{{commit}}"]).strip() for ref in (good, bad))
    if good_sha == bad_sha:
        raise PgsoError("the good and the bad commit are the same")
    line = git(["rev-list", "--first-parent", bad_sha]).split()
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


def report(
    commits: Sequence[str], results: Mapping[str, str], width: int, repo: str, gh: release_dry_run.GhRunner = release_dry_run.run_gh
) -> tuple[bool, str]:
    """The outcome as Markdown, and whether the bisect found the commit."""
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
            f"First bad commit: `{outcome.first_bad}`",
            f"Merged by: {_pull_request(repo, outcome.first_bad, gh)}",
            f"Last good commit: `{outcome.last_good}`",
        ]
    elif outcome.status == "ambiguous":
        lines += ["Skipped probes hide which of these commits is the first bad one:", *(f"- `{sha}`" for sha in outcome.suspects)]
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
    reporter = commands.add_parser("report", help="print the outcome as Markdown; fail unless the commit was found")
    reporter.add_argument("--commits", required=True, type=pathlib.Path)
    reporter.add_argument("--results", required=True, type=pathlib.Path)
    reporter.add_argument("--width", required=True, type=int)
    reporter.add_argument("--plans", type=pathlib.Path, help="earlier rounds' plans; a planned commit with no verdict is skip")
    reporter.add_argument("--repo", required=True)
    return parser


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
            found, text = report(read_commits(arguments.commits), _verdicts(arguments), arguments.width, arguments.repo)
            print(text, end="")
            return 0 if found else 1
    except (PgsoError, release_dry_run.ReleaseDryRunError) as error:
        show_error("pgso bisect", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
