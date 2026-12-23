"""Make the coverage map: the source files under src/ that each check runs.

The nightly CI run builds fx with `zig build -Doptimize=ReleaseSafe
-Dstrip=false -Dcoverage=<folder>`, the libfx addon with `zig build libfx-napi
-Dnapi-surface=core -Dcoverage=<folder>`, and the fuzz-target replay test
binaries with `zig build install-fuzz-coverage -Doptimize=ReleaseSafe
-Dstrip=false -Dcoverage=<folder>`. Each process or shared library writes the
link-time address of each code edge it runs into `<folder>/<pid>.cov` or
`<folder>/<pid>-<slide>.cov` (or `$FX_COVERAGE_DIR/...` when set; see
src/coverage_runtime.zig).

`run` runs each check, collects the addresses its processes wrote, and empties
its folder so every address belongs to one check:

- `e2e:<file>`, `measure.commands`, and `measure.libfx` groups run sequentially
  against `fx` or `libfx.node`.
- `measure.zig-test` groups replay each fuzz target's saved corpus in normal
  test mode through `fuzz-coverage-fx` or `fuzz-coverage-session-manager` with
  `--test-filter`, in parallel across CPUs using isolated `FX_COVERAGE_DIR`
  subfolders.

When all checks ran, it turns each binary's addresses into source files with
one `addr2line -a -i` run per binary, which also names the files of code the
compiler inlined. A check that fails still counts: the map records what the
check ran, not whether it passed.

`merge` joins the parts that parallel jobs wrote into one map, and derives
`group:<name>` entries for groups whose `measure` is `{"e2e": ...}` as the
union of those E2E files' map entries, which scripts/select_checks.py reads.

`plan` packs every end-to-end file (whole, by tests/e2e/ci-shard-weights.json),
every check group whose `measure` is `{"commands": [...]}`, `{"libfx": [...]}`,
or `{"zig-test": "<target>"}` into parallel jobs of about the given seconds each.

Usage:
  python3 -m scripts.coverage_map plan [--seconds N] [--groups-dir DIR]
  python3 -m scripts.coverage_map run --binary zig-out/bin/fx [--libfx-binary zig-out/lib/libfx.node] --folder <folder> --out <part.json> [--groups-dir DIR] <check>...
  python3 -m scripts.coverage_map merge --out <map.json> [--groups-dir DIR] <part.json>...

A check is `e2e:<file>` (for tests/e2e/<file>) or `group:<name>` (for a group
in scripts/ci_checks/*.json with `measure.commands`, `measure.libfx`, or
`measure.zig-test`).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import pathlib
import shutil
import struct
import sys
from collections.abc import Iterable

from scripts import child_process, select_checks
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
CHECK_SECONDS = 1800
SYMBOLIZE_SECONDS = 1800
WORD = struct.Struct("<Q")
PLAN_SECONDS = 900
FUZZ_TARGETS = "tests/fuzz/targets.json"
FUZZ_FX_BINARY = "fuzz-coverage-fx"
FUZZ_SESSION_MANAGER_BINARY = "fuzz-coverage-session-manager"
DEFAULT_ZIG_TEST_SECONDS = 2
# Harness files compiled into coverage builds that are not product code.
IGNORED_SOURCE_FILES = frozenset({"src/ci_test_runner.zig", "src/coverage_runtime.zig", "src/coverage_test_runner.zig"})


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
        if path.startswith("src/") and path not in IGNORED_SOURCE_FILES:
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


def load_fuzz_targets(root: pathlib.Path = REPO_ROOT) -> dict[str, tuple[str, str]]:
    """Map each registered fuzz target name in tests/fuzz/targets.json to
    `(module, test_name)`."""
    path = root / FUZZ_TARGETS
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise MapError(f"cannot read {FUZZ_TARGETS}: {error}") from error
    targets = data.get("targets") if isinstance(data, dict) else None
    if not isinstance(targets, list):
        raise MapError(f"{FUZZ_TARGETS}: missing targets list")
    found: dict[str, tuple[str, str]] = {}
    for entry in targets:
        if not isinstance(entry, dict):
            raise MapError(f"{FUZZ_TARGETS}: invalid target entry")
        name, module, test_name = entry.get("name"), entry.get("module"), entry.get("test")
        if not all(isinstance(v, str) and v for v in (name, module, test_name)):
            raise MapError(f"{FUZZ_TARGETS}: target entry missing name, module, or test")
        found[name] = (module, test_name)
    return found


def check_command(check: str) -> tuple[list[str], pathlib.Path]:
    kind, _, name = check.partition(":")
    if kind == "e2e" and name.endswith(".test.ts") and "/" not in name:
        return ["bun", "test", name], REPO_ROOT / "tests" / "e2e"
    raise MapError(f"unknown check {check}")


def _group_for(check: str, groups: dict[str, select_checks.Group] | None) -> select_checks.Group:
    _, _, name = check.partition(":")
    if not name or groups is None or name not in groups:
        raise MapError(f"unknown group check {check}")
    return groups[name]


def _is_libfx_check(check: str, groups: dict[str, select_checks.Group] | None) -> bool:
    kind, _, name = check.partition(":")
    if kind != "group" or not name or groups is None or name not in groups:
        return False
    group = groups[name]
    return group.measure is not None and group.measure.kind == "libfx"


def _is_zig_test(check: str, groups: dict[str, select_checks.Group] | None) -> bool:
    kind, _, name = check.partition(":")
    if kind != "group" or not name or groups is None or name not in groups:
        return False
    measure = groups[name].measure
    return measure is not None and measure.kind == "zig-test"


def zig_test_spec(
    check: str,
    groups: dict[str, select_checks.Group] | None,
    targets: dict[str, tuple[str, str]],
    binary: pathlib.Path,
    fuzz_fx_binary: pathlib.Path | None = None,
    fuzz_session_manager_binary: pathlib.Path | None = None,
) -> tuple[pathlib.Path, list[str]]:
    """The `(test_binary, argv)` for a `group:<name>` check with `measure.zig-test`."""
    group = _group_for(check, groups)
    if group.measure is None or group.measure.kind != "zig-test":
        raise MapError(f"group {group.name} does not declare measure.zig-test")
    target_name = str(group.measure.value)
    if target_name not in targets:
        raise MapError(f"group {group.name} names unknown fuzz target {target_name!r}; see {FUZZ_TARGETS}")
    module, test_name = targets[target_name]
    if module == "fx":
        test_binary = fuzz_fx_binary if fuzz_fx_binary is not None else binary.parent / FUZZ_FX_BINARY
    elif module == "session_manager":
        test_binary = (
            fuzz_session_manager_binary
            if fuzz_session_manager_binary is not None
            else binary.parent / FUZZ_SESSION_MANAGER_BINARY
        )
    else:
        raise MapError(f"unknown fuzz module {module!r} for target {target_name}")
    return test_binary, [str(test_binary), "--test-filter", test_name]


def check_commands(
    check: str,
    groups: dict[str, select_checks.Group] | None = None,
    root: pathlib.Path = REPO_ROOT,
) -> list[tuple[list[str], pathlib.Path]]:
    """The (argv, cwd) command(s) to execute for `check` (`e2e:<file>` or
    `group:<name>` with `measure.commands` or `measure.libfx`)."""
    kind, _, name = check.partition(":")
    if kind == "e2e":
        command, cwd = check_command(check)
        return [(command, root / cwd.relative_to(REPO_ROOT))]
    if kind == "group" and name:
        group = _group_for(check, groups)
        if group.measure is None or group.measure.kind not in ("commands", "libfx"):
            raise MapError(f"group {name} does not declare measure.commands or measure.libfx")
        return [(["bash", "-euo", "pipefail", "-c", command], root) for command in group.measure.value]
    raise MapError(f"unknown check {check}")


def run(
    binary: pathlib.Path,
    folder: pathlib.Path,
    checks: list[str],
    groups: Iterable[select_checks.Group] | None = None,
    root: pathlib.Path = REPO_ROOT,
    libfx_binary: pathlib.Path | None = None,
    *,
    fuzz_fx_binary: pathlib.Path | None = None,
    fuzz_session_manager_binary: pathlib.Path | None = None,
    workers: int | None = None,
) -> dict[str, object]:
    if not folder.is_dir():
        raise MapError(f"{folder} is not a folder; build with -Dcoverage={folder}")
    group_map = {group.name: group for group in groups} if groups is not None else None
    collect(folder)

    addresses: dict[str, set[int]] = {}
    check_binary: dict[str, pathlib.Path] = {}
    failed_set: set[str] = set()
    addon = libfx_binary if libfx_binary is not None else binary

    sequential: list[str] = []
    zig_tests: list[tuple[int, str, pathlib.Path, list[str]]] = []
    targets: dict[str, tuple[str, str]] | None = None

    for index, check in enumerate(checks):
        if _is_zig_test(check, group_map):
            if targets is None:
                targets = load_fuzz_targets(root)
            test_binary, argv = zig_test_spec(
                check, group_map, targets, binary, fuzz_fx_binary, fuzz_session_manager_binary
            )
            zig_tests.append((index, check, test_binary, argv))
        else:
            sequential.append(check)

    for check in sequential:
        commands = check_commands(check, group_map, root)
        ok = True
        for command, cwd in commands:
            result = child_process.run(command, cwd=cwd, timeout_s=CHECK_SECONDS, env={**os.environ, "FX_SOUND": "0"})
            if result.returncode != 0:
                ok = False
        if not ok:
            failed_set.add(check)
        addresses[check] = collect(folder)
        check_binary[check] = addon if _is_libfx_check(check, group_map) else binary
        print(display(f"{check}: {len(addresses[check])} code edges"), file=sys.stderr)

    if zig_tests:
        def run_zig_test(item: tuple[int, str, pathlib.Path, list[str]]) -> tuple[str, pathlib.Path, set[int], bool]:
            idx, check_name, test_binary, argv = item
            sub = folder / f"zig-test-{idx}"
            sub.mkdir(parents=True, exist_ok=True)
            try:
                collect(sub)
                env = {
                    **os.environ,
                    "FX_SOUND": "0",
                    "FX_TEST_SHELL_PARITY_ALL_SHELLS": "1",
                    "FX_COVERAGE_DIR": str(sub.resolve()),
                }
                result = child_process.run(argv, cwd=root, timeout_s=CHECK_SECONDS, env=env)
                found = collect(sub)
                return check_name, test_binary, found, result.returncode == 0
            finally:
                shutil.rmtree(sub, ignore_errors=True)

        max_workers = workers if workers is not None else min(len(zig_tests), max(1, os.cpu_count() or 4))
        if max_workers <= 1 or len(zig_tests) == 1:
            results = [run_zig_test(item) for item in zig_tests]
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
                results = list(pool.map(run_zig_test, zig_tests))
        for check_name, test_binary, found, ok in results:
            if not ok:
                failed_set.add(check_name)
            addresses[check_name] = found
            check_binary[check_name] = test_binary
            print(display(f"{check_name}: {len(found)} code edges"), file=sys.stderr)

    by_binary: dict[pathlib.Path, set[int]] = {}
    for check in checks:
        by_binary.setdefault(check_binary[check], set()).update(addresses[check])
    files_by_binary = {
        bin_path: symbolize(bin_path, addrs) if addrs else {} for bin_path, addrs in by_binary.items()
    }

    return {
        "version": 1,
        "checks": {
            check: sorted(
                {path for address in addresses[check] for path in files_by_binary[check_binary[check]].get(address, ())}
            )
            for check in checks
        },
        "failed": [check for check in checks if check in failed_set],
    }


def merge(
    parts: list[dict[str, object]],
    groups: Iterable[select_checks.Group] = (),
    root: pathlib.Path = REPO_ROOT,
) -> dict[str, object]:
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

    # Derive `group:<name>` entries for groups whose measure is `{"e2e": ...}`
    # as the union of those E2E files' map entries, reading list files at run time.
    for group in groups:
        if group.measure is None or group.measure.kind != "e2e":
            continue
        key = f"group:{group.name}"
        if key in checks:
            raise MapError(f"{key} is already in a part")
        e2e_files = select_checks.resolve_e2e_measure(root, group.measure.value, source=group.name)
        e2e_keys = [f"e2e:{name}" for name in e2e_files]
        missing = [e2e_key for e2e_key in e2e_keys if e2e_key not in checks]
        if missing:
            print(display(f"{key}: omitted because map lacks {', '.join(missing)}"), file=sys.stderr)
            continue
        checks[key] = sorted({path for e2e_key in e2e_keys for path in checks[e2e_key]})

    return {"version": 1, "checks": dict(sorted(checks.items())), "failed": sorted(failed)}


def plan(
    manifest: list[dict[str, object]],
    files: list[str],
    seconds: int,
    groups: Iterable[select_checks.Group] = (),
) -> list[list[str]]:
    """Every end-to-end file (whole), every `measure.commands` or
    `measure.libfx` group, and every `measure.zig-test` group, packed into
    parallel jobs of about `seconds` each."""
    weights = {entry["file"]: int(entry["weight"]) for entry in manifest}
    missing = sorted(set(files) - set(weights))
    if missing:
        raise MapError(f"no run time in {select_checks.WEIGHTS} for {', '.join(missing)}")
    units: list[tuple[str, int]] = [(f"e2e:{name}", weights[name]) for name in files]
    for group in groups:
        if group.measure is None:
            continue
        if group.measure.kind in ("commands", "libfx"):
            units.append((f"group:{group.name}", group.seconds or select_checks.DEFAULT_GROUP_SECONDS))
        elif group.measure.kind == "zig-test":
            units.append((f"group:{group.name}", group.seconds or DEFAULT_ZIG_TEST_SECONDS))
    return select_checks.pack(units, seconds)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="coverage_map")
    commands = parser.add_subparsers(dest="command", required=True)
    plan_parser = commands.add_parser("plan")
    plan_parser.add_argument("--seconds", type=int, default=PLAN_SECONDS)
    plan_parser.add_argument("--groups-dir", type=pathlib.Path, default=REPO_ROOT / select_checks.GROUPS)
    run_parser = commands.add_parser("run")
    run_parser.add_argument("--binary", type=pathlib.Path, required=True)
    run_parser.add_argument("--libfx-binary", type=pathlib.Path)
    run_parser.add_argument("--fuzz-fx-binary", type=pathlib.Path)
    run_parser.add_argument("--fuzz-session-manager-binary", type=pathlib.Path)
    run_parser.add_argument("--workers", type=int)
    run_parser.add_argument("--folder", type=pathlib.Path, required=True)
    run_parser.add_argument("--out", type=pathlib.Path, required=True)
    run_parser.add_argument("--groups-dir", type=pathlib.Path, default=REPO_ROOT / select_checks.GROUPS)
    run_parser.add_argument("checks", nargs="+")
    merge_parser = commands.add_parser("merge")
    merge_parser.add_argument("--out", type=pathlib.Path, required=True)
    merge_parser.add_argument("--groups-dir", type=pathlib.Path, default=REPO_ROOT / select_checks.GROUPS)
    merge_parser.add_argument("parts", nargs="+", type=pathlib.Path)
    options = parser.parse_args(argv[1:])
    try:
        groups = select_checks.read_groups_dir(options.groups_dir)
        if options.command == "plan":
            manifest = json.loads((REPO_ROOT / select_checks.WEIGHTS).read_text(encoding="utf-8"))
            files = [path.split("/")[-1] for path in select_checks.checks_in(REPO_ROOT).values()]
            print(json.dumps([" ".join(job) for job in plan(manifest, files, options.seconds, groups)]))
            return 0
        if options.command == "run":
            result = run(
                options.binary,
                options.folder,
                options.checks,
                groups=groups,
                libfx_binary=options.libfx_binary,
                fuzz_fx_binary=options.fuzz_fx_binary,
                fuzz_session_manager_binary=options.fuzz_session_manager_binary,
                workers=options.workers,
            )
        else:
            result = merge([json.loads(part.read_text(encoding="utf-8")) for part in options.parts], groups=groups)
        options.out.write_text(json.dumps(result, indent=1) + "\n", encoding="utf-8")
    except (MapError, select_checks.SelectError, OSError, ValueError, KeyError) as error:
        print(display(f"coverage_map: {error}"), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
