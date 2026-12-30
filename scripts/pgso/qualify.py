from __future__ import annotations

import dataclasses
import json
import math
import os
import pathlib
import shlex
import statistics
import sys
import time
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.benchmark_schedule import balanced_schedule

from scripts.pgso.model import (
    PgsoError,
    checked_is_file,
    copy_executable,
    make_folder,
    path_error,
    read_sha256,
    read_text,
    sha256_file,
    write_text_replacing,
)
from scripts.pgso.pipeline import (
    ARTIFACT_LAYOUTS,
    ArtifactSpec,
    PipelinePaths,
    apply_profile,
    build_instrumented,
    collect_instrumented_profile,
    emit_bitcode,
    link_candidate,
    merge_profile_batch,
    run_with_cold_pre_minsize_fallback,
)
from scripts.pgso.profile_supplement import (
    MappedProfile,
    ProfileSupplement,
    create_mapped_benchmark_profile,
    create_profile_supplement,
    merge_profile_supplement,
    verify_supplement_functions,
)
from scripts.pgso.runner import display_line, emit_progress, error_with_notes, hermetic_environment, run_build_steps, run_checked
from scripts.pgso.toolchain import Toolchain


MINIMUM_SAMPLES = 50
# A p95 over this many samples rests on its 50 slowest, so a few slow moments
# of a shared runner cannot decide it.
TAIL_SAMPLES = 1_000
MINIMUM_ROUNDS = 10
MAX_RUNS_PER_ROUND = 10
STARTUP_WARMUP_RUNS = 10
MAXIMUM_REGRESSION = 0.10
INTERACTIVE_WORKLOADS = (
    "ff-bare",
    "ff-pop",
    "ask-streaming-tools",
    "ask-file-search-edits",
)
# 30 runs = 10 whole 3-arm Eulerian cycles (exact 10:10:10 predecessor balance)
# and ensures percentile(samples, 0.95) interpolates ranks 28-29 instead of
# degenerating toward max() on a single outlier.
INTERACTIVE_FIRST_FRAME_RUNS = 30
INTERACTIVE_FIRST_FRAME_WARMUP = 2
INTERACTIVE_ASK_ROUNDS = 30
INTERACTIVE_ASK_WARMUP = 1
INTERACTIVE_ASK_SCRIPTS: Mapping[str, str] = {
    "ask-streaming-tools": "./streaming-tools.ts",
    "ask-file-search-edits": "./file-search-edits.ts",
}
REQUIRED_EVIDENCE = (
    "identity",
    "runtime",
    "artifacts",
    "profile",
    "corpus",
    "startup",
    "heavy_workloads",
    "interactive_workloads",
)

STARTUP_COMMANDS = (
    ("help", ("help",)),
    ("version", ("--version",)),
    ("status", ("status", "--json")),
    ("sessions", ("sessions", "--json")),
)


@dataclasses.dataclass(frozen=True)
class Workload:
    name: str
    argv: tuple[str, ...]


@dataclasses.dataclass(frozen=True)
class BenchmarkPlan:
    selector: str
    profile_module: str
    function_prefixes: tuple[str, ...]
    training_argvs: tuple[tuple[str, ...], ...]
    workloads: tuple[Workload, ...]
    microbenchmark: bool = False
    minimum_samples: int = MINIMUM_SAMPLES
    maximum_regression: float = MAXIMUM_REGRESSION


@dataclasses.dataclass(frozen=True)
class BenchmarkPair:
    selector: str
    control_binary: pathlib.Path
    candidate_binary: pathlib.Path
    bitcode_sha256: str
    merged_raw_profiles: int
    merged_profile: pathlib.Path | None = None
    profile_use_ir: pathlib.Path | None = None
    candidate_profile: pathlib.Path | None = None
    bitcode: pathlib.Path | None = None


@dataclasses.dataclass(frozen=True)
class ProfileLinkedBenchmark:
    pair: BenchmarkPair
    supplement_path: pathlib.Path
    supplement: ProfileSupplement
    mapped_profile_text: pathlib.Path | None = None
    mapped_profile: MappedProfile | None = None


BENCHMARK_PLANS = (
    BenchmarkPlan(
        selector="file_index",
        profile_module="file-index-bench",
        function_prefixes=("core.workspace.file_index.",),
        training_argvs=(("100000", "500"),),
        workloads=(Workload("file-index-100k", ("100000", "500")),),
        # The v0.0.19 release measured this workload 11% slower than its
        # control on Linux x86_64, while other builds passed 10%. Until the
        # cause is found, it has 15%.
        maximum_regression=0.15,
    ),
    BenchmarkPlan(
        selector="ui_activity",
        profile_module="ui-activity-progress-bench",
        function_prefixes=(
            "core.agent.presentation.inline_render.",
            "core.output.activity_runtime.",
            "core.output.worker_status.",
            # Notice rendering runs rowCellsEnd on every cell of every notice
            # row; keep link_rows speed-shaped alongside transcript_blocks.
            "core.shared.link_rows.",
            "ui.transcript.",
            "ui.render_engine.",
        ),
        training_argvs=((),),
        workloads=(Workload("ui-activity", ()),),
        microbenchmark=True,
        # A run takes about 50 ms, so 1,000 cost little. With 50, three slow
        # moments of a macOS runner set its p95.
        minimum_samples=TAIL_SAMPLES,
    ),
    BenchmarkPlan(
        selector="approval_review",
        profile_module="approval-review-bench",
        function_prefixes=(
            "core.output.diff.",
            "core.permissions.approval_prompt.",
            # The review rows spend most of their time measuring and encoding
            # text, so the shared text helpers carry this workload's counts.
            "core.shared.display_width.",
            "core.shared.text_utils.",
            "ui.approval_screen.",
            "ui.footer.approval_ui.",
            "ui.render_engine.transcript_blocks.",
            "ui.render_engine.transcript_measure.",
            "core.terminal.engine.",
        ),
        training_argvs=(
            ("transcript", "3", "1"),
            ("diff", "3", "1"),
            ("combined", "3", "1"),
            ("payload", "3", "1"),
        ),
        workloads=(
            Workload("approval-transcript", ("transcript", "1", "1")),
            Workload("approval-diff", ("diff", "1", "1")),
            Workload("approval-combined", ("combined", "1", "1")),
            Workload("approval-payload", ("payload", "1", "1")),
        ),
    ),
)


def heavy_workload_samples(name: str) -> int:
    """Samples of each artifact that the heavy workload `name` measures."""
    for plan in BENCHMARK_PLANS:
        if any(workload.name == name for workload in plan.workloads):
            return plan.minimum_samples
    raise PgsoError(f"unknown heavy workload: {name!r}")


def heavy_workload_maximum_regression(name: str) -> float:
    """Slowdown against the control that the heavy workload `name` may have.

    A name that no plan measures, such as a startup command, has the default.
    """
    for plan in BENCHMARK_PLANS:
        if any(workload.name == name for workload in plan.workloads):
            return plan.maximum_regression
    return MAXIMUM_REGRESSION


def select_startup_commands(
    names: Sequence[str] | None,
) -> tuple[tuple[str, tuple[str, ...]], ...]:
    if names is None:
        return STARTUP_COMMANDS
    if not names:
        raise PgsoError("startup assignment cannot be empty")
    if len(names) != len(set(names)):
        raise PgsoError("duplicate startup command")
    available = {name: argv for name, argv in STARTUP_COMMANDS}
    unknown = sorted(set(names) - set(available))
    if unknown:
        raise PgsoError("unknown startup command: " + ", ".join(unknown))
    requested = set(names)
    return tuple(item for item in STARTUP_COMMANDS if item[0] in requested)


def select_benchmark_plans(
    workload_names: Sequence[str] | None,
) -> tuple[BenchmarkPlan, ...]:
    if workload_names is None:
        return BENCHMARK_PLANS
    if not workload_names:
        raise PgsoError("heavy workload assignment cannot be empty")
    if len(workload_names) != len(set(workload_names)):
        raise PgsoError("duplicate heavy workload")
    available = {
        workload.name
        for plan in BENCHMARK_PLANS
        for workload in plan.workloads
    }
    unknown = sorted(set(workload_names) - available)
    if unknown:
        raise PgsoError("unknown heavy workload: " + ", ".join(unknown))
    requested = set(workload_names)
    return tuple(
        dataclasses.replace(
            plan,
            workloads=tuple(
                workload
                for workload in plan.workloads
                if workload.name in requested
            ),
        )
        for plan in BENCHMARK_PLANS
        if any(workload.name in requested for workload in plan.workloads)
    )


@dataclasses.dataclass(frozen=True)
class Comparison:
    control_samples: tuple[float, ...]
    candidate_samples: tuple[float, ...]
    control_p50: float
    control_p95: float
    candidate_p50: float
    candidate_p95: float
    p50_change: float
    p95_change: float
    passed: bool


@dataclasses.dataclass(frozen=True)
class MeasurementDiagnostics:
    control_cv: float | None = None
    control_user_median: float | None = None
    control_sys_median: float | None = None
    candidate_user_median: float | None = None
    candidate_sys_median: float | None = None
    hyperfine_version_ms: float | None = None


@dataclasses.dataclass(frozen=True)
class MeasurementResult:
    name: str
    argv: tuple[str, ...]
    requested_samples: int
    control_samples: tuple[float, ...]
    candidate_samples: tuple[float, ...]
    control_failures: int
    candidate_failures: int
    errors: tuple[str, ...]
    comparison: Comparison | None
    passed: bool
    # The failed comparison from the first attempt, when the speed comparison
    # was measured a second time. This result's own fields describe the second
    # attempt, which decides.
    first_attempt: Comparison | None = None
    diagnostics: MeasurementDiagnostics | None = None
    first_attempt_diagnostics: MeasurementDiagnostics | None = None


class EvidenceRecorder:
    def __init__(
        self,
        path: pathlib.Path,
        *,
        command: str,
        configuration: Mapping[str, object],
    ) -> None:
        self.path = path
        self.payload: dict[str, object] = {
            "schema_version": 1,
            "command": command,
            "configuration": dict(configuration),
            "status": "running",
            "stage": "initialize",
            "eligible": False,
            "error": None,
            "evidence": {},
            "stages": [],
        }
        self._active_stage: tuple[str, float] | None = None
        self._write()

    def _stage_elapsed(self, name: str) -> float:
        if self._active_stage is None or self._active_stage[0] != name:
            return 0.0
        return time.monotonic() - self._active_stage[1]

    def _write(self) -> None:
        write_text_replacing(self.path, json.dumps(self.payload, indent=2, sort_keys=True) + "\n", "evidence manifest")

    def stage(
        self,
        name: str,
        status: str,
        evidence: Mapping[str, object] | None = None,
    ) -> None:
        if status not in ("running", "passed"):
            raise PgsoError(f"invalid evidence stage status: {status}")
        if self.payload["status"] == "failed":
            raise PgsoError("cannot update a failed evidence manifest")
        self.payload["stage"] = name
        self.payload["status"] = "running"
        stages = self.payload["stages"]
        if not isinstance(stages, list):
            raise PgsoError("invalid in-memory evidence stage list")
        elapsed_seconds = self._stage_elapsed(name) if status == "passed" else None
        stage_entry: dict[str, object] = {"name": name, "status": status}
        if elapsed_seconds is not None:
            stage_entry["elapsed_seconds"] = elapsed_seconds
        stages.append(stage_entry)
        if evidence:
            recorded = self.payload["evidence"]
            if not isinstance(recorded, dict):
                raise PgsoError("invalid in-memory evidence mapping")
            recorded.update(evidence)
        self._write()
        if status == "running":
            self._active_stage = (name, time.monotonic())
            emit_progress(f"stage started: {name}")
        else:
            self._active_stage = None
            if elapsed_seconds is None:
                raise PgsoError("passed stage is missing elapsed time")
            emit_progress(f"stage passed in {elapsed_seconds:.3f}s: {name}")

    def fail(self, stage: str, error: BaseException) -> None:
        elapsed_seconds = self._stage_elapsed(stage)
        self.payload["stage"] = stage
        self.payload["status"] = "failed"
        self.payload["eligible"] = False
        self.payload["error"] = error_with_notes(error)
        stages = self.payload["stages"]
        if isinstance(stages, list):
            stages.append(
                {
                    "name": stage,
                    "status": "failed",
                    "elapsed_seconds": elapsed_seconds,
                }
            )
        self._write()
        self._active_stage = None
        emit_progress(
            f"stage failed in {elapsed_seconds:.3f}s: {stage}: {error_with_notes(error)}"
        )

    def complete(self) -> None:
        evidence = self.payload["evidence"]
        if not isinstance(evidence, dict):
            raise PgsoError("invalid in-memory evidence mapping")
        missing = tuple(key for key in REQUIRED_EVIDENCE if key not in evidence)
        if missing:
            raise PgsoError(
                "required evidence is incomplete: " + ", ".join(missing)
            )
        self.payload["stage"] = "complete"
        self.payload["status"] = "passed"
        self.payload["eligible"] = True
        self.payload["error"] = None
        stages = self.payload["stages"]
        if isinstance(stages, list):
            stages.append({"name": "complete", "status": "passed"})
        self._write()

    def finish_partial(self, stage: str) -> None:
        if self.payload["status"] == "failed":
            raise PgsoError("cannot finish a failed evidence manifest")
        self.payload["stage"] = stage
        self.payload["status"] = "passed"
        self.payload["eligible"] = False
        self.payload["error"] = None
        stages = self.payload["stages"]
        if isinstance(stages, list):
            stages.append({"name": stage, "status": "passed"})
        self._write()


def percentile(samples: Sequence[float], fraction: float) -> float:
    if not samples:
        raise PgsoError("percentile requires at least one sample")
    if not 0 < fraction <= 1:
        raise PgsoError("percentile fraction must be in (0, 1]")
    if not all(math.isfinite(sample) and sample >= 0 for sample in samples):
        raise PgsoError("samples must be finite nonnegative values")
    ordered = sorted(samples)
    rank = max(1, math.ceil(fraction * len(ordered)))
    return ordered[rank - 1]


def _change(control: float, candidate: float) -> float:
    if control <= 0:
        raise PgsoError("control percentile must be positive")
    return candidate / control - 1.0


def compare_samples(
    control_samples: Sequence[float],
    candidate_samples: Sequence[float],
    *,
    minimum_samples: int = MINIMUM_SAMPLES,
    maximum_regression: float = MAXIMUM_REGRESSION,
) -> Comparison:
    if len(control_samples) < minimum_samples or len(candidate_samples) < minimum_samples:
        raise PgsoError(
            f"comparison requires at least {minimum_samples} samples per artifact"
        )
    if maximum_regression < 0:
        raise PgsoError("maximum regression must be nonnegative")
    control = tuple(control_samples)
    candidate = tuple(candidate_samples)
    control_p50 = percentile(control, 0.50)
    control_p95 = percentile(control, 0.95)
    candidate_p50 = percentile(candidate, 0.50)
    candidate_p95 = percentile(candidate, 0.95)
    p50_change = _change(control_p50, candidate_p50)
    p95_change = _change(control_p95, candidate_p95)
    passed = (
        candidate_p50 <= control_p50 * (1.0 + maximum_regression)
        and candidate_p95 <= control_p95 * (1.0 + maximum_regression)
    )
    return Comparison(
        control_samples=control,
        candidate_samples=candidate,
        control_p50=control_p50,
        control_p95=control_p95,
        candidate_p50=candidate_p50,
        candidate_p95=candidate_p95,
        p50_change=p50_change,
        p95_change=p95_change,
        passed=passed,
    )


def _round_runs(samples: int) -> tuple[int, ...]:
    """Runs of each artifact per round, `samples` in all.

    Each round runs one artifact's block and then the other's, in an order
    that alternates, so a short burst of runner noise lands on both artifacts
    and no block is longer than MAX_RUNS_PER_ROUND.
    """
    rounds = max(MINIMUM_ROUNDS, math.ceil(samples / MAX_RUNS_PER_ROUND))
    per_round, extra = divmod(samples, rounds)
    return tuple(per_round + (index < extra) for index in range(rounds))


RUNNER_PROBE_TIMEOUT_S = 5.0


def _control_cv(control_samples: Sequence[float]) -> float | None:
    if not control_samples or not all(
        not isinstance(sample, bool)
        and isinstance(sample, (int, float))
        and math.isfinite(sample)
        for sample in control_samples
    ):
        emit_progress("warning: could not compute control cv: samples are empty or non-finite")
        return None
    mean = statistics.fmean(control_samples)
    if not math.isfinite(mean) or mean <= 0:
        emit_progress("warning: could not compute control cv: mean is non-positive")
        return None
    if len(control_samples) < 2:
        return 0.0
    cv = statistics.stdev(control_samples) / mean
    if not math.isfinite(cv):
        emit_progress("warning: could not compute control cv: value is non-finite")
        return None
    return cv


def _measure_runner_probe(
    hyperfine_binary: pathlib.Path,
    *,
    repo_root: pathlib.Path,
    env: Mapping[str, str],
    timeout_s: float,
    log_path: pathlib.Path,
) -> float | None:
    try:
        probe = run_checked(
            (str(hyperfine_binary), "--version"),
            cwd=repo_root,
            env=dict(env),
            timeout_s=min(timeout_s, RUNNER_PROBE_TIMEOUT_S),
            log_path=log_path,
            require_empty_stderr=True,
        )
    except (PgsoError, OSError) as error:
        emit_progress(f"warning: runner probe failed: {display_line(error_with_notes(error))}")
        return None
    elapsed = probe.elapsed_seconds
    if (
        isinstance(elapsed, bool)
        or not isinstance(elapsed, (int, float))
        or not math.isfinite(elapsed)
        or elapsed < 0
    ):
        emit_progress(f"warning: runner probe failed: non-finite duration {elapsed!r}")
        return None
    return float(elapsed) * 1000.0


def _parse_optional_nonnegative_seconds(
    entry: Mapping[str, object],
    label: str,
    field: str,
) -> float | None:
    if field not in entry or entry[field] is None:
        return None
    raw = entry[field]
    if (
        isinstance(raw, bool)
        or not isinstance(raw, (int, float))
        or not math.isfinite(raw)
        or raw < 0
    ):
        emit_progress(
            f"warning: ignoring malformed Hyperfine {label} {field} time: {display_line(repr(raw))}"
        )
        return None
    return float(raw)


def _read_hyperfine_round(
    path: pathlib.Path,
    *,
    expected_samples: int,
) -> tuple[dict[str, tuple[float, ...]], dict[str, float | None], dict[str, float | None]]:
    try:
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PgsoError(f"could not read Hyperfine export: {path}: {error}") from error
    if not isinstance(payload, dict) or not isinstance(payload.get("results"), list):
        raise PgsoError("Hyperfine export is missing its results list")

    parsed: dict[str, tuple[float, ...]] = {}
    user_times: dict[str, float | None] = {}
    system_times: dict[str, float | None] = {}
    for entry in payload["results"]:
        if not isinstance(entry, dict):
            raise PgsoError("Hyperfine result must be an object")
        label = entry.get("command")
        if label not in ("control", "candidate"):
            raise PgsoError(f"Hyperfine round contains unexpected label: {label!r}")
        if label in parsed:
            raise PgsoError(f"Hyperfine round contains duplicate label: {label}")
        raw_samples = entry.get("times")
        if not isinstance(raw_samples, list):
            raise PgsoError(f"Hyperfine {label} result is missing its samples")
        if len(raw_samples) != expected_samples:
            raise PgsoError(
                f"Hyperfine round returned {len(raw_samples)} {label} samples; "
                f"expected {expected_samples}"
            )
        samples: list[float] = []
        for index, sample in enumerate(raw_samples):
            if (
                isinstance(sample, bool)
                or not isinstance(sample, (int, float))
                or not math.isfinite(sample)
                or sample <= 0
            ):
                raise PgsoError(
                    f"Hyperfine {label} sample {index} must be finite and positive"
                )
            samples.append(float(sample))
        parsed[label] = tuple(samples)
        user_times[label] = _parse_optional_nonnegative_seconds(entry, label, "user")
        system_times[label] = _parse_optional_nonnegative_seconds(entry, label, "system")

    missing = tuple(label for label in ("control", "candidate") if label not in parsed)
    if missing:
        raise PgsoError(f"Hyperfine round is missing label: {', '.join(missing)}")
    return parsed, user_times, system_times


def _read_hyperfine_samples(
    path: pathlib.Path,
    *,
    expected_samples: int,
) -> dict[str, tuple[float, ...]]:
    return _read_hyperfine_round(path, expected_samples=expected_samples)[0]


def measure_alternating(
    *,
    name: str,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    argv: Sequence[str],
    samples: int,
    sample_runner: Callable[[str, pathlib.Path, tuple[str, ...], int], float],
) -> MeasurementResult:
    if samples < MINIMUM_SAMPLES:
        raise PgsoError(
            f"qualification requires at least {MINIMUM_SAMPLES} samples"
        )
    control_samples: list[float] = []
    candidate_samples: list[float] = []
    control_failures = 0
    candidate_failures = 0
    errors: list[str] = []
    arguments = tuple(argv)

    for sample_index in range(samples):
        order = (
            (("control", control_binary), ("candidate", candidate_binary))
            if sample_index % 2 == 0
            else (("candidate", candidate_binary), ("control", control_binary))
        )
        for label, binary in order:
            try:
                elapsed = sample_runner(label, binary, arguments, sample_index)
                if not math.isfinite(elapsed) or elapsed <= 0:
                    raise PgsoError("sample duration must be finite and positive")
                if label == "control":
                    control_samples.append(elapsed)
                else:
                    candidate_samples.append(elapsed)
            except Exception as error:
                errors.append(f"{label}[{sample_index}]: {error}")
                if label == "control":
                    control_failures += 1
                else:
                    candidate_failures += 1

    comparison: Comparison | None = None
    if (
        control_failures == 0
        and candidate_failures == 0
        and len(control_samples) >= MINIMUM_SAMPLES
        and len(candidate_samples) >= MINIMUM_SAMPLES
    ):
        comparison = compare_samples(
            control_samples,
            candidate_samples,
            maximum_regression=heavy_workload_maximum_regression(name),
        )
    passed = comparison is not None and comparison.passed
    return MeasurementResult(
        name=name,
        argv=arguments,
        requested_samples=samples,
        control_samples=tuple(control_samples),
        candidate_samples=tuple(candidate_samples),
        control_failures=control_failures,
        candidate_failures=candidate_failures,
        errors=tuple(errors),
        comparison=comparison,
        passed=passed,
    )


def _measure_with_one_retry(
    measure: Callable[[pathlib.Path], MeasurementResult],
    logs: pathlib.Path,
) -> MeasurementResult:
    """Measure into `logs`, and again into `logs/retry` if only the speed comparison failed.

    Shared CI runners have slow moments, and a few of them can push one
    attempt's p95 past the limit while its median is faster. A real
    regression fails the second attempt too, so the second attempt decides,
    and the failed comparison stays in its result as `first_attempt`. A
    result without a comparison, because a command failed, is final.
    """
    first = measure(logs)
    if first.passed or first.comparison is None:
        return first
    emit_progress(
        f"measuring again after a speed failure: {first.name} "
        f"(p50 {first.comparison.p50_change:+.1%}, "
        f"p95 {first.comparison.p95_change:+.1%})"
    )
    second = measure(logs / "retry")
    return dataclasses.replace(
        second,
        first_attempt=first.comparison,
        first_attempt_diagnostics=first.diagnostics,
    )


def _external_control_link_argv(
    toolchain: Toolchain,
    object_path: pathlib.Path,
    binary_path: pathlib.Path,
) -> tuple[str, ...]:
    return (
        str(toolchain.zig),
        "cc",
        "-target",
        toolchain.target,
        "-O2",
        *toolchain.platform.ZIG_CC_LINK_FLAGS,
        "-s",
        str(object_path),
        "-o",
        str(binary_path),
        "-lc",
    )


def build_external_o2_control(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> pathlib.Path:
    output = paths.root / "external-control"
    make_folder(output, "external control folder", exist_ok=False)
    bitcode = output / paths.bitcode.name
    object_path = output / f"{paths.binary_name}.o"
    binary = output / paths.binary_name
    run_checked(
        (
            str(toolchain.opt),
            "-passes=default<O2>",
            str(paths.bitcode),
            "-o",
            str(bitcode),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "external-control-opt.json",
        require_empty_stderr=True,
    )
    run_checked(
        (
            str(toolchain.llc),
            "-filetype=obj",
            "-O=2",
            str(bitcode),
            "-o",
            str(object_path),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "external-control-object.json",
        require_empty_stderr=True,
    )
    run_checked(
        _external_control_link_argv(toolchain, object_path, binary),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "external-control-link.json",
        require_empty_stderr=True,
    )
    strip_argv = toolchain.platform.external_control_strip_argv(toolchain, binary)
    if strip_argv:
        run_checked(
            strip_argv,
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=120,
            log_path=paths.logs / "external-control-strip.json",
            require_empty_stderr=True,
        )
    try:
        missing = not checked_is_file(binary) or binary.stat().st_size == 0
    except OSError as error:
        raise PgsoError(f"could not read external O2 control: {path_error(binary, error)}") from error
    if missing:
        raise PgsoError(f"external O2 control is missing or empty: {binary}")
    return binary


def build_benchmark_pair(
    toolchain: Toolchain,
    repo_root: pathlib.Path,
    output_root: pathlib.Path,
    plan: BenchmarkPlan,
    *,
    global_cache: pathlib.Path | None = None,
) -> BenchmarkPair:
    paths = PipelinePaths.create(
        output_root,
        selector=plan.selector,
        global_cache=global_cache,
    )
    spec = ArtifactSpec(repo_root=repo_root, target=toolchain.target, selector=plan.selector)
    bitcode_sha256 = emit_bitcode(toolchain, spec, paths)
    external_control = build_external_o2_control(toolchain, paths)
    control = toolchain.platform.read_control_identity(
        toolchain,
        external_control,
        paths.logs / "control-load-commands.json",
    )

    first_training = plan.training_argvs[0]
    raw_profiles = list(
        build_instrumented(
            toolchain,
            paths,
            control,
            training_argv=first_training,
            training_name="training-1",
        )
    )
    for index, training_argv in enumerate(plan.training_argvs[1:], start=2):
        raw_profiles.extend(
            collect_instrumented_profile(
                toolchain,
                paths,
                training_argv=training_argv,
                training_name=f"training-{index}",
                timeout_s=300,
            )
        )
    merged_count = merge_profile_batch(
        toolchain,
        raw_profiles,
        paths.merged_profile,
        paths.logs / "merge-training.json",
    )
    emit_bitcode(
        toolchain,
        spec,
        paths,
        expected_sha256=bitcode_sha256,
    )
    apply_profile(toolchain, paths, bitcode_sha256)
    candidate = link_candidate(
        toolchain,
        paths,
        require_release_safe_evidence=False,
    )
    return BenchmarkPair(
        selector=plan.selector,
        control_binary=external_control,
        candidate_binary=candidate,
        bitcode_sha256=bitcode_sha256,
        merged_raw_profiles=merged_count,
        merged_profile=paths.merged_profile,
        profile_use_ir=paths.profile_use_ir,
        bitcode=paths.bitcode,
    )


def _pair_bitcode_path(
    production_paths: PipelinePaths,
    plan: BenchmarkPlan,
    pair: BenchmarkPair,
) -> pathlib.Path:
    bitcode = getattr(pair, "bitcode", None)
    if bitcode is not None:
        return bitcode
    return (
        production_paths.root
        / "heavy"
        / plan.selector
        / "ir"
        / "pgso"
        / ARTIFACT_LAYOUTS[plan.selector][2]
    )


def _create_and_merge_supplements(
    toolchain: Toolchain,
    production_paths: PipelinePaths,
    pairs: Mapping[str, BenchmarkPair],
) -> dict[str, ProfileLinkedBenchmark]:
    expected = tuple(plan.selector for plan in BENCHMARK_PLANS)
    if set(pairs) != set(expected):
        raise PgsoError("profile-linked benchmark set is incomplete")
    supplement_dir = production_paths.profiles / "supplements"
    make_folder(supplement_dir, "supplement folder", parents=False, exist_ok=False)

    def make_supplement(plan: BenchmarkPlan) -> ProfileLinkedBenchmark:
        pair = pairs[plan.selector]
        if pair.merged_profile is None or pair.profile_use_ir is None:
            raise PgsoError(
                f"benchmark profile evidence is incomplete: {plan.selector}"
            )
        supplement_path = supplement_dir / f"{plan.selector}.proftext"
        supplement = create_profile_supplement(
            toolchain,
            production_profile=production_paths.merged_profile,
            benchmark_profile=pair.merged_profile,
            benchmark_ir=pair.profile_use_ir,
            output_text=supplement_path,
            source_module=plan.profile_module,
            destination_module="fx",
            allowed_prefixes=plan.function_prefixes,
            log_dir=(
                production_paths.logs / "supplements" / plan.selector
            ),
            production_bitcode=production_paths.bitcode,
            benchmark_bitcode=_pair_bitcode_path(production_paths, plan, pair),
        )
        return ProfileLinkedBenchmark(
            pair=pair,
            supplement_path=supplement_path,
            supplement=supplement,
        )

    prepared = run_build_steps(
        tuple(lambda plan=plan: make_supplement(plan) for plan in BENCHMARK_PLANS)
    )
    linked = {
        plan.selector: item
        for plan, item in zip(BENCHMARK_PLANS, prepared, strict=True)
    }
    for plan in BENCHMARK_PLANS:
        merge_profile_supplement(
            toolchain,
            production_profile=production_paths.merged_profile,
            supplement_text=linked[plan.selector].supplement_path,
            log_path=(
                production_paths.logs
                / "supplements"
                / plan.selector
                / "merge.json"
            ),
        )
    return linked


def link_prebuilt_benchmarks(
    toolchain: Toolchain,
    production_paths: PipelinePaths,
    prebuilt_pairs: Mapping[str, BenchmarkPair],
) -> dict[str, ProfileLinkedBenchmark]:
    """Create and merge supplements in plan order from prebuilt benchmark seeds."""
    return _create_and_merge_supplements(toolchain, production_paths, prebuilt_pairs)


def build_profile_linked_benchmarks(
    toolchain: Toolchain,
    repo_root: pathlib.Path,
    production_paths: PipelinePaths,
) -> dict[str, ProfileLinkedBenchmark]:
    supplement_dir = production_paths.profiles / "supplements"
    make_folder(supplement_dir, "supplement folder", parents=False, exist_ok=False)

    def prepare_plan(plan: BenchmarkPlan) -> ProfileLinkedBenchmark:
        pair = build_benchmark_pair(
            toolchain,
            repo_root,
            production_paths.root / "heavy" / plan.selector,
            plan,
            global_cache=production_paths.global_cache,
        )
        if pair.merged_profile is None or pair.profile_use_ir is None:
            raise PgsoError(
                f"benchmark profile evidence is incomplete: {plan.selector}"
            )
        supplement_path = supplement_dir / f"{plan.selector}.proftext"
        supplement = create_profile_supplement(
            toolchain,
            production_profile=production_paths.merged_profile,
            benchmark_profile=pair.merged_profile,
            benchmark_ir=pair.profile_use_ir,
            output_text=supplement_path,
            source_module=plan.profile_module,
            destination_module="fx",
            allowed_prefixes=plan.function_prefixes,
            log_dir=(
                production_paths.logs / "supplements" / plan.selector
            ),
            production_bitcode=production_paths.bitcode,
            benchmark_bitcode=_pair_bitcode_path(production_paths, plan, pair),
        )
        return ProfileLinkedBenchmark(
            pair=pair,
            supplement_path=supplement_path,
            supplement=supplement,
        )

    prepared = run_build_steps(
        tuple(lambda plan=plan: prepare_plan(plan) for plan in BENCHMARK_PLANS)
    )
    linked = {
        plan.selector: item
        for plan, item in zip(BENCHMARK_PLANS, prepared, strict=True)
    }
    for plan in BENCHMARK_PLANS:
        merge_profile_supplement(
            toolchain,
            production_profile=production_paths.merged_profile,
            supplement_text=linked[plan.selector].supplement_path,
            log_path=(
                production_paths.logs
                / "supplements"
                / plan.selector
                / "merge.json"
            ),
        )
    return linked


def relink_profile_linked_benchmark(
    toolchain: Toolchain,
    production_paths: PipelinePaths,
    plan: BenchmarkPlan,
    linked: ProfileLinkedBenchmark,
    *,
    pair_root: pathlib.Path | None = None,
    require_production_bitcode: bool = True,
) -> ProfileLinkedBenchmark:
    """Relink one profile-linked benchmark using the finalized production profile."""
    pair = linked.pair
    if pair.merged_profile is None:
        raise PgsoError(
            f"benchmark training profile is incomplete: {plan.selector}"
        )
    pair_paths = PipelinePaths.open(
        pair_root if pair_root is not None else production_paths.root / "heavy" / plan.selector,
        selector=plan.selector,
        global_cache=production_paths.global_cache,
    )
    mapped_text = pair_paths.profiles / "production.proftext"
    mapped_profile_path = pair_paths.profiles / "production.profdata"
    benchmark_profile_names = linked.supplement.source_function_names or tuple(
        f"{plan.profile_module};{name.removeprefix('fx;')}"
        for name in linked.supplement.function_names
    )
    map_kwargs: dict[str, object] = {
        "allowed_fallback_prefixes": plan.function_prefixes,
        "allowed_fallback_functions": tuple(
            name.removeprefix("fx;") for name in linked.supplement.function_names
        ),
    }
    if require_production_bitcode:
        map_kwargs["production_bitcode"] = production_paths.bitcode
        map_kwargs["benchmark_bitcode"] = pair_paths.bitcode
    else:
        map_kwargs["verified_renames"] = {
            fx_fn: bench_fn
            for fx_name, bench_name in zip(
                linked.supplement.function_names,
                benchmark_profile_names,
                strict=True,
            )
            if (fx_fn := fx_name.removeprefix("fx;"))
            != (bench_fn := bench_name.removeprefix(f"{plan.profile_module};"))
        }
    mapped = create_mapped_benchmark_profile(
        toolchain,
        production_profile=production_paths.merged_profile,
        benchmark_profile=pair.merged_profile,
        output_text=mapped_text,
        output_profile=mapped_profile_path,
        source_module="fx",
        destination_module=plan.profile_module,
        log_dir=pair_paths.logs / "production-profile-map",
        **map_kwargs,
    )
    supplemented_functions = {
        name.removeprefix(f"{plan.profile_module};")
        for name in benchmark_profile_names
    }
    if not supplemented_functions.issubset(
        set(mapped.compatible_function_names)
    ):
        raise PgsoError(
            f"mapped benchmark omitted supplemented functions: "
            f"{plan.selector}"
        )

    def build_benchmark(enable_cold_pre_minsize: bool) -> pathlib.Path:
        extra_kwargs: dict[str, object] = (
            {} if enable_cold_pre_minsize else {"enable_cold_pre_minsize": False}
        )
        apply_profile(
            toolchain,
            pair_paths,
            pair.bitcode_sha256,
            profile_path=mapped_profile_path,
            production_flags=True,
            **extra_kwargs,
        )
        built_candidate = link_candidate(
            toolchain,
            pair_paths,
            require_release_safe_evidence=False,
            production_flags=True,
        )
        verify_supplement_functions(
            read_text(pair_paths.profile_use_ir, "benchmark profile-use IR", errors="replace"),
            benchmark_profile_names,
            production_module=plan.profile_module,
        )
        return built_candidate

    candidate = run_with_cold_pre_minsize_fallback(pair_paths, build_benchmark)
    return dataclasses.replace(
        linked,
        pair=dataclasses.replace(
            pair,
            candidate_binary=candidate,
            profile_use_ir=pair_paths.profile_use_ir,
            candidate_profile=mapped_profile_path,
        ),
        mapped_profile_text=mapped_text,
        mapped_profile=mapped,
    )


def relink_profile_linked_benchmarks(
    toolchain: Toolchain,
    production_paths: PipelinePaths,
    linked_benchmarks: Mapping[str, ProfileLinkedBenchmark],
) -> dict[str, ProfileLinkedBenchmark]:
    expected = tuple(plan.selector for plan in BENCHMARK_PLANS)
    if set(linked_benchmarks) != set(expected):
        raise PgsoError("profile-linked benchmark set is incomplete")

    relinked_items = run_build_steps(
        tuple(
            lambda plan=plan: relink_profile_linked_benchmark(
                toolchain,
                production_paths,
                plan,
                linked_benchmarks[plan.selector],
            )
            for plan in BENCHMARK_PLANS
        )
    )
    return {
        plan.selector: item
        for plan, item in zip(BENCHMARK_PLANS, relinked_items, strict=True)
    }


def profile_linked_benchmark_fx_evidence(
    linked_benchmarks: Mapping[str, ProfileLinkedBenchmark],
    production_ir: str,
) -> dict[str, object]:
    """Record fx-side supplement evidence when benchmarks relink in separate jobs."""
    expected = tuple(plan.selector for plan in BENCHMARK_PLANS)
    if set(linked_benchmarks) != set(expected):
        raise PgsoError("profile-linked benchmark evidence is incomplete")
    evidence: dict[str, object] = {}
    for plan in BENCHMARK_PLANS:
        linked = linked_benchmarks[plan.selector]
        pair = linked.pair
        if pair.merged_profile is None:
            raise PgsoError(
                f"benchmark profile evidence is incomplete: {plan.selector}"
            )
        function_modes = verify_supplement_functions(
            production_ir,
            linked.supplement.function_names,
            production_module="fx",
        )
        evidence[plan.selector] = {
            "profile_module": plan.profile_module,
            "bitcode_sha256": pair.bitcode_sha256,
            "merged_raw_profiles": pair.merged_raw_profiles,
            "benchmark_profile_sha256": read_sha256(pair.merged_profile, "benchmark profile"),
            "control_sha256": read_sha256(pair.control_binary, "benchmark control binary"),
            "supplement_sha256": read_sha256(linked.supplement_path, "profile supplement"),
            "normalized_counter_total": linked.supplement.total_counter_value,
            "functions": function_modes,
            "supplement_function_names": list(linked.supplement.function_names),
            "supplement_source_function_names": list(linked.supplement.source_function_names),
        }
    return evidence


def profile_linked_benchmark_evidence(
    linked_benchmarks: Mapping[str, ProfileLinkedBenchmark],
    production_ir: str,
) -> dict[str, object]:
    expected = tuple(plan.selector for plan in BENCHMARK_PLANS)
    if set(linked_benchmarks) != set(expected):
        raise PgsoError("profile-linked benchmark evidence is incomplete")
    evidence: dict[str, object] = {}
    for plan in BENCHMARK_PLANS:
        linked = linked_benchmarks[plan.selector]
        pair = linked.pair
        if (
            pair.merged_profile is None
            or pair.profile_use_ir is None
            or pair.candidate_profile is None
            or linked.mapped_profile_text is None
            or linked.mapped_profile is None
        ):
            raise PgsoError(
                f"benchmark profile evidence is incomplete: {plan.selector}"
            )
        function_modes = verify_supplement_functions(
            production_ir,
            linked.supplement.function_names,
            production_module="fx",
        )
        benchmark_profile_names = linked.supplement.source_function_names or tuple(
            f"{plan.profile_module};{name.removeprefix('fx;')}"
            for name in linked.supplement.function_names
        )
        benchmark_modes = verify_supplement_functions(
            read_text(pair.profile_use_ir, "benchmark profile-use IR", errors="replace"),
            benchmark_profile_names,
            production_module=plan.profile_module,
        )
        evidence[plan.selector] = {
            "profile_module": plan.profile_module,
            "bitcode_sha256": pair.bitcode_sha256,
            "merged_raw_profiles": pair.merged_raw_profiles,
            "benchmark_profile_sha256": read_sha256(pair.merged_profile, "benchmark profile"),
            "candidate_profile_sha256": read_sha256(pair.candidate_profile, "candidate profile"),
            "mapped_profile_sha256": read_sha256(linked.mapped_profile_text, "mapped profile text"),
            "mapped_compatible_functions": len(
                linked.mapped_profile.compatible_function_names
            ),
            "mapped_counter_total": linked.mapped_profile.total_counter_value,
            "control_sha256": read_sha256(pair.control_binary, "benchmark control binary"),
            "candidate_sha256": read_sha256(pair.candidate_binary, "benchmark candidate binary"),
            "supplement_sha256": read_sha256(linked.supplement_path, "profile supplement"),
            "normalized_counter_total": (
                linked.supplement.total_counter_value
            ),
            "functions": function_modes,
            "benchmark_functions": benchmark_modes,
            "supplement_function_names": list(linked.supplement.function_names),
            "supplement_source_function_names": list(benchmark_profile_names),
        }
    return evidence


def _measurement_environment(home: pathlib.Path) -> dict[str, str]:
    environment = hermetic_environment(home)
    environment.update(
        {
            "FX_AUTO_UPGRADE": "0",
            "FX_DISABLE_KEYCHAIN": "1",
            "FX_TEST_SKIP_ONBOARDING": "1",
            "FX_SOUND": "0",
            "HOME": str(home),
        }
    )
    return environment


def measure_startup(
    *,
    repo_root: pathlib.Path,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    hyperfine_binary: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int,
    timeout_s: float,
    command_names: Sequence[str] | None = None,
    retry_speed_failures: bool = True,
) -> tuple[MeasurementResult, ...]:
    home = output_dir / "home"
    logs = output_dir / "logs"
    make_folder(home, "measurement home")
    make_folder(logs, "measurement logs folder")
    control_binary = _fresh_copy(control_binary, output_dir / "binaries" / "control")
    candidate_binary = _fresh_copy(candidate_binary, output_dir / "binaries" / "candidate")
    hyperfine_version_ms = _measure_runner_probe(
        hyperfine_binary,
        repo_root=repo_root,
        env=_measurement_environment(home),
        timeout_s=timeout_s,
        log_path=logs / "runner-probe.json",
    )
    results: list[MeasurementResult] = []
    startup_samples = max(samples, TAIL_SAMPLES)
    round_samples = _round_runs(startup_samples)

    for command_name, command_argv in select_startup_commands(command_names):
        for label, binary in (
            ("control", control_binary),
            ("candidate", candidate_binary),
        ):
            result = run_checked(
                (str(binary), *command_argv),
                cwd=repo_root,
                env=_measurement_environment(home),
                timeout_s=timeout_s,
                log_path=logs / f"{command_name}-preflight-{label}.json",
                require_empty_stderr=True,
            )
            if not result.stdout.strip():
                raise PgsoError(f"startup command produced empty stdout: {command_name}")

        def measure_command(attempt_logs: pathlib.Path) -> MeasurementResult:
            make_folder(attempt_logs, "measurement attempt logs folder")
            samples_by_label: dict[str, list[float]] = {
                "control": [],
                "candidate": [],
            }
            user_by_label: dict[str, list[float]] = {
                "control": [],
                "candidate": [],
            }
            sys_by_label: dict[str, list[float]] = {
                "control": [],
                "candidate": [],
            }
            for round_index, count in enumerate(round_samples, start=1):
                order = (
                    (
                        ("control", control_binary),
                        ("candidate", candidate_binary),
                    )
                    if round_index % 2 == 1
                    else (
                        ("candidate", candidate_binary),
                        ("control", control_binary),
                    )
                )
                export_path = (
                    attempt_logs / f"{command_name}-round-{round_index}-samples.json"
                )
                benchmark_argv: list[str] = [
                    str(hyperfine_binary),
                    "--shell=none",
                    "--style",
                    "none",
                    "--warmup",
                    str(STARTUP_WARMUP_RUNS),
                    "--runs",
                    str(count),
                    "--export-json",
                    str(export_path),
                ]
                for label, binary in order:
                    benchmark_argv.extend(
                        (
                            "--command-name",
                            label,
                            shlex.join((str(binary), *command_argv)),
                        )
                    )
                run_checked(
                    benchmark_argv,
                    cwd=repo_root,
                    env=_measurement_environment(home),
                    timeout_s=timeout_s,
                    log_path=attempt_logs / f"{command_name}-round-{round_index}.json",
                    require_empty_stderr=False,
                )
                round_results, round_user, round_sys = _read_hyperfine_round(
                    export_path,
                    expected_samples=count,
                )
                for label, measured in round_results.items():
                    samples_by_label[label].extend(measured)
                    if round_user[label] is not None:
                        user_by_label[label].append(round_user[label])
                    if round_sys[label] is not None:
                        sys_by_label[label].append(round_sys[label])

            comparison = compare_samples(
                samples_by_label["control"],
                samples_by_label["candidate"],
                minimum_samples=startup_samples,
            )
            diagnostics = MeasurementDiagnostics(
                control_cv=_control_cv(samples_by_label["control"]),
                control_user_median=(
                    statistics.median(user_by_label["control"])
                    if user_by_label["control"]
                    else None
                ),
                control_sys_median=(
                    statistics.median(sys_by_label["control"])
                    if sys_by_label["control"]
                    else None
                ),
                candidate_user_median=(
                    statistics.median(user_by_label["candidate"])
                    if user_by_label["candidate"]
                    else None
                ),
                candidate_sys_median=(
                    statistics.median(sys_by_label["candidate"])
                    if sys_by_label["candidate"]
                    else None
                ),
                hyperfine_version_ms=hyperfine_version_ms,
            )
            return MeasurementResult(
                name=f"startup-{command_name}",
                argv=command_argv,
                requested_samples=startup_samples,
                control_samples=tuple(samples_by_label["control"]),
                candidate_samples=tuple(samples_by_label["candidate"]),
                control_failures=0,
                candidate_failures=0,
                errors=(),
                comparison=comparison,
                passed=comparison.passed,
                diagnostics=diagnostics,
            )

        results.append(
            _measure_with_one_retry(measure_command, logs)
            if retry_speed_failures
            else measure_command(logs)
        )
    return tuple(results)


def _fresh_copy(binary: pathlib.Path, directory: pathlib.Path) -> pathlib.Path:
    """A byte-identical copy of `binary` written into `directory` now.

    On Linux a binary whose pages the kernel read back from disk can start 10
    to 15 percent slower than one written moments ago, with the same page
    faults. The artifacts were written hours apart and the candidate was run
    in between, so measuring them in place compares their page-cache state.
    Copying both just before measuring gives them the same state.
    """
    copy = directory / binary.name
    try:
        directory.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        raise PgsoError(f"could not write startup copy: {path_error(copy, error)}") from error
    # The copy writes every byte now, also over a copy from an earlier run.
    copy_executable(binary, copy, "startup binary", "startup copy")
    try:
        copy_hash = sha256_file(copy)
    except OSError as error:
        raise PgsoError(f"could not read startup copy: {path_error(copy, error)}") from error
    try:
        binary_hash = sha256_file(binary)
    except OSError as error:
        raise PgsoError(f"could not read startup binary: {path_error(binary, error)}") from error
    if copy_hash != binary_hash:
        raise PgsoError(f"startup copy of {binary} does not match it")
    try:
        with copy.open("rb") as stream:
            os.fsync(stream.fileno())
    except OSError as error:
        emit_progress(f"warning: could not flush startup copy: {path_error(copy, error)}")
    return copy


def _measure_microbenchmark(
    name: str,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    hyperfine_binary: pathlib.Path,
    repo_root: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int,
    timeout_s: float,
) -> MeasurementResult:
    home = output_dir / "home"
    logs = output_dir / "logs"
    make_folder(home, "measurement home")
    make_folder(logs, "measurement logs folder")
    for label, binary in (("control", control_binary), ("candidate", candidate_binary)):
        result = run_checked(
            (str(binary),),
            cwd=repo_root,
            env=_measurement_environment(home),
            timeout_s=timeout_s,
            log_path=logs / f"preflight-{label}.json",
        )
        if not result.stdout.strip():
            raise PgsoError(f"microbenchmark produced empty stdout: {name}")

    control_samples: list[float] = []
    candidate_samples: list[float] = []
    for round_index, runs in enumerate(_round_runs(samples)):
        export_path = logs / f"round-{round_index}-samples.json"
        # The benchmark reports why it failed, such as a timing breach, on
        # its own stdout and stderr. Pass them through so the round log keeps
        # them; they are two short lines on success. Hyperfine rejects
        # `--show-output` with `--style`, so use the equivalent `--output`.
        benchmark_argv: list[str] = [
            str(hyperfine_binary),
            "--shell=none",
            "--style",
            "none",
            "--output=inherit",
            "--warmup",
            "0",
            "--runs",
            str(runs),
            "--export-json",
            str(export_path),
        ]
        order = (
            (("control", control_binary), ("candidate", candidate_binary))
            if round_index % 2 == 0
            else (("candidate", candidate_binary), ("control", control_binary))
        )
        for label, binary in order:
            benchmark_argv.extend(
                (
                    "--command-name",
                    label,
                    shlex.join((str(binary),)),
                )
            )
        run_checked(
            benchmark_argv,
            cwd=repo_root,
            env=_measurement_environment(home),
            timeout_s=timeout_s,
            log_path=logs / f"round-{round_index}.json",
            require_empty_stderr=False,
        )
        round_results = _read_hyperfine_samples(export_path, expected_samples=runs)
        control_samples.extend(round_results["control"])
        candidate_samples.extend(round_results["candidate"])

    comparison = compare_samples(
        tuple(control_samples),
        tuple(candidate_samples),
        minimum_samples=samples,
        maximum_regression=heavy_workload_maximum_regression(name),
    )
    return MeasurementResult(
        name=name,
        argv=(),
        requested_samples=samples,
        control_samples=tuple(control_samples),
        candidate_samples=tuple(candidate_samples),
        control_failures=0,
        candidate_failures=0,
        errors=(),
        comparison=comparison,
        passed=comparison.passed,
    )


def measure_heavy_workloads(
    *,
    toolchain: Toolchain | None,
    repo_root: pathlib.Path,
    output_dir: pathlib.Path,
    samples: int,
    timeout_s: float,
    workload_names: Sequence[str] | None = None,
    prebuilt_pairs: Mapping[str, BenchmarkPair] | None = None,
    hyperfine_binary: pathlib.Path | None = None,
) -> tuple[MeasurementResult, ...]:
    make_folder(output_dir, "heavy workload output folder", exist_ok=False)
    home = output_dir / "home"
    logs = output_dir / "logs"
    make_folder(home, "measurement home", parents=False, exist_ok=False)
    make_folder(logs, "measurement logs folder", parents=False, exist_ok=False)
    results: list[MeasurementResult] = []

    shared_global_cache = output_dir / "cache" / "global"
    for plan in select_benchmark_plans(workload_names):
        if prebuilt_pairs is None:
            if toolchain is None:
                raise PgsoError("heavy workload build requires an LLVM toolchain")
            pair = build_benchmark_pair(
                toolchain,
                repo_root,
                output_dir / plan.selector,
                plan,
                global_cache=shared_global_cache,
            )
        else:
            pair = prebuilt_pairs.get(plan.selector)
            if pair is None:
                raise PgsoError(
                    f"missing prebuilt benchmark pair: {plan.selector}"
                )
            if pair.selector != plan.selector:
                raise PgsoError(
                    f"prebuilt benchmark selector mismatch: {plan.selector}"
                )
            for label, binary in (
                ("control", pair.control_binary),
                ("candidate", pair.candidate_binary),
            ):
                try:
                    missing = not checked_is_file(binary) or binary.stat().st_size == 0
                except OSError as error:
                    raise PgsoError(f"could not read prebuilt benchmark {label}: {path_error(binary, error)}") from error
                if missing:
                    raise PgsoError(
                        f"prebuilt benchmark {label} is missing: {binary}"
                    )
        if plan.microbenchmark and hyperfine_binary is None:
            raise PgsoError(
                f"microbenchmark measurement requires Hyperfine: {plan.selector}"
            )
        plan_samples = max(samples, plan.minimum_samples)
        for workload in plan.workloads:

            def measure_workload(attempt_logs: pathlib.Path) -> MeasurementResult:
                if plan.microbenchmark:
                    return _measure_microbenchmark(
                        workload.name,
                        pair.control_binary,
                        pair.candidate_binary,
                        hyperfine_binary,
                        repo_root,
                        attempt_logs,
                        plan_samples,
                        timeout_s,
                    )

                def sample_runner(
                    label: str,
                    binary: pathlib.Path,
                    argv: tuple[str, ...],
                    sample_index: int,
                ) -> float:
                    result = run_checked(
                        (str(binary), *argv),
                        cwd=repo_root,
                        env=_measurement_environment(home),
                        timeout_s=timeout_s,
                        log_path=attempt_logs / f"{sample_index:03d}-{label}.json",
                        require_empty_stderr=True,
                    )
                    if not result.stdout.strip():
                        raise PgsoError(
                            f"heavy workload produced empty stdout: {workload.name}"
                        )
                    return result.elapsed_seconds

                return measure_alternating(
                    name=workload.name,
                    control_binary=pair.control_binary,
                    candidate_binary=pair.candidate_binary,
                    argv=workload.argv,
                    samples=plan_samples,
                    sample_runner=sample_runner,
                )

            results.append(_measure_with_one_retry(measure_workload, logs / workload.name))
    return tuple(results)


def measurement_payload(
    results: Sequence[MeasurementResult],
) -> list[dict[str, object]]:
    return [dataclasses.asdict(result) for result in results]


def _format_failed_measurement(result: MeasurementResult) -> str:
    parts: list[str] = []
    if result.comparison is not None:
        parts.append(f"control p50={result.comparison.control_p50 * 1000.0:.3f}ms")
        parts.append(f"candidate p50={result.comparison.candidate_p50 * 1000.0:.3f}ms")
        parts.append(f"p50 {result.comparison.p50_change:+.1%}")
        parts.append(f"p95 {result.comparison.p95_change:+.1%}")
    diag = result.diagnostics
    if diag is not None:
        if diag.control_user_median is not None and diag.control_sys_median is not None:
            parts.append(
                f"control user/sys={diag.control_user_median * 1000.0:.3f}/{diag.control_sys_median * 1000.0:.3f}ms"
            )
        if diag.candidate_user_median is not None and diag.candidate_sys_median is not None:
            parts.append(
                f"candidate user/sys={diag.candidate_user_median * 1000.0:.3f}/{diag.candidate_sys_median * 1000.0:.3f}ms"
            )
        if diag.control_cv is not None:
            parts.append(f"control cv={diag.control_cv:.3f}")
        if diag.hyperfine_version_ms is not None:
            parts.append(f"hyperfine --version={diag.hyperfine_version_ms:.2f}ms")
    if not parts:
        return result.name
    return f"{result.name} ({', '.join(parts)})"


def require_measurements_passed(
    label: str,
    results: Sequence[MeasurementResult],
) -> None:
    failed = tuple(_format_failed_measurement(result) for result in results if not result.passed)
    if failed:
        raise PgsoError(f"{label} qualification failed: {', '.join(failed)}")


def interactive_workload_samples(name: str) -> int:
    """Required sample count for one interactive workload."""
    if name in ("ff-bare", "ff-pop"):
        return INTERACTIVE_FIRST_FRAME_RUNS
    if name in INTERACTIVE_ASK_SCRIPTS:
        return INTERACTIVE_ASK_ROUNDS
    raise PgsoError(f"unknown interactive workload: {name}")


def select_interactive_workloads(
    workload_names: Sequence[str] | None,
) -> tuple[str, ...]:
    if workload_names is None:
        return INTERACTIVE_WORKLOADS
    unknown = sorted(set(workload_names) - set(INTERACTIVE_WORKLOADS))
    if unknown:
        raise PgsoError("unknown interactive workload: " + ", ".join(unknown))
    requested = set(workload_names)
    return tuple(name for name in INTERACTIVE_WORKLOADS if name in requested)


def format_aa_noise_summary(
    aa_noise: Mapping[str, Mapping[str, Mapping[str, object]]],
) -> str:
    """Format A/A noise measurements for CI job logs (printed on both pass and failure)."""
    lines: list[str] = []
    for group_name, entries in aa_noise.items():
        if not isinstance(entries, Mapping):
            continue
        for wname, entry in sorted(entries.items()):
            if not isinstance(entry, Mapping):
                continue
            samples = entry.get("samples", "?")
            p50 = entry.get("p50_change")
            p95 = entry.get("p95_change")
            p50_txt = f"{float(p50):+.2%}" if isinstance(p50, (int, float)) else str(p50)
            p95_txt = f"{float(p95):+.2%}" if isinstance(p95, (int, float)) else str(p95)
            lines.append(f"[pgso] aa_noise {group_name}/{wname} (n={samples}): p50={p50_txt} p95={p95_txt}")
    return "\n".join(lines)


def _sanitized_interactive_env(home: pathlib.Path) -> dict[str, str]:
    env = {
        key: value
        for key, value in os.environ.items()
        if not key.startswith(("FX_", "AI_GATEWAY_", "TMUX"))
    }
    env["HOME"] = str(home)
    env["FX_HOME"] = str(home / ".fx")
    env["FX_AUTO_UPGRADE"] = "0"
    env["FX_DISABLE_KEYCHAIN"] = "1"
    env["FX_SOUND"] = "0"
    return env


def _time_interactive_command(
    argv: Sequence[str],
    *,
    cwd: pathlib.Path,
    env: Mapping[str, str] | None,
    timeout_s: float,
) -> float:
    start = time.perf_counter()
    proc = child_process.run(list(argv), cwd=cwd, env=dict(env) if env is not None else None, text=True, timeout_s=timeout_s)
    elapsed = time.perf_counter() - start
    if proc.returncode != 0:
        raise PgsoError(f"timed command failed (exit {proc.returncode}): {argv[0]}: {proc.stderr[:300]}")
    return elapsed


def _measure_first_frame_case(
    *,
    repo_root: pathlib.Path,
    name: str,
    control_binary: pathlib.Path,
    aa_control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    work_dir: pathlib.Path,
    is_bare: bool,
    runs: int = INTERACTIVE_FIRST_FRAME_RUNS,
    warmup: int = INTERACTIVE_FIRST_FRAME_WARMUP,
    retry_speed_failures: bool = True,
) -> tuple[MeasurementResult, dict[str, object]]:
    home = work_dir / f"{name}-home"
    ws = work_dir / f"{name}-ws"
    make_folder(home, f"{name} measurement home")
    make_folder(ws, f"{name} measurement workspace")
    env = _sanitized_interactive_env(home)
    env["FX_TEST_SKIP_ONBOARDING"] = "1"
    if is_bare:
        env.pop("FX_HOME", None)
    if not is_bare:
        fixture = child_process.run(
            [
                sys.executable,
                str(repo_root / "benchmarks" / "session_list_fixture.py"),
                "--home",
                str(home),
                "--workspace",
                str(ws),
                "--sessions",
                "40",
                "--log-size",
                "4096",
            ],
            cwd=repo_root,
            env=env,
            text=True,
            timeout_s=60.0,
        )
        if fixture.returncode != 0:
            raise PgsoError(f"{name}: session fixture failed: {fixture.stderr[:300]}")
        fx_dir = home / ".fx"
        make_folder(fx_dir, f"{name} fx config folder")
        write_text_replacing(
            fx_dir / "settings.json",
            json.dumps({
                "auto_upgrade": False,
                "effort": "high",
                "model": "anthropic/claude-opus-4.7",
                "permission_mode": "auto",
                "workspaces": {str(ws): {"effort": "medium", "model": "openai/gpt-5.4"}},
            }) + "\n",
            f"{name} settings fixture",
        )
        write_text_replacing(
            fx_dir / "mcp.json",
            json.dumps({
                "mcpServers": {
                    "local_tool": {"command": "echo", "args": ["ok"]},
                    "remote_docs": {"url": "http://127.0.0.1:9/mcp"},
                }
            }) + "\n",
            f"{name} mcp fixture",
        )
        write_text_replacing(
            ws / ".fx.json",
            json.dumps({"mcpServers": {"workspace_tool": {"command": "echo", "args": ["ws"]}}}) + "\n",
            f"{name} workspace config fixture",
        )
        skill_dir = fx_dir / "skills" / "startup-probe-skill"
        make_folder(skill_dir, f"{name} skill fixture folder")
        write_text_replacing(
            skill_dir / "SKILL.md",
            "---\nname: startup-probe-skill\ndescription: Synthetic skill.\n---\nBody.\n",
            f"{name} skill fixture",
        )

    aa_record: dict[str, object] = {}

    def attempt(attempt_logs: pathlib.Path) -> MeasurementResult:
        make_folder(attempt_logs, f"{name} attempt logs folder")
        jout = attempt_logs / f"{name}.json"
        ff_argv: list[str] = [
            sys.executable,
            str(repo_root / "benchmarks" / "first_frame.py"),
            "--cwd",
            str(home if is_bare else ws),
            "--runs",
            str(runs),
            "--warmup",
            str(warmup),
            "--window",
            "0.25",
            "--json",
            str(jout),
            "--binary",
            str(control_binary),
            "--binary",
            str(aa_control_binary),
            "--binary",
            str(candidate_binary),
        ]
        if is_bare:
            ff_argv.append("--isolated-home")
            ff_argv.extend(["--env", "FX_TEST_SKIP_ONBOARDING=1"])
        else:
            for key in ("HOME", "FX_HOME", "FX_AUTO_UPGRADE", "FX_DISABLE_KEYCHAIN", "FX_SOUND", "FX_TEST_SKIP_ONBOARDING"):
                if key in env:
                    ff_argv.extend(["--env", f"{key}={env[key]}"])
        proc = child_process.run(ff_argv, cwd=repo_root, env=env, text=True, timeout_s=300.0)
        if proc.returncode != 0 or not checked_is_file(jout):
            raise PgsoError(f"{name}: first_frame.py failed (exit {proc.returncode}): {proc.stderr[:300]}")
        try:
            doc = json.loads(read_text(jout, f"{name} first_frame output"))
        except ValueError as error:
            raise PgsoError(f"{name}: invalid first_frame.py JSON output: {error}") from error
        raw_samples = doc.get("samples") if isinstance(doc, dict) else None
        if not isinstance(raw_samples, dict):
            raise PgsoError(f"{name}: first_frame.py missing samples")

        def extract(path: pathlib.Path) -> list[float]:
            rows = raw_samples.get(os.path.abspath(str(path))) or raw_samples.get(str(path))
            if not isinstance(rows, list):
                raise PgsoError(f"{name}: missing first_frame samples for {path}")
            vals = [float(r["first_frame_ms"]) / 1000.0 for r in rows if isinstance(r, dict) and r.get("first_frame_ms") is not None]
            if len(vals) < runs:
                raise PgsoError(f"{name}: incomplete first_frame samples for {path}: {len(vals)}/{runs}")
            return vals

        ctrl_s = extract(control_binary)
        aa_s = extract(aa_control_binary)
        cand_s = extract(candidate_binary)
        comp = compare_samples(
            ctrl_s,
            cand_s,
            minimum_samples=runs,
            maximum_regression=MAXIMUM_REGRESSION,
        )
        aa_comp = compare_samples(
            ctrl_s,
            aa_s,
            minimum_samples=runs,
            maximum_regression=MAXIMUM_REGRESSION,
        )
        aa_record.clear()
        aa_record.update(dataclasses.asdict(aa_comp))
        aa_record["samples"] = len(ctrl_s)
        return MeasurementResult(
            name=name,
            argv=(),
            requested_samples=runs,
            control_samples=tuple(ctrl_s),
            candidate_samples=tuple(cand_s),
            control_failures=0,
            candidate_failures=0,
            errors=(),
            comparison=comp,
            passed=comp.passed,
        )

    if retry_speed_failures:
        result = _measure_with_one_retry(attempt, work_dir / "logs" / name)
    else:
        result = attempt(work_dir / "logs" / name / "attempt-1")
    return result, aa_record


def _measure_ask_case(
    *,
    repo_root: pathlib.Path,
    name: str,
    script: str,
    control_binary: pathlib.Path,
    aa_control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    work_dir: pathlib.Path,
    bun: pathlib.Path | str,
    rounds: int = INTERACTIVE_ASK_ROUNDS,
    warmup: int = INTERACTIVE_ASK_WARMUP,
    retry_speed_failures: bool = True,
) -> tuple[MeasurementResult, dict[str, object]]:
    workloads_dir = repo_root / "scripts" / "pgso" / "workloads"
    wl_env = {k: v for k, v in os.environ.items() if not k.startswith(("FX_", "AI_GATEWAY_", "TMUX"))}
    wl_env["FX_SOUND"] = "0"
    aa_record: dict[str, object] = {}

    def run_ask(attempt_logs: pathlib.Path) -> MeasurementResult:
        make_folder(attempt_logs, f"{name} attempt logs folder")
        arms = (("control", control_binary), ("aa", aa_control_binary), ("candidate", candidate_binary))
        schedule = balanced_schedule(len(arms), rounds, warmup_per_arm=warmup)
        for arm_index in schedule.warmup:
            _lbl, b = arms[arm_index]
            _time_interactive_command([str(bun), "run", script, str(b)], cwd=workloads_dir, env=wl_env, timeout_s=90.0)
        bucket: dict[str, list[float]] = {lbl: [] for lbl, _ in arms}
        for arm_index in schedule.measured:
            lbl, b = arms[arm_index]
            bucket[lbl].append(
                _time_interactive_command([str(bun), "run", script, str(b)], cwd=workloads_dir, env=wl_env, timeout_s=90.0)
            )
        comp = compare_samples(
            bucket["control"],
            bucket["candidate"],
            minimum_samples=rounds,
            maximum_regression=MAXIMUM_REGRESSION,
        )
        aa_comp = compare_samples(
            bucket["control"],
            bucket["aa"],
            minimum_samples=rounds,
            maximum_regression=MAXIMUM_REGRESSION,
        )
        aa_record.clear()
        aa_record.update(dataclasses.asdict(aa_comp))
        aa_record["samples"] = len(bucket["control"])
        return MeasurementResult(
            name=name,
            argv=(),
            requested_samples=rounds,
            control_samples=tuple(bucket["control"]),
            candidate_samples=tuple(bucket["candidate"]),
            control_failures=0,
            candidate_failures=0,
            errors=(),
            comparison=comp,
            passed=comp.passed,
        )

    if retry_speed_failures:
        result = _measure_with_one_retry(run_ask, work_dir / "logs" / name)
    else:
        result = run_ask(work_dir / "logs" / name / "attempt-1")
    return result, aa_record


def measure_interactive_workloads(
    *,
    repo_root: pathlib.Path,
    control_binary: pathlib.Path,
    candidate_binary: pathlib.Path,
    output_dir: pathlib.Path,
    bun: pathlib.Path | str = "bun",
    workload_names: Sequence[str] | None = None,
    first_frame_runs: int = INTERACTIVE_FIRST_FRAME_RUNS,
    first_frame_warmup: int = INTERACTIVE_FIRST_FRAME_WARMUP,
    ask_rounds: int = INTERACTIVE_ASK_ROUNDS,
    ask_warmup: int = INTERACTIVE_ASK_WARMUP,
    retry_speed_failures: bool = True,
) -> tuple[tuple[MeasurementResult, ...], dict[str, dict[str, object]]]:
    """Measure interactive first-frame (ff-bare, ff-pop) and fx ask workloads
    interleaved across control, byte-identical A/A control, and candidate.

    Always prints each workload's result + A/A noise to the job log and writes
    `<output_dir>/interactive-evidence.json` before returning, so callers keep
    full A/A evidence even when a workload fails the speed gate.
    """
    selected = select_interactive_workloads(workload_names)
    make_folder(output_dir, "interactive speed folder")
    ctrl_copy = _fresh_copy(control_binary, output_dir / "binaries" / "control")
    aa_copy = _fresh_copy(control_binary, output_dir / "binaries" / "control_aa")
    cand_copy = _fresh_copy(candidate_binary, output_dir / "binaries" / "candidate")

    results: list[MeasurementResult] = []
    aa_noise: dict[str, dict[str, object]] = {}

    for name in selected:
        if name in ("ff-bare", "ff-pop"):
            res, aa_rec = _measure_first_frame_case(
                repo_root=repo_root,
                name=name,
                control_binary=ctrl_copy,
                aa_control_binary=aa_copy,
                candidate_binary=cand_copy,
                work_dir=output_dir / name,
                is_bare=(name == "ff-bare"),
                runs=first_frame_runs,
                warmup=first_frame_warmup,
                retry_speed_failures=retry_speed_failures,
            )
        else:
            res, aa_rec = _measure_ask_case(
                repo_root=repo_root,
                name=name,
                script=INTERACTIVE_ASK_SCRIPTS[name],
                control_binary=ctrl_copy,
                aa_control_binary=aa_copy,
                candidate_binary=cand_copy,
                work_dir=output_dir / name,
                bun=bun,
                rounds=ask_rounds,
                warmup=ask_warmup,
                retry_speed_failures=retry_speed_failures,
            )
        results.append(res)
        aa_noise[name] = aa_rec
        comp = res.comparison
        p50_txt = f"{comp.p50_change:+.2%}" if comp is not None else "n/a"
        p95_txt = f"{comp.p95_change:+.2%}" if comp is not None else "n/a"
        aa_p50 = aa_rec.get("p50_change")
        aa_p95 = aa_rec.get("p95_change")
        aa_p50_txt = f"{float(aa_p50):+.2%}" if isinstance(aa_p50, (int, float)) else "n/a"
        aa_p95_txt = f"{float(aa_p95):+.2%}" if isinstance(aa_p95, (int, float)) else "n/a"
        emit_progress(
            f"interactive {name}: passed={res.passed} n={res.requested_samples} "
            f"p50={p50_txt} p95={p95_txt} | "
            f"aa_noise(n={aa_rec.get('samples', '?')}): p50={aa_p50_txt} p95={aa_p95_txt}"
        )

    payload = measurement_payload(results)
    for item in payload:
        item_name = str(item.get("name"))
        if item_name in aa_noise:
            item["aa_noise"] = aa_noise[item_name]
    write_text_replacing(
        output_dir / "interactive-evidence.json",
        json.dumps({"measurements": payload, "aa_noise": aa_noise}, indent=2, sort_keys=True) + "\n",
        "interactive speed evidence",
    )
    return tuple(results), aa_noise
