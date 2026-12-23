"""Build hash-safe PGO supplements from dedicated workload profiles."""

from __future__ import annotations

import contextlib
import dataclasses
import os
import pathlib
import re
import uuid
from collections.abc import Sequence

from scripts.pgso.ir_cold_pre_minsize import PROFILE_SUMMARY_CUTOFF_COLD
from scripts.pgso.model import (
    PgsoError,
    generic_base,
    is_renumbered_generic,
    make_folder,
    missing_or_empty,
    path_error,
    read_text,
    remove_left_file,
    write_text,
)
from scripts.pgso.pipeline import parse_llvm_function_name
from scripts.pgso.runner import run_checked
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display


BENCHMARK_PROFILE_SUMMARY_CUTOFF_COLD = 990_000
SUPPLEMENT_COLD_THRESHOLD_MULTIPLIER = 2


@dataclasses.dataclass(frozen=True)
class ProfileRecord:
    name: str
    function_hash: int
    counters: tuple[int, ...]
    lines: tuple[str, ...]


@dataclasses.dataclass(frozen=True)
class ProfileSupplement:
    text: str
    function_names: tuple[str, ...]
    total_counter_value: int
    source_function_names: tuple[str, ...] = ()


@dataclasses.dataclass(frozen=True)
class MappedProfile:
    text: str
    compatible_function_names: tuple[str, ...]
    total_counter_value: int


def _ir_function_attributes(ir_text: str) -> dict[str, str]:
    attributes: dict[str, str] = {}
    definitions: list[tuple[str, str]] = []
    for line in ir_text.splitlines():
        attribute = re.match(r"^attributes #(\d+) = \{(.*)\}$", line)
        if attribute is not None:
            attributes[attribute.group(1)] = attribute.group(2)
            continue
        if not line.startswith("define "):
            continue
        name = parse_llvm_function_name(line)
        attribute_match = re.search(r" #(\d+)(?: [^{]*)? \{$", line)
        if attribute_match is None:
            raise PgsoError("could not parse function definition in profile-use IR")
        definitions.append((name, attribute_match.group(1)))

    functions: dict[str, str] = {}
    for name, attribute_id in definitions:
        value = attributes.get(attribute_id)
        if value is None:
            raise PgsoError(
                f"profile-use IR is missing function attributes #{attribute_id}"
            )
        functions[name] = value
    return functions


def speed_shaped_functions(
    ir_text: str,
    allowed_prefixes: Sequence[str],
    *,
    benchmark_text: str | None = None,
    source_module: str | None = None,
) -> tuple[str, ...]:
    if not allowed_prefixes or any(not prefix for prefix in allowed_prefixes):
        raise PgsoError("profile supplement requires nonempty function prefixes")
    if (benchmark_text is None) != (source_module is None):
        raise PgsoError(
            "benchmark_text and source_module must be provided together"
        )
    if source_module is not None and (not source_module or ";" in source_module):
        raise PgsoError("invalid benchmark profile module name")
    ir_attributes = _ir_function_attributes(ir_text)
    selected = [
        name
        for name, attributes in ir_attributes.items()
        if any(name.startswith(prefix) for prefix in allowed_prefixes)
        and "minsize" not in attributes.split()
    ]
    if benchmark_text is not None and source_module is not None:
        benchmark_records = _parse_profile(benchmark_text)
        benchmark_cold_threshold = _cold_counter_threshold(
            benchmark_records,
            cutoff=BENCHMARK_PROFILE_SUMMARY_CUTOFF_COLD,
        )
        source_prefix = f"{source_module};"
        seen = set(selected)
        for record in benchmark_records:
            if not record.name.startswith(source_prefix):
                continue
            function_name = record.name[len(source_prefix) :]
            if function_name in seen or function_name in ir_attributes:
                continue
            if not any(
                function_name.startswith(prefix) for prefix in allowed_prefixes
            ):
                continue
            max_counter = max(record.counters)
            # BENCHMARK_USE_FLAGS sets cutoff-cold=990000 matching cutoff-hot=990000,
            # so LLVM's tie-breaker decrements ColdCountThreshold to MinCount - 1.
            if max_counter > 0 and max_counter >= benchmark_cold_threshold:
                selected.append(function_name)
                seen.add(function_name)
    if not selected:
        raise PgsoError("workload profile produced no speed-shaped functions")
    return tuple(selected)


def verify_supplement_functions(
    ir_text: str,
    profile_names: Sequence[str],
    *,
    production_module: str,
) -> dict[str, str]:
    if not profile_names:
        raise PgsoError("profile supplement contains no functions to verify")
    module_prefix = f"{production_module};"
    functions = _ir_function_attributes(ir_text)
    evidence: dict[str, str] = {}
    for profile_name in profile_names:
        if not profile_name.startswith(module_prefix):
            raise PgsoError(
                f"supplement function has the wrong module: {profile_name}"
            )
        function_name = profile_name[len(module_prefix) :]
        attributes = functions.get(function_name)
        if attributes is None:
            evidence[function_name] = "optimized_away"
        elif "minsize" in attributes.split():
            raise PgsoError(
                f"supplement function remained size-shaped: {function_name}"
            )
        else:
            evidence[function_name] = "speed"
    return evidence


def _parse_record(block: str) -> ProfileRecord:
    lines = tuple(block.splitlines())
    if len(lines) < 6 or lines[1] != "# Func Hash:":
        raise PgsoError("malformed text instrumentation profile record")
    if lines[3] != "# Num Counters:" or lines[5] != "# Counter Values:":
        raise PgsoError("malformed text instrumentation profile counters")
    try:
        function_hash = int(lines[2])
        counter_count = int(lines[4])
        counters = tuple(int(value) for value in lines[6 : 6 + counter_count])
    except ValueError as error:
        raise PgsoError("invalid integer in text instrumentation profile") from error
    if counter_count <= 0 or len(counters) != counter_count:
        raise PgsoError("text instrumentation profile counter count mismatch")
    return ProfileRecord(
        name=lines[0],
        function_hash=function_hash,
        counters=counters,
        lines=lines,
    )


def _parse_profile(text: str) -> tuple[ProfileRecord, ...]:
    header = "# IR level Instrumentation Flag\n:ir\n"
    if not text.startswith(header):
        raise PgsoError("expected an IR-level text instrumentation profile")
    blocks = tuple(
        block for block in text[len(header) :].strip().split("\n\n") if block
    )
    if blocks and blocks[0].startswith(":temporal_prof_traces\n"):
        blocks = blocks[1:]
    records = tuple(_parse_record(block) for block in blocks)
    if not records:
        raise PgsoError("text instrumentation profile contains no functions")
    names = tuple(record.name for record in records)
    if len(names) != len(set(names)):
        raise PgsoError("text instrumentation profile contains duplicate functions")
    return records


def _cold_counter_threshold(
    records: Sequence[ProfileRecord],
    *,
    cutoff: int = PROFILE_SUMMARY_CUTOFF_COLD,
) -> int:
    counters = sorted(
        (value for record in records for value in record.counters),
        reverse=True,
    )
    total = sum(counters)
    if total <= 0:
        raise PgsoError("production instrumentation profile has no counter data")
    target = (total * cutoff + 999_999) // 1_000_000
    accumulated = 0
    for value in counters:
        accumulated += value
        if accumulated >= target:
            return value
    raise PgsoError("could not derive the production profile cold cutoff")


def _normalized_record_lines(
    record: ProfileRecord,
    destination_name: str,
    maximum_counter: int,
) -> tuple[tuple[str, ...], int]:
    source_maximum = max(record.counters)
    if source_maximum == maximum_counter:
        counters = record.counters
    else:
        counters = tuple(
            0
            if value == 0
            else max(1, value * maximum_counter // source_maximum)
            for value in record.counters
        )
    counter_count = len(record.counters)
    lines = (
        destination_name,
        *record.lines[1:6],
        *(str(value) for value in counters),
        *record.lines[6 + counter_count :],
    )
    return lines, sum(counters)


def _build_compatible_map(
    source_records: Sequence[ProfileRecord],
    destination_records: Sequence[ProfileRecord],
    *,
    source_prefix: str,
    destination_prefix: str,
) -> dict[str, str]:
    """Map source profile record names to compatible destination record names.

    Matches exact function names with equal CFG hash and counter count first.
    For remaining Zig generics (`__func_<N>`), matches uniquely by
    `(generic_base(name), function_hash, len(counters))` so renumbered generic
    instantiations between a benchmark binary and `fx` still transfer cleanly.
    """
    destination_by_name = {record.name: record for record in destination_records}
    matched: dict[str, str] = {}
    claimed_destinations: set[str] = set()
    unmatched_sources: list[tuple[ProfileRecord, str]] = []

    for record in source_records:
        if not record.name.startswith(source_prefix):
            continue
        function_name = record.name[len(source_prefix) :]
        destination_name = destination_prefix + function_name
        destination = destination_by_name.get(destination_name)
        if (
            destination is not None
            and destination.function_hash == record.function_hash
            and len(destination.counters) == len(record.counters)
        ):
            matched[record.name] = destination_name
            claimed_destinations.add(destination_name)
        elif is_renumbered_generic(function_name):
            unmatched_sources.append((record, function_name))

    if not unmatched_sources:
        return matched

    dest_by_sig: dict[tuple[str, int, int], list[str]] = {}
    for record in destination_records:
        if record.name in claimed_destinations or not record.name.startswith(destination_prefix):
            continue
        dest_fn = record.name[len(destination_prefix) :]
        if not is_renumbered_generic(dest_fn):
            continue
        sig = (generic_base(dest_fn), record.function_hash, len(record.counters))
        dest_by_sig.setdefault(sig, []).append(record.name)

    src_by_sig: dict[tuple[str, int, int], list[str]] = {}
    for record, function_name in unmatched_sources:
        sig = (generic_base(function_name), record.function_hash, len(record.counters))
        src_by_sig.setdefault(sig, []).append(record.name)

    for sig, src_names in src_by_sig.items():
        dest_names = dest_by_sig.get(sig, ())
        if len(src_names) == 1 and len(dest_names) == 1:
            matched[src_names[0]] = dest_names[0]

    return matched


def extract_compatible_profile(
    production_text: str,
    benchmark_text: str,
    *,
    source_module: str,
    destination_module: str,
    allowed_prefixes: Sequence[str],
    speed_functions: Sequence[str],
) -> ProfileSupplement:
    if not source_module or ";" in source_module:
        raise PgsoError("invalid benchmark profile module name")
    if not destination_module or ";" in destination_module:
        raise PgsoError("invalid production profile module name")
    if not allowed_prefixes or any(not prefix for prefix in allowed_prefixes):
        raise PgsoError("profile supplement requires nonempty function prefixes")
    if not speed_functions:
        raise PgsoError("profile supplement requires speed-shaped functions")
    speed_function_set = set(speed_functions)

    production_records = _parse_profile(production_text)
    benchmark_records = _parse_profile(benchmark_text)
    maximum_counter = (
        _cold_counter_threshold(production_records)
        * SUPPLEMENT_COLD_THRESHOLD_MULTIPLIER
    )
    source_prefix = f"{source_module};"
    destination_prefix = f"{destination_module};"
    production_functions = tuple(
        record.name[len(destination_prefix) :]
        for record in production_records
        if record.name.startswith(destination_prefix)
    )
    unmatched_prefixes = tuple(
        prefix
        for prefix in allowed_prefixes
        if not any(name.startswith(prefix) for name in production_functions)
    )
    if unmatched_prefixes:
        raise PgsoError(
            "profile supplement prefix matched no production functions: "
            + ", ".join(display(prefix) for prefix in unmatched_prefixes)
        )
    compatible_map = _build_compatible_map(
        benchmark_records,
        production_records,
        source_prefix=source_prefix,
        destination_prefix=destination_prefix,
    )
    selected: list[tuple[ProfileRecord, str, str]] = []
    total_counter_value = 0
    for record in benchmark_records:
        if not record.name.startswith(source_prefix):
            continue
        function_name = record.name[len(source_prefix) :]
        if not any(function_name.startswith(prefix) for prefix in allowed_prefixes):
            continue
        if function_name not in speed_function_set:
            continue
        destination_name = compatible_map.get(record.name)
        if destination_name is None:
            continue
        normalized_lines, counter_value = _normalized_record_lines(
            record,
            destination_name,
            maximum_counter,
        )
        if counter_value == 0:
            continue
        selected.append(
            (
                dataclasses.replace(record, lines=normalized_lines),
                destination_name,
                record.name,
            )
        )
        total_counter_value += counter_value

    if not selected:
        raise PgsoError("workload profile has no compatible nonzero functions")

    blocks: list[str] = []
    names: list[str] = []
    source_names: list[str] = []
    for record, destination_name, source_name in selected:
        names.append(destination_name)
        source_names.append(source_name)
        blocks.append("\n".join((destination_name, *record.lines[1:])))
    return ProfileSupplement(
        text=(
            "# IR level Instrumentation Flag\n:ir\n"
            + "\n\n".join(blocks)
            + "\n"
        ),
        function_names=tuple(names),
        total_counter_value=total_counter_value,
        source_function_names=tuple(source_names),
    )


def map_production_profile(
    production_text: str,
    benchmark_text: str,
    *,
    source_module: str,
    destination_module: str,
) -> MappedProfile:
    if not source_module or ";" in source_module:
        raise PgsoError("invalid production profile module name")
    if not destination_module or ";" in destination_module:
        raise PgsoError("invalid benchmark profile module name")
    production_records = _parse_profile(production_text)
    benchmark_records = _parse_profile(benchmark_text)
    source_prefix = f"{source_module};"
    destination_prefix = f"{destination_module};"
    compatible_map = _build_compatible_map(
        production_records,
        benchmark_records,
        source_prefix=source_prefix,
        destination_prefix=destination_prefix,
    )
    compatible: list[str] = []
    blocks: list[str] = []
    for index, record in enumerate(production_records):
        mapped_name = compatible_map.get(record.name)
        if mapped_name is not None:
            destination_name = mapped_name
            compatible.append(mapped_name[len(destination_prefix) :])
        else:
            destination_name = (
                f"{destination_prefix}__fx_profile_summary."
                f"{index}.{record.function_hash}"
            )
        blocks.append("\n".join((destination_name, *record.lines[1:])))
    return MappedProfile(
        text=(
            "# IR level Instrumentation Flag\n:ir\n"
            + "\n\n".join(blocks)
            + "\n"
        ),
        compatible_function_names=tuple(compatible),
        total_counter_value=sum(
            sum(record.counters) for record in production_records
        ),
    )


def _dump_profile_text(
    toolchain: Toolchain,
    profile: pathlib.Path,
    destination: pathlib.Path,
    *,
    label: str,
    log_dir: pathlib.Path,
    progress: _TemporaryProgress,
) -> None:
    progress.started.add(destination)
    run_checked(
        (
            str(toolchain.llvm_profdata),
            "merge",
            "-text",
            str(profile),
            "-o",
            str(destination),
        ),
        cwd=destination.parent,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=log_dir / f"{label}-profile-text.json",
        require_empty_stderr=True,
    )
    # llvm-profdata ended well, so the text is there, even if the check
    # below cannot read it any more.
    progress.made.add(destination)
    if missing_or_empty(destination, f"{label} text profile"):
        raise PgsoError(f"{label} text profile is missing: {destination}")


@dataclasses.dataclass
class _TemporaryProgress:
    """Which temporary files a step has started to make, and which ones a
    step that ended has made. After an error, a temporary that cannot be
    removed is noted only when it is surely there: in a folder that cannot
    be searched, the removal of a file that was never made fails too."""

    started: set[pathlib.Path] = dataclasses.field(default_factory=set)
    made: set[pathlib.Path] = dataclasses.field(default_factory=set)


def _note_temporaries_left(
    error: BaseException,
    temporaries: Sequence[tuple[pathlib.Path, str]],
    progress: _TemporaryProgress,
) -> None:
    """Removes each `(path, what)` of `temporaries` after `error`, all of
    them. A file that stays is a note on `error`, so `error` stays the one
    raised, when a step made it, or when a step started it and it is still
    to be seen (model.remove_left_file). A file no step started gets none."""
    for path, what in temporaries:
        if path in progress.made or path in progress.started:
            remove_left_file(path, what, error, made=path in progress.made)
        else:
            with contextlib.suppress(OSError):
                path.unlink(missing_ok=True)


def _remove_temporaries(temporaries: Sequence[tuple[pathlib.Path, str]]) -> None:
    """Removes each `(path, what)` of `temporaries`, all of them. The first
    that is left is PgsoError `could not remove temporary <what>: <path>: ...`."""
    left: tuple[pathlib.Path, str, OSError] | None = None
    for path, what in temporaries:
        try:
            path.unlink(missing_ok=True)
        except OSError as error:
            left = left or (path, what, error)
    if left is not None:
        path, what, error = left
        raise PgsoError(f"could not remove temporary {what}: {path_error(path, error)}") from error


def _dump_profile_texts(
    toolchain: Toolchain,
    *,
    production_profile: pathlib.Path,
    benchmark_profile: pathlib.Path,
    production_text: pathlib.Path,
    benchmark_text: pathlib.Path,
    log_dir: pathlib.Path,
    progress: _TemporaryProgress,
) -> None:
    """Dumps the production and benchmark profiles as text profiles."""
    for profile, destination, label in (
        (production_profile, production_text, "production"),
        (benchmark_profile, benchmark_text, "benchmark"),
    ):
        _dump_profile_text(toolchain, profile, destination, label=label, log_dir=log_dir, progress=progress)


def _replace(temporary: pathlib.Path, destination: pathlib.Path, what: str) -> None:
    """Moves `temporary` to `destination`; a move that fails is PgsoError
    `could not write <what>: <destination>: ...`, as copy_file names its
    write side."""
    try:
        os.replace(temporary, destination)
    except OSError as error:
        raise PgsoError(f"could not write {what}: {display(str(destination))}: {error.strerror or error}") from error


def create_profile_supplement(
    toolchain: Toolchain,
    *,
    production_profile: pathlib.Path,
    benchmark_profile: pathlib.Path,
    benchmark_ir: pathlib.Path,
    output_text: pathlib.Path,
    source_module: str,
    destination_module: str,
    allowed_prefixes: Sequence[str],
    log_dir: pathlib.Path,
) -> ProfileSupplement:
    for path, label in (
        (production_profile, "production profile"),
        (benchmark_profile, "benchmark profile"),
        (benchmark_ir, "benchmark profile-use IR"),
    ):
        if missing_or_empty(path, label):
            raise PgsoError(f"{label} is missing or empty: {path}")
    make_folder(output_text.parent, "profile supplement folder")
    make_folder(log_dir, "profile supplement log folder")
    production_text = output_text.with_suffix(".production.txt")
    benchmark_text = output_text.with_suffix(".benchmark.txt")
    # Each temporary is removed after any failure from here on, a failed
    # dump of the second text profile too.
    temporaries = ((production_text, "production text profile"), (benchmark_text, "benchmark text profile"))
    progress = _TemporaryProgress()
    try:
        _dump_profile_texts(
            toolchain,
            production_profile=production_profile,
            benchmark_profile=benchmark_profile,
            production_text=production_text,
            benchmark_text=benchmark_text,
            log_dir=log_dir,
            progress=progress,
        )
        benchmark_profile_text = read_text(benchmark_text, "benchmark text profile")
        speed_functions = speed_shaped_functions(
            read_text(benchmark_ir, "benchmark profile-use IR", errors="replace"),
            allowed_prefixes,
            benchmark_text=benchmark_profile_text,
            source_module=source_module,
        )
        supplement = extract_compatible_profile(
            read_text(production_text, "production text profile"),
            benchmark_profile_text,
            source_module=source_module,
            destination_module=destination_module,
            allowed_prefixes=allowed_prefixes,
            speed_functions=speed_functions,
        )
        write_text(output_text, supplement.text, "profile supplement")
    except BaseException as error:
        _note_temporaries_left(error, temporaries, progress)
        raise
    _remove_temporaries(temporaries)
    return supplement


def create_mapped_benchmark_profile(
    toolchain: Toolchain,
    *,
    production_profile: pathlib.Path,
    benchmark_profile: pathlib.Path,
    output_text: pathlib.Path,
    output_profile: pathlib.Path,
    source_module: str,
    destination_module: str,
    log_dir: pathlib.Path,
) -> MappedProfile:
    for path, label in (
        (production_profile, "production profile"),
        (benchmark_profile, "benchmark profile"),
    ):
        if missing_or_empty(path, label):
            raise PgsoError(f"{label} is missing or empty: {path}")
    make_folder(output_text.parent, "mapped profile text folder")
    make_folder(output_profile.parent, "mapped profile folder")
    make_folder(log_dir, "profile supplement log folder")
    production_text = output_text.with_suffix(".production.txt")
    benchmark_text = output_text.with_suffix(".benchmark.txt")
    temporary = output_profile.with_name(
        f".{output_profile.name}.{uuid.uuid4().hex}.tmp"
    )
    temporaries = (
        (temporary, "mapped benchmark profile"),
        (production_text, "production text profile"),
        (benchmark_text, "benchmark text profile"),
    )
    progress = _TemporaryProgress()
    try:
        _dump_profile_texts(
            toolchain,
            production_profile=production_profile,
            benchmark_profile=benchmark_profile,
            production_text=production_text,
            benchmark_text=benchmark_text,
            log_dir=log_dir,
            progress=progress,
        )
        mapped = map_production_profile(
            read_text(production_text, "production text profile"),
            read_text(benchmark_text, "benchmark text profile"),
            source_module=source_module,
            destination_module=destination_module,
        )
        write_text(output_text, mapped.text, "mapped benchmark text profile")
        progress.started.add(temporary)
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "merge",
                str(output_text),
                "-o",
                str(temporary),
            ),
            cwd=output_profile.parent,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=log_dir / "map-profile.json",
            require_empty_stderr=True,
        )
        progress.made.add(temporary)
        if missing_or_empty(temporary, "mapped benchmark profile"):
            raise PgsoError(
                f"mapped benchmark profile is missing: {temporary}"
            )
        _replace(temporary, output_profile, "mapped benchmark profile")
    except BaseException as error:
        _note_temporaries_left(error, temporaries, progress)
        raise
    _remove_temporaries(temporaries)
    return mapped


def merge_profile_supplement(
    toolchain: Toolchain,
    *,
    production_profile: pathlib.Path,
    supplement_text: pathlib.Path,
    log_path: pathlib.Path,
) -> None:
    temporary = production_profile.with_name(
        f".{production_profile.name}.{uuid.uuid4().hex}.tmp"
    )
    progress = _TemporaryProgress(started={temporary})
    try:
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "merge",
                str(production_profile),
                str(supplement_text),
                "-o",
                str(temporary),
            ),
            cwd=production_profile.parent,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=log_path,
            require_empty_stderr=True,
        )
        progress.made.add(temporary)
        if missing_or_empty(temporary, "merged production profile"):
            raise PgsoError(f"merged production profile is missing: {temporary}")
        _replace(temporary, production_profile, "merged production profile")
    except BaseException as error:
        _note_temporaries_left(error, ((temporary, "merged production profile"),), progress)
        raise
