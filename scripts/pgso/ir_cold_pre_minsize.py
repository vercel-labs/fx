#!/usr/bin/env python3
"""Single-module cold pre-minsize IR, profile, and convergence helpers for PGSO.

    ir_cold_pre_minsize.py --libllvm <libLLVM> inspect [--output <json>] <in.bc>
    ir_cold_pre_minsize.py --libllvm <libLLVM> mark-cold --functions <list> <in.bc> <out.bc>
    ir_cold_pre_minsize.py rename-profile --drop-functions <list> <in.proftext> <out.proftext>

Marks known-cold functions `minsize` + `cold` on the post-preparation module
before `PreInliner` and `pgo-instr-use` run in the same single closed-world
module (no module split, no linkage changes, no symbol promotion). Dropped cold
profile records are renamed to synthetic `__pgso_cold_pad_<idx>` entries so the
`ProfileSummary` histogram and cold cutoff stay bit-for-bit identical while
`pgo-instr-use` skips matching cold functions with zero hash warnings.

Convergence rule:
1. On shipped `fx`, verify every prefix in `RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES`
   matches at least one defined function in the post-prep module (otherwise fall
   back to the base path), then seed `cold_mark` from
   `(cold_reachable(base_min | startup_cold_callees) & all_defined) -
   keep_cone(base_hot | base_opt | protected | prefix_kept)`.
2. Each round keeps `drop_prof == cold_mark`, verifies `ProfileSummary` is
   unchanged, marks `cold_mark` functions `minsize` + `cold`, and runs post-prep
   `pgo-instr-use`.
3. If `pgo-instr-use` emits hash-mismatch or new return-path warnings, unmark
   expanding cones around warned hot/startup/k-root functions (taking precedence
   over cold updates), unmark cones around warned pinned functions when cold
   callees remain, or force-cold non-hot warned functions so their profile
   records are renamed.
4. Once warnings clear, inspect the output hot `-O2` set. If hot functions went
   missing or hot/startup/protected extra functions appeared, pin and unmark
   their cold callers, callees, or (as a fallback) up to 3-hop ancestor sibling
   callees, then repeat.
5. After convergence, mark remaining cold-only extra survivors `minsize` +
   `cold`, verify exact hot `-O2` / startup `optsize` / public symbol sets, and
   install the result. On shipped `fx`, hot and startup sets allow zero
   exceptions; non-`fx` benchmark harnesses allow only unprofiled, unprotected
   functions inlined at `-O2` whose callees stay non-`minsize`.
6. Any guard trip or non-convergence falls back to the unmodified base bitcode.
"""

from __future__ import annotations

import argparse
import ctypes as C
import json
import os
import pathlib
import re
import sys
from collections.abc import Iterable, Mapping
from typing import Any

if __package__ in (None, ""):
    _REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
    if str(_REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(_REPO_ROOT))

from scripts.pgso.model import (
    PgsoError,
    checked_is_dir,
    checked_is_file,
    path_error,
    read_text,
    write_text,
)
from scripts.pgso.runner import PipelineCancelled
from scripts.zig_imports import display, show_error

MAX_SMALL_CALLEE_INSNS = 150
MAX_HOT_DIFF_PIN_INSNS = 1000
PROFILE_SUMMARY_CUTOFF_COLD = 600_000
ATTR_INDEX_FUNCTION = 0xFFFFFFFF

RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES: tuple[str, ...] = (
    "ui.transcript.full_transcript_worker.",
    "ui.full_transcript_screen.",
    "core.session.command_replay_store.",
    "ui.render_engine.assistant_wrap.",
    "core.shared.text_utils.IncrementalTerminalSafeEncoder.",
    "core.tooling.command_output_content.CanonicalOutput.",
)

_HASH_MISMATCH_RE = re.compile(r"hash mismatch\)\s+(.+?)(?:\s+Hash\s*=|$)")
_RETURN_PATH_RE = re.compile(
    r"Profile in (\S(?:(?:(?! partially ignored).)*\S)?) partially ignored, possibly due to the lack of a return path\."
)


def extract_hash_mismatch_functions(stderr: str) -> set[str]:
    """Return function names mentioned in LLVM PGO hash-mismatch warnings."""
    found: set[str] = set()
    for line in stderr.splitlines():
        match = _HASH_MISMATCH_RE.search(line)
        if match is not None and match.group(1).strip():
            found.add(match.group(1).strip())
    return found


_RETURN_PATH_SUFFIX = " partially ignored, possibly due to the lack of a return path."


def extract_return_path_warning_functions(stderr: str) -> set[str]:
    """Return function names mentioned in LLVM PGO lack-of-return-path warnings."""
    found: set[str] = set()
    for line in stderr.splitlines():
        if _RETURN_PATH_SUFFIX not in line:
            continue
        match = _RETURN_PATH_RE.search(line)
        if match is not None and match.group(1).strip():
            found.add(match.group(1).strip())
    return found


def require_zero_hash_warnings(stderr: str) -> None:
    """Fail closed if LLVM profile-use emitted any hash or CFG mismatch warning."""
    mismatched = sorted(extract_hash_mismatch_functions(stderr))
    if mismatched:
        preview = ", ".join(mismatched[:10])
        suffix = f" (+{len(mismatched) - 10} more)" if len(mismatched) > 10 else ""
        raise PgsoError(
            f"cold pre-minsize profile-use reported {len(mismatched)} hash mismatch warning(s): "
            f"{preview}{suffix}"
        )
    for line in stderr.splitlines():
        lowered = line.lower()
        if "hash mismatch" in lowered or "control flow change detected" in lowered:
            raise PgsoError(
                f"cold pre-minsize profile-use reported mismatch warning: {line.strip()}"
            )


def check_profile_summary_equal(original_summary: str, renamed_summary: str) -> None:
    """Fail closed if any field of `llvm-profdata show --detailed-summary` differs."""
    orig_lines = [line.strip() for line in original_summary.splitlines() if line.strip()]
    new_lines = [line.strip() for line in renamed_summary.splitlines() if line.strip()]
    if not orig_lines:
        raise PgsoError("original ProfileSummary output was empty")
    if orig_lines == new_lines:
        return
    diffs: list[str] = []
    for idx in range(max(len(orig_lines), len(new_lines))):
        a = orig_lines[idx] if idx < len(orig_lines) else "<missing>"
        b = new_lines[idx] if idx < len(new_lines) else "<missing>"
        if a != b:
            diffs.append(f"line {idx + 1}: original={a!r}, renamed={b!r}")
            if len(diffs) >= 5:
                break
    raise PgsoError("renamed profile changed ProfileSummary: " + "; ".join(diffs))


def rename_profile_text(proftext: str, drop_functions: Iterable[str]) -> tuple[str, dict[str, int]]:
    """Rename dropped cold function records to `__pgso_cold_pad_<idx>`."""
    dropped = set(drop_functions)
    lines = proftext.splitlines()
    out_lines: list[str] = []
    kept = 0
    renamed = 0
    idx = 0
    total = len(lines)
    while idx < total:
        stripped = lines[idx].strip()
        if (
            stripped
            and not stripped.startswith("#")
            and idx + 1 < total
            and lines[idx + 1].startswith("# Func Hash:")
        ):
            fn_name = _profile_record_function_name(stripped)
            end = idx + 1
            while end < total and lines[end].strip() != "":
                end += 1
            if fn_name in dropped:
                renamed += 1
                out_lines.append(f"__pgso_cold_pad_{renamed}")
                out_lines.extend(lines[idx + 1 : end])
                out_lines.append("")
            else:
                kept += 1
                out_lines.extend(lines[idx:end])
                out_lines.append("")
            idx = end + 1
        else:
            out_lines.append(lines[idx])
            idx += 1
    return ("\n".join(out_lines) + ("\n" if out_lines else "")), {"kept": kept, "renamed": renamed}


def _profile_record_function_name(record_name: str) -> str:
    """Return the function name in an LLVM text profile record name.

    LLVM names a local function `<file>;<name>`, and older LLVM used
    `<file>:<name>`. A Zig name can hold `:` in brackets, as in
    `array_list.Aligned([:0]const u8,null).append`, so only a `:` prefix
    without `(` or `[` is a file.
    """
    if ";" in record_name:
        return record_name.split(";", 1)[1]
    prefix, colon, rest = record_name.partition(":")
    if colon and "(" not in prefix and "[" not in prefix:
        return rest
    return record_name


def profiled_function_names(proftext: str) -> set[str]:
    """Return the set of function names present in an LLVM text profile."""
    names: set[str] = set()
    lines = proftext.splitlines()
    idx = 0
    total = len(lines)
    while idx < total:
        stripped = lines[idx].strip()
        if (
            stripped
            and not stripped.startswith("#")
            and idx + 1 < total
            and lines[idx + 1].startswith("# Func Hash:")
        ):
            fn_name = _profile_record_function_name(stripped)
            names.add(fn_name)
            idx += 2
        else:
            idx += 1
    return names


def probe_hot_function_names(
    listing_text: str,
    *,
    min_count: int = 1000,
) -> set[str]:
    """Return functions in `llvm-profdata show --all-functions --counts` with peak count >= `min_count`."""
    hot: set[str] = set()
    current: str | None = None
    peak = 0
    for line in listing_text.splitlines():
        stripped = line.strip()
        if line.startswith("  ") and not line.startswith("    ") and stripped.endswith(":"):
            if current is not None and peak >= min_count:
                hot.add(current)
            raw_name = stripped[:-1]
            current = _profile_record_function_name(raw_name)
            peak = 0
        elif current is not None and stripped.startswith("Function count:"):
            try:
                value = int(stripped.split(":", 1)[1].strip())
            except ValueError:
                continue
            if value > peak:
                peak = value
        elif current is not None and stripped.startswith("Block counts:"):
            for token in re.findall(r"\d+", stripped):
                value = int(token)
                if value > peak:
                    peak = value
    if current is not None and peak >= min_count:
        hot.add(current)
    return hot


def profile_hot_function_names(
    proftext: str,
    *,
    cutoff: int = PROFILE_SUMMARY_CUTOFF_COLD,
) -> set[str]:
    """Return profiled functions whose max counter is at or above LLVM's cold cutoff.

    Synthetic histogram padding records (`__fx_profile_summary.*` and
    `__pgso_cold_pad_*`) contribute to the global cutoff threshold, as LLVM's
    `ProfileSummary` does, but are never returned as function names.
    """
    lines = proftext.splitlines()
    total_lines = len(lines)
    all_counters: list[int] = []
    function_peaks: list[tuple[str, int]] = []
    idx = 0
    while idx < total_lines:
        stripped = lines[idx].strip()
        if (
            stripped
            and not stripped.startswith("#")
            and idx + 5 < total_lines
            and lines[idx + 1].startswith("# Func Hash:")
            and lines[idx + 3].startswith("# Num Counters:")
            and lines[idx + 5].startswith("# Counter Values:")
        ):
            try:
                num_counters = int(lines[idx + 4].strip())
                raw_counts = lines[idx + 6 : idx + 6 + num_counters]
                if num_counters <= 0 or len(raw_counts) != num_counters:
                    idx += 2
                    continue
                counters = [int(value.strip()) for value in raw_counts]
            except ValueError:
                idx += 2
                continue
            all_counters.extend(counters)
            fn_name = _profile_record_function_name(stripped)
            if not fn_name.startswith(("__fx_profile_summary.", "__pgso_cold_pad_")):
                function_peaks.append((fn_name, max(counters)))
            idx += 6 + num_counters
        else:
            idx += 1
    total_count = sum(all_counters)
    if total_count <= 0:
        return set()
    all_counters.sort(reverse=True)
    target = (total_count * cutoff + 999_999) // 1_000_000
    accumulated = 0
    cold_threshold = all_counters[-1]
    for value in all_counters:
        accumulated += value
        if accumulated >= target:
            cold_threshold = value
            break
    return {
        fn_name
        for fn_name, peak in function_peaks
        if peak > 0 and peak >= cold_threshold
    }


def invert_call_graph(callees: Mapping[str, Iterable[str]]) -> dict[str, set[str]]:
    """Return a caller lookup map from a `caller -> callees` adjacency mapping."""
    callers: dict[str, set[str]] = {}
    for caller, targets in callees.items():
        for callee in targets:
            callers.setdefault(callee, set()).add(caller)
    return callers


def compute_keep_cone(
    k_roots: Iterable[str],
    callees: Mapping[str, Iterable[str]],
    insns: Mapping[str, int],
    *,
    max_small_insns: int = MAX_SMALL_CALLEE_INSNS,
) -> set[str]:
    """Transitive closure of small (`<= max_small_insns`) callees reachable from `k_roots`."""
    cone = set(k_roots)
    frontier = set(k_roots)
    while frontier:
        nxt = {
            callee
            for fn in frontier
            for callee in callees.get(fn, ())
            if callee not in cone and insns.get(callee, max_small_insns + 1) <= max_small_insns
        }
        cone |= nxt
        frontier = nxt
    return cone


def expand_hash_warning_cone(
    fn: str,
    callees: Mapping[str, Iterable[str]],
    insns: Mapping[str, int],
    *,
    hops: int,
    max_small_insns: int = MAX_SMALL_CALLEE_INSNS,
) -> set[str]:
    """Expand `hops` call-graph hops from `fn` plus small transitive callees."""
    reached = {fn}
    frontier = {fn}
    for _ in range(max(1, hops)):
        nxt = {
            callee
            for cur in frontier
            for callee in callees.get(cur, ())
            if callee not in reached
        }
        reached |= nxt
        frontier = nxt
    return compute_keep_cone(reached, callees, insns, max_small_insns=max_small_insns)


def _expand_warning_cone_to_progress(
    fn: str,
    callees: Mapping[str, Iterable[str]],
    insns: Mapping[str, int],
    target_cold: set[str],
    *,
    min_hops: int,
    max_small_insns: int = MAX_SMALL_CALLEE_INSNS,
) -> set[str]:
    """Expand at least `min_hops` from `fn`, advancing until the cone hits `target_cold`."""
    reached = {fn}
    frontier = {fn}
    depth = 0
    target_depth = max(1, min_hops)
    while frontier:
        depth += 1
        nxt = {
            callee
            for cur in frontier
            for callee in callees.get(cur, ())
            if callee not in reached
        }
        if not nxt:
            break
        reached |= nxt
        frontier = nxt
        if depth >= target_depth:
            cone = compute_keep_cone(reached, callees, insns, max_small_insns=max_small_insns)
            if not target_cold or (cone & target_cold):
                return cone
    return compute_keep_cone(reached, callees, insns, max_small_insns=max_small_insns)


def compute_cold_reachable(
    base_minsize: Iterable[str],
    callees: Mapping[str, Iterable[str]],
) -> set[str]:
    """Return every function reachable from `base_minsize` along `callees`."""
    seen = set(base_minsize)
    stack = list(seen)
    while stack:
        cur = stack.pop()
        for callee in callees.get(cur, ()):
            if callee not in seen:
                seen.add(callee)
                stack.append(callee)
    return seen


def nearest_cold_callers(
    fn: str,
    callers: Mapping[str, Iterable[str]],
    cold_mark: set[str],
    *,
    max_hops: int = 6,
) -> set[str]:
    """Return the shallowest callers of `fn` (within `max_hops`) present in `cold_mark`."""
    seen = {fn}
    frontier = {fn}
    for _ in range(max_hops):
        nxt = {
            caller
            for cur in frontier
            for caller in callers.get(cur, ())
            if caller not in seen
        }
        if not nxt:
            break
        hits = nxt & cold_mark
        if hits:
            return hits
        seen |= nxt
        frontier = nxt
    return set()


def validate_keep_prefixes(
    all_defined: Iterable[str],
    prefixes: Iterable[str],
) -> None:
    """Raise PgsoError if any keep prefix matches zero defined functions."""
    defined = set(all_defined)
    missing = [
        prefix for prefix in prefixes if not any(fn.startswith(prefix) for fn in defined)
    ]
    if missing:
        raise PgsoError(
            "cold pre-minsize keep prefix matched no defined functions: "
            + ", ".join(missing)
        )


def initial_cold_mark(
    base_hot: set[str],
    base_opt: set[str],
    base_min: set[str],
    protected: set[str],
    prep_info: Mapping[str, Any],
    *,
    require_keep_prefixes: bool = False,
) -> tuple[set[str], set[str]]:
    """Compute `(k_roots, initial_cold_mark)` from baseline and post-prep IR."""
    all_defined = set(prep_info["all_defined"])
    if require_keep_prefixes:
        validate_keep_prefixes(all_defined, RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES)
    prep_callees = prep_info["callees"]
    prep_insns = prep_info["insns"]
    resume_full_transcript = {
        fn for fn in all_defined if fn.startswith(RESUME_FULL_TRANSCRIPT_KEEP_PREFIXES)
    }
    k_roots = base_hot | base_opt | protected | resume_full_transcript
    keep_cone = compute_keep_cone(k_roots, prep_callees, prep_insns)
    startup_cold_callees = {
        callee
        for fn in base_opt
        for callee in prep_callees.get(fn, ())
        if callee not in keep_cone
    }
    cold_reachable = compute_cold_reachable(base_min | startup_cold_callees, prep_callees)
    return k_roots, (cold_reachable & all_defined) - keep_cone


def classify_unprofiled_bench_inlined(
    selector: str,
    missing_set: set[str],
    extra_set: set[str],
    cand_info: Mapping[str, Any],
    prep_callees: Mapping[str, Iterable[str]],
    profiled_names: set[str],
    protected: set[str],
) -> tuple[set[str], set[str]]:
    """Allow unprofiled non-protected `-O2`-inlined wrappers only on non-`fx` benchmarks."""
    if selector == "fx":
        return set(), set()
    cand_min = set(cand_info["minsize"])
    cand_all = set(cand_info["all_defined"])
    allowed_missing = {
        fn
        for fn in missing_set
        if fn not in profiled_names
        and fn not in protected
        and fn not in cand_all
        and not (set(prep_callees.get(fn, ())) & cand_min)
    }
    inlined_callees = {
        callee
        for fn in allowed_missing
        for callee in prep_callees.get(fn, ())
    }
    cand_callers_of = invert_call_graph(cand_info.get("callees", {}))
    allowed_extra = {
        fn
        for fn in extra_set
        if fn not in profiled_names
        and fn not in protected
        and (
            fn in inlined_callees
            or (
                bool(cand_callers_of.get(fn))
                and all(
                    caller not in profiled_names and caller not in protected
                    for caller in cand_callers_of.get(fn, ())
                )
            )
        )
    }
    return allowed_missing, allowed_extra


def find_newly_exposed_excluded_callees(
    cand_info: Mapping[str, Any],
    base_callees: Mapping[str, Iterable[str]],
    excluded: set[str],
) -> list[str]:
    """Return functions reachable from `excluded` in `cand_info` along call edges
    that did not exist in `base_callees` (base `-O2` inlined them into an excluded
    caller, and cold pre-minsize forced them out-of-line)."""
    if not excluded:
        return []
    cand_callees = cand_info["callees"]
    exposed: set[str] = set()
    stack: list[str] = []
    for caller in excluded:
        base_set = base_callees.get(caller, ())
        for callee in cand_callees.get(caller, ()):
            if callee not in excluded and callee not in base_set and callee not in exposed:
                exposed.add(callee)
                stack.append(callee)
    while stack:
        cur = stack.pop()
        base_set = base_callees.get(cur, ())
        for callee in cand_callees.get(cur, ()):
            if callee not in excluded and callee not in base_set and callee not in exposed:
                exposed.add(callee)
                stack.append(callee)
    return sorted(exposed)


def select_force_cold_reclaim_targets(
    affected: Iterable[str],
    *,
    prep_callees: Mapping[str, Iterable[str]],
    prep_insns: Mapping[str, int],
    cold_mark: set[str],
    force_cold_warned: set[str],
    callee_hops: int,
) -> tuple[set[str], set[str]]:
    """Return `(reclaimed_callees, covered_affected)` for `affected` hot-diff
    functions whose direct/near callees were locked in `force_cold_warned`.
    Promotes only callees actually needed by `affected` so hot-diff recovery
    does not crawl upward into unrelated cold callers."""
    locked_cold = cold_mark & force_cold_warned
    if not locked_cold:
        return set(), set()
    reclaimed: set[str] = set()
    covered: set[str] = set()
    for fn in affected:
        cone = expand_hash_warning_cone(fn, prep_callees, prep_insns, hops=callee_hops) - {fn}
        hits = cone & locked_cold
        if hits:
            reclaimed |= hits
            covered.add(fn)
    return reclaimed, covered


def select_hot_diff_unmark_targets(
    missing_hot: Iterable[str],
    extra_hot: Iterable[str],
    *,
    hot_or_startup: set[str],
    protected: set[str],
    cand_callers_of: Mapping[str, set[str]],
    prep_callers_of: Mapping[str, set[str]],
    prep_callees: Mapping[str, Iterable[str]],
    prep_insns: Mapping[str, int],
    unmarkable_cold: set[str],
    callee_hops: int,
) -> set[str]:
    """Select marked cold functions to unmark so a hot-set diff converges."""
    hot_called_extra = [
        fn
        for fn in extra_hot
        if fn in protected or (cand_callers_of.get(fn, set()) & hot_or_startup)
    ]
    affected = (*hot_called_extra, *missing_hot)
    targets: set[str] = set()
    for fn in affected:
        fn_targets: set[str] = set()
        fn_targets |= (cand_callers_of.get(fn, set()) | {fn}) & unmarkable_cold
        fn_targets |= nearest_cold_callers(fn, prep_callers_of, unmarkable_cold, max_hops=6)
        fn_targets |= (
            expand_hash_warning_cone(fn, prep_callees, prep_insns, hops=callee_hops)
            & unmarkable_cold
        )
        if not fn_targets:
            for caller_map in (prep_callers_of, cand_callers_of):
                ancestors: set[str] = set()
                frontier = set(caller_map.get(fn, set()))
                for _ in range(3):
                    nxt = frontier - ancestors
                    if not nxt:
                        break
                    ancestors |= nxt
                    next_frontier: set[str] = set()
                    direct_cold: set[str] = set()
                    for anc in nxt:
                        direct_cold |= set(prep_callees.get(anc, ())) & unmarkable_cold
                        next_frontier |= prep_callers_of.get(anc, set())
                    if direct_cold:
                        small_direct = {
                            c
                            for c in direct_cold
                            if prep_insns.get(c, 0) <= MAX_SMALL_CALLEE_INSNS
                        }
                        fn_targets |= small_direct or direct_cold
                        break
                    frontier = next_frontier
                if fn_targets:
                    break
        targets |= fn_targets
    return targets


def apply_warning_round_update(
    converge_targets: Iterable[str],
    *,
    attempt: int,
    cold_mark: set[str],
    pinned_unmarked: set[str],
    force_cold_warned: set[str],
    hot_or_startup: set[str],
    k_roots: set[str],
    prep_callees: Mapping[str, Iterable[str]],
    prep_insns: Mapping[str, int],
    hot_cone_pinned: set[str] | None = None,
    soft_pinned: set[str] | None = None,
) -> None:
    """Apply one deterministic convergence update from profile-use warning targets."""
    round_cold_mark = set(cold_mark)
    round_force_cold = set(force_cold_warned)
    round_unmarkable = round_cold_mark - round_force_cold
    protected_unmarked = hot_cone_pinned if hot_cone_pinned is not None else set()
    hot_unmark: set[str] = set()
    min_hops = max(1, attempt)
    for fn in sorted(converge_targets):
        if fn in hot_or_startup or fn in k_roots or fn in protected_unmarked:
            hot_unmark |= _expand_warning_cone_to_progress(
                fn, prep_callees, prep_insns, round_cold_mark, min_hops=min_hops
            )
        elif fn in pinned_unmarked:
            cone = _expand_warning_cone_to_progress(
                fn, prep_callees, prep_insns, round_unmarkable, min_hops=min_hops
            )
            if cone & round_unmarkable:
                cold_mark -= cone - round_force_cold
            else:
                pinned_unmarked.discard(fn)
                force_cold_warned.add(fn)
                cold_mark.add(fn)
        elif soft_pinned is not None and fn in soft_pinned:
            cone = expand_hash_warning_cone(
                fn, prep_callees, prep_insns, hops=min(attempt, 2)
            )
            if cone & round_unmarkable:
                cold_mark -= cone - round_force_cold
            else:
                soft_pinned.discard(fn)
                force_cold_warned.add(fn)
                cold_mark.add(fn)
        else:
            force_cold_warned.add(fn)
            cold_mark.add(fn)
    if hot_unmark:
        force_cold_warned -= hot_unmark
        cold_mark -= hot_unmark
        protected_unmarked |= hot_unmark


def _compact_selector_summary(path: pathlib.Path) -> dict[str, Any] | None:
    try:
        if not checked_is_file(path):
            return None
    except OSError as error:
        raise PgsoError(
            f"could not read cold pre-minsize summary: {path_error(path, error)}"
        ) from error
    try:
        raw = json.loads(read_text(path, "cold pre-minsize summary"))
    except ValueError as error:
        raise PgsoError(
            f"invalid cold pre-minsize summary: {display(str(path))}: {error}"
        ) from error
    if not isinstance(raw, dict):
        raise PgsoError(
            f"invalid cold pre-minsize summary: {display(str(path))}: expected JSON object"
        )
    fallback = bool(raw.get("fallback", False))
    try:
        entry: dict[str, Any] = {
            "applied": bool(raw.get("applied", not fallback and "skipped" not in raw)),
            "fallback": fallback,
            "fallback_reason": raw.get("fallback_reason"),
            "attempts": int(raw.get("attempts", 0)),
            "marked_cold": int(raw.get("marked_cold", 0)),
            "cold_only_survivors": int(raw.get("cold_only_survivors", 0)),
            "hash_warnings": int(raw.get("hash_warnings", 0)),
        }
    except (ValueError, TypeError) as error:
        raise PgsoError(
            f"invalid cold pre-minsize summary: {display(str(path))}: {error}"
        ) from error
    if "skipped" in raw:
        entry["skipped"] = raw["skipped"]
    return entry


def summarize_cold_pre_minsize_evidence(
    logs_dir: pathlib.Path,
    *,
    heavy_root: pathlib.Path | None = None,
) -> dict[str, Any]:
    """Collect compact `cold-pre-minsize.json` status for `fx` and heavy benchmarks."""
    fx_entry = _compact_selector_summary(logs_dir / "cold-pre-minsize.json")
    benchmarks: dict[str, dict[str, Any]] = {}
    if heavy_root is not None:
        try:
            has_heavy = checked_is_dir(heavy_root)
            children = sorted(heavy_root.iterdir()) if has_heavy else []
        except OSError as error:
            raise PgsoError(
                f"could not inspect cold pre-minsize benchmark logs: {path_error(heavy_root, error)}"
            ) from error
        for child in children:
            try:
                is_dir = checked_is_dir(child)
            except OSError as error:
                raise PgsoError(
                    f"could not inspect cold pre-minsize benchmark logs: {path_error(child, error)}"
                ) from error
            if is_dir:
                item = _compact_selector_summary(child / "logs" / "cold-pre-minsize.json")
                if item is not None:
                    benchmarks[child.name] = item
    fallbacks: list[str] = []
    if fx_entry is not None and fx_entry["fallback"]:
        fallbacks.append("fx")
    for name, item in benchmarks.items():
        if item["fallback"]:
            fallbacks.append(name)
    return {
        "fx": fx_entry,
        "benchmarks": benchmarks,
        "any_fallback": bool(fallbacks),
        "fallbacks": fallbacks,
    }


def _md_cell(value: object) -> str:
    return " ".join(str(value).split()).replace("|", "\\|")


def format_cold_pre_minsize_summary_markdown(evidence: Mapping[str, Any]) -> str:
    """Format a compact Markdown table of cold pre-minsize results for Aggregate summary."""
    rows: list[tuple[str, Mapping[str, Any]]] = []
    fx_entry = evidence.get("fx")
    if isinstance(fx_entry, Mapping):
        rows.append(("fx", fx_entry))
    benchmarks = evidence.get("benchmarks")
    if isinstance(benchmarks, Mapping):
        for name in sorted(benchmarks):
            item = benchmarks[name]
            if isinstance(item, Mapping):
                rows.append((str(name), item))
    if not rows:
        return ""
    lines = [
        "### Cold pre-minsize summary",
        "",
        "| Selector | Status | Attempts | Marked cold | Fallback reason |",
        "|---|---|---:|---:|---|",
    ]
    for name, item in rows:
        if item.get("fallback"):
            status = "FALLBACK"
            reason = _md_cell(item.get("fallback_reason") or "unknown")
        elif item.get("skipped"):
            status = "skipped"
            reason = _md_cell(item.get("skipped"))
        else:
            status = "applied"
            reason = "-"
        lines.append(
            f"| `{_md_cell(name)}` | {status} | {item.get('attempts', 0)} | {item.get('marked_cold', 0)} | {reason} |"
        )
    lines.append("")
    return "\n".join(lines)


def append_github_step_summary(markdown: str) -> None:
    """Append `markdown` to `GITHUB_STEP_SUMMARY` when running in GitHub Actions."""
    summary_env = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if not summary_env or not markdown:
        return
    try:
        fd = os.open(summary_env, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
        try:
            os.write(fd, (markdown + "\n").encode("utf-8"))
        finally:
            os.close(fd)
    except OSError:
        return


_LLVM_SIGS: tuple[tuple[str, list[Any], Any], ...] = (
    ("LLVMContextCreate", [], C.c_void_p),
    ("LLVMContextDispose", [C.c_void_p], None),
    (
        "LLVMCreateMemoryBufferWithContentsOfFile",
        [C.c_char_p, C.POINTER(C.c_void_p), C.POINTER(C.c_char_p)],
        C.c_int,
    ),
    ("LLVMParseBitcodeInContext2", [C.c_void_p, C.c_void_p, C.POINTER(C.c_void_p)], C.c_int),
    ("LLVMDisposeMemoryBuffer", [C.c_void_p], None),
    ("LLVMDisposeModule", [C.c_void_p], None),
    ("LLVMDisposeMessage", [C.c_void_p], None),
    ("LLVMWriteBitcodeToFile", [C.c_void_p, C.c_char_p], C.c_int),
    ("LLVMGetFirstFunction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextFunction", [C.c_void_p], C.c_void_p),
    ("LLVMIsDeclaration", [C.c_void_p], C.c_int),
    ("LLVMGetValueName2", [C.c_void_p, C.POINTER(C.c_size_t)], C.c_char_p),
    ("LLVMGetEnumAttributeKindForName", [C.c_char_p, C.c_size_t], C.c_uint),
    ("LLVMGetEnumAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_uint], C.c_void_p),
    ("LLVMCreateEnumAttribute", [C.c_void_p, C.c_uint, C.c_uint64], C.c_void_p),
    ("LLVMAddAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_void_p], None),
    ("LLVMRemoveEnumAttributeAtIndex", [C.c_void_p, C.c_uint, C.c_uint], None),
    ("LLVMGetFirstBasicBlock", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextBasicBlock", [C.c_void_p], C.c_void_p),
    ("LLVMGetFirstInstruction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNextInstruction", [C.c_void_p], C.c_void_p),
    ("LLVMGetNumOperands", [C.c_void_p], C.c_int),
    ("LLVMGetOperand", [C.c_void_p, C.c_uint], C.c_void_p),
    ("LLVMIsAFunction", [C.c_void_p], C.c_void_p),
)


def _load_libllvm(path: str) -> C.CDLL:
    lib = C.CDLL(path)
    for name, argtypes, restype in _LLVM_SIGS:
        sym = getattr(lib, name)
        sym.argtypes = argtypes
        if restype is not None:
            sym.restype = restype
    return lib


def _value_name(lib: C.CDLL, val: C.c_void_p) -> str:
    size = C.c_size_t(0)
    raw = lib.LLVMGetValueName2(val, C.byref(size))
    return raw[: size.value].decode("utf-8", "surrogateescape") if raw else ""


def _load_module(lib: C.CDLL, bc_path: pathlib.Path) -> tuple[C.c_void_p, C.c_void_p]:
    ctx = lib.LLVMContextCreate()
    buf = C.c_void_p()
    err = C.c_char_p()
    if lib.LLVMCreateMemoryBufferWithContentsOfFile(
        str(bc_path).encode("utf-8"), C.byref(buf), C.byref(err)
    ) != 0:
        msg = err.value.decode("utf-8", "replace") if err.value else "unknown error"
        if err.value:
            lib.LLVMDisposeMessage(err)
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not read bitcode {bc_path}: {msg}")
    mod = C.c_void_p()
    rc = lib.LLVMParseBitcodeInContext2(ctx, buf, C.byref(mod))
    lib.LLVMDisposeMemoryBuffer(buf)
    if rc != 0:
        lib.LLVMContextDispose(ctx)
        raise RuntimeError(f"could not parse bitcode {bc_path}")
    return ctx, mod


def _read_function_list(path: pathlib.Path) -> set[str]:
    return {
        line.strip()
        for line in read_text(path, "function list").splitlines()
        if line.strip()
    }


def _cmd_inspect(libllvm_path: str, bc_path: pathlib.Path) -> dict[str, object]:
    lib = _load_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, bc_path)
    try:
        k_min = lib.LLVMGetEnumAttributeKindForName(b"minsize", 7)
        k_opt = lib.LLVMGetEnumAttributeKindForName(b"optsize", 7)
        k_cold = lib.LLVMGetEnumAttributeKindForName(b"cold", 4)
        hot: list[str] = []
        optsize: list[str] = []
        minsize: list[str] = []
        cold: list[str] = []
        all_defined: list[str] = []
        callees: dict[str, list[str]] = {}
        insns: dict[str, int] = {}

        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not lib.LLVMIsDeclaration(fn):
                name = _value_name(lib, fn)
                all_defined.append(name)
                if lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_min):
                    minsize.append(name)
                elif lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_opt):
                    optsize.append(name)
                else:
                    hot.append(name)
                if lib.LLVMGetEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_cold):
                    cold.append(name)

                refs: set[str] = set()
                count = 0
                bb = lib.LLVMGetFirstBasicBlock(fn)
                while bb:
                    inst = lib.LLVMGetFirstInstruction(bb)
                    while inst:
                        count += 1
                        for idx in range(lib.LLVMGetNumOperands(inst)):
                            op = lib.LLVMGetOperand(inst, idx)
                            if op and lib.LLVMIsAFunction(op):
                                target = _value_name(lib, op)
                                if target and not target.startswith("llvm."):
                                    refs.add(target)
                        inst = lib.LLVMGetNextInstruction(inst)
                    bb = lib.LLVMGetNextBasicBlock(bb)
                callees[name] = sorted(refs)
                insns[name] = count
            fn = lib.LLVMGetNextFunction(fn)

        return {
            "hot": sorted(hot),
            "optsize": sorted(optsize),
            "minsize": sorted(minsize),
            "cold": sorted(cold),
            "all_defined": sorted(all_defined),
            "callees": callees,
            "insns": insns,
        }
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)


def _cmd_mark_cold(
    libllvm_path: str,
    functions_path: pathlib.Path,
    in_bc: pathlib.Path,
    out_bc: pathlib.Path,
) -> dict[str, int]:
    targets = _read_function_list(functions_path)
    lib = _load_libllvm(libllvm_path)
    ctx, mod = _load_module(lib, in_bc)
    try:
        k_min = lib.LLVMGetEnumAttributeKindForName(b"minsize", 7)
        k_opt = lib.LLVMGetEnumAttributeKindForName(b"optsize", 7)
        k_cold = lib.LLVMGetEnumAttributeKindForName(b"cold", 4)
        attr_min = lib.LLVMCreateEnumAttribute(ctx, k_min, 0)
        attr_cold = lib.LLVMCreateEnumAttribute(ctx, k_cold, 0)
        marked = 0
        fn = lib.LLVMGetFirstFunction(mod)
        while fn:
            if not lib.LLVMIsDeclaration(fn) and _value_name(lib, fn) in targets:
                lib.LLVMRemoveEnumAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, k_opt)
                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, attr_min)
                lib.LLVMAddAttributeAtIndex(fn, ATTR_INDEX_FUNCTION, attr_cold)
                marked += 1
            fn = lib.LLVMGetNextFunction(fn)
        if lib.LLVMWriteBitcodeToFile(mod, str(out_bc).encode("utf-8")) != 0:
            raise RuntimeError(f"could not write bitcode {out_bc}")
        return {"marked": marked}
    finally:
        lib.LLVMDisposeModule(mod)
        lib.LLVMContextDispose(ctx)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Single-module cold pre-minsize helpers")
    parser.add_argument("--libllvm", default=None, help="Path to libLLVM shared library")
    sub = parser.add_subparsers(dest="command", required=True)

    p_ins = sub.add_parser("inspect")
    p_ins.add_argument("--output", default=None, type=pathlib.Path)
    p_ins.add_argument("input", type=pathlib.Path)

    p_mark = sub.add_parser("mark-cold")
    p_mark.add_argument("--functions", required=True, type=pathlib.Path)
    p_mark.add_argument("input", type=pathlib.Path)
    p_mark.add_argument("output", type=pathlib.Path)

    p_ren = sub.add_parser("rename-profile")
    p_ren.add_argument("--drop-functions", required=True, type=pathlib.Path)
    p_ren.add_argument("input", type=pathlib.Path)
    p_ren.add_argument("output", type=pathlib.Path)

    args = parser.parse_args(argv)
    try:
        if args.command == "inspect":
            if not args.libllvm:
                raise RuntimeError("--libllvm is required for inspect")
            full = _cmd_inspect(args.libllvm, args.input)
            if args.output is not None:
                write_text(args.output, json.dumps(full, sort_keys=True), "inspection output")
                result: dict[str, object] = {
                    "defined": len(full["all_defined"]),
                    "hot": len(full["hot"]),
                    "optsize": len(full["optsize"]),
                    "minsize": len(full["minsize"]),
                }
            else:
                result = full
        elif args.command == "mark-cold":
            if not args.libllvm:
                raise RuntimeError("--libllvm is required for mark-cold")
            result = _cmd_mark_cold(args.libllvm, args.functions, args.input, args.output)
        elif args.command == "rename-profile":
            dropped = _read_function_list(args.drop_functions)
            renamed_text, result = rename_profile_text(
                read_text(args.input, "profile text"), dropped
            )
            write_text(args.output, renamed_text, "renamed profile text")
        else:
            raise RuntimeError(f"unsupported command: {args.command}")
    except (Exception, PipelineCancelled) as error:
        show_error("ir_cold_pre_minsize", error)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
