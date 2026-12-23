"""fx's Zig unit tests, built through PGSO transforms and differentially checked against ReleaseSafe.

Builds both the plain ReleaseSafe unit test executable (`zig build install-test`)
and the PGSO-transformed unit test executable (every function marked `minsize`
and `cold` so the size-only paths, the AArch64 homogeneous prologue and epilogue,
and both outliners including the x86_64 `conservative-pgo` MachineOutliner reach
as much code as they can, outlined in four parts, custom IR size passes, code
generation, and relinking) on Linux (aarch64/x86_64) and macOS (aarch64), runs
both, and requires exact parity of exit code, summary counts, and every per-test
outcome.
"""
from __future__ import annotations

import dataclasses
import json
import os
import pathlib
import re
import sys
from collections.abc import Mapping, Sequence

from scripts import child_process, unit_test_shards
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso import linux, macos, platforms
from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    copy_executable,
    copy_notes,
    read_sha256,
    write_text_replacing,
)
from scripts.pgso.pipeline import (
    OUTLINER_SUFFIX_LOG,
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
from scripts.pgso.runner import (
    CommandFailed,
    build_workers,
    display_line,
    entry_text,
    error_with_notes,
    run_build_steps,
    run_checked,
    show,
)
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display

SELECTOR = "unit_tests"
TARGETS = (linux.ARM64.TARGET, linux.X86_64.TARGET, macos.TARGET)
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

# These passes must run on every target's unit tests and must not skip the module.
REQUIRED_PASSES = (
    "sparse-constants",
    "overlay-constants",
    "zero-fill-globals",
    "compact-error-names",
    "tail-merge-strings",
    "cold-memops",
    "merge-similar-cold",
    "compress-cold-rodata",
    "overlay-pointer-constants",
    "cold-frame-pointer",
    "sret-error-tag",
    "insert-lifetime",
)

# Target-specific passes invoked by `rewrite_sparse_constants` for `unit_tests`.
TARGET_REQUIRED_PASSES: dict[str, tuple[str, ...]] = {
    linux.ARM64.TARGET: ("cold-arm64-scheduling",),
}


def required_passes(target: str) -> tuple[str, ...]:
    """Return every IR size pass required to run without skipping on `target`."""
    return (*REQUIRED_PASSES, *TARGET_REQUIRED_PASSES.get(target, ()))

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

    Linux tests are built position independent (see build.zig's `install-test`).
    llc ignores the bitcode's PIE level, and on x86_64 the default static
    model emits absolute relocations that the PIE link rejects.
    """
    argv = candidate_object_argv(toolchain, dataclasses.replace(paths, selector="fx"))
    if toolchain.target == macos.TARGET:
        return argv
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
    def outline_part(index: int, part: pathlib.Path, outlined_part: pathlib.Path) -> None:
        _require_nonempty_file(part, f"unit test IR partition {index}")
        _outline_and_check(toolchain, paths, part, outlined_part, f"{name}-part-{index}")

    run_build_steps(
        tuple(
            lambda index=index, part=part, outlined_part=outlined_part: outline_part(
                index, part, outlined_part
            )
            for index, (part, outlined_part) in enumerate(zip(parts, outlined_parts))
        ),
        workers=build_workers(),
    )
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


def _read_outliner_suffix_summary(paths: PipelinePaths) -> dict[str, object]:
    """Read `outliner-suffix.json` written during AArch64 object emission."""
    log_path = paths.logs / OUTLINER_SUFFIX_LOG
    try:
        summary = json.loads(log_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise PgsoError(f"outliner-suffix left no summary in {log_path}: {error}") from error
    if not isinstance(summary, dict):
        raise PgsoError(f"outliner-suffix printed a summary that is not a JSON object in {log_path}")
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
    passes = {name: require_pass_applied(paths, name) for name in required_passes(toolchain.target)}
    run_with_zeroext_i16(
        toolchain,
        paths,
        lambda staged: run_with_outliner_suffix_fallback(
            staged,
            lambda enable: _link_transformed(toolchain, staged, enable_outliner_suffix=enable),
        ),
    )
    aarch64 = toolchain.target in (linux.ARM64.TARGET, macos.TARGET)
    zeroext = zeroext_i16_evidence(paths)["fx"]
    if aarch64:
        if zeroext is None:
            raise PgsoError("zeroext-i16 left no summary for transformed unit tests")
        if zeroext.get("fallback") or not zeroext.get("applied"):
            reason = zeroext.get("fallback_reason") or "unknown reason"
            raise PgsoError(f"zeroext-i16 fell back on transformed unit tests: {reason}")
        passes["zeroext-i16"] = zeroext
    elif zeroext is not None:
        passes["zeroext-i16"] = zeroext
    if aarch64 and getattr(toolchain, "llvm_mc", None) is not None:
        suffix = _read_outliner_suffix_summary(paths)
        if suffix.get("fallback") or not suffix.get("applied"):
            reason = suffix.get("fallback_reason") or "unknown reason"
            raise PgsoError(f"outliner-suffix fell back on transformed unit tests: {reason}")
        passes["outliner-suffix"] = suffix
    return passes


def _link_transformed(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    enable_outliner_suffix: bool = True,
) -> None:
    if (
        enable_outliner_suffix
        and toolchain.target in (linux.ARM64.TARGET, macos.TARGET)
        and getattr(toolchain, "llvm_mc", None) is not None
    ):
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
    if toolchain.target == macos.TARGET:
        macos.link_candidate_binary(toolchain, paths)
    else:
        link_result = run_checked(
            link_argv(toolchain, paths), cwd=paths.root, env=os.environ.copy(), timeout_s=900,
            log_path=paths.logs / "link-unit-tests.json", require_empty_stderr=False,
        )
        if link_result.stderr_truncated:
            raise PgsoError("unit test linker stderr exceeded the capture limit")
        check_link_stderr(link_result.stderr)
    _require_nonempty_file(paths.candidate_binary, "transformed unit test executable")


def parse_test_outcomes(output: str) -> dict[str, str]:
    """Map every executed Zig test name to its outcome: OK, SKIP, FAIL, or CRASH."""
    outcomes: dict[str, str] = {}
    running: str | None = None
    for line in output.splitlines():
        if match := _TEST_LINE.match(line):
            if running is not None:
                outcomes[running] = "CRASH"
                running = None
            name, result = match[1], match[2]
            if "FAIL" in result:
                outcomes[name] = "FAIL"
            elif result.endswith("OK"):
                outcomes[name] = "OK"
            elif result.endswith("SKIP"):
                outcomes[name] = "SKIP"
            else:
                running = name
        elif running is not None:
            stripped = line.strip()
            if line.startswith("FAIL"):
                outcomes[running] = "FAIL"
                running = None
            elif stripped in ("OK", "SKIP"):
                outcomes[running] = stripped
                running = None
    if running is not None:
        outcomes[running] = "CRASH"
    return outcomes


def _capture_unit_run(binary: pathlib.Path, repo_root: pathlib.Path, log_path: pathlib.Path) -> dict[str, object]:
    """Run one test executable once, capturing exit status, summary, and per-test outcomes."""
    returncode = 0
    error_text: str | None = None
    try:
        result = run_checked(
            (str(binary),),
            cwd=repo_root,
            env=os.environ.copy(),
            timeout_s=RUN_TIMEOUT_S,
            log_path=log_path,
            stdin_pipe=True,
            max_capture_chars=RUN_CAPTURE_CHARS,
        )
        stderr = result.stderr
    except CommandFailed as error:
        try:
            logged = json.loads(log_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            logged = {}
        returncode = int(logged.get("returncode", -1)) if isinstance(logged, dict) else -1
        stderr = str(logged.get("stderr", "")) if isinstance(logged, dict) else ""
        error_text = error_with_notes(error)
    except PgsoError as error:
        returncode = -1
        stderr = _logged_stderr(log_path)
        error_text = error_with_notes(error)

    try:
        summary: dict[str, int] | None = parse_test_summary(stderr)
    except PgsoError:
        summary = None
    outcomes = parse_test_outcomes(stderr)
    return {
        "binary": str(binary),
        "log": str(log_path),
        "returncode": returncode,
        "summary": summary,
        "outcomes": outcomes,
        "failed_tests": failed_tests(stderr),
        "error": error_text,
    }


def compare_unit_test_runs(
    control: Mapping[str, object],
    candidate: Mapping[str, object],
) -> list[dict[str, object]]:
    """Return every behavioral divergence between control and transformed unit-test runs."""
    mismatches: list[dict[str, object]] = []
    if control.get("returncode") != candidate.get("returncode"):
        mismatches.append({
            "kind": "returncode",
            "test_name": None,
            "control": control.get("returncode"),
            "candidate": candidate.get("returncode"),
        })
    if control.get("summary") != candidate.get("summary"):
        mismatches.append({
            "kind": "summary",
            "test_name": None,
            "control": control.get("summary"),
            "candidate": candidate.get("summary"),
        })
    ctrl_outcomes = control.get("outcomes") if isinstance(control.get("outcomes"), Mapping) else {}
    cand_outcomes = candidate.get("outcomes") if isinstance(candidate.get("outcomes"), Mapping) else {}
    for name in sorted(set(ctrl_outcomes) | set(cand_outcomes)):
        c_val = ctrl_outcomes.get(name, "<MISSING>")
        t_val = cand_outcomes.get(name, "<MISSING>")
        if c_val != t_val:
            mismatches.append({
                "kind": "test_outcome",
                "test_name": name,
                "control": c_val,
                "candidate": t_val,
            })
    return mismatches


def _append_unit_diff_summary(
    mismatches: Sequence[Mapping[str, object]],
    *,
    target: str,
    shard: tuple[int, int] | None,
) -> None:
    summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary_path:
        return
    label = f"{target} ({shard[0]}/{shard[1]})" if shard is not None else target
    lines = [
        f"### Unit-test differential mismatch on {label}",
        "",
        "| Kind | Test | Control (ReleaseSafe) | Candidate (PGSO) |",
        "| --- | --- | --- | --- |",
    ]
    for item in mismatches[:25]:
        test_name = display_line(str(item.get("test_name") or "-"))
        ctrl = display_line(str(item.get("control")))
        cand = display_line(str(item.get("candidate")))
        lines.append(f"| `{item['kind']}` | `{test_name}` | `{ctrl}` | `{cand}` |")
    if len(mismatches) > 25:
        lines.append(f"\n*({len(mismatches) - 25} more mismatches in `logs/unit-tests-diff.json`)*")
    lines.append("")
    try:
        with open(summary_path, "a", encoding="utf-8") as stream:
            stream.write("\n".join(lines) + "\n")
    except OSError as error:
        show(sys.stderr, f"Unit-test differential could not write step summary: {entry_text(str(error))}\n")


def run_differential_tests(
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    repo_root: pathlib.Path,
    logs_dir: pathlib.Path,
    *,
    target: str = "",
    shard: tuple[int, int] | None = None,
) -> dict[str, object]:
    """Run plain ReleaseSafe and PGSO-transformed unit tests and require exact parity."""
    control_run = _capture_unit_run(control_binary, repo_root, logs_dir / "unit-tests-control.json")
    candidate_run = _capture_unit_run(candidate_binary, repo_root, logs_dir / "unit-tests.json")
    mismatches = compare_unit_test_runs(control_run, candidate_run)

    diff_record: dict[str, object] = {
        "schema_version": 1,
        "status": "passed",
        "control": {k: v for k, v in control_run.items() if k != "outcomes"},
        "candidate": {k: v for k, v in candidate_run.items() if k != "outcomes"},
        "control_test_count": len(control_run["outcomes"]),
        "candidate_test_count": len(candidate_run["outcomes"]),
        "mismatches": mismatches,
    }
    ctrl_summary = control_run["summary"]
    cand_summary = candidate_run["summary"]
    both_passed = (
        control_run["returncode"] == 0
        and candidate_run["returncode"] == 0
        and isinstance(ctrl_summary, dict)
        and isinstance(cand_summary, dict)
        and ctrl_summary["failed"] == 0
        and cand_summary["failed"] == 0
        and ctrl_summary["passed"] > 0
    )
    if mismatches or not both_passed:
        diff_record["status"] = "failed"
    write_text_replacing(logs_dir / "unit-tests-diff.json", json.dumps(diff_record, indent=2) + "\n", "unit test diff")

    if mismatches:
        _append_unit_diff_summary(mismatches, target=target, shard=shard)
        preview = "; ".join(
            f"{m['kind']}[{m['test_name'] or '-'}]: control={m['control']!r} vs candidate={m['candidate']!r}"
            for m in mismatches[:5]
        )
        show(sys.stderr, f"PGSO unit-test differential mismatch: {display(f'({len(mismatches)}): {preview}')}\n")
        raise PgsoError(
            f"transformed unit tests diverged from ReleaseSafe control ({len(mismatches)} mismatches): {preview}"
        )
    if not both_passed:
        raise PgsoError(
            f"unit tests failed on both control and transformed binaries: "
            f"control={control_run['error'] or ctrl_summary}; candidate={candidate_run['error'] or cand_summary}"
        )
    assert isinstance(cand_summary, dict)
    return {
        **cand_summary,
        "retried": False,
        "differential_status": "passed",
        "control_passed": ctrl_summary["passed"],
        "control_skipped": ctrl_summary["skipped"],
        "mismatches": 0,
    }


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


def _unit_test_source_sha(repo_root: pathlib.Path) -> str:
    env_sha = os.environ.get("GITHUB_SHA", "").strip()
    try:
        completed = child_process.run(
            git_command(repo_root, "rev-parse", "HEAD"),
            env=clean_git_environment(),
            timeout_s=15,
            text=True,
            check=True,
        )
        sha = completed.stdout.strip()
        if len(sha) == 40:
            return sha
    except Exception:
        pass
    return env_sha


def _unit_test_identity(
    toolchain: Toolchain,
    repo_root: pathlib.Path,
    update_channel: str,
) -> dict[str, str]:
    host_arch = platforms.for_target(toolchain.target).HOST_ARCH
    return {
        "source_sha": _unit_test_source_sha(repo_root),
        "target": toolchain.target,
        "host_arch": host_arch,
        "zig_version": str(getattr(toolchain, "zig_version", "") or ""),
        "llvm_version": str(getattr(toolchain, "llvm_version", "") or ""),
        "update_channel": update_channel,
    }


def _stage_control_product_exe(paths: PipelinePaths) -> None:
    """Copy the product `fx` binary built by `emit_bitcode` into the control
    prefix so `control/bin/fx-test` (which embeds `test_paths.product_exe =
    <control_prefix>/bin/fx`) can run self-exe and tooling tests."""
    control_fx = paths.control_binary.parent / "fx"
    ir_fx = paths.ir_prefix / "bin" / "fx"
    if not checked_is_file(control_fx) and checked_is_file(ir_fx):
        copy_executable(ir_fx, control_fx, "ir product binary", "control product binary")


def transformed_unit_tests(
    toolchain: Toolchain,
    repo_root: pathlib.Path,
    output_dir: pathlib.Path,
    *,
    update_channel: str = "stable",
    shard: tuple[int, int] | None = None,
) -> dict[str, object]:
    if toolchain.target not in TARGETS:
        raise PgsoError(f"transformed unit tests do not support target {toolchain.target}")
    filters = shard_filters(repo_root, shard) if shard is not None else ()
    spec = ArtifactSpec(
        repo_root=repo_root,
        target=toolchain.target,
        update_channel=update_channel,
        selector=SELECTOR,
        test_filters=filters,
    )
    paths = PipelinePaths.create(output_dir, selector=SELECTOR)
    run_build_steps(
        (
            lambda: build_control(toolchain, spec, paths),
            lambda: emit_bitcode(toolchain, spec, paths),
        ),
        workers=build_workers(),
    )
    _stage_control_product_exe(paths)
    passes = build_transformed(toolchain, paths)
    control_sha = read_sha256(paths.control_binary, "control unit test executable") if checked_is_file(paths.control_binary) else ""
    candidate_sha = read_sha256(paths.candidate_binary, "transformed unit test executable") if checked_is_file(paths.candidate_binary) else ""
    shard_label = f"{shard[0]}/{shard[1]}" if shard is not None else None
    identity = _unit_test_identity(toolchain, repo_root, update_channel)
    try:
        tests = run_differential_tests(
            paths.control_binary,
            paths.candidate_binary,
            repo_root,
            paths.logs,
            target=toolchain.target,
            shard=shard,
        )
    except PgsoError as error:
        failed_manifest: dict[str, object] = {
            "schema_version": 1,
            "phase": "unit_tests",
            "status": "failed",
            "target": toolchain.target,
            "identity": identity,
            "shard": shard_label,
            "control_sha256": control_sha,
            "candidate_sha256": candidate_sha,
            "error": error_with_notes(error),
        }
        write_text_replacing(output_dir / "manifest.json", json.dumps(failed_manifest, indent=2) + "\n", "unit test manifest")
        raise
    summary: dict[str, object] = {"binary": str(paths.candidate_binary), "passes": passes, "tests": tests}
    if shard_label is not None:
        summary["shard"] = shard_label
    manifest: dict[str, object] = {
        "schema_version": 1,
        "phase": "unit_tests",
        "status": "passed",
        "target": toolchain.target,
        "identity": identity,
        "shard": shard_label,
        "control_sha256": control_sha,
        "candidate_sha256": candidate_sha,
        "passed": tests["passed"],
        "skipped": tests["skipped"],
        "failed": 0,
        "mismatches": int(tests["mismatches"]),
        "passes": passes,
    }
    write_text_replacing(output_dir / "manifest.json", json.dumps(manifest, indent=2) + "\n", "unit test manifest")
    # The console also carries progress messages. Give consumers a separate JSON result.
    write_text_replacing(output_dir / "unit-summary.json", json.dumps(summary) + "\n", "unit test summary")
    return summary
