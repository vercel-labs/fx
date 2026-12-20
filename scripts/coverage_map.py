"""Make the coverage map: the source files under src/ that each check runs.

The nightly CI run builds fx with `zig build -Doptimize=ReleaseSafe
-Dstrip=false -Dcoverage=<folder>`. Each process of that build writes the
address of each code edge it runs into `<folder>/<pid>.cov`
(src/coverage_runtime.zig). `run` runs each check alone, collects the
addresses its processes wrote, and empties the folder before the next check,
so every address belongs to one check. When all checks ran, it turns the
addresses into source files with one `addr2line -i` run over the same binary,
which also names the files of code the compiler inlined. A check that fails
still counts: the map records what the check ran, not whether it passed.

`merge` joins the parts that parallel jobs wrote into one map, which
scripts/select_checks.py reads.

`plan` splits every end-to-end file into parallel jobs of about the given
seconds each, by tests/e2e/ci-shard-weights.json. A file split into parts
there runs whole here: its parts would only run the same code.

Usage:
  python3 -m scripts.coverage_map plan [--seconds N]
  python3 -m scripts.coverage_map run --binary zig-out/bin/fx --folder <folder> --out <part.json> <check>...
  python3 -m scripts.coverage_map merge --out <map.json> <part.json>...

A check is `e2e:<file>`, for tests/e2e/<file>.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import struct
import sys

from scripts import child_process, select_checks
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
CHECK_SECONDS = 1800
SYMBOLIZE_SECONDS = 1800
WORD = struct.Struct("<Q")
PLAN_SECONDS = 900


class MapError(Exception):
    pass


def recorded_addresses(path: pathlib.Path) -> set[int]:
    """The addresses in one `.cov` file. The file is sparse and mostly holes,
    so only its written parts are read."""
    found: set[int] = set()
    fd = os.open(path, os.O_RDONLY)
    try:
        size = os.fstat(fd).st_size
        offset = 0
        while offset < size:
            try:
                start = os.lseek(fd, offset, os.SEEK_DATA)
            except OSError:
                break
            end = os.lseek(fd, start, os.SEEK_HOLE)
            start -= start % WORD.size
            os.lseek(fd, start, os.SEEK_SET)
            data = os.read(fd, end - start)
            for (address,) in WORD.iter_unpack(data[: len(data) - len(data) % WORD.size]):
                if address:
                    found.add(address)
            offset = end
    finally:
        os.close(fd)
    return found


def collect(folder: pathlib.Path) -> set[int]:
    """Every address the processes wrote into `folder`, and an empty folder after."""
    found: set[int] = set()
    for path in sorted(folder.glob("*.cov")):
        found |= recorded_addresses(path)
        path.unlink()
    return found


def source_files(addr2line_output: str, root: str) -> dict[int, set[str]]:
    """Each address's files under src/, from `addr2line -a -i` output: a line
    with the address, then one `file:line` line for each inlined frame."""
    prefix = root.rstrip("/") + "/"
    files: dict[int, set[str]] = {}
    current: int | None = None
    for line in addr2line_output.splitlines():
        if line.startswith("0x"):
            current = int(line, 16)
            files.setdefault(current, set())
            continue
        if current is None:
            continue
        path = line.rsplit(":", 1)[0]
        if path.startswith(prefix):
            path = path[len(prefix) :]
        if path.startswith("src/"):
            files[current].add(path)
    return files


def symbolize(binary: pathlib.Path, addresses: set[int]) -> dict[int, set[str]]:
    if not addresses:
        return {}
    text = ("\n".join(hex(address) for address in sorted(addresses)) + "\n").encode()
    result = child_process.run(["addr2line", "-a", "-i", "-e", str(binary)], input=text, timeout_s=SYMBOLIZE_SECONDS)
    if result.returncode != 0:
        raise MapError(f"addr2line failed: {result.stderr.decode('utf-8', 'replace').strip()}")
    return source_files(result.stdout.decode("utf-8", "surrogateescape"), str(REPO_ROOT))


def check_command(check: str) -> tuple[list[str], pathlib.Path]:
    kind, _, name = check.partition(":")
    if kind == "e2e" and name.endswith(".test.ts") and "/" not in name:
        return ["bun", "test", name], REPO_ROOT / "tests" / "e2e"
    raise MapError(f"unknown check {check}")


def run(binary: pathlib.Path, folder: pathlib.Path, checks: list[str]) -> dict[str, object]:
    if not folder.is_dir():
        raise MapError(f"{folder} is not a folder; build with -Dcoverage={folder}")
    collect(folder)
    addresses: dict[str, set[int]] = {}
    failed = []
    for check in checks:
        command, cwd = check_command(check)
        result = child_process.run(command, cwd=cwd, timeout_s=CHECK_SECONDS, env={**os.environ, "FX_SOUND": "0"})
        if result.returncode != 0:
            failed.append(check)
        addresses[check] = collect(folder)
        print(display(f"{check}: {len(addresses[check])} code edges"), file=sys.stderr)
    files = symbolize(binary, set().union(*addresses.values()) if addresses else set())
    return {
        "version": 1,
        "checks": {check: sorted({path for address in found for path in files.get(address, ())}) for check, found in addresses.items()},
        "failed": failed,
    }


def merge(parts: list[dict[str, object]]) -> dict[str, object]:
    checks: dict[str, list[str]] = {}
    failed: list[str] = []
    for part in parts:
        if part.get("version") != 1:
            raise MapError("a part is not a version 1 coverage map")
        for check, files in part["checks"].items():
            if check in checks:
                raise MapError(f"{check} is in two parts")
            checks[check] = files
        failed += part.get("failed", [])
    return {"version": 1, "checks": dict(sorted(checks.items())), "failed": sorted(failed)}


def plan(manifest: list[dict[str, object]], files: list[str], seconds: int) -> list[list[str]]:
    """Every end-to-end file, whole, in parallel jobs of about `seconds` each."""
    weights = {entry["file"]: int(entry["weight"]) for entry in manifest}
    missing = sorted(set(files) - set(weights))
    if missing:
        raise MapError(f"no run time in {select_checks.WEIGHTS} for {', '.join(missing)}")
    jobs = select_checks.pack([(name, weights[name]) for name in files], seconds)
    return [[f"e2e:{name}" for name in job] for job in jobs]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="coverage_map")
    commands = parser.add_subparsers(dest="command", required=True)
    plan_parser = commands.add_parser("plan")
    plan_parser.add_argument("--seconds", type=int, default=PLAN_SECONDS)
    run_parser = commands.add_parser("run")
    run_parser.add_argument("--binary", type=pathlib.Path, required=True)
    run_parser.add_argument("--folder", type=pathlib.Path, required=True)
    run_parser.add_argument("--out", type=pathlib.Path, required=True)
    run_parser.add_argument("checks", nargs="+")
    merge_parser = commands.add_parser("merge")
    merge_parser.add_argument("--out", type=pathlib.Path, required=True)
    merge_parser.add_argument("parts", nargs="+", type=pathlib.Path)
    options = parser.parse_args(argv[1:])
    try:
        if options.command == "plan":
            manifest = json.loads((REPO_ROOT / select_checks.WEIGHTS).read_text(encoding="utf-8"))
            files = [path.split("/")[-1] for path in select_checks.checks_in(REPO_ROOT).values()]
            print(json.dumps([" ".join(job) for job in plan(manifest, files, options.seconds)]))
            return 0
        if options.command == "run":
            result = run(options.binary, options.folder, options.checks)
        else:
            result = merge([json.loads(part.read_text(encoding="utf-8")) for part in options.parts])
        options.out.write_text(json.dumps(result, indent=1) + "\n", encoding="utf-8")
    except (MapError, OSError, ValueError, KeyError) as error:
        print(display(f"coverage_map: {error}"), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
