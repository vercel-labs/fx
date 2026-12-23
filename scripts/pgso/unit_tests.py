"""Linux only: fx's Zig unit tests, run on code that went through the PGSO transforms.

The fx candidate's only behavior check is the E2E corpus. This step builds the
unit test executable (`zig build install-test`) through the candidate's IR
passes, outliners, and code generation, without a profile, and runs it.
Every function is marked `minsize` and `cold` first, so the size-only paths,
the AArch64 homogeneous prologue and epilogue, and both outliners (including
the x86_64 `conservative-pgo` MachineOutliner) reach as much code as they can.
The executable is relinked with Zig's own link of the control test executable,
the way scripts/pgso/linux.py relinks the fx candidate.
"""
from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import re
import sys
from collections.abc import Sequence

from scripts import unit_test_shards
from scripts.pgso import linux
from scripts.pgso.model import PgsoError, checked_is_file, copy_notes, write_text_replacing
from scripts.pgso.pipeline import (
    PROFILE_PREPARATION_PASSES,
    ArtifactSpec,
    PipelinePaths,
    _outline_and_check,
    _require_bitcode_header,
    _require_nonempty_file,
    _rewrite_outliner_input,
    build_control,
    candidate_object_argv,
    cleanup_outlined_ir_argv,
    emit_bitcode,
    emit_candidate_object,
    rewrite_sparse_constants,
    run_with_outliner_suffix_fallback,
    run_with_zeroext_i16,
    zeroext_i16_evidence,
)
from scripts.pgso.runner import display_line, error_with_notes, run_checked, show
from scripts.pgso.toolchain import Toolchain

SELECTOR = "unit_tests"
TARGETS = (linux.ARM64.TARGET, linux.X86_64.TARGET)
# One IR outliner run over the whole unit test module needs more memory than
# a 16 GB Linux runner has. Each of four parts needs under 5 GB.
OUTLINE_PARTS = 4

# The fx candidate's profile-use passes without the profile, after every
# function is marked `minsize` and `cold` so x86_64 `conservative-pgo`
# MachineOutliner outlines the transformed unit tests too.
OPTIMIZE_FLAGS = (
    "-force-attribute=minsize",
    "-force-attribute=cold",
    f"-passes=forceattrs,{PROFILE_PREPARATION_PASSES},default<O2>,mergefunc",
)

# These passes must run on the unit tests and must not skip the module.
REQUIRED_PASSES = (
    "zero-fill-globals",
    "compact-error-names",
    "tail-merge-strings",
    "cold-memops",
    "merge-similar-cold",
    "compress-cold-rodata",
)

# This bounds only the run of the prebuilt test binary, which takes about
# six minutes in CI, so it stays well under CI's limit for compile and run.
RUN_TIMEOUT_S = 1500
# The runner prints a line per test, about 1.2 MB in all, past run_checked's
# default capture, and the retry names failures from the whole log.
RUN_CAPTURE_CHARS = 16 * 1024 * 1024

_ALL_PASSED = re.compile(r"All (\d+) tests passed\.")
_COUNTS = re.compile(r"(\d+) passed; (\d+) skipped; (\d+) failed\.")
# One line per test when stderr is not a terminal: `3/12 name...OK`. A test's
# own output can come between its name and its result.
_TEST_LINE = re.compile(r"^\d+/\d+ (.+?)\.\.\.(.*)$")
_RCRT1_ADDRSIG_WARNING = re.compile(
    r".*warning: .*/rcrt1\.o: --icf=safe conservatively ignores SHT_LLVM_ADDRSIG \[index \d+\] with sh_link=0.*"
)


def check_link_stderr(stderr: str) -> None:
    """Allow only lld's expected rcrt1.o SHT_LLVM_ADDRSIG warning under --icf=safe."""
    unexpected = [
        line.strip()
        for line in stderr.splitlines()
        if line.strip() and _RCRT1_ADDRSIG_WARNING.fullmatch(line.strip()) is None
    ]
    if unexpected:
        raise PgsoError(f"unexpected unit test linker stderr: {unexpected[0]}")


def optimize_argv(toolchain: Toolchain, paths: PipelinePaths) -> tuple[str, ...]:
    return (
        str(toolchain.opt),
        *OPTIMIZE_FLAGS,
        str(paths.bitcode),
        "-o",
        str(paths.profile_use_base_bitcode),
    )


def object_argv(toolchain: Toolchain, paths: PipelinePaths) -> tuple[str, ...]:
    """llc as for the fx candidate, with its code generation and platform flags.

    The tests are built position independent (see build.zig's `install-test`).
    llc ignores the bitcode's PIE level, and on x86_64 the default static
    model emits absolute relocations that the PIE link rejects.
    """
    argv = candidate_object_argv(toolchain, dataclasses.replace(paths, selector="fx"))
    return (*argv[:-3], "-relocation-model=pic", *argv[-3:])


def link_argv(toolchain: Toolchain, paths: PipelinePaths) -> list[str]:
    return linux.relink_argv(
        toolchain,
        paths,
        paths.profile_use_object,
        paths.candidate_binary,
        flags=("--icf=safe",),
    )


def split_ir_argv(
    toolchain: Toolchain,
    source: pathlib.Path,
    prefix: pathlib.Path,
) -> tuple[str, ...]:
    return (
        str(toolchain.llvm_split),
        "-j",
        str(OUTLINE_PARTS),
        "-o",
        str(prefix),
        str(source),
    )


def link_parts_argv(
    toolchain: Toolchain,
    parts: Sequence[pathlib.Path],
    output: pathlib.Path,
) -> tuple[str, ...]:
    return (
        str(toolchain.llvm_link),
        *map(str, parts),
        "-o",
        str(output),
    )


def outline_in_parts(
    toolchain: Toolchain,
    paths: PipelinePaths,
    source: pathlib.Path,
    output: pathlib.Path,
    name: str,
) -> None:
    widened = _rewrite_outliner_input(toolchain, paths, source, name)
    prefix = source.with_name(f"{paths.binary_name}.split.")
    run_checked(
        split_ir_argv(toolchain, widened, prefix),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / f"split-{name}.json",
        require_empty_stderr=True,
    )
    parts = tuple(
        source.with_name(f"{paths.binary_name}.split.{index}")
        for index in range(OUTLINE_PARTS)
    )
    outlined_parts = tuple(
        source.with_name(f"{paths.binary_name}.outlined.{index}.bc")
        for index in range(OUTLINE_PARTS)
    )
    for index, (part, outlined_part) in enumerate(zip(parts, outlined_parts)):
        _require_nonempty_file(part, f"unit test IR partition {index}")
        _outline_and_check(toolchain, paths, part, outlined_part, f"{name}-part-{index}")
    run_checked(
        link_parts_argv(toolchain, outlined_parts, output),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / f"link-outlined-{name}.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(output)


def parse_test_summary(output: str) -> dict[str, int]:
    """The counts in the Zig test runner's last summary line."""
    for line in reversed(output.splitlines()):
        line = line.strip()
        if match := _ALL_PASSED.fullmatch(line):
            return {"passed": int(match[1]), "skipped": 0, "failed": 0}
        if match := _COUNTS.fullmatch(line):
            return {"passed": int(match[1]), "skipped": int(match[2]), "failed": int(match[3])}
    raise PgsoError("unit test output has no summary line")


def failed_tests(output: str) -> list[str]:
    """The tests that failed, then the one that never finished, such as a
    test that panicked and ended the run."""
    failed: list[str] = []
    running = None
    for line in output.splitlines():
        if match := _TEST_LINE.match(line):
            running = None
            result = match[2]
            if "FAIL" in result:
                failed.append(match[1])
            elif not (result.endswith("OK") or result.endswith("SKIP")):
                running = match[1]
        elif running is not None and line.startswith("FAIL"):
            failed.append(running)
            running = None
        elif running is not None and line.strip() in ("OK", "SKIP"):
            running = None
    if running is not None:
        failed.append(running)
    return failed


def require_pass_applied(paths: PipelinePaths, name: str) -> dict[str, object]:
    """The summary `ir_size.py` printed for `name`, which must not have skipped."""
    log_path = paths.logs / f"{name}.json"
    try:
        summary = json.loads(json.loads(log_path.read_text(encoding="utf-8"))["stdout"])
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise PgsoError(f"{name} left no summary in {log_path}: {error}") from error
    if not isinstance(summary, dict):
        raise PgsoError(f"{name} printed a summary that is not a JSON object in {log_path}")
    if "skipped" in summary:
        raise PgsoError(f"{name} skipped the unit tests: {summary['skipped']}")
    return summary


def build_transformed(toolchain: Toolchain, paths: PipelinePaths) -> dict[str, object]:
    """Transform `paths.bitcode` and relink it as `paths.candidate_binary`.

    The control build must already have recorded its link.
    """
    _require_nonempty_file(paths.bitcode, "unit test bitcode")
    run_checked(
        optimize_argv(toolchain, paths),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "optimize-minsize.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(paths.profile_use_base_bitcode)
    outline_in_parts(
        toolchain, paths, paths.profile_use_base_bitcode, paths.outlined_bitcode, "unit-tests"
    )
    run_checked(
        cleanup_outlined_ir_argv(toolchain, paths),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "cleanup-outlined-ir.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.profile_use_bitcode, "outlined unit test bitcode")
    rewrite_sparse_constants(toolchain, paths)
    passes = {name: require_pass_applied(paths, name) for name in REQUIRED_PASSES}
    run_with_zeroext_i16(
        toolchain,
        paths,
        lambda staged: run_with_outliner_suffix_fallback(
            staged,
            lambda enable: _link_transformed(toolchain, staged, enable_outliner_suffix=enable),
        ),
    )
    zeroext = zeroext_i16_evidence(paths)["fx"]
    if zeroext is not None:
        passes["zeroext-i16"] = zeroext
    return passes


def _link_transformed(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    enable_outliner_suffix: bool = True,
) -> None:
    if enable_outliner_suffix and toolchain.target == linux.ARM64.TARGET and getattr(toolchain, "llvm_mc", None) is not None:
        run_checked(
            (str(toolchain.opt), "-S", str(paths.profile_use_bitcode), "-o", str(paths.profile_use_ir)),
            cwd=paths.root, env=os.environ.copy(), timeout_s=900,
            log_path=paths.logs / "unit-tests-ir.json", require_empty_stderr=True,
        )
        emit_candidate_object(
            toolchain, paths,
            production_flags=True, enable_outliner_suffix=True,
            obj_argv=object_argv(toolchain, paths), log_stem="unit-tests-object",
        )
    else:
        run_checked(
            object_argv(toolchain, paths), cwd=paths.root, env=os.environ.copy(), timeout_s=900,
            log_path=paths.logs / "unit-tests-object.json", require_empty_stderr=True,
        )
        _require_nonempty_file(paths.profile_use_object, "unit test object")
    link_result = run_checked(
        link_argv(toolchain, paths), cwd=paths.root, env=os.environ.copy(), timeout_s=900,
        log_path=paths.logs / "link-unit-tests.json", require_empty_stderr=False,
    )
    if link_result.stderr_truncated:
        raise PgsoError("unit test linker stderr exceeded the capture limit")
    check_link_stderr(link_result.stderr)
    _require_nonempty_file(paths.candidate_binary, "transformed unit test executable")


def _run_once(binary: pathlib.Path, repo_root: pathlib.Path, log_path: pathlib.Path) -> dict[str, int]:
    """Run the test executable as `zig build test` does: from the repository
    root, with an open stdin pipe. The app render tests fail when stdin is
    /dev/null or at end of file."""
    result = run_checked(
        (str(binary),),
        cwd=repo_root,
        env=os.environ.copy(),
        timeout_s=RUN_TIMEOUT_S,
        log_path=log_path,
        stdin_pipe=True,
        max_capture_chars=RUN_CAPTURE_CHARS,
    )
    summary = parse_test_summary(result.stderr)
    if summary["failed"] or not summary["passed"]:
        raise PgsoError(f"unit tests did not all pass: {summary}")
    return summary


def _logged_stderr(log_path: pathlib.Path) -> str:
    try:
        return json.loads(log_path.read_text(encoding="utf-8"))["stderr"]
    except (OSError, ValueError, KeyError, TypeError):
        return ""


def run_tests(binary: pathlib.Path, repo_root: pathlib.Path, log_path: pathlib.Path) -> dict[str, object]:
    """Run the tests, and when they fail or abort, once more into a second
    log, as CI retries a failed E2E file once. A pass on the retry keeps the
    first run's failed tests in the summary and prints a warning, so a test
    that only passes on retry stays visible."""
    try:
        return {**_run_once(binary, repo_root, log_path), "retried": False}
    except PgsoError as error:
        first_error = error
        first = {"error": error_with_notes(error), "failed_tests": failed_tests(_logged_stderr(log_path)), "log": str(log_path)}
    retry_log = log_path.with_name(f"{log_path.stem}-retry{log_path.suffix}")
    try:
        summary = _run_once(binary, repo_root, retry_log)
    except PgsoError as error:
        # Both runs' notes go with the error, which is made from their text.
        failed_twice = PgsoError(
            f"unit tests failed twice: {first_error}, failed {first['failed_tests']}; "
            f"retry: {error}, failed {failed_tests(_logged_stderr(retry_log))}; "
            f"logs: {log_path} and {retry_log}"
        )
        raise copy_notes(error, copy_notes(first_error, failed_twice)) from error
    # The test names come from the run's stderr and the error from a child,
    # so both are outside text; display_line() keeps the annotation one line
    # and starts no "##[" command in it.
    # The first run's notes follow the test names, or its error when no name
    # was read, so a note such as a log that stayed is not lost.
    names = ", ".join(first["failed_tests"])
    detail = "\n".join([names, *getattr(first_error, "__notes__", ())]) if names else first["error"]
    show(sys.stdout, f"::warning title=Unit tests passed only on retry::{display_line(detail)}\n")
    return {**summary, "retried": True, "first_attempt": first}


MAX_SHARD_DIGITS = unit_test_shards.MAX_SHARD_DIGITS


def parse_shard(text: str) -> tuple[int, int]:
    """Parse a 1-based `<index>/<count>` shard spec, such as `1/3`."""
    preview = unit_test_shards.error_preview(text)
    parts = text.split("/")
    if len(parts) != 2 or not all(part.isascii() and part.isdigit() for part in parts):
        raise PgsoError(f"invalid --shard {preview!r}: expected <index>/<count> such as 1/3")
    if any(len(part) > MAX_SHARD_DIGITS for part in parts):
        raise PgsoError(f"invalid --shard {preview!r}: shard numbers exceed {MAX_SHARD_DIGITS} digits")
    index, count = int(parts[0]), int(parts[1])
    if count < 1 or not 1 <= index <= count:
        raise PgsoError(f"invalid --shard {preview!r}: index must be from 1 to count")
    return (index, count)


def shard_filters(repo_root: pathlib.Path, shard: tuple[int, int]) -> tuple[str, ...]:
    """Test-name filters for one shard of fx's unit tests, via scripts/unit_test_shards.py."""
    index, count = shard
    if count < 1 or not 1 <= index <= count:
        raise PgsoError(f"invalid shard {index}/{count}: index must be from 1 to count")
    src = repo_root / "src"
    names = unit_test_shards.test_names(src)
    files = {namespace: len(found) for namespace, found in names.items()}
    weights_path = repo_root / "scripts" / unit_test_shards.WEIGHTS.name
    run_seconds: dict[str, float] = {}
    try:
        if checked_is_file(weights_path):
            run_seconds = unit_test_shards.read_weights(weights_path)
    except (OSError, ValueError) as error:
        raise PgsoError(f"could not read unit test weights {weights_path}: {error}") from error
    # The same answer `unit_test_shards check` gives CI on every pull request.
    issues = (
        unit_test_shards.problems(files, count, names, run_seconds)
        + unit_test_shards.imports_problems(src, files)
        + (unit_test_shards.weights_problems(files, run_seconds) if run_seconds else [])
    )
    if issues:
        detail = "; ".join(issues[:5])
        raise PgsoError(f"unit test sharding check failed: {detail}")
    return tuple(unit_test_shards.filters(files, index - 1, count, run_seconds))


def transformed_unit_tests(
    toolchain: Toolchain,
    repo_root: pathlib.Path,
    output_dir: pathlib.Path,
    *,
    update_channel: str = "stable",
    shard: tuple[int, int] | None = None,
) -> dict[str, object]:
    if toolchain.target not in TARGETS:
        raise PgsoError(f"transformed unit tests run only on Linux, not {toolchain.target}")
    filters = shard_filters(repo_root, shard) if shard is not None else ()
    spec = ArtifactSpec(
        repo_root=repo_root,
        target=toolchain.target,
        update_channel=update_channel,
        selector=SELECTOR,
        test_filters=filters,
    )
    paths = PipelinePaths.create(output_dir, selector=SELECTOR)
    build_control(toolchain, spec, paths)
    emit_bitcode(toolchain, spec, paths)
    passes = build_transformed(toolchain, paths)
    tests = run_tests(paths.candidate_binary, repo_root, paths.logs / "unit-tests.json")
    summary: dict[str, object] = {"binary": str(paths.candidate_binary), "passes": passes, "tests": tests}
    if shard is not None:
        summary["shard"] = f"{shard[0]}/{shard[1]}"
    # The console also carries progress messages. Give consumers a separate JSON result.
    write_text_replacing(output_dir / "unit-summary.json", json.dumps(summary) + "\n", "unit test summary")
    return summary
