"""Refresh tests/e2e/ci-shard-weights.json from the E2E shard logs of green CI
runs on main.

A file's weight is its run time on CI in whole seconds: the median, over the
runs, of the time from the start of the file's first `bun test` to its last
line of output, retries included, summed over its parts when it is split. A
file that no saved log ran keeps its weight. The entries keep their order and
their "parts"; tests/e2e/ci-shards.ts plans the shards from them.

Usage:
  python3 -m scripts.e2e_shard_weights fetch <dir> [--runs N]
  python3 -m scripts.e2e_shard_weights update <dir>

`fetch` saves the E2E shard logs of the newest N green pushes to main (5 by
default) in <dir>, one folder per run. `update` reads every log in <dir> and
rewrites the weights.
"""

from __future__ import annotations

import json
import pathlib
import re
import statistics
import subprocess
import sys
from datetime import datetime, timezone

from scripts import child_process
from scripts.zig_imports import show_error

REPOSITORY = "vercel-labs/fx"
WEIGHTS = pathlib.Path(__file__).resolve().parents[1] / "tests" / "e2e" / "ci-shard-weights.json"
SHARD_JOB = re.compile(r"^E2E \(\d+/\d+\)$")
GH_SECONDS = 120
DEFAULT_RUNS = 5

_LINE = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?Z (.*)$")
_SHARD_START = re.compile(r"^Running E2E (?:shard|job) \d+/\d+ \((\d+) (?:files|units)\):$")


class WeightsError(Exception):
    pass


def _seconds(whole: str, fraction: str | None) -> float:
    try:
        moment = datetime.strptime(whole, "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
    except ValueError:
        raise WeightsError(f"the log has an impossible time: {whole}") from None
    return moment.timestamp() + (float(fraction) if fraction else 0.0)


def unit_seconds(log: str) -> dict[str, float]:
    """The run time of each unit that one E2E shard's log ran, by the name
    tests/e2e/ci-shards.ts gave it, such as `cli.test.ts` or
    `tui-resume.test.ts#1/2`. tests/e2e/ci-run-files.sh runs the units in the
    order the log lists them, and prints a line with "Retrying" or "falling
    back" before each retry, so a `bun test` start after such a line belongs to
    the unit before it."""
    lines = []
    for raw in log.splitlines():
        found = _LINE.match(raw)
        if found:
            lines.append((_seconds(found.group(1), found.group(2)), found.group(3)))
    start = next((index for index, (_, text) in enumerate(lines) if _SHARD_START.match(text)), None)
    if start is None:
        raise WeightsError("the log has no 'Running E2E shard' line")
    count = int(_SHARD_START.match(lines[start][1]).group(1))
    units = [text.strip() for _, text in lines[start + 1 : start + 1 + count]]
    if len(units) != count or not all(unit.split("#")[0].endswith(".test.ts") for unit in units):
        raise WeightsError(f"the log does not list its {count} units")

    began: list[float] = []
    ended: list[float] = []
    retrying = False
    for stamp, text in lines[start + 1 + count :]:
        # The step's output ends where the next step or the job's cleanup starts.
        if text.startswith("##[group]Run ") or text.startswith("Post job cleanup"):
            break
        if text.startswith("bun test v"):
            if not (retrying and began):
                began.append(stamp)
                ended.append(stamp)
            retrying = False
        elif text.startswith("Retrying ") or "falling back to whole-file retry" in text:
            retrying = True
        if began:
            ended[-1] = stamp
    if len(began) != count:
        raise WeightsError(f"the log lists {count} units but runs {len(began)}")
    return {unit: ended[index] - began[index] for index, unit in enumerate(units)}


def file_seconds(units: dict[str, float]) -> dict[str, float]:
    """Each file's run time in one run, from every unit the run's shards ran:
    the file's own time, or the sum over its parts. A file that the run ran
    only some parts of is left out, since part of its time is missing."""
    files: dict[str, float] = {}
    parts: dict[str, set[str]] = {}
    for unit, seconds in units.items():
        file, _, part = unit.partition("#")
        files[file] = files.get(file, 0.0) + seconds
        parts.setdefault(file, set()).add(part)
    complete = {}
    for file, seen in parts.items():
        if seen == {""}:
            complete[file] = files[file]
            continue
        totals = {part.partition("/")[2] for part in seen}
        if "" in seen or len(totals) != 1:
            continue
        count = int(totals.pop())
        if seen == {f"{index}/{count}" for index in range(1, count + 1)}:
            complete[file] = files[file]
    return complete


def refreshed(manifest: list[dict], runs: list[dict[str, float]]) -> list[dict]:
    """`manifest` with each measured file's weight set to the median of its
    times in `runs`, each run a map of file to seconds."""
    out = []
    for entry in manifest:
        times = [run[entry["file"]] for run in runs if entry["file"] in run]
        updated = dict(entry)
        if times:
            updated["weight"] = max(1, round(statistics.median(times)))
        out.append(updated)
    return out


def manifest_text(manifest: list[dict]) -> str:
    """The manifest as the checked-in file writes it, one entry to a line."""
    lines = []
    for entry in manifest:
        fields = ", ".join(f"{json.dumps(key)}: {json.dumps(value)}" for key, value in entry.items())
        lines.append(f"  {{ {fields} }}")
    return "[\n" + ",\n".join(lines) + "\n]\n"


def read_runs(folder: pathlib.Path) -> list[dict[str, float]]:
    """One map of file to seconds for each run folder in `folder`, from every
    shard log saved in it."""
    runs = []
    for run in sorted(path for path in folder.iterdir() if path.is_dir()):
        # The parts of a split file run in different shards, so a run's
        # units are collected from all its logs before files are counted.
        units: dict[str, float] = {}
        for log in sorted(run.glob("*.log")):
            for unit, seconds in unit_seconds(log.read_text(encoding="utf-8", errors="replace")).items():
                if unit in units:
                    raise WeightsError(f"run {run.name} ran {unit} in two shards")
                units[unit] = seconds
        files = file_seconds(units)
        if files:
            runs.append(files)
    return runs


def _gh(*args: str) -> str:
    try:
        return child_process.run(["gh", *args], timeout_s=GH_SECONDS, text=True, check=True).stdout
    except subprocess.TimeoutExpired:
        raise WeightsError(f"gh {' '.join(args)} did not finish in {GH_SECONDS} s") from None
    except subprocess.CalledProcessError as error:
        raise WeightsError(f"gh {' '.join(args)} failed: {error.stderr.strip()}") from None


def fetch(folder: pathlib.Path, count: int) -> None:
    """Saves the E2E shard logs of the newest `count` green pushes to main."""
    listed = json.loads(_gh("api", f"repos/{REPOSITORY}/actions/workflows/pr.yml/runs?branch=main&event=push&status=success&per_page={count}"))
    for run in listed["workflow_runs"][:count]:
        pages = json.loads(_gh("api", "--paginate", "--slurp", f"repos/{REPOSITORY}/actions/runs/{run['id']}/jobs?per_page=100&filter=latest"))
        jobs = [job for page in pages for job in page["jobs"]]
        shards = [job for job in jobs if SHARD_JOB.fullmatch(job["name"]) and job["conclusion"] == "success"]
        target = folder / str(run["id"])
        target.mkdir(parents=True, exist_ok=True)
        for job in shards:
            log = _gh("api", "--allow-escape-sequences", f"repos/{REPOSITORY}/actions/jobs/{job['id']}/logs")
            (target / f"{job['id']}.log").write_text(log, encoding="utf-8")
        print(f"run {run['id']} ({run['head_sha'][:10]}): {len(shards)} shard logs")


def update(folder: pathlib.Path, weights: pathlib.Path = WEIGHTS) -> None:
    runs = read_runs(folder)
    if not runs:
        raise WeightsError(f"{folder} holds no shard logs")
    manifest = json.loads(weights.read_text(encoding="utf-8"))
    updated = refreshed(manifest, runs)
    for old, new in zip(manifest, updated):
        if old["weight"] != new["weight"]:
            measured = sum(1 for run in runs if old["file"] in run)
            print(f"{old['file']}: {old['weight']} -> {new['weight']} s (median of {measured} runs)")
    weights.write_text(manifest_text(updated), encoding="utf-8")


def main(argv: list[str]) -> int:
    try:
        if len(argv) in (3, 5) and argv[1] == "fetch":
            count = DEFAULT_RUNS
            if len(argv) == 5:
                if argv[3] != "--runs" or not (argv[4].isascii() and argv[4].isdigit()) or int(argv[4]) < 1:
                    raise WeightsError("--runs takes a whole number of runs")
                count = int(argv[4])
            fetch(pathlib.Path(argv[2]), count)
            return 0
        if len(argv) == 3 and argv[1] == "update":
            update(pathlib.Path(argv[2]))
            return 0
    except WeightsError as error:
        show_error("error", error)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
