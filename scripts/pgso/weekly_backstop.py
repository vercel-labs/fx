"""Weekly information-only PGSO E2E backstop.

Runs all 89 E2E verification scenarios against the PGSO candidate artifact from
the latest passing `release-dry-run.yml` run on `main`. Never blocks a release.
When a file fails on the PGSO candidate, it reuses `corpus._check_on_control`
against the plain ReleaseSafe control binary from the same run, and opens or
updates one deduplicated GitHub issue per file only when the file fails on the
PGSO candidate and passes on plain control.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import zipfile
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.pgso.corpus import (
    Corpus,
    CorpusRunError,
    Scenario,
    _check_on_control,
    _run_behavior_scenarios,
    load_corpus,
)
from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    make_folder,
    path_error,
    present,
    read_text,
    write_text_replacing,
)
from scripts.pgso.runner import PipelineCancelled, emit_progress, error_with_notes, run_checked, show
from scripts.pgso.stale import _is_trusted_workflow_run
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "scripts" / "pgso" / "corpus.json"
DEFAULT_WEIGHTS = REPO_ROOT / "scripts" / "pgso" / "shard-weights.json"
DEFAULT_REPO = "vercel-labs/fx"
DRY_RUN_WORKFLOW = "release-dry-run.yml"
DRY_RUN_WORKFLOW_PATH = f".github/workflows/{DRY_RUN_WORKFLOW}"
MAIN_BRANCH = "main"
ISSUE_TITLE_PREFIX = "PGSO weekly backstop: "
ISSUE_TITLE_SUFFIX = " failed on PGSO candidate only"
ISSUE_LIST_LIMIT = 1000
GH_SECONDS = 2 * 60
MANIFEST_MAX_BYTES = 16 * 1024 * 1024
_SHA = re.compile(r"^[0-9a-f]{40}$")

TARGET_ARTIFACT_PATTERNS: dict[str, re.Pattern[str]] = {
    "aarch64-linux": re.compile(r"^pgso-linux-arm64-candidate-([0-9a-f]{40})-attempt-([0-9]+)$"),
    "x86_64-linux": re.compile(r"^pgso-linux-x86_64-candidate-([0-9a-f]{40})-attempt-([0-9]+)$"),
    "aarch64-macos": re.compile(r"^pgso-candidate-([0-9a-f]{40})-attempt-([0-9]+)$"),
}

GhRunner = Callable[[Sequence[str], str | None], str]


def issue_title_for_file(test_file: str) -> str:
    return f"{ISSUE_TITLE_PREFIX}{test_file}{ISSUE_TITLE_SUFFIX}"


def file_from_issue_title(title: str) -> str | None:
    if title.startswith(ISSUE_TITLE_PREFIX) and title.endswith(ISSUE_TITLE_SUFFIX):
        middle = title[len(ISSUE_TITLE_PREFIX) : -len(ISSUE_TITLE_SUFFIX)]
        return middle or None
    return None


def run_gh(args: Sequence[str], stdin: str | None) -> str:
    command = " ".join(args[:2])
    try:
        completed = child_process.run(
            ["gh", *args],
            timeout_s=GH_SECONDS,
            input=stdin,
            text=True,
            check=True,
        )
    except subprocess.TimeoutExpired:
        raise PgsoError(f"gh {command} did not finish in {GH_SECONDS}s") from None
    except OSError as error:
        raise PgsoError(f"cannot run gh {command}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        reason = (error.stderr or "").strip()
        raise PgsoError(
            f"gh {command} failed with status {error.returncode}" + (f": {reason}" if reason else "")
        ) from None
    return completed.stdout


def run_gh_bytes(args: Sequence[str]) -> bytes:
    command = " ".join(args[:2]).split("?")[0]
    try:
        completed = child_process.run(
            ["gh", *args],
            timeout_s=GH_SECONDS,
            check=True,
        )
    except subprocess.TimeoutExpired:
        raise PgsoError(f"gh {command} did not finish in {GH_SECONDS}s") from None
    except OSError as error:
        raise PgsoError(f"cannot run gh {command}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        reason = (error.stderr or b"").decode("utf-8", "replace").strip()
        raise PgsoError(
            f"gh {command} failed with status {error.returncode}" + (f": {reason}" if reason else "")
        ) from None
    return completed.stdout


def manifest_source_sha(manifest: Mapping[str, object]) -> str:
    """Return the built commit SHA from a candidate artifact's `manifest.json`."""
    evidence = manifest.get("evidence")
    identity = evidence.get("identity") if isinstance(evidence, Mapping) else None
    source_sha = identity.get("source_sha") if isinstance(identity, Mapping) else None
    if not isinstance(source_sha, str) or _SHA.fullmatch(source_sha) is None:
        raise PgsoError("candidate artifact manifest lacks a valid evidence.identity.source_sha")
    return source_sha


def _read_artifact_manifest(
    repo: str,
    artifact_id: int,
    gh_bytes: Callable[[Sequence[str]], bytes],
) -> Mapping[str, object]:
    archive = gh_bytes(["api", f"repos/{repo}/actions/artifacts/{artifact_id}/zip"])
    try:
        with zipfile.ZipFile(io.BytesIO(archive)) as opened:
            info = opened.getinfo("manifest.json")
            if info.file_size > MANIFEST_MAX_BYTES:
                raise PgsoError(f"candidate artifact {artifact_id} manifest exceeds {MANIFEST_MAX_BYTES} bytes")
            with opened.open(info) as stream:
                raw = stream.read(MANIFEST_MAX_BYTES + 1)
            if len(raw) > MANIFEST_MAX_BYTES:
                raise PgsoError(f"candidate artifact {artifact_id} manifest exceeds {MANIFEST_MAX_BYTES} bytes")
            manifest = json.loads(raw)
    except (OSError, zipfile.BadZipFile, KeyError, ValueError) as error:
        raise PgsoError(f"candidate artifact {artifact_id} holds no readable manifest.json") from error
    if not isinstance(manifest, dict):
        raise PgsoError(f"candidate artifact {artifact_id} manifest is not a JSON object")
    return manifest


def select_dry_run(
    runs: Sequence[Mapping[str, object]],
    fetch_artifacts: Callable[[int], Sequence[Mapping[str, object]]],
    fetch_manifest: Callable[[int], Mapping[str, object]] | None = None,
) -> dict[str, object]:
    """Return the first successful run whose 3 PGSO candidate artifacts are unexpired.

    Artifact names carry the workflow run's `head_sha` (`github.sha`), while
    `release-dry-run.yml` can select an earlier green commit (`GREEN_SHA`).
    When `fetch_manifest` is supplied, `source_sha` is read from each candidate
    artifact's `manifest.json` (`evidence.identity.source_sha`) and verified to
    agree across all three targets so callers check out the commit that built
    the binaries rather than `head_sha`.
    """
    for run in runs:
        if run.get("conclusion") != "success":
            continue
        run_id = run.get("id")
        head_sha = run.get("head_sha")
        if type(run_id) is not int or not isinstance(head_sha, str) or _SHA.fullmatch(head_sha) is None:
            continue
        artifacts = fetch_artifacts(run_id)
        found: dict[str, tuple[int, int]] = {}
        for art in artifacts:
            if art.get("expired") is True:
                continue
            name = art.get("name")
            art_id = art.get("id")
            if not isinstance(name, str) or type(art_id) is not int:
                continue
            for target, pattern in TARGET_ARTIFACT_PATTERNS.items():
                match = pattern.match(name)
                if match and match.group(1) == head_sha:
                    attempt = int(match.group(2))
                    prev = found.get(target)
                    if prev is None or attempt > prev[0]:
                        found[target] = (attempt, art_id)
        if set(found) == set(TARGET_ARTIFACT_PATTERNS):
            artifact_ids = {target: found[target][1] for target in TARGET_ARTIFACT_PATTERNS}
            source_sha = head_sha
            if fetch_manifest is not None:
                manifest_shas = {
                    target: manifest_source_sha(fetch_manifest(artifact_ids[target]))
                    for target in TARGET_ARTIFACT_PATTERNS
                }
                unique_shas = set(manifest_shas.values())
                if len(unique_shas) != 1:
                    detail = ", ".join(f"{t}={s[:12]}" for t, s in sorted(manifest_shas.items()))
                    raise PgsoError(f"run {run_id} candidate artifacts built different commits: {detail}")
                source_sha = next(iter(unique_shas))
            return {
                "run_id": run_id,
                "source_sha": source_sha,
                "head_sha": head_sha,
                "html_url": str(run.get("html_url") or ""),
                "artifacts": artifact_ids,
            }
    raise PgsoError("no passing release-dry-run.yml run on main has all 3 unexpired PGSO candidate artifacts")


def is_main_dry_run(run: object, *, repo: str) -> bool:
    """Return True only for a passing release-dry-run.yml run on repo's main branch."""
    if not _is_trusted_workflow_run(run, repo, DRY_RUN_WORKFLOW):
        return False
    assert isinstance(run, Mapping)
    repository = run.get("repository")
    return (
        run.get("status") == "completed"
        and run.get("conclusion") == "success"
        and isinstance(repository, Mapping)
        and repository.get("full_name") == repo
    )


def resolve_dry_run(
    repo: str,
    *,
    run_id: int | None = None,
    gh: GhRunner = run_gh,
    gh_bytes: Callable[[Sequence[str]], bytes] = run_gh_bytes,
) -> dict[str, object]:
    if run_id is not None:
        if type(run_id) is not int or run_id <= 0:
            raise PgsoError(f"run_id must be a positive integer, got {run_id!r}")
        raw_run = json.loads(gh(["api", f"repos/{repo}/actions/runs/{run_id}"], None))
        if not is_main_dry_run(raw_run, repo=repo) or type(raw_run.get("id")) is not int or raw_run.get("id") != run_id:
            raise PgsoError(f"run {run_id} is not a passing {DRY_RUN_WORKFLOW_PATH} run on {MAIN_BRANCH} for {repo}")
        runs = [raw_run]
    else:
        payload = json.loads(
            gh(
                [
                    "api",
                    f"repos/{repo}/actions/workflows/release-dry-run.yml/runs?branch=main&status=success&per_page=15",
                ],
                None,
            )
        )
        workflow_runs = payload.get("workflow_runs") if isinstance(payload, Mapping) else None
        if not isinstance(workflow_runs, list):
            raise PgsoError("gh api did not return a workflow runs list")
        runs = [run for run in workflow_runs if is_main_dry_run(run, repo=repo)]

    def fetch_artifacts(rid: int) -> list[dict[str, object]]:
        items: list[dict[str, object]] = []
        page = 1
        while True:
            resp = json.loads(
                gh(["api", f"repos/{repo}/actions/runs/{rid}/artifacts?per_page=100&page={page}"], None)
            )
            batch = resp.get("artifacts") or []
            items.extend(batch)
            if len(batch) < 100:
                break
            page += 1
        return items

    return select_dry_run(
        runs,
        fetch_artifacts,
        lambda art_id: _read_artifact_manifest(repo, art_id, gh_bytes),
    )


def plan_backstop_shards(
    corpus: Corpus,
    *,
    shard_count: int,
    weights_path: pathlib.Path = DEFAULT_WEIGHTS,
) -> list[dict[str, object]]:
    if shard_count < 1:
        raise PgsoError("shard_count must be positive")
    weights: dict[str, int] = {}
    if checked_is_file(weights_path):
        raw = json.loads(read_text(weights_path, "shard weights"))
        if isinstance(raw, dict) and isinstance(raw.get("scenarios"), dict):
            weights = {str(k): int(v) for k, v in raw["scenarios"].items() if isinstance(v, (int, float))}
    scenarios = list(corpus.weekly_backstop_scenarios)
    ordered = sorted(scenarios, key=lambda s: (-weights.get(s.name, 30), s.name))
    buckets: list[list[Scenario]] = [[] for _ in range(min(shard_count, len(ordered)))]
    totals = [0] * len(buckets)
    for scenario in ordered:
        idx = min(range(len(buckets)), key=lambda i: (totals[i], len(buckets[i]), i))
        buckets[idx].append(scenario)
        totals[idx] += max(1, weights.get(scenario.name, 30))
    return [
        {
            "id": f"backstop-{idx + 1:02d}",
            "scenarios": ",".join(s.name for s in bucket),
            "count": len(bucket),
            "weight_seconds": totals[idx],
        }
        for idx, bucket in enumerate(buckets)
        if bucket
    ]


def classify_outcome(*, candidate_passed: bool, control_passed: bool | None) -> str:
    if candidate_passed:
        return "passed"
    if control_passed is True:
        return "pgso_only_failure"
    if control_passed is False:
        return "control_also_failed"
    return "control_check_error"


def run_backstop_shard(
    corpus: Corpus,
    *,
    target: str,
    shard_id: str,
    scenario_names: Sequence[str],
    candidate_binary: pathlib.Path,
    control_binary: pathlib.Path,
    output_dir: pathlib.Path,
    bun: pathlib.Path | str = "bun",
) -> pathlib.Path:
    """Run assigned weekly backstop E2E files on candidate, checking control on failure."""
    by_name = {s.name: s for s in corpus.weekly_backstop_scenarios}
    missing = [name for name in scenario_names if name not in by_name]
    if missing:
        raise PgsoError(f"unknown weekly backstop scenarios: {', '.join(missing)}")

    make_folder(output_dir, "weekly backstop output folder")
    cand_dir = output_dir / "candidate"
    ctrl_dir = output_dir / "control"
    make_folder(cand_dir, "weekly backstop candidate folder")
    make_folder(ctrl_dir, "weekly backstop control folder")

    records: list[dict[str, object]] = []
    for name in scenario_names:
        scenario = by_name[name]
        emit_progress(f"weekly backstop [{target}/{shard_id}]: {scenario.name}")
        candidate_passed = False
        control_passed: bool | None = None
        error_text: str | None = None
        control_note: str | None = None
        try:
            _run_behavior_scenarios(
                corpus,
                candidate_binary,
                (scenario,),
                cand_dir / scenario.name,
                bun=bun,
                command_runner=run_checked,
                retry_failed_tmux=True,
            )
            candidate_passed = True
        except PipelineCancelled:
            raise
        except (CorpusRunError, PgsoError, OSError) as error:
            error_text = error_with_notes(error)
            check = _check_on_control(
                corpus,
                scenario,
                control_binary,
                ctrl_dir / scenario.name,
                bun=bun,
                command_runner=run_checked,
            )
            control_note = f"{check.verdict}: {check.error}" if check.error else check.verdict
            if check.status == "passed":
                control_passed = True
            elif check.status == "failed":
                control_passed = False
            else:
                control_passed = None

        verdict = classify_outcome(candidate_passed=candidate_passed, control_passed=control_passed)
        records.append(
            {
                "target": target,
                "shard_id": shard_id,
                "scenario": scenario.name,
                "test_file": scenario.test_file or scenario.name,
                "verdict": verdict,
                "error": error_text,
                "control_note": control_note,
            }
        )

    out_path = output_dir / "results.json"
    write_text_replacing(
        out_path,
        json.dumps(
            {
                "schema_version": 1,
                "target": target,
                "shard_id": shard_id,
                "results": records,
            },
            indent=2,
        )
        + "\n",
        "weekly backstop results",
    )
    return out_path


def _open_backstop_issues(repo: str, gh: GhRunner) -> dict[str, list[int]]:
    listed = gh(
        [
            "issue",
            "list",
            "--repo",
            repo,
            "--state",
            "open",
            "--search",
            f'"{ISSUE_TITLE_PREFIX}" in:title',
            "--json",
            "number,title",
            "--limit",
            str(ISSUE_LIST_LIMIT),
        ],
        None,
    )
    issues = json.loads(listed)
    if not isinstance(issues, list):
        raise PgsoError("gh issue list did not return a JSON list")
    by_file: dict[str, list[int]] = {}
    for issue in issues:
        title = issue.get("title")
        number = issue.get("number")
        if not isinstance(title, str) or type(number) is not int or number <= 0:
            continue
        test_file = file_from_issue_title(title)
        if test_file is not None:
            by_file.setdefault(test_file, []).append(number)
    for numbers in by_file.values():
        numbers.sort()
    return by_file


def _issue_body(
    test_file: str,
    entries: Sequence[Mapping[str, object]],
    *,
    run_url: str,
    dry_run_url: str,
    source_sha: str,
) -> str:
    lines = [
        f"The weekly PGSO E2E backstop found a PGSO-only failure in `{test_file}` on `{source_sha}`.",
        "",
        "This file **failed on the PGSO candidate** and **passed on the plain ReleaseSafe control binary** in the same run.",
        "",
        f"- Weekly backstop run: {run_url}",
        f"- Source `release-dry-run.yml` run: {dry_run_url}",
        "",
        "### Targets affected",
    ]
    for entry in entries:
        target = entry.get("target", "unknown")
        err = str(entry.get("error") or "failed on candidate; passed on control").splitlines()[0][:240]
        lines.append(f"- `{target}` (`{entry.get('scenario', test_file)}`): {err}")
    lines.extend(
        [
            "",
            "Information only: this backstop never blocks a release. When this file passes on all targets in a later weekly run, this issue closes automatically.",
        ]
    )
    return "\n".join(lines) + "\n"


def report_issues(
    results: Sequence[Mapping[str, object]],
    *,
    repo: str,
    run_url: str,
    dry_run_url: str,
    source_sha: str,
    gh: GhRunner = run_gh,
) -> dict[str, list[str]]:
    """Open/update one deduped issue per file for PGSO-only failures; close resolved ones."""
    pgso_only_by_file: dict[str, list[Mapping[str, object]]] = {}
    control_failed_files: set[str] = set()
    all_files_verdicts: dict[str, set[str]] = {}
    passed_targets_by_file: dict[str, set[str]] = {}

    for entry in results:
        test_file = str(entry.get("test_file") or entry.get("scenario") or "")
        verdict = str(entry.get("verdict") or "")
        target = str(entry.get("target") or "")
        if not test_file:
            continue
        all_files_verdicts.setdefault(test_file, set()).add(verdict)
        if verdict == "passed" and target:
            passed_targets_by_file.setdefault(test_file, set()).add(target)
        elif verdict == "pgso_only_failure":
            pgso_only_by_file.setdefault(test_file, []).append(entry)
        elif verdict == "control_also_failed":
            control_failed_files.add(test_file)

    open_issues = _open_backstop_issues(repo, gh)
    opened: list[str] = []
    commented: list[str] = []
    closed: list[str] = []

    for test_file in sorted(pgso_only_by_file):
        body = _issue_body(
            test_file,
            pgso_only_by_file[test_file],
            run_url=run_url,
            dry_run_url=dry_run_url,
            source_sha=source_sha,
        )
        existing = open_issues.get(test_file, [])
        if not existing:
            gh(
                [
                    "issue",
                    "create",
                    "--repo",
                    repo,
                    "--title",
                    issue_title_for_file(test_file),
                    "--body-file",
                    "-",
                ],
                body,
            )
            opened.append(test_file)
        else:
            gh(["issue", "comment", str(existing[0]), "--repo", repo, "--body-file", "-"], body)
            commented.append(test_file)

    required_targets = set(TARGET_ARTIFACT_PATTERNS)
    for test_file, numbers in sorted(open_issues.items()):
        verdicts = all_files_verdicts.get(test_file)
        if verdicts == {"passed"} and passed_targets_by_file.get(test_file) == required_targets:
            pass_body = (
                f"Weekly PGSO E2E backstop passed `{test_file}` on all targets for `{source_sha}`.\n\n"
                f"Run: {run_url}\n"
            )
            for number in numbers:
                gh(["issue", "comment", str(number), "--repo", repo, "--body-file", "-"], pass_body)
                gh(["issue", "close", str(number), "--repo", repo], None)
            closed.append(test_file)

    _write_summary(results, opened=opened, commented=commented, closed=closed, control_failed=sorted(control_failed_files))
    return {
        "opened": opened,
        "commented": commented,
        "closed": closed,
        "ignored_control_failures": sorted(control_failed_files),
    }


def _write_summary(
    results: Sequence[Mapping[str, object]],
    *,
    opened: Sequence[str],
    commented: Sequence[str],
    closed: Sequence[str],
    control_failed: Sequence[str],
) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    passed = sum(1 for r in results if r.get("verdict") == "passed")
    pgso_only = sum(1 for r in results if r.get("verdict") == "pgso_only_failure")
    ctrl_fail = sum(1 for r in results if r.get("verdict") == "control_also_failed")
    lines = [
        "### Weekly PGSO E2E Backstop (Information Only)",
        "",
        f"- Total scenario runs: `{len(results)}`",
        f"- Passed: `{passed}`",
        f"- PGSO-only failures (failed on candidate, passed on control): `{pgso_only}`",
        f"- Control-also-failed (ignored, no issue opened): `{ctrl_fail}`",
        f"- Issues opened: `{len(opened)}` ({', '.join(opened) or 'none'})",
        f"- Issues updated: `{len(commented)}` ({', '.join(commented) or 'none'})",
        f"- Issues closed: `{len(closed)}` ({', '.join(closed) or 'none'})",
        "",
    ]
    if control_failed:
        lines.append("Control-also-failed files (not PGSO faults): " + ", ".join(f"`{f}`" for f in control_failed))
        lines.append("")
    try:
        with open(summary_path, "a", encoding="utf-8") as stream:
            stream.write("\n".join(lines))
    except OSError:
        pass


def _load_results_tree(results_dir: pathlib.Path) -> list[dict[str, object]]:
    loaded: list[dict[str, object]] = []
    if not present(results_dir):
        return loaded

    def stop(error: OSError) -> None:
        raise error

    discovered: list[pathlib.Path] = []
    try:
        for folder, _dirs, filenames in os.walk(results_dir, onerror=stop):
            for name in filenames:
                if name == "results.json":
                    discovered.append(pathlib.Path(folder) / name)
    except OSError as error:
        raise PgsoError(f"could not read weekly backstop results folder: {path_error(results_dir, error)}") from error
    for path in sorted(discovered):
        doc = json.loads(read_text(path, "weekly backstop shard results"))
        if isinstance(doc, dict) and isinstance(doc.get("results"), list):
            loaded.extend(item for item in doc["results"] if isinstance(item, dict))
    return loaded


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Weekly information-only PGSO E2E backstop")
    sub = parser.add_subparsers(dest="command", required=True)

    res = sub.add_parser("resolve")
    res.add_argument("--repo", default=DEFAULT_REPO)
    res.add_argument("--run-id", type=int, default=None)

    plan = sub.add_parser("plan")
    plan.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    plan.add_argument("--weights", type=pathlib.Path, default=DEFAULT_WEIGHTS)
    plan.add_argument("--shards", type=int, default=8)

    run_cmd = sub.add_parser("run")
    run_cmd.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    run_cmd.add_argument("--target", required=True)
    run_cmd.add_argument("--shard-id", required=True)
    run_cmd.add_argument("--scenarios", required=True)
    run_cmd.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    run_cmd.add_argument("--output-dir", required=True, type=pathlib.Path)
    run_cmd.add_argument("--bun", default="bun")

    rep = sub.add_parser("report")
    rep.add_argument("--results-dir", required=True, type=pathlib.Path)
    rep.add_argument("--repo", default=DEFAULT_REPO)
    rep.add_argument("--run-url", required=True)
    rep.add_argument("--dry-run-url", required=True)
    rep.add_argument("--source-sha", required=True)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = _parser().parse_args(argv)
    try:
        if args.command == "resolve":
            info = resolve_dry_run(args.repo, run_id=args.run_id)
            sys.stdout.write(json.dumps(info, sort_keys=True) + "\n")
            return 0
        if args.command == "plan":
            corpus = load_corpus(args.corpus, repo_root=REPO_ROOT)
            shards = plan_backstop_shards(corpus, shard_count=args.shards, weights_path=args.weights)
            sys.stdout.write(json.dumps({"include": shards}, separators=(",", ":"), sort_keys=True) + "\n")
            return 0
        if args.command == "run":
            corpus = load_corpus(args.corpus, repo_root=REPO_ROOT)
            names = [s.strip() for s in args.scenarios.split(",") if s.strip()]
            run_backstop_shard(
                corpus,
                target=args.target,
                shard_id=args.shard_id,
                scenario_names=names,
                candidate_binary=args.candidate_dir / "candidate" / "fx",
                control_binary=args.candidate_dir / "control" / "bin" / "fx",
                output_dir=args.output_dir,
                bun=args.bun,
            )
            return 0
        if args.command == "report":
            results = _load_results_tree(args.results_dir)
            actions = report_issues(
                results,
                repo=args.repo,
                run_url=args.run_url,
                dry_run_url=args.dry_run_url,
                source_sha=args.source_sha,
            )
            sys.stdout.write(json.dumps(actions, indent=2, sort_keys=True) + "\n")
            return 0
    except (PgsoError, OSError, json.JSONDecodeError) as error:
        show(sys.stderr, f"PGSO weekly backstop failed: {display(error_with_notes(error))}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
