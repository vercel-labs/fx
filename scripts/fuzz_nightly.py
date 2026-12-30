"""Nightly and PR fuzzing driver for `.github/workflows/nightly.yml` and `pr.yml`.

`matrix` prints the job matrix from `tests/fuzz/targets.json`: the targets in
groups of at most `MAX_MATRIX_JOBS`, one for each parallel fuzz group job in
`.github/workflows/nightly.yml`.

`run` builds one target's instrumented test binary with a single iteration,
then fuzzes it in rounds of `zig build fuzz --fuzz=<iterations>` until its
time budget is spent. Zig keeps the fuzzer's corpus in `.zig-cache/f/`
between rounds, so each round continues where the last one stopped. The
build has its own timeout, so a round that outlives its timeout is a hang
rather than a slow build or an exhausted budget. A build that outlives its
timeout after its test started is a hang too: the test replays the target's
saved inputs first. When a round fails, `run` recovers the failing input,
confirms it by replaying it as a saved input of the target, and writes it to
the output folder with the log and `result.json`.

`report` opens the target's GitHub issue, or comments on it when one is
already open.

`check` runs one Debug fuzz search (`zig build fuzz --fuzz=<iterations>`,
without `-Doptimize=`) and verifies the registered `Fuzz test:` and a
non-zero `Coverage:` line, used by `pr.yml`'s `fuzz-debug-search` job.

Two Zig 0.17 behaviors shape this script. `zig build --fuzz` exits 0 even
when it finds a failure, so a round is judged by its `error: test` line. The
input it copies to `.zig-cache/f/crash` can be empty, so the inputs are also
read from the fuzzer's `in<N>` files.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import math
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Sequence

from scripts import child_process, zig_verbose
from scripts.zig_imports import display, show_error

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
REGISTRY_PATH = pathlib.PurePosixPath("tests/fuzz/targets.json")
CORPUS_PATH = pathlib.PurePosixPath("tests/fuzz/corpus")

# Zig 0.17 `std.Build.abi.fuzz.MmapInputHeader`, little-endian: pc_digest
# (u64), instance_id (u32), test_i (u32), len (u32). The input follows it.
INPUT_HEADER = struct.Struct("<QIII")
# Zig 0.17 `std.Build.abi.fuzz.SeenPcsHeader`, at the start of each coverage
# file in the cache's `v` folder: n_runs, unique_runs, and pcs_len, each a
# usize, little-endian on the 64-bit hosts that fuzz. The test process adds
# one to n_runs for each run of the fuzz test (`lib/fuzzer.zig` `Fuzzer.run`).
COVERAGE_HEADER = struct.Struct("<QQQ")
INPUT_FILE_NAME = re.compile(r"in[0-9a-f]+")
# The command `zig build --verbose` prints for the test binary it runs.
TEST_START_COMMAND = re.compile(r"^.* --seed=0x[0-9a-f]+ --listen=-$")

# GitHub refuses a matrix of more than 256 jobs and then runs none of them
# (https://docs.github.com/en/actions/reference/limits), so `matrix` splits
# the targets into groups of at most this many, and each group is a matrix of
# its own in .github/workflows/nightly.yml.
MAX_MATRIX_JOBS = 256

DEFAULT_BUDGET_SECONDS = 20 * 60
DEFAULT_CHECK_ITERATIONS = 1000
# Compiling the instrumented test binary has taken up to about seven minutes
# on a hosted runner, so it gets its own limit instead of a round's.
DEFAULT_BUILD_TIMEOUT_SECONDS = 15 * 60
DEFAULT_ROUND_TIMEOUT_SECONDS = 10 * 60
DEFAULT_REPLAY_TIMEOUT_SECONDS = 10 * 60
# How long one `gh` call may take, so a network that does not answer fails the
# report instead of the job's own time limit.
GH_SECONDS = 2 * 60

STATUS_OK = "ok"
STATUS_FAILURE = "failure"
STATUS_HANG = "hang"
STATUS_BUILD_ERROR = "build-error"
STATUS_MISSING_TEST = "missing-test"
STATUS_ZERO_COVERAGE = "zero-coverage"

COVERAGE_LINE = re.compile(r"^Coverage:\s+(?:\d+/\d+\s+->\s+)?(?P<covered>\d+)/(?P<total>\d+)\b")
# The lines of the report `zig build fuzz --fuzz=N` prints at its end: its
# header, then one entry for each fuzz test it heard from.
REPORT_HEADER = "======= FUZZING REPORT ======="
REPORT_ENTRY = 'Fuzz test: "'
# Zig 0.17.1 `fuzzWorkerRun` (`lib/compiler/Maker/Fuzz.zig`) returns void, so
# `zig build fuzz --fuzz=N` still exits 0 after `Maker.printErrorMessages` or
# `std.log.err`. When `saveCrash` (`lib/compiler/Maker/Step/Run.zig`) cannot
# copy the crashing input, it prints `error: test process unexpectedly ...` or
# `error: failed to open/read/create/write file '...'` instead of
# `error: test '...'`.
ZERO_EXIT_FAILURE_PREFIXES = (
    "error: test process ",
    "error: failed to open file '",
    "error: failed to read file '",
    "error: failed to create file '",
    "error: failed to write file '",
)
# `Maker/Fuzz.zig` logs `error: step <name>: failed to ...` via `std.log.err`
# when a worker cannot rebuild or rerun a step in fuzz mode.
ZERO_EXIT_BUILD_ERROR_PREFIXES = (
    "error: step ",
)


class FuzzNightlyError(Exception):
    pass


@dataclasses.dataclass(frozen=True)
class Target:
    name: str
    module: str
    test: str
    iterations: int


@dataclasses.dataclass(frozen=True)
class Outcome:
    """What one `zig build` invocation printed. `returncode` is None when the
    invocation ran past its timeout and was killed."""

    output: str
    returncode: int | None


Runner = Callable[[Sequence[str], pathlib.Path, float], Outcome]


def load_targets(root: pathlib.Path = REPO_ROOT) -> list[Target]:
    data = json.loads((root / REGISTRY_PATH).read_text())
    targets = [
        Target(
            name=entry["name"],
            module=entry["module"],
            test=entry["test"],
            iterations=int(entry["iterations"]),
        )
        for entry in data["targets"]
    ]
    names = [target.name for target in targets]
    if len(set(names)) != len(names):
        raise FuzzNightlyError(f"{REGISTRY_PATH} lists a target twice")
    for target in targets:
        if target.iterations <= 0:
            raise FuzzNightlyError(f"{target.name}: iterations must be positive")
    return targets


def find_target(targets: Sequence[Target], name: str) -> Target:
    for target in targets:
        if target.name == name:
            return target
    raise FuzzNightlyError(f"unknown fuzz target {name!r}; see {REGISTRY_PATH}")


def matrix_names(targets: Sequence[Target], only: str = "") -> list[str]:
    if only:
        return [find_target(targets, only).name]
    return [target.name for target in targets]


def matrix_groups(names: Sequence[str], limit: int = MAX_MATRIX_JOBS) -> list[list[str]]:
    """`names` in order, cut into the fewest groups of at most `limit` names,
    whose sizes differ by at most one."""
    count = math.ceil(len(names) / limit)
    groups: list[list[str]] = []
    start = 0
    for index in range(count):
        end = start + len(names) // count + (1 if index < len(names) % count else 0)
        groups.append(list(names[start:end]))
        start = end
    return groups


def matrix_output(names: Sequence[str]) -> str:
    """The `matrix` GitHub output line for nightly.yml: one entry for each group
    of `matrix_groups`, with its number and its names as a JSON list in a
    string, which the fuzz group jobs read back with fromJSON."""
    include = [{"group": number, "targets": json.dumps(group)} for number, group in enumerate(matrix_groups(names), 1)]
    return f"matrix={json.dumps({'include': include})}"


def fuzz_command(
    name: str,
    iterations: int | None,
    *,
    optimize: str | None = "ReleaseSafe",
    extra_input: pathlib.Path | None = None,
    verbose: bool = False,
) -> list[str]:
    """`zig build fuzz` for one target. Without iterations it only replays the
    target's saved inputs, and `extra_input`, a file anywhere, as one more
    (build.zig `withFuzzExtraInput`). `verbose` prints each command before it
    runs, so the output shows whether the test started (`_test_started`)."""
    command = ["zig", "build", "fuzz"]
    if optimize is not None:
        command.append(f"-Doptimize={optimize}")
    command.append(f"-Dfuzz-target={name}")
    if extra_input is not None:
        command.append(f"-Dfuzz-extra-input={extra_input}")
    if iterations is not None:
        command.append(f"--fuzz={iterations}")
    if verbose:
        command.append("--verbose")
    return command


def run_process(command: Sequence[str], cwd: pathlib.Path, timeout: float) -> Outcome:
    """Runs `command` in its own process group, so a timeout, Ctrl-C, or
    SIGTERM also stops the fuzzer processes the build runner started."""
    # The commands that `_test_started` reads come without color.
    env = zig_verbose.without_color(os.environ)
    try:
        done = child_process.run(
            list(command), timeout_s=timeout, cwd=cwd, stderr=subprocess.STDOUT, text=True, errors="replace", env=env
        )
    except subprocess.TimeoutExpired as late:
        return Outcome(late.output or "", None)
    except OSError as error:
        # A tool that cannot start, such as one whose interpreter is missing,
        # fails the run with the reason, not a traceback.
        raise FuzzNightlyError(f"cannot run {command[0]}: {error.strerror or error}") from None
    return Outcome(done.stdout, done.returncode)


def classify(outcome: Outcome, test: str, *, ran: bool) -> str:
    """How one `zig build fuzz` run of `test` ended. Zig 0.17's fuzz worker can
    exit 0 after printing a crash or worker error, so known `error:` prefixes
    are rejected even on exit 0. Otherwise it is a clean run only when the test
    ran, which `ran` says
    (`fuzz_run` reads it from the coverage files' run counts), and its report
    names the test or has no entry at all; else it is missing-test.

    A test that skips in fuzz mode, such as with `error.SkipZigTest`, runs
    nothing, but its report still names it. A report with no entry at all
    comes from Zig 0.17's build runner (`lib/compiler/Maker/Step/Run.zig`,
    `FuzzTestRunner.listen`), which stops reading the test process once its
    stderr ends, so the message that names the test can be left unread when
    the process exits right after it sends it, as a one-iteration run can."""
    if outcome.returncode is None:
        return STATUS_HANG
    lines = outcome.output.splitlines()
    if any(line.startswith("error: test '") for line in lines):
        return STATUS_FAILURE
    if outcome.returncode != 0:
        return STATUS_BUILD_ERROR
    if any(line.startswith(ZERO_EXIT_FAILURE_PREFIXES) for line in lines):
        return STATUS_FAILURE
    if any(line.startswith(ZERO_EXIT_BUILD_ERROR_PREFIXES) for line in lines):
        return STATUS_BUILD_ERROR
    if not ran:
        return STATUS_MISSING_TEST
    entries = [line for line in lines if line.startswith(REPORT_ENTRY)]
    if any(test in line for line in entries):
        return STATUS_OK
    if not entries and REPORT_HEADER in lines:
        return STATUS_OK
    return STATUS_MISSING_TEST


def _local_cache(root: pathlib.Path) -> pathlib.Path:
    """The local cache of `zig build` run in `root`: ZIG_LOCAL_CACHE_DIR,
    read from `root` when it is relative, as the build reads it, or else
    `root/.zig-cache`. Set but empty, it names `root` itself, as for the
    build, which uses it whenever it is set."""
    folder = os.environ.get("ZIG_LOCAL_CACHE_DIR")
    return root / folder if folder is not None else root / ".zig-cache"


def run_counts(cache: pathlib.Path) -> dict[str, int]:
    """The run count of each coverage file in `cache`'s `v` folder, by name."""
    counts: dict[str, int] = {}
    folder = cache / "v"
    if not folder.is_dir():
        return counts
    for path in folder.iterdir():
        if not path.is_file():
            continue
        with path.open("rb") as file:
            header = file.read(COVERAGE_HEADER.size)
        if len(header) == COVERAGE_HEADER.size:
            counts[path.name] = COVERAGE_HEADER.unpack(header)[0]
    return counts


def fuzz_run(
    target: Target,
    root: pathlib.Path,
    iterations: int,
    timeout: float,
    runner: Runner,
    *,
    optimize: str | None = "ReleaseSafe",
    verbose: bool = False,
) -> tuple[str, Outcome]:
    """Runs `zig build fuzz` on `target` and classifies how it ended. The
    test ran when a coverage file's run count grew while it ran: the test
    process writes that count, and the build runner can lose its report."""
    cache = _local_cache(root)
    before = run_counts(cache)
    outcome = runner(fuzz_command(target.name, iterations, optimize=optimize, verbose=verbose), root, timeout)
    ran = any(count > before.get(name, 0) for name, count in run_counts(cache).items())
    return classify(outcome, target.test, ran=ran), outcome


def has_nonzero_coverage(output: str) -> bool:
    for line in output.splitlines():
        match = COVERAGE_LINE.match(line)
        if match and int(match.group("covered")) > 0 and int(match.group("total")) > 0:
            return True
    return False


def check_debug_fuzz(
    target: Target,
    root: pathlib.Path,
    *,
    iterations: int = DEFAULT_CHECK_ITERATIONS,
    timeout: float = DEFAULT_BUILD_TIMEOUT_SECONDS,
    runner: Runner = run_process,
) -> tuple[str, Outcome]:
    if iterations <= 0:
        raise FuzzNightlyError("iterations must be positive")
    # The check compiles its Debug binary in this run, so a run that ran out
    # of time before its test started could not build it, as in the nightly
    # build (`_test_started`).
    status, outcome = fuzz_run(target, root, iterations, timeout, runner, optimize=None, verbose=True)
    if status == STATUS_HANG and not _test_started(outcome.output):
        status = STATUS_BUILD_ERROR
    if status == STATUS_OK and not has_nonzero_coverage(outcome.output):
        status = STATUS_ZERO_COVERAGE
    return status, outcome


def clear_fuzzer_inputs(cache: pathlib.Path) -> None:
    """Removes inputs left by earlier runs, keeping the fuzzer's corpus."""
    inputs = cache / "f"
    if not inputs.is_dir():
        return
    for path in inputs.iterdir():
        if path.is_file() and (path.name == "crash" or INPUT_FILE_NAME.fullmatch(path.name)):
            path.unlink()


def recover_inputs(cache: pathlib.Path) -> list[bytes]:
    """Every input the fuzzer was running when it stopped, without duplicates,
    starting with the one the build runner saved when it is not empty."""
    inputs_dir = cache / "f"
    found: list[bytes] = []
    crash = inputs_dir / "crash"
    if crash.is_file() and crash.stat().st_size > 0:
        found.append(crash.read_bytes())
    if inputs_dir.is_dir():
        for path in sorted(inputs_dir.iterdir()):
            if not path.is_file() or not INPUT_FILE_NAME.fullmatch(path.name):
                continue
            data = path.read_bytes()
            if len(data) < INPUT_HEADER.size:
                continue
            length = INPUT_HEADER.unpack_from(data)[3]
            payload = data[INPUT_HEADER.size : INPUT_HEADER.size + length]
            if len(payload) == length:
                found.append(payload)
    unique: list[bytes] = []
    for data in found:
        if data not in unique:
            unique.append(data)
    return unique


def _test_started(output: str) -> bool:
    """Whether the `zig build --verbose` run that printed `output` was running
    its test binary when it ended. The build prints each command before it
    runs it, and only the test binary's carries the test runner's seed: the
    compiler's commands end in `--listen=-` too (Zig 0.17
    `lib/compiler/Maker/Step/Run.zig`, the `zig_test` arguments). With
    `--fuzz`, the build runs the plain test binary first and only then
    compiles the instrumented one (`lib/compiler/Maker/Fuzz.zig`), so only
    the last command it printed says what was running."""
    commands = zig_verbose.commands(output)
    return bool(commands) and TEST_START_COMMAND.match(commands[-1]) is not None


def input_digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:12]


def confirm_reproducer(
    target: Target,
    root: pathlib.Path,
    candidates: Sequence[bytes],
    timeout: float,
    runner: Runner,
) -> bytes | None:
    """Replays each candidate as a saved input of the target and returns the
    first one that fails or hangs. Returns None when the target's replay
    already fails without a candidate, since no candidate can then be blamed."""
    if not candidates:
        return None
    if runner(fuzz_command(target.name, None), root, timeout).returncode != 0:
        return None
    # Each candidate waits in a folder outside the source tree, and the build
    # replays it from there. A candidate that a stopped run left in
    # tests/fuzz/corpus/ would be replayed by every later build and by
    # `zig build test`.
    with tempfile.TemporaryDirectory(prefix="fx-fuzz-candidate-") as folder:
        for data in candidates:
            path = pathlib.Path(folder) / f"{target.name}-{input_digest(data)}"
            path.write_bytes(data)
            outcome = runner(fuzz_command(target.name, None, extra_input=path), root, timeout)
            path.unlink()
            if outcome.returncode != 0:
                return data
    return None


def fuzz_target(
    target: Target,
    root: pathlib.Path,
    out_dir: pathlib.Path,
    *,
    budget: float = DEFAULT_BUDGET_SECONDS,
    build_timeout: float = DEFAULT_BUILD_TIMEOUT_SECONDS,
    round_timeout: float = DEFAULT_ROUND_TIMEOUT_SECONDS,
    replay_timeout: float = DEFAULT_REPLAY_TIMEOUT_SECONDS,
    runner: Runner = run_process,
    clock: Callable[[], float] = time.monotonic,
) -> dict:
    """Builds `target`, then fuzzes it until the budget is spent or a round
    does not end cleanly, then writes `fuzz.log`, `result.json`, and any
    confirmed reproducer to `out_dir`. Returns the result."""
    out_dir.mkdir(parents=True, exist_ok=True)
    cache = _local_cache(root)
    clear_fuzzer_inputs(cache)
    deadline = clock() + budget
    log: list[str] = []
    rounds = 0
    # One iteration compiles the binary that every round reuses, and its test
    # first replays the target's saved inputs and its own seeds. A build that
    # runs out of time before its test starts has not started fuzzing, so it
    # is not a hang. One that runs out of time after hung on one of those
    # inputs.
    status, outcome = fuzz_run(target, root, 1, build_timeout, runner, verbose=True)
    if status == STATUS_HANG and not _test_started(outcome.output):
        status = STATUS_BUILD_ERROR
    log.append(f"=== build: {status} ===\n{outcome.output}")
    print(f"{target.name}: build: {status}", flush=True)
    # Each round's seconds show next to its status, so a round that nears the
    # round limit shows in the log before it reaches it.
    round_started = clock()
    while status == STATUS_OK:
        status, outcome = fuzz_run(target, root, target.iterations, round_timeout, runner)
        rounds += 1
        now = clock()
        line = f"round {rounds}: {status} ({now - round_started:.1f} s)"
        round_started = now
        log.append(f"=== {line} ===\n{outcome.output}")
        print(f"{target.name}: {line}", flush=True)
        if now >= deadline:
            break
    (out_dir / "fuzz.log").write_text("\n".join(log))

    result: dict = {
        "target": target.name,
        "test": target.test,
        "status": status,
        "rounds": rounds,
        "round_timeout_seconds": round_timeout,
        "reproducer": None,
    }
    # The build's one iteration of fuzzing records its input like a round
    # does, so a failure in the build is confirmed too. One that came from a
    # saved input fails the confirm's first replay, before any candidate, so
    # the confirm stops there, or at once when the fuzzer recorded nothing. A
    # hang in the build comes from an input the test already holds, and that
    # first replay would hang the same way, so only a round's hang is
    # confirmed.
    if status == STATUS_FAILURE or (status == STATUS_HANG and rounds > 0):
        reproducer = confirm_reproducer(
            target, root, recover_inputs(cache), replay_timeout, runner
        )
        if reproducer is not None:
            name = f"{target.name}-{input_digest(reproducer)}"
            (out_dir / name).write_bytes(reproducer)
            result["reproducer"] = name
    (out_dir / "result.json").write_text(json.dumps(result, indent=2) + "\n")
    return result


def issue_title(name: str) -> str:
    return f"Nightly fuzz failure: {name}"


def issue_body(result: dict, run_url: str, commit: str) -> str:
    name = result["target"]
    status = result["status"]
    # A hang with no round is the build's: its test hung on an input it
    # already holds as it replayed them.
    replay_hang = status == STATUS_HANG and result["rounds"] == 0
    what = {
        STATUS_FAILURE: f"found an input that fails `{result['test']}`",
        STATUS_HANG: (
            f"found an input that hangs `{result['test']}`: a round ran past "
            f"{int(result.get('round_timeout_seconds', 0))} seconds"
        ),
        STATUS_BUILD_ERROR: "could not build or start the fuzz target",
        STATUS_MISSING_TEST: (
            f"ran no fuzz test named `{result['test']}`, so the entry in "
            f"`{REGISTRY_PATH}` no longer matches a test"
        ),
        STATUS_ZERO_COVERAGE: (
            f"ran `{result['test']}` with no coverage, so the fuzzer had "
            "nothing to guide its search"
        ),
    }.get(status, "failed before it started fuzzing")
    if replay_hang:
        what = (
            f"found that a saved input hangs `{result['test']}`: the build's replay "
            "of the saved inputs ran past its time limit"
        )
    lines = [
        f"Nightly fuzzing of `{name}` {what}.",
        "",
        f"- Run: {run_url}",
        f"- Commit: `{commit}`",
        f"- Rounds: {result['rounds']}",
    ]
    if result.get("unreadable"):
        lines.append("- Result: `result.json` in the artifact could not be read, so the run is reported as one that did not start.")
    reproducer = result.get("reproducer")
    if replay_hang:
        lines += [
            f"- Saved input: Zig names no input while it replays them, so it is one of the files in "
            f"`{CORPUS_PATH}/{name}/` or one of the test's own seeds. "
            f"`zig build fuzz -Dfuzz-target={name}` replays them, and `fuzz.log` in the artifact has the output.",
        ]
    elif reproducer:
        lines += [
            f"- Reproducer: `{reproducer}` in the `fuzz-{name}` artifact",
            "",
            "To reproduce:",
            "",
            f"1. Download the `fuzz-{name}` artifact from the run.",
            f"2. Copy `{reproducer}` into `{CORPUS_PATH}/{name}/`.",
            f"3. Run `zig build fuzz -Dfuzz-target={name}`. It builds in Debug, which adds allocation stack traces to leak reports.",
            "4. Fix the bug and keep the file in the fix PR, so `zig build test` replays it on every PR.",
        ]
    elif status in (STATUS_FAILURE, STATUS_HANG):
        lines += [
            "- Reproducer: none of the recovered inputs reproduced it on replay. `fuzz.log` in the artifact has the failure.",
        ]
    elif status == "setup" and not result.get("unreadable"):
        # The run stopped before it wrote result.json; fuzz.log may or may not
        # be there, but the workflow run's log has the output either way.
        lines += ["", "The run wrote no `result.json`; the workflow run's log has the output."]
    else:
        lines += ["", "`fuzz.log` in the artifact has the output."]
    return "\n".join(lines) + "\n"


def read_result(out_dir: pathlib.Path, target: str) -> dict:
    """The run's `result.json`, or, when the run wrote none or one that
    `issue_body` cannot read, the result of a run that did not start."""
    not_started = {"target": target, "test": "", "status": "setup", "rounds": 0, "reproducer": None}
    path = out_dir / "result.json"
    if not path.is_file():
        return not_started
    try:
        result = json.loads(path.read_bytes())
    except (OSError, ValueError):
        # A file that cannot be read, or not JSON, such as a file cut short
        # or bytes that are not UTF-8.
        result = None
    if not _is_result(result):
        return {**not_started, "unreadable": True}
    return result


def _is_result(value: object) -> bool:
    """Whether `value` holds each field `issue_body` reads, with the type
    `fuzz_target` writes."""
    if not isinstance(value, dict):
        return False
    rounds = value.get("rounds")
    timeout = value.get("round_timeout_seconds", 0)
    reproducer = value.get("reproducer")
    return (
        all(isinstance(value.get(field), str) for field in ("target", "test", "status"))
        # JSON's true and false load as bool, which isinstance counts as int.
        and isinstance(rounds, int)
        and not isinstance(rounds, bool)
        # JSON can hold NaN and Infinity, which int() refuses.
        and isinstance(timeout, (int, float))
        and not isinstance(timeout, bool)
        and math.isfinite(timeout)
        and (reproducer is None or isinstance(reproducer, str))
    )


GhRunner = Callable[[Sequence[str], str | None], str]


def run_gh(args: Sequence[str], stdin: str | None) -> str:
    try:
        completed = child_process.run(
            ["gh", *args], timeout_s=GH_SECONDS, input=stdin, text=True, check=True
        )
    except subprocess.TimeoutExpired:
        raise FuzzNightlyError(f"gh {args[0]} did not finish in {GH_SECONDS} s") from None
    except OSError as error:
        raise FuzzNightlyError(f"cannot run gh {args[0]}: {error.strerror or error}") from None
    except subprocess.CalledProcessError as error:
        # main prints it through show_error, which makes gh's words safe.
        reason = (error.stderr or "").strip()
        raise FuzzNightlyError(f"gh {args[0]} failed with status {error.returncode}" + (f": {reason}" if reason else "")) from None
    return completed.stdout


def report(
    result: dict,
    *,
    repo: str,
    run_url: str,
    commit: str,
    gh: GhRunner = run_gh,
) -> str:
    """Comments on the target's open issue, or opens one. Returns the action.
    A run that passed has nothing to report, so it touches no issue."""
    if result["status"] == STATUS_OK:
        return "nothing to report: the run passed"
    title = issue_title(result["target"])
    body = issue_body(result, run_url, commit)
    listed = gh(
        [
            "issue", "list", "--repo", repo, "--state", "open",
            "--search", f'"{title}" in:title', "--json", "number,title", "--limit", "100",
        ],
        None,
    )
    for issue in json.loads(listed or "[]"):
        if issue["title"] == title:
            gh(["issue", "comment", str(issue["number"]), "--repo", repo, "--body-file", "-"], body)
            return f"commented on #{issue['number']}"
    gh(["issue", "create", "--repo", repo, "--title", title, "--body-file", "-"], body)
    return "opened an issue"


def _run_debug_check(
    target_name: str,
    iterations: int,
) -> int:
    target = find_target(load_targets(), target_name)
    status, outcome = check_debug_fuzz(
        target, REPO_ROOT, iterations=iterations, runner=run_process
    )
    if outcome.output:
        sys.stdout.write(outcome.output)
        if not outcome.output.endswith("\n"):
            sys.stdout.write("\n")
    if status != STATUS_OK:
        # The target's name comes from tests/fuzz/targets.json.
        print(f"error: Debug fuzz check failed ({display(status)}) for {display(target.name)}", file=sys.stderr)
        return 1
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="python3 -m scripts.fuzz_nightly")
    commands = parser.add_subparsers(dest="command", required=True)

    matrix = commands.add_parser("matrix", help="print the job matrix as a GitHub output line")
    matrix.add_argument("--only", default="", help="limit the matrix to one target")

    run = commands.add_parser("run", help="fuzz one target")
    run.add_argument("--target", required=True)
    run.add_argument("--out", required=True, type=pathlib.Path)
    run.add_argument("--budget-seconds", type=child_process.time_limit_option, default=DEFAULT_BUDGET_SECONDS)
    run.add_argument("--round-timeout-seconds", type=child_process.time_limit_option, default=DEFAULT_ROUND_TIMEOUT_SECONDS)

    report_parser = commands.add_parser("report", help="open or update the target's issue")
    report_parser.add_argument("--target", required=True)
    report_parser.add_argument("--out", required=True, type=pathlib.Path)
    report_parser.add_argument("--repo", required=True)
    report_parser.add_argument("--run-url", required=True)
    report_parser.add_argument("--commit", required=True)

    check = commands.add_parser("check", help="run one Debug fuzz search and verify output and coverage")
    check.add_argument("--target", required=True)
    check.add_argument("--iterations", type=int, default=DEFAULT_CHECK_ITERATIONS)

    args = parser.parse_args(argv)
    try:
        if args.command == "matrix":
            print(matrix_output(matrix_names(load_targets(), args.only)))
            return 0
        if args.command == "check":
            return _run_debug_check(args.target, args.iterations)
        if args.command == "run":
            target = find_target(load_targets(), args.target)
            result = fuzz_target(
                target,
                REPO_ROOT,
                args.out,
                budget=args.budget_seconds,
                round_timeout=args.round_timeout_seconds,
            )
            return 0 if result["status"] == STATUS_OK else 1
        result = read_result(args.out, args.target)
        print(report(result, repo=args.repo, run_url=args.run_url, commit=args.commit))
        return 0
    except FuzzNightlyError as error:
        show_error("error", error)
        return 2


if __name__ == "__main__":
    sys.exit(main())
