"""Verify and execute a cross-compiled unit test bundle (`zig build install-test-bundle`).

On every shard, this module:
1. Generates runtime-balanced shard filter files from `scripts/unit_test_shards.py`
   (zero compile cost weight because the test binary is already compiled once).
2. Runs the fail-closed 3-set proof against the actual compiled `fx-test` binary:
   - pairwise disjointness across shards,
   - exact union equal to `--list-tests` of the binary, and
   - compiled test count >= the named test count in `src/`.
3. Executes `fx-test` (and every `other` binary from `manifest.json` on shard 0)
   with `TMUX` and `TMUX_PANE` removed and `TMUX_TMPDIR=.zig-cache`, matching
   `build_test_env.zig`, and verifies the runner's `matched=N` summary matches
   the proved shard size with zero failures, leaks, or logged errors.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass

from scripts import child_process, unit_test_shards, zig_imports

SUMMARY_RE = re.compile(
    r"^ci_test_runner: matched=(\d+) passed=(\d+) skipped=(\d+) failed=(\d+) leaks=(\d+) log_errors=(\d+)$",
    re.MULTILINE,
)


class BundleError(Exception):
    pass


@dataclass(frozen=True)
class ShardProof:
    all_tests: frozenset[str]
    shard_sets: tuple[frozenset[str], ...]
    shard_excludes: tuple[frozenset[str], ...] = ()


@dataclass(frozen=True)
class RunnerSummary:
    matched: int
    passed: int
    skipped: int
    failed: int
    leaks: int
    log_errors: int


def clean_tmux_env(base_env: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    env.pop("TMUX", None)
    env.pop("TMUX_PANE", None)
    env["TMUX_TMPDIR"] = ".zig-cache"
    return env


def parse_summary(text: str) -> RunnerSummary:
    matches = list(SUMMARY_RE.finditer(text))
    if not matches:
        raise BundleError("ci_test_runner output is missing its final summary line")
    m = matches[-1]
    return RunnerSummary(
        matched=int(m.group(1)),
        passed=int(m.group(2)),
        skipped=int(m.group(3)),
        failed=int(m.group(4)),
        leaks=int(m.group(5)),
        log_errors=int(m.group(6)),
    )


def _list_tests(
    fx_test: pathlib.Path,
    filter_file: pathlib.Path | None = None,
    *,
    exclude_file: pathlib.Path | None = None,
    cwd: pathlib.Path | None = None,
) -> list[str]:
    argv = [str(fx_test), "--list-tests"]
    if exclude_file is not None:
        argv.extend(["--exclude-file", str(exclude_file)])
    if filter_file is not None:
        argv.extend(["--filter-file", str(filter_file)])
    proc = child_process.run(argv, timeout_s=120.0, cwd=cwd, text=True, check=False)
    if proc.returncode != 0:
        detail = proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}"
        raise BundleError(f"{fx_test} --list-tests failed: {detail}")
    return [line for line in proc.stdout.splitlines() if line]


def expected_named_tests() -> frozenset[str]:
    """Every named unit test expected in fx-test from src/, as Zig names them."""
    names = unit_test_shards.test_names()
    return frozenset(
        unit_test_shards.test_name_prefix(namespace) + description
        for namespace, descriptions in names.items()
        for description in descriptions
    )


def _match_expected_named(
    union_named: set[str],
    expected_named: frozenset[str],
) -> tuple[set[str], set[str]]:
    """Match compiled named tests against `expected_named` (`<namespace>.test.<desc>`).

    Zig names a top-level test `<namespace>.test.<desc>` and a test inside a
    nested container `<namespace>.<Container>.test.<desc>`. A compiled test
    matches an expected `<namespace>.test.<desc>` when the descriptions match
    and its container equals `<namespace>` or starts with `<namespace>.`.
    Returns `(missing_expected, unexpected_compiled)`."""
    by_desc: dict[str, list[tuple[str, str]]] = {}
    for exp in expected_named:
        ns, sep, desc = exp.partition(".test.")
        if sep:
            by_desc.setdefault(desc, []).append((ns, exp))
    for entries in by_desc.values():
        entries.sort(key=lambda item: -len(item[0]))

    matched_expected: set[str] = set()
    unexpected: set[str] = set()
    for name in union_named:
        if name in expected_named:
            matched_expected.add(name)
            continue
        container, sep, desc = name.partition(".test.")
        found_exp: str | None = None
        if sep:
            for ns, exp in by_desc.get(desc, ()):
                if container == ns or container.startswith(ns + "."):
                    found_exp = exp
                    break
        if found_exp is not None:
            matched_expected.add(found_exp)
        else:
            unexpected.add(name)

    missing = set(expected_named) - matched_expected
    return missing, unexpected


def verify_shard_binaries(
    shard_binaries: list[pathlib.Path],
    *,
    expected_named: frozenset[str],
    cwd: pathlib.Path | None = None,
) -> ShardProof:
    """Fail-closed 3-set proof across pre-sharded Mach-O/ELF `fx-test` binaries:
    1. Pairwise disjointness of all named tests across shard binaries, and
       lowest-shard ownership of every unnamed test (so every unnamed test
       compiled into any shard runs exactly once, in the lowest shard that
       holds it, with duplicates excluded via `--exclude-file`).
    2. Exact named-test union equals every named test in src/ (zero dropped,
       zero extra), allowing struct-nested `<namespace>.<Container>.test.<desc>`
       Zig names, and full union equals the raw union across all shards
       (named + all unnamed).
    3. Total compiled test count >= len(expected_named)."""
    if not shard_binaries:
        raise BundleError("at least one shard binary is required")
    shard_sets: list[frozenset[str]] = []
    shard_excludes: list[frozenset[str]] = []
    raw_union_all: set[str] = set()
    union_named: set[str] = set()
    seen_unnamed: set[str] = set()
    assigned_union: set[str] = set()
    for idx, binary in enumerate(shard_binaries):
        if not binary.is_file():
            raise BundleError(f"missing shard test binary: {binary}")
        listed = _list_tests(binary, cwd=cwd)
        if len(listed) != len(set(listed)):
            raise BundleError(f"shard binary {binary} --list-tests reported duplicate test names")
        current = frozenset(listed)
        raw_union_all |= current
        current_named = {name for name in current if ".test." in name}
        current_unnamed = current - current_named
        overlap = union_named & current_named
        if overlap:
            sample = sorted(overlap)[:5]
            raise BundleError(f"shard {idx} ({binary.name}) overlaps earlier shard(s) on {len(overlap)} test(s): {sample}")
        owned_unnamed = current_unnamed - seen_unnamed
        excluded_unnamed = current_unnamed & seen_unnamed
        seen_unnamed |= current_unnamed
        union_named |= current_named
        owned = frozenset(current_named | owned_unnamed)
        if assigned_union & owned:
            sample = sorted(assigned_union & owned)[:5]
            raise BundleError(f"shard {idx} ({binary.name}) overlaps assigned test(s): {sample}")
        assigned_union |= owned
        shard_sets.append(owned)
        shard_excludes.append(frozenset(excluded_unnamed))

    missing, extra = _match_expected_named(union_named, expected_named)
    if missing:
        sample = sorted(missing)[:5]
        raise BundleError(f"shard binaries are missing {len(missing)} named test(s) from src/: {sample}")
    if extra:
        sample = sorted(extra)[:5]
        raise BundleError(f"shard binaries contain {len(extra)} unexpected named test(s): {sample}")
    if assigned_union != raw_union_all:
        dropped = sorted(raw_union_all - assigned_union)[:5]
        raise BundleError(f"shard partition dropped {len(raw_union_all - assigned_union)} compiled test(s): {dropped}")
    if sum(len(s) for s in shard_sets) != len(raw_union_all):
        raise BundleError("shard partition is not pairwise disjoint across all compiled tests")
    if len(raw_union_all) < len(expected_named):
        raise BundleError(
            f"shard binaries compiled {len(raw_union_all)} tests, fewer than the {len(expected_named)} named tests in src/"
        )
    return ShardProof(
        all_tests=frozenset(raw_union_all),
        shard_sets=tuple(shard_sets),
        shard_excludes=tuple(shard_excludes),
    )


def verify_shards(
    fx_test: pathlib.Path,
    filter_files: list[pathlib.Path],
    *,
    expected_named_count: int,
    cwd: pathlib.Path | None = None,
) -> ShardProof:
    if not filter_files:
        raise BundleError("at least one shard filter file is required")
    all_list = _list_tests(fx_test, cwd=cwd)
    if len(all_list) != len(set(all_list)):
        seen: set[str] = set()
        dups = [name for name in all_list if name in seen or seen.add(name)]
        raise BundleError(f"fx-test --list-tests reported duplicate test name(s): {dups[:5]}")
    all_set = frozenset(all_list)
    if len(all_set) < expected_named_count:
        raise BundleError(
            f"fx-test compiled {len(all_set)} tests, fewer than the {expected_named_count} named tests in src/"
        )

    shard_sets: list[frozenset[str]] = []
    union: set[str] = set()
    for idx, filter_file in enumerate(filter_files):
        listed = _list_tests(fx_test, filter_file, cwd=cwd)
        if len(listed) != len(set(listed)):
            raise BundleError(f"shard {idx} --list-tests reported duplicate test names")
        current = frozenset(listed)
        overlap = union & current
        if overlap:
            sample = sorted(overlap)[:5]
            raise BundleError(f"shard {idx} overlaps earlier shard(s) on {len(overlap)} test(s): {sample}")
        union |= current
        shard_sets.append(current)

    missing = all_set - union
    if missing:
        sample = sorted(missing)[:5]
        raise BundleError(f"shards are missing {len(missing)} test(s) from fx-test: {sample}")
    extra = union - all_set
    if extra:
        sample = sorted(extra)[:5]
        raise BundleError(f"shards reported {len(extra)} test(s) not in fx-test --list-tests: {sample}")

    return ShardProof(all_tests=all_set, shard_sets=tuple(shard_sets))


UNNAMED_TEST_RE = re.compile(r"\.test_\d+$")


def write_shard_filter_files(
    out_dir: pathlib.Path,
    shard_count: int,
    *,
    fx_test: pathlib.Path | None = None,
    cwd: pathlib.Path | None = None,
) -> tuple[list[pathlib.Path], int]:
    files = unit_test_shards.test_files()
    weights = unit_test_shards.read_weights()
    shard_values: list[list[str]] = []
    for index in range(shard_count):
        values = unit_test_shards.filters(
            files,
            index,
            shard_count,
            weights,
            compile_seconds_per_test=0.0,
        )
        if not values:
            raise BundleError(f"shard {index}/{shard_count} received no filters")
        shard_values.append(values)

    # Unnamed `test { ... }` import blocks (e.g. `main.test_0`, `unit_test_files.test_0`)
    # have no `.test.` name prefix; assign any not already matched by a folder prefix
    # deterministically to shard 0 so every compiled test runs once. Named tests that
    # fail to match remain unmatched so verify_shards fails closed.
    if fx_test is not None:
        all_filters = [flt for values in shard_values for flt in values]
        for test_name in _list_tests(fx_test, cwd=cwd):
            if any(flt in test_name for flt in all_filters):
                continue
            if UNNAMED_TEST_RE.search(test_name):
                shard_values[0].append(test_name)

    filter_files: list[pathlib.Path] = []
    for index, values in enumerate(shard_values):
        path = out_dir / f"shard-{index}.filters"
        path.write_text("\n".join(values) + "\n", encoding="utf-8")
        filter_files.append(path)
    return filter_files, sum(files.values())


def _run_binary(
    argv: list[str],
    *,
    env: dict[str, str],
    cwd: pathlib.Path | None,
    timeout_s: float = 2400.0,
) -> RunnerSummary:
    child_process.check_time_limit(timeout_s)
    # Keep stdin as an open idle pipe (matching `zig build --listen=-`), because
    # `/dev/null` or an EOF pipe makes `poll(0)` return immediately and causes
    # TUI render tests that check for pending stdin input to abort frames.
    r_fd, w_fd = os.pipe()
    chunks: list[str] = []
    pending = ""

    def emit_stderr(chunk: str | bytes) -> None:
        nonlocal pending
        assert isinstance(chunk, str)
        chunks.append(chunk)
        lines = (pending + chunk).split("\n")
        pending = lines.pop()
        if lines:
            for line in lines:
                print(zig_imports.display(line), file=sys.stderr)
            sys.stderr.flush()

    try:
        with child_process.started(
            argv,
            env=env,
            cwd=cwd,
            stdin=r_fd,
            stdout=None,
            stderr=subprocess.PIPE,
            text=True,
        ) as child:
            child.read("stderr", emit_stderr)
            try:
                ended = child.wait(timeout_s)
            finally:
                try:
                    child.finish()
                finally:
                    if pending:
                        print(zig_imports.display(pending), file=sys.stderr)
                        sys.stderr.flush()
                        pending = ""
            status = child.process.returncode
    finally:
        os.close(r_fd)
        os.close(w_fd)
    if not ended:
        raise BundleError(f"{argv[0]} timed out after {timeout_s:g}s")
    if status != 0:
        raise BundleError(f"{argv[0]} exited with status {status}")
    summary = parse_summary("".join(chunks))
    if summary.failed != 0 or summary.leaks != 0 or summary.log_errors != 0:
        raise BundleError(
            f"{argv[0]} reported failed={summary.failed} leaks={summary.leaks} log_errors={summary.log_errors}"
        )
    return summary


def run_bundle_shard(
    *,
    bundle_dir: pathlib.Path,
    shard_index: int,
    filter_files: list[pathlib.Path],
    expected_named_count: int,
    timeout_seconds: int,
    cwd: pathlib.Path | None = None,
) -> ShardProof:
    fx_test = bundle_dir / "fx-test"
    if not fx_test.is_file():
        raise BundleError(f"missing test binary: {fx_test}")
    if not 0 <= shard_index < len(filter_files):
        raise BundleError(f"shard index {shard_index} out of range for {len(filter_files)} shard(s)")

    proof = verify_shards(fx_test, filter_files, expected_named_count=expected_named_count, cwd=cwd)
    print(
        f"3-set proof passed: all={len(proof.all_tests)} (>= {expected_named_count} named), "
        + ", ".join(f"shard[{i}]={len(s)}" for i, s in enumerate(proof.shard_sets)),
        flush=True,
    )

    env = clean_tmux_env()
    cache_dir = (cwd or pathlib.Path.cwd()) / ".zig-cache"
    cache_dir.mkdir(exist_ok=True)

    if shard_index == 0:
        manifest_path = bundle_dir / "manifest.json"
        if not manifest_path.is_file():
            raise BundleError(f"missing bundle manifest: {manifest_path}")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        other_names = manifest.get("other")
        if not isinstance(other_names, list) or not all(isinstance(n, str) and n for n in other_names):
            raise BundleError(f"invalid manifest other list in {manifest_path}")
        for name in other_names:
            other_bin = bundle_dir / "other" / name
            if not other_bin.is_file():
                raise BundleError(f"missing test-other binary listed in manifest: {other_bin}")
            print(f"=== Running test-other binary: {name} ===", flush=True)
            _run_binary([str(other_bin), "--test-timeout", str(timeout_seconds)], env=env, cwd=cwd)

    expected_here = len(proof.shard_sets[shard_index])
    print(
        f"=== Running fx-test shard {shard_index + 1}/{len(filter_files)} ({expected_here} tests) ===",
        flush=True,
    )
    summary = _run_binary(
        [
            str(fx_test),
            "--filter-file",
            str(filter_files[shard_index]),
            "--test-timeout",
            str(timeout_seconds),
        ],
        env=env,
        cwd=cwd,
    )
    if summary.matched != expected_here:
        raise BundleError(
            f"fx-test shard {shard_index} matched {summary.matched} tests, expected {expected_here} from --list-tests"
        )
    return proof


def _run_shard_binary_with_excludes(
    *,
    binary: pathlib.Path,
    expected_set: frozenset[str],
    excludes: frozenset[str],
    timeout_seconds: int,
    env: dict[str, str],
    cwd: pathlib.Path | None,
    label: str,
) -> RunnerSummary:
    with tempfile.TemporaryDirectory(prefix="fx-unit-excludes-") as tmp:
        exclude_file: pathlib.Path | None = None
        if excludes:
            exclude_file = pathlib.Path(tmp) / f"{binary.name}.excludes"
            exclude_file.write_text("\n".join(sorted(excludes)) + "\n", encoding="utf-8")
        selected = _list_tests(binary, exclude_file=exclude_file, cwd=cwd)
        if frozenset(selected) != expected_set or len(selected) != len(expected_set):
            raise BundleError(
                f"{binary.name} --exclude-file selected {len(selected)} test(s), expected {len(expected_set)}"
            )
        argv = [str(binary), "--test-timeout", str(timeout_seconds)]
        if exclude_file is not None:
            argv.extend(["--exclude-file", str(exclude_file)])
        print(f"=== Running {label} ({len(expected_set)} tests) ===", flush=True)
        summary = _run_binary(argv, env=env, cwd=cwd)
        if summary.matched != len(expected_set):
            raise BundleError(
                f"{binary.name} matched {summary.matched} tests, expected {len(expected_set)} from --list-tests"
            )
        return summary


def run_sharded_binaries_shard(
    *,
    bundle_dir: pathlib.Path,
    shard_index: int,
    shard_binaries: list[pathlib.Path],
    expected_named: frozenset[str],
    timeout_seconds: int,
    cwd: pathlib.Path | None = None,
) -> ShardProof:
    if not 0 <= shard_index < len(shard_binaries):
        raise BundleError(f"shard index {shard_index} out of range for {len(shard_binaries)} shard(s)")

    proof = verify_shard_binaries(shard_binaries, expected_named=expected_named, cwd=cwd)
    print(
        f"3-set proof passed: all={len(proof.all_tests)} (== {len(expected_named)} named + {len(proof.all_tests) - len(expected_named)} unnamed), "
        + ", ".join(f"shard[{i}]={len(s)}" for i, s in enumerate(proof.shard_sets)),
        flush=True,
    )

    env = clean_tmux_env()
    cache_dir = (cwd or pathlib.Path.cwd()) / ".zig-cache"
    cache_dir.mkdir(exist_ok=True)

    if shard_index == 0:
        manifest_path = bundle_dir / "manifest.json"
        if not manifest_path.is_file():
            raise BundleError(f"missing bundle manifest: {manifest_path}")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        other_names = manifest.get("other")
        if not isinstance(other_names, list) or not all(isinstance(n, str) and n for n in other_names):
            raise BundleError(f"invalid manifest other list in {manifest_path}")
        for name in other_names:
            other_bin = bundle_dir / "other" / name
            if not other_bin.is_file():
                raise BundleError(f"missing test-other binary listed in manifest: {other_bin}")
            print(f"=== Running test-other binary: {name} ===", flush=True)
            _run_binary([str(other_bin), "--test-timeout", str(timeout_seconds)], env=env, cwd=cwd)

    binary = shard_binaries[shard_index]
    _run_shard_binary_with_excludes(
        binary=binary,
        expected_set=proof.shard_sets[shard_index],
        excludes=proof.shard_excludes[shard_index],
        timeout_seconds=timeout_seconds,
        env=env,
        cwd=cwd,
        label=f"{binary.name} shard {shard_index + 1}/{len(shard_binaries)}",
    )
    return proof


def build_shard_filters(shard_index: int, build_count: int) -> list[str]:
    """Return `-Dtest-filter=...` flags for build shard `shard_index` of
    `build_count`, balanced strictly by test count (`run_seconds=None`) so
    every Linux cross-compile shard stays near 3.1k tests and under 10 GiB RAM."""
    if build_count < 1:
        raise BundleError("build_count must be at least 1")
    if not 0 <= shard_index < build_count:
        raise BundleError(f"build shard index {shard_index} out of range for {build_count}")
    files = unit_test_shards.test_files()
    groups = unit_test_shards.plan(files, build_count, run_seconds=None)[shard_index]
    if not groups:
        raise BundleError(f"build shard {shard_index}/{build_count} received no groups")
    return [f"-Dtest-filter={unit_test_shards.filter_of(g)}" for g in groups]


def pack_run_shards(build_count: int, run_count: int) -> list[list[int]]:
    """Pack the `build_count` test-count-balanced build shards into `run_count`
    macOS run shards greedily by measured run time (`unit_test_weights.json`)."""
    if build_count < 1 or run_count < 1:
        raise BundleError("build_count and run_count must be at least 1")
    files = unit_test_shards.test_files()
    weights = unit_test_shards.read_weights()
    build_groups = unit_test_shards.plan(files, build_count, run_seconds=None)
    scored = [
        (idx, sum(weights.get(g, 0.0) for g in groups))
        for idx, groups in enumerate(build_groups)
    ]
    bins: list[list[int]] = [[] for _ in range(run_count)]
    totals = [0.0] * run_count
    for idx, sec in sorted(scored, key=lambda item: (-item[1], item[0])):
        target = totals.index(min(totals))
        bins[target].append(idx)
        totals[target] += sec
    return [sorted(b) for b in bins]


def run_sharded_bundle(
    *,
    bundle_dir: pathlib.Path,
    build_count: int,
    run_shard: int,
    run_count: int,
    timeout_seconds: int,
    cwd: pathlib.Path | None = None,
) -> ShardProof:
    if not 0 <= run_shard < run_count:
        raise BundleError(f"run shard {run_shard} out of range for {run_count}")
    shard_binaries = [bundle_dir / "shards" / f"fx-test-{i}" for i in range(build_count)]
    expected = expected_named_tests()
    proof = verify_shard_binaries(shard_binaries, expected_named=expected, cwd=cwd)
    assignment = pack_run_shards(build_count, run_count)
    assigned = assignment[run_shard]
    print(
        f"3-set proof passed: all={len(proof.all_tests)} "
        f"(== {len(expected)} named + {len(proof.all_tests) - len(expected)} unnamed), "
        f"run shard {run_shard + 1}/{run_count} assigned build shards {assigned}",
        flush=True,
    )

    env = clean_tmux_env()
    cache_dir = (cwd or pathlib.Path.cwd()) / ".zig-cache"
    cache_dir.mkdir(exist_ok=True)

    if run_shard == 0:
        manifest_path = bundle_dir / "manifest.json"
        if not manifest_path.is_file():
            raise BundleError(f"missing bundle manifest: {manifest_path}")
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        other_names = manifest.get("other")
        if not isinstance(other_names, list) or not all(isinstance(n, str) and n for n in other_names):
            raise BundleError(f"invalid manifest other list in {manifest_path}")
        for name in other_names:
            other_bin = bundle_dir / "other" / name
            if not other_bin.is_file():
                raise BundleError(f"missing test-other binary listed in manifest: {other_bin}")
            print(f"=== Running test-other binary: {name} ===", flush=True)
            _run_binary([str(other_bin), "--test-timeout", str(timeout_seconds)], env=env, cwd=cwd)

    for build_idx in assigned:
        binary = shard_binaries[build_idx]
        _run_shard_binary_with_excludes(
            binary=binary,
            expected_set=proof.shard_sets[build_idx],
            excludes=proof.shard_excludes[build_idx],
            timeout_seconds=timeout_seconds,
            env=env,
            cwd=cwd,
            label=binary.name,
        )
    return proof


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify and run cross-compiled unit test bundle shards.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_bf = sub.add_parser("build-filters")
    p_bf.add_argument("--shard", type=int, required=True)
    p_bf.add_argument("--count", type=int, required=True)

    p_rs = sub.add_parser("run-sharded")
    p_rs.add_argument("--bundle", type=pathlib.Path, required=True)
    p_rs.add_argument("--build-count", type=int, required=True)
    p_rs.add_argument("--run-shard", type=int, required=True)
    p_rs.add_argument("--run-count", type=int, required=True)
    p_rs.add_argument("--timeout", type=int, default=600)

    for name in ("verify", "run"):
        p = sub.add_parser(name)
        p.add_argument("--bundle", type=pathlib.Path, required=True)
        p.add_argument("--count", type=int, required=True)
        p.add_argument(
            "--shard-binary",
            action="append",
            type=pathlib.Path,
            default=None,
            help="Explicit per-shard fx-test binary (repeatable, in shard order 0..count-1).",
        )
        if name == "run":
            p.add_argument("--shard", type=int, required=True)
            p.add_argument("--timeout", type=int, default=600)

    args = parser.parse_args(argv)
    try:
        if args.cmd == "build-filters":
            for flag in build_shard_filters(args.shard, args.count):
                print(flag)
            return 0
        if args.cmd == "run-sharded":
            run_sharded_bundle(
                bundle_dir=args.bundle,
                build_count=args.build_count,
                run_shard=args.run_shard,
                run_count=args.run_count,
                timeout_seconds=args.timeout,
            )
            return 0
        if args.shard_binary:
            if len(args.shard_binary) != args.count:
                raise BundleError(f"expected {args.count} --shard-binary paths, got {len(args.shard_binary)}")
            expected = expected_named_tests()
            if args.cmd == "verify":
                proof = verify_shard_binaries(args.shard_binary, expected_named=expected)
                print(
                    f"3-set proof passed: all={len(proof.all_tests)} (== {len(expected)} named + {len(proof.all_tests) - len(expected)} unnamed), "
                    + ", ".join(f"shard[{i}]={len(s)}" for i, s in enumerate(proof.shard_sets)),
                    flush=True,
                )
            else:
                run_sharded_binaries_shard(
                    bundle_dir=args.bundle,
                    shard_index=args.shard,
                    shard_binaries=args.shard_binary,
                    expected_named=expected,
                    timeout_seconds=args.timeout,
                )
            return 0

        with tempfile.TemporaryDirectory(prefix="fx-unit-shards-") as tmp:
            fx_test = args.bundle / "fx-test"
            filter_files, expected_named = write_shard_filter_files(pathlib.Path(tmp), args.count, fx_test=fx_test)
            if args.cmd == "verify":
                proof = verify_shards(fx_test, filter_files, expected_named_count=expected_named)
                print(
                    f"3-set proof passed: all={len(proof.all_tests)} (>= {expected_named} named), "
                    + ", ".join(f"shard[{i}]={len(s)}" for i, s in enumerate(proof.shard_sets)),
                    flush=True,
                )
            else:
                run_bundle_shard(
                    bundle_dir=args.bundle,
                    shard_index=args.shard,
                    filter_files=filter_files,
                    expected_named_count=expected_named,
                    timeout_seconds=args.timeout,
                )
    except BundleError as err:
        zig_imports.show_error("ci_unit_bundle", err)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
