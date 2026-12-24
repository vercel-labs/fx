"""Build a PGSO candidate early, from the last qualified night's profile.

The nightly release dry run qualifies a PGSO candidate with fresh profiles and
strict identity checks, so a change that breaks the pipeline (an IR outliner
or parser error, an `ir_size.py` pass, profile-use stderr, the size ceiling or
its headroom) shows up only the next night. This mode finds it within hours.
It changes nothing in the nightly or release qualification, which never call
it.

`find-profile` names the newest release dry run on main whose aggregate
qualification of the target passed, and its candidate artifact. That artifact
is the one source of the profile: `profiles/merged.profdata`, the production
profile after the benchmark supplements and the startup exemption, and the
function lists the night's candidate build wrote to `logs/`. TARGETS names
each target's nightly job and artifact; Linux arm64 and macOS arm64 have one.

`candidate` rebuilds the control and the bitcode from this checkout, applies
that profile with the night's lists, outlines, runs the `ir_size.py` passes,
links, and runs the candidate gates: the binary layout against the control, the
release-safe IR evidence, the target's size ceiling and the preferred headroom,
and the candidate's `help` and `--version`.

Code changed since the night no longer fits all of the profile: a function
whose control flow changed has a record with another hash, and a new function,
or a Zig generic whose `__func_N` number moved, has no record at all. LLVM
compiles both as unprofiled, at -O2, where the nightly, whose profile has a
record for every function, compiles a function that never ran as `cold` and
`minsize`. So before profile use, a probe run of the same profile use, with
`-pgo-warn-missing-function`, names every such function, and each gets a
record of zero counts with its own control-flow hash and counter count, from
an instrumentation of this commit's bitcode, merged into the night's profile.
Profile use then gives it the nightly's own cold treatment. A renumbered Zig
generic instead takes the counts of the night's records with its base name,
control-flow hash, and counter count (`generic_counts`), since the nightly
profiled the same code under another number. Marking the
functions in the IR instead changes the inliner's choices for their callers
before profile use, and with them the callers' hashes. On a target with
startup scenarios, the night's startup-exempt functions get no record: the
nightly removes theirs on purpose. The mode refuses a profile when the drifted functions, mismatched
records and functions with no record that are not renumbered Zig generics
(`<name>__func_<N>`, counted apart), pass MAX_STALE_MISMATCH_SHARE of its
functions. Every other line profile use
writes to stderr is judged by the nightly's own rule
(`check_profile_use_stderr`). `fidelity` compares a stale
candidate of a night's own source commit and profile with the candidate that
night built.

`already-checked` says whether a scheduled check of a commit already built and
reported. `report` opens or comments on the target's issue when a run on main
fails, and closes it when one passes.

Usage:
  python3 -m scripts.pgso.stale find-profile --repo OWNER/NAME [--target T]
  python3 -m scripts.pgso.stale candidate --profile-dir DIR --output-dir DIR --llvm-bin DIR [--target T] [--zig ZIG]
  python3 -m scripts.pgso.stale already-checked --repo OWNER/NAME --sha SHA --run-id ID [--target T]
  python3 -m scripts.pgso.stale fidelity --stale-manifest FILE --night-dir DIR
  python3 -m scripts.pgso.stale report --repo OWNER/NAME --result success|failure --run-url URL --commit SHA [--target T]
"""

from __future__ import annotations

import argparse
import dataclasses
import datetime
import hashlib
import json
import os
import pathlib
import re
import sys
from collections.abc import Callable, Iterable, Mapping, Sequence

from scripts import release_dry_run
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso import platforms
from scripts.pgso.corpus import load_corpus, run_corpus
from scripts.pgso.model import (
    PgsoError,
    copy_file,
    entry_present,
    generic_base,
    is_renumbered_generic,
    move_file,
    read_sha256,
    read_text,
    remove_file,
    resolve_executable,
    text_lines,
    write_text,
)
from scripts.pgso.pipeline import (
    ArtifactSpec,
    PipelinePaths,
    apply_profile,
    build_control,
    build_instrumented,
    check_profile_use_stderr,
    collect_cold_rodata_exclude_functions,
    collect_no_merge_functions,
    emit_bitcode,
    exempt_cold_startup_functions,
    GENERATION_FLAGS,
    TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
    instrumentation_argv,
    link_candidate,
    merge_profile_batch,
    profile_use_argv,
    run_with_outliner_suffix_fallback,
    verify_candidate,
    zeroext_i16_evidence,
)
from scripts.pgso.runner import LARGE_OUTPUT_CHARS, PipelineCancelled, emit_progress, run_checked
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEFAULT_CORPUS = REPO_ROOT / "scripts" / "pgso" / "corpus.json"

# Dedicated exit code (POSIX EX_TEMPFAIL) when the stale profile is missing or
# drifted past MAX_STALE_MISMATCH_SHARE. Never overlaps with argparse usage
# errors (exit 2) or real PGSO failures (exit 1).
EXIT_PROFILE_STALE = 75
PROFILE_STALE_STATUS = "profile_stale"
NIGHT_CANDIDATE_STAGE = "candidate-complete"
STALE_PROFILE_STAGE = "stale-profile-refresh"
NIGHT_MARKER_PREFIX = "<!-- pgso-stale-night:"

# Refresh the stale-only profile once the newest available profile is older
# than 36 hours: one 24h nightly cycle plus a 12h buffer for normal 2-5h dry
# runs so healthy nights never refresh while one missed night self-heals the
# next afternoon.
MAX_STALE_PROFILE_AGE_HOURS = 36

# The words of the error when too many functions drifted. The PGSO bisect
# reads them in a probe's build log to call the probe skip, not bad.
DRIFT_MESSAGE = "profiled functions drifted from the night's profile"


class ProfileTooOldError(PgsoError):
    """Raised when the stale profile is missing or drifted past MAX_STALE_MISMATCH_SHARE."""

# The most functions of this commit whose code drifted from the night's
# profile, as a share of the profile's functions: a record whose hash no longer
# matches, and a function with no record that is not a renumbered Zig generic.
# A generic named `<name>__func_<N>` with no record is counted apart: Zig
# numbers generics anew as code elsewhere changes, so its record is there under
# another number. Every function without a usable record still gets a
# zero-count record. Past this share, the profile has drifted too far from the
# code for the candidate to show what the nightly would build. Measured on
# Dec 11: main's head against the Dec 11 profile had 207 mismatched, 2,826
# renumbered generics, and 144 other functions with no record.
MAX_STALE_MISMATCH_SHARE = 0.10

# How close the stale candidate built on a night's own source commit, with that
# night's profile, must come to the size of the candidate the night built.
# `fidelity` checks it; past it, the stale path does not build what the
# nightly builds.
MAX_FIDELITY_SIZE_GAP_MIB = 0.05

@dataclasses.dataclass(frozen=True)
class StaleTarget:
    """Where a target's nightly qualification puts its verdict and its
    profile, and where its stale-profile check runs and reports."""

    # The aggregate job as the release dry run names it.
    aggregate_job: str
    # The night's candidate artifact name before its commit and attempt.
    artifact_prefix: str
    workflow: str
    candidate_job: str
    report_job: str
    issue_title: str
    refresh_job: str
    refresh_artifact_name: str
    stale_issue_title: str


TARGETS = {
    "aarch64-linux": StaleTarget(
        aggregate_job="build-linux-aarch64 / Aggregate release eligibility",
        artifact_prefix="pgso-linux-arm64-candidate-",
        workflow="nightly.yml",
        candidate_job="Stale-profile PGSO candidate (Linux arm64)",
        report_job="Report stale-profile PGSO result (Linux arm64)",
        issue_title="Stale-profile PGSO check failed",
        refresh_job="Refresh stale PGSO profile (Linux arm64)",
        refresh_artifact_name="pgso-stale-profile-linux-arm64",
        stale_issue_title="Stale-profile PGSO profile too old",
    ),
    "aarch64-macos": StaleTarget(
        aggregate_job="build-macos-arm64 / Aggregate release eligibility",
        artifact_prefix="pgso-candidate-",
        workflow="nightly.yml",
        candidate_job="Stale-profile PGSO candidate (macOS arm64)",
        report_job="Report stale-profile PGSO result (macOS arm64)",
        issue_title="Stale-profile PGSO check failed on macOS arm64",
        refresh_job="Refresh stale PGSO profile (macOS arm64)",
        refresh_artifact_name="pgso-stale-profile-macos-arm64",
        stale_issue_title="Stale-profile PGSO profile too old on macOS arm64",
    ),
}
NIGHTLY_WORKFLOW = "release-dry-run.yml"
NIGHTLY_RUNS_SEARCHED = 20
REFRESH_ARTIFACTS_SEARCHED = 20
STALE_REPORT_JOB = "Report stale-profile PGSO result (Linux arm64)"

# The lists the night's candidate build wrote, which its profile goes with. A
# target with startup scenarios also writes the startup lists.
STARTUP_LISTS = ("startup-exempt.txt", "startup-order.txt")
NIGHT_LISTS = ("no-merge-functions.txt", "cold-rodata-exclude.txt")


def stale_target(target: str) -> StaleTarget:
    try:
        return TARGETS[target]
    except KeyError:
        raise PgsoError(f"no nightly qualification for target {target!r}") from None


def has_startup_lists(target: str) -> bool:
    return bool(platforms.for_target(target).STARTUP_SCENARIOS)


def night_lists(target: str) -> tuple[str, ...]:
    return (STARTUP_LISTS if has_startup_lists(target) else ()) + NIGHT_LISTS

# LLVM's warning for a function whose profile record no longer fits its code:
# its control flow or its number of counters changed. The function is then
# compiled as if it had no profile.
_STALE_RECORD_WARNING = re.compile(
    r"warning: \S+: function (?:control flow|basic block count) change detected"
    r" \((?:hash|counter) mismatch\) (.+) Hash = \d+(?: up to \d+ count discarded)?",
    re.IGNORECASE,
)
# LLVM's warning, with `-pgo-warn-missing-function`, for a function the
# profile has no record for. A Zig name can hold spaces, such as a generic's
# arguments, so a name runs to the hash.
_MISSING_RECORD_WARNING = re.compile(
    r"warning: \S+: no profile data available for function (.+) Hash = \d+(?: up to \d+ count discarded)?",
    re.IGNORECASE,
)
_TOTAL_FUNCTIONS = re.compile(r"(?m)^Total functions: (\d+)$")


def split_stale_warnings(stderr: str) -> tuple[set[str], set[str], str]:
    """The functions profile use found a mismatched record for, the functions
    it found no record for, and every other line of `stderr`."""
    mismatched: set[str] = set()
    missing: set[str] = set()
    rest = []
    for line in stderr.splitlines():
        if found := _STALE_RECORD_WARNING.fullmatch(line.strip()):
            mismatched.add(found.group(1))
        elif found := _MISSING_RECORD_WARNING.fullmatch(line.strip()):
            missing.add(found.group(1))
        else:
            rest.append(line)
    return mismatched, missing, "\n".join(rest)


def stale_profile_use_stderr(stderr: str) -> None:
    """The stderr rule for profile use with an older commit's profile: the
    nightly's own rule, after the warnings for records that no longer fit."""
    check_profile_use_stderr(split_stale_warnings(stderr)[2])


@dataclasses.dataclass(frozen=True)
class StaleRecords:
    """The functions of this commit that the night's profile has no usable
    record for. `exempt` are the night's startup-exempt functions, whose
    records the nightly removes on purpose, so they stay unprofiled here too."""

    mismatched: frozenset[str]
    missing: frozenset[str]
    exempt: frozenset[str] = frozenset()

    @classmethod
    def from_probe(cls, stderr: str, exempt: frozenset[str] = frozenset()) -> StaleRecords:
        mismatched, missing, rest = split_stale_warnings(stderr)
        check_profile_use_stderr(rest)
        return cls(frozenset(mismatched), frozenset(missing), exempt)

    @property
    def unusable(self) -> tuple[str, ...]:
        """The functions that get the nightly's cold treatment: every one with
        no usable record, but the exempt ones."""
        return tuple(sorted((self.mismatched | self.missing) - self.exempt))

    @property
    def renumbered(self) -> tuple[str, ...]:
        """The renumbered Zig generics with no record, counted apart from the
        share."""
        return tuple(sorted(name for name in self.missing - self.exempt - self.mismatched if is_renumbered_generic(name)))

    @property
    def drifted(self) -> tuple[str, ...]:
        """The functions the share counts: every mismatched record, and every
        other function with no record."""
        return tuple(sorted(set(self.unusable) - set(self.renumbered)))

    def check_share(self, profiled_functions: int) -> float:
        if profiled_functions <= 0:
            raise PgsoError("the night's profile has no functions")
        share = len(self.drifted) / profiled_functions
        mismatched = len(self.mismatched - self.exempt)
        emit_progress(
            f"stale profile: {len(self.unusable)} functions have no usable record: {mismatched} mismatched,"
            f" {len(self.drifted) - mismatched} with none, and {len(self.renumbered)} renumbered Zig generics with none;"
            f" {len(self.drifted)} drifted of {profiled_functions} profiled functions ({share:.1%})"
        )
        if share > MAX_STALE_MISMATCH_SHARE:
            raise ProfileTooOldError(
                f"{len(self.drifted)} of {profiled_functions} {DRIFT_MESSAGE}"
                f" ({share:.1%}, limit {MAX_STALE_MISMATCH_SHARE:.0%}; {len(self.renumbered)} renumbered generics not counted)"
            )
        return share


def probe_profile_use(toolchain: Toolchain, paths: PipelinePaths, exempt: frozenset[str]) -> StaleRecords:
    """Runs profile use as the candidate will, with LLVM naming every function
    the profile has no record for, and keeps only what it names."""
    probe = paths.candidate / f"{paths.binary_name}.stale-probe.bc"
    argv = list(profile_use_argv(toolchain, paths, output=probe))
    argv.insert(1, "-pgo-warn-missing-function")
    try:
        result = run_checked(
            argv,
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "stale-profile-probe.json",
            max_capture_chars=LARGE_OUTPUT_CHARS,
        )
    finally:
        remove_file(probe, "stale profile probe bitcode", missing_ok=True)
    if getattr(result, "stderr_truncated", False):
        raise PgsoError(
            f"stale profile probe stderr exceeded the {LARGE_OUTPUT_CHARS} character capture limit "
            f"({result.stderr_total_chars} characters)"
        )
    return StaleRecords.from_probe(result.stderr, exempt)


# The instrumented module's counters and data for one function, as llvm-dis
# prints them. A name with spaces or other marks is quoted.
_COUNTERS = re.compile(r'^@(?:"__profc_(.+)"|__profc_(\S+)) = private global \[(\d+) x i64\]')
_DATA = re.compile(r'^@(?:"__profd_(.+)"|__profd_(\S+)) = private global \{[^}]*\} \{ i64 (-?\d+), i64 (-?\d+),')
_SOURCE_FILENAME = re.compile(r'^source_filename = "(.*)"$')

# --pgo-temporal-instrumentation adds a timestamp to each function's counters
# that its profile record does not hold.
TEMPORAL_COUNTERS = 1 if "--pgo-temporal-instrumentation" in GENERATION_FLAGS else 0


def name_hash(name: str) -> int:
    """LLVM's hash of a function's profile name: the first 8 bytes of its
    MD5, little-endian, as the signed number the IR prints."""
    return int.from_bytes(hashlib.md5(name.encode()).digest()[:8], "little", signed=True)


@dataclasses.dataclass(frozen=True)
class InstrumentedFunctions:
    """Each instrumented function's record shape, by the hash of its profile
    name: its control-flow hash and its number of counters."""

    source_filename: str
    by_name_hash: Mapping[int, tuple[int, int]]

    @classmethod
    def from_ir(cls, lines: Iterable[str]) -> InstrumentedFunctions:
        source_filename = ""
        counters: dict[str, int] = {}
        data: dict[str, tuple[int, int]] = {}
        for line in lines:
            if found := _COUNTERS.match(line):
                counters[found.group(1) or found.group(2)] = int(found.group(3)) - TEMPORAL_COUNTERS
            elif found := _DATA.match(line):
                data[found.group(1) or found.group(2)] = (int(found.group(3)), int(found.group(4)) % 2**64)
            elif found := _SOURCE_FILENAME.match(line.rstrip("\n")):
                source_filename = found.group(1)
        by_name_hash = {name: (function_hash, counters[symbol]) for symbol, (name, function_hash) in data.items() if symbol in counters}
        return cls(source_filename, by_name_hash)

    def record_name(self, function: str) -> tuple[str, int, int] | None:
        """The profile name, control-flow hash, and counter count of the IR
        function `function`: its name with the module's file before it, as a
        local function's profile name has, or its own name."""
        for name in (f"{self.source_filename};{function}", function):
            if (shape := self.by_name_hash.get(name_hash(name))) is not None:
                return name, *shape
        return None


@dataclasses.dataclass(frozen=True)
class NightRecord:
    function_hash: int
    counts: tuple[int, ...]


def _profile_number(text: str, name: str, what: str) -> int:
    try:
        return int(text)
    except ValueError:
        raise PgsoError(f"the night's text profile gives {name!r} a {what} that is not a number: {text!r}") from None


def night_records(lines: Sequence[str]) -> dict[str, NightRecord]:
    """Every function record of a text profile, as `llvm-profdata merge
    --text` writes it, by profile name. It refuses text it cannot read whole:
    a record cut short, with fewer or more counter values than it says, or
    with a field that is not a number, and text with no record at all, since
    the night's profile is never empty."""
    lines = [line.rstrip("\r") for line in lines]
    records: dict[str, NightRecord] = {}
    for index, line in enumerate(lines):
        if line != "# Func Hash:":
            continue
        name = lines[index - 1] if index > 0 else ""
        fields = lines[index : index + 5]
        if not name or len(fields) < 5 or fields[2] != "# Num Counters:" or fields[4] != "# Counter Values:":
            raise PgsoError(f"the night's text profile has a record cut short: {name!r}")
        function_hash = _profile_number(fields[1], name, "hash")
        count = _profile_number(fields[3], name, "counter count")
        start = index + 5
        values = lines[start : start + count]
        if len(values) < count:
            raise PgsoError(f"the night's text profile gives {name!r} {len(values)} of its {count} counter values")
        after = lines[start + count] if start + count < len(lines) else ""
        if after.strip() and not after.startswith("#"):
            raise PgsoError(f"the night's text profile gives {name!r} more than its {count} counter values")
        records[name] = NightRecord(function_hash, tuple(_profile_number(value, name, "counter value") for value in values))
    if not records:
        raise PgsoError("the night's text profile holds no function record")
    return records


# How a renumbered generic with no record got its counts: from the one night
# record of the same base name, control-flow hash, and counter count; from the
# element-wise maximum of several such records, which errs hotter and so
# larger; or none matched, and it gets zero counts.
UNIQUE, AMBIGUOUS, UNMATCHED = "unique", "ambiguous", "unmatched"
# A renumbered generic the instrumented module has no data for gets no record.
NO_INSTRUMENTATION = "no_instrumentation"


def generic_counts(name: str, function_hash: int, count: int, generics: Mapping[str, Sequence[NightRecord]]) -> tuple[tuple[int, ...], str]:
    """The counts for the renumbered generic `name` of this commit, from the
    night's generic records grouped by base name, and how they were found."""
    candidates = [record for record in generics.get(generic_base(name), ()) if record.function_hash == function_hash and len(record.counts) == count]
    if not candidates:
        return (0,) * count, UNMATCHED
    if len(candidates) == 1:
        return candidates[0].counts, UNIQUE
    return tuple(max(column) for column in zip(*(record.counts for record in candidates))), AMBIGUOUS


def stale_records(
    functions: Sequence[str],
    instrumented: InstrumentedFunctions,
    *,
    renumbered: frozenset[str] = frozenset(),
    night: Mapping[str, NightRecord] | None = None,
) -> tuple[str, list[str], dict[str, int]]:
    """A text profile with a record for each of `functions`: zero counts, but
    for a renumbered generic, the counts `generic_counts` finds in the night's
    records. Also the functions the instrumented module has no data for, and
    how many renumbered generics were unique, ambiguous, unmatched, or had no
    instrumentation data."""
    generics: dict[str, list[NightRecord]] = {}
    for record_name, record in (night or {}).items():
        if is_renumbered_generic(record_name):
            generics.setdefault(generic_base(record_name), []).append(record)
    lines = ["# IR level Instrumentation Flag", ":ir", ""]
    unknown = []
    found_by = {UNIQUE: 0, AMBIGUOUS: 0, UNMATCHED: 0, NO_INSTRUMENTATION: 0}
    for function in functions:
        found = instrumented.record_name(function)
        if found is None:
            unknown.append(function)
            if function in renumbered:
                found_by[NO_INSTRUMENTATION] += 1
            continue
        name, function_hash, count = found
        counts: tuple[int, ...] = (0,) * count
        if function in renumbered:
            counts, how = generic_counts(name, function_hash, count, generics)
            found_by[how] += 1
        lines += [name, "# Func Hash:", str(function_hash), "# Num Counters:", str(count), "# Counter Values:", *map(str, counts), ""]
    return "\n".join(lines) + "\n", unknown, found_by


def zero_records(functions: Sequence[str], instrumented: InstrumentedFunctions) -> tuple[str, list[str]]:
    """A text profile with a record of zero counts for each of `functions`,
    and the functions the instrumented module has no data for."""
    text, unknown, _ = stale_records(functions, instrumented)
    return text, unknown


def read_night_records(toolchain: Toolchain, paths: PipelinePaths) -> dict[str, NightRecord]:
    """The night's profile records, from its text form."""
    text = paths.logs / "stale-night-profile.proftext"
    try:
        run_checked(
            (
                str(toolchain.llvm_profdata),
                "merge",
                "--text",
                TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
                str(paths.merged_profile),
                "-o",
                str(text),
            ),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=300,
            log_path=paths.logs / "stale-night-profile-text.json",
            require_empty_stderr=True,
        )
        return night_records(read_text(text, "night's text profile").splitlines())
    finally:
        remove_file(text, "night's text profile", missing_ok=True)


def add_zero_records(toolchain: Toolchain, paths: PipelinePaths, records: StaleRecords) -> tuple[int, list[str], dict[str, int]]:
    """Gives every function without a usable record a record, merged into the
    night's profile. Most get zero counts, so profile use gives them what it
    gives the nightly's functions that never ran: `cold`, `minsize`
    (`-pgo-cold-func-opt=minsize`), and an entry count of zero. A renumbered
    Zig generic gets the counts of the night's records that match it
    (`generic_counts`), since the nightly profiled the same code under another
    number. The record holds the function's control-flow hash and counter
    count from an instrumentation of this commit's bitcode, as the nightly
    instruments it. Returns how many records it added, the functions it found
    no data for, and how many renumbered generics were unique, ambiguous,
    unmatched, or had no instrumentation data."""
    names = records.unusable
    if not names:
        return 0, [], {UNIQUE: 0, AMBIGUOUS: 0, UNMATCHED: 0, NO_INSTRUMENTATION: 0}
    night = read_night_records(toolchain, paths) if records.renumbered else {}
    run_checked(
        instrumentation_argv(toolchain, paths),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=900,
        log_path=paths.logs / "stale-instrument.json",
        require_empty_stderr=True,
    )
    listing = paths.instrumented_bitcode.with_suffix(".ll")
    try:
        run_checked(
            (str(toolchain.llvm_bin / "llvm-dis"), str(paths.instrumented_bitcode), "-o", str(listing)),
            cwd=paths.root,
            env=os.environ.copy(),
            timeout_s=900,
            log_path=paths.logs / "stale-instrument-dis.json",
            require_empty_stderr=True,
        )
        instrumented = InstrumentedFunctions.from_ir(text_lines(listing, "instrumented IR"))
    finally:
        remove_file(listing, "instrumented IR text", missing_ok=True)
        remove_file(paths.instrumented_bitcode, "instrumented bitcode", missing_ok=True)
    text, unknown, found_by = stale_records(names, instrumented, renumbered=frozenset(records.renumbered), night=night)
    zero = paths.logs / "stale-zero-records.proftext"
    write_text(zero, text, "stale zero-count records")
    merged = paths.merged_profile.with_name("stale-merged.profdata")
    run_checked(
        (
            str(toolchain.llvm_profdata),
            "merge",
            TEMPORAL_PROFILE_TRACE_RESERVOIR_FLAG,
            str(paths.merged_profile),
            str(zero),
            "-o",
            str(merged),
        ),
        cwd=paths.root,
        env=os.environ.copy(),
        timeout_s=300,
        log_path=paths.logs / "stale-merge-zero-records.json",
        require_empty_stderr=True,
    )
    move_file(merged, paths.merged_profile, "stale candidate profile")
    emit_progress(
        f"stale profile: renumbered Zig generics: {found_by[UNIQUE]} took one night record's counts,"
        f" {found_by[AMBIGUOUS]} the maximum of several, {found_by[UNMATCHED]} matched none and got zero counts,"
        f" and {found_by[NO_INSTRUMENTATION]} had no instrumentation data and got no record"
    )
    return len(names) - len(unknown), unknown, found_by


def profiled_function_count(toolchain: Toolchain, profile: pathlib.Path, log_dir: pathlib.Path) -> int:
    result = run_checked(
        (str(toolchain.llvm_profdata), "show", str(profile)),
        cwd=log_dir,
        env=None,
        timeout_s=300,
        log_path=log_dir / "stale-profile-show.json",
        require_empty_stderr=True,
    )
    found = _TOTAL_FUNCTIONS.search(result.stdout)
    if found is None:
        raise PgsoError("llvm-profdata show did not report the profile's function count")
    return int(found.group(1))


@dataclasses.dataclass(frozen=True)
class NightProfile:
    profile: pathlib.Path
    lists: Mapping[str, pathlib.Path]
    source_sha: str
    update_channel: str
    profile_sha256: str
    source: str = "nightly"


def load_night_profile(directory: pathlib.Path, target: str) -> NightProfile:
    """The night's candidate artifact (or a stale-only refreshed profile),
    checked against its own manifest."""
    manifest_path = directory / "manifest.json"
    try:
        manifest = json.loads(read_text(manifest_path, "night's candidate manifest"))
    except json.JSONDecodeError as error:
        raise PgsoError(f"the night's candidate manifest is not JSON: {error.msg}") from None
    stage = manifest.get("stage") if isinstance(manifest, dict) else None
    if not isinstance(manifest, dict) or manifest.get("status") != "passed" or stage not in (NIGHT_CANDIDATE_STAGE, STALE_PROFILE_STAGE):
        raise PgsoError("the night's candidate build did not pass")
    evidence = manifest.get("evidence")
    identity = evidence.get("identity") if isinstance(evidence, dict) else None
    profile_record = evidence.get("profile") if isinstance(evidence, dict) else None
    if not isinstance(identity, dict) or not isinstance(profile_record, dict):
        raise PgsoError("the night's candidate manifest has no identity or profile")
    if identity.get("target") != target:
        raise PgsoError(f"the night's profile is for {identity.get('target')!r}, not {target!r}")
    profile = directory / "profiles" / "merged.profdata"
    profile_sha256 = read_sha256(profile, "night's profile")
    if profile_sha256 != profile_record.get("sha256"):
        raise PgsoError("the night's profile does not match its manifest")
    expected_lists = night_lists(target)
    if (
        target == "aarch64-macos"
        and "startup_exemption" not in profile_record
        and not any(entry_present(directory / "logs" / name) for name in STARTUP_LISTS)
    ):
        expected_lists = NIGHT_LISTS
    lists = {name: directory / "logs" / name for name in expected_lists}
    for name, path in lists.items():
        content = read_text(path, f"night's {name}")
        if name == "startup-order.txt" and not content.strip():
            raise PgsoError("night's startup-order.txt is empty")
    source_sha = identity.get("source_sha")
    update_channel = identity.get("update_channel")
    if not isinstance(source_sha, str) or not isinstance(update_channel, str):
        raise PgsoError("the night's identity has no source commit or update channel")
    source = "refresh" if stage == STALE_PROFILE_STAGE else "nightly"
    return NightProfile(profile, lists, source_sha, update_channel, profile_sha256, source=source)


def checkout_sha(log_dir: pathlib.Path) -> str:
    result = run_checked(
        git_command(REPO_ROOT, "rev-parse", "HEAD"),
        cwd=REPO_ROOT,
        env=clean_git_environment(),
        timeout_s=60,
        log_path=log_dir / "source-sha.json",
        require_empty_stderr=True,
    )
    return result.stdout.strip()


def run_candidate(arguments: argparse.Namespace) -> pathlib.Path:
    paths = PipelinePaths.create(arguments.output_dir)
    night = load_night_profile(arguments.profile_dir, arguments.target)
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
    spec = ArtifactSpec(repo_root=REPO_ROOT, target=arguments.target, update_channel=night.update_channel)

    control = build_control(toolchain, spec, paths)
    control_identity = toolchain.platform.read_control_identity(toolchain, control, paths.logs / "control-load-commands.json")
    bitcode_sha256 = emit_bitcode(toolchain, spec, paths)

    copy_file(night.profile, paths.merged_profile, "night's profile", "stale candidate profile")
    for name, path in night.lists.items():
        copy_file(path, paths.logs / name, f"night's {name}", f"stale candidate {name}")
    profiled_functions = profiled_function_count(toolchain, paths.merged_profile, paths.logs)
    # The same lists the nightly's candidate build passes for this target.
    startup = "startup-exempt.txt" in night.lists
    exempt = (
        frozenset(line.strip() for line in read_text(paths.startup_exempt, "night's startup-exempt.txt").splitlines() if line.strip())
        if startup
        else frozenset()
    )
    records = probe_profile_use(toolchain, paths, exempt)
    try:
        share = records.check_share(profiled_functions)
    except ProfileTooOldError:
        drift_share = len(records.drifted) / profiled_functions if profiled_functions > 0 else 0.0
        drift_payload = {
            "schema_version": 1,
            "status": PROFILE_STALE_STATUS,
            "stage": "stale-candidate-drift",
            "eligible": False,
            "evidence": {
                "bitcode_sha256": bitcode_sha256,
                "source_sha": checkout_sha(paths.logs),
                "night": {
                    "source_sha": night.source_sha,
                    "profile_sha256": night.profile_sha256,
                    "source": getattr(night, "source", "nightly"),
                },
                "profile_use": {
                    "profiled_functions": profiled_functions,
                    "mismatched_functions": len(records.mismatched - records.exempt),
                    "missing_functions": len(records.missing - records.exempt),
                    "renumbered_generics": len(records.renumbered),
                    "drifted_functions": len(records.drifted),
                    "unusable_functions": len(records.unusable),
                    "share": drift_share,
                    "limit_share": MAX_STALE_MISMATCH_SHARE,
                    "mismatched": sorted(records.mismatched - records.exempt),
                    "missing": sorted(records.missing - records.exempt),
                },
            },
        }
        write_text(
            paths.root / "manifest.json",
            json.dumps(drift_payload, indent=2, sort_keys=True) + "\n",
            "stale candidate drift manifest",
        )
        raise
    added, unknown, generics = add_zero_records(toolchain, paths, records)
    apply_profile(
        toolchain,
        paths,
        bitcode_sha256,
        opt_size_functions=paths.startup_exempt if startup else None,
        no_outline_functions=paths.startup_order if startup else None,
        no_merge_functions=paths.no_merge_functions,
        cold_rodata_exclude_functions=paths.logs / "cold-rodata-exclude.txt",
        stderr_check=stale_profile_use_stderr,
    )

    def link_and_verify(enable_outliner_suffix: bool):
        link_candidate(toolchain, paths, enable_outliner_suffix=enable_outliner_suffix)
        verified = verify_candidate(toolchain, paths, control_identity)
        if not verified.artifact.preferred_headroom_met:
            raise PgsoError("candidate meets the hard size ceiling but lacks 0.250 MiB preferred adoption headroom")
        return verified

    candidate = run_with_outliner_suffix_fallback(paths, link_and_verify)

    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": "stale-candidate-complete",
        # A candidate from an older commit's profile is never released.
        "eligible": False,
        "evidence": {
            "bitcode_sha256": bitcode_sha256,
            "source_sha": checkout_sha(paths.logs),
            "night": {"source_sha": night.source_sha, "profile_sha256": night.profile_sha256},
            "profile_use": {
                "profiled_functions": profiled_functions,
                "mismatched_functions": len(records.mismatched - records.exempt),
                "missing_functions": len(records.missing - records.exempt),
                "renumbered_generics": len(records.renumbered),
                "drifted_functions": len(records.drifted),
                "unusable_functions": len(records.unusable),
                "zero_records": added - generics[UNIQUE] - generics[AMBIGUOUS],
                # The renumbered generics given the counts of one matching
                # night record, the maximum of several, or zero counts, and
                # those with no instrumentation data, which get no record.
                "renumbered_generic_records": generics,
                "functions_without_instrumentation": unknown,
                "share": share,
                "limit_share": MAX_STALE_MISMATCH_SHARE,
                "mismatched": sorted(records.mismatched - records.exempt),
                "missing": sorted(records.missing - records.exempt),
            },
            "zeroext_i16": zeroext_i16_evidence(paths),
            "candidate": {
                "sha256": candidate.sha256,
                "size": dataclasses.asdict(candidate.artifact),
                "version": candidate.version_output,
            },
        },
    }
    manifest = paths.root / "manifest.json"
    write_text(manifest, json.dumps(payload, indent=2, sort_keys=True) + "\n", "stale candidate manifest")
    return manifest


def run_refresh(arguments: argparse.Namespace) -> pathlib.Path:
    """Build a corpus-workloads-only refreshed profile strictly for stale checks.

    Never qualifies a release: writes `eligible: false`, `stage: "stale-profile-refresh"`,
    and skips the 89 verification E2E files, heavy benchmark pairs, and measurements.
    """
    paths = PipelinePaths.create(arguments.output_dir)
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
    bun = resolve_executable(arguments.bun, "runtime executable", "Bun")
    corpus = load_corpus(arguments.corpus)
    spec = ArtifactSpec(repo_root=REPO_ROOT, target=arguments.target, update_channel="stable")

    control = build_control(toolchain, spec, paths)
    control_identity = toolchain.platform.read_control_identity(toolchain, control, paths.logs / "control-load-commands.json")
    bitcode_sha256 = emit_bitcode(toolchain, spec, paths)

    smoke_profiles = build_instrumented(toolchain, paths, control_identity)
    merge_profile_batch(
        toolchain,
        smoke_profiles,
        paths.merged_profile,
        paths.logs / "merge-instrumented-smoke.json",
    )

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
    startup_exemption = None
    if startup_scenarios:
        startup_exemption = exempt_cold_startup_functions(
            toolchain,
            paths,
            bitcode_sha256,
            startup_scenarios,
            benchmark_profiles=(),
        )
    no_merge_functions = collect_no_merge_functions(
        toolchain,
        paths,
        benchmark_profiles=(),
        startup_scenarios=startup_exclude_scenarios,
    )
    collect_cold_rodata_exclude_functions(
        toolchain,
        paths,
        no_merge_functions=no_merge_functions,
        instrumented_binary=paths.instrumented_binary,
        repo_root=REPO_ROOT,
    )

    created_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    training_evidence = (
        dataclasses.asdict(training_result)
        if dataclasses.is_dataclass(training_result)
        else {
            "scenarios": getattr(training_result, "scenarios", 0),
            "merged_raw_profiles": getattr(training_result, "merged_raw_profiles", 0),
        }
    )
    payload = {
        "schema_version": 1,
        "status": "passed",
        "stage": STALE_PROFILE_STAGE,
        # A workloads-only refreshed profile is strictly for stale checks, never releases.
        "eligible": False,
        "profile_source": "stale-refresh",
        "created_at": created_at,
        "evidence": {
            "identity": {
                "target": arguments.target,
                "source_sha": checkout_sha(paths.logs),
                "update_channel": "stable",
            },
            "profile": {
                "sha256": read_sha256(paths.merged_profile, "refreshed stale profile"),
                **({"startup_exemption": startup_exemption} if startup_exemption is not None else {}),
            },
            "training_corpus": training_evidence,
        },
    }
    manifest = paths.root / "manifest.json"
    write_text(manifest, json.dumps(payload, indent=2, sort_keys=True) + "\n", "stale refreshed profile manifest")
    return manifest


def _read_manifest(path: pathlib.Path, what: str) -> dict:
    try:
        manifest = json.loads(read_text(path, what))
    except json.JSONDecodeError as error:
        raise PgsoError(f"the {what} is not JSON: {error.msg}") from None
    if not isinstance(manifest, dict):
        raise PgsoError(f"the {what} is not an object")
    return manifest


def check_fidelity(stale_manifest: pathlib.Path, night_dir: pathlib.Path) -> str:
    """Whether a stale candidate built on a night's own source commit, with
    that night's profile, is the size of the candidate the night built, within
    MAX_FIDELITY_SIZE_GAP_MIB. Two nights can build the same commit, so the
    profile must be the given night's too."""
    built = _read_manifest(stale_manifest, "stale candidate manifest")
    night = _read_manifest(night_dir / "manifest.json", "night's candidate manifest")
    try:
        evidence = built["evidence"]
        source_sha, night_sha = evidence["source_sha"], evidence["night"]["source_sha"]
        profile_sha256 = evidence["night"]["profile_sha256"]
        size = evidence["candidate"]["size"]["size_mib"]
        night_source = night["evidence"]["identity"]["source_sha"]
        night_profile_sha256 = night["evidence"]["profile"]["sha256"]
        night_size = night["evidence"]["artifacts"]["candidate"]["size"]["size_mib"]
        share = evidence["profile_use"]["share"]
    except (KeyError, TypeError):
        raise PgsoError("a manifest lacks the commit, the night, the profile, the candidate size, or the share") from None
    if night_sha != night_source:
        raise PgsoError(f"wrong night: the stale candidate used the profile of {night_sha}, but the night given is of {night_source}; sizes not compared")
    if profile_sha256 != night_profile_sha256:
        raise PgsoError(
            f"wrong night: the stale candidate used the profile {profile_sha256}, but the night given has the profile"
            f" {night_profile_sha256}; sizes not compared"
        )
    if source_sha != night_source:
        raise PgsoError(
            f"wrong commit: the stale candidate was built from {source_sha}, not the night's source commit {night_source};"
            " fidelity compares only a build of the night's own commit, so sizes were not compared"
        )
    gap = size - night_size
    summary = f"stale candidate {size:.3f} MiB, the night's {night_size:.3f} MiB ({gap:+.3f} MiB); {share:.2%} of functions without a usable record"
    if abs(gap) > MAX_FIDELITY_SIZE_GAP_MIB:
        raise PgsoError(f"{summary}: past the {MAX_FIDELITY_SIZE_GAP_MIB:.3f} MiB the stale path may differ from the nightly")
    return summary


# Answers `gh api PATH`. With `every_page`, it reads every page and joins the
# list under `key` from each.
GhApi = Callable[..., object]


def _gh_api(path: str, *, key: str | None = None) -> object:
    every_page = key is not None
    try:
        answer = json.loads(release_dry_run.run_gh(["api", *(("--paginate", "--slurp") if every_page else ()), path], None))
    except release_dry_run.ReleaseDryRunError as error:
        raise PgsoError(str(error)) from None
    except json.JSONDecodeError:
        raise PgsoError(f"gh api {path} did not return JSON") from None
    if not every_page:
        return answer
    if not isinstance(answer, list) or not all(isinstance(page, dict) and isinstance(page.get(key), list) for page in answer):
        raise PgsoError(f"gh api {path} did not return pages of {key}")
    return {key: [item for page in answer for item in page[key]]}


def _parse_iso_utc(timestamp: str) -> datetime.datetime | None:
    if not timestamp:
        return None
    try:
        parsed = datetime.datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.astimezone(datetime.timezone.utc)


TRUSTED_WORKFLOW_EVENTS = ("schedule", "workflow_dispatch")


def _is_trusted_workflow_run(
    run: object,
    repo: str,
    workflow: str,
    *,
    events: Sequence[str] = TRUSTED_WORKFLOW_EVENTS,
) -> bool:
    """Whether a GitHub Actions workflow-run object is an authentic run of
    `.github/workflows/<workflow>` on `main` from `repo` itself triggered by
    one of `events`, never a fork or pull_request run from a branch named
    `main`."""
    if not isinstance(run, Mapping):
        return False
    head_repo = run.get("head_repository")
    return (
        run.get("path") == f".github/workflows/{workflow}"
        and run.get("event") in events
        and run.get("head_branch") == "main"
        and isinstance(head_repo, Mapping)
        and head_repo.get("full_name") == repo
    )


def _is_trusted_nightly_run(run: object, repo: str, check: StaleTarget) -> bool:
    return _is_trusted_workflow_run(run, repo, check.workflow)


def _active_refresh_exists(
    repo: str,
    check: StaleTarget,
    api: GhApi,
    *,
    current_run_id: int | None,
) -> bool:
    """Whether another active or queued trusted `nightly.yml` run on main
    already has `check.refresh_job` running or queued."""
    for status in ("in_progress", "queued"):
        runs = api(f"repos/{repo}/actions/workflows/{check.workflow}/runs?branch=main&status={status}&per_page=10")
        for run in runs.get("workflow_runs", []):
            if not _is_trusted_nightly_run(run, repo, check):
                continue
            if current_run_id is not None and run.get("id") == current_run_id:
                continue
            jobs = api(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100", key="jobs").get("jobs", [])
            if any(
                job.get("name") == check.refresh_job and job.get("status") in ("queued", "in_progress")
                for job in jobs
            ):
                return True
    return False


def _newest_artifact(
    runs: Sequence[Mapping[str, object]],
    *,
    repo: str,
    workflow: str,
    job_name: str,
    artifact_prefix: str,
    api: GhApi,
    record_failing: bool = False,
) -> tuple[dict[str, object] | None, str | None]:
    failing_url: str | None = None
    for run in runs:
        if not _is_trusted_workflow_run(run, repo, workflow):
            continue
        jobs = api(f"repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100", key="jobs")["jobs"]
        matched = [job for job in jobs if job.get("name") == job_name]
        if not any(job.get("conclusion") == "success" for job in matched):
            if record_failing and failing_url is None and any(
                job.get("conclusion") in ("failure", "cancelled", "timed_out") for job in matched
            ):
                url = run.get("html_url")
                if isinstance(url, str) and url:
                    failing_url = url
            continue
        artifacts = api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?per_page=100", key="artifacts")["artifacts"]
        candidates = sorted(
            (artifact for artifact in artifacts if artifact["name"].startswith(artifact_prefix) and not artifact["expired"]),
            key=lambda artifact: artifact.get("created_at", ""),
        )
        if candidates:
            newest = candidates[-1]
            return (
                {
                    "run_id": run["id"],
                    "head_sha": run["head_sha"],
                    "artifact": newest["name"],
                    "created_at": newest.get("created_at", ""),
                },
                failing_url,
            )
    return None, failing_url


def find_night_profile(repo: str, target: str, api: GhApi = _gh_api) -> dict[str, object]:
    """The newest release dry run on main whose qualification of `target`
    passed, and the name of its newest candidate artifact that has not
    expired. A release dry run has more jobs than one page lists, so its jobs
    and artifacts are read page by page."""
    nightly = stale_target(target)
    runs = api(f"repos/{repo}/actions/workflows/{NIGHTLY_WORKFLOW}/runs?branch=main&status=completed&per_page={NIGHTLY_RUNS_SEARCHED}")
    found, _ = _newest_artifact(
        runs["workflow_runs"],
        repo=repo,
        workflow=NIGHTLY_WORKFLOW,
        job_name=nightly.aggregate_job,
        artifact_prefix=nightly.artifact_prefix,
        api=api,
    )
    if found is not None:
        return {"run_id": found["run_id"], "head_sha": found["head_sha"], "artifact": found["artifact"]}
    raise PgsoError(f"no qualified nightly profile for {target} in the last {NIGHTLY_RUNS_SEARCHED} release dry runs")


def _newest_refresh_artifact(
    repo: str,
    check: StaleTarget,
    api: GhApi,
) -> dict[str, object] | None:
    """Newest non-expired stale-only refreshed profile artifact from a passed
    `check.refresh_job` run on main. Queries repository artifacts by exact
    artifact name so refreshes stay visible across their full retention window
    (> 36h) in one listing call instead of fanning out over `nightly.yml` runs,
    then authenticates the producer workflow run (same repository, expected
    workflow path, schedule/workflow_dispatch event, and main head branch)
    before trusting its artifact."""
    artifacts = api(
        f"repos/{repo}/actions/artifacts?name={check.refresh_artifact_name}&per_page={REFRESH_ARTIFACTS_SEARCHED}"
    ).get("artifacts", [])
    candidates = sorted(
        (
            artifact
            for artifact in artifacts
            if artifact.get("name") == check.refresh_artifact_name
            and not artifact.get("expired")
            and isinstance(artifact.get("workflow_run"), Mapping)
            and artifact["workflow_run"].get("head_branch") == "main"
            and artifact["workflow_run"].get("id") is not None
            and artifact["workflow_run"].get("repository_id") is not None
            and artifact["workflow_run"].get("head_repository_id") is not None
            and artifact["workflow_run"].get("head_repository_id") == artifact["workflow_run"].get("repository_id")
        ),
        key=lambda artifact: str(artifact.get("created_at", "")),
        reverse=True,
    )
    for artifact in candidates:
        workflow_run = artifact["workflow_run"]
        run_id = workflow_run["id"]
        run = api(f"repos/{repo}/actions/runs/{run_id}")
        if not _is_trusted_nightly_run(run, repo, check):
            continue
        jobs = api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", key="jobs")["jobs"]
        if any(job.get("name") == check.refresh_job and job.get("conclusion") == "success" for job in jobs):
            return {
                "run_id": run_id,
                "head_sha": run.get("head_sha") or workflow_run.get("head_sha", ""),
                "artifact": artifact["name"],
                "created_at": artifact.get("created_at", ""),
            }
    return None


def find_stale_profile(
    repo: str,
    target: str,
    api: GhApi = _gh_api,
    *,
    now: datetime.datetime | None = None,
    current_run_id: int | None = None,
) -> dict[str, object]:
    """Find the newest usable stale profile for `target`: the newer of the last
    qualified `release-dry-run.yml` candidate artifact and the last `nightly.yml`
    stale-only refreshed artifact. Never used by releases."""
    check = stale_target(target)
    current_time = datetime.datetime.now(datetime.timezone.utc) if now is None else now

    nightly_runs = api(
        f"repos/{repo}/actions/workflows/{NIGHTLY_WORKFLOW}/runs?branch=main&status=completed&per_page={NIGHTLY_RUNS_SEARCHED}"
    )["workflow_runs"]
    nightly_found, failing_nightly_url = _newest_artifact(
        nightly_runs,
        repo=repo,
        workflow=NIGHTLY_WORKFLOW,
        job_name=check.aggregate_job,
        artifact_prefix=check.artifact_prefix,
        api=api,
        record_failing=True,
    )

    refresh_found = _newest_refresh_artifact(repo, check, api)

    chosen: dict[str, object] | None = None
    source = "none"
    if nightly_found is not None and refresh_found is not None:
        nightly_ts = _parse_iso_utc(str(nightly_found.get("created_at", "")))
        refresh_ts = _parse_iso_utc(str(refresh_found.get("created_at", "")))
        if refresh_ts is not None and (nightly_ts is None or refresh_ts > nightly_ts):
            chosen, source = refresh_found, "refresh"
        else:
            chosen, source = nightly_found, "nightly"
    elif nightly_found is not None:
        chosen, source = nightly_found, "nightly"
    elif refresh_found is not None:
        chosen, source = refresh_found, "refresh"

    refresh_in_progress = _active_refresh_exists(repo, check, api, current_run_id=current_run_id)

    if chosen is None:
        return {
            "status": PROFILE_STALE_STATUS,
            "run_id": None,
            "head_sha": "",
            "artifact": "",
            "source": "none",
            "created_at": "",
            "age_hours": None,
            "needs_refresh": not refresh_in_progress,
            "refresh_in_progress": refresh_in_progress,
            "failing_nightly_url": failing_nightly_url,
        }

    created_at = str(chosen.get("created_at", ""))
    created_ts = _parse_iso_utc(created_at)
    age_hours = (
        round(max((current_time - created_ts).total_seconds(), 0.0) / 3600.0, 2)
        if created_ts is not None
        else 0.0
    )
    needs_refresh = age_hours > MAX_STALE_PROFILE_AGE_HOURS and not refresh_in_progress
    return {
        "status": "ok",
        "run_id": chosen["run_id"],
        "head_sha": chosen["head_sha"],
        "artifact": chosen["artifact"],
        "source": source,
        "created_at": created_at,
        "age_hours": age_hours,
        "needs_refresh": needs_refresh,
        "refresh_in_progress": refresh_in_progress,
        "failing_nightly_url": failing_nightly_url,
    }


def already_checked(repo: str, sha: str, run_id: int, target: str, api: GhApi = _gh_api) -> bool:
    """Whether an earlier scheduled check of `sha` built the candidate and
    reported its result. A run that ended before that, or only refreshed the
    stale profile, does not count, and an answer that cannot be read counts as
    no check, so the commit is checked again."""
    check = stale_target(target)
    try:
        runs = api(f"repos/{repo}/actions/workflows/{check.workflow}/runs?event=schedule&head_sha={sha}&status=completed&per_page=20")
        for run in runs["workflow_runs"]:
            if not _is_trusted_workflow_run(run, repo, check.workflow, events=("schedule",)):
                continue
            if run["id"] == run_id:
                continue
            jobs = {job["name"]: job["conclusion"] for job in api(f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100", key="jobs")["jobs"]}
            if jobs.get(check.refresh_job) not in (None, "skipped"):
                continue
            if jobs.get(check.candidate_job) in ("success", "failure") and jobs.get(check.report_job) == "success":
                return True
    except (PgsoError, KeyError, TypeError) as error:
        emit_progress(f"cannot read the earlier checks of {sha}, so checking it: {error}", sink=sys.stderr)
    return False


def _issue_contains_marker(repo: str, number: int, marker: str, gh: release_dry_run.GhRunner) -> bool:
    raw = gh(["issue", "view", str(number), "--repo", repo, "--json", "body,comments"], None)
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        return False
    if not isinstance(parsed, dict):
        return False
    body = parsed.get("body")
    if isinstance(body, str) and marker in body:
        return True
    comments = parsed.get("comments")
    if isinstance(comments, list):
        for item in comments:
            if isinstance(item, dict) and isinstance(item.get("body"), str) and marker in item["body"]:
                return True
    return False


def report(
    result: str,
    *,
    repo: str,
    run_url: str,
    commit: str,
    target: str,
    night_sha: str = "",
    failing_nightly_url: str = "",
    drift_summary: str = "",
    gh: release_dry_run.GhRunner = release_dry_run.run_gh,
) -> str:
    """Opens or comments on the target's issue after a failure or profile-stale
    outcome on main, and closes open stale issues after a pass.

    Marker deduplication for `profile_stale` (`<!-- pgso-stale-night:<sha> -->`)
    is best-effort at the CLI level because GitHub Issues has no compare-and-swap;
    `nightly.yml` serializes `report` jobs per target with a concurrency group.
    """
    check = stale_target(target)
    if result == PROFILE_STALE_STATUS:
        stale_numbers = release_dry_run.open_issue_numbers(repo, gh, title=check.stale_issue_title)
        night_tag = night_sha.strip() or "none"
        marker = f"{NIGHT_MARKER_PREFIX}{night_tag} -->"
        if stale_numbers and _issue_contains_marker(repo, stale_numbers[0], marker, gh):
            return f"already noted night {night_tag} on #{stale_numbers[0]}"
        lines = [
            f"The stale PGSO profile for `{target}` is too old or drifted past the {MAX_STALE_MISMATCH_SHARE:.0%} cap.",
            "",
            f"- Profile source commit: `{night_tag}`",
            f"- Stale check run: {run_url}",
        ]
        if failing_nightly_url.strip():
            lines.append(f"- Failing nightly dry run: {failing_nightly_url.strip()}")
        if drift_summary.strip():
            lines.append(f"- Drift: {drift_summary.strip()}")
        lines.extend([
            "",
            "This is a profile freshness problem, not a failure of the latest main commit. "
            "A workload-only stale profile refresh runs automatically while the nightly dry run recovers.",
            "",
            marker,
        ])
        body = "\n".join(lines)
        if not stale_numbers:
            gh(["issue", "create", "--repo", repo, "--title", check.stale_issue_title, "--body-file", "-"], body)
            return "opened a profile-stale issue"
        gh(["issue", "comment", str(stale_numbers[0]), "--repo", repo, "--body-file", "-"], body)
        return f"commented on #{stale_numbers[0]}"

    title = check.issue_title
    numbers = release_dry_run.open_issue_numbers(repo, gh, title=title)
    if result == "failure":
        body = (
            f"The stale-profile PGSO check failed on `{commit}`.\n\n"
            f"Run: {run_url}\n\n"
            "The nightly PGSO qualification of this commit would likely fail the same way. "
            "Fix it on main; the next passing check closes this issue."
        )
        if not numbers:
            gh(["issue", "create", "--repo", repo, "--title", title, "--body-file", "-"], body)
            return "opened an issue"
        gh(["issue", "comment", str(numbers[0]), "--repo", repo, "--body-file", "-"], body)
        return f"commented on #{numbers[0]}"

    stale_numbers = release_dry_run.open_issue_numbers(repo, gh, title=check.stale_issue_title)
    all_numbers = sorted(set(numbers) | set(stale_numbers))
    for number in all_numbers:
        gh(["issue", "comment", str(number), "--repo", repo, "--body-file", "-"], f"The stale-profile PGSO check passed on `{commit}`.\n\nRun: {run_url}")
        gh(["issue", "close", str(number), "--repo", repo], None)
    return "closed " + ", ".join(f"#{number}" for number in all_numbers) if all_numbers else "nothing to report"


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.pgso.stale")
    commands = parser.add_subparsers(dest="command", required=True)
    find = commands.add_parser("find-profile", help="name the newest qualified nightly or refreshed stale profile artifact")
    find.add_argument("--repo", required=True)
    find.add_argument("--target", default="aarch64-linux")
    find.add_argument("--current-run-id", type=int, default=None)
    candidate = commands.add_parser("candidate", help="build a candidate from the night's profile")
    candidate.add_argument("--profile-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--output-dir", required=True, type=pathlib.Path)
    candidate.add_argument("--llvm-bin", required=True)
    candidate.add_argument("--target", default="aarch64-linux")
    candidate.add_argument("--zig", default="zig")
    refresher = commands.add_parser("refresh", help="build a workloads-only refreshed profile strictly for stale checks")
    refresher.add_argument("--output-dir", required=True, type=pathlib.Path)
    refresher.add_argument("--llvm-bin", required=True)
    refresher.add_argument("--target", default="aarch64-linux")
    refresher.add_argument("--zig", default="zig")
    refresher.add_argument("--bun", default="bun")
    refresher.add_argument("--corpus", type=pathlib.Path, default=DEFAULT_CORPUS)
    checked = commands.add_parser("already-checked", help="print true when a scheduled check of the commit already reported")
    checked.add_argument("--repo", required=True)
    checked.add_argument("--sha", required=True)
    checked.add_argument("--run-id", required=True, type=int)
    checked.add_argument("--target", default="aarch64-linux")
    fidelity = commands.add_parser("fidelity", help="compare a stale candidate of a night's own commit with the night's candidate")
    fidelity.add_argument("--stale-manifest", required=True, type=pathlib.Path)
    fidelity.add_argument("--night-dir", required=True, type=pathlib.Path)
    reporter = commands.add_parser("report", help="open, update, or close the stale-profile issue")
    reporter.add_argument("--repo", required=True)
    reporter.add_argument("--result", required=True, choices=("success", "failure", PROFILE_STALE_STATUS))
    reporter.add_argument("--run-url", required=True)
    reporter.add_argument("--commit", required=True)
    reporter.add_argument("--target", default="aarch64-linux")
    reporter.add_argument("--night-sha", default="")
    reporter.add_argument("--failing-nightly-url", default="")
    reporter.add_argument("--drift-summary", default="")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = _parser().parse_args(argv)
    try:
        if arguments.command == "find-profile":
            found = find_stale_profile(
                arguments.repo,
                arguments.target,
                api=_gh_api,
                current_run_id=arguments.current_run_id,
            )
            print(json.dumps(found))
            if found.get("status") == PROFILE_STALE_STATUS:
                return EXIT_PROFILE_STALE
        elif arguments.command == "candidate":
            print(run_candidate(arguments))
        elif arguments.command == "refresh":
            print(run_refresh(arguments))
        elif arguments.command == "fidelity":
            print(check_fidelity(arguments.stale_manifest, arguments.night_dir))
        elif arguments.command == "already-checked":
            print("true" if already_checked(arguments.repo, arguments.sha, arguments.run_id, arguments.target) else "false")
        else:
            report_kwargs: dict[str, object] = {
                "repo": arguments.repo,
                "run_url": arguments.run_url,
                "commit": arguments.commit,
                "target": arguments.target,
            }
            if arguments.night_sha:
                report_kwargs["night_sha"] = arguments.night_sha
            if arguments.failing_nightly_url:
                report_kwargs["failing_nightly_url"] = arguments.failing_nightly_url
            if arguments.drift_summary:
                report_kwargs["drift_summary"] = arguments.drift_summary
            print(report(arguments.result, **report_kwargs))
    except ProfileTooOldError as error:
        show_error("pgso stale", error)
        return EXIT_PROFILE_STALE
    except (PgsoError, PipelineCancelled, release_dry_run.ReleaseDryRunError) as error:
        show_error("pgso stale", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
