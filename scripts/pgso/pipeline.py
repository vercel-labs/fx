from __future__ import annotations

import dataclasses
import hashlib
import http.server
import json
import os
import pathlib
import re
import shlex
import shutil
import stat
import sys
import tempfile
import threading
import uuid
from collections.abc import Callable, Collection, Mapping, Sequence
from typing import Any, TypeVar

T = TypeVar("T")

from scripts import zig_verbose
from scripts.pgso.ir_cold_pre_minsize import (
    MAX_HOT_DIFF_PIN_INSNS,
    PROFILE_SUMMARY_CUTOFF_COLD,
    apply_warning_round_update,
    check_profile_summary_equal,
    classify_unprofiled_bench_inlined,
    compute_keep_cone,
    expand_hash_warning_cone,
    extract_hash_mismatch_functions,
    extract_return_path_warning_functions,
    find_newly_exposed_excluded_callees,
    initial_cold_mark,
    invert_call_graph,
    probe_hot_function_names,
    profile_hot_function_names,
    profiled_function_names,
    require_zero_hash_warnings,
    select_force_cold_reclaim_targets,
    select_hot_diff_unmark_targets,
)
from scripts.pgso.model import (
    LLVM_FUNCTION_NAME,
    ArtifactEvidence,
    PgsoError,
    checked_is_dir,
    checked_is_file,
    copy_file,
    decode_llvm_identifier,
    find_llvm_function_at,
    is_scenario_name,
    make_folder,
    move_file,
    matching_names,
    path_error,
    present,
    raw_profiles,
    read_sha256,
    read_size,
    read_start,
    read_text,
    remove_file,
    remove_left_file,
    resolved,
    size_gate,
    text_lines,
    write_text,
    write_text_replacing,
)
from scripts.pgso import outliner_suffix
from scripts.pgso.runner import (
    LARGE_OUTPUT_CHARS,
    PipelineCancelled,
    emit_progress,
    hermetic_environment,
    run_build_steps,
    run_checked,
)
from scripts.pgso.toolchain import (
    DEFAULT_TARGET,
    IR_COLD_PRE_MINSIZE_SCRIPT,
    IR_MERGE_SIMILAR_SCRIPT,
    Toolchain,
)
from scripts.zig_imports import display

# LLVM drops part of a function's profile when the function has no return path,
# such as a loop that only exits by returning an error. It warns and goes on, so
# profile use allows exactly this warning; any other stderr still stops the build.
_RETURN_PATH_WARNING = re.compile(
    r"warning: \S(?:(?:(?!: Profile in ).)*\S)?: Profile in (\S(?:(?:(?! partially ignored).)*\S)?) partially ignored, possibly due to the lack of a return path\."
)
_RETURN_PATH_SUFFIX = " partially ignored, possibly due to the lack of a return path."
# A few such functions cost little; many would mean the profile no longer fits
# the code, so past this the build stops instead of quietly getting worse.
MAX_RETURN_PATH_WARNINGS = 4


def _match_return_path_warning(line: str) -> re.Match[str] | None:
    if _RETURN_PATH_SUFFIX not in line:
        return None
    return _RETURN_PATH_WARNING.fullmatch(line)


def check_profile_use_stderr(stderr: str) -> None:
    unexpected = [
        line.strip()
        for line in stderr.splitlines()
        if line.strip() and _match_return_path_warning(line.strip()) is None
    ]
    if unexpected:
        raise PgsoError(f"profile use wrote unexpected stderr: {unexpected[0]}")
    functions = sorted({
        match.group(1)
        for line in stderr.splitlines()
        if (match := _match_return_path_warning(line.strip())) is not None
    })
    if len(functions) > MAX_RETURN_PATH_WARNINGS:
        raise PgsoError(
            f"{len(functions)} functions lost part of their profile (limit {MAX_RETURN_PATH_WARNINGS}): "
            + ", ".join(functions)
        )
    for line in stderr.splitlines():
        if line.strip():
            emit_progress(f"profile use: {line.strip()}")


# Zig 0.17 emits array bitcasts as per-element loops that the optimizer later
# folds into single loads. Instrumentation runs before loop unrolling, so it
# would count every element. Unroll constant-trip loops first, in both the
# generation and use pipelines, so their CFG hashes keep matching. Unrolling
# without the surrounding instcombine and simplifycfg left the ui-activity
# benchmark about 11% slower than a plain O2 build.
PROFILE_PREPARATION_PASSES = (
    "function(sroa,instcombine<no-verify-fixpoint>,loop-unroll-full,"
    "instcombine<no-verify-fixpoint>,simplifycfg)"
)

GENERATION_FLAGS = (
    "--disable-vp",
    "--runtime-counter-relocation",
    "--pgo-temporal-instrumentation",
    "-pgo-kind=pgo-instr-gen-pipeline",
    f"-passes={PROFILE_PREPARATION_PASSES},default<O2>",
)

# Keep up to 1000 temporal profile traces when merging (LLVM's default is 100)
# so larger training corpora do not discard most startup-order traces.
TEMPORAL_PROFILE_TRACE_RESERVOIR_SIZE = 1000
TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG = (
    f"--temporal-profile-trace-reservoir-size={TEMPORAL_PROFILE_TRACE_RESERVOIR_SIZE}"
)

# Apply the profile to the whole program before outlining, so the outliner
# sees the accepted whole-program optimization and profile metadata.
USE_FLAGS = (
    "--disable-vp",
    "-pgo-kind=pgo-instr-use-pipeline",
    "-pgo-cold-func-opt=minsize",
    f"-profile-summary-cutoff-cold={PROFILE_SUMMARY_CUTOFF_COLD}",
    f"-passes={PROFILE_PREPARATION_PASSES},default<O2>,mergefunc",
)

USE_POST_PREP_FLAGS = (
    "--disable-vp",
    "-pgo-kind=pgo-instr-use-pipeline",
    "-pgo-cold-func-opt=minsize",
    f"-profile-summary-cutoff-cold={PROFILE_SUMMARY_CUTOFF_COLD}",
    "-passes=default<O2>,mergefunc",
)

# Exact LLVM 22.1.8 prefix of `default<O2>,mergefunc` under
# `-pgo-kind=pgo-instr-use-pipeline` up through `pgo-instr-use` (verified by
# `verify_warning_probe_pipeline_prefix` against `opt --print-pipeline-passes`).
# Used during cold pre-minsize warning-discovery rounds with `-disable-output`
# so rounds that discard bitcode skip the post-PGO `-O2` + `mergefunc` tail.
COLD_PRE_MINSIZE_WARNING_PROBE_PASSES = (
    "memprof-remove-attributes,annotation2metadata,forceattrs,inferattrs,coro-early,"
    "function<eager-inv>(ee-instrument<>,lower-expect,"
    "simplifycfg<bonus-inst-threshold=1;no-forward-switch-cond;no-switch-range-to-icmp;"
    "no-switch-to-arithmetic;no-switch-to-lookup;keep-loops;no-hoist-common-insts;"
    "no-hoist-loads-stores-with-cond-faulting;no-sink-common-insts;speculate-blocks;"
    "simplify-cond-branch;no-speculate-unpredictables>,sroa<modify-cfg>,early-cse<>),"
    "openmp-opt,ipsccp,called-value-propagation,globalopt,"
    "function<eager-inv>(mem2reg,instcombine<max-iterations=1;no-verify-fixpoint>,"
    "simplifycfg<bonus-inst-threshold=1;no-forward-switch-cond;switch-range-to-icmp;"
    "no-switch-to-arithmetic;no-switch-to-lookup;keep-loops;no-hoist-common-insts;"
    "no-hoist-loads-stores-with-cond-faulting;no-sink-common-insts;speculate-blocks;"
    "simplify-cond-branch;no-speculate-unpredictables>),"
    "cgscc(inline<only-mandatory>,inline,"
    "function<eager-inv>(sroa<modify-cfg>,early-cse<>,"
    "simplifycfg<bonus-inst-threshold=1;no-forward-switch-cond;switch-range-to-icmp;"
    "no-switch-to-arithmetic;no-switch-to-lookup;keep-loops;no-hoist-common-insts;"
    "no-hoist-loads-stores-with-cond-faulting;no-sink-common-insts;speculate-blocks;"
    "simplify-cond-branch;no-speculate-unpredictables>,"
    "instcombine<max-iterations=1;no-verify-fixpoint>)),"
    "globaldce,pgo-instr-use"
)

# Match LLVM's `PassBuilder::addPreInlinerPasses` at O2 (`DefaultThreshold=75`,
# `HintThreshold=325`, `ColdThreshold`/`ColdCallSiteThreshold` unset -> 75).
COLD_PRE_MINSIZE_WARNING_PROBE_FLAGS = (
    "--disable-vp",
    "-disable-verify",
    "--inline-threshold=75",
    "--inlinehint-threshold=325",
    "--inlinecold-threshold=75",
    "--inline-cold-callsite-threshold=75",
    "-pgo-cold-func-opt=minsize",
    f"-profile-summary-cutoff-cold={PROFILE_SUMMARY_CUTOFF_COLD}",
    f"-passes={COLD_PRE_MINSIZE_WARNING_PROBE_PASSES}",
    "-disable-output",
)

COLD_PRE_MINSIZE_MAX_ROUNDS = 16

# Each outliner input first goes through `ir_size.py expand-constant-exprs`,
# `ir_size.py swap-compares`, and `ir_size.py widen-constants`, and each
# output through `ir_size.py check-outlined`: the outliner can fold a constant
# nested in a constant expression into a parameter that carries a different
# constant, pass a greater-than comparison's operands in the wrong order, and
# replace the constant an exit returns with a parameter (see ir_size.py).
IR_OUTLINER_FLAGS = (
    "-passes=iroutliner",
)

# The outliner can also leave an outlined function's output stores where
# nothing reaches them (`ir_size.py dropped-outputs`). Each round marks the
# callers of such functions `nooutline` and outlines again from the same
# input; a function still found after this many rounds fails the build.
IR_OUTLINER_ROUNDS = 8

# The platform adds the symbols that stay external (`public_api_flags`).
# `opt` already verifies input and output unless `-disable-verify` is passed,
# so omit a trailing `verify` pass that would run `VerifierPass` twice.
OUTLINE_CLEANUP_FLAGS = (
    "-passes=internalize,globalopt,ipsccp,deadargelim,constmerge,globaldce,mergefunc",
)

# Zig writes raw bitcode. LLVM's own writer, which the IR size passes use,
# wraps Darwin bitcode in the 0x0B17C0DE wrapper header.
BITCODE_MAGICS = (b"BC\xc0\xde", b"\xde\xc0\x17\x0b")

# Drop the constants that `ir_size.py sparse-constants` left without uses and
# the ones `ir_size.py overlay-constants` replaced with aliases. `opt` already
# verifies input and output unless `-disable-verify` is passed.
SPARSE_CLEANUP_FLAGS = (
    "-passes=globaldce",
)

BENCHMARK_USE_FLAGS = (
    "--disable-vp",
    "-pgo-kind=pgo-instr-use-pipeline",
    "-pgo-cold-func-opt=minsize",
    "-profile-summary-cutoff-cold=990000",
    f"-passes={PROFILE_PREPARATION_PASSES},default<O2>,mergefunc",
)

_AARCH64_TARGETS = frozenset({"aarch64-linux", "aarch64-macos"})

FX_CODEGEN_FLAGS = (
    "-machine-outliner-reruns=1",
    "-homogeneous-prolog-epilog",
)

# In LLVM 22.1.8, AArch64 uses a minimum of 10 entries for jump tables at -O2
# and 4 entries under minsize. Setting 10 globally leaves hot -O2 functions
# unchanged (10 -> 10) while raising minsize from 4 to 10 so small cold
# switches emit compare/branch chains instead of 4 to 9 entry jump tables.
# (Lowering below 10 regressed approval-transcript by adding jump tables to
# hot -O2 code, and LLVM 22.1.8 has no per-function threshold attribute.)
FX_AARCH64_CODEGEN_FLAGS = (
    "-aarch64-min-jump-table-entries=10",
)


ARTIFACT_LAYOUTS = {
    "fx": (None, "fx", "fx.bc"),
    "file_index": ("bench-file-index", "file-index-bench", "file-index.bc"),
    "ui_activity": (
        "bench-ui-activity",
        "ui-activity-progress-bench",
        "ui-activity.bc",
    ),
    "approval_review": (
        "bench-approval-review",
        "approval-review-bench",
        "approval-review.bc",
    ),
    # Linux only: scripts/pgso/unit_tests.py runs the unit tests on
    # transformed code.
    "unit_tests": ("install-test", "fx-test", "unit-tests.bc"),
}


@dataclasses.dataclass(frozen=True)
class ArtifactSpec:
    repo_root: pathlib.Path
    target: str = DEFAULT_TARGET
    optimize: str = "ReleaseSafe"
    update_channel: str = "stable"
    selector: str = "fx"
    test_filters: tuple[str, ...] = ()

    def __post_init__(self) -> None:
        # Platform modules import this one, so load the registry here.
        from scripts.pgso import platforms

        try:
            platforms.for_target(self.target)
        except PgsoError:
            raise PgsoError(f"unsupported artifact target: {self.target}") from None
        if self.optimize != "ReleaseSafe":
            raise PgsoError("PGSO input must use Zig ReleaseSafe")
        if self.update_channel not in ("stable", "dev"):
            raise PgsoError(
                f"unsupported update channel: {self.update_channel}"
            )
        if self.selector not in ARTIFACT_LAYOUTS:
            raise PgsoError(f"unsupported pipeline artifact: {self.selector}")
        if self.test_filters:
            if self.selector != "unit_tests":
                raise PgsoError("test filters apply only to unit_tests")
            if any(not item.strip() for item in self.test_filters):
                raise PgsoError("test filters must not be empty")


@dataclasses.dataclass(frozen=True)
class PipelinePaths:
    selector: str
    binary_name: str
    root: pathlib.Path
    control_prefix: pathlib.Path
    control_binary: pathlib.Path
    ir_prefix: pathlib.Path
    bitcode: pathlib.Path
    instrumented: pathlib.Path
    instrumented_bitcode: pathlib.Path
    instrumented_object: pathlib.Path
    instrumented_binary: pathlib.Path
    compiler_runtime: pathlib.Path
    profiles: pathlib.Path
    raw_profiles: pathlib.Path
    raw_profile_pattern: pathlib.Path
    merged_profile: pathlib.Path
    candidate: pathlib.Path
    profile_use_base_bitcode: pathlib.Path
    outlined_bitcode: pathlib.Path
    profile_use_bitcode: pathlib.Path
    profile_use_ir: pathlib.Path
    profile_use_object: pathlib.Path
    candidate_binary: pathlib.Path
    candidate_profiles: pathlib.Path
    runtime_home: pathlib.Path
    cache: pathlib.Path
    control_cache: pathlib.Path
    ir_cache: pathlib.Path
    global_cache: pathlib.Path
    logs: pathlib.Path

    @classmethod
    def create(
        cls,
        root: pathlib.Path,
        *,
        selector: str = "fx",
        global_cache: pathlib.Path | None = None,
    ) -> "PipelinePaths":
        return cls._initialize(
            root,
            selector=selector,
            require_empty=True,
            global_cache=global_cache,
        )

    @classmethod
    def open(
        cls,
        root: pathlib.Path,
        *,
        selector: str = "fx",
        global_cache: pathlib.Path | None = None,
    ) -> "PipelinePaths":
        root = resolved(root, "pipeline output directory")
        try:
            found = checked_is_dir(root)
        except OSError as error:
            raise PgsoError(f"could not read pipeline output directory: {path_error(root, error)}") from error
        if not found:
            raise PgsoError(f"pipeline output directory does not exist: {root}")
        return cls._initialize(
            root,
            selector=selector,
            require_empty=False,
            global_cache=global_cache,
        )

    @classmethod
    def _initialize(
        cls,
        root: pathlib.Path,
        *,
        selector: str,
        require_empty: bool,
        global_cache: pathlib.Path | None = None,
    ) -> "PipelinePaths":
        if selector not in ARTIFACT_LAYOUTS:
            raise PgsoError(f"unsupported pipeline artifact: {selector}")
        _, binary_name, bitcode_name = ARTIFACT_LAYOUTS[selector]
        root = resolved(root, "pipeline output directory")
        control_prefix = root / "control"
        ir_prefix = root / "ir"
        instrumented = root / "instrumented"
        compiler_runtime = instrumented / "compiler-runtime"
        profiles = root / "profiles"
        raw_profiles = profiles / "raw"
        candidate = root / "candidate"
        candidate_profiles = candidate / "profile-probe"
        runtime_home = root / "home"
        cache = root / "cache"
        control_cache = cache / "control"
        ir_cache = cache / "ir"
        resolved_global_cache = (
            cache / "global"
            if global_cache is None
            else resolved(global_cache, "Zig global cache directory")
        )
        logs = root / "logs"
        try:
            # exists() is False on Python 3.14 for a path it cannot check.
            found = require_empty and present(root)
        except OSError as error:
            raise PgsoError(f"could not read pipeline output directory: {path_error(root, error)}") from error
        try:
            if found and any(root.iterdir()):
                raise PgsoError(f"pipeline output directory is not empty: {root}")
        except OSError as error:
            raise PgsoError(f"could not prepare pipeline output directory: {path_error(root, error)}") from error
        if global_cache is not None:
            try:
                resolved_global_cache.mkdir(parents=True, exist_ok=True)
            except OSError as error:
                raise PgsoError(
                    f"could not prepare Zig global cache directory: {path_error(resolved_global_cache, error)}"
                ) from error
        try:
            for directory in (
                root,
                control_prefix,
                ir_prefix,
                ir_prefix / "pgso",
                instrumented,
                compiler_runtime,
                raw_profiles,
                candidate,
                candidate_profiles,
                runtime_home,
                control_cache,
                ir_cache,
                *(() if global_cache is not None else (resolved_global_cache,)),
                logs,
            ):
                directory.mkdir(parents=True, exist_ok=True)
        except OSError as error:
            # A folder of the caller's output that cannot be listed or made,
            # such as a seed's candidate folder without write permission, is
            # an error that names the output and the folder that failed.
            raise PgsoError(f"could not prepare pipeline output directory: {path_error(root, error)}") from error

        return cls(
            selector=selector,
            binary_name=binary_name,
            root=root,
            control_prefix=control_prefix,
            control_binary=control_prefix / "bin" / binary_name,
            ir_prefix=ir_prefix,
            bitcode=ir_prefix / "pgso" / bitcode_name,
            instrumented=instrumented,
            instrumented_bitcode=instrumented / bitcode_name,
            instrumented_object=instrumented / f"{binary_name}.o",
            instrumented_binary=instrumented / binary_name,
            compiler_runtime=compiler_runtime,
            profiles=profiles,
            raw_profiles=raw_profiles,
            raw_profile_pattern=raw_profiles / "train-%m-%p-%c.profraw",
            merged_profile=profiles / "merged.profdata",
            candidate=candidate,
            profile_use_base_bitcode=candidate / f"{binary_name}.profile-use.bc",
            outlined_bitcode=candidate / f"{binary_name}.outlined.bc",
            profile_use_bitcode=candidate / bitcode_name,
            profile_use_ir=candidate / f"{binary_name}.ll",
            profile_use_object=candidate / f"{binary_name}.o",
            candidate_binary=candidate / binary_name,
            candidate_profiles=candidate_profiles,
            runtime_home=runtime_home,
            cache=cache,
            control_cache=control_cache,
            ir_cache=ir_cache,
            global_cache=resolved_global_cache,
            logs=logs,
        )

    @property
    def startup_profiles(self) -> pathlib.Path:
        """One kept profile per startup scenario, written during training."""
        return self.profiles / "startup"

    @property
    def startup_order(self) -> pathlib.Path:
        """The startup functions in first-use order, for the candidate link."""
        return self.logs / "startup-order.txt"

    @property
    def startup_exempt(self) -> pathlib.Path:
        """The exempted cold startup functions, marked `optsize` after profile use."""
        return self.logs / "startup-exempt.txt"

    @property
    def no_merge_functions(self) -> pathlib.Path:
        """Benchmark and startup functions excluded from `merge-similar-cold`."""
        return self.logs / "no-merge-functions.txt"


@dataclasses.dataclass(frozen=True)
class CandidateEvidence:
    artifact: ArtifactEvidence
    sha256: str
    # The platform's candidate metadata (`inspect_candidate`).
    metadata: Any
    version_output: str


# Calls to IR outliner helpers, for ordering the helpers after their callers.
_OUTLINED_IR_CALL = re.compile(
    r"@(outlined_ir_func_[0-9]+(?:\.[0-9]+)?)\("
)


def parse_llvm_function_name(line: str) -> str:
    at_index = find_llvm_function_at(line)
    match = LLVM_FUNCTION_NAME.match(line, at_index)
    if match is None:
        raise PgsoError("invalid LLVM function definition")
    return decode_llvm_identifier(match.group(1))


def _require_nonempty_file(path: pathlib.Path, label: str) -> None:
    # A file in a folder without search permission, or one stat() fails on,
    # is an error that names it, not a traceback or a missing file.
    try:
        missing = not checked_is_file(path) or path.stat().st_size == 0
    except OSError as error:
        raise PgsoError(f"could not read {label}: {display(str(path))}: {error.strerror or error}") from error
    if missing:
        raise PgsoError(f"{label} is missing or empty: {path}")


def _runtime_environment(paths: PipelinePaths) -> dict[str, str]:
    environment = hermetic_environment(paths.runtime_home)
    environment.update(
        {
            "FX_AUTO_UPGRADE": "0",
            "FX_TEST_SKIP_ONBOARDING": "1",
            "FX_SOUND": "0",
            "HOME": str(paths.runtime_home),
        }
    )
    return environment


def zig_build_argv(
    toolchain: Toolchain,
    spec: ArtifactSpec,
    paths: PipelinePaths,
    *,
    emit_ir: bool,
) -> tuple[str, ...]:
    prefix = paths.ir_prefix if emit_ir else paths.control_prefix
    cache = paths.ir_cache if emit_ir else paths.control_cache
    argv = [str(toolchain.zig), "build"]
    if emit_ir:
        argv.append("pgso-ir")
        argv.append(f"-Dpgso-artifact={spec.selector}")
    else:
        build_step = ARTIFACT_LAYOUTS[spec.selector][0]
        if build_step is not None:
            argv.append(build_step)
    argv.extend(
        (
            f"-Dtarget={spec.target}",
            f"-Doptimize={spec.optimize}",
            f"-Dupdate-channel={spec.update_channel}",
            *(f"-Dtest-filter={item}" for item in spec.test_filters),
            "--prefix",
            str(prefix),
            "--cache-dir",
            str(cache),
        )
    )
    return tuple(argv)


def zig_build_env(paths: PipelinePaths) -> dict[str, str]:
    # The commands that `emit_bitcode` reads come without color.
    environment = zig_verbose.without_color(os.environ)
    # `zig build` takes its global cache only from the environment.
    environment["ZIG_GLOBAL_CACHE_DIR"] = str(paths.global_cache)
    return environment


def ir_size_argv(
    toolchain: Toolchain,
    command: str,
    source: pathlib.Path,
    output: pathlib.Path | None,
    options: Sequence[str] = (),
) -> tuple[str, ...]:
    """`output` is None for the commands that only read their input,
    check-outlined and dropped-outputs."""
    return (
        sys.executable,
        str(toolchain.ir_size),
        "--libllvm",
        str(toolchain.libllvm),
        *options,
        command,
        str(source),
        *(() if output is None else (str(output),)),
    )


def merge_similar_cold_argv(
    toolchain: Toolchain,
    source: pathlib.Path,
    output: pathlib.Path,
    *,
    exclude_functions: pathlib.Path | None = None,
) -> tuple[str, ...]:
    script = getattr(toolchain, "ir_merge_similar", IR_MERGE_SIMILAR_SCRIPT)
    exclude_args = (
        ("--exclude-functions", str(exclude_functions))
        if exclude_functions is not None
        else ()
    )
    return (
        sys.executable,
        str(script),
        "--libllvm",
        str(toolchain.libllvm),
        *exclude_args,
        str(source),
        str(output),
    )


def cold_pre_minsize_argv(
    toolchain: Toolchain,
    command: str,
    *args: str,
    use_libllvm: bool = True,
) -> tuple[str, ...]:
    script = getattr(toolchain, "ir_cold_pre_minsize", IR_COLD_PRE_MINSIZE_SCRIPT)
    lib_args = ("--libllvm", str(toolchain.libllvm)) if use_libllvm else ()
    return (
        sys.executable,
        str(script),
        *lib_args,
        command,
        *args,
    )


def instrumentation_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> tuple[str, ...]:
    return (
        str(toolchain.opt),
        *GENERATION_FLAGS,
        f"-profile-file={paths.raw_profile_pattern}",
        str(paths.bitcode),
        "-o",
        str(paths.instrumented_bitcode),
    )


def extract_pgo_use_pipeline_prefix(printed_pipeline: str) -> str:
    """Extract the pass prefix up through `pgo-instr-use` from `opt --print-pipeline-passes`."""
    marker = ",pgo-instr-use,"
    cleaned = printed_pipeline.strip()
    idx = cleaned.find(marker)
    if idx == -1:
        raise PgsoError(
            "opt --print-pipeline-passes output did not contain ',pgo-instr-use,': "
            + cleaned[:200]
        )
    return cleaned[: idx + len(",pgo-instr-use")]


def verify_warning_probe_pipeline_prefix(
    toolchain: Toolchain,
    work_dir: pathlib.Path,
) -> None:
    """Verify `COLD_PRE_MINSIZE_WARNING_PROBE_PASSES` matches LLVM's real `default<O2>` prefix."""
    make_folder(work_dir, "warning probe pipeline check folder")
    empty_ll = work_dir / "empty.ll"
    proftext = work_dir / "empty.proftext"
    profdata = work_dir / "empty.profdata"
    write_text(empty_ll, "define i32 @f() { ret i32 0 }\n", "pipeline check IR")
    write_text(
        proftext,
        ":ir\nf\n# Func Hash:\n1\n# Num Counters:\n1\n# Counter Values:\n1\n",
        "pipeline check proftext",
    )
    run_checked(
        (str(toolchain.llvm_profdata), "merge", "--binary", str(proftext), "-o", str(profdata)),
        cwd=work_dir,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=work_dir / "profdata.json",
        require_empty_stderr=True,
    )
    result = run_checked(
        (
            str(toolchain.opt),
            *USE_POST_PREP_FLAGS,
            f"-profile-file={profdata}",
            "--print-pipeline-passes",
            "-disable-output",
            str(empty_ll),
        ),
        cwd=work_dir,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=work_dir / "print-pipeline.json",
        require_empty_stderr=True,
    )
    actual = extract_pgo_use_pipeline_prefix(result.stdout)
    if actual != COLD_PRE_MINSIZE_WARNING_PROBE_PASSES:
        raise PgsoError(
            "pinned COLD_PRE_MINSIZE_WARNING_PROBE_PASSES drifted from LLVM default<O2> prefix: "
            f"expected={COLD_PRE_MINSIZE_WARNING_PROBE_PASSES!r}, actual={actual!r}"
        )


def profile_use_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    profile_path: pathlib.Path | None = None,
    output: pathlib.Path | None = None,
    *,
    input_bitcode: pathlib.Path | None = None,
    production_flags: bool = False,
    post_prep: bool = False,
) -> tuple[str, ...]:
    # A benchmark trained on its own workload uses the higher cold cutoff, so
    # its IR keeps the functions that workload runs speed-shaped. The measured
    # benchmark candidates pass `production_flags` to build the way fx does.
    profile = profile_path or paths.merged_profile
    production = production_flags or paths.selector == "fx"
    if post_prep and production:
        flags = USE_POST_PREP_FLAGS
    else:
        flags = USE_FLAGS if production else BENCHMARK_USE_FLAGS
    return (
        str(toolchain.opt),
        *flags,
        f"-profile-file={profile}",
        str(input_bitcode or paths.bitcode),
        "-o",
        str(output or paths.profile_use_base_bitcode),
    )


def outline_ir_argv(
    toolchain: Toolchain,
    source: pathlib.Path,
    output: pathlib.Path,
) -> tuple[str, ...]:
    return (
        str(toolchain.opt),
        *IR_OUTLINER_FLAGS,
        str(source),
        "-o",
        str(output),
    )


def cleanup_outlined_ir_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> tuple[str, ...]:
    return (
        str(toolchain.opt),
        *OUTLINE_CLEANUP_FLAGS,
        *toolchain.platform.public_api_flags(toolchain, paths),
        str(paths.outlined_bitcode),
        "-o",
        str(paths.profile_use_bitcode),
    )


def instrumented_run_argv(
    paths: PipelinePaths,
    arguments: Sequence[str],
) -> tuple[str, ...]:
    return (str(paths.instrumented_binary), *arguments)


def candidate_object_argv(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    production_flags: bool = False,
) -> tuple[str, ...]:
    # A second outliner pass can fold sequences exposed by the first. It runs
    # wherever the outliner runs: AArch64, and cold code on Linux x86_64. On
    # AArch64, each size-optimized function also saves and restores its
    # callee-saved registers through a shared frame helper instead of inline.
    # The measured benchmark candidates pass `production_flags` so the heavy
    # gates measure the code generation fx ships. A benchmark trained on its
    # own workload keeps the default code generation.
    production = production_flags or paths.selector == "fx"
    if production:
        target_flags = FX_AARCH64_CODEGEN_FLAGS if toolchain.target in _AARCH64_TARGETS else ()
        codegen_flags = (*FX_CODEGEN_FLAGS, *target_flags)
    else:
        codegen_flags = ()
    return (
        str(toolchain.llc),
        "-filetype=obj",
        "-O=2",
        *codegen_flags,
        *toolchain.platform.candidate_object_flags(paths),
        str(paths.profile_use_bitcode),
        "-o",
        str(paths.profile_use_object),
    )


# A ReleaseSafe build of fx takes about 7 minutes on the PGSO runners and the
# unit test executable up to about 13, so this only ends a build that hangs.
ZIG_BUILD_TIMEOUT_S = 1800


def build_control(
    toolchain: Toolchain,
    spec: ArtifactSpec,
    paths: PipelinePaths,
) -> pathlib.Path:
    result = run_checked(
        (
            *zig_build_argv(toolchain, spec, paths, emit_ir=False),
            *toolchain.platform.CONTROL_BUILD_FLAGS,
        ),
        cwd=spec.repo_root,
        env=zig_build_env(paths),
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        log_path=paths.logs / "build-control.json",
    )
    _require_nonempty_file(paths.control_binary, "ReleaseSafe control")
    toolchain.platform.record_control_build(toolchain, result, paths)
    return paths.control_binary


# Zig 0.17.1 writes `-femit-llvm-bc` after LLVM has optimized the module, but
# PGSO instruments and optimizes the module Zig generated, which is what 0.17.0
# wrote there. Only `--verbose-llvm-bc=PATH` still writes that module, and
# `zig build` can't pass it to one step, so `pgso-ir` runs a no-emit check
# (`-fno-emit-bin`) with `--verbose` and the compile it printed runs again with
# `--verbose-llvm-bc=PATH` (either `-fno-emit-bin` for bitcode-only builds or
# `-femit-bin=CONTROL` to emit both the ReleaseSafe control binary and
# unoptimized bitcode in one `zig build-exe` pass).
def unoptimized_bitcode_argv(
    build_output: str,
    bitcode: pathlib.Path,
    *,
    control_binary: pathlib.Path | None = None,
    control_cache: pathlib.Path | None = None,
    control_flags: Sequence[str] = (),
) -> tuple[str, ...]:
    """The compile `zig build pgso-ir --verbose` printed, changed to write the
    module Zig generated to `bitcode` (and optionally the ReleaseSafe control
    binary in the same `zig build-exe` pass)."""
    compiles = [
        command
        for command in zig_verbose.commands(build_output)
        if " -fno-emit-bin" in command or " -femit-llvm-bc" in command
    ]
    if len(compiles) != 1:
        raise PgsoError(f"pgso-ir must print one compile that emits LLVM bitcode, found {len(compiles)}")
    argv = shlex.split(compiles[0])
    emit_markers = argv.count("-fno-emit-bin") + argv.count("-femit-llvm-bc")
    if emit_markers != 1 or argv.count("--listen=-") != 1:
        raise PgsoError(f"unexpected pgso-ir compile: {compiles[0]}")
    kept: list[str] = []
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument in ("-femit-llvm-bc", "--listen=-", "-fno-emit-bin") or argument.startswith("-femit-bin"):
            index += 1
            continue
        if control_cache is not None and argument == "--cache-dir" and index + 1 < len(argv):
            kept.extend(("--cache-dir", str(control_cache)))
            index += 2
            continue
        if control_cache is not None and argument.startswith("--cache-dir="):
            kept.append(f"--cache-dir={control_cache}")
            index += 1
            continue
        kept.append(argument)
        index += 1
    # Without `--listen=-`, `zig test` would run the tests it built.
    no_exec = ("--test-no-exec",) if kept[1:2] == ["test"] else ()
    if control_binary is not None:
        return (
            *kept,
            *no_exec,
            f"-femit-bin={control_binary}",
            f"--verbose-llvm-bc={bitcode}",
            *control_flags,
        )
    return (*kept, *no_exec, "-fno-emit-bin", f"--verbose-llvm-bc={bitcode}")


def _pgso_ir_cache_key(ir_cache: pathlib.Path) -> str:
    """Hash Zig's local cache manifests for `pgso-ir` so a repeated emit on
    unchanged sources reuses the first unoptimized bitcode, while any source or
    option change invalidates the cache key."""
    manifest_dir = ir_cache / "h"
    try:
        entries = sorted(
            entry.name
            for entry in manifest_dir.iterdir()
            if entry.name != "timestamp"
        )
    except OSError as error:
        raise PgsoError(
            f"could not read pgso-ir cache manifests: {path_error(manifest_dir, error)}"
        ) from error
    if not entries:
        raise PgsoError(f"pgso-ir cache manifests are missing: {manifest_dir}")
    digest = hashlib.sha256()
    for name in entries:
        manifest_path = manifest_dir / name
        try:
            data = manifest_path.read_bytes()
        except OSError as error:
            raise PgsoError(
                f"could not read pgso-ir cache manifest: {path_error(manifest_path, error)}"
            ) from error
        digest.update(name.encode("utf-8", errors="surrogateescape"))
        digest.update(b"\0")
        digest.update(data)
        digest.update(b"\0")
    return digest.hexdigest()


def _store_kept_unoptimized_bitcode(bitcode: pathlib.Path, kept: pathlib.Path) -> None:
    make_folder(kept.parent, "unoptimized bitcode cache")
    staged = kept.with_name(kept.name + ".staged")
    made = False
    try:
        copy_file(bitcode, staged, "unoptimized bitcode", "kept unoptimized bitcode")
        made = True
        move_file(staged, kept, "kept unoptimized bitcode")
    except PgsoError as error:
        if made:
            remove_left_file(staged, "staged unoptimized bitcode", error, made=True)
        raise
    except BaseException as error:
        remove_left_file(staged, "staged unoptimized bitcode", error, made=made)
        raise


def _finalize_emitted_bitcode(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    expected_sha256: str | None = None,
) -> str:
    # Every job derives instrumentation and profile use from this file, so
    # the helper attributes are part of the recorded bitcode identity.
    staged = paths.bitcode.with_name(paths.bitcode.name + ".staged")
    made = False
    try:
        run_checked(
            ir_size_argv(toolchain, "outline-helpers", paths.bitcode, staged),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "outline-helpers.json",
            require_empty_stderr=True,
        )
        made = True
        _require_nonempty_file(staged, "outlined-helper bitcode")
        _require_bitcode_header(staged)
        move_file(staged, paths.bitcode, "ReleaseSafe LLVM bitcode")
    except BaseException as error:
        # Also on Ctrl+C: no outlined-helper bitcode is left behind.
        remove_left_file(staged, "outlined-helper bitcode", error, made=made)
        raise
    digest = read_sha256(paths.bitcode, "ReleaseSafe LLVM bitcode")
    if expected_sha256 is not None:
        validate_bitcode_hash(paths.bitcode, expected_sha256)
    return digest


def build_control_and_bitcode(
    toolchain: Toolchain,
    spec: ArtifactSpec,
    paths: PipelinePaths,
) -> tuple[pathlib.Path, str]:
    """Emit the ReleaseSafe control binary and unoptimized LLVM bitcode in one
    `zig build-exe` pass after discovering the compile command via the no-emit
    `pgso-ir` check."""
    build = run_checked(
        (*zig_build_argv(toolchain, spec, paths, emit_ir=True), "--verbose"),
        cwd=spec.repo_root,
        env=zig_build_env(paths),
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        log_path=paths.logs / "emit-bitcode.json",
    )
    if build.stdout_truncated or build.stderr_truncated:
        raise PgsoError("pgso-ir output was truncated before its compile command")
    cache_key = _pgso_ir_cache_key(paths.ir_cache)
    kept = paths.ir_cache / "pgso-unoptimized" / f"{cache_key}.bc"
    compile_argv = unoptimized_bitcode_argv(
        build.stdout + "\n" + build.stderr,
        paths.bitcode,
        control_binary=paths.control_binary,
        control_cache=paths.control_cache,
        control_flags=toolchain.platform.CONTROL_BUILD_FLAGS,
    )
    make_folder(paths.control_binary.parent, "control binary folder")
    remove_file(paths.bitcode, "stale bitcode", missing_ok=True)
    result = run_checked(
        compile_argv,
        cwd=spec.repo_root,
        env=zig_build_env(paths),
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        log_path=paths.logs / "build-control.json",
    )
    _require_nonempty_file(paths.control_binary, "ReleaseSafe control")
    toolchain.platform.record_control_build(toolchain, result, paths)
    _require_nonempty_file(paths.bitcode, "ReleaseSafe LLVM bitcode")
    if read_start(paths.bitcode, 4, "ReleaseSafe LLVM bitcode") != BITCODE_MAGICS[0]:
        raise PgsoError(f"ReleaseSafe LLVM bitcode was not written by Zig: {paths.bitcode}")
    _store_kept_unoptimized_bitcode(paths.bitcode, kept)
    digest = _finalize_emitted_bitcode(toolchain, paths)
    return paths.control_binary, digest


def emit_bitcode(
    toolchain: Toolchain,
    spec: ArtifactSpec,
    paths: PipelinePaths,
    *,
    expected_sha256: str | None = None,
) -> str:
    build = run_checked(
        (*zig_build_argv(toolchain, spec, paths, emit_ir=True), "--verbose"),
        cwd=spec.repo_root,
        env=zig_build_env(paths),
        timeout_s=ZIG_BUILD_TIMEOUT_S,
        log_path=paths.logs / "emit-bitcode.json",
    )
    if build.stdout_truncated or build.stderr_truncated:
        raise PgsoError("pgso-ir output was truncated before its compile command")
    compile_argv = unoptimized_bitcode_argv(build.stdout + "\n" + build.stderr, paths.bitcode)
    # A compile is not byte-identical to the one before it: the path of the
    # builtin.zig Zig generates, which the debug info records, changes on
    # every fresh compile. A later emit in the same run must match the first,
    # so the module is kept under the hash of Zig's `pgso-ir` cache manifests,
    # which stays unchanged on a cache hit and changes on any source edit.
    cache_key = _pgso_ir_cache_key(paths.ir_cache)
    kept = paths.ir_cache / "pgso-unoptimized" / f"{cache_key}.bc"
    try:
        # is_file() is False on Python 3.14 for a module it cannot check,
        # which would compile again and keep that compile instead.
        kept_found = checked_is_file(kept)
    except OSError as error:
        raise PgsoError(f"could not read kept unoptimized bitcode: {path_error(kept, error)}") from error
    if kept_found:
        copy_file(kept, paths.bitcode, "kept unoptimized bitcode", "unoptimized bitcode")
    else:
        remove_file(paths.bitcode, "stale bitcode", missing_ok=True)
        run_checked(
            compile_argv,
            cwd=spec.repo_root,
            env=zig_build_env(paths),
            timeout_s=ZIG_BUILD_TIMEOUT_S,
            log_path=paths.logs / "emit-unoptimized-bitcode.json",
        )
    _require_nonempty_file(paths.bitcode, "ReleaseSafe LLVM bitcode")
    # Zig's own writer never wraps; LLVM's wraps Darwin bitcode.
    if read_start(paths.bitcode, 4, "ReleaseSafe LLVM bitcode") != BITCODE_MAGICS[0]:
        raise PgsoError(f"ReleaseSafe LLVM bitcode was not written by Zig: {paths.bitcode}")
    if not kept_found:
        _store_kept_unoptimized_bitcode(paths.bitcode, kept)
    return _finalize_emitted_bitcode(toolchain, paths, expected_sha256=expected_sha256)


def _removed(path: pathlib.Path) -> bool:
    """Removes `path` if it is there. False when it is left."""
    try:
        path.unlink(missing_ok=True)
    except OSError:
        return False
    return True


def _require_bitcode_header(path: pathlib.Path) -> None:
    if read_start(path, 4, "LLVM bitcode") not in BITCODE_MAGICS:
        raise PgsoError(f"invalid LLVM bitcode header: {path}")


def _check_size_pass_not_skipped(
    pass_name: str,
    stdout: str,
    *,
    selector: str,
    allowed_reasons: Sequence[str] = (),
) -> None:
    """Fail loudly for the shipped `fx` artifact when a whole-module size pass
    skips unexpectedly; for non-`fx` artifacts (unit tests, benchmarks), warn
    and continue while keeping the skip in the pass summary log."""
    try:
        summary = json.loads(stdout)
    except json.JSONDecodeError as error:
        raise PgsoError(f"{pass_name} printed no JSON: {stdout!r}") from error
    if not isinstance(summary, dict):
        raise PgsoError(f"{pass_name} printed a non-object JSON summary: {stdout!r}")
    skipped = summary.get("skipped")
    if skipped is None or skipped in allowed_reasons:
        return
    details = []
    if summary.get("function"):
        details.append(f"in {summary['function']}")
    if summary.get("user_kind"):
        details.append(f"user={summary['user_kind']}")
    suffix = f" ({', '.join(details)})" if details else ""
    if selector == "fx":
        raise PgsoError(f"{pass_name} skipped: {skipped}{suffix}")
    emit_progress(f"warning: {selector}: {pass_name} skipped: {skipped}{suffix}")


def rewrite_sparse_constants(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    no_merge_functions: pathlib.Path | None = None,
    cold_rodata_exclude_functions: pathlib.Path | None = None,
    exclude_cold_scheduling_functions: pathlib.Path | None = None,
) -> None:
    """Replace copies of mostly undefined constants with their defined stores,
    pack the constants that are still referenced into one blob, move
    mostly empty writable globals to zero-fill, read error names through one
    function over a compact table, and for `fx` and `unit_tests` lower cold
    constant-length memory intrinsics to `nobuiltin` libc calls."""
    rewritten = paths.profile_use_bitcode.with_name(
        paths.profile_use_bitcode.name + ".sparse"
    )
    overlaid = paths.profile_use_bitcode.with_name(
        paths.profile_use_bitcode.name + ".overlaid"
    )
    zero_filled = paths.profile_use_bitcode.with_name(
        paths.profile_use_bitcode.name + ".zero-filled"
    )
    compacted = paths.profile_use_bitcode.with_name(
        paths.profile_use_bitcode.name + ".compacted"
    )
    run_checked(
        ir_size_argv(
            toolchain,
            "sparse-constants",
            paths.profile_use_bitcode,
            rewritten,
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "sparse-constants.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(rewritten, "sparse-constant bitcode")
    run_checked(
        ir_size_argv(toolchain, "overlay-constants", rewritten, overlaid),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "overlay-constants.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(overlaid, "overlaid-constant bitcode")
    remove_file(rewritten, "intermediate bitcode")
    zero_fill_result = run_checked(
        ir_size_argv(toolchain, "zero-fill-globals", overlaid, zero_filled),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "zero-fill-globals.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(zero_filled, "zero-filled bitcode")
    _check_size_pass_not_skipped(
        "zero-fill-globals",
        zero_fill_result.stdout,
        selector=paths.selector,
        allowed_reasons=() if paths.selector == "fx" else ("no main",),
    )
    remove_file(overlaid, "intermediate bitcode")
    compact_result = run_checked(
        ir_size_argv(toolchain, "compact-error-names", zero_filled, compacted),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "compact-error-names.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(compacted, "compacted-error-name bitcode")
    _check_size_pass_not_skipped(
        "compact-error-names",
        compact_result.stdout,
        selector=paths.selector,
        allowed_reasons=("no error name table",),
    )
    remove_file(zero_filled, "intermediate bitcode")
    cleanup_input = compacted
    if paths.selector in ("fx", "unit_tests"):
        tail_merged = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".tail-merged"
        )
        run_checked(
            ir_size_argv(toolchain, "tail-merge-strings", compacted, tail_merged),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "tail-merge-strings.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(tail_merged, "tail-merged-strings bitcode")
        remove_file(compacted, "intermediate bitcode")
        memops = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".memops"
        )
        cold_memops_options: tuple[str, ...] = (
            ("--fixed-helpers",)
            if toolchain.target == "x86_64-linux" and paths.selector in ("fx", "unit_tests")
            else ()
        )
        run_checked(
            ir_size_argv(toolchain, "cold-memops", tail_merged, memops, options=cold_memops_options),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "cold-memops.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(memops, "cold-memops bitcode")
        remove_file(tail_merged, "intermediate bitcode")
        cleanup_input = memops
    if paths.selector in ("fx", "unit_tests"):
        merged_similar = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".merged-similar"
        )
        exclude_path: pathlib.Path | None = None
        if no_merge_functions is not None:
            try:
                if not checked_is_file(no_merge_functions):
                    raise PgsoError(f"no-merge function list is missing: {display(str(no_merge_functions))}")
                listed = no_merge_functions.read_text(encoding="utf-8", errors="surrogateescape")
            except OSError as error:
                # The same rule as the opt-size list in apply_profile: a list
                # that cannot be read, or one in a folder without search
                # permission (`checked_is_file`), is an error that names it.
                raise PgsoError(
                    f"could not read no-merge function list: {display(str(no_merge_functions))}: {error.strerror or error}"
                ) from error
            if listed.strip():
                exclude_path = no_merge_functions
        run_checked(
            merge_similar_cold_argv(
                toolchain,
                cleanup_input,
                merged_similar,
                exclude_functions=exclude_path,
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "merge-similar-cold.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(merged_similar, "merge-similar-cold bitcode")
        remove_file(cleanup_input, "intermediate bitcode")
        cleanup_input = merged_similar
        compressed_rodata = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".cold-rodata"
        )
        cold_exclude_path: pathlib.Path | None = exclude_path
        if cold_rodata_exclude_functions is not None:
            try:
                # checked_is_file: on 3.14 is_file() says False for a file in
                # a folder that cannot be searched, and the list was missing.
                if not checked_is_file(cold_rodata_exclude_functions):
                    raise PgsoError(
                        f"cold-rodata exclude list is missing: {display(str(cold_rodata_exclude_functions))}"
                    )
                cold_listed = cold_rodata_exclude_functions.read_text(
                    encoding="utf-8", errors="surrogateescape"
                )
            except OSError as error:
                raise PgsoError(
                    f"could not read cold-rodata exclude list: "
                    f"{display(str(cold_rodata_exclude_functions))}: {error.strerror or error}"
                ) from error
            if not cold_listed.strip():
                raise PgsoError(
                    f"cold-rodata exclude list is empty: {display(str(cold_rodata_exclude_functions))}"
                )
            cold_exclude_path = cold_rodata_exclude_functions
        cold_rodata_options = (
            ("--exclude-functions", str(cold_exclude_path))
            if cold_exclude_path is not None
            else ()
        )
        cold_rodata_result = run_checked(
            ir_size_argv(
                toolchain,
                "compress-cold-rodata",
                cleanup_input,
                compressed_rodata,
                options=cold_rodata_options,
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "compress-cold-rodata.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(compressed_rodata, "compress-cold-rodata bitcode")
        _check_size_pass_not_skipped(
            "compress-cold-rodata",
            cold_rodata_result.stdout,
            selector=paths.selector,
            allowed_reasons=(),
        )
        remove_file(cleanup_input, "intermediate bitcode")
        cleanup_input = compressed_rodata
        ptr_overlaid = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".ptr-overlaid"
        )
        run_checked(
            ir_size_argv(toolchain, "overlay-pointer-constants", cleanup_input, ptr_overlaid),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "overlay-pointer-constants.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(ptr_overlaid, "pointer-overlaid bitcode")
        remove_file(cleanup_input, "intermediate bitcode")
        cleanup_input = ptr_overlaid
    if toolchain.target == "aarch64-linux" and paths.selector in ("fx", "unit_tests"):
        cold_sched = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".cold-sched"
        )
        sched_options: tuple[str, ...] = ()
        if exclude_cold_scheduling_functions is not None:
            _require_nonempty_file(
                exclude_cold_scheduling_functions,
                "cold-arm64-scheduling exclude function list",
            )
            sched_options = ("--exclude-functions", str(exclude_cold_scheduling_functions))
        run_checked(
            ir_size_argv(
                toolchain,
                "cold-arm64-scheduling",
                cleanup_input,
                cold_sched,
                sched_options,
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "cold-arm64-scheduling.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(cold_sched, "cold-arm64-scheduling bitcode")
        remove_file(cleanup_input, "intermediate bitcode")
        cleanup_input = cold_sched
    if paths.selector in ("fx", "unit_tests"):
        # Run after all helper-emitting passes (`cold-memops`, `merge-similar-cold`,
        # `compress-cold-rodata`) so every cold `minsize` helper gets
        # `"frame-pointer"="non-leaf"` while hot functions stay `"none"`. Later
        # `zeroext-i16` and `name-functions` only edit attributes or linkage.
        cold_fp = paths.profile_use_bitcode.with_name(
            paths.profile_use_bitcode.name + ".cold-fp"
        )
        run_checked(
            ir_size_argv(
                toolchain,
                "cold-frame-pointer",
                cleanup_input,
                cold_fp,
                options=("--mode", "non-leaf"),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "cold-frame-pointer.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(cold_fp, "cold-frame-pointer bitcode")
        remove_file(cleanup_input, "intermediate bitcode")
        cleanup_input = cold_fp
    run_checked(
        (
            str(toolchain.opt),
            *SPARSE_CLEANUP_FLAGS,
            str(cleanup_input),
            "-o",
            str(paths.profile_use_bitcode),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "sparse-cleanup.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.profile_use_bitcode, "profile-use bitcode")
    remove_file(cleanup_input, "intermediate bitcode")


def validate_bitcode_hash(path: pathlib.Path, expected_sha256: str) -> None:
    actual_sha256 = read_sha256(path, "bitcode")
    if actual_sha256 != expected_sha256:
        raise PgsoError(
            "bitcode identity mismatch: "
            f"expected {expected_sha256}, got {actual_sha256}"
        )


def parse_compiler_runtime(
    output: str,
    *,
    cwd: pathlib.Path | None = None,
) -> pathlib.Path:
    lines = tuple(line.strip() for line in output.splitlines() if line.strip())
    link_lines = tuple(line for line in lines if line.startswith("zig ld "))
    unknown_lines = tuple(
        line
        for line in lines
        if not line.startswith(("zig ar ", "zig ld "))
    )
    if len(link_lines) != 1 or unknown_lines:
        raise PgsoError(
            "unexpected compiler runtime probe output; expected one zig ld line"
        )
    if cwd is None:
        matches = re.findall(
            r"(?<![^\s\"'])(/[^\s\"']*libcompiler_rt\.a)(?![^\s\"'])",
            link_lines[0],
        )
        unique = tuple(dict.fromkeys(matches))
        if len(unique) != 1:
            raise PgsoError(
                "compiler runtime probe must contain exactly one absolute "
                f"libcompiler_rt.a path; found {len(unique)}"
            )
        return pathlib.Path(unique[0])
    # Zig 0.17 prints paths inside ZIG_GLOBAL_CACHE_DIR relative to cwd even
    # when ZIG_GLOBAL_CACHE_DIR itself is absolute (for example
    # cache/global/o/.../libcompiler_rt.a when cwd is paths.root).
    base = resolved(cwd, "compiler runtime probe working directory")
    raw_matches = re.findall(
        r"(?<![^\s\"'])((?:[^\s\"']*/)?libcompiler_rt\.a)(?![^\s\"'])",
        link_lines[0],
    )
    found_paths: list[pathlib.Path] = []
    seen: set[pathlib.Path] = set()
    for raw in raw_matches:
        candidate = pathlib.Path(raw)
        if not candidate.is_absolute():
            candidate = resolved(base / candidate, "Zig compiler runtime archive")
        key = resolved(candidate, "Zig compiler runtime archive")
        if key not in seen:
            seen.add(key)
            found_paths.append(candidate)
    if len(found_paths) != 1:
        raise PgsoError(
            "compiler runtime probe must contain exactly one absolute "
            f"libcompiler_rt.a path; found {len(found_paths)}"
        )
    return found_paths[0]


def validate_archive_unchanged(
    archive: pathlib.Path,
    expected_sha256: str,
) -> None:
    actual_sha256 = read_sha256(archive, "compiler runtime archive")
    if actual_sha256 != expected_sha256:
        raise PgsoError(
            "compiler runtime archive changed during extraction: "
            f"expected {expected_sha256}, got {actual_sha256}"
        )


def _discover_compiler_runtime(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    objects: Sequence[pathlib.Path] | None = None,
) -> pathlib.Path:
    probe_objects = tuple(objects) if objects is not None else (paths.instrumented_object,)
    result = run_checked(
        (
            str(toolchain.zig),
            "cc",
            "-target",
            toolchain.target,
            "-###",
            *(str(obj) for obj in probe_objects),
            str(toolchain.profile_runtime),
            "-o",
            str(paths.instrumented / "runtime-probe"),
        ),
        cwd=paths.root,
        env=zig_build_env(paths),
        timeout_s=120,
        log_path=paths.logs / "compiler-runtime-probe.json",
    )
    archive = parse_compiler_runtime(
        result.stdout + "\n" + result.stderr,
        cwd=paths.root,
    )
    _require_nonempty_file(archive, "Zig compiler runtime archive")
    return archive


def _extract_compiler_runtime(
    toolchain: Toolchain,
    archive: pathlib.Path,
    paths: PipelinePaths,
    *,
    destination: pathlib.Path | None = None,
    log_stem: str = "compiler-runtime",
) -> pathlib.Path:
    directory = paths.compiler_runtime if destination is None else destination
    make_folder(directory, "compiler runtime extraction directory")
    try:
        occupied = any(directory.iterdir())
    except OSError as error:
        raise PgsoError(f"could not read compiler runtime extraction directory: {path_error(directory, error)}") from error
    if occupied:
        raise PgsoError(
            f"compiler runtime extraction directory is not empty: "
            f"{directory}"
        )
    archive_sha256 = read_sha256(archive, "compiler runtime archive")
    listed = run_checked(
        (str(toolchain.llvm_ar), "t", str(archive)),
        cwd=directory,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / f"{log_stem}-list.json",
        require_empty_stderr=True,
    )
    members = tuple(line.strip() for line in listed.stdout.splitlines() if line.strip())
    if len(members) != 1:
        raise PgsoError(
            f"Zig compiler runtime must contain one object; found {len(members)}"
        )
    member = members[0]
    if pathlib.Path(member).name != member or member in (".", ".."):
        raise PgsoError(f"unsafe compiler runtime archive member: {member}")

    run_checked(
        (str(toolchain.llvm_ar), "x", str(archive)),
        cwd=directory,
        env=os.environ.copy(),
        timeout_s=60,
        log_path=paths.logs / f"{log_stem}-extract.json",
        require_empty_stderr=True,
    )
    extracted = directory / member
    _require_nonempty_file(extracted, "extracted Zig compiler runtime object")
    extracted.chmod(0o644)
    if stat.S_IMODE(extracted.stat().st_mode) != 0o644:
        raise PgsoError(f"could not set compiler runtime object mode: {extracted}")
    validate_archive_unchanged(archive, archive_sha256)
    return extracted


def collect_instrumented_profile(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    training_argv: Sequence[str],
    training_name: str,
    timeout_s: float = 60,
) -> tuple[pathlib.Path, ...]:
    if not is_scenario_name(training_name):
        raise PgsoError(f"invalid instrumented training name: {training_name}")
    _require_nonempty_file(paths.instrumented_binary, "instrumented executable")
    before = raw_profiles(paths.raw_profiles)
    environment = _runtime_environment(paths)
    environment["LLVM_PROFILE_FILE"] = str(paths.raw_profile_pattern)
    run_checked(
        instrumented_run_argv(paths, training_argv),
        cwd=paths.root,
        env=environment,
        timeout_s=timeout_s,
        log_path=paths.logs / f"instrumented-{training_name}.json",
        require_empty_stderr=True,
    )
    generated = tuple(sorted(raw_profiles(paths.raw_profiles) - before))
    if len(generated) != 1:
        raise PgsoError(
            f"instrumented {training_name} must create one raw profile; "
            f"found {len(generated)}"
        )
    _require_nonempty_file(generated[0], "instrumented smoke raw profile")
    return generated


INSTRUMENTED_LLC_MAX_SHARDS = 8


def instrumented_llc_shards(shards: int | None = None) -> int:
    if shards is None:
        return min(INSTRUMENTED_LLC_MAX_SHARDS, max(1, os.cpu_count() or 1))
    if shards < 1:
        raise PgsoError("instrumented llc shards must be at least 1")
    return shards


def _compile_instrumented_objects(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    shards: int | None = None,
) -> tuple[pathlib.Path, ...]:
    shard_count = instrumented_llc_shards(shards)
    if shard_count == 1:
        run_checked(
            (
                str(toolchain.llc),
                "-filetype=obj",
                "-O=2",
                str(paths.instrumented_bitcode),
                "-o",
                str(paths.instrumented_object),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "instrumented-object.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(paths.instrumented_object, "instrumented object")
        return (paths.instrumented_object,)

    split_dir = paths.instrumented / "split"
    if present(split_dir):
        shutil.rmtree(split_dir)
    make_folder(split_dir, "instrumented split bitcode folder")
    split_prefix = f"{split_dir / paths.binary_name}."
    run_checked(
        (
            str(toolchain.llvm_split),
            f"-j={shard_count}",
            "-o",
            split_prefix,
            str(paths.instrumented_bitcode),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "instrumented-split.json",
        require_empty_stderr=True,
    )
    shard_bitcodes = tuple(
        split_dir / f"{paths.binary_name}.{index}" for index in range(shard_count)
    )
    for shard_bc in shard_bitcodes:
        _require_nonempty_file(shard_bc, "instrumented split bitcode")

    def compile_shard(index: int, shard_bc: pathlib.Path) -> pathlib.Path:
        shard_obj = split_dir / f"{paths.binary_name}.{index}.o"
        run_checked(
            (
                str(toolchain.llc),
                "-filetype=obj",
                "-O=2",
                str(shard_bc),
                "-o",
                str(shard_obj),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / f"instrumented-object-{index}.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(shard_obj, "instrumented shard object")
        return shard_obj

    return tuple(
        run_build_steps(
            tuple(
                (lambda i=index, bc=shard_bc: compile_shard(i, bc))
                for index, shard_bc in enumerate(shard_bitcodes)
            ),
            workers=shard_count,
        )
    )


def build_instrumented(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, str],
    *,
    training_argv: Sequence[str] = ("help",),
    training_name: str = "help",
    llc_shards: int | None = None,
) -> tuple[pathlib.Path, ...]:
    _require_nonempty_file(paths.bitcode, "ReleaseSafe LLVM bitcode")
    run_checked(
        instrumentation_argv(toolchain, paths),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "instrument-bitcode.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.instrumented_bitcode, "instrumented bitcode")
    objects = _compile_instrumented_objects(toolchain, paths, shards=llc_shards)

    toolchain.platform.link_instrumented(toolchain, paths, control, objects=objects)

    return collect_instrumented_profile(
        toolchain,
        paths,
        training_argv=training_argv,
        training_name=training_name,
    )


def merge_profile_batch(
    toolchain: Toolchain,
    raw_profiles: Sequence[pathlib.Path],
    merged_profile: pathlib.Path,
    log_path: pathlib.Path,
) -> int:
    if not raw_profiles:
        raise PgsoError("raw profile batch is empty")
    if len(set(raw_profiles)) != len(raw_profiles):
        raise PgsoError("raw profile batch contains duplicate paths")
    for raw_profile in raw_profiles:
        _require_nonempty_file(raw_profile, "raw profile")
    inputs: list[pathlib.Path] = []
    try:
        # exists() is False on Python 3.14 for a path it cannot check, which
        # would merge without the profiles merged so far.
        accumulated = present(merged_profile)
    except OSError as error:
        raise PgsoError(f"could not read merged profile accumulator: {path_error(merged_profile, error)}") from error
    if accumulated:
        _require_nonempty_file(merged_profile, "merged profile accumulator")
        inputs.append(merged_profile)
    inputs.extend(raw_profiles)
    _merge_profiles(toolchain, inputs, merged_profile, log_path)
    for raw_profile in raw_profiles:
        remove_file(raw_profile, "raw profile")
    return len(raw_profiles)


def _merge_profiles(
    toolchain: Toolchain,
    inputs: Sequence[pathlib.Path],
    output: pathlib.Path,
    log_path: pathlib.Path,
) -> None:
    make_folder(output.parent, "merged profile folder")
    temporary = output.with_name(f".{output.name}.{uuid.uuid4().hex}.tmp")
    made = False
    try:
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "merge",
                "--num-threads=1",
                TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
                "-o",
                str(temporary),
                *(str(path) for path in inputs),
            ),
            cwd=output.parent,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=log_path,
            require_empty_stderr=True,
        )
        # llvm-profdata ended well, so the profile is there, even when its
        # folder can no longer be searched.
        made = True
        _require_nonempty_file(temporary, "temporary merged profile")
        move_file(temporary, output, "merged profile")
    except BaseException as error:
        # Also on Ctrl+C: llvm-profdata may have made the temporary profile.
        remove_left_file(temporary, "merged profile", error, made=made)
        raise


def keep_startup_profile(
    toolchain: Toolchain,
    raw_profiles: Sequence[pathlib.Path],
    output: pathlib.Path,
    log_path: pathlib.Path,
) -> None:
    """Merge one startup scenario's raw profiles into `output`.

    The raw profiles stay in place for the shared training merge, which
    deletes them.
    """
    if not raw_profiles:
        raise PgsoError("startup scenario produced no raw profile")
    try:
        # exists() is False on Python 3.14 for a path it cannot check.
        kept = present(output)
    except OSError as error:
        raise PgsoError(f"could not read startup profile: {path_error(output, error)}") from error
    if kept:
        raise PgsoError(f"startup profile already exists: {output}")
    for raw_profile in raw_profiles:
        _require_nonempty_file(raw_profile, "raw profile")
    _merge_profiles(toolchain, raw_profiles, output, log_path)


def _bare_profile_name(name: str) -> str:
    # Profile records name a function as `<module>;<name>`.
    return name.split(";", 1)[1] if ";" in name else name


def executed_functions(show_text: str) -> set[str]:
    """The functions with a nonzero block count in `llvm-profdata show
    --all-functions --counts` output."""
    executed: set[str] = set()
    current: str | None = None
    for line in show_text.splitlines():
        header = re.match(r"^  (\S.*):$", line)
        if header:
            current = header.group(1)
            continue
        counts = re.match(r"^    Block counts: \[(.*)\]$", line)
        if counts and current is not None:
            if any(int(value) for value in counts.group(1).split(",") if value.strip()):
                executed.add(_bare_profile_name(current))
            current = None
    return executed


def remove_profile_records(text: str, names: set[str]) -> tuple[str, set[str]]:
    """Drop the records of `names` from a text profile.

    Returns the remaining text and the names whose records were removed.
    Header lines, comments, and the temporal trace block stay.
    """
    lines = text.splitlines(keepends=True)
    kept: list[str] = []
    removed: set[str] = set()
    index = 0
    while index < len(lines):
        line = lines[index]
        if line.startswith((":", "#")) or not line.strip():
            kept.append(line)
            index += 1
            continue
        # A record runs from its name to the next blank line.
        end = index
        while end < len(lines) and lines[end].strip():
            end += 1
        bare = _bare_profile_name(line.strip())
        is_record = end - index >= 4 and lines[index + 1].startswith("# Func Hash")
        if is_record and bare in names:
            removed.add(bare)
        else:
            kept.extend(lines[index:end])
        index = end
    return "".join(kept), removed


def _ensure_profile_prep_bitcode(
    toolchain: Toolchain,
    paths: PipelinePaths,
    seed_input: pathlib.Path,
    expected_bitcode_sha256: str,
) -> pathlib.Path:
    """Run `PROFILE_PREPARATION_PASSES` once per seed bitcode and reuse across stages."""
    prep_bc = paths.candidate / f"{paths.binary_name}.profile-prep.bc"
    prep_sha = paths.candidate / f"{paths.binary_name}.profile-prep.sha256"
    try:
        if checked_is_file(prep_bc) and checked_is_file(prep_sha):
            recorded = json.loads(read_text(prep_sha, "profile prep bitcode digest"))
            if (
                isinstance(recorded, dict)
                and recorded.get("seed_sha256") == expected_bitcode_sha256
                and isinstance(recorded.get("prep_sha256"), str)
                and recorded.get("prep_sha256") == read_sha256(prep_bc, "profile prep bitcode")
            ):
                _require_bitcode_header(prep_bc)
                return prep_bc
    except (OSError, PgsoError, ValueError):
        pass

    remove_file(prep_sha, "profile prep bitcode digest", missing_ok=True)
    run_checked(
        (str(toolchain.opt), f"-passes={PROFILE_PREPARATION_PASSES}", str(seed_input), "-o", str(prep_bc)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "profile-prep.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(prep_bc)
    prep_bc_sha256 = read_sha256(prep_bc, "profile prep bitcode")
    write_text(
        prep_sha,
        json.dumps({"seed_sha256": expected_bitcode_sha256, "prep_sha256": prep_bc_sha256}) + "\n",
        "profile prep bitcode digest",
    )
    return prep_bc


def exempt_cold_startup_functions(
    toolchain: Toolchain,
    paths: PipelinePaths,
    expected_bitcode_sha256: str,
    scenarios: Sequence[str],
    benchmark_profiles: Sequence[pathlib.Path] = (),
) -> dict[str, object]:
    """Keep profile use from compiling the cold startup functions for size.

    Profile use marks the functions it judges cold `minsize`, and that slows
    short commands such as `fx help`. This applies the production profile
    once, then removes from `paths.merged_profile` the records of the startup
    functions that came out `minsize`, so the real profile use and the
    benchmark relinks treat them as unprofiled. Hot startup functions, those
    the build inlined away, and those any of `benchmark_profiles` executes
    keep their records: the heavy benchmarks build from the production
    profile, so removing a record they rely on slows them. It also writes the
    startup functions in first-use order to `paths.startup_order`, which the
    link places first and `apply_profile` keeps out of outlining.
    """
    validate_bitcode_hash(paths.bitcode, expected_bitcode_sha256)
    startup_profiles = [paths.startup_profiles / f"{name}.profdata" for name in scenarios]
    for profile in startup_profiles:
        _require_nonempty_file(profile, "startup profile")
    startup_profile = paths.profiles / "startup.profdata"
    _merge_profiles(toolchain, startup_profiles, startup_profile, paths.logs / "merge-startup.json")

    def profdata(*argv: str, log_name: str) -> None:
        run_checked(
            (str(toolchain.llvm_profdata), *argv),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / log_name,
            require_empty_stderr=True,
        )

    shown = paths.logs / "startup-functions.txt"
    profdata("show", "--all-functions", "--counts", str(startup_profile), "-o", str(shown),
             log_name="startup-functions.json")
    startup = executed_functions(read_text(shown, "startup function listing"))
    if not startup:
        raise PgsoError("startup profiles executed no functions")

    prep_bc = _ensure_profile_prep_bitcode(toolchain, paths, paths.bitcode, expected_bitcode_sha256)
    probe = paths.candidate / f"{paths.binary_name}.startup-probe.bc"
    probe_result = run_checked(
        profile_use_argv(
            toolchain,
            paths,
            paths.merged_profile,
            output=probe,
            input_bitcode=prep_bc,
            production_flags=True,
            post_prep=True,
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "startup-probe-profile-use.json",
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if getattr(probe_result, "stderr_truncated", False):
        raise PgsoError(
            f"startup probe profile use stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({probe_result.stderr_total_chars} characters)"
        )
    check_profile_use_stderr(probe_result.stderr)
    _require_bitcode_header(probe)
    attributes_path = paths.logs / "startup-probe-attributes.json"
    run_checked(
        ir_size_argv(toolchain, "minsize-functions", probe, attributes_path),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "startup-probe-minsize.json",
        require_empty_stderr=True,
    )
    attributes = json.loads(read_text(attributes_path, "startup probe attributes"))
    if not isinstance(attributes, dict):
        raise PgsoError(
            f"minsize-functions wrote a non-object JSON summary: {attributes!r}"
        )
    defined = set(attributes["defined"])
    cold = set(attributes["minsize"])

    def collect_benchmark_executed(index: int, benchmark_profile: pathlib.Path) -> set[str]:
        _require_nonempty_file(benchmark_profile, "benchmark training profile")
        listing = paths.logs / f"startup-benchmark-functions-{index}.txt"
        profdata("show", "--all-functions", "--counts", str(benchmark_profile), "-o", str(listing),
                 log_name=f"startup-benchmark-functions-{index}.json")
        return executed_functions(read_text(listing, "benchmark function listing"))

    benchmark_functions: set[str] = set()
    for functions in run_build_steps(
        tuple(
            lambda index=index, benchmark_profile=benchmark_profile: collect_benchmark_executed(index, benchmark_profile)
            for index, benchmark_profile in enumerate(benchmark_profiles)
        )
    ):
        benchmark_functions |= functions
    exempt = (startup & cold) - benchmark_functions

    text_profile = paths.logs / "production.proftext"
    profdata("merge", "--text", TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG, str(paths.merged_profile), "-o", str(text_profile),
             log_name="production-to-text.json")
    filtered, removed = remove_profile_records(read_text(text_profile, "production text profile"), exempt)
    if removed != exempt:
        raise PgsoError(
            f"cold startup functions without a profile record: {sorted(exempt - removed)[:8]}"
        )
    filtered_text = paths.logs / "production-startup-exempt.proftext"
    write_text(filtered_text, filtered, "startup-exempt text profile")
    original = paths.profiles / "merged-before-startup-exemption.profdata"
    copy_file(paths.merged_profile, original, "merged profile", "profile before startup exemption")
    _merge_profiles(toolchain, (filtered_text,), paths.merged_profile, paths.logs / "production-startup-exempt.json")

    startup_order = paths.logs / "startup-profile.order"
    profdata("order", str(startup_profile), "-o", str(startup_order), log_name="startup-profile-order.json")
    first_use = [
        line.strip()
        for line in read_text(startup_order, "startup profile order").splitlines()
        if line.strip() and not line.startswith("#")
    ]
    order = first_use + sorted(startup - set(first_use))
    write_text(paths.startup_order, "".join(f"{name}\n" for name in order), "startup order")
    write_text(paths.startup_exempt, "".join(f"{name}\n" for name in sorted(exempt)), "startup exemption list")
    return {
        "scenarios": list(scenarios),
        "startup_profile_sha256": read_sha256(startup_profile, "startup profile"),
        "startup_functions": len(startup),
        "exempt_functions": len(exempt),
        "kept_for_benchmarks": len(startup & cold & benchmark_functions),
        "kept_hot_functions": len((startup & defined) - cold),
        "not_defined_functions": len(startup - defined),
        "records_removed": len(removed),
        "profile_before_sha256": read_sha256(original, "profile before startup exemption"),
        "profile_sha256": read_sha256(paths.merged_profile, "merged profile"),
        "startup_order_functions": len(order),
        "startup_order_sha256": read_sha256(paths.startup_order, "startup order"),
        "startup_exempt_sha256": read_sha256(paths.startup_exempt, "startup exemption list"),
    }


def collect_no_merge_functions(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    benchmark_profiles: Sequence[pathlib.Path] = (),
    startup_scenarios: Sequence[str] = (),
    allowed_functions: Collection[str] | None = None,
) -> pathlib.Path | None:
    """Write every function executed by a benchmark or startup profile to
    `paths.no_merge_functions` so `merge-similar-cold` leaves them untouched.
    When `allowed_functions` is given, drop names absent from it (for example
    benchmark-only functions not defined in `fx`)."""
    profiles: list[tuple[str, pathlib.Path]] = []
    for index, profile in enumerate(benchmark_profiles):
        _require_nonempty_file(profile, "benchmark training profile")
        profiles.append((f"benchmark-{index}", profile))
    for name in startup_scenarios:
        profile = paths.startup_profiles / f"{name}.profdata"
        _require_nonempty_file(profile, "startup profile")
        profiles.append((f"startup-{name}", profile))
    if not profiles:
        return None

    def collect_profile_executed(tag: str, profile: pathlib.Path) -> set[str]:
        listing = paths.logs / f"no-merge-{tag}.txt"
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "show",
                "--all-functions",
                "--counts",
                str(profile),
                "-o",
                str(listing),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / f"no-merge-{tag}.json",
            require_empty_stderr=True,
        )
        return executed_functions(read_text(listing, "no-merge function listing", errors="surrogateescape"))

    excluded: set[str] = set()
    for functions in run_build_steps(
        tuple(
            lambda tag=tag, profile=profile: collect_profile_executed(tag, profile)
            for tag, profile in profiles
        )
    ):
        excluded |= functions
    if not excluded:
        if paths.selector == "fx":
            raise PgsoError("benchmark and startup profiles executed no functions")
        return None
    if allowed_functions is not None:
        excluded &= set(allowed_functions)
        if not excluded:
            if paths.selector == "fx":
                raise PgsoError("benchmark and startup profiles executed no allowed functions")
            return None
    write_text(
        paths.no_merge_functions,
        "".join(f"{name}\n" for name in sorted(excluded)),
        "no-merge function list",
        errors="surrogateescape",
    )
    return paths.no_merge_functions


_COLD_RODATA_POPULATED_SESSION_COUNT = 40
_COLD_RODATA_POPULATED_TUI_RUNS = 2
_COLD_RODATA_ASK_PROBE_MODEL = "openai/gpt-5"

_COLD_RODATA_CLI_PROBES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("completion-zsh", ("completion", "zsh")),
    ("mcp-help", ("mcp", "--help")),
    ("config-help", ("config", "--help")),
)

_COLD_RODATA_ERROR_CLI_PROBES: tuple[tuple[str, tuple[str, ...], tuple[int, ...]], ...] = (
    ("unknown-flag", ("--definitely-unknown-flag",), (2,)),
)

_COLD_RODATA_POPULATED_CLI_PROBES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("sessions-populated-json", ("sessions", "--json")),
    ("sessions-populated-paginated", ("sessions", "--json", "--limit", "20")),
    ("sessions-populated-text", ("sessions",)),
    ("status-populated-json", ("status", "--json")),
    ("status-populated-text", ("status",)),
    ("config-populated-json", ("config", "--json")),
    ("mcp-list-populated-json", ("mcp", "list", "--json")),
    ("mcp-list-populated-text", ("mcp", "list")),
)

_COLD_RODATA_POPULATED_ERROR_CLI_PROBES: tuple[tuple[str, tuple[str, ...], tuple[int, ...]], ...] = (
    ("resume-missing", ("--resume", "nonexistent-id-xyz"), (1,)),
)

_COLD_RODATA_GOOGLE_STATUS_PROBES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("status-google-populated-json", ("status", "--json")),
    ("status-google-populated-text", ("status",)),
)

_COLD_RODATA_TUI_OFFLINE_ENV: tuple[str, ...] = (
    "FX_GATEWAY_BASE_URL=http://127.0.0.1:9",
    "FX_TEST_GATEWAY_MODELS_URL=http://127.0.0.1:9/coding-agent/v1/models",
    "FX_TEST_GATEWAY_CREDITS_URL=http://127.0.0.1:9/coding-agent/v1/credits",
    "HTTP_PROXY=http://127.0.0.1:9",
    "HTTPS_PROXY=http://127.0.0.1:9",
    "NO_PROXY=127.0.0.1,localhost",
)

_COLD_RODATA_TUI_PROBES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("tui-first-frame", ()),
    ("tui-debug-record", ("FX_DEBUG_RECORD=1",)),
)

_COLD_RODATA_POPULATED_TUI_PROBES: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("tui-populated-mcp", ()),
)


def _set_private_mode(path: pathlib.Path, mode: int, what: str) -> None:
    try:
        os.chmod(path, mode)
    except OSError as error:
        raise PgsoError(f"could not set permissions on {what}: {path_error(path, error)}") from error


def _prepare_google_auth_probe_home(
    base_root: pathlib.Path,
) -> dict[str, str]:
    """Create a synthetic offline file-backed Google session under a private
    `0700` `.fx` folder (`0600` `google-auth.json`) so `status` exercises the
    logged-in Google parse path on both Linux and macOS (`FX_DISABLE_KEYCHAIN=1`)
    without touching Keychain or the network."""
    google_home = base_root / "google-auth-home"
    google_fx_dir = google_home / ".fx"
    make_folder(google_home, "cold-rodata Google auth home")
    make_folder(google_fx_dir, "cold-rodata Google auth profile folder")
    _set_private_mode(google_fx_dir, 0o700, "cold-rodata Google auth profile folder")
    google_auth_file = google_fx_dir / "google-auth.json"
    write_text(
        google_auth_file,
        json.dumps(
            {
                "accounts": {
                    "example-subject-01": {
                        "access_token": "example-access-token",
                        "access_token_expires_at_s": 4102444800,
                        "client_id": "example-client",
                        "dpop_private_key": "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE",
                        "email": "example@example.com",
                        "granted_scopes": ["openid"],
                        "refresh_token": "example-refresh-token",
                        "refresh_token_expires_at_s": 4102444800,
                        "subject": "example-subject-01",
                    }
                },
                "active_account_sub": "example-subject-01",
                "schema_version": 1,
            },
            sort_keys=True,
        )
        + "\n",
        "cold-rodata Google auth fixture",
    )
    _set_private_mode(google_auth_file, 0o600, "cold-rodata Google auth fixture")
    google_env = hermetic_environment(google_home)
    google_env.update(
        {
            "FX_HOME": str(google_fx_dir),
            "FX_DISABLE_KEYCHAIN": "1",
            "FX_PROVIDER": "google",
            "FX_SOUND": "0",
            "FX_AUTO_UPGRADE": "0",
            "FX_TEST_SKIP_ONBOARDING": "1",
            "NO_COLOR": "1",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "NO_PROXY": "127.0.0.1,localhost",
        }
    )
    return google_env


def _prepare_populated_probe_home(
    paths: PipelinePaths,
    *,
    session_fixture_script: pathlib.Path,
    root_dir: pathlib.Path,
    base_root: pathlib.Path,
    base_env: Mapping[str, str],
) -> tuple[pathlib.Path, pathlib.Path, dict[str, str]]:
    """Create a hermetic populated user profile (projected sessions,
    settings.json with model/workspace overrides, mcp.json with stdio + http
    entries, workspace .fx.json, and a skill) for cold-rodata exclusion probes."""
    pop_home = base_root / "populated-home"
    pop_ws = base_root / "populated-workspace"
    make_folder(pop_home, "cold-rodata populated home")
    make_folder(pop_ws, "cold-rodata populated workspace")
    run_checked(
        (
            sys.executable,
            str(session_fixture_script),
            "--home",
            str(pop_home),
            "--workspace",
            str(pop_ws),
            "--sessions",
            str(_COLD_RODATA_POPULATED_SESSION_COUNT),
            "--log-size",
            "4096",
        ),
        cwd=root_dir,
        env=dict(base_env),
        timeout_s=30,
        log_path=paths.logs / "cold-rodata-probe-populated-fixture.json",
    )
    pop_fx_dir = pop_home / ".fx"
    make_folder(pop_fx_dir, "cold-rodata populated profile folder")
    resolved_ws = str(resolved(pop_ws, "cold-rodata populated workspace"))
    write_text(
        pop_fx_dir / "settings.json",
        json.dumps(
            {
                "auto_upgrade": False,
                "effort": "high",
                "model": "anthropic/claude-opus-4.7",
                "permission_mode": "auto",
                "workspaces": {
                    resolved_ws: {
                        "effort": "medium",
                        "model": "openai/gpt-5.4",
                    }
                },
            },
            sort_keys=True,
        )
        + "\n",
        "cold-rodata populated settings",
    )
    write_text(
        pop_fx_dir / "mcp.json",
        json.dumps(
            {
                "mcpServers": {
                    "local_tool": {
                        "args": ["ok"],
                        "command": "echo",
                    },
                    "remote_docs": {
                        "url": "http://127.0.0.1:9/mcp",
                    },
                    "sample-http": {
                        "type": "http",
                        "url": "http://127.0.0.1:9/mcp",
                    },
                    "sample-stdio": {
                        "args": ["--flag"],
                        "command": "/usr/bin/true",
                        "env": {"DEMO": "1"},
                    },
                }
            },
            sort_keys=True,
        )
        + "\n",
        "cold-rodata populated MCP config",
    )
    write_text(
        pop_ws / ".fx.json",
        json.dumps(
            {
                "max_agent_steps": 40,
                "mcpServers": {
                    "workspace_tool": {
                        "args": ["ws"],
                        "command": "echo",
                    }
                },
            },
            sort_keys=True,
        )
        + "\n",
        "cold-rodata populated project config",
    )
    skill_dir = pop_fx_dir / "skills" / "sample-skill"
    make_folder(skill_dir, "cold-rodata populated skill folder")
    write_text(
        skill_dir / "SKILL.md",
        "---\nname: sample-skill\ndescription: Sample skill\n---\n# Sample\n",
        "cold-rodata populated skill",
    )
    populated_env = hermetic_environment(pop_home)
    populated_env.update(
        {
            "FX_HOME": str(pop_fx_dir),
            "FX_SOUND": "0",
            "FX_AUTO_UPGRADE": "0",
            "FX_TEST_SKIP_ONBOARDING": "1",
            "NO_COLOR": "1",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "NO_PROXY": "127.0.0.1,localhost",
        }
    )
    return pop_home, pop_ws, populated_env


def _sse_payload(events: Sequence[Mapping[str, object]]) -> bytes:
    body = "".join(f"data: {json.dumps(event, separators=(',', ':'))}\n\n" for event in events)
    return (body + "data: [DONE]\n\n").encode("utf-8")


def _tool_result_count(body: bytes) -> int:
    try:
        payload = json.loads(body.decode("utf-8", errors="replace"))
    except ValueError:
        return 0
    prompt = payload.get("prompt")
    if not isinstance(prompt, list):
        return 0
    count = 0
    for message in prompt:
        if not isinstance(message, dict) or message.get("role") != "tool":
            continue
        content = message.get("content")
        if not isinstance(content, list):
            continue
        for part in content:
            if isinstance(part, dict) and part.get("type") == "tool-result":
                count += 1
    return count


def _extract_handle_from_text(text: str) -> str | None:
    for pattern in (
        r"<tool_result_handle>([^<]+)</tool_result_handle>",
        r'"full_output_handle"\s*:\s*"([^"\\]+)"',
        r'\\"full_output_handle\\"\s*:\s*\\"([^"\\]+)\\"',
    ):
        match = re.search(pattern, text)
        if match:
            return match.group(1)
    return None


def _extract_tool_result_handle(body: bytes) -> str | None:
    """Extract a truncated tool-result replay handle from a fake-gateway chat
    request body, supporting both XML `<tool_result_handle>` and shell JSON
    `"full_output_handle"` payloads (raw or JSON-escaped)."""
    raw_text = body.decode("utf-8", errors="replace")
    try:
        payload = json.loads(raw_text)
    except ValueError:
        payload = None
    if isinstance(payload, dict):
        stack: list[object] = [payload]
        while stack:
            current = stack.pop()
            if isinstance(current, dict):
                direct = current.get("full_output_handle")
                if isinstance(direct, str) and direct:
                    return direct
                stack.extend(current.values())
            elif isinstance(current, list):
                stack.extend(current)
            elif isinstance(current, str):
                found = _extract_handle_from_text(current)
                if found:
                    return found
    return _extract_handle_from_text(raw_text)


def _ask_tool_call_sse(call_id: str, tool_name: str, tool_input: Mapping[str, object]) -> bytes:
    return _sse_payload(
        (
            {
                "type": "tool-call",
                "toolCallId": call_id,
                "toolName": tool_name,
                "input": dict(tool_input),
            },
            {
                "type": "finish",
                "finishReason": {"unified": "tool-calls", "raw": "tool-calls"},
                "usage": {"inputTokens": {"total": 24}, "outputTokens": {"total": 12}},
            },
        )
    )


def _ask_final_text_sse(text: str) -> bytes:
    return _sse_payload(
        (
            {"type": "text-delta", "id": "t1", "delta": text},
            {
                "type": "finish",
                "finishReason": {"unified": "stop", "raw": "stop"},
                "usage": {"inputTokens": {"total": 32}, "outputTokens": {"total": 16}},
            },
        )
    )


def _run_ask_cold_rodata_probes(
    paths: PipelinePaths,
    *,
    instrumented_binary: pathlib.Path,
    probe_dir: pathlib.Path,
    base_root: pathlib.Path,
    base_env: Mapping[str, str],
) -> list[pathlib.Path]:
    """Run two short loopback fake-gateway `fx ask` probes (file search/edit
    tools and streaming reasoning + shell output) so cold-rodata guards stay
    off the headless `fx ask` path in train, distributed, and stale builds."""
    ask_home = base_root / "ask-probe-home"
    ask_fx_dir = ask_home / ".fx"
    ask_ws = base_root / "ask-probe-workspace"
    make_folder(ask_home, "cold-rodata ask probe home")
    make_folder(ask_fx_dir, "cold-rodata ask probe profile folder")
    make_folder(ask_ws, "cold-rodata ask probe workspace")
    write_text(
        ask_fx_dir / "settings.json",
        json.dumps({"sandbox": {"mode": "none"}}, sort_keys=True) + "\n",
        "cold-rodata ask probe settings",
    )
    write_text(ask_ws / ".gitignore", "ignored_dir/\n", "cold-rodata ask probe gitignore")
    pkg_dir = ask_ws / "packages"
    make_folder(pkg_dir, "cold-rodata ask probe package folder")
    sample_file = pkg_dir / "sample.ts"
    write_text(
        sample_file,
        "export const NEEDLE_TOKEN = 41;\nexport const ProbeHit = 'MixedCaseProbe';\n",
        "cold-rodata ask probe sample file",
    )
    emit_script = ask_ws / "emit.sh"
    write_text(
        emit_script,
        "#!/bin/sh\n"
        "i=0\n"
        "while [ \"$i\" -lt 1600 ]; do\n"
        "  printf 'probe_line_%04d: https://example.com/status alpha_beta_gamma_delta_0123456789\\n' \"$i\"\n"
        "  i=$((i + 1))\n"
        "done\n"
        "printf 'PROBE_TAIL=OK\\n'\n",
        "cold-rodata ask probe shell script",
    )
    _set_private_mode(emit_script, 0o755, "cold-rodata ask probe shell script")

    active_mode = ["file-tools"]
    shell_turn1_seen = [False]
    read_tool_result_fired = [False]

    def response_for_request(body: bytes) -> bytes:
        if b'"permission_decision"' in body:
            return _ask_tool_call_sse(
                "permission_decision_1",
                "permission_decision",
                {"risk": "low", "decision": "clear", "rationale": "probe"},
            )
        n = _tool_result_count(body)
        if active_mode[0] == "file-tools":
            if n == 0:
                return _ask_tool_call_sse("c_glob", "glob_files", {"pattern": "**/*.ts"})
            if n == 1:
                return _ask_tool_call_sse(
                    "c_grep",
                    "grep_files",
                    {"pattern": "mixedcaseprobe", "case_insensitive": True},
                )
            if n == 2:
                return _ask_tool_call_sse(
                    "c_read",
                    "read_file",
                    {"path": "packages/sample.ts", "start_line": 1, "line_count": 2},
                )
            if n == 3:
                return _ask_tool_call_sse(
                    "c_edit",
                    "edit_file",
                    {
                        "path": "packages/sample.ts",
                        "old_string": "NEEDLE_TOKEN = 41",
                        "new_string": "NEEDLE_TOKEN = 42",
                    },
                )
            if n == 4:
                return _ask_tool_call_sse(
                    "c_write",
                    "write_file",
                    {"path": "packages/summary.ts", "content": "export const SUMMARY = 42;\n"},
                )
            if n == 5:
                return _ask_tool_call_sse(
                    "c_echo",
                    "shell",
                    {"action": "run", "command": "printf 'summary_ok\\n'"},
                )
            return _ask_final_text_sse("Updated sample and wrote summary.")
        if n == 0:
            return _sse_payload(
                (
                    {"type": "reasoning-start", "id": "r1"},
                    {"type": "reasoning-delta", "id": "r1", "delta": "Checking local probe output."},
                    {"type": "reasoning-end", "id": "r1"},
                    {"type": "text-delta", "id": "t0", "delta": "Running shell probe.\n"},
                    {
                        "type": "tool-call",
                        "toolCallId": "c_sh",
                        "toolName": "shell",
                        "input": {"action": "run", "command": "sh ./emit.sh"},
                    },
                    {
                        "type": "finish",
                        "finishReason": {"unified": "tool-calls", "raw": "tool-calls"},
                        "usage": {"inputTokens": {"total": 24}, "outputTokens": {"total": 12}},
                    },
                )
            )
        if n == 1:
            shell_turn1_seen[0] = True
            handle = _extract_tool_result_handle(body)
            if handle:
                read_tool_result_fired[0] = True
                return _ask_tool_call_sse(
                    "c_tr",
                    "read_tool_result",
                    {"handle": handle, "query": "PROBE_TAIL"},
                )
        return _ask_final_text_sse("Shell probe finished.")

    models_body = json.dumps(
        {"data": [{"id": _COLD_RODATA_ASK_PROBE_MODEL, "type": "language", "tags": ["tool-use"]}]}
    ).encode("utf-8")

    class _Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            return

        def do_GET(self) -> None:
            if self.path.endswith("/models"):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(models_body)))
                self.end_headers()
                self.wfile.write(models_body)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0") or "0")
            body = self.rfile.read(length) if length > 0 else b""
            if self.path.endswith("/language-model"):
                payload = response_for_request(body)
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(404)
            self.end_headers()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    produced_files: list[pathlib.Path] = []
    try:
        base_url = f"http://127.0.0.1:{port}"
        chat_url = f"{base_url}/v4/ai/language-model"
        ask_env = {
            **base_env,
            "HOME": str(ask_home),
            "FX_HOME": str(ask_home / ".fx"),
            "FX_DISABLE_KEYCHAIN": "1",
            "FX_E2E_DISABLE_DOTENV": "1",
            "AI_GATEWAY_API_KEY": "synthetic-pgso-rodata-probe-key",
            "FX_GATEWAY_BASE_URL": base_url,
            "FX_GATEWAY_CHAT_URL": chat_url,
            "FX_TEST_GATEWAY_CHAT_URL": chat_url,
            "FX_TEST_GATEWAY_MODELS_URL": f"{base_url}/coding-agent/v1/models",
            "FX_TEST_GATEWAY_CREDITS_URL": "http://127.0.0.1:9/coding-agent/v1/credits",
            "HTTP_PROXY": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
            "NO_PROXY": "127.0.0.1,localhost",
            "FX_MODEL": _COLD_RODATA_ASK_PROBE_MODEL,
        }
        for tag, mode, argv in (
            (
                "ask-file-tools",
                "file-tools",
                ("ask", "--json", "Inspect and update packages/sample.ts"),
            ),
            (
                "ask-streaming-shell",
                "streaming-shell",
                (
                    "ask",
                    "Please run the local emit.sh script and report the final probe status.",
                ),
            ),
        ):
            active_mode[0] = mode
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=ask_ws,
                env={**ask_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=60,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
            )
            if mode == "streaming-shell" and shell_turn1_seen[0] and not read_tool_result_fired[0]:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' did not emit a tool result handle for read_tool_result"
                )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            produced_files.extend(produced)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)
    return produced_files


def _probe_input_is_file(path: pathlib.Path, what: str) -> bool:
    """checked_is_file(path); a path that is there and cannot be checked,
    such as one in a folder that cannot be searched, is PgsoError `could not
    read <what>: <path>: ...`, not a missing file."""
    try:
        return checked_is_file(path)
    except OSError as error:
        raise PgsoError(f"could not read {what}: {path_error(path, error)}") from error


def _probe_profile_paths(probe_dir: pathlib.Path, tag: str) -> list[pathlib.Path]:
    """The raw profiles of the cold-rodata probe `tag` in `probe_dir`, in name
    order (matching_names). Path.glob gives no names for a folder it cannot
    list; such a folder is PgsoError `could not read cold-rodata probe
    profile folder: ...`."""
    try:
        names = matching_names(probe_dir, f"{tag}-*.profraw")
    except OSError as error:
        raise PgsoError(f"could not read cold-rodata probe profile folder: {path_error(probe_dir, error)}") from error
    return [probe_dir / name for name in sorted(names)]


def _remove_stale_probe_profiles(probe_dir: pathlib.Path, tag: str) -> None:
    """Removes the raw profiles that an earlier run of the probe `tag` left in
    `probe_dir`. A folder that cannot be listed is a named error before the
    probe runs: with Path.glob the old profiles stayed, and the probe ran for
    up to a minute before its profiles could not be read."""
    for stale in _probe_profile_paths(probe_dir, tag):
        remove_file(stale, "stale cold-rodata probe profile", missing_ok=True)


def _probe_profiles(probe_dir: pathlib.Path, tag: str) -> list[pathlib.Path]:
    """The non-empty raw profiles that the cold-rodata probe `tag` wrote in
    `probe_dir`, in name order. Path.glob gives no names for a folder it
    cannot list, and on 3.14 is_file() says False in a folder that cannot be
    searched, so the probe looked as if it wrote nothing; each is a named
    error now."""
    paths = _probe_profile_paths(probe_dir, tag)
    return [path for path in paths if _probe_input_is_file(path, "cold-rodata probe profile") and read_size(path, "cold-rodata probe profile") > 0]


def collect_cold_rodata_exclude_functions(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    no_merge_functions: pathlib.Path | None = None,
    instrumented_binary: pathlib.Path | None = None,
    repo_root: pathlib.Path | None = None,
) -> pathlib.Path | None:
    """Build the function exclusion list for `compress-cold-rodata`: every
    function in `no_merge_functions` (benchmarks + 4 direct startup scenarios)
    plus the functions executed by bare TUI first-frame launches (normal and
    `FX_DEBUG_RECORD=1`) and the three short cold CLI commands
    (`completion zsh`, `mcp --help`, `config --help`) on THIS build's
    instrumented binary."""
    excluded: set[str] = set()
    if no_merge_functions is not None:
        try:
            # checked_is_file: on 3.14 is_file() says False for a file in a
            # folder that cannot be searched, and the list was missing.
            if not checked_is_file(no_merge_functions):
                raise PgsoError(
                    f"no-merge function list is missing: {display(str(no_merge_functions))}"
                )
            excluded |= {
                line.strip()
                for line in no_merge_functions.read_text(
                    encoding="utf-8", errors="surrogateescape"
                ).splitlines()
                if line.strip()
            }
        except OSError as error:
            raise PgsoError(
                f"could not read no-merge function list: "
                f"{display(str(no_merge_functions))}: {error.strerror or error}"
            ) from error
    if paths.selector != "fx":
        return no_merge_functions
    if instrumented_binary is None or not _probe_input_is_file(instrumented_binary, "instrumented binary"):
        raise PgsoError(
            "cold-rodata exclusion probes require an instrumented binary for fx"
        )
    root_dir = repo_root or pathlib.Path(__file__).resolve().parents[2]
    first_frame_script = root_dir / "benchmarks" / "first_frame.py"
    if not _probe_input_is_file(first_frame_script, "cold-rodata TUI probe script"):
        raise PgsoError(
            f"cold-rodata TUI probe script is missing: {display(str(first_frame_script))}"
        )
    session_fixture_script = root_dir / "benchmarks" / "session_list_fixture.py"
    if not _probe_input_is_file(session_fixture_script, "cold-rodata session fixture script"):
        raise PgsoError(
            f"cold-rodata session fixture script is missing: {display(str(session_fixture_script))}"
        )
    probe_dir = paths.profiles / "cold-rodata-probes"
    make_folder(probe_dir, "cold-rodata probe profile folder")
    raw_files: list[pathlib.Path] = []
    with tempfile.TemporaryDirectory(prefix="fx-pgso-rodata-probe-") as tmp_home:
        tmp_root = pathlib.Path(tmp_home)
        base_env = hermetic_environment(tmp_root)
        base_env.update(
            {
                "FX_SOUND": "0",
                "FX_AUTO_UPGRADE": "0",
                "FX_TEST_SKIP_ONBOARDING": "1",
                "NO_COLOR": "1",
                "HTTP_PROXY": "http://127.0.0.1:9",
                "HTTPS_PROXY": "http://127.0.0.1:9",
                "NO_PROXY": "127.0.0.1,localhost",
            }
        )
        for tag, argv in _COLD_RODATA_CLI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=paths.root,
                env={**base_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=30,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
            )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(produced)
        pop_home, pop_ws, populated_env = _prepare_populated_probe_home(
            paths,
            session_fixture_script=session_fixture_script,
            root_dir=root_dir,
            base_root=tmp_root,
            base_env=base_env,
        )
        for tag, argv in _COLD_RODATA_POPULATED_CLI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=pop_ws,
                env={**populated_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=30,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
            )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(produced)
        google_env = _prepare_google_auth_probe_home(tmp_root)
        for tag, argv in _COLD_RODATA_GOOGLE_STATUS_PROBES:
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=pop_ws,
                env={**google_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=30,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
            )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(produced)
        for tui_tag, extra_env in _COLD_RODATA_TUI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tui_tag)
            tui_pattern = probe_dir / f"{tui_tag}-%m-%p-%c.profraw"
            tui_argv: list[str] = [
                sys.executable,
                str(first_frame_script),
                "--isolated-home",
                "--runs",
                "1",
                "--warmup",
                "0",
                "--window",
                "0.5",
                "--binary",
                str(instrumented_binary),
                "--env",
                f"LLVM_PROFILE_FILE={tui_pattern}",
                "--env",
                "FX_SOUND=0",
                "--env",
                "FX_TEST_SKIP_ONBOARDING=1",
            ]
            for entry in (*_COLD_RODATA_TUI_OFFLINE_ENV, *extra_env):
                tui_argv.extend(("--env", entry))
            run_checked(
                tuple(tui_argv),
                cwd=root_dir,
                env=base_env,
                timeout_s=60,
                log_path=paths.logs / f"cold-rodata-probe-{tui_tag}.json",
            )
            tui_produced = _probe_profiles(probe_dir, tui_tag)
            if not tui_produced:
                raise PgsoError(
                    f"cold-rodata probe '{tui_tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(tui_produced)
        pop_fx_dir = pop_home / ".fx"
        for tui_tag, extra_env in _COLD_RODATA_POPULATED_TUI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tui_tag)
            tui_pattern = probe_dir / f"{tui_tag}-%m-%p-%c.profraw"
            pop_tui_argv: list[str] = [
                sys.executable,
                str(first_frame_script),
                "--cwd",
                str(pop_ws),
                "--runs",
                str(_COLD_RODATA_POPULATED_TUI_RUNS),
                "--warmup",
                "0",
                "--window",
                "0.5",
                "--binary",
                str(instrumented_binary),
                "--env",
                f"LLVM_PROFILE_FILE={tui_pattern}",
                "--env",
                f"HOME={pop_home}",
                "--env",
                f"FX_HOME={pop_fx_dir}",
                "--env",
                "FX_DISABLE_KEYCHAIN=1",
                "--env",
                "FX_SOUND=0",
                "--env",
                "FX_TEST_SKIP_ONBOARDING=1",
            ]
            for entry in (*_COLD_RODATA_TUI_OFFLINE_ENV, *extra_env):
                pop_tui_argv.extend(("--env", entry))
            run_checked(
                tuple(pop_tui_argv),
                cwd=root_dir,
                env=populated_env,
                timeout_s=60,
                log_path=paths.logs / f"cold-rodata-probe-{tui_tag}.json",
            )
            tui_produced = _probe_profiles(probe_dir, tui_tag)
            if not tui_produced:
                raise PgsoError(
                    f"cold-rodata probe '{tui_tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(tui_produced)
        for tag, argv, allowed_codes in _COLD_RODATA_ERROR_CLI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=paths.root,
                env={**base_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=30,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
                allowed_returncodes=allowed_codes,
            )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(produced)
        for tag, argv, allowed_codes in _COLD_RODATA_POPULATED_ERROR_CLI_PROBES:
            _remove_stale_probe_profiles(probe_dir, tag)
            pattern = probe_dir / f"{tag}-%m-%p-%c.profraw"
            run_checked(
                (str(instrumented_binary), *argv),
                cwd=pop_ws,
                env={**populated_env, "LLVM_PROFILE_FILE": str(pattern)},
                timeout_s=30,
                log_path=paths.logs / f"cold-rodata-probe-{tag}.json",
                allowed_returncodes=allowed_codes,
            )
            produced = _probe_profiles(probe_dir, tag)
            if not produced:
                raise PgsoError(
                    f"cold-rodata probe '{tag}' wrote no non-empty raw profile in {display(str(probe_dir))}"
                )
            raw_files.extend(produced)
        raw_files.extend(
            _run_ask_cold_rodata_probes(
                paths,
                instrumented_binary=instrumented_binary,
                probe_dir=probe_dir,
                base_root=tmp_root,
                base_env=base_env,
            )
        )
    merged_probe = probe_dir / "probes.profdata"
    run_checked(
        (
            str(toolchain.llvm_profdata),
            "merge",
            "-output",
            str(merged_probe),
            *(str(p) for p in raw_files),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=paths.logs / "cold-rodata-probes-merge.json",
        require_empty_stderr=True,
    )
    listing = paths.logs / "cold-rodata-probes.txt"
    run_checked(
        (
            str(toolchain.llvm_profdata),
            "show",
            "--all-functions",
            "--counts",
            str(merged_probe),
            "-o",
            str(listing),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=paths.logs / "cold-rodata-probes-show.json",
        require_empty_stderr=True,
    )
    probe_functions = executed_functions(
        read_text(listing, "cold-rodata probe function listing", errors="surrogateescape")
    )
    added = probe_functions - excluded
    if not added:
        raise PgsoError(
            "cold-rodata probes added no new functions beyond no-merge-functions.txt "
            f"(probe executed {len(probe_functions)}, base had {len(excluded)})"
        )
    base_count = len(excluded)
    excluded |= added
    summary = {
        "base_functions": base_count,
        "probe_functions": len(probe_functions),
        "added_functions": len(added),
        "total_excluded": len(excluded),
        "raw_profiles": len(raw_files),
    }
    write_text(
        paths.logs / "cold-rodata-probes-summary.json",
        json.dumps(summary, sort_keys=True) + "\n",
        "cold-rodata probe summary",
    )
    output = paths.logs / "cold-rodata-exclude.txt"
    write_text(
        output,
        "".join(f"{name}\n" for name in sorted(excluded)),
        "cold-rodata exclude list",
        errors="surrogateescape",
    )
    return output


def _defined_external_symbols(
    toolchain: Toolchain,
    bitcode: pathlib.Path,
    log_path: pathlib.Path,
) -> tuple[tuple[str, str], ...]:
    result = run_checked(
        (
            str(toolchain.llvm_nm),
            "--defined-only",
            "--extern-only",
            "--format=posix",
            "--radix=x",
            str(bitcode),
        ),
        cwd=bitcode.parent,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=log_path,
        require_empty_stderr=True,
    )
    if result.stdout_truncated:
        raise PgsoError("public symbol output exceeded the bounded capture limit")
    symbols: list[tuple[str, str]] = []
    for line in result.stdout.splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(
            r"(.+) ([A-Za-z?]) ([0-9a-fA-F-]+) ([0-9a-fA-F-]+)",
            line,
        )
        if match is None:
            raise PgsoError("invalid public symbol output")
        symbols.append((match.group(1), match.group(2)))
    if len(symbols) != len({name for name, _ in symbols}):
        raise PgsoError("duplicate public symbols in profile-use bitcode")
    return tuple(sorted(symbols))


def _read_optional_function_names(path: pathlib.Path | None, label: str) -> set[str]:
    if path is None:
        return set()
    try:
        if not checked_is_file(path):
            raise PgsoError(f"{label} is missing: {display(str(path))}")
        text = read_text(path, label)
    except UnicodeDecodeError as error:
        raise PgsoError(f"{label} is not UTF-8: {display(str(path))}: {error}") from error
    except OSError as error:
        raise PgsoError(f"could not read {label}: {display(str(path))}: {error.strerror or error}") from error
    return {line.strip() for line in text.splitlines() if line.strip()}


def _inspect_bitcode_functions(
    toolchain: Toolchain,
    paths: PipelinePaths,
    bitcode: pathlib.Path,
    output_json: pathlib.Path,
    log_name: str,
) -> dict[str, object]:
    run_checked(
        cold_pre_minsize_argv(
            toolchain,
            "inspect",
            "--output",
            str(output_json),
            str(bitcode),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / log_name,
        require_empty_stderr=True,
    )
    try:
        data = json.loads(read_text(output_json, "cold pre-minsize inspection"))
    except ValueError as error:
        raise PgsoError(f"could not parse cold pre-minsize inspection {output_json}: {error}") from error
    if not isinstance(data, dict):
        raise PgsoError(f"cold pre-minsize inspection did not return a JSON object: {output_json}")
    return data


def _profile_summary_text(
    toolchain: Toolchain,
    paths: PipelinePaths,
    profile: pathlib.Path,
    log_name: str,
) -> str:
    result = run_checked(
        (str(toolchain.llvm_profdata), "show", "--detailed-summary", str(profile)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / log_name,
        require_empty_stderr=True,
    )
    if result.stdout_truncated:
        raise PgsoError("llvm-profdata show --detailed-summary output exceeded capture limit")
    return result.stdout


@dataclasses.dataclass(frozen=True)
class _ColdPreMinsizeContext:
    base_hot: set[str]
    base_opt: set[str]
    protected: set[str]
    k_roots: set[str]
    cold_mark: set[str]
    probe_hot: set[str]
    base_callees: dict[str, set[str]]
    cold_rodata_exclude: set[str]
    baseline_symbols: tuple[tuple[str, str], ...]
    after_prep: pathlib.Path
    prep_callees: dict[str, list[str]]
    prep_callers_of: dict[str, set[str]]
    prep_insns: dict[str, int]
    orig_proftext: pathlib.Path
    orig_summary: str
    profiled_names: set[str]
    baseline_return_path_warnings: set[str]


def _prepare_cold_pre_minsize_context(
    toolchain: Toolchain,
    paths: PipelinePaths,
    stage_dir: pathlib.Path,
    *,
    seed_input: pathlib.Path,
    after_prep: pathlib.Path | None = None,
    profile: pathlib.Path,
    protected: set[str],
    cold_rodata_exclude: set[str] | None = None,
    baseline_return_path_warnings: set[str],
    fallback_hot: list[tuple[str, ...] | None] | None = None,
) -> _ColdPreMinsizeContext:
    """Inspect baseline and post-prep IR, extract profile text, and seed `cold_mark`."""
    base_info = _inspect_bitcode_functions(
        toolchain,
        paths,
        paths.profile_use_base_bitcode,
        stage_dir / "base-inspect.json",
        "cold-pre-minsize-base-inspect.json",
    )
    base_hot = set(base_info["hot"])
    if fallback_hot is not None:
        fallback_hot[0] = tuple(sorted(base_hot))
    base_opt = set(base_info["optsize"])
    base_min = set(base_info["minsize"])
    baseline_symbols = _defined_external_symbols(
        toolchain,
        paths.profile_use_base_bitcode,
        paths.logs / "cold-pre-minsize-public-before.json",
    )

    stage_after_prep = stage_dir / "after-prep.bc"
    if after_prep is None:
        run_checked(
            (str(toolchain.opt), f"-passes={PROFILE_PREPARATION_PASSES}", str(seed_input), "-o", str(stage_after_prep)),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "cold-pre-minsize-prep.json",
            require_empty_stderr=True,
        )
    elif after_prep != stage_after_prep:
        remove_file(stage_after_prep, "cold pre-minsize after-prep bitcode", missing_ok=True)
        try:
            os.link(after_prep, stage_after_prep)
        except OSError:
            copy_file(after_prep, stage_after_prep, "profile prep bitcode", "cold pre-minsize after-prep bitcode")
    after_prep = stage_after_prep
    _require_bitcode_header(after_prep)
    prep_info = _inspect_bitcode_functions(
        toolchain,
        paths,
        after_prep,
        stage_dir / "prep-inspect.json",
        "cold-pre-minsize-prep-inspect.json",
    )
    k_roots, cold_mark = initial_cold_mark(
        base_hot,
        base_opt,
        base_min,
        protected,
        prep_info,
        require_keep_prefixes=(paths.selector == "fx"),
    )
    orig_proftext = stage_dir / "merged.proftext"
    orig_summary = ""
    profiled_names: set[str] = set()
    if cold_mark:
        run_checked(
            (str(toolchain.llvm_profdata), "merge", "--text", str(profile), "-o", str(orig_proftext)),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "cold-pre-minsize-proftext.json",
            require_empty_stderr=True,
        )
        orig_summary = _profile_summary_text(
            toolchain, paths, profile, "cold-pre-minsize-summary-orig.json"
        )
        proftext = read_text(orig_proftext, "merged text profile")
        profiled_names = profiled_function_names(proftext)
        # Keep functions whose own profile count meets LLVM's 60% cutoff and
        # hot inlined helpers (top 99% not already `minsize` in base) in
        # `k_roots`. Also exclude top-99% profiled and probe-observed
        # startup/TUI/TLS functions that landed in `base_min` directly from
        # `cold_mark` (without adding them to `k_roots`'s transitive BFS) so
        # LLVM preserves base `-O2` inlining on those paths before
        # `pgo-instr-use` marks them `minsize` identically to base.
        profile_hot_99 = profile_hot_function_names(proftext, cutoff=990_000)
        probe_hot: set[str] = set()
        probe_listing = paths.logs / "cold-rodata-probes.txt"
        if checked_is_file(probe_listing):
            probe_hot = probe_hot_function_names(
                read_text(probe_listing, "cold-rodata probe function listing", errors="surrogateescape"),
                min_count=1000,
            )
        profile_hot = profile_hot_function_names(proftext) | (profile_hot_99 - base_min)
        if not probe_hot:
            profile_hot |= profile_hot_function_names(proftext, cutoff=950_000)
        if profile_hot:
            protected = protected | profile_hot
            k_roots, cold_mark = initial_cold_mark(
                base_hot,
                base_opt,
                base_min,
                protected,
                prep_info,
                require_keep_prefixes=False,
            )
        if probe_hot:
            cold_mark -= probe_hot
        probe_pinned = {
            fn for fn in (probe_hot - k_roots) if prep_info["insns"].get(fn, 0) <= 5000
        }
    else:
        probe_pinned = set()
    return _ColdPreMinsizeContext(
        base_hot=base_hot,
        base_opt=base_opt,
        protected=protected,
        k_roots=k_roots,
        cold_mark=cold_mark,
        probe_hot=probe_pinned,
        base_callees={k: set(v) for k, v in base_info["callees"].items()},
        cold_rodata_exclude=cold_rodata_exclude or set(),
        baseline_symbols=baseline_symbols,
        after_prep=after_prep,
        prep_callees=prep_info["callees"],
        prep_callers_of=invert_call_graph(prep_info["callees"]),
        prep_insns=prep_info["insns"],
        orig_proftext=orig_proftext,
        orig_summary=orig_summary,
        profiled_names=profiled_names,
        baseline_return_path_warnings=baseline_return_path_warnings,
    )


def _prepare_cold_pre_minsize_round_inputs(
    toolchain: Toolchain,
    paths: PipelinePaths,
    stage_dir: pathlib.Path,
    ctx: _ColdPreMinsizeContext,
    cold_mark: set[str],
    attempt: int,
) -> tuple[pathlib.Path, pathlib.Path]:
    """Rename profile records and mark `cold_mark` functions cold for one round."""
    sorted_cold = "\n".join(sorted(cold_mark)) + "\n"
    drop_prof_file = stage_dir / f"drop-prof-{attempt}.txt"
    write_text(drop_prof_file, sorted_cold, "cold pre-minsize drop-profile list")
    renamed_proftext = stage_dir / f"renamed-{attempt}.proftext"
    run_checked(
        cold_pre_minsize_argv(
            toolchain,
            "rename-profile",
            "--drop-functions",
            str(drop_prof_file),
            str(ctx.orig_proftext),
            str(renamed_proftext),
            use_libllvm=False,
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / f"cold-pre-minsize-rename-{attempt}.json",
        require_empty_stderr=True,
    )
    renamed_profdata = stage_dir / f"renamed-{attempt}.profdata"
    run_checked(
        (str(toolchain.llvm_profdata), "merge", "--binary", str(renamed_proftext), "-o", str(renamed_profdata)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / f"cold-pre-minsize-merge-{attempt}.json",
        require_empty_stderr=True,
    )
    renamed_summary = _profile_summary_text(
        toolchain, paths, renamed_profdata, f"cold-pre-minsize-summary-{attempt}.json"
    )
    check_profile_summary_equal(ctx.orig_summary, renamed_summary)

    mark_list = stage_dir / f"cold-mark-{attempt}.txt"
    write_text(mark_list, sorted_cold, "cold pre-minsize function list")
    marked_input = stage_dir / f"marked-{attempt}.bc"
    run_checked(
        cold_pre_minsize_argv(
            toolchain, "mark-cold", "--functions", str(mark_list), str(ctx.after_prep), str(marked_input)
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"cold-pre-minsize-mark-{attempt}.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(marked_input)
    return renamed_profdata, marked_input


def _run_cold_pre_minsize_warning_probe(
    toolchain: Toolchain,
    paths: PipelinePaths,
    renamed_profdata: pathlib.Path,
    marked_input: pathlib.Path,
    attempt: int,
) -> str:
    """Run LLVM's pre-PGO + `pgo-instr-use` prefix with `-disable-output` to detect warnings cheaply."""
    probe_result = run_checked(
        (
            str(toolchain.opt),
            *COLD_PRE_MINSIZE_WARNING_PROBE_FLAGS,
            f"-pgo-test-profile-file={renamed_profdata}",
            str(marked_input),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"cold-pre-minsize-probe-{attempt}.json",
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if getattr(probe_result, "stderr_truncated", False):
        raise PgsoError(
            f"cold pre-minsize warning probe stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({probe_result.stderr_total_chars} characters)"
        )
    return probe_result.stderr


def _run_cold_pre_minsize_full_use(
    toolchain: Toolchain,
    paths: PipelinePaths,
    renamed_profdata: pathlib.Path,
    marked_input: pathlib.Path,
    attempt: int,
    candidate_bc: pathlib.Path,
) -> str:
    """Run the full post-prep `default<O2>,mergefunc` profile-use pipeline."""
    use_result = run_checked(
        (
            str(toolchain.opt),
            *USE_POST_PREP_FLAGS,
            f"-profile-file={renamed_profdata}",
            str(marked_input),
            "-o",
            str(candidate_bc),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"cold-pre-minsize-use-{attempt}.json",
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if getattr(use_result, "stderr_truncated", False):
        raise PgsoError(
            f"cold pre-minsize profile use stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({use_result.stderr_total_chars} characters)"
        )
    return use_result.stderr


def _converge_cold_pre_minsize(
    toolchain: Toolchain,
    paths: PipelinePaths,
    stage_dir: pathlib.Path,
    ctx: _ColdPreMinsizeContext,
    attempts_counter: list[int],
    *,
    check_stderr: Callable[[str], None] | None = None,
) -> tuple[pathlib.Path, dict[str, Any], set[str], int]:
    """Iterate profile-use rounds until warnings clear and hot `-O2` sets stabilize."""
    validate_stderr = check_stderr or check_profile_use_stderr
    candidate_bc = stage_dir / "candidate.bc"
    cold_mark = set(ctx.cold_mark)
    pinned_unmarked: set[str] = set()
    soft_pinned: set[str] = set(ctx.probe_hot)
    hot_cone_pinned: set[str] = set()
    force_cold_warned: set[str] = set()
    hot_or_startup = ctx.base_hot | ctx.base_opt
    cand_info: dict[str, Any] | None = None
    attempts_used = 0

    for attempt in range(1, COLD_PRE_MINSIZE_MAX_ROUNDS + 1):
        attempts_used = attempt
        attempts_counter[0] = attempt
        renamed_profdata, marked_input = _prepare_cold_pre_minsize_round_inputs(
            toolchain, paths, stage_dir, ctx, cold_mark, attempt
        )
        probe_stderr = _run_cold_pre_minsize_warning_probe(
            toolchain, paths, renamed_profdata, marked_input, attempt
        )
        warned = extract_hash_mismatch_functions(probe_stderr)
        new_return_path = extract_return_path_warning_functions(probe_stderr) - ctx.baseline_return_path_warnings
        converge_targets = warned | new_return_path
        if not converge_targets:
            stderr = _run_cold_pre_minsize_full_use(
                toolchain, paths, renamed_profdata, marked_input, attempt, candidate_bc
            )
            full_warned = extract_hash_mismatch_functions(stderr)
            full_new_return_path = (
                extract_return_path_warning_functions(stderr) - ctx.baseline_return_path_warnings
            )
            missed = sorted(full_warned | full_new_return_path)
            if missed:
                preview = ", ".join(missed[:10])
                suffix = f" (+{len(missed) - 10} more)" if len(missed) > 10 else ""
                message = (
                    f"cold pre-minsize fast warning probe missed {len(missed)} warning(s) "
                    f"on round {attempt}: {preview}{suffix}"
                )
                emit_progress(f"warning: {message}")
                raise PgsoError(message)
            require_zero_hash_warnings(stderr)
            validate_stderr(stderr)
            _require_bitcode_header(candidate_bc)
            cand_info = _inspect_bitcode_functions(
                toolchain,
                paths,
                candidate_bc,
                stage_dir / "cand-inspect.json",
                "cold-pre-minsize-cand-inspect.json",
            )
            cand_hot = set(cand_info["hot"])
            raw_missing = ctx.base_hot - cand_hot
            raw_extra = cand_hot - ctx.base_hot
            allowed_missing, allowed_extra = classify_unprofiled_bench_inlined(
                paths.selector,
                raw_missing,
                raw_extra,
                cand_info,
                ctx.prep_callees,
                ctx.profiled_names,
                ctx.protected,
            )
            missing_hot = sorted(raw_missing - allowed_missing)
            extra_hot = sorted(raw_extra - allowed_extra)
            if (missing_hot or extra_hot) and attempt < COLD_PRE_MINSIZE_MAX_ROUNDS:
                cand_callers_of = invert_call_graph(cand_info["callees"])
                protected_hot = ctx.k_roots | ctx.profiled_names
                hot_called_extra = [
                    fn
                    for fn in extra_hot
                    if fn in protected_hot or (cand_callers_of.get(fn, set()) & hot_or_startup)
                ]
                callee_hops = min(attempt + 1, 4)
                reclaimed, covered_affected = select_force_cold_reclaim_targets(
                    (*hot_called_extra, *missing_hot),
                    prep_callees=ctx.prep_callees,
                    prep_insns=ctx.prep_insns,
                    cold_mark=cold_mark,
                    force_cold_warned=force_cold_warned,
                    callee_hops=callee_hops,
                )
                if reclaimed:
                    force_cold_warned -= reclaimed
                    hot_cone_pinned |= reclaimed
                unmark_targets = reclaimed | select_hot_diff_unmark_targets(
                    [fn for fn in missing_hot if fn not in covered_affected],
                    [fn for fn in extra_hot if fn not in covered_affected],
                    hot_or_startup=hot_or_startup,
                    protected=protected_hot,
                    cand_callers_of=cand_callers_of,
                    prep_callers_of=ctx.prep_callers_of,
                    prep_callees=ctx.prep_callees,
                    prep_insns=ctx.prep_insns,
                    unmarkable_cold=cold_mark - force_cold_warned,
                    callee_hops=callee_hops,
                )
                if unmark_targets:
                    previous_cold_mark = frozenset(cold_mark)
                    small_targets = {
                        t
                        for t in unmark_targets
                        if ctx.prep_insns.get(t, 0) <= MAX_HOT_DIFF_PIN_INSNS
                    }
                    large_targets = unmark_targets - small_targets
                    pinned_unmarked |= small_targets
                    for target in small_targets:
                        cold_mark -= (
                            expand_hash_warning_cone(
                                target, ctx.prep_callees, ctx.prep_insns, hops=1
                            )
                            - force_cold_warned
                        )
                    if large_targets:
                        cold_mark -= (
                            compute_keep_cone(large_targets, ctx.prep_callees, ctx.prep_insns)
                            - force_cold_warned
                        )
                    if cold_mark != previous_cold_mark:
                        cand_info = None
                        continue
            break
        if attempt == COLD_PRE_MINSIZE_MAX_ROUNDS:
            require_zero_hash_warnings(probe_stderr)
            validate_stderr(probe_stderr)
            raise PgsoError(
                f"cold pre-minsize did not converge within {COLD_PRE_MINSIZE_MAX_ROUNDS} rounds"
            )
        previous_warning_state = (
            frozenset(cold_mark),
            frozenset(pinned_unmarked),
            frozenset(force_cold_warned),
            frozenset(hot_cone_pinned),
            frozenset(soft_pinned),
        )
        apply_warning_round_update(
            converge_targets,
            attempt=attempt,
            cold_mark=cold_mark,
            pinned_unmarked=pinned_unmarked,
            force_cold_warned=force_cold_warned,
            hot_or_startup=hot_or_startup,
            k_roots=ctx.k_roots,
            prep_callees=ctx.prep_callees,
            prep_insns=ctx.prep_insns,
            hot_cone_pinned=hot_cone_pinned,
            soft_pinned=soft_pinned,
        )
        current_warning_state = (
            frozenset(cold_mark),
            frozenset(pinned_unmarked),
            frozenset(force_cold_warned),
            frozenset(hot_cone_pinned),
            frozenset(soft_pinned),
        )
        # apply_warning_round_update advances hot/pinned cones to progress and
        # caps soft_pinned cones at hops = min(attempt, 2), so once attempt >= 4
        # and all five mutable sets are unchanged, the next warning round is
        # guaranteed to repeat identically.
        if attempt >= 4 and current_warning_state == previous_warning_state:
            require_zero_hash_warnings(probe_stderr)
            validate_stderr(probe_stderr)
            raise PgsoError(
                f"cold pre-minsize did not converge after round {attempt}: warning state unchanged"
            )

    _require_bitcode_header(candidate_bc)
    if cand_info is None:
        cand_info = _inspect_bitcode_functions(
            toolchain,
            paths,
            candidate_bc,
            stage_dir / "cand-inspect.json",
            "cold-pre-minsize-cand-inspect.json",
        )
    return candidate_bc, cand_info, cold_mark, attempts_used


class _ColdPreMinsizeProtectedRootError(PgsoError):
    """Raised when a protected k_root enters cold_mark; fails the build rather than falling back."""


def _verify_and_finalize_cold_pre_minsize(
    toolchain: Toolchain,
    paths: PipelinePaths,
    stage_dir: pathlib.Path,
    ctx: _ColdPreMinsizeContext,
    candidate_bc: pathlib.Path,
    cand_info: dict[str, Any],
    cold_mark: set[str],
    attempts_used: int,
) -> tuple[str, ...]:
    """Enforce hot/startup/symbol invariants, mark cold-only survivors, and install bitcode."""
    downgraded_roots = sorted(cold_mark & ctx.k_roots)
    if downgraded_roots:
        raise _ColdPreMinsizeProtectedRootError(
            f"cold pre-minsize marked {len(downgraded_roots)} protected k_root function(s) cold: "
            + ", ".join(downgraded_roots[:10])
        )
    cand_hot = set(cand_info["hot"])
    cand_opt = set(cand_info["optsize"])
    raw_missing = ctx.base_hot - cand_hot
    raw_extra = cand_hot - ctx.base_hot
    allowed_missing, allowed_extra = classify_unprofiled_bench_inlined(
        paths.selector,
        raw_missing,
        raw_extra,
        cand_info,
        ctx.prep_callees,
        ctx.profiled_names,
        ctx.protected,
    )
    missing_hot = sorted(raw_missing - allowed_missing)
    if missing_hot:
        raise PgsoError(
            f"cold pre-minsize lost {len(missing_hot)} hot -O2 function(s): "
            + ", ".join(missing_hot[:10])
        )
    if cand_opt != ctx.base_opt:
        raise PgsoError(
            "cold pre-minsize changed startup optsize set: "
            f"missing={sorted(ctx.base_opt - cand_opt)[:10]}, "
            f"extra={sorted(cand_opt - ctx.base_opt)[:10]}"
        )

    exposed_rodata_callees = find_newly_exposed_excluded_callees(
        cand_info,
        ctx.base_callees,
        ctx.cold_rodata_exclude,
    )

    expected_hot = (ctx.base_hot - allowed_missing) | allowed_extra
    extra_hot = sorted(raw_extra - allowed_extra)
    if extra_hot:
        callers_of = invert_call_graph(cand_info["callees"])
        hot_or_startup = ctx.base_hot | ctx.base_opt | ctx.protected
        hot_called_extra = [
            fn
            for fn in extra_hot
            if fn in ctx.k_roots
            or fn in ctx.profiled_names
            or (callers_of.get(fn, set()) & hot_or_startup)
        ]
        if hot_called_extra:
            raise PgsoError(
                "cold pre-minsize changed hot -O2 set with hot/startup-called function(s): "
                + ", ".join(hot_called_extra[:10])
            )
        extra_file = stage_dir / "cold-survivors.txt"
        write_text(extra_file, "\n".join(extra_hot) + "\n", "cold-only survivor list")
        post_marked = stage_dir / "candidate-post.bc"
        run_checked(
            cold_pre_minsize_argv(
                toolchain, "mark-cold", "--functions", str(extra_file), str(candidate_bc), str(post_marked)
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "cold-pre-minsize-mark-survivors.json",
            require_empty_stderr=True,
        )
        _require_bitcode_header(post_marked)
        move_file(post_marked, candidate_bc, "cold pre-minsize candidate bitcode")
        final_info = _inspect_bitcode_functions(
            toolchain,
            paths,
            candidate_bc,
            stage_dir / "final-inspect.json",
            "cold-pre-minsize-final-inspect.json",
        )
        if set(final_info["hot"]) != expected_hot:
            raise PgsoError(
                "cold pre-minsize hot -O2 set still differs after marking cold-only survivors"
            )
        if set(final_info["optsize"]) != ctx.base_opt:
            raise PgsoError(
                "cold pre-minsize startup optsize set changed after marking cold-only survivors"
            )

    refined_symbols = _defined_external_symbols(
        toolchain, candidate_bc, paths.logs / "cold-pre-minsize-public-after.json"
    )
    if refined_symbols != ctx.baseline_symbols:
        raise PgsoError(
            "cold pre-minsize changed the public symbol surface: "
            f"before={ctx.baseline_symbols}, after={refined_symbols}"
        )

    move_file(candidate_bc, paths.profile_use_base_bitcode, "profile-use base bitcode")
    summary_record = {
        "applied": True,
        "fallback": False,
        "fallback_reason": None,
        "attempts": attempts_used,
        "marked_cold": len(cold_mark),
        "hot_functions": sorted(expected_hot),
        "optsize_functions": sorted(ctx.base_opt),
        "hash_warnings": 0,
        "cold_only_survivors": len(extra_hot),
        "inlined_unprofiled_bench_hot": sorted(allowed_missing),
        "kept_unprofiled_bench_hot": sorted(allowed_extra),
        "newly_exposed_rodata_excluded": exposed_rodata_callees,
    }
    write_text(
        paths.logs / "cold-pre-minsize.json",
        json.dumps(summary_record, indent=2, sort_keys=True) + "\n",
        "cold pre-minsize summary",
    )
    return tuple(sorted(expected_hot))


def _record_cold_pre_minsize_fallback(
    paths: PipelinePaths,
    reason: str,
    *,
    attempts: int = 0,
) -> None:
    """Record a clean fallback to base profile-use bitcode and emit one warning line."""
    summary_record = {
        "applied": False,
        "fallback": True,
        "fallback_reason": reason,
        "selector": paths.selector,
        "attempts": attempts,
        "marked_cold": 0,
        "hot_functions": [],
        "optsize_functions": [],
        "hash_warnings": 0,
        "cold_only_survivors": 0,
    }
    write_text(
        paths.logs / "cold-pre-minsize.json",
        json.dumps(summary_record, indent=2, sort_keys=True) + "\n",
        "cold pre-minsize summary",
    )
    one_line_reason = " ".join(reason.split())
    emit_progress(f"warning: cold pre-minsize fallback ({paths.selector}): {one_line_reason}")


def _refine_cold_pre_minsize(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    seed_input: pathlib.Path,
    after_prep: pathlib.Path | None = None,
    profile: pathlib.Path,
    opt_size_functions: pathlib.Path | None,
    no_outline_functions: pathlib.Path | None,
    no_merge_functions: pathlib.Path | None,
    cold_rodata_exclude_functions: pathlib.Path | None = None,
    baseline_return_path_warnings: set[str] | None = None,
    check_stderr: Callable[[str], None] | None = None,
) -> tuple[str, ...]:
    """Run single-module cold pre-minsize refinement; fall back to base on any guard trip."""
    protected = (
        _read_optional_function_names(opt_size_functions, "opt-size function list")
        | _read_optional_function_names(no_outline_functions, "no-outline function list")
        | _read_optional_function_names(no_merge_functions, "no-merge function list")
    )
    cold_rodata_exclude = _read_optional_function_names(
        cold_rodata_exclude_functions, "cold-rodata exclude list"
    )
    stage_dir = paths.candidate / f"{paths.binary_name}.cold-pre-minsize"
    shutil.rmtree(stage_dir, ignore_errors=True)
    make_folder(stage_dir, "cold pre-minsize staging folder")
    attempts_counter = [0]
    fallback_hot: list[tuple[str, ...] | None] = [None]
    try:
        ctx = _prepare_cold_pre_minsize_context(
            toolchain,
            paths,
            stage_dir,
            seed_input=seed_input,
            after_prep=after_prep,
            profile=profile,
            protected=protected,
            cold_rodata_exclude=cold_rodata_exclude,
            baseline_return_path_warnings=baseline_return_path_warnings or set(),
            fallback_hot=fallback_hot,
        )
        if not ctx.cold_mark:
            summary_record = {
                "applied": False,
                "fallback": False,
                "fallback_reason": None,
                "attempts": 0,
                "marked_cold": 0,
                "hot_functions": sorted(ctx.base_hot),
                "optsize_functions": sorted(ctx.base_opt),
                "hash_warnings": 0,
                "cold_only_survivors": 0,
                "skipped": "no cold functions outside keep cone",
            }
            write_text(
                paths.logs / "cold-pre-minsize.json",
                json.dumps(summary_record, indent=2, sort_keys=True) + "\n",
                "cold pre-minsize summary",
            )
            return tuple(sorted(ctx.base_hot))
        converge_kwargs: dict[str, Any] = {} if check_stderr is None else {"check_stderr": check_stderr}
        candidate_bc, cand_info, cold_mark, attempts_used = _converge_cold_pre_minsize(
            toolchain, paths, stage_dir, ctx, attempts_counter, **converge_kwargs
        )
        return _verify_and_finalize_cold_pre_minsize(
            toolchain, paths, stage_dir, ctx, candidate_bc, cand_info, cold_mark, attempts_used
        )
    except (PipelineCancelled, _ColdPreMinsizeProtectedRootError):
        raise
    except PgsoError as error:
        _record_cold_pre_minsize_fallback(paths, str(error), attempts=attempts_counter[0])
        if fallback_hot[0] is not None:
            return fallback_hot[0]
        return _inspect_hot_functions(toolchain, paths)
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)


def _inspect_hot_functions(toolchain: Toolchain, paths: PipelinePaths) -> tuple[str, ...]:
    """Return hot `-O2` functions from `profile_use_base_bitcode` so outlining skips them."""
    inspect_json = paths.candidate / f"{paths.binary_name}.hot-inspect.json"
    try:
        info = _inspect_bitcode_functions(
            toolchain,
            paths,
            paths.profile_use_base_bitcode,
            inspect_json,
            "hot-no-outline-inspect.json",
        )
        result = tuple(sorted(info["hot"]))
    except BaseException as error:
        remove_left_file(
            inspect_json,
            "hot no-outline inspection JSON",
            error,
            made=os.path.lexists(inspect_json),
        )
        if isinstance(error, PipelineCancelled) or not isinstance(error, PgsoError):
            raise
        # Fallback hot-list inspection is best-effort when cold pre-minsize is off.
        one_line_reason = " ".join(str(error).split())
        emit_progress(f"warning: hot no-outline inspection failed ({paths.selector}): {one_line_reason}")
        return ()
    remove_file(inspect_json, "hot no-outline inspection JSON", missing_ok=True)
    return result


def _cold_pre_minsize_applied(logs_dir: pathlib.Path) -> tuple[bool, int]:
    """Return `(applied_without_fallback, attempts)` from `cold-pre-minsize.json`."""
    summary_path = logs_dir / "cold-pre-minsize.json"
    try:
        if not checked_is_file(summary_path):
            return False, 0
        raw = json.loads(read_text(summary_path, "cold pre-minsize summary"))
    except PipelineCancelled:
        raise
    except (OSError, PgsoError, ValueError, TypeError):
        return False, 0
    if not isinstance(raw, Mapping):
        return False, 0
    applied = bool(raw.get("applied")) and not bool(raw.get("fallback"))
    attempts = raw.get("attempts")
    return applied, attempts if isinstance(attempts, int) and not isinstance(attempts, bool) else 0


def cold_pre_minsize_enabled(selector: str) -> bool:
    """Return whether `ir_cold_pre_minsize` runs by default for `selector`.

    Disabled for `fx` because `PROFILE_SUMMARY_CUTOFF_COLD = 600_000` drops
    most profiled functions' PGO records and demotes interactive `.text.hot`
    functions; heavy benchmark selectors keep it enabled.
    """
    return selector != "fx"


def run_with_cold_pre_minsize_fallback(
    paths: PipelinePaths,
    build_and_verify: Callable[[bool], T],
) -> T:
    """Run `build_and_verify(True)` with cold pre-minsize enabled when enabled
    for `paths.selector`; if any downstream build-time check fails with
    `PgsoError` while cold pre-minsize was applied, rebuild once with
    `build_and_verify(False)` and record the fallback reason. Cancellation or a
    failure that also occurs without cold pre-minsize propagates unchanged."""
    if not cold_pre_minsize_enabled(paths.selector):
        return build_and_verify(False)
    try:
        return build_and_verify(True)
    except PipelineCancelled:
        raise
    except PgsoError as error:
        applied, attempts = _cold_pre_minsize_applied(paths.logs)
        if not applied:
            raise
        reason = f"downstream verification failed: {error}"
        result = build_and_verify(False)
        _record_cold_pre_minsize_fallback(paths, reason, attempts=attempts)
        return result


def apply_profile(
    toolchain: Toolchain,
    paths: PipelinePaths,
    expected_bitcode_sha256: str,
    *,
    profile_path: pathlib.Path | None = None,
    opt_size_functions: pathlib.Path | None = None,
    no_outline_functions: pathlib.Path | None = None,
    no_merge_functions: pathlib.Path | None = None,
    cold_rodata_exclude_functions: pathlib.Path | None = None,
    production_flags: bool = False,
    stderr_check: Callable[[str], None] | None = None,
    enable_cold_pre_minsize: bool | None = None,
) -> pathlib.Path:
    """Apply the profile, then outline and clean up the result.

    Profile use always runs on the unmodified seed bitcode so its pre-PGO
    passes match instrumentation bit-for-bit. The functions listed in
    `opt_size_functions`, one per line, are marked `optsize` (never `minsize`)
    after profile use and cold pre-minsize refinement so exempted cold startup
    functions compile for size at `-Os` without `minsize` or `cold-memops`
    while never perturbing pre-PGO analysis on kept records.
    The functions listed in `no_outline_functions`, one per line, are marked
    `nooutline` before outlining, so neither outliner moves their code into
    shared helpers placed elsewhere. `production_flags` gives a benchmark the
    production profile-use flags. `stderr_check` judges what profile use
    wrote to stderr, `check_profile_use_stderr` when it is None; only
    scripts/pgso/stale.py, which applies an older commit's profile, passes
    another rule.
    """
    validate_bitcode_hash(paths.bitcode, expected_bitcode_sha256)
    profile = profile_path or paths.merged_profile
    _require_nonempty_file(profile, "merged profile")
    listed = ""
    if opt_size_functions is not None:
        try:
            if not checked_is_file(opt_size_functions):
                raise PgsoError(f"opt-size function list is missing: {display(str(opt_size_functions))}")
            listed = opt_size_functions.read_text(encoding="utf-8")
        except UnicodeDecodeError as error:
            # The same rule as ir_size.py's opt-size: a list that is not UTF-8
            # is an error that names the file, not a traceback. display()
            # escapes a line feed in the path too, so the error stays one line.
            raise PgsoError(
                f"opt-size function list is not UTF-8: {display(str(opt_size_functions))}: {error}"
            ) from error
        except OSError as error:
            # A list that cannot be read, such as one without read permission
            # or in a folder without search permission (`checked_is_file`),
            # is an error that names the file too.
            raise PgsoError(
                f"could not read opt-size function list: {display(str(opt_size_functions))}: {error.strerror or error}"
            ) from error
    production = production_flags or paths.selector == "fx"
    prep_bc: pathlib.Path | None = None
    if production:
        prep_bc = _ensure_profile_prep_bitcode(toolchain, paths, paths.bitcode, expected_bitcode_sha256)
    profile_use = run_checked(
        profile_use_argv(
            toolchain,
            paths,
            profile,
            input_bitcode=prep_bc,
            production_flags=production_flags,
            post_prep=production,
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "profile-use.json",
        max_capture_chars=LARGE_OUTPUT_CHARS,
    )
    if getattr(profile_use, "stderr_truncated", False):
        raise PgsoError(
            f"profile use stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({profile_use.stderr_total_chars} characters)"
        )
    (stderr_check or check_profile_use_stderr)(profile_use.stderr)
    _require_nonempty_file(
        paths.profile_use_base_bitcode,
        "whole-program profile-use bitcode",
    )
    if no_outline_functions is not None:
        _require_nonempty_file(no_outline_functions, "no-outline function list")
    hot_no_outline: tuple[str, ...] = ()
    use_cold_pre_minsize = (
        cold_pre_minsize_enabled(paths.selector)
        if enable_cold_pre_minsize is None
        else enable_cold_pre_minsize
    )
    if production:
        if use_cold_pre_minsize:
            refine_kwargs: dict[str, Any] = {} if stderr_check is None else {"check_stderr": stderr_check}
            hot_no_outline = _refine_cold_pre_minsize(
                toolchain,
                paths,
                seed_input=paths.bitcode,
                after_prep=prep_bc,
                profile=profile,
                opt_size_functions=opt_size_functions if listed.strip() else None,
                no_outline_functions=no_outline_functions,
                no_merge_functions=no_merge_functions,
                cold_rodata_exclude_functions=cold_rodata_exclude_functions or no_merge_functions,
                baseline_return_path_warnings=extract_return_path_warning_functions(
                    profile_use.stderr
                ),
                **refine_kwargs,
            )
        else:
            skip_reason = (
                f"disabled for {paths.selector}"
                if not cold_pre_minsize_enabled(paths.selector)
                else "disabled"
            )
            write_text(
                paths.logs / "cold-pre-minsize.json",
                json.dumps(
                    {
                        "selector": paths.selector,
                        "applied": False,
                        "fallback": False,
                        "fallback_reason": None,
                        "skipped": skip_reason,
                        "attempts": 0,
                        "marked_cold": 0,
                        "cold_only_survivors": 0,
                        "hash_warnings": 0,
                    },
                    indent=2,
                    sort_keys=True,
                )
                + "\n",
                "cold pre-minsize summary",
            )
            hot_no_outline = _inspect_hot_functions(toolchain, paths)
    if listed.strip():
        assert opt_size_functions is not None
        staged_opt_size = paths.candidate / f"{paths.binary_name}.opt-size.bc"
        opt_size_made = False
        try:
            run_checked(
                ir_size_argv(
                    toolchain,
                    "opt-size",
                    paths.profile_use_base_bitcode,
                    staged_opt_size,
                    ("--functions", str(opt_size_functions)),
                ),
                cwd=paths.root,
                env=os.environ.copy(),
                timeout_s=900,
                log_path=paths.logs / "opt-size.json",
                require_empty_stderr=True,
            )
            # ir_size ended well, so the module is there, even when its
            # folder can no longer be searched.
            opt_size_made = True
            _require_bitcode_header(staged_opt_size)
            move_file(
                staged_opt_size,
                paths.profile_use_base_bitcode,
                "profile-use base bitcode",
            )
        except BaseException as error:
            # The first error stays the one raised; a staged module left behind
            # is noted on it, when ir_size made it or it is still to be seen. A
            # module never made gets no note: in a folder that cannot be
            # searched its removal fails too.
            if not _removed(staged_opt_size) and (opt_size_made or os.path.lexists(staged_opt_size)):
                error.add_note(f"the staged opt-size bitcode {display(str(staged_opt_size))} could not be removed")
            raise
        opt_size_names = {
            line.strip() for line in listed.splitlines() if line.strip()
        }
        hot_no_outline = tuple(
            name for name in hot_no_outline if name not in opt_size_names
        )
    effective_no_outline = no_outline_functions
    staged_no_outline_list: pathlib.Path | None = None
    if hot_no_outline:
        merged_no_outline = set(hot_no_outline)
        if no_outline_functions is not None:
            merged_no_outline |= _read_optional_function_names(
                no_outline_functions, "no-outline function list"
            )
        staged_no_outline_list = paths.candidate / f"{paths.binary_name}.no-outline-functions.txt"
        write_text(
            staged_no_outline_list,
            "\n".join(sorted(merged_no_outline)) + "\n",
            "staged no-outline function list",
        )
        effective_no_outline = staged_no_outline_list
    if effective_no_outline is not None:
        marked = paths.profile_use_base_bitcode.with_name(
            paths.profile_use_base_bitcode.name + ".no-outline.bc"
        )
        made = False
        try:
            run_checked(
                ir_size_argv(
                    toolchain,
                    "no-outline",
                    paths.profile_use_base_bitcode,
                    marked,
                    ("--functions", str(effective_no_outline)),
                ),
                cwd=paths.root,
                env=os.environ.copy(),
                timeout_s=900,
                log_path=paths.logs / "no-outline.json",
                require_empty_stderr=True,
            )
            made = True
            _require_bitcode_header(marked)
            move_file(marked, paths.profile_use_base_bitcode, "profile-use base bitcode")
        except BaseException as error:
            # Also on Ctrl+C: no no-outline bitcode is left behind.
            remove_left_file(marked, "no-outline bitcode", error, made=made)
            if staged_no_outline_list is not None:
                remove_left_file(
                    staged_no_outline_list,
                    "staged no-outline function list",
                    error,
                    made=True,
                )
            raise
        if staged_no_outline_list is not None:
            remove_file(staged_no_outline_list, "staged no-outline function list", missing_ok=True)
    if paths.selector != "fx":
        _outline_without_folded_constants(
            toolchain,
            paths,
            paths.profile_use_base_bitcode,
            paths.profile_use_bitcode,
            "profile-use",
        )
        rewrite_sparse_constants(
            toolchain,
            paths,
            exclude_cold_scheduling_functions=no_outline_functions,
        )
        return paths.profile_use_bitcode

    original_symbols = _defined_external_symbols(
        toolchain,
        paths.profile_use_base_bitcode,
        paths.logs / "public-symbols-before.json",
    )
    _outline_without_folded_constants(
        toolchain,
        paths,
        paths.profile_use_base_bitcode,
        paths.outlined_bitcode,
        "profile-use",
    )
    run_checked(
        cleanup_outlined_ir_argv(toolchain, paths),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "cleanup-outlined-ir.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.profile_use_bitcode, "profile-use bitcode")
    effective_cold_rodata_exclude = cold_rodata_exclude_functions
    staged_cold_rodata_exclude: pathlib.Path | None = None
    base_rodata_exclude = cold_rodata_exclude_functions or no_merge_functions
    if base_rodata_exclude is not None:
        summary_path = paths.logs / "cold-pre-minsize.json"
        if checked_is_file(summary_path):
            try:
                summary_data = json.loads(read_text(summary_path, "cold pre-minsize summary"))
            except (PgsoError, ValueError):
                summary_data = {}
            extra_excluded = (
                summary_data.get("newly_exposed_rodata_excluded", ())
                if isinstance(summary_data, dict) and summary_data.get("applied")
                else ()
            )
            if extra_excluded:
                merged_excluded = _read_optional_function_names(
                    base_rodata_exclude, "cold-rodata exclude list"
                ) | {str(name) for name in extra_excluded if str(name).strip()}
                staged_cold_rodata_exclude = (
                    paths.candidate / f"{paths.binary_name}.cold-rodata-exclude.txt"
                )
                write_text(
                    staged_cold_rodata_exclude,
                    "\n".join(sorted(merged_excluded)) + "\n",
                    "staged cold-rodata exclude list",
                )
                effective_cold_rodata_exclude = staged_cold_rodata_exclude
    try:
        rewrite_sparse_constants(
            toolchain,
            paths,
            no_merge_functions=no_merge_functions,
            cold_rodata_exclude_functions=effective_cold_rodata_exclude,
            exclude_cold_scheduling_functions=no_outline_functions,
        )
    finally:
        if staged_cold_rodata_exclude is not None:
            remove_file(
                staged_cold_rodata_exclude,
                "staged cold-rodata exclude list",
                missing_ok=True,
            )
    outlined_symbols = _defined_external_symbols(
        toolchain,
        paths.profile_use_bitcode,
        paths.logs / "public-symbols-after.json",
    )
    if outlined_symbols != original_symbols:
        raise PgsoError(
            "outlining changed the public symbol surface: "
            f"before={original_symbols}, after={outlined_symbols}"
        )
    return paths.profile_use_bitcode


def _rewrite_outliner_input(
    toolchain: Toolchain,
    paths: PipelinePaths,
    source: pathlib.Path,
    name: str,
) -> pathlib.Path:
    expanded = source.with_name(source.name + ".expanded.bc")
    run_checked(
        ir_size_argv(toolchain, "expand-constant-exprs", source, expanded),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"expand-constant-exprs-{name}.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(expanded)
    swapped = source.with_name(source.name + ".swapped.bc")
    run_checked(
        ir_size_argv(toolchain, "swap-compares", expanded, swapped),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"swap-compares-{name}.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(swapped)
    widened = source.with_name(source.name + ".widened.bc")
    run_checked(
        ir_size_argv(toolchain, "widen-constants", swapped, widened),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"widen-constants-{name}.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(widened)
    return widened


def _outline_and_check(
    toolchain: Toolchain,
    paths: PipelinePaths,
    source: pathlib.Path,
    output: pathlib.Path,
    name: str,
) -> None:
    _outline_excluding_dropped_outputs(toolchain, paths, source, output, name)
    run_checked(
        ir_size_argv(toolchain, "check-outlined", output, None),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"check-outlined-{name}.json",
        require_empty_stderr=True,
    )


def _outline_without_folded_constants(
    toolchain: Toolchain,
    paths: PipelinePaths,
    source: pathlib.Path,
    output: pathlib.Path,
    name: str,
) -> None:
    widened = _rewrite_outliner_input(toolchain, paths, source, name)
    _outline_and_check(toolchain, paths, widened, output, name)


def _outline_excluding_dropped_outputs(
    toolchain: Toolchain,
    paths: PipelinePaths,
    source: pathlib.Path,
    output: pathlib.Path,
    name: str,
) -> None:
    """Outline `source` into `output`, and while the outliner drops an
    outlined function's output stores, mark that function's callers
    `nooutline` and outline `source` again.

    Each round is logged in `outline-rounds-{name}.json`. The caller's
    check-outlined fails on anything still dropped after the last round.
    """
    excluded: list[str] = []
    excluded_list = paths.logs / f"outline-excluded-{name}.txt"
    marked = source.with_name(source.name + ".excluded.bc")
    rounds = []
    candidate = source
    for number in range(1, IR_OUTLINER_ROUNDS + 1):
        run_checked(
            outline_ir_argv(toolchain, candidate, output),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / f"outline-{name}-round-{number}.json",
            require_empty_stderr=True,
        )
        _require_nonempty_file(output, "outlined IR")
        result = run_checked(
            ir_size_argv(toolchain, "dropped-outputs", output, None),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / f"dropped-outputs-{name}-round-{number}.json",
            require_empty_stderr=True,
        )
        try:
            summary = json.loads(result.stdout)
        except json.JSONDecodeError as error:
            raise PgsoError(f"dropped-outputs printed no JSON: {result.stdout!r}") from error
        if (
            not isinstance(summary, dict)
            or not isinstance(summary.get("instances"), list)
            or not isinstance(summary.get("callers"), list)
            or not all(isinstance(caller, str) for caller in summary["callers"])
        ):
            raise PgsoError(f"dropped-outputs printed no instance list: {result.stdout!r}")
        added = [caller for caller in summary["callers"] if caller not in excluded]
        rounds.append({
            "round": number,
            "outlined_functions": summary.get("outlined_functions"),
            "dropped_outputs": summary["instances"],
            "excluded": added if number < IR_OUTLINER_ROUNDS else [],
        })
        if not summary["instances"] or not added or number == IR_OUTLINER_ROUNDS:
            break
        excluded.extend(added)
        write_text(excluded_list, "".join(f"{caller}\n" for caller in excluded), "outline exclusion list")
        run_checked(
            ir_size_argv(toolchain, "no-outline", source, marked, ("--functions", str(excluded_list))),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / f"no-outline-{name}-round-{number}.json",
            require_empty_stderr=True,
        )
        _require_bitcode_header(marked)
        candidate = marked
    write_text(
        paths.logs / f"outline-rounds-{name}.json",
        json.dumps({"rounds": rounds, "excluded": excluded}, indent=2, sort_keys=True) + "\n",
        "outline rounds record",
    )


def verify_release_safe_ir(ir_path: pathlib.Path) -> None:
    required = {
        "checked arithmetic": re.compile(
            r"llvm\.[su](?:add|sub|mul)\.with\.overflow"
        ),
        "integer overflow panic": re.compile(r"integer overflow"),
        # Release builds panic through crash_panic.SimplePanic, whose messages
        # are whole string constants; FullPanic formats a value after a colon.
        "bounds panic": re.compile(r'index out of bounds(?:: index |\\00")'),
        "error-unwrapping panic": re.compile(r'attempt to unwrap error(?:: |\\00")'),
        "null-unwrapping panic": re.compile(r"attempt to use null value"),
        "unreachable panic": re.compile(r"reached unreachable code"),
    }
    found: set[str] = set()
    for line in text_lines(ir_path, "ReleaseSafe check IR", errors="replace"):
        for label, pattern in required.items():
            if label not in found and pattern.search(line):
                found.add(label)
        if len(found) == len(required):
            return
    missing = ", ".join(label for label in required if label not in found)
    raise PgsoError(f"ReleaseSafe evidence missing: {missing}")


OUTLINER_SUFFIX_LOG = "outliner-suffix.json"


def _clear_outliner_suffix_record(paths: PipelinePaths) -> None:
    """Remove an earlier attempt's summary, so it never stands for this one."""
    remove_file(paths.logs / OUTLINER_SUFFIX_LOG, "earlier outliner-suffix summary", missing_ok=True)


def _record_outliner_suffix_fallback(paths: PipelinePaths, reason: str) -> None:
    """Record a clean fallback to unmodified `llc -filetype=obj` and emit one warning."""
    record = {
        "applied": False,
        "fallback": True,
        "fallback_reason": reason,
        "selector": paths.selector,
        "rewritten_helpers": 0,
        "rewritten_call_sites": 0,
        "saved_text_bytes_estimate": 0,
        "cold_func_descs": 0,
    }
    try:
        write_text(
            paths.logs / OUTLINER_SUFFIX_LOG,
            json.dumps(record, indent=2, sort_keys=True) + "\n",
            "outliner-suffix summary",
        )
    except PipelineCancelled:
        raise
    except (PgsoError, OSError) as write_err:
        emit_progress(f"warning: could not write outliner-suffix fallback summary: {write_err}")
    emit_progress(f"warning: outliner-suffix fallback ({paths.selector}): {' '.join(reason.split())}")


def _outliner_suffix_applied(logs_dir: pathlib.Path) -> bool:
    summary_path = logs_dir / OUTLINER_SUFFIX_LOG
    try:
        if not checked_is_file(summary_path):
            return False
        raw = json.loads(read_text(summary_path, "outliner-suffix summary"))
    except PipelineCancelled:
        raise
    except (OSError, PgsoError, ValueError, TypeError):
        return False
    return isinstance(raw, Mapping) and bool(raw.get("applied")) and not bool(raw.get("fallback"))


def run_with_outliner_suffix_fallback(
    paths: PipelinePaths,
    build_and_verify: Callable[[bool], T],
) -> T:
    """Run `build_and_verify(True)` with outliner suffix sharing; on any downstream
    `PgsoError` when the pass applied, rebuild once with `build_and_verify(False)`
    and record the fallback reason. `PipelineCancelled` always propagates."""
    _clear_outliner_suffix_record(paths)
    try:
        return build_and_verify(True)
    except PipelineCancelled:
        raise
    except PgsoError as error:
        if not _outliner_suffix_applied(paths.logs):
            raise
        reason = f"downstream verification failed: {error}"
        result = build_and_verify(False)
        _record_outliner_suffix_fallback(paths, reason)
        return result


def emit_candidate_object(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    production_flags: bool = False,
    enable_outliner_suffix: bool = True,
    obj_argv: Sequence[str] | None = None,
    log_stem: str = "candidate-object",
) -> None:
    """Emit `paths.profile_use_object`, applying AArch64 outliner suffix sharing
    when enabled and falling back cleanly to unmodified `llc -filetype=obj`.
    `obj_argv`, `candidate_object_argv` by default, is that `llc` command; it
    ends with `<bitcode> -o <object>`."""
    if obj_argv is None:
        obj_argv = candidate_object_argv(toolchain, paths, production_flags=production_flags)
    _clear_outliner_suffix_record(paths)

    production = production_flags or paths.selector in ("fx", "unit_tests")
    if (
        enable_outliner_suffix
        and production
        and toolchain.target in _AARCH64_TARGETS
        and toolchain.platform.candidate_link_accepts_branch_addends(paths)
    ):
        is_macos = toolchain.target == "aarch64-macos"
        raw_asm = paths.profile_use_object.with_suffix(".outliner-raw.s")
        rewritten_asm = paths.profile_use_object.with_suffix(".outliner-suffix.s")
        staged_obj = paths.profile_use_object.with_suffix(".outliner-suffix.o")
        try:
            llvm_mc = getattr(toolchain, "llvm_mc", None)
            if llvm_mc is None:
                raise outliner_suffix.OutlinerSuffixError("llvm-mc is not configured on toolchain")
            triple, cpu = outliner_suffix.parse_ir_target_info(paths.profile_use_ir)
            asm_argv = (obj_argv[0], "-filetype=asm", *obj_argv[2:-1], str(raw_asm))
            run_checked(
                asm_argv, cwd=paths.root, env=os.environ.copy(), timeout_s=900,
                log_path=paths.logs / f"{log_stem}-asm.json", require_empty_stderr=True,
            )
            _require_nonempty_file(raw_asm, "candidate assembly")
            summary = outliner_suffix.rewrite_assembly(
                raw_asm, rewritten_asm, is_macos=is_macos,
                ir_path=paths.profile_use_ir,
            )
            expected_cold = set(summary.pop("expected_cold_symbols"))
            if int(summary["rewritten_helpers"]) == 0:
                raise outliner_suffix.OutlinerSuffixError("no eligible outliner suffix helpers")
            mc_argv = [str(llvm_mc), f"-triple={triple}"]
            if cpu:
                mc_argv.append(f"-mcpu={cpu}")
            mc_argv.extend(("-filetype=obj", str(rewritten_asm), "-o", str(staged_obj)))
            run_checked(
                tuple(mc_argv), cwd=paths.root, env=os.environ.copy(), timeout_s=900,
                log_path=paths.logs / f"{log_stem}-mc.json", require_empty_stderr=True,
            )
            _require_nonempty_file(staged_obj, "rewritten candidate object")
            if is_macos:
                outliner_suffix.verify_macho_cold_symbols(staged_obj, expected=expected_cold)
            move_file(staged_obj, paths.profile_use_object, "rewritten candidate object")
            summary["selector"] = paths.selector
            write_text(
                paths.logs / OUTLINER_SUFFIX_LOG,
                json.dumps(summary, indent=2, sort_keys=True) + "\n",
                "outliner-suffix summary",
            )
            return
        except PipelineCancelled:
            raise
        except Exception as error:
            _record_outliner_suffix_fallback(paths, f"{type(error).__name__}: {error}")
        finally:
            remove_file(raw_asm, "candidate raw assembly", missing_ok=True)
            remove_file(rewritten_asm, "candidate rewritten assembly", missing_ok=True)
            remove_file(staged_obj, "candidate staged object", missing_ok=True)

    run_checked(
        tuple(obj_argv),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / f"{log_stem}.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.profile_use_object, "candidate object")


ZEROEXT_I16_TIMEOUT_S = 300


def _stage_zeroext_i16(toolchain: Toolchain, paths: PipelinePaths, staged: pathlib.Path) -> dict:
    result = run_checked(
        ir_size_argv(toolchain, "zeroext-i16", paths.profile_use_bitcode, staged),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=ZEROEXT_I16_TIMEOUT_S,
        log_path=paths.logs / "zeroext-i16-run.json",
        require_empty_stderr=True,
    )
    _require_bitcode_header(staged)
    summary = json.loads(result.stdout)
    if not isinstance(summary, dict) or summary.get("pass") != "zeroext-i16":
        raise PgsoError("missing zeroext-i16 pass summary")
    functions, calls = summary.get("functions"), summary.get("calls")
    if type(functions) is not int or type(calls) is not int or not 0 <= functions <= calls:
        raise PgsoError("invalid zeroext-i16 pass counts")
    run_checked(
        (str(toolchain.opt), "-passes=verify", "-disable-output", str(staged)),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=ZEROEXT_I16_TIMEOUT_S,
        log_path=paths.logs / "zeroext-i16-verify.json",
        require_empty_stderr=True,
    )
    return summary


ZEROEXT_FALLBACK_LOG = "zeroext-i16-fallback.json"


def _write_zeroext_record(log: pathlib.Path, record: dict) -> None:
    alternate = log.with_name(ZEROEXT_FALLBACK_LOG)
    text = json.dumps(record, sort_keys=True) + "\n"
    try:
        write_text(log, text, "zeroext-i16 summary")
    except PipelineCancelled:
        raise
    except PgsoError:
        if not record["fallback"]:
            raise
        # The failed write may have left a previous success at the usual path.
        write_text_replacing(alternate, text, "zeroext-i16 fallback summary")
    else:
        remove_file(alternate, "stale zeroext-i16 fallback summary", missing_ok=True)


def run_with_zeroext_i16(
    toolchain: Toolchain, paths: PipelinePaths, build: Callable[[PipelinePaths], T]
) -> T:
    """Use a separate module until both verification and code generation succeed."""
    if toolchain.target not in ("aarch64-linux", "aarch64-macos"):
        return build(paths)
    staged = paths.candidate / f"{paths.binary_name}.zeroext-{uuid.uuid4().hex}.bc"
    log = paths.logs / "zeroext-i16.json"
    try:
        summary = _stage_zeroext_i16(toolchain, paths, staged)
        result = build(dataclasses.replace(paths, profile_use_bitcode=staged))
        summary.update(applied=True, fallback=False, fallback_reason=None)
        _write_zeroext_record(log, summary)
        move_file(staged, paths.profile_use_bitcode, "zeroext-i16 bitcode")
        return result
    except PipelineCancelled:
        raise
    except Exception as error:
        reason = str(error) or type(error).__name__
        emit_progress(f"warning: zeroext-i16 fallback ({paths.selector}): {' '.join(reason.split())}")
        record = {"applied": False, "fallback": True, "fallback_reason": reason}
        try:
            _write_zeroext_record(log, record)
        except PipelineCancelled:
            raise
        except PgsoError as log_error:
            emit_progress(f"warning: could not log zeroext-i16 fallback: {log_error}")
    finally:
        if not _removed(staged):
            emit_progress(f"warning: could not remove staged zeroext-i16 bitcode: {staged}")
    return build(paths)


def _zeroext_record(logs: pathlib.Path) -> dict | None:
    log = logs / ZEROEXT_FALLBACK_LOG
    try:
        if not checked_is_file(log):
            log = logs / "zeroext-i16.json"
        if not present(log):
            return None
        record = json.loads(read_text(log, "zeroext-i16 summary"))
        if not isinstance(record, dict) or not isinstance(record.get("fallback"), bool):
            raise PgsoError("invalid zeroext-i16 summary")
        return record
    except PipelineCancelled:
        raise
    except (OSError, PgsoError, ValueError) as error:
        return {"applied": False, "fallback": True, "fallback_reason": str(error)}


def zeroext_i16_evidence(paths: PipelinePaths) -> dict:
    fx = _zeroext_record(paths.logs)
    benchmarks = {}
    fallbacks = ["fx"] if fx and fx["fallback"] else []
    for selector in ARTIFACT_LAYOUTS:
        if selector in ("fx", "unit_tests"):
            continue
        record = _zeroext_record(paths.root / "heavy" / selector / "logs")
        if record is not None:
            benchmarks[selector] = record
            if record["fallback"]:
                fallbacks.append(selector)
    return {"fx": fx, "benchmarks": benchmarks, "fallbacks": fallbacks, "any_fallback": bool(fallbacks)}


def link_candidate(
    toolchain: Toolchain,
    paths: PipelinePaths,
    *,
    require_release_safe_evidence: bool = True,
    production_flags: bool = False,
    enable_outliner_suffix: bool = True,
) -> pathlib.Path:
    """Generate and link the candidate. A link that fails after outliner
    suffix sharing applied is redone without it inside the same zeroext-i16
    attempt, so that failure never discards the zeroext-i16 module."""
    _require_nonempty_file(paths.profile_use_bitcode, "profile-use bitcode")
    toolchain.platform.prepare_candidate_bitcode(toolchain, paths)

    def build_with(candidate: PipelinePaths, enable_suffix: bool) -> pathlib.Path:
        return _link_prepared_candidate(
            toolchain,
            candidate,
            require_release_safe_evidence,
            production_flags,
            enable_outliner_suffix=enable_suffix,
        )

    def build(candidate: PipelinePaths) -> pathlib.Path:
        if not enable_outliner_suffix:
            return build_with(candidate, False)
        return run_with_outliner_suffix_fallback(candidate, lambda enable: build_with(candidate, enable))

    if paths.selector == "fx" or production_flags:
        return run_with_zeroext_i16(toolchain, paths, build)
    return build(paths)


def _link_prepared_candidate(
    toolchain: Toolchain,
    paths: PipelinePaths,
    require_release_safe_evidence: bool,
    production_flags: bool,
    *,
    enable_outliner_suffix: bool = True,
) -> pathlib.Path:
    run_checked(
        (
            str(toolchain.opt),
            "-S",
            str(paths.profile_use_bitcode),
            "-o",
            str(paths.profile_use_ir),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "profile-use-ir.json",
        require_empty_stderr=True,
    )
    _require_nonempty_file(paths.profile_use_ir, "profile-use textual IR")
    if require_release_safe_evidence:
        verify_release_safe_ir(paths.profile_use_ir)

    emit_candidate_object(
        toolchain,
        paths,
        production_flags=production_flags,
        enable_outliner_suffix=enable_outliner_suffix,
    )
    toolchain.platform.link_candidate_binary(toolchain, paths)
    return paths.candidate_binary


def validate_candidate_size(candidate: pathlib.Path, ceiling_mib: float) -> ArtifactEvidence:
    _require_nonempty_file(candidate, "candidate executable")
    return size_gate(read_size(candidate, "candidate executable"), ceiling_mib)


def reject_profile_outputs(
    before: set[pathlib.Path],
    after: set[pathlib.Path],
) -> None:
    generated = after - before
    if generated:
        names = ", ".join(str(path) for path in sorted(generated))
        raise PgsoError(f"candidate created profile output: {names}")


def verify_candidate(
    toolchain: Toolchain,
    paths: PipelinePaths,
    control: Mapping[str, str],
) -> CandidateEvidence:
    _require_nonempty_file(paths.candidate_binary, "candidate executable")
    metadata = toolchain.platform.inspect_candidate(toolchain, paths, control)
    artifact = validate_candidate_size(
        paths.candidate_binary, toolchain.platform.SIZE_CEILING_MIB
    )

    # A folder that cannot be listed is an error, not one with no profiles:
    # reject_profile_outputs would pass without seeing a profile there.
    before = raw_profiles(paths.candidate_profiles, "candidate profile folder")
    environment = _runtime_environment(paths)
    environment["LLVM_PROFILE_FILE"] = str(
        paths.candidate_profiles / "candidate-%p.profraw"
    )
    help_result = run_checked(
        (str(paths.candidate_binary), "help"),
        cwd=paths.root,
        env=environment,
        timeout_s=60,
        log_path=paths.logs / "candidate-help.json",
        require_empty_stderr=True,
    )
    if "Usage:" not in help_result.stdout:
        raise PgsoError("candidate help output is incomplete")
    version_result = run_checked(
        (str(paths.candidate_binary), "--version"),
        cwd=paths.root,
        env=environment,
        timeout_s=60,
        log_path=paths.logs / "candidate-version.json",
        require_empty_stderr=True,
    )
    if not version_result.stdout.strip():
        raise PgsoError("candidate version output is empty")
    after = raw_profiles(paths.candidate_profiles, "candidate profile folder")
    reject_profile_outputs(before, after)

    return CandidateEvidence(
        artifact=artifact,
        sha256=read_sha256(paths.candidate_binary, "candidate executable"),
        metadata=metadata,
        version_output=version_result.stdout.strip(),
    )
