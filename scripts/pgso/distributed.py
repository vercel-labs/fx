"""Distributed PGSO qualification primitives."""

from __future__ import annotations

import dataclasses
import argparse
import errno
import json
import math
import os
import pathlib
import re
import sys
from collections.abc import Callable, Mapping, Sequence

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso.corpus import (
    Corpus,
    CorpusResult,
    CorpusRunError,
    Scenario,
    load_corpus,
    run_behavior_corpus,
    run_corpus,
)
from scripts.pgso.differential import run_differential_corpus
from scripts.pgso.model import (
    BuildIdentity,
    PgsoError,
    checked_is_dir,
    checked_is_file,
    copy_executable,
    copy_file,
    copy_notes,
    entry_present,
    hash_and_size,
    is_scenario_name,
    make_folder,
    path_error,
    present,
    read_sha256,
    read_text,
    resolve_executable,
    resolved,
    sha256_file,
    verify_identity,
    write_text_replacing,
)
from scripts.pgso.ir_cold_pre_minsize import (
    append_github_step_summary,
    format_cold_pre_minsize_summary_markdown,
    profiled_function_names,
    summarize_cold_pre_minsize_evidence,
)
from scripts.pgso.pipeline import (
    GENERATION_FLAGS,
    PipelinePaths,
    apply_profile,
    cold_pre_minsize_enabled,
    collect_cold_rodata_exclude_functions,
    collect_no_merge_functions,
    exempt_cold_startup_functions,
    link_candidate,
    merge_profile_batch,
    run_with_cold_pre_minsize_fallback,
    run_with_outliner_suffix_fallback,
    verify_candidate,
    zeroext_i16_evidence,
)
from scripts.pgso.profile_supplement import ProfileSupplement, verify_supplement_functions
from scripts.pgso.qualify import (
    BENCHMARK_PLANS,
    INTERACTIVE_WORKLOADS,
    STARTUP_COMMANDS,
    TAIL_SAMPLES,
    BenchmarkPair,
    BenchmarkPlan,
    ProfileLinkedBenchmark,
    build_benchmark_pair,
    build_profile_linked_benchmarks,
    heavy_workload_samples,
    interactive_workload_samples,
    link_prebuilt_benchmarks,
    measure_heavy_workloads,
    measure_interactive_workloads,
    measure_startup,
    measurement_payload,
    profile_linked_benchmark_evidence,
    profile_linked_benchmark_fx_evidence,
    relink_profile_linked_benchmark,
    relink_profile_linked_benchmarks,
    require_measurements_passed,
)
from scripts.pgso.runner import PipelineCancelled, cancellation_guard, emit_progress, entry_text, error_with_notes, json_result, run_checked, show, show_result
from scripts.pgso import behavior_parts, platforms
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "scripts" / "pgso" / "corpus.json"
DEFAULT_WEIGHTS = REPO_ROOT / "scripts" / "pgso" / "shard-weights.json"
REQUIRED_BUN_VERSION = "1.3.14"
REQUIRED_HYPERFINE_VERSION = "1.20.0"

SHARD_PHASES = ("training", "behavior", "measure")

# Jobs for each planned phase on each build target. Every job pays a runner's
# setup and, on macOS, a long wait for one of the few runners, so macOS uses as
# few jobs as keep its longest one near its longest single item:
# verify-tui-resume alone takes about 34 minutes of behavior there. Linux
# runners have no wait, so Linux uses as many jobs as bring its longest one
# down to its longest single item, such as verify-tui-resume (about 19 minutes
# of behavior).
SHARD_COUNTS = {
    "aarch64-macos": {"training": 5, "behavior": 7, "measure": 2},
    "aarch64-linux": {"training": 7, "behavior": 9, "measure": 2},
    "x86_64-linux": {"training": 7, "behavior": 9, "measure": 2},
}

# A scenario in a training or behavior shard fails as hung once it runs this
# many times its measured weight, so a shard as a whole gets about three times
# its normal time. The floor covers short scenarios, whose time varies more
# than their weight on a busy runner: verify-tui-control-dir took 17 s on one
# macOS run and 82 s on another. The scenario's corpus timeout stays the
# ceiling, so no scenario gets longer than it had.
SCENARIO_TIME_LIMIT_FACTOR = 3
SCENARIO_TIME_LIMIT_FLOOR_SECONDS = 120


@dataclasses.dataclass(frozen=True)
class ShardPlan:
    shard_id: str
    names: tuple[str, ...]
    weight: float


@dataclasses.dataclass(frozen=True)
class ShardWeights:
    """Measured seconds of each corpus scenario and each measurement, from
    `shard-weights.json`."""

    scenarios: Mapping[str, int]
    measurements: Mapping[str, int]


def _weight_table(value: object, label: str) -> dict[str, int]:
    if not isinstance(value, dict) or not value:
        raise PgsoError(f"shard weights {label} must be a nonempty object")
    table: dict[str, int] = {}
    for name, seconds in value.items():
        if isinstance(seconds, bool) or not isinstance(seconds, int) or seconds <= 0:
            raise PgsoError(f"shard weight of {name} must be a positive integer of seconds")
        table[name] = seconds
    return table


def load_shard_weights(path: pathlib.Path) -> ShardWeights:
    document = _read_json(path, "shard weights")
    if set(document) != {"scenarios", "measurements"}:
        raise PgsoError("shard weights must hold exactly scenarios and measurements")
    return ShardWeights(
        scenarios=_weight_table(document["scenarios"], "scenarios"),
        measurements=_weight_table(document["measurements"], "measurements"),
    )


def measurement_names() -> tuple[str, ...]:
    return (
        *(f"startup-{name}" for name, _argv in STARTUP_COMMANDS),
        *(workload.name for plan in BENCHMARK_PLANS for workload in plan.workloads),
        *INTERACTIVE_WORKLOADS,
    )


def require_exact_weights(
    weights: Mapping[str, int],
    names: Sequence[str],
    label: str,
    source: pathlib.Path,
) -> None:
    """Fail unless `weights`, read from `source`, names exactly `names`: a
    missing weight would leave an item out of the balance, and a stale one
    hides a removal."""
    missing = sorted(set(names) - set(weights))
    if missing:
        raise PgsoError(
            f"{label} without a weight in {display(str(source))}: "
            + ", ".join(missing)
        )
    stale = sorted(set(weights) - set(names))
    if stale:
        raise PgsoError(
            f"stale {label} weight in {display(str(source))}: "
            + ", ".join(stale)
        )


def scenario_time_limit(scenario: Scenario, weight_seconds: int) -> float:
    """Seconds one run of `scenario` may take in a shard before it fails."""
    return min(
        scenario.timeout_seconds,
        max(SCENARIO_TIME_LIMIT_FLOOR_SECONDS, SCENARIO_TIME_LIMIT_FACTOR * weight_seconds),
    )


def run_shard_scenarios(
    shard_id: str,
    selected: Corpus,
    weights: Mapping[str, int],
    run: Callable[[Corpus], CorpusResult],
) -> CorpusResult:
    """Run a shard's scenarios with `run`, each limited by
    `scenario_time_limit`. A scenario that fails, such as one that ran past
    its limit, fails the shard with an error that names the shard and the
    scenario; a timeout is never a skip or a pass."""
    scenarios = selected.candidate_scenarios
    missing = sorted(scenario.name for scenario in scenarios if scenario.name not in weights)
    if missing:
        raise PgsoError(
            f"{shard_id}: scenario without a weight in scripts/pgso/shard-weights.json: "
            + ", ".join(missing)
        )
    limits = {
        scenario.name: scenario_time_limit(scenario, weights[scenario.name])
        for scenario in scenarios
    }
    limited = dataclasses.replace(
        selected,
        scenarios=tuple(
            dataclasses.replace(scenario, timeout_seconds=limits[scenario.name])
            for scenario in selected.scenarios
        ),
        verification_scenarios=tuple(
            dataclasses.replace(scenario, timeout_seconds=limits[scenario.name])
            for scenario in selected.verification_scenarios
        ),
    )
    try:
        return run(limited)
    except CorpusRunError as error:
        shard_error = copy_notes(error, CorpusRunError(f"{shard_id}: {error}", error.result))
        # What a run on the control found goes with the error, so the shard's
        # manifest and job summary still record it.
        shard_error.control_check = error.control_check
        failed = next(
            (item.name for item in error.result.results if item.status == "failed"),
            None,
        )
        if failed in limits:
            shard_error.add_note(
                f"{failed} has a time limit of {limits[failed]:g} s in {shard_id}: "
                f"{SCENARIO_TIME_LIMIT_FACTOR} times its {weights[failed]} s in "
                f"scripts/pgso/shard-weights.json, at least "
                f"{SCENARIO_TIME_LIMIT_FLOOR_SECONDS} s, and at most its corpus timeout"
            )
        raise shard_error from error


def plan_shards(
    items: Sequence[tuple[str, float]],
    *,
    maximum_shards: int,
    prefix: str,
) -> tuple[ShardPlan, ...]:
    """Pack named items into at most `maximum_shards` shards, heaviest first,
    each into the lightest shard so far."""
    if maximum_shards <= 0:
        raise PgsoError("maximum shard count must be positive")
    if re.fullmatch(r"[a-z][a-z0-9-]*", prefix) is None:
        raise PgsoError(f"invalid shard prefix: {prefix!r}")
    if not items:
        raise PgsoError("cannot shard an empty collection")
    names = [name for name, _weight in items]
    if len(names) != len(set(names)):
        raise PgsoError("cannot shard duplicate names")
    if any(weight <= 0 for _name, weight in items):
        raise PgsoError("shard weights must be positive")

    shard_count = min(maximum_shards, len(items))
    assignments: list[list[str]] = [[] for _ in range(shard_count)]
    weights = [0.0] * shard_count
    for name, weight in sorted(items, key=lambda item: (-item[1], item[0])):
        shard_index = min(range(shard_count), key=lambda index: (weights[index], index))
        assignments[shard_index].append(name)
        weights[shard_index] += weight

    width = max(2, len(str(shard_count)))
    return tuple(
        ShardPlan(
            shard_id=f"{prefix}-{index + 1:0{width}d}",
            names=tuple(assignment),
            weight=weights[index],
        )
        for index, assignment in enumerate(assignments)
    )


def matrix_payload(shards: Sequence[ShardPlan]) -> dict[str, object]:
    if not shards or any(not shard.names for shard in shards):
        raise PgsoError("shard matrix cannot contain empty jobs")
    return {
        "include": [
            {
                "id": shard.shard_id,
                "scenarios": ",".join(shard.names),
            }
            for shard in shards
        ]
    }


def measure_matrix_payload(shards: Sequence[ShardPlan]) -> dict[str, object]:
    """A measure job's startup commands, heavy workloads, and interactive
    workloads, kept apart because aggregate reads each kind's evidence on its own."""
    if not shards or any(not shard.names for shard in shards):
        raise PgsoError("shard matrix cannot contain empty jobs")
    startup = {f"startup-{name}": name for name, _argv in STARTUP_COMMANDS}
    interactive = set(INTERACTIVE_WORKLOADS)
    return {
        "include": [
            {
                "id": shard.shard_id,
                "startup": ",".join(startup[name] for name in shard.names if name in startup),
                "heavy": ",".join(name for name in shard.names if name not in startup and name not in interactive),
                "interactive": ",".join(name for name in shard.names if name in interactive),
            }
            for shard in shards
        ]
    }


def select_corpus(
    corpus: Corpus,
    phase: str,
    scenario_names: Sequence[str],
) -> Corpus:
    if phase == "training":
        available = corpus.scenarios
    elif phase == "behavior":
        available = (*corpus.candidate_scenarios, *corpus.pr_ci_only_scenarios)
    else:
        raise PgsoError(f"unsupported corpus phase: {phase}")
    if not scenario_names:
        raise PgsoError(f"{phase} shard has no assigned scenarios")
    if len(scenario_names) != len(set(scenario_names)):
        raise PgsoError(f"duplicate assigned scenario in {phase} shard")
    by_name = {scenario.name: scenario for scenario in available}
    unknown = sorted(set(scenario_names) - set(by_name))
    if unknown:
        raise PgsoError(
            f"unknown {phase} scenario: " + ", ".join(unknown)
        )
    requested = set(scenario_names)
    selected = tuple(
        scenario for scenario in available if scenario.name in requested
    )
    return Corpus(
        repo_root=corpus.repo_root,
        manifest_path=corpus.manifest_path,
        manifest_sha256=corpus.manifest_sha256,
        scenarios=selected,
        intentional_exclusions=corpus.intentional_exclusions,
        verification_scenarios=(),
    )


def _mapping(value: object, label: str) -> Mapping[str, object]:
    if not isinstance(value, dict) or not all(
        isinstance(key, str) for key in value
    ):
        raise PgsoError(f"{label} must be an object")
    return value


def identity_from_mapping(value: object) -> BuildIdentity:
    mapping = _mapping(value, "build identity")
    flags = mapping.get("generation_flags")
    if not isinstance(flags, (list, tuple)) or not all(
        isinstance(flag, str) for flag in flags
    ):
        raise PgsoError("build identity generation_flags must be strings")
    fields = (
        "source_sha",
        "target",
        "host_arch",
        "zig_version",
        "llvm_version",
        "bitcode_sha256",
        "corpus_sha256",
        "update_channel",
    )
    values: dict[str, str] = {}
    for field in fields:
        item = mapping.get(field)
        if not isinstance(item, str) or not item:
            raise PgsoError(f"build identity {field} must be a nonempty string")
        values[field] = item
    return BuildIdentity(
        **values,
        generation_flags=tuple(flags),
    )


def validate_seed_identity(identity: BuildIdentity) -> None:
    try:
        host = platforms.for_target(identity.target)
    except PgsoError:
        raise PgsoError(f"seed identity has an unsupported target: {identity.target}") from None
    if identity.host_arch != host.HOST_ARCH:
        raise PgsoError(f"seed identity is not native {host.DISPLAY_NAME}")
    if identity.update_channel != "stable":
        raise PgsoError("seed identity must use the stable update channel")
    if identity.generation_flags != GENERATION_FLAGS:
        raise PgsoError("seed identity has unexpected profile generation flags")


def aggregate_scenario_shards(
    documents: Sequence[Mapping[str, object]],
    *,
    phase: str,
    expected_names: Sequence[str],
    expected_identity: BuildIdentity,
    expected_artifact_sha256: str,
) -> dict[str, object]:
    if not documents:
        raise PgsoError(f"no {phase} shard evidence found")
    expected = tuple(expected_names)
    expected_set = set(expected)
    if len(expected) != len(expected_set):
        raise PgsoError(f"expected {phase} scenarios contain duplicates")

    shard_ids: set[str] = set()
    combined: dict[str, Mapping[str, object]] = {}
    merged_raw_profiles = 0
    for raw_document in documents:
        document = _mapping(raw_document, f"{phase} shard evidence")
        if document.get("phase") == behavior_parts.PART_PHASE:
            raise PgsoError(f"{phase} shard is a part, not a whole scenario: {document.get('shard_id')}")
        if document.get("schema_version") != 1:
            raise PgsoError(f"unsupported {phase} shard schema")
        if document.get("phase") != phase:
            raise PgsoError(f"unexpected shard phase: {document.get('phase')!r}")
        if document.get("status") != "passed":
            raise PgsoError(f"{phase} shard did not pass")
        shard_id = document.get("shard_id")
        if not isinstance(shard_id, str) or not shard_id:
            raise PgsoError(f"{phase} shard ID must be a nonempty string")
        if shard_id in shard_ids:
            raise PgsoError(f"duplicate {phase} shard ID: {shard_id}")
        shard_ids.add(shard_id)

        verify_identity(expected_identity, identity_from_mapping(document.get("identity")))
        if document.get("artifact_sha256") != expected_artifact_sha256:
            raise PgsoError(f"{phase} artifact hash mismatch: {shard_id}")

        assigned = document.get("assigned_scenarios")
        if not isinstance(assigned, list) or not assigned or not all(
            isinstance(name, str) and name for name in assigned
        ):
            raise PgsoError(f"{phase} shard assignment is invalid: {shard_id}")
        if len(assigned) != len(set(assigned)):
            raise PgsoError(f"duplicate {phase} scenario within shard: {shard_id}")

        result = _mapping(document.get("result"), f"{phase} shard result")
        raw_results = result.get("results")
        if not isinstance(raw_results, list):
            raise PgsoError(f"{phase} shard results must be a list: {shard_id}")
        result_by_name: dict[str, Mapping[str, object]] = {}
        for value in raw_results:
            item = _mapping(value, f"{phase} scenario result")
            name = item.get("name")
            if not isinstance(name, str) or not name:
                raise PgsoError(f"{phase} scenario result has an invalid name")
            if name in result_by_name:
                raise PgsoError(f"duplicate {phase} scenario result: {name}")
            if item.get("status") != "passed":
                raise PgsoError(f"{phase} scenario did not pass: {name}")
            result_by_name[name] = item
        if set(assigned) != set(result_by_name):
            raise PgsoError(f"{phase} shard result does not match assignment: {shard_id}")
        if (
            result.get("passed") != len(assigned)
            or result.get("failed") != 0
            or result.get("skipped") != 0
        ):
            raise PgsoError(f"{phase} shard summary is inconsistent: {shard_id}")
        for name, item in result_by_name.items():
            if name in combined:
                raise PgsoError(f"duplicate {phase} scenario: {name}")
            combined[name] = item
        profile_count = result.get("merged_raw_profiles")
        if isinstance(profile_count, bool) or not isinstance(profile_count, int):
            raise PgsoError(f"{phase} shard profile count is invalid: {shard_id}")
        merged_raw_profiles += profile_count

    missing = sorted(expected_set - set(combined))
    if missing:
        raise PgsoError(f"missing {phase} scenario: " + ", ".join(missing))
    unexpected = sorted(set(combined) - expected_set)
    if unexpected:
        raise PgsoError(f"unexpected {phase} scenario: " + ", ".join(unexpected))
    ordered_results = [dict(combined[name]) for name in expected]
    return {
        "passed": len(ordered_results),
        "skipped": 0,
        "failed": 0,
        "merged_raw_profiles": merged_raw_profiles,
        "results": ordered_results,
    }


@dataclasses.dataclass(frozen=True)
class _BehaviorProof:
    part: behavior_parts.Part
    test_file: str
    manifest_sha256: str
    document: dict[str, object]
    identity: BuildIdentity


def _load_behavior_proof(
    folder: pathlib.Path,
    *,
    scenario: str,
    count: int,
    shard_id: str,
    source_sha: str,
    target: str,
    candidate_sha256: str,
) -> _BehaviorProof:
    manifest = folder / "manifest.json"
    document = _read_json(manifest, "behavior part manifest")
    if type(document.get("schema_version")) is not int or document["schema_version"] != 1:
        raise PgsoError("unsupported behavior part schema")
    if document.get("phase") != behavior_parts.PART_PHASE:
        raise PgsoError(f"manifest is not a behavior part: phase is {document.get('phase')!r}")
    part_fields = _mapping(document.get("part"), "behavior part metadata")
    index = part_fields.get("index")
    if type(part_fields.get("count")) is not int or part_fields["count"] != count or type(index) is not int:
        raise PgsoError(f"behavior part metadata does not match {count} parts")
    if not 1 <= index <= count:
        raise PgsoError(f"unexpected behavior part {index}/{count}")
    part = behavior_parts.Part(index=index, count=count)
    test_file = part_fields.get("test_file")
    if (
        part_fields.get("selector") != part.selector
        or part_fields.get("scenario") != scenario
        or not isinstance(test_file, str)
        or not test_file
    ):
        raise PgsoError(f"behavior part metadata does not match {part.selector}")
    if document.get("shard_id") != shard_id:
        raise PgsoError(f"behavior part {part.selector} belongs to another shard")
    if document.get("status") != "passed":
        raise PgsoError(f"behavior part {part.selector} did not pass: {document.get('status')!r}")
    identity = identity_from_mapping(document.get("identity"))
    if identity.update_channel != "stable":
        raise PgsoError(f"behavior part {part.selector} update channel is not stable")
    if identity.source_sha != source_sha:
        raise PgsoError(f"behavior part {part.selector} source SHA does not match")
    if identity.target != target:
        raise PgsoError(f"behavior part {part.selector} target does not match")
    if document.get("artifact_sha256") != candidate_sha256:
        raise PgsoError(f"behavior part {part.selector} candidate digest does not match")
    return _BehaviorProof(
        part=part,
        test_file=test_file,
        manifest_sha256=read_sha256(manifest, "behavior part manifest"),
        document=dict(document),
        identity=identity,
    )


def _part_duration(value: object, label: str) -> float:
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise PgsoError(f"{label} is invalid")
    return float(value)


def combine_behavior_parts(
    part_dirs: Sequence[pathlib.Path],
    destination: pathlib.Path,
    *,
    shard_id: str,
    scenario: str,
    count: int,
    source_sha: str,
    target: str,
    candidate_sha256: str,
) -> None:
    """Writes one standard behavior manifest for `scenario` to `destination`,
    but only when `part_dirs` hold every part 1..`count` exactly once, each a
    passing behavior part of this shard, source, target and candidate digest,
    with one full identity. Any other input fails before `destination` is
    made. Its `combined_parts` lists each part in order, with the SHA-256 of
    its manifest, for audit."""
    if isinstance(count, bool) or not isinstance(count, int) or not 1 <= count <= behavior_parts.MAX_SAFE_INTEGER:
        raise PgsoError("behavior part count must be a positive integer")
    if not is_scenario_name(scenario):
        raise PgsoError(f"scenario name is invalid: {scenario!r}")
    if not isinstance(shard_id, str) or not shard_id:
        raise PgsoError("shard ID must be a nonempty string")
    if not isinstance(candidate_sha256, str) or re.fullmatch(r"[0-9a-f]{64}", candidate_sha256) is None:
        raise PgsoError("candidate digest must be a SHA-256 hex digest")
    folders = tuple(pathlib.Path(folder) for folder in part_dirs)
    if len(folders) != count:
        raise PgsoError(f"{scenario}: expected {count} part folders, got {len(folders)}")

    proofs: dict[int, _BehaviorProof] = {}
    for folder in folders:
        proof = _load_behavior_proof(
            folder,
            scenario=scenario,
            count=count,
            shard_id=shard_id,
            source_sha=source_sha,
            target=target,
            candidate_sha256=candidate_sha256,
        )
        if proof.part.index in proofs:
            raise PgsoError(f"duplicate behavior part {proof.part.selector}: {scenario}")
        proofs[proof.part.index] = proof
    missing = [f"{index}/{count}" for index in range(1, count + 1) if index not in proofs]
    if missing:
        raise PgsoError("missing behavior part: " + ", ".join(missing))

    ordered = [proofs[index] for index in range(1, count + 1)]
    reference = ordered[0].identity
    test_file = ordered[0].test_file
    evidence: list[dict[str, object]] = []
    for proof in ordered:
        if proof.test_file != test_file:
            raise PgsoError(f"behavior part {proof.part.selector} test file does not match")
        view = {**proof.document, "phase": "behavior"}
        aggregated = aggregate_scenario_shards(
            [view],
            phase="behavior",
            expected_names=(scenario,),
            expected_identity=reference,
            expected_artifact_sha256=candidate_sha256,
        )
        item = aggregated["results"][0]
        elapsed = _part_duration(item.get("elapsed_seconds"), f"behavior part {proof.part.selector} elapsed time")
        raw_profiles = item.get("raw_profiles")
        if isinstance(raw_profiles, bool) or not isinstance(raw_profiles, int) or raw_profiles < 0:
            raise PgsoError(f"behavior part {proof.part.selector} raw profile count is invalid")
        evidence.append(
            {
                "index": proof.part.index,
                "selector": proof.part.selector,
                "shard_id": shard_id,
                "status": "passed",
                "manifest_sha256": proof.manifest_sha256,
                "elapsed_seconds": elapsed,
                "raw_profiles": raw_profiles,
                "merged_raw_profiles": aggregated["merged_raw_profiles"],
            }
        )

    combined = {
        "schema_version": 1,
        "status": "passed",
        "phase": "behavior",
        "shard_id": shard_id,
        "identity": dataclasses.asdict(reference),
        "artifact_sha256": candidate_sha256,
        "assigned_scenarios": [scenario],
        "result": {
            "passed": 1,
            "skipped": 0,
            "failed": 0,
            "merged_raw_profiles": sum(item["merged_raw_profiles"] for item in evidence),
            "results": [
                {
                    "name": scenario,
                    "status": "passed",
                    "elapsed_seconds": sum(item["elapsed_seconds"] for item in evidence),
                    "raw_profiles": sum(item["raw_profiles"] for item in evidence),
                    "error": None,
                }
            ],
        },
        "combined_parts": {
            "scenario": scenario,
            "count": count,
            "test_file": test_file,
            "evidence": evidence,
        },
    }
    aggregate_scenario_shards(
        [combined],
        phase="behavior",
        expected_names=(scenario,),
        expected_identity=reference,
        expected_artifact_sha256=candidate_sha256,
    )
    folder = _fresh_directory(destination)
    _write_json(folder / "manifest.json", combined)


def aggregate_measurement_shards(
    documents: Sequence[Mapping[str, object]],
    *,
    phase: str,
    expected_names: Sequence[str],
    expected_identity: BuildIdentity,
    expected_artifact_sha256: str,
    expected_profile_linkage: Mapping[str, Mapping[str, object]] | None = None,
) -> list[dict[str, object]]:
    if not documents:
        raise PgsoError(f"no {phase} measurement evidence found")
    expected = tuple(expected_names)
    if len(expected) != len(set(expected)):
        raise PgsoError(f"expected {phase} measurements contain duplicates")
    if expected_profile_linkage is not None and set(expected_profile_linkage) != set(
        expected
    ):
        raise PgsoError(f"expected {phase} profile linkage is incomplete")
    measurements: dict[str, Mapping[str, object]] = {}
    shard_ids: set[str] = set()
    for raw_document in documents:
        document = _mapping(raw_document, f"{phase} measurement evidence")
        if document.get("schema_version") != 1:
            raise PgsoError(f"unsupported {phase} measurement schema")
        if document.get("phase") != phase:
            raise PgsoError(f"unexpected measurement phase: {document.get('phase')!r}")
        if document.get("status") != "passed":
            raise PgsoError(f"{phase} measurement shard did not pass")
        shard_id = document.get("shard_id")
        if not isinstance(shard_id, str) or not shard_id:
            raise PgsoError(f"{phase} measurement shard ID is invalid")
        if shard_id in shard_ids:
            raise PgsoError(f"duplicate {phase} measurement shard ID: {shard_id}")
        shard_ids.add(shard_id)
        verify_identity(expected_identity, identity_from_mapping(document.get("identity")))
        if document.get("artifact_sha256") != expected_artifact_sha256:
            raise PgsoError(f"{phase} measurement artifact hash mismatch: {shard_id}")
        measurement = _mapping(
            document.get("measurement"),
            f"{phase} measurement",
        )
        name = measurement.get("name")
        if not isinstance(name, str) or not name:
            raise PgsoError(f"{phase} measurement name is invalid")
        if name in measurements:
            raise PgsoError(f"duplicate {phase} measurement: {name}")
        if measurement.get("passed") is not True:
            raise PgsoError(f"{phase} measurement failed: {name}")
        if phase == "startup":
            required_samples = TAIL_SAMPLES
        elif phase == "interactive":
            required_samples = interactive_workload_samples(name)
        else:
            required_samples = heavy_workload_samples(name)
        if measurement.get("requested_samples") != required_samples:
            raise PgsoError(
                f"{phase} measurement requires exactly {required_samples} samples: {name}"
            )
        for sample_label in ("control_samples", "candidate_samples"):
            samples = measurement.get(sample_label)
            if not isinstance(samples, list) or len(samples) != required_samples:
                raise PgsoError(
                    f"{phase} measurement requires exactly {required_samples} samples: {name}"
                )
        if (
            measurement.get("control_failures") != 0
            or measurement.get("candidate_failures") != 0
            or measurement.get("errors") != []
        ):
            raise PgsoError(f"{phase} measurement contains execution failures: {name}")
        comparison = _mapping(
            measurement.get("comparison"),
            f"{phase} measurement comparison",
        )
        if comparison.get("passed") is not True:
            raise PgsoError(f"{phase} measurement comparison failed: {name}")
        if expected_profile_linkage is not None:
            linkage = _mapping(
                document.get("profile_linkage"),
                f"{phase} profile linkage",
            )
            if dict(linkage) != dict(expected_profile_linkage[name]):
                raise PgsoError(f"{phase} profile linkage mismatch: {name}")
        measurements[name] = measurement

    missing = sorted(set(expected) - set(measurements))
    if missing:
        raise PgsoError(f"missing {phase} measurement: " + ", ".join(missing))
    unexpected = sorted(set(measurements) - set(expected))
    if unexpected:
        raise PgsoError(f"unexpected {phase} measurement: " + ", ".join(unexpected))
    return [dict(measurements[name]) for name in expected]


def _write_json(path: pathlib.Path, payload: Mapping[str, object]) -> None:
    write_text_replacing(path, json.dumps(payload, indent=2, sort_keys=True) + "\n", path.name)


def _read_json(path: pathlib.Path, label: str) -> Mapping[str, object]:
    try:
        # A file in a folder without search permission is an error that
        # names it, not a missing one (`checked_is_file`).
        if not checked_is_file(path):
            raise PgsoError(f"{label} does not exist: {path}")
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        # JSONDecodeError, UnicodeDecodeError and the digit limit on long integers are ValueErrors.
        raise PgsoError(f"could not read {label}: {error}") from error
    return _mapping(payload, label)


def _fresh_directory(path: pathlib.Path) -> pathlib.Path:
    path = resolved(path, "output directory")
    try:
        # exists() is False on Python 3.14 for a path it cannot check.
        found = present(path)
    except OSError as error:
        raise PgsoError(f"could not read output directory: {path_error(path, error)}") from error
    try:
        if found:
            if not path.is_dir():
                raise PgsoError(f"output is not a directory: {path}")
            if any(path.iterdir()):
                raise PgsoError(f"output directory is not empty: {path}")
        path.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        # A folder that cannot be listed or made is an error that names it,
        # as __main__.ensure_fresh_output gives, not only the command's net.
        raise PgsoError(f"could not prepare output directory: {display(str(path))}: {error.strerror or error}") from error
    return path


def _copy_seed_control_link(seed_logs: pathlib.Path, logs: pathlib.Path) -> None:
    """Linux links the candidate by replaying the seed control's link, which
    names the seed's C runtime and libc by path and checks their hashes. A
    seed with no record has none to copy; a record that cannot be checked or
    read, such as one without read permission, is an error that names it, and
    so is a copy that cannot be written to `logs`, also for a full disk
    (`copy_file`)."""
    control_link = seed_logs / "control-link.json"
    try:
        recorded = checked_is_file(control_link)
    except OSError as error:
        raise PgsoError(f"could not read seed control link record: {path_error(control_link, error)}") from error
    if recorded:
        copy_file(control_link, logs / control_link.name, "seed control link record", "seed control link copy")


def _parse_names(value: str) -> tuple[str, ...]:
    names = tuple(item for item in value.split(",") if item)
    if not names or ",".join(names) != value:
        raise PgsoError("scenario assignment must be comma-separated names")
    if not all(is_scenario_name(name) for name in names):
        raise PgsoError("scenario assignment contains an invalid name")
    return names


def _manifest_evidence(
    manifest: Mapping[str, object],
    *,
    stage: str,
    label: str,
) -> Mapping[str, object]:
    if manifest.get("schema_version") != 1:
        raise PgsoError(f"unsupported {label} schema")
    if manifest.get("status") != "passed" or manifest.get("stage") != stage:
        raise PgsoError(f"{label} is not a passed {stage} artifact")
    return _mapping(manifest.get("evidence"), f"{label} evidence")


def _require_hash(path: pathlib.Path, expected: object, label: str) -> str:
    if not isinstance(expected, str) or len(expected) != 64:
        raise PgsoError(f"{label} has an invalid expected hash")
    try:
        # A file in a folder without search permission, or one that cannot
        # be read for its hash, is an error that names it.
        missing = not checked_is_file(path) or path.stat().st_size == 0
        actual = "" if missing else sha256_file(path)
    except OSError as error:
        raise PgsoError(f"could not read {label}: {display(str(path))}: {error.strerror or error}") from error
    if missing:
        raise PgsoError(f"{label} is missing or empty: {path}")
    if actual != expected:
        raise PgsoError(f"{label} hash mismatch: expected {expected}, got {actual}")
    return actual


def _checkout_sha(log_dir: pathlib.Path) -> str:
    result = run_checked(
        git_command(REPO_ROOT, "rev-parse", "HEAD"),
        cwd=REPO_ROOT,
        env=clean_git_environment(),
        timeout_s=60,
        log_path=log_dir / "source-sha.json",
        require_empty_stderr=True,
    )
    return result.stdout.strip()


def _validate_checkout(
    identity: BuildIdentity,
    corpus: Corpus,
    log_dir: pathlib.Path,
) -> None:
    if _checkout_sha(log_dir) != identity.source_sha:
        raise PgsoError("distributed job source SHA does not match seed identity")
    if corpus.manifest_sha256 != identity.corpus_sha256:
        raise PgsoError("distributed job corpus hash does not match seed identity")
    status = run_checked(
        git_command(REPO_ROOT, "status", "--porcelain", "--untracked-files=no"),
        cwd=REPO_ROOT,
        env=clean_git_environment(),
        timeout_s=60,
        log_path=log_dir / "source-status.json",
        require_empty_stderr=True,
    )
    if status.stdout:
        raise PgsoError("distributed job has tracked source changes")


def _validate_toolchain(identity: BuildIdentity, toolchain: Toolchain) -> None:
    actual = dataclasses.replace(
        identity,
        target=toolchain.target,
        host_arch=toolchain.host_arch,
        zig_version=toolchain.zig_version,
        llvm_version=toolchain.llvm_version,
    )
    verify_identity(identity, actual)


def shard_startup_scenarios(
    platform_scenarios: Sequence[str],
    assigned: Sequence[str],
) -> tuple[str, ...]:
    """The platform's startup scenarios that this training shard runs."""
    return tuple(name for name in platform_scenarios if name in assigned)


def collect_startup_profiles(
    manifest_paths: Sequence[pathlib.Path],
    documents: Sequence[Mapping[str, object]],
    expected_names: Sequence[str],
    destination: pathlib.Path,
) -> dict[str, str]:
    """Copy each startup scenario's profile from the training shard that ran it.

    Every expected scenario must come from exactly one shard and match the
    hash that shard recorded. Returns each profile's SHA-256 by scenario name.
    """
    found: dict[str, tuple[pathlib.Path, str]] = {}
    for manifest_path, document in zip(manifest_paths, documents, strict=True):
        recorded = _mapping(
            document.get("startup_profiles", {}),
            "training shard startup profiles",
        )
        for name, digest in recorded.items():
            if name not in expected_names:
                raise PgsoError(f"unexpected startup profile: {name}")
            if name in found:
                raise PgsoError(f"duplicate startup profile: {name}")
            profile = manifest_path.parent / "profiles" / "startup" / f"{name}.profdata"
            found[name] = profile, _require_hash(profile, digest, f"{name} startup profile")
    missing = sorted(set(expected_names) - set(found))
    if missing:
        raise PgsoError("missing startup profile: " + ", ".join(missing))
    make_folder(destination, "startup profile folder")
    for name, (profile, _digest) in found.items():
        copy_file(profile, destination / f"{name}.profdata", f"{name} startup profile", f"{name} startup profile copy")
    return {name: found[name][1] for name in expected_names}


def _require_version(
    command: str,
    expected: str,
    label: str,
    log: pathlib.Path,
) -> pathlib.Path:
    executable = resolve_executable(command, "runtime executable", label)
    result = run_checked(
        (str(executable), "--version") if label != "tmux" else (str(executable), "-V"),
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        timeout_s=30,
        log_path=log,
        require_empty_stderr=True,
    )
    if expected and result.stdout.strip() != expected:
        raise PgsoError(
            f"{label} version mismatch: expected {expected}, "
            f"got {result.stdout.strip()}"
        )
    return executable


def _load_seed(
    seed_dir: pathlib.Path,
    corpus: Corpus,
    log_dir: pathlib.Path,
) -> tuple[PipelinePaths, Mapping[str, object], BuildIdentity]:
    paths = PipelinePaths.open(seed_dir)
    manifest = _read_json(paths.root / "manifest.json", "seed manifest")
    evidence = _manifest_evidence(
        manifest,
        stage="build-complete",
        label="seed manifest",
    )
    identity = identity_from_mapping(evidence.get("identity"))
    validate_seed_identity(identity)
    _validate_checkout(identity, corpus, log_dir)
    _require_hash(paths.bitcode, identity.bitcode_sha256, "seed bitcode")
    control = _mapping(evidence.get("control"), "seed control evidence")
    _require_hash(paths.control_binary, control.get("sha256"), "seed control binary")
    instrumented = _mapping(
        evidence.get("instrumented"),
        "seed instrumented evidence",
    )
    _require_hash(
        paths.instrumented_binary,
        instrumented.get("sha256"),
        "seed instrumented binary",
    )
    profile = _mapping(
        instrumented.get("smoke_profile"),
        "seed smoke profile evidence",
    )
    _require_hash(paths.merged_profile, profile.get("sha256"), "seed smoke profile")
    return paths, evidence, identity


BENCHMARK_SELECTORS = tuple(plan.selector for plan in BENCHMARK_PLANS)


def _benchmark_plan(selector: str) -> BenchmarkPlan:
    for plan in BENCHMARK_PLANS:
        if plan.selector == selector:
            return plan
    raise PgsoError(f"unknown benchmark selector: {selector}")


def _validate_benchmark_identity(
    raw_identity: object,
    expected_identity: BuildIdentity,
    label: str,
) -> None:
    actual = _mapping(raw_identity, f"{label} identity")
    for field in ("source_sha", "target", "host_arch", "zig_version", "llvm_version"):
        expected_value = getattr(expected_identity, field)
        if actual.get(field) != expected_value:
            raise PgsoError(
                f"{label} {field} mismatch: expected {expected_value!r}, got {actual.get(field)!r}"
            )


def _load_candidate(
    candidate_dir: pathlib.Path,
    corpus: Corpus,
    log_dir: pathlib.Path,
    *,
    require_relinked_benchmarks: bool = True,
) -> tuple[PipelinePaths, Mapping[str, object], BuildIdentity, str]:
    paths = PipelinePaths.open(candidate_dir)
    manifest = _read_json(paths.root / "manifest.json", "candidate manifest")
    evidence = _manifest_evidence(
        manifest,
        stage="candidate-complete",
        label="candidate manifest",
    )
    identity = identity_from_mapping(evidence.get("identity"))
    _validate_checkout(identity, corpus, log_dir)
    artifacts = _mapping(evidence.get("artifacts"), "candidate artifacts")
    candidate = _mapping(artifacts.get("candidate"), "candidate artifact")
    candidate_hash = _require_hash(
        paths.candidate_binary,
        candidate.get("sha256"),
        "candidate binary",
    )
    control = _mapping(artifacts.get("control"), "control artifact")
    _require_hash(paths.control_binary, control.get("sha256"), "control binary")
    profile = _mapping(evidence.get("profile"), "candidate profile evidence")
    _require_hash(paths.merged_profile, profile.get("sha256"), "production profile")
    if require_relinked_benchmarks:
        _load_prebuilt_benchmark_pairs(paths, evidence)
    return paths, evidence, identity, candidate_hash


def _load_benchmark_seeds(
    benchmarks_dir: pathlib.Path,
    expected_identity: BuildIdentity,
) -> dict[str, BenchmarkPair]:
    manifest_paths = _artifact_document_paths(benchmarks_dir)
    pairs: dict[str, BenchmarkPair] = {}
    for manifest_path in manifest_paths:
        document = _read_json(manifest_path, "benchmark seed manifest")
        if document.get("status") != "passed" or document.get("stage") != "benchmark-seed-complete":
            raise PgsoError(f"benchmark seed did not pass: {manifest_path}")
        selector = document.get("selector")
        if not isinstance(selector, str):
            raise PgsoError(f"benchmark seed is missing selector: {manifest_path}")
        plan = _benchmark_plan(selector)
        if selector in pairs:
            raise PgsoError(f"duplicate benchmark seed manifest: {selector}")
        if document.get("profile_module") != plan.profile_module:
            raise PgsoError(f"benchmark seed profile module mismatch: {selector}")
        _validate_benchmark_identity(document.get("identity"), expected_identity, f"{selector} benchmark seed")
        pair_paths = PipelinePaths.open(
            manifest_path.parent / "heavy" / selector,
            selector=selector,
        )
        control_binary = pair_paths.root / "external-control" / plan.profile_module
        bitcode_sha256 = _require_hash(
            pair_paths.bitcode,
            document.get("bitcode_sha256"),
            f"{selector} benchmark bitcode",
        )
        _require_hash(
            control_binary,
            document.get("control_sha256"),
            f"{selector} benchmark control",
        )
        _require_hash(
            pair_paths.merged_profile,
            document.get("benchmark_profile_sha256"),
            f"{selector} benchmark profile",
        )
        _require_hash(
            pair_paths.profile_use_ir,
            document.get("profile_use_ir_sha256"),
            f"{selector} benchmark profile-use IR",
        )
        merged_raw_profiles = document.get("merged_raw_profiles")
        if isinstance(merged_raw_profiles, bool) or not isinstance(merged_raw_profiles, int) or merged_raw_profiles < 1:
            raise PgsoError(f"invalid benchmark raw profile count: {selector}")
        pairs[selector] = BenchmarkPair(
            selector=selector,
            control_binary=control_binary,
            candidate_binary=pair_paths.candidate_binary,
            bitcode_sha256=bitcode_sha256,
            merged_raw_profiles=merged_raw_profiles,
            merged_profile=pair_paths.merged_profile,
            profile_use_ir=pair_paths.profile_use_ir,
            bitcode=pair_paths.bitcode,
        )
    missing = [plan.selector for plan in BENCHMARK_PLANS if plan.selector not in pairs]
    if missing:
        raise PgsoError(f"missing benchmark seed manifest(s): {', '.join(missing)}")
    return {plan.selector: pairs[plan.selector] for plan in BENCHMARK_PLANS}


def _load_single_benchmark_seed(
    benchmark_dir: pathlib.Path,
    selector: str,
    expected_identity: BuildIdentity,
) -> tuple[BenchmarkPair, PipelinePaths]:
    plan = _benchmark_plan(selector)
    manifest_paths = _artifact_document_paths(benchmark_dir)
    matched: tuple[pathlib.Path, Mapping[str, object]] | None = None
    for manifest_path in manifest_paths:
        document = _read_json(manifest_path, "benchmark seed manifest")
        if document.get("selector") != selector:
            continue
        if matched is not None:
            raise PgsoError(f"duplicate benchmark seed manifest: {selector}")
        matched = (manifest_path, document)
    if matched is None:
        raise PgsoError(f"missing benchmark seed manifest: {selector}")
    manifest_path, document = matched
    if document.get("status") != "passed" or document.get("stage") != "benchmark-seed-complete":
        raise PgsoError(f"benchmark seed did not pass: {selector}")
    if document.get("profile_module") != plan.profile_module:
        raise PgsoError(f"benchmark seed profile module mismatch: {selector}")
    _validate_benchmark_identity(document.get("identity"), expected_identity, f"{selector} benchmark seed")
    pair_paths = PipelinePaths.open(
        manifest_path.parent / "heavy" / selector,
        selector=selector,
    )
    control_binary = pair_paths.root / "external-control" / plan.profile_module
    bitcode_sha256 = _require_hash(
        pair_paths.bitcode,
        document.get("bitcode_sha256"),
        f"{selector} benchmark bitcode",
    )
    _require_hash(
        control_binary,
        document.get("control_sha256"),
        f"{selector} benchmark control",
    )
    _require_hash(
        pair_paths.merged_profile,
        document.get("benchmark_profile_sha256"),
        f"{selector} benchmark profile",
    )
    _require_hash(
        pair_paths.profile_use_ir,
        document.get("profile_use_ir_sha256"),
        f"{selector} benchmark profile-use IR",
    )
    merged_raw_profiles = document.get("merged_raw_profiles")
    if isinstance(merged_raw_profiles, bool) or not isinstance(merged_raw_profiles, int) or merged_raw_profiles < 1:
        raise PgsoError(f"invalid benchmark raw profile count: {selector}")
    pair = BenchmarkPair(
        selector=selector,
        control_binary=control_binary,
        candidate_binary=pair_paths.candidate_binary,
        bitcode_sha256=bitcode_sha256,
        merged_raw_profiles=merged_raw_profiles,
        merged_profile=pair_paths.merged_profile,
        profile_use_ir=pair_paths.profile_use_ir,
        bitcode=pair_paths.bitcode,
    )
    return pair, pair_paths


def _load_relinked_benchmark_documents(
    relinks_dir: pathlib.Path,
) -> dict[str, tuple[pathlib.Path, Mapping[str, object]]]:
    manifest_paths = _artifact_document_paths(relinks_dir)
    loaded: dict[str, tuple[pathlib.Path, Mapping[str, object]]] = {}
    for manifest_path in manifest_paths:
        document = _read_json(manifest_path, "benchmark relink manifest")
        if document.get("status") != "passed" or document.get("stage") != "benchmark-relink-complete":
            raise PgsoError(f"benchmark relink did not pass: {manifest_path}")
        selector = document.get("selector")
        if not isinstance(selector, str):
            raise PgsoError(f"benchmark relink is missing selector: {manifest_path}")
        _benchmark_plan(selector)
        if selector in loaded:
            raise PgsoError(f"duplicate benchmark relink manifest: {selector}")
        loaded[selector] = (manifest_path, document)
    missing = [plan.selector for plan in BENCHMARK_PLANS if plan.selector not in loaded]
    if missing:
        raise PgsoError(f"missing benchmark relink manifest(s): {', '.join(missing)}")
    return loaded


def _expected_benchmark_function_names(
    evidence: Mapping[str, object],
    plan: BenchmarkPlan,
    function_modes: Mapping[str, object],
) -> set[str]:
    """Return the expected benchmark-side function names for `plan`."""
    raw_source_names = evidence.get("supplement_source_function_names")
    if raw_source_names is not None:
        if not isinstance(raw_source_names, list):
            raise PgsoError(f"benchmark candidate functions are invalid: {plan.selector}")
        if raw_source_names:
            if len(raw_source_names) != len(function_modes) or not all(
                isinstance(n, str) and n for n in raw_source_names
            ):
                raise PgsoError(f"benchmark candidate functions are invalid: {plan.selector}")
            prefix = f"{plan.profile_module};"
            if any(not n.startswith(prefix) for n in raw_source_names):
                raise PgsoError(f"benchmark candidate functions are invalid: {plan.selector}")
            return {n[len(prefix) :] for n in raw_source_names}
    return set(function_modes)


def _merge_relinked_benchmark_supplements(
    cand_supplements: Mapping[str, object],
    relinks_dir: pathlib.Path,
    *,
    expected_identity: BuildIdentity,
    expected_candidate_sha256: str,
    expected_production_profile_sha256: str,
) -> tuple[dict[str, dict[str, object]], dict[str, Mapping[str, object]]]:
    relinks = _load_relinked_benchmark_documents(relinks_dir)
    merged: dict[str, dict[str, object]] = {}
    cold_pre_heavy: dict[str, Mapping[str, object]] = {}
    for plan in BENCHMARK_PLANS:
        cand_entry = _mapping(
            cand_supplements.get(plan.selector),
            f"{plan.selector} candidate profile supplement",
        )
        _manifest_path, relink = relinks[plan.selector]
        relink_identity = identity_from_mapping(relink.get("identity"))
        if relink_identity != expected_identity:
            raise PgsoError(f"{plan.selector} benchmark relink identity mismatch")
        if relink.get("artifact_sha256") != expected_candidate_sha256:
            raise PgsoError(f"{plan.selector} benchmark relink candidate artifact mismatch")
        if relink.get("production_profile_sha256") != expected_production_profile_sha256:
            raise PgsoError(f"{plan.selector} benchmark relink production profile mismatch")
        if relink.get("profile_module") != plan.profile_module:
            raise PgsoError(f"{plan.selector} benchmark relink profile module mismatch")
        for key in (
            "profile_module",
            "bitcode_sha256",
            "merged_raw_profiles",
            "benchmark_profile_sha256",
            "control_sha256",
            "supplement_sha256",
            "normalized_counter_total",
        ):
            if relink.get(key) != cand_entry.get(key):
                raise PgsoError(f"{plan.selector} benchmark relink {key} mismatch")
        function_modes = _mapping(cand_entry.get("functions"), f"{plan.selector} supplement functions")
        benchmark_modes = _mapping(
            relink.get("benchmark_functions"),
            f"{plan.selector} benchmark function modes",
        )
        if not function_modes or any(
            mode not in ("speed", "optimized_away") for mode in function_modes.values()
        ):
            raise PgsoError(f"benchmark profile functions are invalid: {plan.selector}")
        expected_benchmark_names = _expected_benchmark_function_names(
            cand_entry,
            plan,
            function_modes,
        )
        if set(benchmark_modes) != expected_benchmark_names or any(
            mode not in ("speed", "optimized_away") for mode in benchmark_modes.values()
        ):
            raise PgsoError(f"benchmark candidate functions are invalid: {plan.selector}")
        entry = {
            "profile_module": plan.profile_module,
            "bitcode_sha256": cand_entry["bitcode_sha256"],
            "merged_raw_profiles": cand_entry["merged_raw_profiles"],
            "benchmark_profile_sha256": cand_entry["benchmark_profile_sha256"],
            "candidate_profile_sha256": relink.get("candidate_profile_sha256"),
            "mapped_profile_sha256": relink.get("mapped_profile_sha256"),
            "mapped_compatible_functions": relink.get("mapped_compatible_functions"),
            "mapped_counter_total": relink.get("mapped_counter_total"),
            "control_sha256": cand_entry["control_sha256"],
            "candidate_sha256": relink.get("candidate_sha256"),
            "supplement_sha256": cand_entry["supplement_sha256"],
            "normalized_counter_total": cand_entry["normalized_counter_total"],
            "functions": dict(function_modes),
            "benchmark_functions": dict(benchmark_modes),
        }
        for names_key in ("supplement_function_names", "supplement_source_function_names"):
            raw_list = cand_entry.get(names_key)
            if isinstance(raw_list, list):
                entry[names_key] = list(raw_list)
        for hash_key in ("candidate_profile_sha256", "mapped_profile_sha256", "candidate_sha256"):
            val = entry[hash_key]
            if not isinstance(val, str) or not val:
                raise PgsoError(f"{plan.selector} benchmark relink is missing {hash_key}")
        merged[plan.selector] = entry
        cpm = relink.get("cold_pre_minsize")
        if isinstance(cpm, Mapping):
            cold_pre_heavy[plan.selector] = dict(cpm)
    return merged, cold_pre_heavy


def _load_prebuilt_benchmark_pairs(
    candidate_paths: PipelinePaths,
    candidate_evidence: Mapping[str, object],
    *,
    benchmarks_dir: pathlib.Path | None = None,
    expected_identity: BuildIdentity | None = None,
    expected_candidate_sha256: str | None = None,
) -> tuple[dict[str, BenchmarkPair], Mapping[str, object]]:
    profile = _mapping(
        candidate_evidence.get("profile"),
        "candidate profile evidence",
    )
    supplements = _mapping(
        profile.get("supplements"),
        "candidate profile supplements",
    )
    pair_roots: dict[str, pathlib.Path] = {}
    if benchmarks_dir is not None:
        if expected_identity is None or expected_candidate_sha256 is None:
            raise PgsoError("relinked benchmark verification requires candidate identity and hash")
        merged_supplements, _cpm = _merge_relinked_benchmark_supplements(
            supplements,
            benchmarks_dir,
            expected_identity=expected_identity,
            expected_candidate_sha256=expected_candidate_sha256,
            expected_production_profile_sha256=str(profile.get("sha256")),
        )
        relinks = _load_relinked_benchmark_documents(benchmarks_dir)
        for plan in BENCHMARK_PLANS:
            pair_roots[plan.selector] = relinks[plan.selector][0].parent / "heavy" / plan.selector
        supplements = merged_supplements
    else:
        for plan in BENCHMARK_PLANS:
            pair_roots[plan.selector] = candidate_paths.root / "heavy" / plan.selector
    pairs: dict[str, BenchmarkPair] = {}
    for plan in BENCHMARK_PLANS:
        evidence = _mapping(
            supplements.get(plan.selector),
            f"{plan.selector} profile supplement",
        )
        if evidence.get("profile_module") != plan.profile_module:
            raise PgsoError(
                f"benchmark profile module mismatch: {plan.selector}"
            )
        function_modes = _mapping(
            evidence.get("functions"),
            f"{plan.selector} supplement functions",
        )
        if not function_modes or any(
            mode not in ("speed", "optimized_away")
            for mode in function_modes.values()
        ):
            raise PgsoError(
                f"benchmark profile functions are invalid: {plan.selector}"
            )
        benchmark_modes = _mapping(
            evidence.get("benchmark_functions"),
            f"{plan.selector} benchmark function modes",
        )
        expected_benchmark_names = _expected_benchmark_function_names(
            evidence,
            plan,
            function_modes,
        )
        if set(benchmark_modes) != expected_benchmark_names or any(
            mode not in ("speed", "optimized_away")
            for mode in benchmark_modes.values()
        ):
            raise PgsoError(
                f"benchmark candidate functions are invalid: {plan.selector}"
            )
        pair_paths = PipelinePaths.open(
            pair_roots[plan.selector],
            selector=plan.selector,
        )
        control_binary = (
            pair_paths.root / "external-control" / plan.profile_module
        )
        _require_hash(
            control_binary,
            evidence.get("control_sha256"),
            f"{plan.selector} benchmark control",
        )
        _require_hash(
            pair_paths.candidate_binary,
            evidence.get("candidate_sha256"),
            f"{plan.selector} benchmark candidate",
        )
        _require_hash(
            pair_paths.merged_profile,
            evidence.get("benchmark_profile_sha256"),
            f"{plan.selector} benchmark profile",
        )
        candidate_profile = pair_paths.profiles / "production.profdata"
        _require_hash(
            candidate_profile,
            evidence.get("candidate_profile_sha256"),
            f"{plan.selector} candidate profile",
        )
        mapped_profile_text = pair_paths.profiles / "production.proftext"
        _require_hash(
            mapped_profile_text,
            evidence.get("mapped_profile_sha256"),
            f"{plan.selector} mapped profile",
        )
        supplement_path = (
            candidate_paths.profiles
            / "supplements"
            / f"{plan.selector}.proftext"
        )
        _require_hash(
            supplement_path,
            evidence.get("supplement_sha256"),
            f"{plan.selector} profile supplement",
        )
        bitcode_sha256 = evidence.get("bitcode_sha256")
        merged_raw_profiles = evidence.get("merged_raw_profiles")
        if not isinstance(bitcode_sha256, str) or not isinstance(
            merged_raw_profiles,
            int,
        ):
            raise PgsoError(
                f"benchmark profile identity is invalid: {plan.selector}"
            )
        mapped_functions = evidence.get("mapped_compatible_functions")
        mapped_counter_total = evidence.get("mapped_counter_total")
        if (
            isinstance(mapped_functions, bool)
            or not isinstance(mapped_functions, int)
            or mapped_functions <= 0
            or isinstance(mapped_counter_total, bool)
            or not isinstance(mapped_counter_total, int)
            or mapped_counter_total <= 0
        ):
            raise PgsoError(
                f"mapped benchmark evidence is invalid: {plan.selector}"
            )
        pairs[plan.selector] = BenchmarkPair(
            selector=plan.selector,
            control_binary=control_binary,
            candidate_binary=pair_paths.candidate_binary,
            bitcode_sha256=bitcode_sha256,
            merged_raw_profiles=merged_raw_profiles,
            merged_profile=pair_paths.merged_profile,
            profile_use_ir=pair_paths.profile_use_ir,
            candidate_profile=candidate_profile,
        )
    return pairs, supplements


def _artifact_document_paths(
    root: pathlib.Path,
    filename: str = "manifest.json",
) -> tuple[pathlib.Path, ...]:
    try:
        return _artifact_documents_under(root, filename)
    except OSError as error:
        # A shard folder that cannot be listed, or one in a folder without
        # search permission, is an error that names the artifacts' root and
        # the folder that failed.
        raise PgsoError(f"could not read shard artifacts under {path_error(root, error)}") from error


def _documents_in(directory: pathlib.Path, filename: str) -> tuple[pathlib.Path, ...]:
    """Every entry named `filename` in `directory` and the folders under it,
    as `directory.glob(f"**/{filename}")` finds them: hidden folders count,
    and a symlinked folder is not entered. Path.glob skips a folder that it
    cannot list without a word, so a locked shard was dropped and failed
    later as a missing scenario; this walk raises that folder's OSError."""

    def stop(error: OSError) -> None:
        raise error

    found = []
    for folder, folders, files in os.walk(directory, onerror=stop):
        if filename in files or filename in folders:
            found.append(pathlib.Path(folder) / filename)
    return tuple(found)


def _root_document(direct: pathlib.Path) -> bool:
    """Whether the shard root holds its own document. A link to a file counts,
    as it did with `is_file()`; a link that loops, like a dangling one, is a
    stray link and not a document, not an error (`checked_is_file` raises for
    it). Any other failure, such as a locked folder, raises."""
    try:
        return checked_is_file(direct)
    except OSError as error:
        if error.errno == errno.ELOOP and direct.is_symlink():
            return False
        raise


def _artifact_documents_under(root: pathlib.Path, filename: str) -> tuple[pathlib.Path, ...]:
    # Every check here raises for a folder it cannot search (`checked_is_dir`),
    # so a shard is not called missing or dropped for it on Python 3.14.
    if not checked_is_dir(root):
        raise PgsoError(f"no shard manifests found under {root}")
    selected: dict[str, tuple[int, pathlib.Path]] = {}
    for entry in sorted(root.iterdir()):
        version = re.fullmatch(r"(.+)-attempt-([0-9]+)", entry.name)
        if version:
            name, attempt = version.group(1), int(version.group(2))
            if attempt < 1:
                raise PgsoError(f"invalid artifact attempt: {entry.name}")
        # A link is skipped before its target is checked, so a stray link,
        # even a loop, in the shard root is not a shard and not an error.
        elif not entry.is_symlink() and checked_is_dir(entry):
            name, attempt = entry.name, 0
        else:
            continue
        previous = selected.get(name)
        if previous is not None and previous[0] == attempt:
            raise PgsoError(f"ambiguous artifact attempt: {entry.name}")
        if previous is None or attempt > previous[0]:
            selected[name] = attempt, entry

    direct = root / filename
    paths = [direct] if _root_document(direct) else []
    for attempt, directory in selected.values():
        if attempt and (directory.is_symlink() or not checked_is_dir(directory)):
            raise PgsoError(f"unsafe artifact directory: {directory}")
        documents = _documents_in(directory, filename)
        if attempt and not documents:
            raise PgsoError(f"latest artifact has no {filename}: {directory}")
        paths.extend(documents)
    if not paths:
        raise PgsoError(f"no shard manifests found under {root}")
    return tuple(sorted(paths))


def _load_documents(
    root: pathlib.Path,
    filename: str = "manifest.json",
) -> tuple[Mapping[str, object], ...]:
    return tuple(
        _read_json(path, "shard manifest")
        for path in _artifact_document_paths(root, filename)
    )


def run_plan(
    phase: str,
    target: str,
    corpus_path: pathlib.Path,
    weights_path: pathlib.Path,
) -> dict[str, object]:
    if phase not in SHARD_PHASES:
        raise PgsoError(f"unsupported shard plan phase: {phase}")
    if target not in SHARD_COUNTS:
        raise PgsoError(f"unsupported shard plan target: {target}")
    shard_count = SHARD_COUNTS[target][phase]
    weights = load_shard_weights(weights_path)
    if phase == "measure":
        names = measurement_names()
        require_exact_weights(weights.measurements, names, "measurement", weights_path)
        return measure_matrix_payload(
            plan_shards(
                [(name, weights.measurements[name]) for name in names],
                maximum_shards=shard_count,
                prefix=phase,
            )
        )
    corpus = load_corpus(corpus_path, repo_root=REPO_ROOT)
    require_exact_weights(
        weights.scenarios,
        [scenario.name for scenario in (*corpus.candidate_scenarios, *corpus.pr_ci_only_scenarios)],
        "scenario",
        weights_path,
    )
    scenarios = corpus.scenarios if phase == "training" else corpus.candidate_scenarios
    return matrix_payload(
        plan_shards(
            [(scenario.name, weights.scenarios[scenario.name]) for scenario in scenarios],
            maximum_shards=shard_count,
            prefix=phase,
        )
    )


def run_training_shard(arguments: argparse.Namespace) -> pathlib.Path:
    output = _fresh_directory(arguments.output_dir)
    log_dir = output / "logs"
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    seed_paths, seed_evidence, identity = _load_seed(arguments.seed_dir, corpus, log_dir)
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, identity.target)
    _validate_toolchain(identity, toolchain)
    bun = _require_version(
        arguments.bun,
        REQUIRED_BUN_VERSION,
        "Bun",
        log_dir / "bun-version.json",
    )
    _require_version("tmux", "", "tmux", log_dir / "tmux-version.json")
    names = _parse_names(arguments.scenarios)
    selected = select_corpus(corpus, "training", names)
    raw_exclude = getattr(toolchain.platform, "STARTUP_EXCLUDE_SCENARIOS", None)
    startup_profile_scenarios = (
        raw_exclude if isinstance(raw_exclude, tuple) else toolchain.platform.STARTUP_SCENARIOS
    )
    startup_scenarios = shard_startup_scenarios(
        startup_profile_scenarios,
        names,
    )
    startup_profile_dir = output / "profiles" / "startup"
    instrumented = _mapping(
        seed_evidence.get("instrumented"),
        "seed instrumented evidence",
    )
    instrumented_hash = str(instrumented.get("sha256"))
    manifest_path = output / "manifest.json"
    weights = load_shard_weights(arguments.weights).scenarios
    try:
        result = run_shard_scenarios(
            arguments.shard_id,
            selected,
            weights,
            lambda limited: run_corpus(
                limited,
                seed_paths.instrumented_binary,
                output / "profiles" / "raw",
                output / "profile.profdata",
                toolchain=toolchain,
                bun=bun,
                startup_scenarios=startup_scenarios,
                startup_profile_dir=startup_profile_dir,
            ),
        )
        payload: dict[str, object] = {
            "schema_version": 1,
            "status": "passed",
            "phase": "training",
            "shard_id": arguments.shard_id,
            "identity": dataclasses.asdict(identity),
            "artifact_sha256": instrumented_hash,
            "assigned_scenarios": list(names),
            "result": dataclasses.asdict(result),
            "profile_sha256": read_sha256(output / "profile.profdata", "training shard profile"),
            "startup_profiles": {
                name: read_sha256(startup_profile_dir / f"{name}.profdata", "startup profile")
                for name in startup_scenarios
            },
        }
    except CorpusRunError as error:
        payload = {
            "schema_version": 1,
            "status": "failed",
            "phase": "training",
            "shard_id": arguments.shard_id,
            "identity": dataclasses.asdict(identity),
            "artifact_sha256": instrumented_hash,
            "assigned_scenarios": list(names),
            "result": dataclasses.asdict(error.result),
            "error": error_with_notes(error),
        }
        _write_json(manifest_path, payload)
        raise
    _write_json(manifest_path, payload)
    return manifest_path


def run_benchmark_seed(arguments: argparse.Namespace) -> pathlib.Path:
    """Build one heavy benchmark's control, bitcode, training profile, and initial IR."""
    plan = _benchmark_plan(arguments.selector)
    output = _fresh_directory(arguments.output_dir)
    log_dir = output / "driver-logs"
    make_folder(log_dir, "benchmark seed driver log folder")
    target = arguments.target
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, target)
    source_sha = _checkout_sha(log_dir)
    pair = build_benchmark_pair(
        toolchain,
        REPO_ROOT,
        output / "heavy" / plan.selector,
        plan,
    )
    if pair.merged_profile is None or pair.profile_use_ir is None:
        raise PgsoError(f"benchmark seed evidence is incomplete: {plan.selector}")
    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": "benchmark-seed-complete",
        "selector": plan.selector,
        "profile_module": plan.profile_module,
        "identity": {
            "source_sha": source_sha,
            "target": toolchain.target,
            "host_arch": toolchain.host_arch,
            "zig_version": toolchain.zig_version,
            "llvm_version": toolchain.llvm_version,
        },
        "bitcode_sha256": pair.bitcode_sha256,
        "merged_raw_profiles": pair.merged_raw_profiles,
        "control_sha256": read_sha256(pair.control_binary, "benchmark control binary"),
        "benchmark_profile_sha256": read_sha256(pair.merged_profile, "benchmark profile"),
        "profile_use_ir_sha256": read_sha256(pair.profile_use_ir, "benchmark profile-use IR"),
    }
    manifest_path = output / "manifest.json"
    _write_json(manifest_path, payload)
    return manifest_path


def run_benchmark_relink(arguments: argparse.Namespace) -> pathlib.Path:
    """Relink one heavy benchmark with the finalized production profile."""
    plan = _benchmark_plan(arguments.selector)
    output = _fresh_directory(arguments.output_dir)
    log_dir = output / "driver-logs"
    make_folder(log_dir, "benchmark relink driver log folder")
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    candidate_paths, candidate_evidence, identity, candidate_hash = _load_candidate(
        arguments.candidate_dir,
        corpus,
        log_dir,
        require_relinked_benchmarks=False,
    )
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, identity.target)
    _validate_toolchain(identity, toolchain)
    seed_pair, seed_pair_paths = _load_single_benchmark_seed(
        arguments.benchmark_dir,
        plan.selector,
        identity,
    )
    profile = _mapping(candidate_evidence.get("profile"), "candidate profile evidence")
    supplements = _mapping(profile.get("supplements"), "candidate profile supplements")
    cand_entry = _mapping(
        supplements.get(plan.selector),
        f"{plan.selector} candidate profile supplement",
    )
    if cand_entry.get("bitcode_sha256") != seed_pair.bitcode_sha256:
        raise PgsoError(f"{plan.selector} benchmark bitcode hash does not match candidate manifest")
    seed_control_sha = read_sha256(seed_pair.control_binary, "benchmark control binary")
    if cand_entry.get("control_sha256") != seed_control_sha:
        raise PgsoError(f"{plan.selector} benchmark control hash does not match candidate manifest")
    assert seed_pair.merged_profile is not None
    seed_profile_sha = read_sha256(seed_pair.merged_profile, "benchmark profile")
    if cand_entry.get("benchmark_profile_sha256") != seed_profile_sha:
        raise PgsoError(f"{plan.selector} benchmark profile hash does not match candidate manifest")
    supplement_path = candidate_paths.profiles / "supplements" / f"{plan.selector}.proftext"
    supplement_sha = _require_hash(
        supplement_path,
        cand_entry.get("supplement_sha256"),
        f"{plan.selector} profile supplement",
    )
    raw_names = cand_entry.get("supplement_function_names")
    if not isinstance(raw_names, list) or not raw_names or not all(isinstance(n, str) for n in raw_names):
        raise PgsoError(f"{plan.selector} candidate manifest is missing supplement_function_names")
    raw_source_names = cand_entry.get("supplement_source_function_names")
    if raw_source_names is not None:
        if (
            not isinstance(raw_source_names, list)
            or len(raw_source_names) != len(raw_names)
            or not all(isinstance(n, str) for n in raw_source_names)
        ):
            raise PgsoError(f"{plan.selector} candidate manifest has invalid supplement_source_function_names")
        source_function_names = tuple(raw_source_names)
    else:
        source_function_names = ()
    raw_total = cand_entry.get("normalized_counter_total")
    if isinstance(raw_total, bool) or not isinstance(raw_total, int) or raw_total <= 0:
        raise PgsoError(f"{plan.selector} candidate manifest has invalid normalized_counter_total")

    # Stage the verified seed bitcode, control binary, and benchmark profile into the output folder.
    pair_paths = PipelinePaths.create(output / "heavy" / plan.selector, selector=plan.selector)
    copy_file(seed_pair_paths.bitcode, pair_paths.bitcode, "benchmark seed bitcode", "benchmark relink bitcode")
    control_dst = pair_paths.root / "external-control" / plan.profile_module
    make_folder(control_dst.parent, "benchmark external-control folder")
    copy_executable(seed_pair.control_binary, control_dst, "benchmark control binary", "relink control binary")
    copy_file(seed_pair.merged_profile, pair_paths.merged_profile, "benchmark profile", "relink benchmark profile")

    linked_in = ProfileLinkedBenchmark(
        pair=BenchmarkPair(
            selector=plan.selector,
            control_binary=control_dst,
            candidate_binary=pair_paths.candidate_binary,
            bitcode_sha256=seed_pair.bitcode_sha256,
            merged_raw_profiles=seed_pair.merged_raw_profiles,
            merged_profile=pair_paths.merged_profile,
            profile_use_ir=pair_paths.profile_use_ir,
            bitcode=pair_paths.bitcode,
        ),
        supplement_path=supplement_path,
        supplement=ProfileSupplement(
            text=read_text(supplement_path, "profile supplement"),
            function_names=tuple(raw_names),
            total_counter_value=raw_total,
            source_function_names=source_function_names,
        ),
    )
    relinked = relink_profile_linked_benchmark(
        toolchain,
        candidate_paths,
        plan,
        linked_in,
        pair_root=pair_paths.root,
        require_production_bitcode=False,
    )
    relinked_pair = relinked.pair
    if (
        relinked_pair.candidate_profile is None
        or relinked_pair.profile_use_ir is None
        or relinked.mapped_profile_text is None
        or relinked.mapped_profile is None
    ):
        raise PgsoError(f"benchmark relink evidence is incomplete: {plan.selector}")

    benchmark_profile_names = relinked.supplement.source_function_names or tuple(
        f"{plan.profile_module};{name.removeprefix('fx;')}"
        for name in relinked.supplement.function_names
    )
    benchmark_modes = verify_supplement_functions(
        read_text(relinked_pair.profile_use_ir, "benchmark profile-use IR", errors="replace"),
        benchmark_profile_names,
        production_module=plan.profile_module,
    )
    cold_pre_summary = summarize_cold_pre_minsize_evidence(
        pair_paths.logs,
    )
    cold_pre_entry = cold_pre_summary.get("fx")
    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": "benchmark-relink-complete",
        "selector": plan.selector,
        "profile_module": plan.profile_module,
        "identity": dataclasses.asdict(identity),
        "artifact_sha256": candidate_hash,
        "production_profile_sha256": str(profile.get("sha256")),
        "bitcode_sha256": relinked_pair.bitcode_sha256,
        "merged_raw_profiles": relinked_pair.merged_raw_profiles,
        "benchmark_profile_sha256": read_sha256(pair_paths.merged_profile, "benchmark profile"),
        "candidate_profile_sha256": read_sha256(relinked_pair.candidate_profile, "candidate profile"),
        "mapped_profile_sha256": read_sha256(relinked.mapped_profile_text, "mapped profile text"),
        "mapped_compatible_functions": len(relinked.mapped_profile.compatible_function_names),
        "mapped_counter_total": relinked.mapped_profile.total_counter_value,
        "control_sha256": read_sha256(control_dst, "benchmark control binary"),
        "candidate_sha256": read_sha256(relinked_pair.candidate_binary, "benchmark candidate binary"),
        "supplement_sha256": supplement_sha,
        "normalized_counter_total": raw_total,
        "benchmark_functions": benchmark_modes,
        "cold_pre_minsize": cold_pre_entry,
    }
    manifest_path = output / "manifest.json"
    _write_json(manifest_path, payload)
    return manifest_path


def run_candidate(arguments: argparse.Namespace) -> pathlib.Path:
    output = _fresh_directory(arguments.output_dir)
    paths = PipelinePaths.create(output)
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    seed_paths, seed_evidence, identity = _load_seed(
        arguments.seed_dir,
        corpus,
        paths.logs,
    )
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, identity.target)
    _validate_toolchain(identity, toolchain)
    manifest_paths = _artifact_document_paths(arguments.shards_dir)
    documents = tuple(_read_json(path, "shard manifest") for path in manifest_paths)
    instrumented = _mapping(
        seed_evidence.get("instrumented"),
        "seed instrumented evidence",
    )
    instrumented_hash = str(instrumented.get("sha256"))
    training = aggregate_scenario_shards(
        documents,
        phase="training",
        expected_names=tuple(item.name for item in corpus.scenarios),
        expected_identity=identity,
        expected_artifact_sha256=instrumented_hash,
    )

    make_folder(paths.control_binary.parent, "candidate control binary folder")
    copy_executable(seed_paths.control_binary, paths.control_binary, "seed control binary", "candidate control binary")
    copy_file(seed_paths.merged_profile, paths.merged_profile, "seed merged profile", "candidate merged profile")
    shard_profiles: list[pathlib.Path] = []
    for manifest_path, document in zip(manifest_paths, documents, strict=True):
        profile = manifest_path.parent / "profile.profdata"
        _require_hash(profile, document.get("profile_sha256"), "training shard profile")
        shard_profiles.append(profile)
    merged_count = merge_profile_batch(
        toolchain,
        shard_profiles,
        paths.merged_profile,
        paths.logs / "merge-distributed-profiles.json",
    )
    if merged_count != len(documents):
        raise PgsoError("distributed profile merge count mismatch")
    startup_scenarios = toolchain.platform.STARTUP_SCENARIOS
    raw_exclude = getattr(toolchain.platform, "STARTUP_EXCLUDE_SCENARIOS", None)
    startup_exclude_scenarios = (
        raw_exclude if isinstance(raw_exclude, tuple) else startup_scenarios
    )
    startup_profiles = collect_startup_profiles(
        manifest_paths,
        documents,
        startup_exclude_scenarios,
        paths.startup_profiles,
    )

    _copy_seed_control_link(seed_paths.logs, paths.logs)

    # Zig 0.17 can number anonymous symbols differently on another runner, so
    # rebuilding the same commit is not byte-identical. Profile the seed's
    # verified bitcode, which the training profiles were collected from.
    copy_file(seed_paths.bitcode, paths.bitcode, "seed bitcode", "candidate bitcode")
    _require_hash(paths.bitcode, identity.bitcode_sha256, "candidate bitcode")

    benchmarks_dir = getattr(arguments, "benchmarks_dir", None)
    if benchmarks_dir is not None:
        prebuilt_pairs = _load_benchmark_seeds(benchmarks_dir, identity)
        linked_benchmarks = link_prebuilt_benchmarks(
            toolchain,
            paths,
            prebuilt_pairs,
        )
    else:
        linked_benchmarks = build_profile_linked_benchmarks(
            toolchain,
            REPO_ROOT,
            paths,
        )
    startup_exemption = None
    benchmark_profiles = [linked.pair.merged_profile for linked in linked_benchmarks.values()]
    if not benchmark_profiles or any(profile is None for profile in benchmark_profiles):
        raise PgsoError("benchmark training profile is incomplete")
    if startup_scenarios:
        startup_exemption = exempt_cold_startup_functions(
            toolchain,
            paths,
            identity.bitcode_sha256,
            startup_scenarios,
            benchmark_profiles=benchmark_profiles,
        )
    production_proftext = paths.logs / "production.proftext"
    no_merge_kwargs: dict[str, object] = (
        {"allowed_functions": profiled_function_names(read_text(production_proftext, "production text profile"))}
        if entry_present(production_proftext)
        else {}
    )
    no_merge_functions = collect_no_merge_functions(
        toolchain,
        paths,
        benchmark_profiles=benchmark_profiles,
        startup_scenarios=startup_exclude_scenarios,
        **no_merge_kwargs,
    )
    cold_rodata_exclude = collect_cold_rodata_exclude_functions(
        toolchain,
        paths,
        no_merge_functions=no_merge_functions,
        instrumented_binary=seed_paths.instrumented_binary,
        repo_root=REPO_ROOT,
    )
    control = _mapping(seed_evidence.get("control"), "seed control evidence")
    control_identity = toolchain.platform.control_identity_from_evidence(control)

    def build_and_verify_fx(enable_cold_pre_minsize: bool) -> tuple[object, str]:
        extra_kwargs: dict[str, object] = (
            {}
            if enable_cold_pre_minsize == cold_pre_minsize_enabled(paths.selector)
            else {"enable_cold_pre_minsize": enable_cold_pre_minsize}
        )
        apply_profile(
            toolchain,
            paths,
            identity.bitcode_sha256,
            opt_size_functions=paths.startup_exempt if startup_scenarios else None,
            no_outline_functions=paths.startup_order if startup_scenarios else None,
            no_merge_functions=no_merge_functions,
            cold_rodata_exclude_functions=cold_rodata_exclude,
            **extra_kwargs,
        )
        def link_and_verify(enable_outliner_suffix: bool):
            if enable_outliner_suffix:
                link_candidate(toolchain, paths)
            else:
                link_candidate(toolchain, paths, enable_outliner_suffix=False)
            verified = verify_candidate(toolchain, paths, control_identity)
            if not verified.artifact.preferred_headroom_met:
                raise PgsoError(
                    "candidate meets the hard size ceiling but lacks 0.250 MiB preferred adoption headroom"
                )
            return verified

        verified = run_with_outliner_suffix_fallback(paths, link_and_verify)
        ir_text = read_text(paths.profile_use_ir, "production profile-use IR", errors="replace")
        for linked in linked_benchmarks.values():
            verify_supplement_functions(
                ir_text,
                linked.supplement.function_names,
                production_module="fx",
            )
        return verified, ir_text

    candidate, production_ir = run_with_cold_pre_minsize_fallback(paths, build_and_verify_fx)
    if benchmarks_dir is None:
        linked_benchmarks = relink_profile_linked_benchmarks(
            toolchain,
            paths,
            linked_benchmarks,
        )
        supplement_evidence = profile_linked_benchmark_evidence(
            linked_benchmarks,
            production_ir,
        )
        cold_pre_summary = summarize_cold_pre_minsize_evidence(
            paths.logs, heavy_root=paths.root / "heavy"
        )
    else:
        supplement_evidence = profile_linked_benchmark_fx_evidence(
            linked_benchmarks,
            production_ir,
        )
        cold_pre_summary = summarize_cold_pre_minsize_evidence(paths.logs)
    artifacts = {
        "control": {
            **hash_and_size(paths.control_binary, "candidate control binary"),
            **control_identity,
        },
        "candidate": {
            "sha256": candidate.sha256,
            "size": dataclasses.asdict(candidate.artifact),
            **toolchain.platform.candidate_evidence(candidate.metadata),
            "version": candidate.version_output,
        },
        "warnings": 0,
        "linker": _read_json(paths.logs / "candidate-layout.json", "candidate layout"),
        "zeroext_i16": zeroext_i16_evidence(paths),
        "cold_pre_minsize": cold_pre_summary,
    }
    smoke_profile = _mapping(
        instrumented.get("smoke_profile"),
        "seed smoke profile evidence",
    )
    profile = {
        **hash_and_size(paths.merged_profile, "merged profile"),
        "merged_raw_profiles": int(training["merged_raw_profiles"])
        + int(smoke_profile.get("merged_raw_profiles", 0)),
        "supplements": supplement_evidence,
    }
    if startup_exemption is not None:
        profile["startup_profiles"] = startup_profiles
        profile["startup_exemption"] = startup_exemption
    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": "candidate-complete",
        "eligible": False,
        "evidence": {
            "identity": dataclasses.asdict(identity),
            "runtime": seed_evidence.get("runtime"),
            "artifacts": artifacts,
            "training": training,
            "profile": profile,
        },
    }
    _write_json(paths.root / "manifest.json", payload)
    return paths.root / "manifest.json"


def run_behavior_shard(arguments: argparse.Namespace) -> pathlib.Path:
    output = _fresh_directory(arguments.output_dir)
    log_dir = output / "driver-logs"
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    candidate_paths, _evidence, identity, candidate_hash = _load_candidate(
        arguments.candidate_dir,
        corpus,
        log_dir,
        require_relinked_benchmarks=False,
    )
    bun = _require_version(
        arguments.bun,
        REQUIRED_BUN_VERSION,
        "Bun",
        log_dir / "bun-version.json",
    )
    _require_version("tmux", "", "tmux", log_dir / "tmux-version.json")
    names = _parse_names(arguments.scenarios)
    selected = select_corpus(corpus, "behavior", names)
    part = None
    raw_part = getattr(arguments, "part", None)
    if raw_part is not None:
        part = behavior_parts.select_part(corpus, selected, names, raw_part)
        selected = part.corpus
    phase = "behavior" if part is None else behavior_parts.PART_PHASE
    part_fields: dict[str, object] = {} if part is None else {"part": part.metadata()}
    manifest_path = output / "manifest.json"
    weights = load_shard_weights(arguments.weights).scenarios
    try:
        result = run_shard_scenarios(
            arguments.shard_id,
            selected,
            weights,
            lambda limited: run_behavior_corpus(
                limited,
                candidate_paths.candidate_binary,
                output / "behavior",
                bun=bun,
                control_binary=candidate_paths.control_binary,
            ),
        )
        payload: dict[str, object] = {
            "schema_version": 1,
            "status": "passed",
            "phase": phase,
            "shard_id": arguments.shard_id,
            "identity": dataclasses.asdict(identity),
            "artifact_sha256": candidate_hash,
            "assigned_scenarios": list(names),
            "result": dataclasses.asdict(result),
            **part_fields,
        }
    except CorpusRunError as error:
        payload = {
            "schema_version": 1,
            "status": "failed",
            "phase": phase,
            "shard_id": arguments.shard_id,
            "identity": dataclasses.asdict(identity),
            "artifact_sha256": candidate_hash,
            "assigned_scenarios": list(names),
            "result": dataclasses.asdict(error.result),
            "error": error_with_notes(error),
            **part_fields,
        }
        if error.control_check is not None:
            payload["control_check"] = dataclasses.asdict(error.control_check)
            _write_step_summary(
                f"### {arguments.shard_id}: {error.control_check.scenario} failed on the PGSO candidate\n\n"
                f"Run once on the ReleaseSafe control: {error.control_check.verdict}.\n"
            )
        _write_json(manifest_path, payload)
        raise
    _write_json(manifest_path, payload)
    return manifest_path


def run_differential_shard(arguments: argparse.Namespace) -> pathlib.Path:
    """Run corpus training and verification scenarios differentially on control vs candidate."""
    output = _fresh_directory(arguments.output_dir)
    log_dir = output / "driver-logs"
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    candidate_paths, candidate_evidence, identity, candidate_hash = _load_candidate(
        arguments.candidate_dir,
        corpus,
        log_dir,
        require_relinked_benchmarks=False,
    )
    control_hash = read_sha256(candidate_paths.control_binary, "control binary")
    bun = _require_version(
        arguments.bun,
        REQUIRED_BUN_VERSION,
        "Bun",
        log_dir / "bun-version.json",
    )
    _require_version("tmux", "", "tmux", log_dir / "tmux-version.json")
    manifest_path = output / "manifest.json"
    scenarios = _optional_names(arguments.scenarios) if getattr(arguments, "scenarios", "") else None
    try:
        result = run_differential_corpus(
            corpus,
            candidate_paths.control_binary,
            candidate_paths.candidate_binary,
            output / "differential",
            bun=bun,
            scenario_names=scenarios,
        )
        payload: dict[str, object] = {
            "schema_version": 1,
            "status": "passed",
            "phase": "differential",
            "identity": dataclasses.asdict(identity),
            "control_sha256": control_hash,
            "artifact_sha256": candidate_hash,
            "passed": result.passed,
            "failed": result.failed,
            "results": [
                {
                    "name": item.name,
                    "status": item.status,
                    "control_elapsed_seconds": item.control_elapsed_seconds,
                    "candidate_elapsed_seconds": item.candidate_elapsed_seconds,
                    "mismatches": len(item.mismatches),
                    "error": item.error,
                }
                for item in result.results
            ],
        }
    except PgsoError as error:
        payload = {
            "schema_version": 1,
            "status": "failed",
            "phase": "differential",
            "identity": dataclasses.asdict(identity),
            "control_sha256": control_hash,
            "artifact_sha256": candidate_hash,
            "error": error_with_notes(error),
        }
        _write_json(manifest_path, payload)
        raise
    _write_json(manifest_path, payload)
    return manifest_path


def aggregate_differential_manifest(
    documents: Sequence[Mapping[str, object]],
    *,
    expected_names: Sequence[str],
    expected_identity: BuildIdentity,
    expected_control_sha256: str,
    expected_artifact_sha256: str,
) -> dict[str, object]:
    if len(documents) != 1:
        raise PgsoError(f"expected 1 differential manifest, found {len(documents)}")
    doc = documents[0]
    if doc.get("schema_version") != 1 or doc.get("phase") != "differential":
        raise PgsoError("invalid differential manifest header")
    if doc.get("status") != "passed" or doc.get("failed") != 0:
        raise PgsoError(f"differential check did not pass: {doc.get('error') or doc.get('status')}")
    verify_identity(expected_identity, identity_from_mapping(doc.get("identity")))
    if doc.get("control_sha256") != expected_control_sha256:
        raise PgsoError("differential manifest control SHA-256 mismatch")
    if doc.get("artifact_sha256") != expected_artifact_sha256:
        raise PgsoError("differential manifest candidate SHA-256 mismatch")
    results = doc.get("results")
    if not isinstance(results, list):
        raise PgsoError("differential manifest results missing")
    seen: list[str] = []
    for item in results:
        if not isinstance(item, Mapping):
            raise PgsoError("invalid differential scenario entry")
        name = item.get("name")
        if not isinstance(name, str):
            raise PgsoError("differential scenario entry missing name")
        if item.get("status") != "passed" or item.get("mismatches") != 0:
            raise PgsoError(f"differential scenario {name} did not pass cleanly")
        seen.append(name)
    if set(seen) != set(expected_names) or len(seen) != len(expected_names):
        raise PgsoError(
            f"differential scenarios {sorted(seen)} != expected {sorted(expected_names)}"
        )
    return {
        "status": "passed",
        "passed": len(seen),
        "failed": 0,
        "control_sha256": expected_control_sha256,
        "candidate_sha256": expected_artifact_sha256,
        "results": list(results),
    }


DEFAULT_UNIT_TEST_SHARD_COUNT = 7


def aggregate_unit_test_shards(
    documents: Sequence[Mapping[str, object]],
    *,
    expected_target: str,
    expected_identity: BuildIdentity | None = None,
    expected_shard_count: int = DEFAULT_UNIT_TEST_SHARD_COUNT,
) -> dict[str, object]:
    if not documents:
        raise PgsoError("unit-tests directory contains no shard manifests")
    total_passed = 0
    total_skipped = 0
    seen_indices: set[int] = set()
    shards: list[dict[str, object]] = []
    for doc in documents:
        if doc.get("schema_version") != 1 or doc.get("phase") != "unit_tests":
            raise PgsoError("invalid unit-tests shard manifest header")
        if doc.get("target") != expected_target:
            raise PgsoError(f"unit-tests manifest target {doc.get('target')!r} != {expected_target!r}")
        mismatches = doc.get("mismatches")
        if type(mismatches) is not int or mismatches != 0:
            raise PgsoError(
                f"unit-tests shard {doc.get('shard')!r} missing or nonzero integer mismatches: {mismatches!r}"
            )
        if doc.get("status") != "passed" or doc.get("failed") != 0:
            raise PgsoError(f"unit-tests shard {doc.get('shard')!r} failed: {doc.get('error') or doc.get('status')}")
        if expected_identity is not None:
            raw_id = doc.get("identity")
            if not isinstance(raw_id, Mapping):
                raise PgsoError(f"unit-tests shard {doc.get('shard')!r} missing identity")
            for field, expected_val in (
                ("source_sha", expected_identity.source_sha),
                ("target", expected_identity.target),
                ("host_arch", expected_identity.host_arch),
                ("zig_version", expected_identity.zig_version),
                ("llvm_version", expected_identity.llvm_version),
                ("update_channel", expected_identity.update_channel),
            ):
                if raw_id.get(field) != expected_val:
                    raise PgsoError(
                        f"unit-tests shard {doc.get('shard')!r} identity.{field} "
                        f"{raw_id.get(field)!r} != {expected_val!r}"
                    )
        raw_shard = doc.get("shard")
        if not isinstance(raw_shard, str) or "/" not in raw_shard:
            raise PgsoError(f"unit-tests manifest missing shard spec: {raw_shard!r}")
        parts = raw_shard.split("/")
        if len(parts) != 2 or not parts[0].isdigit() or not parts[1].isdigit():
            raise PgsoError(f"unit-tests manifest invalid shard spec: {raw_shard!r}")
        idx, count = int(parts[0]), int(parts[1])
        if count != expected_shard_count:
            raise PgsoError(
                f"unit-tests shard {raw_shard!r} count {count} != expected {expected_shard_count}"
            )
        if idx in seen_indices:
            raise PgsoError(f"duplicate unit-tests shard {raw_shard}")
        seen_indices.add(idx)
        passed = doc.get("passed")
        skipped = doc.get("skipped", 0)
        if type(passed) is not int or passed <= 0 or type(skipped) is not int or skipped < 0:
            raise PgsoError(f"invalid unit-tests counts in shard {raw_shard}")
        total_passed += passed
        total_skipped += skipped
        shards.append({"shard": raw_shard, "passed": passed, "skipped": skipped, "status": "passed"})
    expected_indices = set(range(1, expected_shard_count + 1))
    if seen_indices != expected_indices:
        raise PgsoError(f"missing unit-tests shards: expected {sorted(expected_indices)}, got {sorted(seen_indices)}")
    return {
        "status": "passed",
        "target": expected_target,
        "shard_count": expected_shard_count,
        "passed": total_passed,
        "skipped": total_skipped,
        "failed": 0,
        "mismatches": 0,
        "shards": sorted(shards, key=lambda item: str(item["shard"])),
    }


def _write_step_summary(text: str) -> None:
    """Appends `text` to the GitHub Actions job summary, when there is one.
    The summary only explains; a summary that cannot be written is said on
    stderr and changes nothing else."""
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if not summary:
        return
    try:
        with open(summary, "a", encoding="utf-8") as stream:
            stream.write(text)
    except OSError as error:
        show(sys.stderr, f"Distributed PGSO could not write the job summary: {entry_text(str(error))}\n")


def _measure_one(
    arguments: argparse.Namespace,
    kind: str,
    name: str,
    output_dir: pathlib.Path,
) -> pathlib.Path:
    """One same-runner comparison of control and candidate, with its own
    folders, binary copies, runner probe, and evidence document, as when a
    job measured nothing else."""
    output = _fresh_directory(output_dir)
    log_dir = output / "driver-logs"
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    benchmarks_dir = getattr(arguments, "benchmarks_dir", None)
    candidate_paths, _evidence, identity, candidate_hash = _load_candidate(
        arguments.candidate_dir,
        corpus,
        log_dir,
        require_relinked_benchmarks=(kind == "heavy" and benchmarks_dir is None),
    )
    hyperfine: pathlib.Path | None = None
    if kind in ("startup", "heavy"):
        hyperfine = _require_version(
            arguments.hyperfine,
            f"hyperfine {REQUIRED_HYPERFINE_VERSION}",
            "Hyperfine",
            log_dir / "hyperfine-version.json",
        )
    merged_supplements: Mapping[str, object] | None = None
    interactive_aa: dict[str, dict[str, object]] | None = None
    if kind == "startup":
        results = measure_startup(
            repo_root=REPO_ROOT,
            control_binary=candidate_paths.control_binary,
            candidate_binary=candidate_paths.candidate_binary,
            hyperfine_binary=hyperfine,
            output_dir=output / "measurements",
            samples=arguments.samples,
            timeout_s=arguments.timeout_seconds,
            command_names=(name,),
        )
        phase = "startup"
    elif kind == "interactive":
        results, interactive_aa = measure_interactive_workloads(
            repo_root=REPO_ROOT,
            control_binary=candidate_paths.control_binary,
            candidate_binary=candidate_paths.candidate_binary,
            output_dir=output / "measurements",
            bun=getattr(arguments, "bun", "bun"),
            workload_names=(name,),
        )
        phase = "interactive"
    else:
        benchmark_pairs, merged_supplements = _load_prebuilt_benchmark_pairs(
            candidate_paths,
            _evidence,
            benchmarks_dir=benchmarks_dir,
            expected_identity=identity,
            expected_candidate_sha256=candidate_hash,
        )
        results = measure_heavy_workloads(
            toolchain=None,
            repo_root=REPO_ROOT,
            output_dir=output / "measurements",
            samples=arguments.samples,
            timeout_s=arguments.timeout_seconds,
            workload_names=(name,),
            prebuilt_pairs=benchmark_pairs,
            hyperfine_binary=hyperfine,
        )
        phase = "heavy"
    if len(results) != 1:
        raise PgsoError(f"{phase} shard produced {len(results)} measurements")
    measured_item = measurement_payload(results)[0]
    payload: dict[str, object] = {
        "schema_version": 1,
        "status": "passed" if results[0].passed else "failed",
        "phase": phase,
        "shard_id": results[0].name,
        "identity": dataclasses.asdict(identity),
        "artifact_sha256": candidate_hash,
        "measurement": measured_item,
    }
    if phase == "interactive" and interactive_aa is not None and name in interactive_aa:
        measured_item["aa_noise"] = interactive_aa[name]
        payload["aa_noise"] = interactive_aa[name]
    if phase == "heavy":
        profile = _mapping(
            _evidence.get("profile"),
            "candidate profile evidence",
        )
        supplements = (
            merged_supplements
            if merged_supplements is not None
            else _mapping(
                profile.get("supplements"),
                "candidate profile supplements",
            )
        )
        plan = next(
            plan
            for plan in BENCHMARK_PLANS
            if any(workload.name == name for workload in plan.workloads)
        )
        supplement = _mapping(
            supplements.get(plan.selector),
            f"{plan.selector} profile supplement",
        )
        payload["profile_linkage"] = {
            "production_profile_sha256": profile.get("sha256"),
            "benchmark_profile_sha256": supplement.get(
                "benchmark_profile_sha256"
            ),
            "candidate_profile_sha256": supplement.get(
                "candidate_profile_sha256"
            ),
            "mapped_profile_sha256": supplement.get(
                "mapped_profile_sha256"
            ),
            "benchmark_control_sha256": supplement.get("control_sha256"),
            "benchmark_candidate_sha256": supplement.get("candidate_sha256"),
            "supplement_sha256": supplement.get("supplement_sha256"),
            "selector": plan.selector,
        }
    manifest_path = output / "manifest.json"
    _write_json(manifest_path, payload)
    require_measurements_passed(phase, results)
    return manifest_path


def _optional_names(value: str) -> tuple[str, ...]:
    return _parse_names(value) if value else ()


def run_measurement_shard(arguments: argparse.Namespace) -> pathlib.Path:
    """Measure every assigned startup command and heavy workload, each in its
    own folder under `<output>/<kind>/<name>`, and fail after the last one if
    any failed, so one failure does not leave the others unmeasured."""
    assigned = [
        *(("startup", name) for name in _optional_names(arguments.startup)),
        *(("heavy", name) for name in _optional_names(arguments.heavy)),
        *(("interactive", name) for name in _optional_names(getattr(arguments, "interactive", ""))),
    ]
    if not assigned:
        raise PgsoError("measure shard has no assigned measurements")
    output = _fresh_directory(arguments.output_dir)
    failures: list[str] = []
    for kind, name in assigned:
        target = output / kind / name
        try:
            _measure_one(arguments, kind, name, target)
        except PipelineCancelled:
            raise
        except (PgsoError, OSError) as error:
            failures.append(f"{kind} {name}: {error_with_notes(error)}")
            make_folder(target, "measurement output directory")
            _write_json(
                target / "failure.json",
                {
                    "schema_version": 1,
                    "status": "failed",
                    "eligible": False,
                    "command": "measure",
                    "error": error_with_notes(error),
                },
            )
    if failures:
        raise PgsoError("measurement failed: " + "; ".join(failures))
    return output


def measurements_eligible(documents: Sequence[Mapping[str, object]]) -> bool:
    # The native workflows also distribute jobs, but only a diagnostic import
    # takes measurements from outside the workflow or the builder.
    return bool(documents) and all("diagnostic_run_id" not in doc for doc in documents)


def run_aggregate(arguments: argparse.Namespace) -> pathlib.Path:
    output = _fresh_directory(arguments.output_dir)
    corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
    benchmarks_dir = getattr(arguments, "benchmarks_dir", None)
    candidate_paths, candidate_evidence, identity, candidate_hash = _load_candidate(
        arguments.candidate_dir,
        corpus,
        output / "logs",
        require_relinked_benchmarks=(benchmarks_dir is None),
    )
    differential_evidence = None
    diff_dir = getattr(arguments, "differential_dir", None)
    behavior_dir = getattr(arguments, "behavior_dir", None)
    if behavior_dir is None and diff_dir is None:
        raise PgsoError("aggregate requires --differential-dir or --behavior-dir")
    if diff_dir is not None:
        control_hash = read_sha256(candidate_paths.control_binary, "control binary")
        expected_diff_names = tuple(item.name for item in corpus.candidate_scenarios)
        differential_evidence = aggregate_differential_manifest(
            _load_documents(diff_dir),
            expected_names=expected_diff_names,
            expected_identity=identity,
            expected_control_sha256=control_hash,
            expected_artifact_sha256=candidate_hash,
        )
    if behavior_dir is not None:
        behavior = aggregate_scenario_shards(
            _load_documents(behavior_dir),
            phase="behavior",
            expected_names=tuple(item.name for item in corpus.candidate_scenarios),
            expected_identity=identity,
            expected_artifact_sha256=candidate_hash,
        )
    else:
        assert differential_evidence is not None
        diff_results = differential_evidence["results"]
        assert isinstance(diff_results, list)
        behavior = {
            "passed": len(diff_results),
            "skipped": 0,
            "failed": 0,
            "merged_raw_profiles": 0,
            "results": [
                {
                    "name": item["name"],
                    "status": "passed",
                    "elapsed_seconds": item.get("candidate_elapsed_seconds", 0.0),
                    "raw_profiles": 0,
                    "error": None,
                }
                for item in diff_results
            ],
        }
    startup_names = tuple(f"startup-{name}" for name, _argv in STARTUP_COMMANDS)
    startup_documents = _load_documents(arguments.startup_dir)
    startup = aggregate_measurement_shards(
        startup_documents,
        phase="startup",
        expected_names=startup_names,
        expected_identity=identity,
        expected_artifact_sha256=candidate_hash,
    )
    heavy_names = tuple(
        workload.name
        for plan in BENCHMARK_PLANS
        for workload in plan.workloads
    )
    profile = dict(
        _mapping(
            candidate_evidence.get("profile"),
            "candidate profile evidence",
        )
    )
    cand_supplements = _mapping(
        profile.get("supplements"),
        "candidate profile supplements",
    )
    cand_artifacts_raw = candidate_evidence.get("artifacts")
    cand_artifacts = dict(cand_artifacts_raw) if isinstance(cand_artifacts_raw, Mapping) else cand_artifacts_raw
    if benchmarks_dir is not None:
        supplements, relink_cpm = _merge_relinked_benchmark_supplements(
            cand_supplements,
            benchmarks_dir,
            expected_identity=identity,
            expected_candidate_sha256=candidate_hash,
            expected_production_profile_sha256=str(profile.get("sha256")),
        )
        profile["supplements"] = supplements
        if isinstance(cand_artifacts, dict) and isinstance(cand_artifacts.get("cold_pre_minsize"), Mapping):
            cpm = dict(cand_artifacts["cold_pre_minsize"])
            bench_cpm = dict(cpm.get("benchmarks")) if isinstance(cpm.get("benchmarks"), Mapping) else {}
            bench_cpm.update(relink_cpm)
            fallbacks: list[str] = []
            fx_entry = cpm.get("fx")
            if isinstance(fx_entry, Mapping) and fx_entry.get("fallback"):
                fallbacks.append("fx")
            for name, entry in sorted(bench_cpm.items()):
                if isinstance(entry, Mapping) and entry.get("fallback"):
                    fallbacks.append(name)
            cpm["benchmarks"] = dict(sorted(bench_cpm.items()))
            cpm["fallbacks"] = fallbacks
            cpm["any_fallback"] = bool(fallbacks)
            cand_artifacts["cold_pre_minsize"] = cpm
    else:
        supplements = cand_supplements
    heavy_profile_linkage: dict[str, Mapping[str, object]] = {}
    for plan in BENCHMARK_PLANS:
        supplement = _mapping(
            supplements.get(plan.selector),
            f"{plan.selector} profile supplement",
        )
        linkage = {
            "production_profile_sha256": profile.get("sha256"),
            "benchmark_profile_sha256": supplement.get(
                "benchmark_profile_sha256"
            ),
            "candidate_profile_sha256": supplement.get(
                "candidate_profile_sha256"
            ),
            "mapped_profile_sha256": supplement.get(
                "mapped_profile_sha256"
            ),
            "benchmark_control_sha256": supplement.get("control_sha256"),
            "benchmark_candidate_sha256": supplement.get("candidate_sha256"),
            "supplement_sha256": supplement.get("supplement_sha256"),
            "selector": plan.selector,
        }
        for workload in plan.workloads:
            heavy_profile_linkage[workload.name] = linkage
    heavy_documents = _load_documents(arguments.heavy_dir)
    heavy = aggregate_measurement_shards(
        heavy_documents,
        phase="heavy",
        expected_names=heavy_names,
        expected_identity=identity,
        expected_artifact_sha256=candidate_hash,
        expected_profile_linkage=heavy_profile_linkage,
    )
    interactive_dir = getattr(arguments, "interactive_dir", None)
    if interactive_dir is None:
        raise PgsoError("aggregate requires --interactive-dir for interactive speed qualification")
    interactive_documents = _load_documents(interactive_dir)
    interactive = aggregate_measurement_shards(
        interactive_documents,
        phase="interactive",
        expected_names=INTERACTIVE_WORKLOADS,
        expected_identity=identity,
        expected_artifact_sha256=candidate_hash,
    )
    interactive_aa: dict[str, Mapping[str, object]] = {}
    for doc in interactive_documents:
        shard_name = str(doc.get("shard_id", ""))
        aa = doc.get("aa_noise")
        if isinstance(aa, Mapping):
            interactive_aa[shard_name] = dict(aa)
        elif isinstance(doc.get("measurement"), Mapping) and isinstance(doc["measurement"].get("aa_noise"), Mapping):
            interactive_aa[shard_name] = dict(doc["measurement"]["aa_noise"])
    missing_interactive_aa = sorted(set(INTERACTIVE_WORKLOADS) - set(interactive_aa))
    if missing_interactive_aa:
        raise PgsoError("missing interactive A/A noise evidence: " + ", ".join(missing_interactive_aa))
    unit_tests_evidence = None
    unit_dir = getattr(arguments, "unit_tests_dir", None)
    if unit_dir is not None:
        unit_tests_evidence = aggregate_unit_test_shards(
            _load_documents(unit_dir),
            expected_target=identity.target,
            expected_identity=identity,
            expected_shard_count=getattr(arguments, "unit_test_shards", DEFAULT_UNIT_TEST_SHARD_COUNT),
        )
    training = candidate_evidence.get("training")
    if not isinstance(training, dict):
        raise PgsoError("candidate manifest is missing aggregated training evidence")
    destination = output / "candidate" / "fx"
    make_folder(destination.parent, "aggregated candidate folder", exist_ok=False)
    copy_executable(candidate_paths.candidate_binary, destination, "candidate binary", "aggregated candidate binary")
    if read_sha256(destination, "aggregated candidate binary") != candidate_hash:
        raise PgsoError("aggregated candidate hash changed during copy")
    evidence: dict[str, object] = {
        "identity": dataclasses.asdict(identity),
        "runtime": candidate_evidence.get("runtime"),
        "artifacts": cand_artifacts,
        "profile": profile,
        "corpus": {
            "manifest_path": str(corpus.manifest_path),
            "manifest_sha256": corpus.manifest_sha256,
            "intentional_exclusions": corpus.intentional_exclusions,
            "training": training,
            "candidate": behavior,
        },
        "startup": startup,
        "heavy_workloads": heavy,
        "interactive_workloads": interactive,
        "aa_noise": {
            "interactive": interactive_aa,
        },
    }
    if differential_evidence is not None:
        evidence["differential"] = differential_evidence
    if unit_tests_evidence is not None:
        evidence["unit_tests"] = unit_tests_evidence
    payload = {
        "schema_version": 1,
        "command": "distributed",
        "status": "passed",
        "stage": "complete",
        "eligible": (
            measurements_eligible(startup_documents)
            and measurements_eligible(heavy_documents)
            and measurements_eligible(interactive_documents)
        ),
        "error": None,
        "evidence": evidence,
    }
    manifest_path = output / "manifest.json"
    _write_json(manifest_path, payload)
    cold_pre = cand_artifacts.get("cold_pre_minsize") if isinstance(cand_artifacts, Mapping) else None
    if isinstance(cold_pre, Mapping):
        fallbacks = cold_pre.get("fallbacks") or []
        if fallbacks:
            emit_progress(
                "warning: cold pre-minsize fell back to base pipeline for: "
                + ", ".join(str(name) for name in fallbacks)
            )
        else:
            fx_entry = cold_pre.get("fx") if isinstance(cold_pre.get("fx"), Mapping) else None
            if fx_entry is None:
                emit_progress("cold pre-minsize: not recorded (fallbacks=0)")
            elif fx_entry.get("skipped"):
                emit_progress(f"cold pre-minsize: skipped ({fx_entry['skipped']}, fallbacks=0)")
            elif fx_entry.get("applied"):
                emit_progress(
                    f"cold pre-minsize: applied (fx marked={fx_entry.get('marked_cold', 0)}, "
                    f"attempts={fx_entry.get('attempts', 0)}, fallbacks=0)"
                )
            else:
                emit_progress("cold pre-minsize: inactive (fallbacks=0)")
        append_github_step_summary(format_cold_pre_minsize_summary_markdown(cold_pre))
    return manifest_path


def _add_common(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    parser.add_argument("--weights", type=pathlib.Path, default=DEFAULT_WEIGHTS)


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Run distributed PGSO qualification")
    subparsers = parser.add_subparsers(dest="command", required=True)

    plan = subparsers.add_parser("plan")
    _add_common(plan)
    plan.add_argument("--phase", choices=SHARD_PHASES, required=True)
    plan.add_argument("--target", choices=tuple(SHARD_COUNTS), required=True)

    training = subparsers.add_parser("train-shard")
    _add_common(training)
    training.add_argument("--seed-dir", required=True, type=pathlib.Path)
    training.add_argument("--output-dir", required=True, type=pathlib.Path)
    training.add_argument("--shard-id", required=True)
    training.add_argument("--scenarios", required=True)
    training.add_argument("--llvm-bin", required=True)
    training.add_argument("--zig", default="zig")
    training.add_argument("--bun", default="bun")

    bench_seed = subparsers.add_parser("benchmark-seed")
    _add_common(bench_seed)
    bench_seed.add_argument("--selector", choices=BENCHMARK_SELECTORS, required=True)
    bench_seed.add_argument("--target", choices=tuple(SHARD_COUNTS), default="aarch64-macos")
    bench_seed.add_argument("--output-dir", required=True, type=pathlib.Path)
    bench_seed.add_argument("--llvm-bin", required=True)
    bench_seed.add_argument("--zig", default="zig")

    candidate = subparsers.add_parser("candidate")
    _add_common(candidate)
    candidate.add_argument("--seed-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--shards-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--benchmarks-dir", default=None, type=pathlib.Path)
    candidate.add_argument("--output-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--llvm-bin", required=True)
    candidate.add_argument("--zig", default="zig")

    bench_relink = subparsers.add_parser("benchmark-relink")
    _add_common(bench_relink)
    bench_relink.add_argument("--selector", choices=BENCHMARK_SELECTORS, required=True)
    bench_relink.add_argument("--benchmark-dir", required=True, type=pathlib.Path)
    bench_relink.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    bench_relink.add_argument("--output-dir", required=True, type=pathlib.Path)
    bench_relink.add_argument("--llvm-bin", required=True)
    bench_relink.add_argument("--zig", default="zig")

    behavior = subparsers.add_parser("behavior-shard")
    _add_common(behavior)
    behavior.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    behavior.add_argument("--output-dir", required=True, type=pathlib.Path)
    behavior.add_argument("--shard-id", required=True)
    behavior.add_argument("--scenarios", required=True)
    behavior.add_argument("--bun", default="bun")
    behavior.add_argument("--part", default=None)

    measurement = subparsers.add_parser("measure")
    _add_common(measurement)
    measurement.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    measurement.add_argument("--benchmarks-dir", default=None, type=pathlib.Path)
    measurement.add_argument("--output-dir", required=True, type=pathlib.Path)
    measurement.add_argument("--startup", default="")
    measurement.add_argument("--heavy", default="")
    measurement.add_argument("--interactive", default="")
    measurement.add_argument("--bun", default="bun")
    measurement.add_argument("--hyperfine", default="hyperfine")
    measurement.add_argument("--samples", type=int, default=50)
    measurement.add_argument("--timeout-seconds", type=child_process.time_limit_option, default=1800)

    differential = subparsers.add_parser("differential")
    _add_common(differential)
    differential.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    differential.add_argument("--output-dir", required=True, type=pathlib.Path)
    differential.add_argument("--bun", default="bun")
    differential.add_argument("--scenarios", default="")

    aggregate = subparsers.add_parser("aggregate")
    _add_common(aggregate)
    aggregate.add_argument("--candidate-dir", required=True, type=pathlib.Path)
    aggregate.add_argument("--benchmarks-dir", default=None, type=pathlib.Path)
    aggregate.add_argument("--behavior-dir", type=pathlib.Path, default=None)
    aggregate.add_argument("--startup-dir", required=True, type=pathlib.Path)
    aggregate.add_argument("--heavy-dir", required=True, type=pathlib.Path)
    aggregate.add_argument("--interactive-dir", required=True, type=pathlib.Path)
    aggregate.add_argument("--differential-dir", type=pathlib.Path, default=None)
    aggregate.add_argument("--unit-tests-dir", type=pathlib.Path, default=None)
    aggregate.add_argument("--unit-test-shards", type=int, default=DEFAULT_UNIT_TEST_SHARD_COUNT)
    aggregate.add_argument("--output-dir", required=True, type=pathlib.Path)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        with cancellation_guard():
            if arguments.command == "plan":
                payload = run_plan(
                    arguments.phase,
                    arguments.target,
                    arguments.corpus,
                    arguments.weights,
                )
                show_result(json_result(payload, separators=(",", ":"), sort_keys=True))
                return 0
            if arguments.command == "train-shard":
                manifest = run_training_shard(arguments)
            elif arguments.command == "benchmark-seed":
                manifest = run_benchmark_seed(arguments)
            elif arguments.command == "candidate":
                manifest = run_candidate(arguments)
            elif arguments.command == "benchmark-relink":
                manifest = run_benchmark_relink(arguments)
            elif arguments.command == "behavior-shard":
                manifest = run_behavior_shard(arguments)
            elif arguments.command == "measure":
                if arguments.samples < 50:
                    raise PgsoError("measurement requires at least 50 samples")
                manifest = run_measurement_shard(arguments)
            elif arguments.command == "differential":
                manifest = run_differential_shard(arguments)
            else:
                manifest = run_aggregate(arguments)
            show_result(f"{manifest}\n")
            return 0
    except (PgsoError, PipelineCancelled, OSError) as error:
        # An OSError that no step turned into a PgsoError, such as a path a
        # caller gave in a folder fx cannot search, ends the run the same
        # way: one escaped line, not a traceback.
        output = getattr(arguments, "output_dir", None)
        if isinstance(output, pathlib.Path):
            try:
                make_folder(output, "output directory")
                failure = output / "failure.json"
                _write_json(
                    failure,
                    {
                        "schema_version": 1,
                        "status": "failed",
                        "eligible": False,
                        "command": arguments.command,
                        "error": error_with_notes(error),
                    },
                )
            except (OSError, PgsoError) as write_error:
                # The error still prints when its record cannot be written.
                show(sys.stderr, f"Distributed PGSO could not record the failure: {entry_text(error_with_notes(write_error))}\n")
        show(sys.stderr, f"Distributed PGSO failed: {entry_text(error_with_notes(error))}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
