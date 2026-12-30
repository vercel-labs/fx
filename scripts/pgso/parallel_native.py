"""Native driver and transformed unit-test runners for parallel PGSO qualification."""

from __future__ import annotations

import concurrent.futures
import contextlib
import dataclasses
import json
import pathlib
import shutil
import threading
import time
from collections.abc import Callable, Mapping, Sequence
from typing import Any

from scripts.pgso import unit_tests
from scripts.pgso.model import (
    PgsoError,
    checked_is_dir,
    checked_is_file,
    copy_file,
    make_folder,
    path_error,
    present,
    read_text,
    resolved,
    write_text_replacing,
)
from scripts.pgso.runner import PipelineCancelled, await_future, cancellation_epoch, emit_progress, error_with_notes
from scripts.pgso.toolchain import Toolchain

LINUX_TARGET = "x86_64-linux"
LINUX_UNIT_SHARD_COUNT = 5
# Each transformed unit-test build uses ~5 GB RAM during llvm-split + outliner;
# cap simultaneous shards at 2 on one host to avoid OOM on 16 GiB machines.
LINUX_UNIT_MAX_CONCURRENT = 2
NATIVE_ONLY_MODES = ("all", "driver", "unit-shard")


@dataclasses.dataclass(frozen=True)
class UnitTestCommand:
    """Build and run a transformed Linux test shard, not its import generator."""

    argv: tuple[str, ...]


@dataclasses.dataclass(frozen=True)
class NativeContext:
    repo_root: pathlib.Path
    output_dir: pathlib.Path
    target: str
    source_sha: str
    toolchain: Toolchain
    zig: str
    llvm_bin: pathlib.Path
    retry: bool = False
    update_channel: str = "stable"


def parse_linux_shard(text: str) -> tuple[int, int]:
    index, count = unit_tests.parse_shard(text)
    if count != LINUX_UNIT_SHARD_COUNT:
        raise PgsoError(
            f"Linux transformed unit tests require {LINUX_UNIT_SHARD_COUNT} shards, got {index}/{count}"
        )
    return (index, count)


def required_unit_shards(target: str) -> tuple[int, ...]:
    if target == LINUX_TARGET:
        return tuple(range(1, LINUX_UNIT_SHARD_COUNT + 1))
    return ()


def unit_shard_dir_name(index: int, count: int = LINUX_UNIT_SHARD_COUNT) -> str:
    return f"unit-tests-{index}of{count}"


def read_json_mapping(path: pathlib.Path, label: str) -> dict[str, object]:
    try:
        if not checked_is_file(path):
            raise PgsoError(f"{label} is missing: {path}")
        raw = read_text(path, label)
        payload = json.loads(raw)
    except OSError as error:
        raise PgsoError(f"could not read {label}: {path_error(path, error)}") from error
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PgsoError(f"invalid {label}: {path}: {error}") from error
    if not isinstance(payload, dict):
        raise PgsoError(f"{label} must be a JSON object: {path}")
    return payload


def remove_owned_dir(path: pathlib.Path, root: pathlib.Path) -> None:
    resolved_root = resolved(root, "parallel output root")
    resolved_path = resolved(path, "worker output")
    if resolved_path == resolved_root or resolved_root not in resolved_path.parents:
        raise PgsoError(f"refusing to remove path outside output root: {path}")
    if resolved_path != resolved_root / path.relative_to(root):
        raise PgsoError(f"refusing to remove symlinked path: {path}")
    try:
        if present(path):
            shutil.rmtree(path)
    except OSError as error:
        raise PgsoError(f"could not remove worker output: {path_error(path, error)}") from error


def _require_common_fields(
    payload: Mapping[str, object],
    label: str,
    *,
    expected_source_sha: str,
    expected_target: str,
    expected_zig_version: str,
    expected_llvm_version: str,
    expected_update_channel: str = "stable",
) -> None:
    if payload.get("schema_version") != 1:
        raise PgsoError(f"unsupported {label} schema_version")
    if payload.get("status") != "passed":
        raise PgsoError(f"{label} did not pass: status={payload.get('status')!r}")
    checks = (
        ("source_sha", expected_source_sha),
        ("target", expected_target),
        ("update_channel", expected_update_channel),
        ("zig_version", expected_zig_version),
        ("llvm_version", expected_llvm_version),
    )
    for key, expected in checks:
        actual = payload.get(key)
        if actual != expected:
            raise PgsoError(
                f"{label} {key} mismatch: expected {expected!r}, got {actual!r}"
            )


def driver_manifest_payload(
    *,
    target: str,
    source_sha: str,
    toolchain: Toolchain,
    elapsed_seconds: float,
    log_path: pathlib.Path,
    update_channel: str = "stable",
) -> dict[str, object]:
    return {
        "schema_version": 1,
        "kind": "driver",
        "status": "passed",
        "target": target,
        "source_sha": source_sha,
        "update_channel": update_channel,
        "zig_version": toolchain.zig_version,
        "llvm_version": toolchain.llvm_version,
        "elapsed_seconds": round(elapsed_seconds, 3),
        "log": str(log_path),
    }


def unit_shard_manifest_payload(
    *,
    shard_index: int,
    shard_count: int,
    target: str,
    source_sha: str,
    toolchain: Toolchain,
    summary: Mapping[str, object],
    elapsed_seconds: float,
    log_path: pathlib.Path,
    update_channel: str = "stable",
) -> dict[str, object]:
    return {
        "schema_version": 1,
        "kind": "unit-shard",
        "status": "passed",
        "shard_index": shard_index,
        "shard_count": shard_count,
        "shard": f"{shard_index}/{shard_count}",
        "target": target,
        "source_sha": source_sha,
        "update_channel": update_channel,
        "zig_version": toolchain.zig_version,
        "llvm_version": toolchain.llvm_version,
        "summary": dict(summary),
        "elapsed_seconds": round(elapsed_seconds, 3),
        "log": str(log_path),
    }


def combined_manifest_payload(
    *,
    target: str,
    source_sha: str,
    zig_version: str,
    llvm_version: str,
    unit_shards: Sequence[int],
    driver_manifest: pathlib.Path,
    unit_shard_manifests: Mapping[int, pathlib.Path],
    mode: str,
    update_channel: str = "stable",
) -> dict[str, object]:
    return {
        "schema_version": 1,
        "status": "passed",
        "target": target,
        "source_sha": source_sha,
        "update_channel": update_channel,
        "zig_version": zig_version,
        "llvm_version": llvm_version,
        "driver": "passed",
        "unit_shards": list(unit_shards),
        "mode": mode,
        "driver_manifest": str(driver_manifest),
        "unit_shard_manifests": {
            str(index): str(path) for index, path in sorted(unit_shard_manifests.items())
        },
    }


def verify_driver_manifest(
    path: pathlib.Path,
    *,
    expected_source_sha: str,
    expected_target: str,
    expected_zig_version: str,
    expected_llvm_version: str,
) -> dict[str, object]:
    payload = read_json_mapping(path, "driver test manifest")
    if payload.get("kind") != "driver":
        raise PgsoError(f"driver test manifest has invalid kind: {payload.get('kind')!r}")
    _require_common_fields(
        payload,
        "driver test manifest",
        expected_source_sha=expected_source_sha,
        expected_target=expected_target,
        expected_zig_version=expected_zig_version,
        expected_llvm_version=expected_llvm_version,
    )
    return payload


def verify_unit_shard_manifest(
    path: pathlib.Path,
    *,
    expected_index: int,
    expected_count: int = LINUX_UNIT_SHARD_COUNT,
    expected_source_sha: str,
    expected_target: str,
    expected_zig_version: str,
    expected_llvm_version: str,
) -> dict[str, object]:
    label = f"transformed unit-test shard {expected_index}/{expected_count} manifest"
    payload = read_json_mapping(path, label)
    if payload.get("kind") != "unit-shard":
        raise PgsoError(f"{label} has invalid kind: {payload.get('kind')!r}")
    if payload.get("shard_index") != expected_index or payload.get("shard_count") != expected_count:
        raise PgsoError(
            f"{label} shard mismatch: expected {expected_index}/{expected_count}, "
            f"got {payload.get('shard_index')!r}/{payload.get('shard_count')!r}"
        )
    if payload.get("shard") != f"{expected_index}/{expected_count}":
        raise PgsoError(f"{label} has invalid shard label: {payload.get('shard')!r}")
    _require_common_fields(
        payload,
        label,
        expected_source_sha=expected_source_sha,
        expected_target=expected_target,
        expected_zig_version=expected_zig_version,
        expected_llvm_version=expected_llvm_version,
    )
    summary = payload.get("summary")
    if not isinstance(summary, Mapping):
        raise PgsoError(f"{label} is missing summary")
    if summary.get("shard") != payload["shard"]:
        raise PgsoError(f"{label} summary shard mismatch")
    tests = summary.get("tests")
    if not isinstance(tests, Mapping):
        raise PgsoError(f"{label} is missing test counts")
    passed = tests.get("passed")
    failed = tests.get("failed")
    if isinstance(passed, bool) or not isinstance(passed, int) or passed <= 0:
        raise PgsoError(f"{label} passed test count must be positive: {passed!r}")
    if isinstance(failed, bool) or not isinstance(failed, int) or failed != 0:
        raise PgsoError(f"{label} failed test count must be 0: {failed!r}")
    return payload


def verify_combined_manifest(
    path: pathlib.Path,
    *,
    expected_source_sha: str,
    expected_target: str,
    expected_zig_version: str,
    expected_llvm_version: str,
) -> dict[str, object]:
    payload = read_json_mapping(path, "native tests manifest")
    _require_common_fields(
        payload,
        "native tests manifest",
        expected_source_sha=expected_source_sha,
        expected_target=expected_target,
        expected_zig_version=expected_zig_version,
        expected_llvm_version=expected_llvm_version,
    )
    if payload.get("driver") != "passed":
        raise PgsoError(f"native tests manifest driver status is not passed: {payload.get('driver')!r}")
    expected_shards = list(required_unit_shards(expected_target))
    if payload.get("unit_shards") != expected_shards:
        raise PgsoError(
            f"native tests manifest unit_shards mismatch: expected {expected_shards}, "
            f"got {payload.get('unit_shards')!r}"
        )
    return payload


def import_and_verify_native_tests(
    source_dir: pathlib.Path,
    dest_dir: pathlib.Path,
    *,
    expected_source_sha: str,
    expected_target: str,
    expected_zig_version: str,
    expected_llvm_version: str,
) -> dict[str, object]:
    if not checked_is_dir(source_dir):
        raise PgsoError(f"native tests directory does not exist: {source_dir}")
    combined_source = source_dir / "manifest.json"
    if present(combined_source):
        verify_combined_manifest(
            combined_source,
            expected_source_sha=expected_source_sha,
            expected_target=expected_target,
            expected_zig_version=expected_zig_version,
            expected_llvm_version=expected_llvm_version,
        )

    driver_src = source_dir / "driver" / "manifest.json"
    verify_driver_manifest(
        driver_src,
        expected_source_sha=expected_source_sha,
        expected_target=expected_target,
        expected_zig_version=expected_zig_version,
        expected_llvm_version=expected_llvm_version,
    )

    shards = required_unit_shards(expected_target)
    shard_sources: dict[int, pathlib.Path] = {}
    for index in shards:
        shard_src = source_dir / unit_shard_dir_name(index) / "manifest.json"
        verify_unit_shard_manifest(
            shard_src,
            expected_index=index,
            expected_count=LINUX_UNIT_SHARD_COUNT,
            expected_source_sha=expected_source_sha,
            expected_target=expected_target,
            expected_zig_version=expected_zig_version,
            expected_llvm_version=expected_llvm_version,
        )
        shard_sources[index] = shard_src

    make_folder(dest_dir, "native tests output directory")
    driver_dst = dest_dir / "driver" / "manifest.json"
    if resolved(driver_src, "driver source") != resolved(driver_dst, "driver destination"):
        make_folder(driver_dst.parent, "native driver manifest folder")
        copy_file(driver_src, driver_dst, "driver test manifest", "imported driver test manifest")

    shard_dests: dict[int, pathlib.Path] = {}
    for index, shard_src in shard_sources.items():
        shard_dst = dest_dir / unit_shard_dir_name(index) / "manifest.json"
        if resolved(shard_src, "shard source") != resolved(shard_dst, "shard destination"):
            make_folder(shard_dst.parent, f"native unit shard {index} folder")
            copy_file(
                shard_src,
                shard_dst,
                f"unit shard {index} manifest",
                f"imported unit shard {index} manifest",
            )
        shard_dests[index] = shard_dst

    combined = combined_manifest_payload(
        target=expected_target,
        source_sha=expected_source_sha,
        zig_version=expected_zig_version,
        llvm_version=expected_llvm_version,
        unit_shards=shards,
        driver_manifest=driver_dst,
        unit_shard_manifests=shard_dests,
        mode="imported",
    )
    write_text_replacing(
        dest_dir / "manifest.json",
        json.dumps(combined, indent=2, sort_keys=True) + "\n",
        "native tests manifest",
    )
    return combined


def run_driver_tests(
    ctx: NativeContext,
    *,
    worker_runner: Callable[..., Any],
    python_exe: str,
    logs_dir: pathlib.Path,
) -> pathlib.Path:
    driver_dir = ctx.output_dir / "driver"
    manifest_path = driver_dir / "manifest.json"
    if ctx.retry and present(manifest_path):
        try:
            verify_driver_manifest(
                manifest_path,
                expected_source_sha=ctx.source_sha,
                expected_target=ctx.target,
                expected_zig_version=ctx.toolchain.zig_version,
                expected_llvm_version=ctx.toolchain.llvm_version,
            )
            emit_progress("reusing verified driver test checkpoint")
            return manifest_path
        except PgsoError:
            pass

    if ctx.retry:
        remove_owned_dir(driver_dir, ctx.output_dir)
    make_folder(driver_dir, "driver tests output folder")
    log_path = logs_dir / "native-driver-tests.log"
    started = time.monotonic()
    rc = worker_runner(
        worker_name="native-driver",
        commands=(
            (
                python_exe,
                "-m",
                "unittest",
                "discover",
                "-s",
                "scripts/pgso/tests",
                "-v",
            ),
        ),
        log_path=log_path,
        install_e2e=False,
    )
    if rc != 0:
        raise PgsoError(f"PGSO driver tests failed with exit code {rc} (see {log_path})")
    payload = driver_manifest_payload(
        target=ctx.target,
        source_sha=ctx.source_sha,
        toolchain=ctx.toolchain,
        elapsed_seconds=time.monotonic() - started,
        log_path=log_path,
        update_channel=ctx.update_channel,
    )
    write_text_replacing(
        manifest_path,
        json.dumps(payload, indent=2, sort_keys=True) + "\n",
        "driver test manifest",
    )
    return manifest_path


def run_unit_test_shard(
    ctx: NativeContext,
    shard_index: int,
    *,
    shard_count: int = LINUX_UNIT_SHARD_COUNT,
    worker_runner: Callable[..., Any],
    python_exe: str,
    logs_dir: pathlib.Path,
) -> pathlib.Path:
    if ctx.target != LINUX_TARGET:
        raise PgsoError(f"transformed unit tests run only on {LINUX_TARGET}, not {ctx.target}")
    shard_name = unit_shard_dir_name(shard_index, shard_count)
    shard_dir = ctx.output_dir / shard_name
    manifest_path = shard_dir / "manifest.json"
    if ctx.retry and present(manifest_path):
        try:
            verify_unit_shard_manifest(
                manifest_path,
                expected_index=shard_index,
                expected_count=shard_count,
                expected_source_sha=ctx.source_sha,
                expected_target=ctx.target,
                expected_zig_version=ctx.toolchain.zig_version,
                expected_llvm_version=ctx.toolchain.llvm_version,
            )
            emit_progress(f"reusing verified unit-test shard {shard_index}/{shard_count} checkpoint")
            return manifest_path
        except PgsoError:
            pass

    if ctx.retry:
        remove_owned_dir(shard_dir, ctx.output_dir)
    make_folder(shard_dir, f"unit shard {shard_index} folder")
    run_output = shard_dir / "run"
    summary_file = run_output / "unit-summary.json"
    log_path = logs_dir / f"{shard_name}.log"
    started = time.monotonic()
    rc = worker_runner(
        worker_name=shard_name,
        commands=(
            (
                python_exe,
                "-c",
                (
                    "import pathlib; from scripts import unit_test_shards; "
                    "pathlib.Path('src/unit_test_files.zig').write_text("
                    "unit_test_shards.imports_text(unit_test_shards.test_files()), encoding='utf-8')"
                ),
            ),
            UnitTestCommand(
                argv=(
                    python_exe,
                    "-m",
                    "scripts.pgso",
                    "unit-tests",
                    "--llvm-bin",
                    str(ctx.llvm_bin),
                    "--output-dir",
                    str(run_output),
                    "--target",
                    ctx.target,
                    "--shard",
                    f"{shard_index}/{shard_count}",
                    "--update-channel",
                    ctx.update_channel,
                    "--zig",
                    ctx.zig,
                ),
            ),
        ),
        log_path=log_path,
        install_e2e=False,
    )
    if rc != 0:
        raise PgsoError(
            f"transformed unit-test shard {shard_index}/{shard_count} failed with exit code {rc} (see {log_path})"
        )
    summary = read_json_mapping(summary_file, f"unit shard {shard_index} summary")
    payload = unit_shard_manifest_payload(
        shard_index=shard_index,
        shard_count=shard_count,
        target=ctx.target,
        source_sha=ctx.source_sha,
        toolchain=ctx.toolchain,
        summary=summary,
        elapsed_seconds=time.monotonic() - started,
        log_path=log_path,
        update_channel=ctx.update_channel,
    )
    write_text_replacing(
        manifest_path,
        json.dumps(payload, indent=2, sort_keys=True) + "\n",
        f"unit shard {shard_index} manifest",
    )
    verify_unit_shard_manifest(
        manifest_path,
        expected_index=shard_index,
        expected_count=shard_count,
        expected_source_sha=ctx.source_sha,
        expected_target=ctx.target,
        expected_zig_version=ctx.toolchain.zig_version,
        expected_llvm_version=ctx.toolchain.llvm_version,
    )
    return manifest_path


def run_native_tests(
    ctx: NativeContext,
    *,
    workers: int,
    only: str = "all",
    shard: tuple[int, int] | None = None,
    worker_runner: Callable[..., Any],
    python_exe: str,
    logs_dir: pathlib.Path,
    peak_tracker: Any = None,
    completed_driver: pathlib.Path | None = None,
) -> dict[str, object]:
    if only not in NATIVE_ONLY_MODES:
        raise PgsoError(f"unsupported native-tests mode: {only}")
    make_folder(ctx.output_dir, "native tests output directory")
    make_folder(logs_dir, "native tests logs directory")

    def driver_result() -> pathlib.Path:
        if completed_driver is not None:
            verify_driver_manifest(
                completed_driver,
                expected_source_sha=ctx.source_sha,
                expected_target=ctx.target,
                expected_zig_version=ctx.toolchain.zig_version,
                expected_llvm_version=ctx.toolchain.llvm_version,
            )
            return completed_driver
        return run_driver_tests(ctx, worker_runner=worker_runner, python_exe=python_exe, logs_dir=logs_dir)

    if only == "driver":
        return read_json_mapping(driver_result(), "driver test manifest")

    if only == "unit-shard":
        if shard is None:
            raise PgsoError("--shard is required with --only unit-shard")
        manifest = run_unit_test_shard(
            ctx,
            shard[0],
            shard_count=shard[1],
            worker_runner=worker_runner,
            python_exe=python_exe,
            logs_dir=logs_dir,
        )
        return read_json_mapping(manifest, "unit shard manifest")

    unit_indices = required_unit_shards(ctx.target)
    unit_manifests: dict[int, pathlib.Path] = {}
    errors: list[str] = []

    if not unit_indices:
        driver_manifest = driver_result()
    else:
        max_native_workers = max(1, min(workers, LINUX_UNIT_MAX_CONCURRENT))
        driver_manifest: pathlib.Path | None = None
        emit_progress(
            f"running native driver tests and {len(unit_indices)} transformed unit-test shards "
            f"(native concurrency={max_native_workers})"
        )

        def tracked() -> contextlib.AbstractContextManager[None]:
            return peak_tracker.track() if peak_tracker is not None else contextlib.nullcontext()

        cancel_event = threading.Event()
        start_epoch = cancellation_epoch()

        def is_cancelled() -> bool:
            return cancel_event.is_set() or cancellation_epoch() != start_epoch

        def run_driver_task() -> pathlib.Path:
            if is_cancelled():
                raise PipelineCancelled("native driver cancelled")
            try:
                with tracked():
                    return driver_result()
            except PipelineCancelled:
                cancel_event.set()
                raise

        def run_shard_task(index: int) -> pathlib.Path:
            if is_cancelled():
                raise PipelineCancelled(f"native unit-shard {index}/{LINUX_UNIT_SHARD_COUNT} cancelled")
            try:
                with tracked():
                    return run_unit_test_shard(
                        ctx,
                        index,
                        shard_count=LINUX_UNIT_SHARD_COUNT,
                        worker_runner=worker_runner,
                        python_exe=python_exe,
                        logs_dir=logs_dir,
                    )
            except PipelineCancelled:
                cancel_event.set()
                raise

        # Share one bounded pool for driver + unit shards so total concurrent jobs
        # never exceed `min(workers, LINUX_UNIT_MAX_CONCURRENT)`.
        native_pool = concurrent.futures.ThreadPoolExecutor(max_workers=max_native_workers)
        try:
            driver_future = native_pool.submit(run_driver_task)
            unit_futures = {
                index: native_pool.submit(run_shard_task, index)
                for index in unit_indices
            }
            try:
                driver_manifest = await_future(driver_future)
            except PipelineCancelled:
                raise
            except (OSError, PgsoError) as error:
                errors.append(f"driver: {error_with_notes(error)}")
            for index, future in unit_futures.items():
                try:
                    unit_manifests[index] = await_future(future)
                except PipelineCancelled:
                    raise
                except (OSError, PgsoError) as error:
                    errors.append(f"unit-shard {index}/{LINUX_UNIT_SHARD_COUNT}: {error_with_notes(error)}")
        except BaseException:
            cancel_event.set()
            native_pool.shutdown(wait=True, cancel_futures=True)
            raise
        else:
            native_pool.shutdown(wait=True)

        if errors or driver_manifest is None:
            raise PgsoError("native tests failed: " + "; ".join(errors))

    combined = combined_manifest_payload(
        target=ctx.target,
        source_sha=ctx.source_sha,
        zig_version=ctx.toolchain.zig_version,
        llvm_version=ctx.toolchain.llvm_version,
        unit_shards=unit_indices,
        driver_manifest=driver_manifest,
        unit_shard_manifests=unit_manifests,
        mode="local",
        update_channel=ctx.update_channel,
    )
    combined_path = ctx.output_dir / "manifest.json"
    write_text_replacing(
        combined_path,
        json.dumps(combined, indent=2, sort_keys=True) + "\n",
        "native tests manifest",
    )
    verify_combined_manifest(
        combined_path,
        expected_source_sha=ctx.source_sha,
        expected_target=ctx.target,
        expected_zig_version=ctx.toolchain.zig_version,
        expected_llvm_version=ctx.toolchain.llvm_version,
    )
    return combined
