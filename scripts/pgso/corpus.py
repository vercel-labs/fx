from __future__ import annotations

import argparse
import contextlib
import dataclasses
import json
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from collections.abc import Callable, Iterator, Mapping, Sequence

from scripts import child_process
from scripts.pgso.model import (
    PgsoError,
    checked_is_dir,
    checked_is_file,
    copy_executable,
    copy_notes,
    is_scenario_name,
    make_folder,
    matching_names,
    missing_or_empty,
    path_error,
    present,
    raw_profiles,
    read_sha256,
    remove_file,
    resolved,
    sha256_file,
)
from scripts.pgso.pipeline import keep_startup_profile, merge_profile_batch
from scripts.zig_imports import display
from scripts.pgso.runner import CommandFailed, CommandResult, PipelineCancelled, display_line, emit_progress, entry_text, error_with_notes, hermetic_environment, run_build_steps, run_checked, show, show_result


REQUIRED_DIRECT_COMMANDS = (
    ("help",),
    ("--version",),
    ("status", "--json"),
    ("doctor", "--all", "--json"),
    ("sessions", "--json"),
)
MAX_PROFILE_RUNS = 100
DEFAULT_TRAINING_WORKERS = 4

REQUIRED_EXCLUSIONS = (
    "notifications.test.ts",
    "tui-agent.test.ts",
    "tui-command-permissions.test.ts",
)

# Filters out `[dev-experiment:<name>]` tests when running E2E files against
# stable builds, where experimental features are compiled out.
DEV_EXPERIMENT_TEST_FILTER = r"^(?!.*\[dev-experiment:[^\]]+\])"

ISOLATED_ENVIRONMENT_KEYS = (
    "AI_GATEWAY_API_KEY",
    "VERCEL_OIDC_TOKEN",
    "LLVM_PROFILE_FILE",
    "TMUX",
    "TMUX_PANE",
    "TMUX_TMPDIR",
    "FX_TRACE_LOG",
    "FX_TRACE_SCOPES",
    "FX_E2E_DISABLE_DOTENV",
)

@dataclasses.dataclass(frozen=True)
class Scenario:
    name: str
    argv: tuple[str, ...]
    cwd: str
    env_set: tuple[tuple[str, str], ...]
    env_unset: tuple[str, ...]
    timeout_seconds: float
    requires_tmux: bool
    allow_keychain: bool
    test_file: str | None
    profile_runs: int = 1
    # The exit code a direct command must return, such as 1 for a doctor
    # run in a training home that has no credential.
    expected_exit: int = 0
    workload_file: str | None = None

    @property
    def kind(self) -> str:
        if self.test_file is not None:
            return "e2e"
        if self.workload_file is not None:
            return "workload"
        return "direct"


@dataclasses.dataclass(frozen=True)
class Corpus:
    repo_root: pathlib.Path
    manifest_path: pathlib.Path
    manifest_sha256: str
    scenarios: tuple[Scenario, ...]
    intentional_exclusions: tuple[tuple[str, str], ...]
    verification_scenarios: tuple[Scenario, ...] = ()
    pr_ci_only_scenarios: tuple[Scenario, ...] = ()

    @property
    def training_test_files(self) -> tuple[str, ...]:
        return tuple(
            scenario.test_file
            for scenario in self.scenarios
            if scenario.test_file is not None
        )

    @property
    def training_workload_files(self) -> tuple[str, ...]:
        return tuple(
            scenario.workload_file
            for scenario in self.scenarios
            if scenario.workload_file is not None
        )

    @property
    def verification_test_files(self) -> tuple[str, ...]:
        return tuple(
            scenario.test_file
            for scenario in self.verification_scenarios
            if scenario.test_file is not None
        )

    @property
    def pr_ci_only_test_files(self) -> tuple[str, ...]:
        return tuple(
            scenario.test_file
            for scenario in self.pr_ci_only_scenarios
            if scenario.test_file is not None
        )

    @property
    def test_files(self) -> tuple[str, ...]:
        return (*self.training_test_files, *self.verification_test_files)

    @property
    def candidate_scenarios(self) -> tuple[Scenario, ...]:
        return (*self.scenarios, *self.verification_scenarios)

    @property
    def weekly_backstop_scenarios(self) -> tuple[Scenario, ...]:
        return (*self.verification_scenarios, *self.pr_ci_only_scenarios)


@dataclasses.dataclass(frozen=True)
class ScenarioResult:
    name: str
    status: str
    elapsed_seconds: float
    raw_profiles: int
    error: str | None = None


@dataclasses.dataclass(frozen=True)
class CorpusResult:
    passed: int
    skipped: int
    failed: int
    merged_raw_profiles: int
    results: tuple[ScenarioResult, ...]


CONTROL_PASSED = "passes on control: possible PGSO fault"
CONTROL_FAILED = "fails on control too: not a PGSO fault"


@dataclasses.dataclass(frozen=True)
class ControlCheck:
    """One more run, on the ReleaseSafe control binary, of the scenario that
    failed on the candidate, to tell a PGSO fault from a plain failure. It
    only explains the failure: the scenario has failed either way."""

    scenario: str
    # "passed" or "failed" on the control; "not_run" when the run could not
    # start, such as a missing control binary; "cancelled" by a signal.
    status: str
    verdict: str
    elapsed_seconds: float
    error: str | None = None


class CorpusRunError(PgsoError):
    def __init__(self, message: str, result: CorpusResult) -> None:
        super().__init__(message)
        self.result = result
        self.control_check: ControlCheck | None = None


def _mapping(value: object, label: str) -> Mapping[str, object]:
    if not isinstance(value, dict):
        raise PgsoError(f"{label} must be an object")
    if not all(isinstance(key, str) for key in value):
        raise PgsoError(f"{label} keys must be strings")
    return value


def _string_mapping(value: object, label: str) -> dict[str, str]:
    mapping = _mapping(value, label)
    if not all(isinstance(item, str) for item in mapping.values()):
        raise PgsoError(f"{label} values must be strings")
    return {key: item for key, item in mapping.items() if isinstance(item, str)}


def _string_sequence(
    value: object,
    label: str,
    *,
    allow_empty: bool = False,
) -> tuple[str, ...]:
    if (
        not isinstance(value, list)
        or (not value and not allow_empty)
        or not all(
            isinstance(item, str) and item for item in value
        )
    ):
        raise PgsoError(f"{label} must be a list of nonempty strings")
    return tuple(value)


def _resolve_cwd(repo_root: pathlib.Path, cwd: str) -> pathlib.Path:
    repo_root = resolved(repo_root, "repository root")
    # A symlink loop is RuntimeError on Python 3.12 (`resolved`).
    resolved_cwd = resolved(repo_root / cwd, "scenario cwd")
    try:
        resolved_cwd.relative_to(repo_root)
    except ValueError as error:
        raise PgsoError(f"scenario cwd escapes repository: {cwd}") from error
    try:
        found = checked_is_dir(resolved_cwd)
    except OSError as error:
        # A folder that is there and cannot be checked is not a missing one.
        raise PgsoError(f"could not read scenario cwd: {path_error(resolved_cwd, error)}") from error
    if not found:
        raise PgsoError(f"scenario cwd does not exist: {cwd}")
    return resolved_cwd


def _is_live_test(test_file: str) -> bool:
    return re.search(r"(?:^|-)live(?:-|\.)", test_file) is not None


def _parse_scenario(
    raw: object,
    *,
    defaults: Mapping[str, object],
    repo_root: pathlib.Path,
    phase: str = "training",
) -> Scenario:
    values = dict(defaults)
    values.update(_mapping(raw, "scenario"))

    name = values.get("name")
    if not is_scenario_name(name):
        raise PgsoError(f"invalid scenario name: {name!r}")
    argv = _string_sequence(values.get("argv"), f"scenario {name} argv")

    cwd = values.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        raise PgsoError(f"scenario {name} cwd must be a nonempty string")
    _resolve_cwd(repo_root, cwd)

    default_env_set = _string_mapping(
        defaults.get("env_set", {}),
        "default env_set",
    )
    scenario_raw = _mapping(raw, "scenario")
    scenario_env_set = _string_mapping(
        scenario_raw.get("env_set", {}),
        f"scenario {name} env_set",
    )
    env_set = {**default_env_set, **scenario_env_set}
    reserved = set(env_set) & ({"HOME"} | set(ISOLATED_ENVIRONMENT_KEYS))
    if reserved:
        raise PgsoError(
            f"scenario {name} sets reserved environment key: "
            f"{', '.join(sorted(reserved))}"
        )
    env_unset = _string_sequence(
        values.get("env_unset", []),
        f"scenario {name} env_unset",
        allow_empty=True,
    )
    overlap = set(env_set) & set(env_unset)
    if overlap:
        raise PgsoError(
            f"scenario {name} sets and unsets the same environment key: "
            f"{', '.join(sorted(overlap))}"
        )

    timeout_seconds = values.get("timeout_seconds")
    try:
        # JSON can give NaN and Infinity too.
        child_process.check_time_limit(timeout_seconds)
    except ValueError as error:
        raise PgsoError(f"scenario {name} timeout_seconds: {error}") from None
    requires_tmux = values.get("requires_tmux")
    if not isinstance(requires_tmux, bool):
        raise PgsoError(f"scenario {name} requires_tmux must be a boolean")
    allow_keychain = values.get("allow_keychain", False)
    if not isinstance(allow_keychain, bool):
        raise PgsoError(f"scenario {name} allow_keychain must be a boolean")
    profile_runs = values.get("profile_runs", 1)
    if (
        isinstance(profile_runs, bool)
        or not isinstance(profile_runs, int)
        or not 1 <= profile_runs <= MAX_PROFILE_RUNS
    ):
        raise PgsoError(
            f"scenario {name} profile_runs must be an integer from 1 to "
            f"{MAX_PROFILE_RUNS}"
        )

    expected_exit = values.get("expected_exit", 0)
    if (
        isinstance(expected_exit, bool)
        or not isinstance(expected_exit, int)
        or not 0 <= expected_exit <= 255
    ):
        raise PgsoError(
            f"scenario {name} expected_exit must be an integer from 0 to 255"
        )

    test_file = values.get("test_file")
    workload_file = values.get("workload_file")
    if test_file is not None and workload_file is not None:
        raise PgsoError(
            f"scenario {name} cannot set both test_file and workload_file"
        )
    if test_file is not None:
        if not isinstance(test_file, str) or pathlib.Path(test_file).name != test_file:
            raise PgsoError(f"invalid corpus test file: {test_file!r}")
        if test_file in REQUIRED_EXCLUSIONS or _is_live_test(test_file):
            raise PgsoError(f"forbidden corpus test: {test_file}")
        expected_argv = (
            "bun",
            "test",
            "--max-concurrency",
            "1",
            f"./{test_file}",
        )
        if argv != expected_argv:
            raise PgsoError(f"scenario {name} test command mismatch")
        expected_test = repo_root / "tests" / "e2e" / test_file
        try:
            found = checked_is_file(expected_test)
        except OSError as error:
            raise PgsoError(f"could not read E2E test file: {path_error(expected_test, error)}") from error
        if not found:
            raise PgsoError(f"test file does not exist: {test_file}")
    if workload_file is not None:
        if phase not in ("training", "verification"):
            raise PgsoError(
                f"workload scenario {name} is only supported in training and verification scenarios"
            )
        if (
            not isinstance(workload_file, str)
            or pathlib.Path(workload_file).name != workload_file
            or not workload_file.endswith(".ts")
            or workload_file.endswith(".test.ts")
        ):
            raise PgsoError(f"invalid corpus workload file: {workload_file!r}")
        if cwd != "scripts/pgso/workloads":
            raise PgsoError(
                f"workload scenario {name} cwd must be scripts/pgso/workloads"
            )
        expected_argv = (
            "bun",
            "run",
            f"./{workload_file}",
            "{binary}",
        )
        if argv != expected_argv:
            raise PgsoError(f"scenario {name} workload command mismatch")
        if allow_keychain:
            raise PgsoError(
                f"workload scenario {name} cannot request Keychain access"
            )
        expected_workload = repo_root / "scripts" / "pgso" / "workloads" / workload_file
        try:
            found = checked_is_file(expected_workload)
        except OSError as error:
            raise PgsoError(f"could not read workload file: {path_error(expected_workload, error)}") from error
        if not found:
            raise PgsoError(f"workload file does not exist: {workload_file}")

    direct_profile_runs_ok = (
        phase == "training"
        and argv[0] == "{binary}"
        and test_file is None
        and workload_file is None
        and not requires_tmux
        and not allow_keychain
    )
    workload_profile_runs_ok = (
        phase == "training"
        and workload_file is not None
        and not allow_keychain
    )
    if profile_runs != 1 and not (direct_profile_runs_ok or workload_profile_runs_ok):
        raise PgsoError(
            f"scenario {name} profile_runs is only supported for "
            "noninteractive direct training commands and training workloads "
            "without Keychain access"
        )

    if expected_exit != 0 and (
        argv[0] != "{binary}" or test_file is not None or workload_file is not None
    ):
        raise PgsoError(
            f"scenario {name} expected_exit is only supported for direct "
            "training commands"
        )

    if "skip_reason" in defaults or "skip_reason" in scenario_raw:
        raise PgsoError(f"scenario {name} cannot be skipped")

    return Scenario(
        name=name,
        argv=argv,
        cwd=cwd,
        env_set=tuple(sorted(env_set.items())),
        env_unset=env_unset,
        timeout_seconds=float(timeout_seconds),
        requires_tmux=requires_tmux,
        allow_keychain=allow_keychain,
        test_file=test_file,
        profile_runs=profile_runs,
        expected_exit=expected_exit,
        workload_file=workload_file,
    )


def _e2e_test_files(folder: pathlib.Path) -> set[str]:
    """The names of the `*.test.ts` entries in `folder` (`matching_names`):
    a locked tests/e2e is an error, not one with no test files."""
    return matching_names(folder, "*.test.ts")


def _workload_files(folder: pathlib.Path) -> set[str]:
    """The names of the root `*.ts` entries in `folder` (`matching_names`)."""
    return matching_names(folder, "*.ts")


def load_corpus(
    path: pathlib.Path,
    *,
    repo_root: pathlib.Path | None = None,
) -> Corpus:
    path = resolved(path, "corpus manifest")
    try:
        # A manifest in a folder without search permission is an error that
        # names it, not a missing one (`checked_is_file`).
        if not checked_is_file(path):
            raise PgsoError(f"corpus manifest does not exist: {path}")
        payload = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise PgsoError(f"could not read corpus manifest: {error}") from error
    root = path.parents[2] if repo_root is None else resolved(repo_root, "repository root")
    document = _mapping(payload, "corpus manifest")
    if document.get("version") != 1:
        raise PgsoError("unsupported corpus manifest version")

    exclusions = _string_mapping(
        document.get("intentional_exclusions"),
        "intentional_exclusions",
    )
    for required in REQUIRED_EXCLUSIONS:
        if required not in exclusions:
            raise PgsoError(f"missing required corpus exclusion: {required}")

    defaults = _mapping(document.get("defaults", {}), "corpus defaults")
    raw_scenarios = document.get("scenarios")
    if not isinstance(raw_scenarios, list) or not raw_scenarios:
        raise PgsoError("corpus scenarios must be a nonempty list")
    scenarios = tuple(
        _parse_scenario(raw, defaults=defaults, repo_root=root, phase="training")
        for raw in raw_scenarios
    )
    raw_verification_scenarios = document.get("verification_scenarios", [])
    if not isinstance(raw_verification_scenarios, list):
        raise PgsoError("verification_scenarios must be a list")
    verification_scenarios = tuple(
        _parse_scenario(raw, defaults=defaults, repo_root=root, phase="verification")
        for raw in raw_verification_scenarios
    )
    raw_pr_ci_only = document.get("pr_ci_only_scenarios", [])
    if not isinstance(raw_pr_ci_only, list):
        raise PgsoError("pr_ci_only_scenarios must be a list")
    pr_ci_only_scenarios = tuple(
        _parse_scenario(raw, defaults=defaults, repo_root=root, phase="pr_ci_only")
        for raw in raw_pr_ci_only
    )
    all_scenarios = (*scenarios, *verification_scenarios, *pr_ci_only_scenarios)
    names = [scenario.name for scenario in all_scenarios]
    if len(set(names)) != len(names):
        raise PgsoError("duplicate scenario name in corpus manifest")

    test_files = [
        scenario.test_file
        for scenario in all_scenarios
        if scenario.test_file is not None
    ]
    if len(set(test_files)) != len(test_files):
        raise PgsoError("duplicate corpus test file")
    workload_files = [
        scenario.workload_file
        for scenario in (*scenarios, *verification_scenarios)
        if scenario.workload_file is not None
    ]
    if len(set(workload_files)) != len(workload_files):
        raise PgsoError("duplicate corpus workload file")
    workloads_dir = root / "scripts" / "pgso" / "workloads"
    try:
        discovered_workload_files = _workload_files(workloads_dir)
    except OSError as error:
        raise PgsoError(
            f"could not read workload folder: {path_error(workloads_dir, error)}"
        ) from error
    unclassified_workloads = sorted(discovered_workload_files - set(workload_files))
    if unclassified_workloads:
        label = "file" if len(unclassified_workloads) == 1 else "files"
        raise PgsoError(
            f"unclassified PGSO workload {label}: " + ", ".join(unclassified_workloads)
        )
    duplicated_exclusions = set(test_files) & set(exclusions)
    if duplicated_exclusions:
        raise PgsoError(
            "E2E test file has multiple corpus classifications: "
            + ", ".join(sorted(duplicated_exclusions))
        )

    e2e = root / "tests" / "e2e"
    try:
        discovered_test_files = _e2e_test_files(e2e)
    except OSError as error:
        raise PgsoError(f"could not read E2E test folder: {path_error(e2e, error)}") from error
    classified_test_files = set(test_files) | set(exclusions)
    unclassified = sorted(discovered_test_files - classified_test_files)
    if unclassified:
        label = "file" if len(unclassified) == 1 else "files"
        raise PgsoError(
            f"unclassified E2E test {label}: " + ", ".join(unclassified)
        )
    stale_exclusions = sorted(set(exclusions) - discovered_test_files)
    if stale_exclusions:
        label = "file" if len(stale_exclusions) == 1 else "files"
        verb = "does" if len(stale_exclusions) == 1 else "do"
        raise PgsoError(
            f"excluded E2E test {label} {verb} not exist: "
            + ", ".join(stale_exclusions)
        )

    direct_commands = {
        scenario.argv[1:]
        for scenario in scenarios
        if scenario.argv[0] == "{binary}"
        and scenario.test_file is None
        and scenario.workload_file is None
    }
    for required in REQUIRED_DIRECT_COMMANDS:
        if required not in direct_commands:
            raise PgsoError(
                "missing required direct command: " + " ".join(required)
            )

    return Corpus(
        repo_root=root,
        manifest_path=path,
        manifest_sha256=read_sha256(path, "corpus manifest"),
        scenarios=scenarios,
        intentional_exclusions=tuple(sorted(exclusions.items())),
        verification_scenarios=verification_scenarios,
        pr_ci_only_scenarios=pr_ci_only_scenarios,
    )


@contextlib.contextmanager
def _installed_training_binary(
    corpus: Corpus,
    binary: pathlib.Path,
) -> Iterator[pathlib.Path]:
    try:
        missing = not checked_is_file(binary) or binary.stat().st_size == 0
    except OSError as error:
        raise PgsoError(f"could not read training binary: {path_error(binary, error)}") from error
    if missing:
        raise PgsoError(f"training binary is missing or empty: {binary}")
    canonical = corpus.repo_root / "zig-out" / "bin" / "fx"
    try:
        canonical.parent.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        raise PgsoError(f"could not prepare canonical training binary folder: {path_error(canonical.parent, error)}") from error
    try:
        linked = canonical.is_symlink()
    except OSError as error:
        raise PgsoError(f"could not read canonical training binary: {path_error(canonical, error)}") from error
    if linked:
        raise PgsoError(f"canonical training binary cannot be a symlink: {canonical}")
    if resolved(binary, "training binary") == resolved(canonical, "canonical training binary"):
        yield canonical
        return

    backup: pathlib.Path | None = None
    original_hash: str | None = None
    try:
        installed = present(canonical)
        if installed and not checked_is_file(canonical):
            raise PgsoError(f"canonical training binary is not a file: {canonical}")
        if installed:
            original_hash = sha256_file(canonical)
    except OSError as error:
        raise PgsoError(f"could not read canonical training binary: {path_error(canonical, error)}") from error
    if installed:
        backup = canonical.with_name(
            f".{canonical.name}.pgso-backup-{uuid.uuid4().hex}"
        )
        try:
            os.replace(canonical, backup)
        except OSError as error:
            raise PgsoError(f"could not install training binary: {path_error(canonical, error)}") from error

    try:
        _install_training_binary(binary, canonical)
        yield canonical
    except BaseException as error:
        # The first error stays the one raised; a failed restore is noted on
        # it. Only a GeneratorExit, from close() or garbage collection,
        # gives way: close() drops it, and its note with it.
        try:
            _restore_canonical_binary(canonical, backup, original_hash)
        except PgsoError as restore_error:
            if isinstance(error, GeneratorExit):
                raise
            error.add_note(str(restore_error))
            copy_notes(restore_error, error)
        raise
    _restore_canonical_binary(canonical, backup, original_hash)


def _install_training_binary(binary: pathlib.Path, canonical: pathlib.Path) -> None:
    """Copies `binary` to `canonical` through a temporary file beside it, and
    checks that the two hashes match."""
    try:
        with tempfile.NamedTemporaryFile(
            dir=canonical.parent,
            prefix=f".{canonical.name}.",
            suffix=".tmp",
            delete=False,
        ) as temporary_file:
            temporary = pathlib.Path(temporary_file.name)
    except OSError as error:
        raise PgsoError(f"could not install training binary: {path_error(canonical, error)}") from error
    try:
        copy_executable(binary, temporary, "training binary", "canonical training binary")
        try:
            os.replace(temporary, canonical)
        except OSError as error:
            raise PgsoError(f"could not install training binary: {path_error(canonical, error)}") from error
    except BaseException as error:
        # The first error stays the one raised; a copy left behind is noted on it.
        try:
            temporary.unlink(missing_ok=True)
        except OSError:
            error.add_note(f"the temporary copy {display(str(temporary))} could not be removed")
        raise
    try:
        # The move took the temporary file; this checks that nothing is left.
        temporary.unlink(missing_ok=True)
    except OSError as error:
        raise PgsoError(f"could not install training binary: {path_error(canonical, error)}") from error
    try:
        installed_hash = sha256_file(canonical)
    except OSError as error:
        raise PgsoError(f"could not read canonical training binary: {path_error(canonical, error)}") from error
    try:
        binary_hash = sha256_file(binary)
    except OSError as error:
        raise PgsoError(f"could not read training binary: {path_error(binary, error)}") from error
    if installed_hash != binary_hash:
        raise PgsoError("canonical training binary hash mismatch after installation")


def _restore_canonical_binary(
    canonical: pathlib.Path,
    backup: pathlib.Path | None,
    original_hash: str | None,
) -> None:
    """Takes the training binary out of `canonical`. When a binary was there
    before, `backup` holds it and it goes back, which also replaces the
    training binary."""
    if backup is None:
        try:
            # A link goes first: checked_is_file follows it to its target,
            # which this step need not read.
            if canonical.is_symlink() or checked_is_file(canonical):
                canonical.unlink(missing_ok=True)
        except OSError as error:
            raise PgsoError(f"could not remove training binary: {path_error(canonical, error)}") from error
        return
    try:
        os.replace(backup, canonical)
    except OSError as error:
        raise PgsoError(
            f"could not restore canonical training binary: {path_error(canonical, error)}; "
            f"the old binary is at {display(str(backup))}"
        ) from error
    try:
        restored_hash = sha256_file(canonical)
    except OSError as error:
        raise PgsoError(f"could not read canonical training binary: {path_error(canonical, error)}") from error
    if restored_hash != original_hash:
        raise PgsoError("canonical training binary hash mismatch after restoration")


def _tmux_sockets(tmux_dir: pathlib.Path) -> list[pathlib.Path]:
    """The tmux sockets under `tmux_dir`, one for each server started there:
    each real socket in `tmux_dir` and in each real folder directly in it,
    tmux-<uid> for the default server and any other folder a test gave to
    `tmux -S`. rmtree would remove the socket of a server left out, and the
    server would outlive the run. A link, to a folder or to a socket, could
    lead to a server outside it, so only a real socket in a real folder
    counts, as in tests/e2e/ci-run-files.sh reset_tmux. Each entry is
    checked by itself (`_entry_mode`), so a link is skipped and a link to a
    target that cannot be read is skipped too. A folder that cannot be
    listed or searched is an error that names it. A folder that is not
    there, or is gone before it is listed, has no servers."""
    sockets, failure = _found_tmux_sockets(tmux_dir)
    if failure is not None:
        raise failure
    return sockets


def _found_tmux_sockets(tmux_dir: pathlib.Path) -> tuple[list[pathlib.Path], PgsoError | None]:
    """The sockets `_tmux_sockets` gives, and its error for the first entry
    that cannot be listed or searched, or None. Every other entry is still
    listed, so the servers there can be stopped before the error is raised."""
    sockets: list[pathlib.Path] = []
    first: OSError | None = None
    try:
        entries = _entries(tmux_dir)
    except OSError as error:
        entries, first = [], error
    for entry in entries:
        try:
            mode = _entry_mode(entry)
            if mode is not None and stat.S_ISSOCK(mode):
                sockets.append(entry)
            elif mode is not None and stat.S_ISDIR(mode):
                sockets += [path for path in _entries(entry) if _is_socket(path)]
        except OSError as error:
            first = first or error
    if first is None:
        return sorted(sockets), None
    failure = PgsoError(f"could not read tmux directory: {path_error(tmux_dir, first)}")
    failure.__cause__ = first
    return sorted(sockets), failure


def _entry_mode(path: pathlib.Path) -> int | None:
    """The mode of `path` itself, never of what a link leads to. An entry
    removed since it was listed has none. Any other error is raised:
    Path.is_dir(), is_socket() and is_symlink() say False on Python 3.14
    for an entry in a folder without search permission."""
    try:
        return path.lstat().st_mode
    except FileNotFoundError:
        return None


def _is_socket(path: pathlib.Path) -> bool:
    mode = _entry_mode(path)
    return mode is not None and stat.S_ISSOCK(mode)


def _restore_owner_access(tmux_dir: pathlib.Path) -> None:
    """Gives u+rwx back to `tmux_dir` and to each real folder under it, so a
    server under a folder that a test locked (mode 0400, 0000 or 0100) is
    found and stopped, and the folder can be removed. Each folder is checked
    with lstat first, since chmod follows a link. `tmux_dir` is the run's own
    (`_cleanup_tmux` checks it first). A folder that cannot be checked or
    changed is left as it is: the socket listing then names it."""
    folders = [tmux_dir]
    while folders:
        folder = folders.pop()
        try:
            mode = folder.lstat().st_mode
            if not stat.S_ISDIR(mode):
                continue
            if mode & stat.S_IRWXU != stat.S_IRWXU:
                os.chmod(folder, stat.S_IMODE(mode) | stat.S_IRWXU)
            folders += _entries(folder)
        except OSError:
            continue


def _entries(folder: pathlib.Path) -> list[pathlib.Path]:
    """What is in `folder`. A folder that is not there has nothing in it."""
    try:
        return list(folder.iterdir())
    except FileNotFoundError:
        return []


def _cleanup_tmux(
    environment: Mapping[str, str],
    tmux_dir: pathlib.Path,
) -> None:
    if (
        tmux_dir.parent != pathlib.Path("/tmp")
        or not tmux_dir.name.startswith("fxp-tmux-")
        or tmux_dir.is_symlink()
    ):
        raise PgsoError(f"refusing to remove unowned tmux directory: {tmux_dir}")

    # Each server started under tmux_dir, the default one included, has its
    # socket there, so each is stopped by its path, as
    # tests/e2e/ci-run-files.sh reset_tmux does. A bare `tmux kill-server`
    # would follow a linked tmux-<uid>/default to a server outside it.
    cleanup_failure: tuple[str, BaseException] | None = None
    _restore_owner_access(tmux_dir)
    # A folder that cannot be listed hides its own servers only: the servers
    # found in every other folder are still stopped, and the folder is still
    # removed below. Its error is raised then.
    sockets, listing_failure = _found_tmux_sockets(tmux_dir)
    commands = [("tmux", "-S", str(socket), "kill-server") for socket in sockets]
    for command in commands:
        try:
            child_process.run(
                command,
                timeout_s=15,
                env=dict(environment),
                text=True,
            )
        except FileNotFoundError as error:
            cleanup_failure = ("tmux is required by the corpus scenario", error)
            break
        except OSError as error:
            # Any other tmux that cannot start: the folder is still removed below.
            cleanup_failure = (f"cannot run tmux: {error.strerror or error}", error)
            break
        except subprocess.TimeoutExpired as error:
            cleanup_failure = cleanup_failure or ("tmux cleanup timed out", error)

    removal_failure: OSError | None = None
    try:
        shutil.rmtree(tmux_dir)
    except FileNotFoundError:
        pass
    except OSError as error:
        removal_failure = error

    failure = listing_failure
    if cleanup_failure is not None:
        message, error = cleanup_failure
        if failure is None:
            failure = PgsoError(message)
            failure.__cause__ = error
        else:
            failure.add_note(f"the tmux cleanup also failed: {message}")
    if failure is not None:
        if removal_failure is not None:
            # The first error stays the one raised; the folder left is noted.
            failure.add_note(f"the tmux directory {display(str(tmux_dir))} could not be removed")
        raise failure
    if removal_failure is not None:
        raise PgsoError(
            f"could not remove tmux directory: {tmux_dir}"
        ) from removal_failure


def _new_tmux_dir() -> pathlib.Path:
    tmux_dir = pathlib.Path(tempfile.mkdtemp(prefix="fxp-tmux-", dir="/tmp"))
    tmux_dir.chmod(0o700)
    return tmux_dir


def _scenario_environment(runtime_home: pathlib.Path) -> dict[str, str]:
    environment = hermetic_environment(runtime_home)
    environment["FX_E2E_DISABLE_DOTENV"] = "1"
    return environment


def _prepare_runtime_home(
    runtime_home: pathlib.Path,
    *,
    allow_keychain: bool,
) -> None:
    def unprepared(error: OSError) -> PgsoError:
        return PgsoError(f"could not prepare runtime home: {path_error(runtime_home, error)}")

    tmux_config = runtime_home / ".tmux.conf"
    try:
        runtime_home.mkdir(parents=True, exist_ok=True)
        linked = tmux_config.is_symlink()
    except OSError as error:
        raise unprepared(error) from error
    if linked:
        raise PgsoError(f"isolated tmux config cannot be a symlink: {tmux_config}")
    try:
        tmux_config.write_text(
            "set-option -g history-limit 100000\n",
            encoding="utf-8",
        )
    except OSError as error:
        raise unprepared(error) from error
    # Only macOS has a Keychain; on Linux fx keeps keys in its profile file.
    if allow_keychain and sys.platform == "darwin":
        source = pathlib.Path.home() / "Library" / "Keychains"
        try:
            found = checked_is_dir(source)
        except OSError as error:
            raise PgsoError(f"could not read host Keychains directory: {path_error(source, error)}") from error
        if not found:
            raise PgsoError(f"host Keychains directory does not exist: {source}")
        # Each run prepares a scenario's home once, and a retry removes it
        # first, so a Library that is already there is an error too.
        library = runtime_home / "Library"
        try:
            library.mkdir()
            (library / "Keychains").symlink_to(source, target_is_directory=True)
        except OSError as error:
            raise unprepared(error) from error


def _result(
    results: Sequence[ScenarioResult],
    merged_raw_profiles: int,
) -> CorpusResult:
    return CorpusResult(
        passed=sum(item.status == "passed" for item in results),
        skipped=sum(item.status == "skipped" for item in results),
        failed=sum(item.status == "failed" for item in results),
        merged_raw_profiles=merged_raw_profiles,
        results=tuple(results),
    )


def _scenario_argv(
    scenario: Scenario,
    canonical: pathlib.Path,
    bun: pathlib.Path | str,
) -> tuple[str, ...]:
    resolved: list[str] = []
    for argument in scenario.argv:
        if argument == "{binary}":
            resolved.append(str(canonical))
        elif argument == "bun":
            resolved.append(str(bun))
        else:
            resolved.append(argument)
    if scenario.test_file is not None:
        return (
            *resolved[:-1],
            "-t",
            DEV_EXPERIMENT_TEST_FILTER,
            resolved[-1],
        )
    return tuple(resolved)


def _execute_scenario(
    corpus: Corpus,
    scenario: Scenario,
    canonical: pathlib.Path,
    bun: pathlib.Path | str,
    runtime_home: pathlib.Path,
    log_dir: pathlib.Path,
    environment: dict[str, str],
    command_runner: Callable[..., CommandResult],
    run_index: int = 0,
    run_count: int = 1,
    attempt_index: int = 0,
) -> CommandResult:
    scenario_home_name = (
        f"{scenario.name}-run-{run_index + 1:03d}"
        if scenario.workload_file is not None and run_count > 1
        else scenario.name
    )
    scenario_home = runtime_home / scenario_home_name
    _prepare_runtime_home(scenario_home, allow_keychain=scenario.allow_keychain)
    run_environment = dict(environment)
    run_environment.update(_scenario_environment(scenario_home))
    for key in scenario.env_unset:
        run_environment.pop(key, None)
    run_environment.update(dict(scenario.env_set))
    run_environment["HOME"] = str(scenario_home)
    run_environment["FX_E2E_DISABLE_DOTENV"] = "1"
    tmux_dir: pathlib.Path | None = None
    if scenario.requires_tmux:
        tmux_dir = _new_tmux_dir()
        run_environment["TMUX_TMPDIR"] = str(tmux_dir)

    primary_error: BaseException | None = None
    try:
        log_name = (
            scenario.name
            if run_count == 1
            else f"{scenario.name}-run-{run_index + 1:03d}"
        )
        if attempt_index > 0:
            log_name += f"-attempt-{attempt_index + 1}"
        return command_runner(
            _scenario_argv(scenario, canonical, bun),
            cwd=_resolve_cwd(corpus.repo_root, scenario.cwd),
            env=run_environment,
            timeout_s=scenario.timeout_seconds,
            log_path=log_dir / f"{log_name}.json",
            allowed_returncodes=(scenario.expected_exit,),
        )
    except BaseException as error:
        primary_error = error
        raise
    finally:
        if tmux_dir is not None:
            try:
                _cleanup_tmux(run_environment, tmux_dir)
            except Exception as cleanup_error:
                if primary_error is None:
                    raise
                # The scenario's own error stays the one raised; a cleanup
                # that failed too, such as a tmux server it could not stop,
                # is noted on it instead of being dropped.
                primary_error.add_note(f"the tmux cleanup also failed: {cleanup_error}")
                copy_notes(cleanup_error, primary_error)


def _reset_failed_tmux_e2e_attempt(
    runtime_home: pathlib.Path,
    scenario: Scenario,
    environment: Mapping[str, str],
    state: object,
) -> None:
    # A name that is not a scenario name, such as `..`, a path or one with a
    # NUL, is refused before anything is read: `..` is a child of
    # runtime_home by its parts, but it names the folder above it.
    if not is_scenario_name(scenario.name):
        raise PgsoError(f"refusing to reset an unsafe scenario name: {scenario.name!r}")
    scenario_home = runtime_home / scenario.name
    if scenario_home.parent != runtime_home:
        raise PgsoError(f"refusing to reset unsafe scenario home: {scenario_home}")
    # One lstat: is_symlink() raises a raw PermissionError on 3.12 and 3.13
    # in a folder that cannot be searched.
    try:
        linked = stat.S_ISLNK(scenario_home.lstat().st_mode)
    except FileNotFoundError:
        linked = False
    except OSError as error:
        raise PgsoError(f"could not read scenario home: {path_error(scenario_home, error)}") from error
    if linked:
        raise PgsoError(f"refusing to reset unsafe scenario home: {scenario_home}")
    try:
        shutil.rmtree(scenario_home, ignore_errors=False)
    except OSError as error:
        raise PgsoError(f"could not remove scenario home: {path_error(scenario_home, error)}") from error

    profile_pattern = environment.get("LLVM_PROFILE_FILE")
    if profile_pattern is not None:
        if not isinstance(state, set):
            raise PgsoError("invalid training profile snapshot")
        profile_dir = pathlib.Path(profile_pattern).parent
        for profile in raw_profiles(profile_dir) - state:
            if profile.parent != profile_dir or profile.suffix != ".profraw":
                raise PgsoError(f"refusing to remove unsafe profile path: {profile}")
            try:
                profile.unlink()
            except OSError as error:
                raise PgsoError(f"could not remove raw profile: {path_error(profile, error)}") from error

    trace_path = environment.get("FX_TRACE_LOG")
    if trace_path is not None:
        remove_file(pathlib.Path(trace_path), "scenario trace", missing_ok=True)


def _note_first_attempt(error: BaseException, first_failure: BaseException) -> None:
    """Notes on `error`, the retry's, that the first attempt failed too, with
    that attempt's own notes."""
    error.add_note(f"the first attempt also failed: {first_failure}")
    copy_notes(first_failure, error)


def _run_one_scenario(
    corpus: Corpus,
    scenario: Scenario,
    canonical: pathlib.Path,
    *,
    bun: pathlib.Path | str,
    runtime_home: pathlib.Path,
    log_dir: pathlib.Path,
    prepare: Callable[[Scenario, dict[str, str]], object],
    finish: Callable[[Scenario, CommandResult, object], int],
    command_runner: Callable[..., CommandResult],
    repeat_profile_runs: bool = False,
    retry_failed_tmux: bool = True,
    elapsed_out: list[float] | None = None,
) -> ScenarioResult:
    command_result: CommandResult | None = None
    elapsed_seconds = 0.0
    environment: dict[str, str] = {}
    state = prepare(scenario, environment)
    run_count = scenario.profile_runs if repeat_profile_runs else 1
    for run_index in range(run_count):
        attempts = 2 if (
            retry_failed_tmux and
            scenario.test_file is not None and
            scenario.requires_tmux and
            run_count == 1
        ) else 1
        first_failure: Exception | None = None
        for attempt_index in range(attempts):
            try:
                command_result = _execute_scenario(
                    corpus,
                    scenario,
                    canonical,
                    bun,
                    runtime_home,
                    log_dir,
                    environment,
                    command_runner,
                    run_index,
                    run_count,
                    attempt_index,
                )
                break
            except Exception as error:
                # An interrupt is not an Exception: it is never
                # retried. The first attempt's error, with its
                # notes such as a tmux cleanup that failed, is
                # shown when the retry starts, and kept on the
                # error of a retry or a reset that fails. A
                # failed reset runs no retry, so it prints no
                # retry line.
                if first_failure is not None:
                    _note_first_attempt(error, first_failure)
                if attempt_index + 1 >= attempts:
                    raise
                first_failure = error
                # A retry line that cannot be written, such as
                # to a closed stderr, keeps the first attempt's
                # error as a failed reset does.
                try:
                    _reset_failed_tmux_e2e_attempt(
                        runtime_home,
                        scenario,
                        environment,
                        state,
                    )
                    emit_progress(
                        f"retrying failed tmux E2E scenario after isolated state reset: {scenario.name}: {error_with_notes(error)}",
                        sink=sys.stderr,
                    )
                except Exception as retry_error:
                    _note_first_attempt(retry_error, error)
                    raise
        elapsed_seconds += command_result.elapsed_seconds
        if elapsed_out is not None:
            elapsed_out[0] = elapsed_seconds
    assert command_result is not None
    raw_profile_count = finish(scenario, command_result, state)
    return ScenarioResult(
        name=scenario.name,
        status="passed",
        elapsed_seconds=elapsed_seconds,
        raw_profiles=raw_profile_count,
    )


def _run_scenarios(
    corpus: Corpus,
    binary: pathlib.Path,
    scenarios: Sequence[Scenario],
    *,
    bun: pathlib.Path | str,
    runtime_home: pathlib.Path,
    log_dir: pathlib.Path,
    prepare: Callable[[Scenario, dict[str, str]], object],
    finish: Callable[[Scenario, CommandResult, object], int],
    failure_label: str,
    command_runner: Callable[..., CommandResult],
    repeat_profile_runs: bool = False,
    retry_failed_tmux: bool = True,
    workers: int = 1,
) -> CorpusResult:
    results: list[ScenarioResult] = []
    merged_raw_profiles = 0
    with _installed_training_binary(corpus, binary) as canonical:
        if workers > 1 and len(scenarios) > 1:
            completed_lock = threading.Lock()
            completed_by_name: dict[str, ScenarioResult] = {}

            def run_parallel_scenario(scenario: Scenario) -> ScenarioResult:
                elapsed_box = [0.0]
                try:
                    scenario_result = _run_one_scenario(
                        corpus,
                        scenario,
                        canonical,
                        bun=bun,
                        runtime_home=runtime_home,
                        log_dir=log_dir,
                        prepare=prepare,
                        finish=finish,
                        command_runner=command_runner,
                        repeat_profile_runs=repeat_profile_runs,
                        retry_failed_tmux=retry_failed_tmux,
                        elapsed_out=elapsed_box,
                    )
                except Exception as error:
                    failed = ScenarioResult(
                        name=scenario.name,
                        status="failed",
                        elapsed_seconds=elapsed_box[0],
                        raw_profiles=0,
                        error=error_with_notes(error),
                    )
                    corpus_error = CorpusRunError(
                        f"{failure_label} scenario failed: {scenario.name}: {error}",
                        _result((failed,), 0),
                    )
                    raise copy_notes(error, corpus_error) from error
                with completed_lock:
                    completed_by_name[scenario.name] = scenario_result
                return scenario_result

            try:
                parallel_results = run_build_steps(
                    tuple(
                        (lambda scenario=scenario: run_parallel_scenario(scenario))
                        for scenario in scenarios
                    ),
                    workers=min(workers, len(scenarios)),
                )
            except CorpusRunError as corpus_error:
                failed_result = corpus_error.result.results[-1]
                passed_siblings = [
                    completed_by_name[item.name]
                    for item in scenarios
                    if item.name in completed_by_name and item.name != failed_result.name
                ]
                partial_results = [*passed_siblings, failed_result]
                enriched = CorpusRunError(
                    str(corpus_error),
                    _result(
                        partial_results,
                        sum(item.raw_profiles for item in passed_siblings),
                    ),
                )
                raise copy_notes(corpus_error, enriched) from corpus_error.__cause__
            return _result(
                parallel_results,
                sum(item.raw_profiles for item in parallel_results),
            )

        for scenario in scenarios:
            elapsed_box = [0.0]
            try:
                scenario_result = _run_one_scenario(
                    corpus,
                    scenario,
                    canonical,
                    bun=bun,
                    runtime_home=runtime_home,
                    log_dir=log_dir,
                    prepare=prepare,
                    finish=finish,
                    command_runner=command_runner,
                    repeat_profile_runs=repeat_profile_runs,
                    retry_failed_tmux=retry_failed_tmux,
                    elapsed_out=elapsed_box,
                )
            except Exception as error:
                results.append(
                    ScenarioResult(
                        name=scenario.name,
                        status="failed",
                        elapsed_seconds=elapsed_box[0],
                        raw_profiles=0,
                        error=error_with_notes(error),
                    )
                )
                result = _result(results, merged_raw_profiles)
                corpus_error = CorpusRunError(
                    f"{failure_label} scenario failed: {scenario.name}: {error}",
                    result,
                )
                # The scenario error's notes, such as a tmux folder that could
                # not be removed, go with it: error_with_notes reads only this
                # error's own notes.
                raise copy_notes(error, corpus_error) from error

            merged_raw_profiles += scenario_result.raw_profiles
            results.append(scenario_result)
    return _result(results, merged_raw_profiles)


def run_corpus(
    corpus: Corpus,
    binary: pathlib.Path,
    profile_dir: pathlib.Path,
    merged_profile: pathlib.Path,
    *,
    toolchain: object,
    bun: pathlib.Path | str = "bun",
    command_runner: Callable[..., CommandResult] = run_checked,
    profile_merger: Callable[..., int] = merge_profile_batch,
    startup_scenarios: Sequence[str] = (),
    startup_profile_dir: pathlib.Path | None = None,
    startup_profile_keeper: Callable[..., None] = keep_startup_profile,
    workers: int = DEFAULT_TRAINING_WORKERS,
) -> CorpusResult:
    """Train on every scenario across bounded worker threads and merge all raw
    profiles once in manifest order into `merged_profile`.

    Each of `startup_scenarios` also keeps its own merged profile in
    `startup_profile_dir`, which the startup exemption reads.
    """
    if isinstance(workers, bool) or not isinstance(workers, int) or workers < 1:
        raise PgsoError("training corpus workers must be at least 1")
    missing = set(startup_scenarios) - {scenario.name for scenario in corpus.scenarios}
    if missing:
        raise PgsoError(f"startup scenarios are missing from the corpus: {sorted(missing)}")
    if startup_scenarios and startup_profile_dir is None:
        raise PgsoError("startup scenarios need a startup profile directory")
    make_folder(profile_dir, "raw profile folder")
    log_dir = profile_dir.parent.parent / "logs" / "corpus"
    make_folder(log_dir, "corpus log folder")
    runtime_home = profile_dir.parent / "home"
    make_folder(runtime_home, "corpus runtime home")

    generated_by_scenario: dict[str, tuple[pathlib.Path, ...]] = {}

    def prepare(scenario: Scenario, environment: dict[str, str]) -> object:
        scenario_profile_dir = profile_dir / scenario.name
        make_folder(scenario_profile_dir, "raw profile folder")
        environment["LLVM_PROFILE_FILE"] = str(
            scenario_profile_dir / f"{scenario.name}-%m-%p-%c.profraw"
        )
        return raw_profiles(scenario_profile_dir)

    def finish(
        scenario: Scenario,
        _command_result: CommandResult,
        state: object,
    ) -> int:
        before = state
        if not isinstance(before, set):
            raise PgsoError("invalid training profile snapshot")
        scenario_profile_dir = profile_dir / scenario.name
        generated = tuple(sorted(raw_profiles(scenario_profile_dir) - before))
        if not generated or any(missing_or_empty(profile, "raw profile") for profile in generated):
            raise PgsoError("produced no raw profile")
        generated_by_scenario[scenario.name] = generated
        return len(generated)

    scenario_run = _run_scenarios(
        corpus,
        binary,
        corpus.scenarios,
        bun=bun,
        runtime_home=runtime_home,
        log_dir=log_dir,
        prepare=prepare,
        finish=finish,
        failure_label="training corpus",
        command_runner=command_runner,
        repeat_profile_runs=True,
        workers=workers,
    )

    if not corpus.scenarios:
        return _result((), 0)

    ordered_profiles: list[pathlib.Path] = []
    for scenario in corpus.scenarios:
        generated = generated_by_scenario[scenario.name]
        if scenario.name in startup_scenarios:
            assert startup_profile_dir is not None
            startup_profile_keeper(
                toolchain,
                generated,
                startup_profile_dir / f"{scenario.name}.profdata",
                log_dir / f"{scenario.name}-startup-merge.json",
            )
        ordered_profiles.extend(generated)

    try:
        merged_count = profile_merger(
            toolchain,
            tuple(ordered_profiles),
            merged_profile,
            log_dir / "merge-corpus.json",
        )
    except Exception as error:
        merge_error = copy_notes(error, PgsoError(f"profile merge failed: {error}"))
        corpus_error = CorpusRunError(
            f"training corpus {merge_error}",
            _result(scenario_run.results, 0),
        )
        raise copy_notes(merge_error, corpus_error) from error

    return _result(scenario_run.results, merged_count)


def _run_behavior_scenarios(
    corpus: Corpus,
    binary: pathlib.Path,
    scenarios: Sequence[Scenario],
    output_dir: pathlib.Path,
    *,
    bun: pathlib.Path | str,
    command_runner: Callable[..., CommandResult],
    retry_failed_tmux: bool,
) -> CorpusResult:
    log_dir = output_dir / "logs"
    make_folder(log_dir, "behavior corpus log folder")
    trace_dir = output_dir / "traces"
    make_folder(trace_dir, "behavior trace folder")
    runtime_home = output_dir / "home"
    make_folder(runtime_home, "behavior corpus runtime home")
    def prepare(scenario: Scenario, environment: dict[str, str]) -> object:
        trace_path = trace_dir / f"{scenario.name}.log"
        remove_file(trace_path, "scenario trace", missing_ok=True)
        environment["FX_TRACE_LOG"] = str(trace_path)
        return None

    def finish(
        _scenario: Scenario,
        _command_result: CommandResult,
        _state: object,
    ) -> int:
        return 0

    return _run_scenarios(
        corpus,
        binary,
        scenarios,
        bun=bun,
        runtime_home=runtime_home,
        log_dir=log_dir,
        prepare=prepare,
        finish=finish,
        failure_label="behavior corpus",
        command_runner=command_runner,
        retry_failed_tmux=retry_failed_tmux,
    )


def _caused_by(error: BaseException, kind: type[BaseException]) -> bool:
    """Whether `error`, or an error it was raised from or while handling, is
    a `kind`. A corpus error wraps the scenario's error, which can wrap the
    OSError or the cancel under it."""
    seen: set[int] = set()
    current: BaseException | None = error
    while current is not None and id(current) not in seen:
        if isinstance(current, kind):
            return True
        seen.add(id(current))
        current = current.__cause__ or current.__context__
    return False


def _cancelled(scenario: Scenario, error: BaseException, started: float) -> ControlCheck:
    return ControlCheck(scenario.name, "cancelled", "control check cancelled", time.monotonic() - started, str(error))


def _not_run(scenario: Scenario, reason: BaseException | str, started: float) -> ControlCheck:
    error = reason if isinstance(reason, str) else error_with_notes(reason)
    return ControlCheck(
        scenario.name,
        "not_run",
        f"control check could not run: {reason if isinstance(reason, str) else reason}",
        time.monotonic() - started,
        error,
    )


def _check_on_control(
    corpus: Corpus,
    scenario: Scenario,
    control_binary: pathlib.Path,
    output_dir: pathlib.Path,
    *,
    bun: pathlib.Path | str,
    command_runner: Callable[..., CommandResult],
) -> ControlCheck:
    """Runs `scenario` once on `control_binary`, with the scenario's own time
    limit and no retry, its logs and trace in `output_dir`. Only a run of the
    scenario that ends in its own failure, a CommandFailed, counts as a
    failure on the control; any other error, such as a control that cannot
    start or a fault in the runner, is `not_run`, and a cancel is
    `cancelled`."""
    started = time.monotonic()
    try:
        runnable = checked_is_file(control_binary) and os.access(control_binary, os.X_OK)
    except OSError as error:
        return _not_run(scenario, error, started)
    if not runnable:
        return _not_run(scenario, f"{display(str(control_binary))} is not an executable file", started)
    try:
        _run_behavior_scenarios(
            corpus,
            control_binary,
            (scenario,),
            output_dir,
            bun=bun,
            command_runner=command_runner,
            retry_failed_tmux=False,
        )
    except (PgsoError, PipelineCancelled, OSError) as control_error:
        # _run_scenarios wraps ordinary scenario errors in a CorpusRunError
        # raised from them, while PipelineCancelled propagates directly.
        if isinstance(control_error, PipelineCancelled) or _caused_by(control_error, PipelineCancelled):
            return _cancelled(scenario, control_error, started)
        scenario_error = control_error.__cause__ if isinstance(control_error, CorpusRunError) else control_error
        if isinstance(scenario_error, CommandFailed):
            return ControlCheck(scenario.name, "failed", CONTROL_FAILED, time.monotonic() - started, error_with_notes(control_error))
        return _not_run(scenario, control_error, started)
    return ControlCheck(scenario.name, "passed", CONTROL_PASSED, time.monotonic() - started)


def run_behavior_corpus(
    corpus: Corpus,
    binary: pathlib.Path,
    output_dir: pathlib.Path,
    *,
    bun: pathlib.Path | str = "bun",
    command_runner: Callable[..., CommandResult] = run_checked,
    control_binary: pathlib.Path | None = None,
) -> CorpusResult:
    """Runs the candidate scenarios on `binary`. With a `control_binary`, a
    scenario that fails, after its retry, runs once more on the control
    (`_check_on_control`), and the error that fails the run carries what
    that run found as `control_check` and a note. The candidate's error is
    raised either way: the control run never turns a failure into a pass,
    and never replaces the error. A cancelled run starts no control run."""
    try:
        return _run_behavior_scenarios(
            corpus,
            binary,
            corpus.candidate_scenarios,
            output_dir,
            bun=bun,
            command_runner=command_runner,
            retry_failed_tmux=True,
        )
    except CorpusRunError as error:
        failed = next((item.name for item in error.result.results if item.status == "failed"), None)
        scenario = next((item for item in corpus.candidate_scenarios if item.name == failed), None)
        if control_binary is None or scenario is None or _caused_by(error, PipelineCancelled):
            raise
        started = time.monotonic()
        try:
            check = _check_on_control(
                corpus,
                scenario,
                control_binary,
                output_dir / "control-check",
                bun=bun,
                command_runner=command_runner,
            )
        except (Exception, PipelineCancelled) as unexpected:
            # The control run only explains the failure, so an error of its
            # own, such as a bug in its setup or a cancel before its run,
            # must not replace the candidate's error and the shard's failure
            # records with it.
            if isinstance(unexpected, PipelineCancelled) or _caused_by(unexpected, PipelineCancelled):
                check = _cancelled(scenario, unexpected, started)
            else:
                check = _not_run(scenario, unexpected, started)
        error.control_check = check
        error.add_note(f"{check.scenario} on the ReleaseSafe control: {check.verdict}")
        raise


def _list_line(*fields: str) -> str:
    """One line of `--list`: the fields joined by tabs, each made safe with
    `display_line`. CI prints this list in its log, and a manifest field,
    such as an exclusion's reason, is text that any change can set: a line
    break or a "##[" in it must not start a workflow command, and a tab in it
    must not start a column of its own. GitHub Actions also reads a line that
    starts with "::", after leading white space, as a command, and a field
    such as an E2E file name can start the line with it: its first ":" is
    written as \\x3a, as display() writes a byte it escapes."""
    line = "\t".join(display_line(field) for field in fields)
    command = line.lstrip()
    if command.startswith("::"):
        start = len(line) - len(command)
        line = f"{line[:start]}\\x3a{line[start + 1:]}"
    return line


def _scenario_owner(scenario: Scenario) -> str:
    if scenario.test_file is not None:
        return scenario.test_file
    if scenario.workload_file is not None:
        return f"workload:{scenario.workload_file}"
    return "direct"


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect the fx PGSO corpus")
    parser.add_argument(
        "--manifest",
        required=True,
        type=pathlib.Path,
    )
    parser.add_argument("--list", action="store_true")
    arguments = parser.parse_args(argv)
    if not arguments.list:
        parser.error("only --list is supported by this module")
    try:
        # A manifest that is missing or wrong is an error that names
        # outside text, such as its path, not a traceback.
        corpus = load_corpus(arguments.manifest)
        lines = [_list_line("training", scenario.name, _scenario_owner(scenario)) for scenario in corpus.scenarios]
        lines += [_list_line("verification", scenario.name, _scenario_owner(scenario)) for scenario in corpus.verification_scenarios]
        lines += [_list_line("pr-ci-only", scenario.name, _scenario_owner(scenario)) for scenario in corpus.pr_ci_only_scenarios]
        lines.append("intentional exclusions:")
        lines += [_list_line(test_file, reason) for test_file, reason in corpus.intentional_exclusions]
        show_result("".join(f"{line}\n" for line in lines))
    except (PgsoError, PipelineCancelled, OSError) as error:
        # An OSError that no step turned into a PgsoError, such as a path a
        # caller gave in a folder fx cannot search, ends the run the same
        # way: one escaped entry, not a traceback.
        show(sys.stderr, f"PGSO corpus failed: {entry_text(error_with_notes(error))}\n")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
