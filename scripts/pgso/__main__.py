from __future__ import annotations

import argparse
import dataclasses
import json
import os
import pathlib
import sys
from collections.abc import Mapping, Sequence

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso.corpus import load_corpus, run_behavior_corpus, run_corpus
from scripts.pgso.differential import run_differential_corpus
from scripts.pgso.model import BuildIdentity, PgsoError, checked_is_file, entry_present, hash_and_size, present, profile_evidence, read_sha256, read_text, resolve_executable, resolved
from scripts.pgso.ir_cold_pre_minsize import profiled_function_names, summarize_cold_pre_minsize_evidence
from scripts.pgso.pipeline import (
    GENERATION_FLAGS,
    ArtifactSpec,
    PipelinePaths,
    apply_profile,
    build_control,
    build_instrumented,
    collect_cold_rodata_exclude_functions,
    collect_no_merge_functions,
    emit_bitcode,
    exempt_cold_startup_functions,
    link_candidate,
    merge_profile_batch,
    run_with_cold_pre_minsize_fallback,
    run_with_outliner_suffix_fallback,
    verify_candidate,
    zeroext_i16_evidence,
)
from scripts.pgso.profile_supplement import verify_supplement_functions
from scripts.pgso.qualify import (
    EvidenceRecorder,
    REQUIRED_EVIDENCE,
    build_profile_linked_benchmarks,
    measure_heavy_workloads,
    measure_interactive_workloads,
    measure_startup,
    measurement_payload,
    profile_linked_benchmark_evidence,
    relink_profile_linked_benchmarks,
    require_measurements_passed,
)
from scripts.pgso.runner import (
    BUILD_WORKERS_ENV,
    PipelineCancelled,
    build_workers,
    cancellation_guard,
    entry_text,
    error_with_notes,
    json_result,
    run_build_steps,
    run_checked,
    show,
    show_result,
)
from scripts.pgso import platforms, unit_tests
from scripts.pgso.toolchain import DEFAULT_TARGET
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "scripts" / "pgso" / "corpus.json"
MUTATING_COMMANDS = ("build", "train", "all")
REQUIRED_BUN_VERSION = "1.3.14"
REQUIRED_HYPERFINE_VERSION = "1.20.0"


def ensure_fresh_output(path: pathlib.Path) -> pathlib.Path:
    path = resolved(path, "output directory")
    try:
        # `present`, not exists(): on Python 3.14 exists() is False for a path
        # in a folder without search permission, so that path passed as new.
        if present(path):
            if not path.is_dir():
                raise PgsoError(f"PGSO output is not a directory: {path}")
            if any(path.iterdir()):
                raise PgsoError(f"PGSO output directory is not empty: {path}")
    except OSError as error:
        # A folder that cannot be listed, or a path in a folder without
        # search permission, is an error that names it, not a traceback.
        raise PgsoError(f"could not read PGSO output directory: {display(str(path))}: {error.strerror or error}") from error
    return path


def load_read_only_manifest(path: pathlib.Path) -> Mapping[str, object]:
    manifest_path = resolved(path, "PGSO output directory") / "manifest.json"
    try:
        # A manifest in a folder without search permission is an error that
        # names it, not a missing one (`checked_is_file`).
        if not checked_is_file(manifest_path):
            raise PgsoError(f"PGSO manifest does not exist: {manifest_path}")
        payload = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PgsoError(f"could not read PGSO manifest: {error}") from error
    if not isinstance(payload, dict) or payload.get("schema_version") != 1:
        raise PgsoError("unsupported PGSO manifest")
    if (
        payload.get("status") != "passed"
        or payload.get("stage") != "complete"
        or payload.get("eligible") is not True
    ):
        raise PgsoError("PGSO manifest is not eligible")
    evidence = payload.get("evidence")
    if not isinstance(evidence, dict) or any(
        key not in evidence for key in REQUIRED_EVIDENCE
    ):
        raise PgsoError("PGSO manifest is missing required evidence")
    return payload


def _add_common_arguments(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--llvm-bin", required=True)
    parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    parser.add_argument("--target", default=DEFAULT_TARGET)
    parser.add_argument(
        "--update-channel",
        choices=("stable", "dev"),
        default="stable",
    )
    parser.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    parser.add_argument("--samples", type=int, default=50)
    parser.add_argument("--timeout-seconds", type=child_process.time_limit_option, default=1800)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--bun", default="bun")
    parser.add_argument("--hyperfine", default="hyperfine")


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.pgso",
        description="Build and qualify fx PGSO candidates",
        epilog=(
            f"Set {BUILD_WORKERS_ENV}=N (default 1) to run independent build steps "
            "(such as control + bitcode and heavy benchmark pairs) concurrently."
        ),
    )
    subparsers = parser.add_subparsers(dest="command", required=True)
    descriptions = {
        "build": "Build the control and instrumented compiler artifacts",
        "train": "Build a candidate from the versioned production corpus",
        "all": "Run the complete non-publishing Stage 1 candidate gate",
    }
    for command in MUTATING_COMMANDS:
        command_parser = subparsers.add_parser(
            command,
            help=descriptions[command],
            description=descriptions[command],
        )
        _add_common_arguments(command_parser)
    report_parser = subparsers.add_parser(
        "report",
        help="Print an existing eligible manifest without modifying it",
    )
    report_parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    unit_tests_parser = subparsers.add_parser(
        "unit-tests",
        help="Run the Zig unit tests on code built through the candidate's transforms",
    )
    unit_tests_parser.add_argument("--llvm-bin", required=True)
    unit_tests_parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    unit_tests_parser.add_argument("--target", required=True, choices=unit_tests.TARGETS)
    unit_tests_parser.add_argument("--shard", default=None, help="1-based shard spec such as 1/3")
    unit_tests_parser.add_argument("--update-channel", choices=("stable", "dev"), default="stable")
    unit_tests_parser.add_argument("--zig", default="zig")
    diff_parser = subparsers.add_parser(
        "differential",
        help="Run corpus scenarios on both ReleaseSafe control and PGSO candidate and compare outputs and sessions",
    )
    diff_parser.add_argument("--control", required=True, type=pathlib.Path)
    diff_parser.add_argument("--candidate", required=True, type=pathlib.Path)
    diff_parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    diff_parser.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    diff_parser.add_argument("--bun", default="bun")
    diff_parser.add_argument("--scenarios", default="")
    return parser


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = _parser()
    arguments = parser.parse_args(argv)
    if arguments.command == "unit-tests":
        if arguments.shard is not None:
            try:
                arguments.shard = unit_tests.parse_shard(arguments.shard)
            except PgsoError as error:
                parser.error(str(error))
        return arguments
    if arguments.command in ("report", "differential"):
        return arguments
    if arguments.command == "all" and arguments.samples < 50:
        parser.error("--samples must be at least 50 for qualification")
    return arguments


def _git_output(
    arguments: Sequence[str],
    *,
    paths: PipelinePaths,
    repo_root: pathlib.Path,
    log_name: str,
) -> str:
    result = run_checked(
        git_command(repo_root, *arguments),
        cwd=repo_root,
        env=clean_git_environment(),
        timeout_s=60,
        log_path=paths.logs / log_name,
        require_empty_stderr=True,
    )
    return result.stdout.strip()


def _profile_summary(
    toolchain: Toolchain,
    paths: PipelinePaths,
) -> str:
    result = run_checked(
        (
            str(toolchain.llvm_profdata),
            "show",
            str(paths.merged_profile),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=120,
        log_path=paths.logs / "profile-summary.json",
        require_empty_stderr=True,
    )
    if not result.stdout.strip():
        raise PgsoError("merged profile summary is empty")
    return result.stdout.strip()


def _configuration(arguments: argparse.Namespace) -> dict[str, object]:
    return {
        "target": arguments.target,
        "update_channel": arguments.update_channel,
        "corpus": str(resolved(arguments.corpus, "corpus manifest")),
        "llvm_bin": str(resolved(pathlib.Path(arguments.llvm_bin), "LLVM bin folder")),
        "samples": arguments.samples,
        "timeout_seconds": arguments.timeout_seconds,
        "zig": arguments.zig,
        "bun": arguments.bun,
        "hyperfine": arguments.hyperfine,
    }


def _resolve_runtime_executable(command: str, label: str) -> pathlib.Path:
    return resolve_executable(command, "runtime executable", label)


def _runtime_versions(
    arguments: argparse.Namespace,
    paths: PipelinePaths,
) -> tuple[pathlib.Path, pathlib.Path, dict[str, str]]:
    bun = _resolve_runtime_executable(arguments.bun, "Bun")
    bun_result = run_checked(
        (str(bun), "--version"),
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        timeout_s=30,
        log_path=paths.logs / "bun-version.json",
        require_empty_stderr=True,
    )
    bun_version = bun_result.stdout.strip()
    if bun_version != REQUIRED_BUN_VERSION:
        raise PgsoError(
            f"PGSO requires Bun {REQUIRED_BUN_VERSION}; "
            f"bun reported {bun_version}"
        )

    hyperfine = _resolve_runtime_executable(arguments.hyperfine, "Hyperfine")
    hyperfine_result = run_checked(
        (str(hyperfine), "--version"),
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        timeout_s=30,
        log_path=paths.logs / "hyperfine-version.json",
        require_empty_stderr=True,
    )
    hyperfine_version = hyperfine_result.stdout.strip()
    expected_hyperfine = f"hyperfine {REQUIRED_HYPERFINE_VERSION}"
    if hyperfine_version != expected_hyperfine:
        raise PgsoError(
            f"PGSO requires Hyperfine {REQUIRED_HYPERFINE_VERSION}; "
            f"hyperfine reported {hyperfine_version}"
        )

    tmux = _resolve_runtime_executable("tmux", "tmux")
    tmux_result = run_checked(
        (str(tmux), "-V"),
        cwd=REPO_ROOT,
        env=os.environ.copy(),
        timeout_s=30,
        log_path=paths.logs / "tmux-version.json",
        require_empty_stderr=True,
    )
    os_versions = platforms.for_target(arguments.target).os_versions(paths)
    return bun, hyperfine, {
        "bun_path": str(bun),
        "bun_version": bun_version,
        "hyperfine_path": str(hyperfine),
        "hyperfine_version": hyperfine_version,
        "tmux_path": str(tmux),
        "tmux_version": tmux_result.stdout.strip(),
        **os_versions,
    }


def run_command(arguments: argparse.Namespace) -> pathlib.Path:
    output_dir = ensure_fresh_output(arguments.output_dir)
    paths = PipelinePaths.create(output_dir)
    recorder = EvidenceRecorder(
        paths.root / "manifest.json",
        command=arguments.command,
        configuration=_configuration(arguments),
    )
    stage = "validate"
    try:
        recorder.stage(stage, "running")
        workers = build_workers()
        toolchain = Toolchain.discover(
            arguments.zig,
            arguments.llvm_bin,
            arguments.target,
        )
        bun, hyperfine, runtime_versions = _runtime_versions(arguments, paths)
        corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
        source_sha = _git_output(
            ("rev-parse", "HEAD"),
            paths=paths,
            repo_root=REPO_ROOT,
            log_name="source-sha.json",
        )
        if len(source_sha) != 40:
            raise PgsoError(f"invalid source SHA: {source_sha!r}")
        tracked_changes = _git_output(
            ("status", "--porcelain", "--untracked-files=no"),
            paths=paths,
            repo_root=REPO_ROOT,
            log_name="source-status.json",
        )
        if tracked_changes:
            raise PgsoError("tracked source changes are present")
        recorder.stage(
            stage,
            "passed",
            {
                "runtime": runtime_versions,
                "validation": {
                    "source_sha": source_sha,
                    "host_arch": toolchain.host_arch,
                    "target": toolchain.target,
                    "zig_version": toolchain.zig_version,
                    "llvm_version": toolchain.llvm_version,
                }
            },
        )

        spec = ArtifactSpec(
            repo_root=REPO_ROOT,
            target=arguments.target,
            update_channel=arguments.update_channel,
        )
        stage = "control"
        recorder.stage(stage, "running")
        if workers > 1:
            bitcode_failure: BaseException | None = None

            def run_bitcode_step() -> str:
                nonlocal bitcode_failure
                try:
                    return emit_bitcode(toolchain, spec, paths)
                except BaseException as error:
                    bitcode_failure = error
                    raise

            try:
                control, bitcode_sha256 = run_build_steps(
                    (lambda: build_control(toolchain, spec, paths), run_bitcode_step),
                    workers=workers,
                )
            except BaseException as error:
                # Both steps can fail. Name the one whose error the runner raised.
                if error is bitcode_failure:
                    stage = "bitcode"
                raise
        else:
            control = build_control(toolchain, spec, paths)
        control_identity = toolchain.platform.read_control_identity(
            toolchain,
            control,
            paths.logs / "control-load-commands.json",
        )
        control_record = hash_and_size(control, "control binary")
        recorder.stage(
            stage,
            "passed",
            {
                "control": {
                    "path": str(control),
                    **control_record,
                    **control_identity,
                }
            },
        )

        stage = "bitcode"
        recorder.stage(stage, "running")
        if workers == 1:
            bitcode_sha256 = emit_bitcode(toolchain, spec, paths)
        identity = BuildIdentity(
            source_sha=source_sha,
            target=toolchain.target,
            host_arch=toolchain.host_arch,
            zig_version=toolchain.zig_version,
            llvm_version=toolchain.llvm_version,
            bitcode_sha256=bitcode_sha256,
            corpus_sha256=corpus.manifest_sha256,
            update_channel=arguments.update_channel,
            generation_flags=GENERATION_FLAGS,
        )
        recorder.stage(
            stage,
            "passed",
            {"identity": dataclasses.asdict(identity)},
        )

        stage = "instrumented"
        recorder.stage(stage, "running")
        smoke_profiles = build_instrumented(
            toolchain,
            paths,
            control_identity,
        )
        merged_raw_profiles = merge_profile_batch(
            toolchain,
            smoke_profiles,
            paths.merged_profile,
            paths.logs / "merge-instrumented-smoke.json",
        )
        recorder.stage(
            stage,
            "passed",
            {
                "instrumented": {
                    "path": str(paths.instrumented_binary),
                    "sha256": read_sha256(paths.instrumented_binary, "instrumented binary"),
                    "smoke_profiles": merged_raw_profiles,
                    "smoke_profile": profile_evidence(
                        paths.merged_profile,
                        merged_raw_profiles=merged_raw_profiles,
                    ),
                }
            },
        )
        if arguments.command == "build":
            recorder.finish_partial("build-complete")
            return recorder.path

        stage = "corpus-training"
        recorder.stage(stage, "running")
        startup_scenarios = toolchain.platform.STARTUP_SCENARIOS
        raw_exclude = getattr(toolchain.platform, "STARTUP_EXCLUDE_SCENARIOS", None)
        startup_exclude_scenarios = (
            raw_exclude if isinstance(raw_exclude, tuple) else startup_scenarios
        )
        training_result = run_corpus(
            corpus,
            paths.instrumented_binary,
            paths.raw_profiles,
            paths.merged_profile,
            toolchain=toolchain,
            bun=bun,
            startup_scenarios=startup_exclude_scenarios,
            startup_profile_dir=paths.startup_profiles,
        )
        merged_raw_profiles += training_result.merged_raw_profiles
        profile_summary = _profile_summary(toolchain, paths)
        training_profile = {
            "path": str(paths.merged_profile),
            **hash_and_size(paths.merged_profile, "merged profile"),
            "merged_raw_profiles": merged_raw_profiles,
            "summary": profile_summary,
        }
        if startup_exclude_scenarios:
            training_profile["startup_profiles"] = {
                name: read_sha256(paths.startup_profiles / f"{name}.profdata", "startup profile")
                for name in startup_exclude_scenarios
            }
        recorder.stage(
            stage,
            "passed",
            {
                "training_corpus": dataclasses.asdict(training_result),
                "profile": training_profile,
            },
        )

        stage = "profile-use"
        recorder.stage(stage, "running")
        linked_benchmarks = build_profile_linked_benchmarks(
            toolchain,
            REPO_ROOT,
            paths,
        )
        emit_bitcode(
            toolchain,
            spec,
            paths,
            expected_sha256=bitcode_sha256,
        )
        startup_exemption = None
        benchmark_profiles = [linked.pair.merged_profile for linked in linked_benchmarks.values()]
        if any(profile is None for profile in benchmark_profiles):
            raise PgsoError("benchmark training profile is incomplete")
        if startup_scenarios:
            startup_exemption = exempt_cold_startup_functions(
                toolchain,
                paths,
                bitcode_sha256,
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
            instrumented_binary=paths.instrumented_binary,
            repo_root=REPO_ROOT,
        )
        def build_and_verify_fx(enable_cold_pre_minsize: bool) -> tuple[object, str]:
            extra_kwargs: dict[str, object] = (
                {} if enable_cold_pre_minsize else {"enable_cold_pre_minsize": False}
            )
            apply_profile(
                toolchain,
                paths,
                bitcode_sha256,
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
                verified = verify_candidate(
                    toolchain,
                    paths,
                    control_identity,
                )
                if not verified.artifact.preferred_headroom_met:
                    raise PgsoError(
                        "candidate meets the hard size ceiling but lacks "
                        "0.250 MiB preferred adoption headroom"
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
        linked_benchmarks = relink_profile_linked_benchmarks(
            toolchain,
            paths,
            linked_benchmarks,
        )
        artifacts = {
            "control": {
                "path": str(control),
                **control_record,
                **control_identity,
            },
            "candidate": {
                "path": str(paths.candidate_binary),
                "sha256": candidate.sha256,
                "size": dataclasses.asdict(candidate.artifact),
                **toolchain.platform.candidate_evidence(candidate.metadata),
                "version": candidate.version_output,
            },
            "warnings": 0,
            "linker": json.loads(
                read_text(paths.logs / "candidate-layout.json", "candidate layout")
            ),
            "zeroext_i16": zeroext_i16_evidence(paths),
            "cold_pre_minsize": summarize_cold_pre_minsize_evidence(
                paths.logs, heavy_root=paths.root / "heavy"
            ),
        }
        supplement_evidence = profile_linked_benchmark_evidence(
            linked_benchmarks,
            production_ir,
        )
        profile = {
            "path": str(paths.merged_profile),
            **hash_and_size(paths.merged_profile, "merged profile"),
            "merged_raw_profiles": merged_raw_profiles,
            "summary": _profile_summary(toolchain, paths),
            "supplements": supplement_evidence,
        }
        if startup_exemption is not None:
            profile["startup_exemption"] = startup_exemption
        recorder.stage(
            stage,
            "passed",
            {"artifacts": artifacts, "profile": profile},
        )
        if arguments.command == "train":
            recorder.finish_partial("train-complete")
            return recorder.path

        stage = "candidate-corpus"
        recorder.stage(stage, "running")
        behavior_result = run_behavior_corpus(
            corpus,
            paths.candidate_binary,
            paths.root / "candidate-behavior",
            bun=bun,
        )
        corpus_evidence = {
            "manifest_path": str(corpus.manifest_path),
            "manifest_sha256": corpus.manifest_sha256,
            "intentional_exclusions": corpus.intentional_exclusions,
            "training": dataclasses.asdict(training_result),
            "candidate": dataclasses.asdict(behavior_result),
        }
        recorder.stage(
            stage,
            "passed",
            {"corpus": corpus_evidence},
        )

        stage = "differential"
        recorder.stage(stage, "running")
        diff_result = run_differential_corpus(
            corpus,
            control,
            paths.candidate_binary,
            paths.root / "differential",
            bun=bun,
        )
        recorder.stage(
            stage,
            "passed",
            {
                "differential": {
                    "status": diff_result.status,
                    "passed": diff_result.passed,
                    "failed": diff_result.failed,
                    "results": [
                        {
                            "name": item.name,
                            "status": item.status,
                            "control_elapsed_seconds": item.control_elapsed_seconds,
                            "candidate_elapsed_seconds": item.candidate_elapsed_seconds,
                            "mismatches": len(item.mismatches),
                        }
                        for item in diff_result.results
                    ],
                }
            },
        )

        stage = "startup"
        recorder.stage(stage, "running")
        startup_results = measure_startup(
            repo_root=REPO_ROOT,
            control_binary=control,
            candidate_binary=paths.candidate_binary,
            hyperfine_binary=hyperfine,
            output_dir=paths.root / "measurements" / "startup",
            samples=arguments.samples,
            timeout_s=arguments.timeout_seconds,
        )
        recorder.stage(
            stage,
            "passed",
            {"startup": measurement_payload(startup_results)},
        )
        require_measurements_passed("startup", startup_results)

        stage = "heavy-workloads"
        recorder.stage(stage, "running")
        heavy_results = measure_heavy_workloads(
            toolchain=None,
            repo_root=REPO_ROOT,
            output_dir=paths.root / "measurements" / "heavy",
            samples=arguments.samples,
            timeout_s=arguments.timeout_seconds,
            prebuilt_pairs={
                selector: linked.pair
                for selector, linked in linked_benchmarks.items()
            },
            hyperfine_binary=hyperfine,
        )
        recorder.stage(
            stage,
            "passed",
            {"heavy_workloads": measurement_payload(heavy_results)},
        )
        require_measurements_passed("heavy workload", heavy_results)

        stage = "interactive-workloads"
        recorder.stage(stage, "running")
        interactive_results, interactive_aa = measure_interactive_workloads(
            repo_root=REPO_ROOT,
            control_binary=control,
            candidate_binary=paths.candidate_binary,
            output_dir=paths.root / "measurements" / "interactive",
            bun=arguments.bun,
        )
        interactive_payload = measurement_payload(interactive_results)
        for item in interactive_payload:
            item_name = str(item.get("name"))
            if item_name in interactive_aa:
                item["aa_noise"] = interactive_aa[item_name]
        recorder.stage(
            stage,
            "passed" if all(r.passed for r in interactive_results) else "failed",
            {
                "interactive_workloads": interactive_payload,
                "aa_noise": {"interactive": interactive_aa},
            },
        )
        require_measurements_passed("interactive", interactive_results)

        recorder.complete()
        return recorder.path
    except BaseException as error:
        try:
            recorder.fail(stage, error)
        except Exception as record_error:
            # The real error stays the one raised, a KeyboardInterrupt or a
            # SystemExit too; a manifest that could not record it is a note.
            error.add_note(f"the evidence manifest could not record this failure: {error_with_notes(record_error)}")
        raise


def main(argv: Sequence[str] | None = None) -> int:
    try:
        with cancellation_guard():
            arguments = parse_args(argv)
            if arguments.command == "report":
                payload = load_read_only_manifest(arguments.output_dir)
                show_result(json_result(payload, indent=2, sort_keys=True))
                return 0
            if arguments.command == "unit-tests":
                output_dir = ensure_fresh_output(arguments.output_dir)
                toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
                summary = unit_tests.transformed_unit_tests(
                    toolchain,
                    REPO_ROOT,
                    output_dir,
                    update_channel=arguments.update_channel,
                    shard=arguments.shard,
                )
                show_result(json_result(summary, indent=2, sort_keys=True))
                return 0
            if arguments.command == "differential":
                output_dir = ensure_fresh_output(arguments.output_dir)
                corpus = load_corpus(arguments.corpus, repo_root=REPO_ROOT)
                names = tuple(n for n in arguments.scenarios.split(",") if n.strip()) if arguments.scenarios else None
                result = run_differential_corpus(
                    corpus,
                    resolved(arguments.control, "control binary"),
                    resolved(arguments.candidate, "candidate binary"),
                    output_dir,
                    bun=arguments.bun,
                    scenario_names=names,
                )
                show_result(json_result(dataclasses.asdict(result), indent=2, sort_keys=True))
                return 0
            manifest_path = run_command(arguments)
            show_result(f"{manifest_path}\n")
            return 0
    except (PgsoError, PipelineCancelled, OSError) as error:
        # An OSError that no step turned into a PgsoError, such as a path a
        # caller gave in a folder fx cannot search, ends the run the same
        # way: one escaped entry, not a traceback.
        show(sys.stderr, f"PGSO failed: {entry_text(error_with_notes(error))}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
