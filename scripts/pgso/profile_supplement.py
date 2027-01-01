"""Build hash-safe PGO supplements from dedicated workload profiles."""

from __future__ import annotations

import contextlib
import ctypes
import dataclasses
import os
import pathlib
import re
import sys
import uuid
from collections.abc import Collection, Mapping, Sequence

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
from scripts.pgso.pipeline import (
    LLVM_FUNCTION_NAME,
    TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
    find_llvm_function_at,
    parse_llvm_function_name,
)
from scripts.pgso.runner import run_checked
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display, show_error


BENCHMARK_PROFILE_SUMMARY_CUTOFF_COLD = 990_000
SUPPLEMENT_COLD_THRESHOLD_NUMERATOR = 3
SUPPLEMENT_COLD_THRESHOLD_DENOMINATOR = 2
SUPPLEMENT_COLD_THRESHOLD_MULTIPLIER = (
    SUPPLEMENT_COLD_THRESHOLD_NUMERATOR / SUPPLEMENT_COLD_THRESHOLD_DENOMINATOR
)
SUPPLEMENT_PAD_PREFIX = "__fx_profile_summary.supplement_pad."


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
    benchmark_records: Sequence[ProfileRecord] | None = None,
    source_module: str | None = None,
) -> tuple[str, ...]:
    if not allowed_prefixes or any(not prefix for prefix in allowed_prefixes):
        raise PgsoError("profile supplement requires nonempty function prefixes")
    has_benchmark = benchmark_text is not None or benchmark_records is not None
    if has_benchmark != (source_module is not None):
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
    if has_benchmark and source_module is not None:
        parsed_benchmark = (
            benchmark_records
            if benchmark_records is not None
            else _parse_profile(benchmark_text or "")
        )
        benchmark_cold_threshold = _cold_counter_threshold(
            parsed_benchmark,
            cutoff=BENCHMARK_PROFILE_SUMMARY_CUTOFF_COLD,
        )
        source_prefix = f"{source_module};"
        seen = set(selected)
        for record in parsed_benchmark:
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


def _supplement_target_peak(cold_threshold: int) -> int:
    """Return a peak strictly above `cold_threshold` with margin for post-merge
    startup-exemption shifts (LLVM treats `count <= ColdCountThreshold` as cold)."""
    scaled = (
        cold_threshold * SUPPLEMENT_COLD_THRESHOLD_NUMERATOR
        + SUPPLEMENT_COLD_THRESHOLD_DENOMINATOR
        - 1
    ) // SUPPLEMENT_COLD_THRESHOLD_DENOMINATOR
    return max(cold_threshold + 1, scaled)


def _peak_aligned_deficit(
    source_counters: Sequence[int],
    destination_counters: Sequence[int],
    target_peak: int,
) -> int:
    """Return the minimum scaled peak to add so `max(dest + added) >= target_peak`
    even when `source` and `destination` peak on different basic blocks."""
    if max(destination_counters) >= target_peak:
        return 0
    source_maximum = max(source_counters)
    best_existing_at_peak = max(
        dest
        for src, dest in zip(source_counters, destination_counters, strict=True)
        if src == source_maximum
    )
    return max(0, target_peak - best_existing_at_peak)


def _normalized_counters(
    source_counters: tuple[int, ...],
    maximum_counter: int,
) -> tuple[int, ...]:
    source_maximum = max(source_counters)
    if maximum_counter <= 0 or source_maximum == 0:
        return (0,) * len(source_counters)
    if source_maximum == maximum_counter:
        return source_counters
    return tuple(
        0
        if value == 0
        else max(1, value * maximum_counter // source_maximum)
        for value in source_counters
    )


def _normalized_record_lines(
    record: ProfileRecord,
    destination_name: str,
    maximum_counter: int,
    *,
    counters: tuple[int, ...] | None = None,
) -> tuple[tuple[str, ...], int]:
    resolved_counters = (
        counters
        if counters is not None
        else _normalized_counters(record.counters, maximum_counter)
    )
    counter_count = len(record.counters)
    lines = (
        destination_name,
        *record.lines[1:6],
        *(str(value) for value in resolved_counters),
        *record.lines[6 + counter_count :],
    )
    return lines, sum(resolved_counters)


def _cutoff_balance_pad_counters(
    selected: Sequence[tuple[ProfileRecord, str, str, ProfileRecord, tuple[int, ...]]],
    cold_threshold: int,
    *,
    cutoff: int = PROFILE_SUMMARY_CUTOFF_COLD,
) -> tuple[int, ...]:
    """Return counters strictly below `cold_threshold` offsetting any net mass
    added strictly above `cold_threshold`, so `cutoff` stays `<= cold_threshold`
    even when several supplements are generated in parallel and summed."""
    if cold_threshold <= 1 or cutoff <= 0 or cutoff >= 1_000_000:
        return ()
    delta_total = 0
    delta_above = 0
    for _record, _dest_name, _src_name, destination, added in selected:
        for existing, delta in zip(destination.counters, added, strict=True):
            if delta == 0:
                continue
            merged = existing + delta
            delta_total += delta
            if merged > cold_threshold:
                delta_above += merged
            if existing > cold_threshold:
                delta_above -= existing
    surplus = 1_000_000 * delta_above - cutoff * delta_total
    if surplus <= 0:
        return ()
    pad_mass = (surplus + cutoff - 1) // cutoff
    pad_value = cold_threshold - 1
    full_count, remainder = divmod(pad_mass, pad_value)
    if remainder:
        return (pad_value,) * full_count + (remainder,)
    return (pad_value,) * full_count


_IR_STRIP_ATTRS_RE = re.compile(
    r"\b(?:noundef|nonnull|readonly|writeonly|noalias|nocapture|dead_on_unwind|returned|nofree|nosync|willreturn)\b"
)
_IR_STRIP_CALL_ATTRS_RE = re.compile(
    r"\b(?:captures|range|dereferenceable|dereferenceable_or_null)\([^)]*\)"
)
_IR_LINKAGE_RE = re.compile(
    r"\b(?:private|internal|external|linkonce_odr|weak_odr|dso_local|fastcc|ccc|coldcc|tailcc|unnamed_addr|local_unnamed_addr)\b"
)
_IR_SSA_NAME_RE = re.compile(r"\s+%[0-9]+\b")
_IR_ALIGN_ONE_RE = re.compile(r"\balign\s+1\b")
_IR_SPACE_BEFORE_COMMA_RE = re.compile(r"\s+,")
_IR_STRUCT_NUM_RE = re.compile(r"__struct_[0-9]+")
_IR_ANON_NUM_RE = re.compile(r"__anon_[0-9]+")
_IR_ALLOCA_PREFIX_RE = re.compile(r"^(?:%\S+\s*=\s*)?alloca\s+")
_IR_LOAD_PREFIX_RE = re.compile(r"^(?:%\S+\s*=\s*)?load\s+(?:atomic\s+)?(?:volatile\s+)?")
_IR_STORE_PREFIX_RE = re.compile(r"^store\s+(?:atomic\s+)?(?:volatile\s+)?")
_IR_ALIGN_CLAUSE_RE = re.compile(r"^align\s+(\d+)$")
_IR_GEP_RE = re.compile(r"^(?:%\S+\s*=\s*)?getelementptr\s+(?:inbounds\s+)?(?:nuw\s+)?(?:nsw\s+)?(.+?),\s*ptr\b")


def _normalize_ir_type(text: str) -> str:
    text = _IR_SSA_NAME_RE.sub("", text)
    text = _IR_STRIP_CALL_ATTRS_RE.sub("", text)
    text = _IR_STRIP_ATTRS_RE.sub("", text)
    text = _IR_ALIGN_ONE_RE.sub("", text)
    text = _IR_STRUCT_NUM_RE.sub("__struct_", text)
    text = _IR_ANON_NUM_RE.sub("__anon_", text)
    collapsed = " ".join(text.split())
    return _IR_SPACE_BEFORE_COMMA_RE.sub(",", collapsed)


def _normalize_align(align: str | None) -> str:
    if not align:
        return ""
    collapsed = " ".join(align.split())
    return "" if collapsed == "align 1" else collapsed


def _split_top_level_commas(text: str) -> list[str]:
    parts: list[str] = []
    depth = 0
    in_quotes = False
    escaped = False
    start = 0
    for index, ch in enumerate(text):
        if in_quotes:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_quotes = False
            continue
        if ch == '"':
            in_quotes = True
        elif ch in "{[<(":
            depth += 1
        elif ch in "}]>)" and depth > 0:
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append(text[start:index].strip())
            start = index + 1
    parts.append(text[start:].strip())
    return parts


def _extract_align_clause(clauses: Sequence[str]) -> str:
    for clause in clauses:
        align_match = _IR_ALIGN_CLAUSE_RE.match(clause)
        if align_match is not None:
            return _normalize_align(f"align {align_match.group(1)}")
    return ""


def _parse_alloca(stripped: str) -> tuple[str, str] | None:
    prefix = _IR_ALLOCA_PREFIX_RE.match(stripped)
    if prefix is None:
        return None
    clauses = _split_top_level_commas(stripped[prefix.end() :])
    if not clauses or not clauses[0]:
        return None
    return clauses[0], _extract_align_clause(clauses[1:])


def _parse_load(stripped: str) -> tuple[str, str] | None:
    prefix = _IR_LOAD_PREFIX_RE.match(stripped)
    if prefix is None:
        return None
    clauses = _split_top_level_commas(stripped[prefix.end() :])
    if len(clauses) < 2 or not clauses[0] or not clauses[1].startswith("ptr"):
        return None
    return clauses[0], _extract_align_clause(clauses[2:])


def _strip_store_value_operand(typed_value: str) -> str:
    """Split `<llvm-type> <value>` into `<llvm-type>` even when `<llvm-type>`
    is a struct/array containing spaces and commas."""
    depth = 0
    in_quotes = False
    escaped = False
    last_top_space = -1
    for index, ch in enumerate(typed_value):
        if in_quotes:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_quotes = False
            continue
        if ch == '"':
            in_quotes = True
        elif ch in "{[<(":
            depth += 1
        elif ch in "}]>)" and depth > 0:
            depth -= 1
        elif ch.isspace() and depth == 0:
            last_top_space = index
    if last_top_space <= 0:
        return ""
    return typed_value[:last_top_space].strip()


def _parse_store(stripped: str) -> tuple[str, str] | None:
    prefix = _IR_STORE_PREFIX_RE.match(stripped)
    if prefix is None:
        return None
    clauses = _split_top_level_commas(stripped[prefix.end() :])
    if len(clauses) < 2 or not clauses[1].startswith("ptr"):
        return None
    value_type = _strip_store_value_operand(clauses[0])
    if not value_type:
        return None
    return value_type, _extract_align_clause(clauses[2:])


def _normalize_function_block(lines: Sequence[str]) -> str:
    header = lines[0]
    at = find_llvm_function_at(header)
    name_match = LLVM_FUNCTION_NAME.match(header, at)
    if name_match is None:
        raise PgsoError("could not parse LLVM function definition header")
    ret_part = _IR_LINKAGE_RE.sub("", re.sub(r"^define\s+", "", header[:at]))
    ret_norm = _normalize_ir_type(ret_part)
    open_paren = name_match.end() - 1
    depth = 0
    close_paren = open_paren
    for index in range(open_paren, len(header)):
        ch = header[index]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                close_paren = index
                break
    params_norm = _normalize_ir_type(header[open_paren + 1 : close_paren])
    mem_types: set[str] = set()
    for raw_line in lines[1:-1]:
        stripped = raw_line.strip()
        for kind, parser in (
            ("alloca", _parse_alloca),
            ("load", _parse_load),
            ("store", _parse_store),
        ):
            parsed = parser(stripped)
            if parsed is not None:
                op_type, op_align = parsed
                mem_types.add(f"{kind}:{_normalize_ir_type(op_type)}:{op_align}")
                break
        else:
            gep_match = _IR_GEP_RE.match(stripped)
            if gep_match is not None:
                mem_types.add(f"gep:{_normalize_ir_type(gep_match.group(1))}:")
    return f"{ret_norm}({params_norm})|{';'.join(sorted(mem_types))}"


def extract_normalized_ir_signatures(
    ir_text: str,
    candidate_names: Collection[str],
) -> dict[str, str]:
    """Return normalized LLVM IR signatures for `candidate_names` defined in `ir_text`."""
    if not candidate_names:
        return {}
    wanted = set(candidate_names)
    signatures: dict[str, str] = {}
    current_name: str | None = None
    block: list[str] = []
    for line in ir_text.splitlines():
        if current_name is None:
            if not line.startswith("define "):
                continue
            name = parse_llvm_function_name(line)
            if name in wanted:
                current_name = name
                block = [line]
        else:
            block.append(line)
            if line == "}":
                signatures[current_name] = _normalize_function_block(block)
                current_name = None
                if len(signatures) == len(wanted):
                    break
    return signatures


def _match_renumbered_generics(
    unmatched_sources: Sequence[tuple[ProfileRecord, str]],
    destination_records: Sequence[ProfileRecord],
    *,
    destination_prefix: str,
    claimed_destinations: Collection[str],
    allowed_prefixes: Sequence[str],
    source_signatures: Mapping[str, str] | None = None,
    destination_signatures: Mapping[str, str] | None = None,
) -> dict[str, str]:
    """Match remaining renumbered `__func_<N>` generics uniquely by
    `(generic_base, function_hash, len(counters), normalized_signature)`."""
    if not unmatched_sources or not allowed_prefixes:
        return {}
    require_signatures = (
        source_signatures is not None or destination_signatures is not None
    )
    src_sigs = source_signatures or {}
    dst_sigs = destination_signatures or {}
    allowed_bases = {generic_base(function_name) for _, function_name in unmatched_sources}
    prefix_len = len(destination_prefix)

    dest_by_sig: dict[tuple[str, int, int, str], list[str]] = {}
    for record in destination_records:
        if record.name in claimed_destinations or not record.name.startswith(destination_prefix):
            continue
        dest_fn = record.name[prefix_len:]
        if not is_renumbered_generic(dest_fn):
            continue
        base = generic_base(dest_fn)
        if base not in allowed_bases:
            continue
        if not any(dest_fn.startswith(prefix) for prefix in allowed_prefixes):
            continue
        ir_sig = ""
        if require_signatures:
            found_sig = dst_sigs.get(dest_fn)
            if found_sig is None:
                continue
            ir_sig = found_sig
        key = (base, record.function_hash, len(record.counters), ir_sig)
        dest_by_sig.setdefault(key, []).append(record.name)

    if not dest_by_sig:
        return {}

    src_by_sig: dict[tuple[str, int, int, str], list[str]] = {}
    for record, function_name in unmatched_sources:
        ir_sig = ""
        if require_signatures:
            found_sig = src_sigs.get(function_name)
            if found_sig is None:
                continue
            ir_sig = found_sig
        key = (generic_base(function_name), record.function_hash, len(record.counters), ir_sig)
        src_by_sig.setdefault(key, []).append(record.name)

    matched: dict[str, str] = {}
    for key, src_names in src_by_sig.items():
        dest_names = dest_by_sig.get(key, ())
        if len(src_names) == 1 and len(dest_names) == 1:
            matched[src_names[0]] = dest_names[0]
    return matched


def _collect_unmatched_generic_names(
    source_records: Sequence[ProfileRecord],
    destination_records: Sequence[ProfileRecord],
    *,
    source_prefix: str,
    destination_prefix: str,
    allowed_prefixes: Sequence[str],
    allowed_source_functions: Collection[str] | None = None,
) -> tuple[set[str], set[str]]:
    """Return `(source_fn_names, dest_fn_names)` of renumbered generics needing IR signature checks."""
    if not allowed_prefixes:
        return set(), set()
    destination_by_name = {record.name: record for record in destination_records}
    src_len = len(source_prefix)
    dst_len = len(destination_prefix)
    unmatched_sources: list[str] = []
    claimed: set[str] = set()
    for record in source_records:
        if not record.name.startswith(source_prefix):
            continue
        function_name = record.name[src_len:]
        destination_name = destination_prefix + function_name
        destination = destination_by_name.get(destination_name)
        if (
            destination is not None
            and destination.function_hash == record.function_hash
            and len(destination.counters) == len(record.counters)
        ):
            claimed.add(destination_name)
            continue
        if allowed_source_functions is not None and function_name not in allowed_source_functions:
            continue
        if any(function_name.startswith(prefix) for prefix in allowed_prefixes) and is_renumbered_generic(function_name):
            unmatched_sources.append(function_name)
    if not unmatched_sources:
        return set(), set()
    allowed_bases = {generic_base(name) for name in unmatched_sources}
    dest_candidates: set[str] = set()
    for record in destination_records:
        if record.name in claimed or not record.name.startswith(destination_prefix):
            continue
        dest_fn = record.name[dst_len:]
        if (
            is_renumbered_generic(dest_fn)
            and generic_base(dest_fn) in allowed_bases
            and any(dest_fn.startswith(prefix) for prefix in allowed_prefixes)
        ):
            dest_candidates.add(dest_fn)
    if not dest_candidates:
        return set(), set()
    return set(unmatched_sources), dest_candidates


def _signatures_from_bitcode(
    toolchain: Toolchain,
    bitcode: pathlib.Path,
    candidate_names: Collection[str],
    *,
    log_dir: pathlib.Path,
    label: str,
) -> dict[str, str]:
    if not candidate_names:
        return {}
    names_file = log_dir / f"{label}-generic-candidates.txt"
    write_text(names_file, "\n".join(sorted(candidate_names)) + "\n", f"{label} generic candidate list")
    try:
        result = run_checked(
            (
                sys.executable,
                "-m",
                "scripts.pgso.profile_supplement",
                "--libllvm",
                str(toolchain.libllvm),
                "--bitcode",
                str(bitcode),
                "--names-file",
                str(names_file),
            ),
            cwd=pathlib.Path(__file__).resolve().parents[2],
            env=os.environ.copy(),
            timeout_s=120,
            log_path=log_dir / f"{label}-generic-signatures.json",
            require_empty_stderr=True,
        )
    finally:
        with contextlib.suppress(OSError):
            names_file.unlink(missing_ok=True)
    return extract_normalized_ir_signatures(result.stdout, candidate_names)


def _bitcode_signature_pair(
    toolchain: Toolchain,
    *,
    source_text: str | None = None,
    destination_text: str | None = None,
    source_records: Sequence[ProfileRecord] | None = None,
    destination_records: Sequence[ProfileRecord] | None = None,
    source_module: str,
    destination_module: str,
    allowed_prefixes: Sequence[str],
    allowed_source_functions: Collection[str] | None,
    source_bitcode: pathlib.Path | None,
    destination_bitcode: pathlib.Path | None,
    log_dir: pathlib.Path,
) -> tuple[dict[str, str] | None, dict[str, str] | None]:
    if (source_bitcode is None) != (destination_bitcode is None):
        raise PgsoError(
            "both source and destination bitcode are required for generic signature verification"
        )
    if source_bitcode is None or destination_bitcode is None:
        return None, None
    for path, label in (
        (source_bitcode, "source bitcode"),
        (destination_bitcode, "destination bitcode"),
    ):
        if missing_or_empty(path, label):
            raise PgsoError(f"{label} is missing or empty: {path}")
    if not allowed_prefixes:
        return None, None
    parsed_source = (
        source_records if source_records is not None else _parse_profile(source_text or "")
    )
    parsed_destination = (
        destination_records
        if destination_records is not None
        else _parse_profile(destination_text or "")
    )
    src_names, dst_names = _collect_unmatched_generic_names(
        parsed_source,
        parsed_destination,
        source_prefix=f"{source_module};",
        destination_prefix=f"{destination_module};",
        allowed_prefixes=allowed_prefixes,
        allowed_source_functions=allowed_source_functions,
    )
    if not src_names or not dst_names:
        return None, None
    return (
        _signatures_from_bitcode(toolchain, source_bitcode, src_names, log_dir=log_dir, label="source"),
        _signatures_from_bitcode(toolchain, destination_bitcode, dst_names, log_dir=log_dir, label="destination"),
    )


def extract_compatible_profile(
    production_text: str,
    benchmark_text: str,
    *,
    source_module: str,
    destination_module: str,
    allowed_prefixes: Sequence[str],
    speed_functions: Sequence[str],
    source_ir_text: str | None = None,
    destination_ir_text: str | None = None,
    source_signatures: Mapping[str, str] | None = None,
    destination_signatures: Mapping[str, str] | None = None,
    _production_records: Sequence[ProfileRecord] | None = None,
    _benchmark_records: Sequence[ProfileRecord] | None = None,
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

    production_records = (
        _production_records
        if _production_records is not None
        else _parse_profile(production_text)
    )
    benchmark_records = (
        _benchmark_records
        if _benchmark_records is not None
        else _parse_profile(benchmark_text)
    )
    cold_threshold = _cold_counter_threshold(production_records)
    target_peak = _supplement_target_peak(cold_threshold)
    source_prefix = f"{source_module};"
    destination_prefix = f"{destination_module};"
    src_len = len(source_prefix)
    dst_len = len(destination_prefix)
    production_by_name = {record.name: record for record in production_records}
    production_functions = tuple(
        record.name[dst_len:]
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

    candidates: list[tuple[ProfileRecord, str, str | None]] = []
    unmatched_generics: list[tuple[ProfileRecord, str]] = []
    for record in benchmark_records:
        if not record.name.startswith(source_prefix):
            continue
        function_name = record.name[src_len:]
        if function_name not in speed_function_set:
            continue
        if not any(function_name.startswith(prefix) for prefix in allowed_prefixes):
            continue
        destination_name = destination_prefix + function_name
        destination = production_by_name.get(destination_name)
        if (
            destination is not None
            and destination.function_hash == record.function_hash
            and len(destination.counters) == len(record.counters)
        ):
            candidates.append((record, function_name, destination_name))
        elif is_renumbered_generic(function_name):
            candidates.append((record, function_name, None))
            unmatched_generics.append((record, function_name))

    fallback_map: dict[str, str] = {}
    if unmatched_generics:
        claimed_destinations = {
            destination_prefix + record.name[src_len:]
            for record in benchmark_records
            if record.name.startswith(source_prefix)
            and (dst := production_by_name.get(destination_prefix + record.name[src_len:])) is not None
            and dst.function_hash == record.function_hash
            and len(dst.counters) == len(record.counters)
        }
        src_sigs = source_signatures
        dst_sigs = destination_signatures
        if source_ir_text is not None or destination_ir_text is not None:
            wanted_src = {fn for _, fn in unmatched_generics}
            allowed_bases = {generic_base(fn) for fn in wanted_src}
            wanted_dst = {
                record.name[dst_len:]
                for record in production_records
                if record.name not in claimed_destinations
                and record.name.startswith(destination_prefix)
                and is_renumbered_generic(record.name[dst_len:])
                and generic_base(record.name[dst_len:]) in allowed_bases
                and any(record.name[dst_len:].startswith(prefix) for prefix in allowed_prefixes)
            }
            src_sigs = extract_normalized_ir_signatures(source_ir_text or "", wanted_src)
            dst_sigs = extract_normalized_ir_signatures(destination_ir_text or "", wanted_dst)
        fallback_map = _match_renumbered_generics(
            unmatched_generics,
            production_records,
            destination_prefix=destination_prefix,
            claimed_destinations=claimed_destinations,
            allowed_prefixes=allowed_prefixes,
            source_signatures=src_sigs,
            destination_signatures=dst_sigs,
        )

    selected: list[tuple[ProfileRecord, str, str, ProfileRecord, tuple[int, ...]]] = []
    total_counter_value = 0
    for record, _function_name, exact_destination in candidates:
        destination_name = exact_destination or fallback_map.get(record.name)
        if destination_name is None or max(record.counters) == 0:
            continue
        destination_record = production_by_name[destination_name]
        deficit = _peak_aligned_deficit(
            record.counters,
            destination_record.counters,
            target_peak,
        )
        counters = _normalized_counters(record.counters, deficit)
        selected.append(
            (record, destination_name, record.name, destination_record, counters)
        )
        total_counter_value += sum(counters)

    if not selected:
        raise PgsoError("workload profile has no compatible nonzero functions")

    if total_counter_value == 0:
        # Every compatible function is already at or above `target_peak`; keep a
        # minimal count of 1 on the first function's peak block so the emitted
        # supplement preserves `normalized_counter_total > 0` without distorting
        # existing production counts or branch ratios.
        first_record, first_dest, first_src, first_prod, first_counters = selected[0]
        peak_index = first_record.counters.index(max(first_record.counters))
        bumped = list(first_counters)
        bumped[peak_index] = 1
        selected[0] = (first_record, first_dest, first_src, first_prod, tuple(bumped))
        total_counter_value = 1

    blocks: list[str] = []
    names: list[str] = []
    source_names: list[str] = []
    for record, destination_name, source_name, _destination, counters in selected:
        normalized_lines, _ = _normalized_record_lines(
            record,
            destination_name,
            0,
            counters=counters,
        )
        names.append(destination_name)
        source_names.append(source_name)
        blocks.append("\n".join(normalized_lines))

    pad_counters = _cutoff_balance_pad_counters(selected, cold_threshold)
    if pad_counters:
        pad_name = f"{destination_prefix}{SUPPLEMENT_PAD_PREFIX}{source_module}"
        suffix = 2
        while pad_name in production_by_name:
            pad_name = (
                f"{destination_prefix}{SUPPLEMENT_PAD_PREFIX}{source_module}.{suffix}"
            )
            suffix += 1
        blocks.append(
            "\n".join(
                (
                    pad_name,
                    "# Func Hash:",
                    "1",
                    "# Num Counters:",
                    str(len(pad_counters)),
                    "# Counter Values:",
                    *(str(value) for value in pad_counters),
                )
            )
        )
        total_counter_value += sum(pad_counters)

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
    allowed_fallback_prefixes: Sequence[str] = (),
    allowed_fallback_functions: Collection[str] | None = None,
    verified_renames: Mapping[str, str] | None = None,
    source_ir_text: str | None = None,
    destination_ir_text: str | None = None,
    source_signatures: Mapping[str, str] | None = None,
    destination_signatures: Mapping[str, str] | None = None,
    _production_records: Sequence[ProfileRecord] | None = None,
    _benchmark_records: Sequence[ProfileRecord] | None = None,
) -> MappedProfile:
    if not source_module or ";" in source_module:
        raise PgsoError("invalid production profile module name")
    if not destination_module or ";" in destination_module:
        raise PgsoError("invalid benchmark profile module name")
    production_records = (
        _production_records
        if _production_records is not None
        else _parse_profile(production_text)
    )
    benchmark_records = (
        _benchmark_records
        if _benchmark_records is not None
        else _parse_profile(benchmark_text)
    )
    source_prefix = f"{source_module};"
    destination_prefix = f"{destination_module};"
    src_len = len(source_prefix)
    dst_len = len(destination_prefix)
    benchmark_by_name = {record.name: record for record in benchmark_records}
    allowed_fn_set = (
        set(allowed_fallback_functions) if allowed_fallback_functions is not None else None
    )

    compatible: list[str] = []
    blocks: list[str] = []
    verified_slots: list[tuple[int, ProfileRecord, str, str]] = []
    fallback_slots: list[tuple[int, ProfileRecord, str]] = []
    total_counter_value = 0
    for index, record in enumerate(production_records):
        total_counter_value += sum(record.counters)
        if record.name.startswith(source_prefix):
            function_name = record.name[src_len:]
            destination_name = destination_prefix + function_name
            destination = benchmark_by_name.get(destination_name)
            if (
                destination is not None
                and destination.function_hash == record.function_hash
                and len(destination.counters) == len(record.counters)
            ):
                compatible.append(function_name)
                blocks.append("\n".join((destination_name, *record.lines[1:])))
                continue
            if verified_renames is not None:
                renamed_fn = verified_renames.get(function_name)
                if (
                    renamed_fn is not None
                    and allowed_fallback_prefixes
                    and (allowed_fn_set is None or function_name in allowed_fn_set)
                    and any(function_name.startswith(prefix) for prefix in allowed_fallback_prefixes)
                ):
                    if (
                        not any(renamed_fn.startswith(prefix) for prefix in allowed_fallback_prefixes)
                        or not is_renumbered_generic(function_name)
                        or not is_renumbered_generic(renamed_fn)
                        or generic_base(function_name) != generic_base(renamed_fn)
                    ):
                        raise PgsoError(
                            f"invalid verified rename: {function_name} -> {renamed_fn}"
                        )
                    verified_slots.append((index, record, function_name, renamed_fn))
            elif (
                allowed_fallback_prefixes
                and (allowed_fn_set is None or function_name in allowed_fn_set)
                and any(function_name.startswith(prefix) for prefix in allowed_fallback_prefixes)
                and is_renumbered_generic(function_name)
            ):
                fallback_slots.append((index, record, function_name))
        summary_name = (
            f"{destination_prefix}__fx_profile_summary."
            f"{index}.{record.function_hash}"
        )
        blocks.append("\n".join((summary_name, *record.lines[1:])))

    if verified_slots:
        claimed_destinations = {destination_prefix + name for name in compatible}
        exact_by_index = {
            index: record.name[src_len:]
            for index, record in enumerate(production_records)
            if record.name.startswith(source_prefix)
            and (destination_prefix + record.name[src_len:]) in claimed_destinations
        }
        verified_by_index: dict[int, str] = {}
        for index, record, _fn, renamed_fn in verified_slots:
            renamed_dest_name = destination_prefix + renamed_fn
            if renamed_dest_name in claimed_destinations:
                raise PgsoError(
                    f"verified rename collides on destination function: {renamed_fn}"
                )
            renamed_dest = benchmark_by_name.get(renamed_dest_name)
            if (
                renamed_dest is not None
                and renamed_dest.function_hash == record.function_hash
                and len(renamed_dest.counters) == len(record.counters)
            ):
                claimed_destinations.add(renamed_dest_name)
                blocks[index] = "\n".join((renamed_dest_name, *record.lines[1:]))
                verified_by_index[index] = renamed_fn
        if verified_by_index:
            compatible = [
                name
                for index in range(len(production_records))
                if (name := exact_by_index.get(index) or verified_by_index.get(index)) is not None
            ]

    if fallback_slots:
        claimed_destinations = {destination_prefix + name for name in compatible}
        unmatched_sources = [(record, fn) for _, record, fn in fallback_slots]
        src_sigs = source_signatures
        dst_sigs = destination_signatures
        if source_ir_text is not None or destination_ir_text is not None:
            wanted_src = {fn for _, fn in unmatched_sources}
            allowed_bases = {generic_base(fn) for fn in wanted_src}
            wanted_dst = {
                record.name[dst_len:]
                for record in benchmark_records
                if record.name not in claimed_destinations
                and record.name.startswith(destination_prefix)
                and is_renumbered_generic(record.name[dst_len:])
                and generic_base(record.name[dst_len:]) in allowed_bases
                and any(record.name[dst_len:].startswith(prefix) for prefix in allowed_fallback_prefixes)
            }
            src_sigs = extract_normalized_ir_signatures(source_ir_text or "", wanted_src)
            dst_sigs = extract_normalized_ir_signatures(destination_ir_text or "", wanted_dst)
        fallback_map = _match_renumbered_generics(
            unmatched_sources,
            benchmark_records,
            destination_prefix=destination_prefix,
            claimed_destinations=claimed_destinations,
            allowed_prefixes=allowed_fallback_prefixes,
            source_signatures=src_sigs,
            destination_signatures=dst_sigs,
        )
        if fallback_map:
            compatible_ordered: list[str] = []
            exact_by_index = {
                index: record.name[src_len:]
                for index, record in enumerate(production_records)
                if record.name.startswith(source_prefix)
                and (destination_prefix + record.name[src_len:]) in claimed_destinations
            }
            fallback_by_index: dict[int, str] = {}
            for index, record, _fn in fallback_slots:
                mapped_name = fallback_map.get(record.name)
                if mapped_name is not None:
                    blocks[index] = "\n".join((mapped_name, *record.lines[1:]))
                    fallback_by_index[index] = mapped_name[dst_len:]
            for index in range(len(production_records)):
                name = exact_by_index.get(index) or fallback_by_index.get(index)
                if name is not None:
                    compatible_ordered.append(name)
            compatible = compatible_ordered

    return MappedProfile(
        text=(
            "# IR level Instrumentation Flag\n:ir\n"
            + "\n\n".join(blocks)
            + "\n"
        ),
        compatible_function_names=tuple(compatible),
        total_counter_value=total_counter_value,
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
            TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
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


def _build_supplement_from_texts(
    toolchain: Toolchain,
    *,
    production_text: pathlib.Path,
    benchmark_text: pathlib.Path,
    benchmark_ir: pathlib.Path,
    source_module: str,
    destination_module: str,
    allowed_prefixes: Sequence[str],
    production_bitcode: pathlib.Path | None,
    benchmark_bitcode: pathlib.Path | None,
    log_dir: pathlib.Path,
) -> ProfileSupplement:
    production_profile_text = read_text(production_text, "production text profile")
    benchmark_profile_text = read_text(benchmark_text, "benchmark text profile")
    need_bitcode = production_bitcode is not None or benchmark_bitcode is not None
    production_records = _parse_profile(production_profile_text) if need_bitcode else None
    benchmark_records = _parse_profile(benchmark_profile_text) if need_bitcode else None
    speed_functions = speed_shaped_functions(
        read_text(benchmark_ir, "benchmark profile-use IR", errors="replace"),
        allowed_prefixes,
        benchmark_text=None if benchmark_records is not None else benchmark_profile_text,
        benchmark_records=benchmark_records,
        source_module=source_module,
    )
    src_sigs, dst_sigs = _bitcode_signature_pair(
        toolchain,
        source_records=benchmark_records,
        destination_records=production_records,
        source_module=source_module,
        destination_module=destination_module,
        allowed_prefixes=allowed_prefixes,
        allowed_source_functions=speed_functions,
        source_bitcode=benchmark_bitcode,
        destination_bitcode=production_bitcode,
        log_dir=log_dir,
    )
    return extract_compatible_profile(
        production_profile_text,
        benchmark_profile_text,
        source_module=source_module,
        destination_module=destination_module,
        allowed_prefixes=allowed_prefixes,
        speed_functions=speed_functions,
        source_signatures=src_sigs,
        destination_signatures=dst_sigs,
        _production_records=production_records,
        _benchmark_records=benchmark_records,
    )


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
    production_bitcode: pathlib.Path | None = None,
    benchmark_bitcode: pathlib.Path | None = None,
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
        supplement = _build_supplement_from_texts(
            toolchain,
            production_text=production_text,
            benchmark_text=benchmark_text,
            benchmark_ir=benchmark_ir,
            source_module=source_module,
            destination_module=destination_module,
            allowed_prefixes=allowed_prefixes,
            production_bitcode=production_bitcode,
            benchmark_bitcode=benchmark_bitcode,
            log_dir=log_dir,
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
    allowed_fallback_prefixes: Sequence[str] = (),
    allowed_fallback_functions: Collection[str] | None = None,
    verified_renames: Mapping[str, str] | None = None,
    production_bitcode: pathlib.Path | None = None,
    benchmark_bitcode: pathlib.Path | None = None,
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
        production_profile_text = read_text(production_text, "production text profile")
        benchmark_profile_text = read_text(benchmark_text, "benchmark text profile")
        need_bitcode = production_bitcode is not None or benchmark_bitcode is not None
        production_records = _parse_profile(production_profile_text) if need_bitcode else None
        benchmark_records = _parse_profile(benchmark_profile_text) if need_bitcode else None
        src_sigs, dst_sigs = _bitcode_signature_pair(
            toolchain,
            source_records=production_records,
            destination_records=benchmark_records,
            source_module=source_module,
            destination_module=destination_module,
            allowed_prefixes=allowed_fallback_prefixes,
            allowed_source_functions=allowed_fallback_functions,
            source_bitcode=production_bitcode,
            destination_bitcode=benchmark_bitcode,
            log_dir=log_dir,
        )
        mapped = map_production_profile(
            production_profile_text,
            benchmark_profile_text,
            source_module=source_module,
            destination_module=destination_module,
            allowed_fallback_prefixes=allowed_fallback_prefixes,
            allowed_fallback_functions=allowed_fallback_functions,
            verified_renames=verified_renames,
            source_signatures=src_sigs,
            destination_signatures=dst_sigs,
            _production_records=production_records,
            _benchmark_records=benchmark_records,
        )
        write_text(output_text, mapped.text, "mapped benchmark text profile")
        progress.started.add(temporary)
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "merge",
                TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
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
                TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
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


def _dump_bitcode_functions(libllvm_path: str, bitcode_path: str, names_path: str) -> int:
    """Print LLVM IR definitions for selected functions from a bitcode file."""
    names = [
        line.strip()
        for line in read_text(pathlib.Path(names_path), "generic function list").splitlines()
        if line.strip()
    ]
    if not names:
        return 0
    lib = ctypes.CDLL(libllvm_path)
    lib.LLVMContextCreate.restype = ctypes.c_void_p
    lib.LLVMContextDispose.argtypes = [ctypes.c_void_p]
    lib.LLVMCreateMemoryBufferWithContentsOfFile.argtypes = [
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_char_p),
    ]
    lib.LLVMCreateMemoryBufferWithContentsOfFile.restype = ctypes.c_int
    lib.LLVMDisposeMemoryBuffer.argtypes = [ctypes.c_void_p]
    lib.LLVMParseBitcodeInContext2.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    lib.LLVMParseBitcodeInContext2.restype = ctypes.c_int
    lib.LLVMDisposeModule.argtypes = [ctypes.c_void_p]
    lib.LLVMGetNamedFunction.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.LLVMGetNamedFunction.restype = ctypes.c_void_p
    lib.LLVMPrintValueToString.argtypes = [ctypes.c_void_p]
    lib.LLVMPrintValueToString.restype = ctypes.c_void_p
    lib.LLVMDisposeMessage.argtypes = [ctypes.c_void_p]

    ctx = lib.LLVMContextCreate()
    buf = ctypes.c_void_p()
    err = ctypes.c_char_p()
    mod = ctypes.c_void_p()
    try:
        if lib.LLVMCreateMemoryBufferWithContentsOfFile(os.fsencode(bitcode_path), ctypes.byref(buf), ctypes.byref(err)):
            msg = err.value.decode("utf-8", "replace") if err.value else "cannot read bitcode"
            raise PgsoError(f"failed to open bitcode {bitcode_path}: {msg}")
        if lib.LLVMParseBitcodeInContext2(ctx, buf, ctypes.byref(mod)):
            raise PgsoError(f"failed to parse bitcode {bitcode_path}")
        for name in names:
            fn = lib.LLVMGetNamedFunction(mod, name.encode("utf-8"))
            if not fn:
                continue
            raw_ptr = lib.LLVMPrintValueToString(fn)
            if raw_ptr:
                try:
                    text = ctypes.cast(raw_ptr, ctypes.c_char_p).value
                    if text:
                        sys.stdout.write(text.decode("utf-8", "replace"))
                        sys.stdout.write("\n")
                finally:
                    lib.LLVMDisposeMessage(raw_ptr)
    finally:
        if mod:
            lib.LLVMDisposeModule(mod)
        if buf:
            lib.LLVMDisposeMemoryBuffer(buf)
        if ctx:
            lib.LLVMContextDispose(ctx)
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    import argparse

    parser = argparse.ArgumentParser()
    parser.add_argument("--libllvm", required=True)
    parser.add_argument("--bitcode", required=True)
    parser.add_argument("--names-file", required=True)
    ns = parser.parse_args(argv)
    try:
        return _dump_bitcode_functions(ns.libllvm, ns.bitcode, ns.names_file)
    except (PgsoError, OSError) as error:
        show_error("profile_supplement", error)
        return 1


if __name__ == "__main__":
    sys.exit(main())
