"""Host-native parallel PGSO qualification runner (`python3 -m scripts.pgso.parallel`)."""

from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import fcntl
import hashlib
import json
import os
import pathlib
import secrets
import shutil
import string
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from collections.abc import Callable, Iterator, Mapping, Sequence

from scripts import child_process
from scripts.clean_git import clean_git_environment, git_command
from scripts.pgso import (
    behavior_parts,
    distributed,
    linux,
    parallel_measure,
    parallel_native,
    platforms,
    runner,
)
from scripts.pgso.model import (
    PgsoError,
    checked_is_dir,
    checked_is_file,
    copy_file,
    make_folder,
    path_error,
    present,
    read_sha256,
    remove_file,
    resolve_executable,
    resolved,
    write_text,
    write_text_replacing,
)
from scripts.pgso.runner import (
    PipelineCancelled,
    await_future,
    cancellation_guard,
    emit_progress,
    entry_text,
    error_with_notes,
    run_checked,
    show,
    show_result,
    wait_futures,
)
from scripts.pgso.toolchain import Toolchain
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SUPPORTED_TARGETS = ("aarch64-macos", "x86_64-linux")
MIN_WORKERS = 1
MAX_WORKERS = 32
FIXED_UPDATE_CHANNEL = "stable"
FIXED_SAMPLES = 50
DEFAULT_BUILD_WORKERS = 2

CLONE_TIMEOUT_S = 600
BUN_INSTALL_TIMEOUT_S = 600
SEED_TIMEOUT_S = 3600
CANDIDATE_TIMEOUT_S = 5400
SHARD_TIMEOUT_S = 7200
MEASURE_TIMEOUT_S = 7200
AGGREGATE_TIMEOUT_S = 1800
NATIVE_COMMAND_TIMEOUT_S = 3600
UNIT_SHARD_TIMEOUT_S = 120 * 60  # Same job limit as pgso-linux-x86_64.yml.


def worker_count_option(value: str) -> int:
    if value in ("True", "False"):
        raise argparse.ArgumentTypeError(f"workers must be an integer between {MIN_WORKERS} and {MAX_WORKERS}")
    try:
        parsed = int(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError(
            f"workers must be an integer between {MIN_WORKERS} and {MAX_WORKERS}: {value!r}"
        ) from error
    if not MIN_WORKERS <= parsed <= MAX_WORKERS:
        raise argparse.ArgumentTypeError(
            f"workers must be between {MIN_WORKERS} and {MAX_WORKERS}, got {parsed}"
        )
    return parsed


def build_workers_from_env(environ: Mapping[str, str] | None = None) -> int:
    source = os.environ if environ is None else environ
    raw = source.get(runner.BUILD_WORKERS_ENV)
    if raw is None or raw == "":
        return DEFAULT_BUILD_WORKERS
    return runner.parse_build_workers(raw)


def resolve_release_build(environ: Mapping[str, str] | None = None) -> tuple[bool, str | None]:
    """Only `PGSO_RELEASE_BUILD=1` from a trusted release launcher authorizes
    relaying `FX_GOOGLE_OAUTH_CLIENT_SECRET` to the `seed` and `candidate` build
    steps (never to tests or dry runs). Fails closed if requested without it."""
    source = os.environ if environ is None else environ
    raw_flag = source.get("PGSO_RELEASE_BUILD")
    if raw_flag is None or raw_flag in ("", "0"):
        return False, None
    if raw_flag != "1":
        raise PgsoError(f"PGSO_RELEASE_BUILD must be '0' or '1', got {raw_flag!r}")
    secret = source.get("FX_GOOGLE_OAUTH_CLIENT_SECRET")
    if secret is None or not secret.strip():
        raise PgsoError("PGSO_RELEASE_BUILD=1 requires non-empty FX_GOOGLE_OAUTH_CLIENT_SECRET")
    return True, secret


class PeakTracker:
    """Thread-safe tracker for actual peak concurrent worker execution."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._active = 0
        self.peak = 0

    @contextlib.contextmanager
    def track(self) -> Iterator[None]:
        with self._lock:
            self._active += 1
            self.peak = max(self.peak, self._active)
        try:
            yield
        finally:
            with self._lock:
                self._active -= 1


def _write_json(path: pathlib.Path, payload: Mapping[str, object], what: str) -> None:
    write_text_replacing(path, json.dumps(payload, indent=2, sort_keys=True) + "\n", what)


def scrubbed_base_environment(
    llvm_bin: pathlib.Path,
    *,
    environ: Mapping[str, str] | None = None,
) -> dict[str, str]:
    source = os.environ if environ is None else environ
    env = {name: source[name] for name in runner.INHERITED_ENVIRONMENT_KEYS if name in source}
    env["FX_SOUND"] = "0"
    env["FX_E2E_BUILD_CHANNEL"] = FIXED_UPDATE_CHANNEL
    env["CI"] = "true"
    env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
    env["FX_PGSO_LLVM_BIN"] = str(llvm_bin)
    env["FX_PGSO_TEST_LLVM_BIN"] = str(llvm_bin)
    return env


def create_worker_temp_dir(target: str) -> pathlib.Path:
    # These paths also appear in terminal fixtures and Unix socket names.
    root = pathlib.Path("/tmp")
    width = 2
    try:
        if target == "aarch64-macos":
            setting = os.environ.get("PGSO_WORKER_TMP")
            if setting is None:
                return pathlib.Path(tempfile.mkdtemp(prefix="pgso-ci-run-", dir=root))
            root = pathlib.Path(setting)
            if not root.is_absolute() or len(os.fsencode(root)) > 8 or resolved(root, "worker temp root") != root:
                raise PgsoError("PGSO_WORKER_TMP must be an absolute canonical path of at most 8 bytes")
            info = root.stat()
            if not checked_is_dir(root) or info.st_uid != os.geteuid() or info.st_mode & 0o777 != 0o700:
                raise PgsoError("PGSO_WORKER_TMP must be a private directory owned by the runner (mode 0700)")
            width = 3
        for _ in range(128):
            name = "".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(width))
            path = root / name
            try:
                os.mkdir(path, mode=0o700)
            except FileExistsError:
                continue
            return path
    except OSError as error:
        raise PgsoError(f"could not create worker temp directory: {path_error(root, error)}") from error
    raise PgsoError(f"no free short worker temp directory under {root}")


def _remove_worker_temp_dir(path: pathlib.Path) -> None:
    try:
        if present(path):
            shutil.rmtree(path)
    except OSError as error:
        raise PgsoError(f"could not remove worker temp directory: {path_error(path, error)}") from error


def _run_cleanups(
    actions: Sequence[Callable[[], None]],
    primary_error: BaseException | None,
) -> None:
    first_error: PgsoError | None = None
    for action in actions:
        try:
            action()
        except PgsoError as cleanup_error:
            if primary_error is not None:
                primary_error.add_note(f"cleanup also failed: {cleanup_error}")
            elif first_error is None:
                first_error = cleanup_error
            else:
                first_error.add_note(f"cleanup also failed: {cleanup_error}")
    if first_error is not None:
        raise first_error


def _git_head_and_clean(repo_root: pathlib.Path, logs_dir: pathlib.Path) -> str:
    git_env = clean_git_environment()
    head_result = run_checked(
        git_command(repo_root, "rev-parse", "HEAD"),
        cwd=repo_root,
        env=git_env,
        timeout_s=60,
        log_path=logs_dir / "source-sha.json",
        require_empty_stderr=True,
    )
    source_sha = head_result.stdout.strip()
    if len(source_sha) != 40:
        raise PgsoError(f"invalid source SHA: {source_sha!r}")
    shallow_result = run_checked(
        git_command(repo_root, "rev-parse", "--is-shallow-repository"),
        cwd=repo_root,
        env=git_env,
        timeout_s=60,
        log_path=logs_dir / "source-shallow.json",
        require_empty_stderr=True,
    )
    if shallow_result.stdout.strip() != "false":
        raise PgsoError("parallel PGSO requires a full non-shallow checkout for build numbers")
    status_result = run_checked(
        git_command(repo_root, "status", "--porcelain", "--untracked-files=no"),
        cwd=repo_root,
        env=git_env,
        timeout_s=60,
        log_path=logs_dir / "source-status.json",
        require_empty_stderr=True,
    )
    if status_result.stdout:
        raise PgsoError("parallel PGSO requires a checkout with no tracked source changes")
    return source_sha


def _run_to_log(
    argv: Sequence[str],
    *,
    cwd: pathlib.Path,
    env: Mapping[str, str],
    log_path: pathlib.Path,
    timeout_s: float,
    umask: int = -1,
) -> int:
    make_folder(log_path.parent, "log directory")
    try:
        with log_path.open("ab") as stream:
            stream.write(f"$ {' '.join(argv)}\n".encode())
            stream.flush()
            result = child_process.run(
                tuple(argv),
                cwd=str(cwd),
                env=dict(env),
                timeout_s=timeout_s,
                umask=umask,
                stdout=stream,
                stderr=subprocess.STDOUT,
            )
            return result.returncode
    except subprocess.TimeoutExpired as error:
        raise PgsoError(f"worker timed out after {timeout_s:g}s (see {log_path})") from error
    except OSError as error:
        raise PgsoError(f"could not run worker or write its log: {path_error(log_path, error)}") from error


@contextlib.contextmanager
def _isolated_stage_env(
    *,
    env_dir: pathlib.Path,
    env_root: pathlib.Path,
    target: str,
    base_env: Mapping[str, str],
    extra_env: Mapping[str, str] | None = None,
) -> Iterator[dict[str, str]]:
    parallel_native.remove_owned_dir(env_dir, env_root)
    make_folder(env_dir, "stage isolated env directory")
    home = env_dir / "home"
    make_folder(home, "stage home")
    os.chmod(home, 0o700)
    write_text(home / ".tmux.conf", "set-option -g history-limit 100000\n", "worker tmux settings")
    tmp_dir: pathlib.Path | None = None
    primary_error: BaseException | None = None
    try:
        tmp_dir = create_worker_temp_dir(target)
        env = {
            **base_env,
            "HOME": str(home),
            "CFFIXED_USER_HOME": str(home),
            "TMPDIR": str(tmp_dir) + "/",
            "TEMP": str(tmp_dir),
            "TMP": str(tmp_dir),
            "RUNNER_TEMP": str(tmp_dir),
            "ZIG_LOCAL_CACHE_DIR": str(env_dir / "zig-local"),
            "ZIG_GLOBAL_CACHE_DIR": str(env_dir / "zig-global"),
        }
        if extra_env:
            env.update(extra_env)
        yield env
    except BaseException as error:
        primary_error = error
        raise
    finally:
        actions: list[Callable[[], None]] = []
        if tmp_dir is not None:
            actions.append(lambda path=tmp_dir: _remove_worker_temp_dir(path))
        actions.append(lambda: parallel_native.remove_owned_dir(env_dir, env_root))
        _run_cleanups(actions, primary_error)


def _fetch_worker_checkout(
    *,
    repo_root: pathlib.Path,
    src: pathlib.Path,
    source_sha: str,
    worker_name: str,
    env: Mapping[str, str],
    prepare_log: pathlib.Path,
) -> None:
    """Create a full-history checkout of `source_sha` in `src`.

    Uses `git init` + `git fetch` with `uploadpack.allowAnySHA1InWant=true`
    instead of `git clone` so this works identically from main repositories,
    git worktrees, and `hosts.py`'s branchless detached `HEAD` checkouts while
    retaining full first-parent history for `build.zig` build numbers.
    """
    make_folder(src, "worker checkout directory")
    git_env = clean_git_environment(env, GIT_ALLOW_PROTOCOL="file")
    source_uri = resolved(repo_root, "source repository").as_uri()
    steps = (
        ("init", git_command(src, "init", "-q", "--template=")),
        (
            "fetch",
            git_command(
                src,
                "-c",
                "protocol.file.allow=always",
                "fetch",
                "--no-tags",
                "--no-recurse-submodules",
                "--upload-pack=git -c uploadpack.allowAnySHA1InWant=true upload-pack",
                source_uri,
                source_sha,
            ),
        ),
        ("checkout", git_command(src, "checkout", "--detach", "--quiet", source_sha)),
    )
    for label, cmd in steps:
        rc = _run_to_log(cmd, cwd=src, env=git_env, log_path=prepare_log, timeout_s=CLONE_TIMEOUT_S)
        if rc != 0:
            raise PgsoError(f"worker {worker_name} git {label} failed (see {prepare_log})")

    for label, args, expected in (
        ("HEAD", ("rev-parse", "HEAD"), source_sha),
        ("shallow", ("rev-parse", "--is-shallow-repository"), "false"),
        ("status", ("status", "--porcelain", "--untracked-files=no"), ""),
    ):
        res = child_process.run(
            git_command(src, *args),
            cwd=str(src),
            env=git_env,
            timeout_s=60,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if res.returncode != 0 or res.stdout.strip() != expected:
            raise PgsoError(
                f"worker {worker_name} checkout {label} verification failed: "
                f"expected {expected!r}, got {res.stdout.strip()!r}"
            )


def _create_test_keychain(private_home: pathlib.Path) -> pathlib.Path:
    folder = private_home / "Library" / "Keychains"
    make_folder(folder, "test Keychain folder", exist_ok=False)
    make_folder(private_home / "Library" / "Preferences", "test preferences folder", exist_ok=False)
    env = {
        "PATH": "/usr/bin:/bin",
        "SHELL": "/bin/bash",
        "HOME": str(private_home),
        "CFFIXED_USER_HOME": str(private_home),
    }
    login = folder / "login.keychain-db"
    for args in (
        ("create-keychain", "-p", "", str(login)),
        ("set-keychain-settings", str(login)),
        ("list-keychains", "-d", "user", "-s", str(login)),
        ("default-keychain", "-d", "user", "-s", str(login)),
        ("default-keychain", "-d", "user"),
    ):
        result = child_process.run(("/usr/bin/security", *args), env=env, timeout_s=20, text=True)
        if result.returncode:
            raise PgsoError(f"test Keychain setup failed: {args[0]}")
    if result.stdout.strip().strip('"') != str(login) or not checked_is_file(login):
        raise PgsoError("could not verify the private test Keychain")
    return folder


@contextlib.contextmanager
def _worker_keychain(home: pathlib.Path, install_e2e: bool) -> Iterator[None]:
    keychains = home / "Library" / "Keychains"
    flag = os.environ.get("PGSO_TEST_KEYCHAIN", "0")
    if flag not in ("0", "1"):
        raise PgsoError("PGSO_TEST_KEYCHAIN must be '0' or '1'")
    if not install_e2e or flag == "0":
        make_folder(keychains, "worker Keychain folder")
        yield
        return
    make_folder(keychains.parent, "worker library")
    with tempfile.TemporaryDirectory(dir=home.parent, prefix="test-home-") as private:
        folder = _create_test_keychain(pathlib.Path(private))
        try:
            keychains.symlink_to(folder, target_is_directory=True)
        except OSError as error:
            raise PgsoError(f"could not link test Keychain: {path_error(keychains, error)}") from error
        try:
            yield
        finally:
            remove_file(keychains, "worker Keychain link")


@contextlib.contextmanager
def prepared_isolated_worker(
    *,
    workers_root: pathlib.Path,
    worker_name: str,
    repo_root: pathlib.Path,
    source_sha: str,
    target: str,
    base_env: Mapping[str, str],
    bun: pathlib.Path | None,
    install_e2e: bool,
) -> Iterator[tuple[pathlib.Path, dict[str, str]]]:
    worker_dir = workers_root / worker_name
    parallel_native.remove_owned_dir(worker_dir, workers_root)
    make_folder(worker_dir, "worker directory")
    os.chmod(worker_dir, 0o700)

    src = worker_dir / "src"
    home = worker_dir / "home"
    zig_local = worker_dir / "zig-local"
    zig_global = worker_dir / "zig-global"
    make_folder(home, "worker home")
    os.chmod(home, 0o700)
    make_folder(zig_local, "worker zig local cache")
    make_folder(zig_global, "worker zig global cache")
    write_text(home / ".tmux.conf", "set-option -g history-limit 100000\n", "worker tmux settings")

    prepare_log = worker_dir / "prepare.log"
    tmp_dir: pathlib.Path | None = None
    prepare_ok = False
    primary_error: BaseException | None = None
    try:
        tmp_dir = create_worker_temp_dir(target)
        env = dict(base_env)
        env.update(
            {
                "HOME": str(home),
                "CFFIXED_USER_HOME": str(home),
                "TMPDIR": str(tmp_dir) + "/",
                "TEMP": str(tmp_dir),
                "TMP": str(tmp_dir),
                "RUNNER_TEMP": str(tmp_dir),
                "ZIG_LOCAL_CACHE_DIR": str(zig_local),
                "ZIG_GLOBAL_CACHE_DIR": str(zig_global),
                "GITHUB_WORKSPACE": str(src),
                "GITHUB_OUTPUT": str(worker_dir / "output"),
                "GITHUB_STEP_SUMMARY": str(worker_dir / "summary"),
            }
        )
        _fetch_worker_checkout(
            repo_root=repo_root,
            src=src,
            source_sha=source_sha,
            worker_name=worker_name,
            env=env,
            prepare_log=prepare_log,
        )

        if install_e2e:
            if bun is None:
                raise PgsoError("Bun executable is required for E2E worker setup")
            install_rc = _run_to_log(
                (str(bun), "install", "--frozen-lockfile"),
                cwd=src / "tests" / "e2e",
                env=env,
                log_path=prepare_log,
                timeout_s=BUN_INSTALL_TIMEOUT_S,
            )
            if install_rc != 0:
                raise PgsoError(f"worker {worker_name} bun install failed (see {prepare_log})")

        prepare_ok = True
        if target == "aarch64-macos":
            with _worker_keychain(home, install_e2e):
                yield src, env
        else:
            yield src, env
    except BaseException as error:
        primary_error = error
        raise
    finally:
        actions: list[Callable[[], None]] = []
        if tmp_dir is not None:
            actions.append(lambda path=tmp_dir: _remove_worker_temp_dir(path))
        # Preserve prepare.log when worker setup fails so the error path stays
        # readable, while still removing the large checkout and cache trees.
        keep_prepare_log = False
        if not prepare_ok:
            try:
                keep_prepare_log = present(prepare_log)
            except OSError:
                keep_prepare_log = False
        if keep_prepare_log:
            for subdir in (src, home, zig_local, zig_global):
                actions.append(lambda path=subdir: parallel_native.remove_owned_dir(path, workers_root))
        else:
            actions.append(lambda: parallel_native.remove_owned_dir(worker_dir, workers_root))
        _run_cleanups(actions, primary_error)


def _make_worker_runner(
    *,
    workers_root: pathlib.Path,
    repo_root: pathlib.Path,
    source_sha: str,
    target: str,
    base_env: Mapping[str, str],
    bun: pathlib.Path | None,
) -> Callable[..., int]:
    def runner(
        *,
        worker_name: str,
        commands: Sequence[Sequence[str] | parallel_native.UnitTestCommand],
        log_path: pathlib.Path,
        install_e2e: bool,
    ) -> int:
        with prepared_isolated_worker(
            workers_root=workers_root,
            worker_name=worker_name,
            repo_root=repo_root,
            source_sha=source_sha,
            target=target,
            base_env=base_env,
            bun=bun if install_e2e else None,
            install_e2e=install_e2e,
        ) as (worker_src, worker_env):
            rc = 0
            for command in commands:
                if isinstance(command, parallel_native.UnitTestCommand):
                    # The private shard tests exact 0644 and 0755 file modes.
                    argv = command.argv
                    umask = 0o022
                    timeout_s = UNIT_SHARD_TIMEOUT_S
                else:
                    argv = command
                    umask = 0o027 if install_e2e else -1
                    timeout_s = SHARD_TIMEOUT_S if install_e2e else NATIVE_COMMAND_TIMEOUT_S
                rc = _run_to_log(
                    argv,
                    cwd=worker_src,
                    env=worker_env,
                    log_path=log_path,
                    umask=umask,
                    timeout_s=timeout_s,
                )
                if rc != 0:
                    return rc
            return rc

    return runner


class CheckpointStore:
    """Validated checkpoint records under `<output-dir>/checkpoints/`."""

    def __init__(self, root: pathlib.Path) -> None:
        self.root = root
        make_folder(self.root, "checkpoints folder")

    def load_if_valid(self, name: str, *, expected: Mapping[str, object]) -> dict[str, object] | None:
        path = self.root / f"{name}.json"
        if not present(path):
            return None
        try:
            payload = parallel_native.read_json_mapping(path, f"checkpoint {name}")
        except PgsoError:
            return None
        if payload.get("schema_version") != 1 or payload.get("status") != "passed":
            return None
        if any(payload.get(key) != value for key, value in expected.items()):
            return None
        return payload

    def save(self, name: str, payload: Mapping[str, object]) -> pathlib.Path:
        record = {"schema_version": 1, "status": "passed", **payload}
        path = self.root / f"{name}.json"
        _write_json(path, record, f"checkpoint {name}")
        return path


def build_plans(
    *,
    target: str,
    workers: int | None,
    source_sha: str,
    corpus_path: pathlib.Path,
    weights_path: pathlib.Path,
) -> dict[str, object]:
    if target not in distributed.SHARD_COUNTS:
        raise PgsoError(f"unsupported target: {target}")
    weights = distributed.load_shard_weights(weights_path)
    corpus = distributed.load_corpus(corpus_path, repo_root=REPO_ROOT)
    weighted_scenarios = (*corpus.candidate_scenarios, *corpus.pr_ci_only_scenarios)
    distributed.require_exact_weights(
        weights.scenarios,
        [scenario.name for scenario in weighted_scenarios],
        "scenario",
        weights_path,
    )
    measurement_names = distributed.measurement_names()
    distributed.require_exact_weights(weights.measurements, measurement_names, "measurement", weights_path)

    # Schedule only candidate_scenarios, matching distributed.py aggregate, while
    # keeping pr_ci_only_scenarios in shard-weights.json validation above.
    behavior_scenarios = corpus.candidate_scenarios
    defaults = distributed.SHARD_COUNTS[target]
    training_shards = min(workers, len(corpus.scenarios)) if workers is not None else defaults["training"]
    behavior_shards = (
        min(workers, len(behavior_scenarios))
        if workers is not None
        else min(defaults["behavior"], len(behavior_scenarios))
    )

    training_plan = distributed.matrix_payload(
        distributed.plan_shards(
            [(s.name, weights.scenarios[s.name]) for s in corpus.scenarios],
            maximum_shards=training_shards,
            prefix="training",
        )
    )["include"]
    behavior_names = {s.name for s in behavior_scenarios}
    split = {
        name: count
        for name, count in behavior_parts.split_counts(REPO_ROOT, corpus).items()
        if name in behavior_names
    }
    if behavior_shards < len(split) or (behavior_shards == len(split) and len(split) < len(behavior_scenarios)):
        split = {}
    # Keep each split file in its own logical row. Its part jobs share the
    # same pool as whole rows and are never standalone scenario evidence.
    remaining = [(s.name, weights.scenarios[s.name]) for s in behavior_scenarios if s.name not in split]
    whole = (
        distributed.plan_shards(remaining, maximum_shards=behavior_shards - len(split), prefix="behavior")
        if remaining
        else ()
    )
    behavior_plan = [
        {"scenarios": name, "parts": count} for name, count in sorted(split.items())
    ] + [{"scenarios": ",".join(shard.names)} for shard in whole]
    for index, row in enumerate(behavior_plan, 1):
        row["id"] = f"behavior-{index:02d}"
    measure_plan = distributed.measure_matrix_payload(
        distributed.plan_shards(
            [(name, weights.measurements[name]) for name in measurement_names],
            maximum_shards=defaults["measure"],
            prefix="measure",
        )
    )["include"]

    effective_workers = workers if workers is not None else max(defaults["training"], defaults["behavior"])
    return {
        "schema_version": 1,
        "source_sha": source_sha,
        "target": target,
        "update_channel": FIXED_UPDATE_CHANNEL,
        "workers": effective_workers,
        "training": training_plan,
        "behavior": behavior_plan,
        "measure": measure_plan,
    }


def _require_identity(
    identity: object,
    label: str,
    *,
    source_sha: str,
    target: str,
) -> None:
    if not isinstance(identity, Mapping):
        raise PgsoError(f"{label} missing identity")
    if (
        identity.get("source_sha") != source_sha
        or identity.get("target") != target
        or identity.get("update_channel") != FIXED_UPDATE_CHANNEL
    ):
        raise PgsoError(f"{label} identity mismatch")


def _verify_shard_manifest(
    output_dir: pathlib.Path,
    *,
    phase: str,
    shard_id: str,
    assigned_scenarios: Sequence[str],
    source_sha: str,
    target: str,
    expected_artifact_sha256: str,
) -> dict[str, object]:
    label = f"{phase} shard {shard_id}"
    manifest = parallel_native.read_json_mapping(output_dir / "manifest.json", f"{label} manifest")
    if manifest.get("status") != "passed":
        raise PgsoError(f"{label} did not pass")
    if manifest.get("phase") != phase or manifest.get("shard_id") != shard_id:
        raise PgsoError(f"{label} header mismatch")
    if manifest.get("assigned_scenarios") != list(assigned_scenarios):
        raise PgsoError(f"{label} assigned_scenarios mismatch")
    if manifest.get("artifact_sha256") != expected_artifact_sha256:
        raise PgsoError(f"{label} artifact_sha256 mismatch")
    _require_identity(manifest.get("identity"), label, source_sha=source_sha, target=target)
    if phase == "training":
        profile = output_dir / "profile.profdata"
        if manifest.get("profile_sha256") != read_sha256(profile, f"{shard_id} profile"):
            raise PgsoError(f"training shard {shard_id} profile_sha256 mismatch")
    return manifest


def _verify_seed_output(seed_dir: pathlib.Path, *, source_sha: str, target: str) -> tuple[str, str]:
    manifest = parallel_native.read_json_mapping(seed_dir / "manifest.json", "seed manifest")
    if manifest.get("status") != "passed" or manifest.get("stage") != "build-complete":
        raise PgsoError("seed manifest is not a passed build-complete artifact")
    evidence = manifest.get("evidence")
    if not isinstance(evidence, Mapping):
        raise PgsoError("seed manifest is missing evidence")
    _require_identity(evidence.get("identity"), "seed manifest", source_sha=source_sha, target=target)
    instrumented = evidence.get("instrumented")
    control = evidence.get("control")
    if not isinstance(instrumented, Mapping) or not isinstance(control, Mapping):
        raise PgsoError("seed manifest missing binary evidence")
    inst_sha = read_sha256(seed_dir / "instrumented" / "fx", "seed instrumented binary")
    ctrl_sha = read_sha256(seed_dir / "control" / "bin" / "fx", "seed control binary")
    if instrumented.get("sha256") != inst_sha:
        raise PgsoError("seed instrumented binary SHA-256 mismatch")
    if control.get("sha256") != ctrl_sha:
        raise PgsoError("seed control binary SHA-256 mismatch")
    if target == "x86_64-linux":
        linux.read_control_link(seed_dir / "logs")
    return inst_sha, ctrl_sha


def _verify_candidate_output(candidate_dir: pathlib.Path, *, source_sha: str, target: str) -> str:
    manifest = parallel_native.read_json_mapping(candidate_dir / "manifest.json", "candidate manifest")
    if manifest.get("status") != "passed" or manifest.get("stage") != "candidate-complete":
        raise PgsoError("candidate manifest is not a passed candidate-complete artifact")
    evidence = manifest.get("evidence")
    if not isinstance(evidence, Mapping):
        raise PgsoError("candidate manifest is missing evidence")
    _require_identity(evidence.get("identity"), "candidate manifest", source_sha=source_sha, target=target)
    artifacts = evidence.get("artifacts")
    if not isinstance(artifacts, Mapping) or not isinstance(artifacts.get("candidate"), Mapping):
        raise PgsoError("candidate manifest missing candidate artifact")
    cand_sha = read_sha256(candidate_dir / "candidate" / "fx", "candidate binary")
    if artifacts["candidate"].get("sha256") != cand_sha:
        raise PgsoError("candidate binary SHA-256 mismatch")
    return cand_sha


def _verify_measure_output(
    measure_dir: pathlib.Path,
    *,
    row: Mapping[str, object],
    source_sha: str,
    target: str,
    candidate_sha256: str,
) -> None:
    for kind in ("startup", "heavy", "interactive"):
        raw = str(row.get(kind, ""))
        if not raw:
            continue
        for item in raw.split(","):
            label = f"measure {kind} {item}"
            manifest = parallel_native.read_json_mapping(
                measure_dir / kind / item / "manifest.json",
                f"{label} manifest",
            )
            if manifest.get("status") != "passed" or manifest.get("phase") != kind:
                raise PgsoError(f"{label} did not pass")
            if manifest.get("artifact_sha256") != candidate_sha256:
                raise PgsoError(f"{label} candidate hash mismatch")
            _require_identity(manifest.get("identity"), label, source_sha=source_sha, target=target)


def _stage_candidate_inputs(
    *,
    staging_root: pathlib.Path,
    training_dir: pathlib.Path,
    training_plan: Sequence[Mapping[str, object]],
) -> pathlib.Path:
    make_folder(staging_root, "staging root")
    staging = staging_root / f"candidate-inputs-{uuid.uuid4().hex[:12]}"
    make_folder(staging, "candidate inputs staging")
    for row in training_plan:
        shard_id = str(row["id"])
        src = training_dir / shard_id
        dst = staging / shard_id
        make_folder(dst, f"staged shard {shard_id}")
        for filename in ("profile.profdata", "manifest.json"):
            copy_file(src / filename, dst / filename, f"{shard_id} {filename}", f"staged {shard_id} {filename}")
        startup_src = src / "profiles" / "startup"
        if checked_is_dir(startup_src):
            startup_dst = dst / "profiles" / "startup"
            make_folder(startup_dst, "staged startup profiles")
            for profile in startup_src.iterdir():
                copy_file(profile, startup_dst / profile.name, "startup profile", "staged startup profile")
    return staging


def _collect_measurement_proofs(
    *,
    measure_dir: pathlib.Path,
    proof_dir: pathlib.Path,
    measure_plan: Sequence[Mapping[str, object]],
    root: pathlib.Path,
) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
    parallel_native.remove_owned_dir(proof_dir, root)
    startup_proof = proof_dir / "startup"
    heavy_proof = proof_dir / "heavy"
    interactive_proof = proof_dir / "interactive"
    make_folder(startup_proof, "startup proof directory")
    make_folder(heavy_proof, "heavy proof directory")
    make_folder(interactive_proof, "interactive proof directory")
    for row in measure_plan:
        shard_id = str(row["id"])
        for kind, dst_root in (("startup", startup_proof), ("heavy", heavy_proof), ("interactive", interactive_proof)):
            parent = measure_dir / shard_id / kind
            if not checked_is_dir(parent):
                continue
            for entry in sorted(parent.iterdir()):
                manifest = entry / "manifest.json"
                if checked_is_file(manifest):
                    dst = dst_root / shard_id / entry.name
                    make_folder(dst, f"proof directory {shard_id}/{entry.name}")
                    copy_file(manifest, dst / "manifest.json", "measurement manifest", "proof manifest")
    return startup_proof, heavy_proof, interactive_proof


def _ensure_output_root(output_dir: pathlib.Path, *, retry: bool) -> pathlib.Path:
    output_dir = resolved(output_dir, "output directory")
    if retry:
        return output_dir
    try:
        if present(output_dir):
            if not checked_is_dir(output_dir):
                raise PgsoError(f"PGSO output is not a directory: {output_dir}")
            if any(output_dir.iterdir()):
                raise PgsoError(f"PGSO output directory is not empty (pass --retry to resume): {output_dir}")
    except OSError as error:
        raise PgsoError(
            f"could not read PGSO output directory: {display(str(output_dir))}: {error.strerror or error}"
        ) from error
    make_folder(output_dir, "output directory")
    return output_dir


@contextlib.contextmanager
def locked_output(path: pathlib.Path, *, retry: bool, kind: str) -> Iterator[pathlib.Path]:
    root = _ensure_output_root(path, retry=retry)
    marker = root / ".pgso-run"
    if retry and (resolved(marker, "run marker") != marker or not checked_is_file(marker)):
        raise PgsoError(f"not a parallel {kind} directory: {root}")
    try:
        marker_file = marker.open("r" if retry else "x", encoding="ascii")
    except OSError as error:
        raise PgsoError(f"could not open run marker: {path_error(marker, error)}") from error
    with marker_file as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise PgsoError(f"parallel PGSO already running in {root}") from error
        if retry:
            if lock.read(64) != kind:
                raise PgsoError(f"not a parallel {kind} directory: {root}")
        else:
            lock.write(kind)
            lock.flush()
        yield root


def _set_stage(output_dir: pathlib.Path, name: str) -> None:
    emit_progress(f"stage: {name}")
    write_text_replacing(output_dir / "stage", f"{name}\n", "stage marker")


def _record_failure(output_dir: pathlib.Path, stage: str, error: BaseException) -> None:
    failed_dir = output_dir / "failed"
    make_folder(failed_dir, "failed markers directory")
    _write_json(
        failed_dir / "run.json",
        {"schema_version": 1, "status": "failed", "stage": stage, "error": error_with_notes(error)},
        "failure record",
    )


def _run_step_command(
    *,
    argv: Sequence[str],
    cwd: pathlib.Path,
    env: Mapping[str, str],
    log_path: pathlib.Path,
    timeout_s: float,
    step_name: str,
) -> None:
    rc = _run_to_log(argv, cwd=cwd, env=env, log_path=log_path, timeout_s=timeout_s)
    if rc != 0:
        raise PgsoError(f"{step_name} failed with exit code {rc} (see {log_path})")


def _run_seed(
    *,
    output_dir: pathlib.Path,
    logs_dir: pathlib.Path,
    checkpoints: CheckpointStore,
    source_sha: str,
    target: str,
    llvm_bin: pathlib.Path,
    hyperfine: pathlib.Path,
    bun: pathlib.Path,
    zig: str,
    base_env: Mapping[str, str],
    release_env: Mapping[str, str],
    release_build: bool,
    retry: bool,
    python_exe: str,
) -> tuple[str, str, float]:
    seed_dir = output_dir / "seed"
    t0 = time.monotonic()
    ckpt = (
        None
        if release_build
        else checkpoints.load_if_valid(
            "seed",
            expected={
                "source_sha": source_sha,
                "target": target,
                "update_channel": FIXED_UPDATE_CHANNEL,
                "release_build": False,
            },
        )
    )
    if ckpt is not None:
        try:
            inst_sha, ctrl_sha = _verify_seed_output(seed_dir, source_sha=source_sha, target=target)
            emit_progress("reusing verified seed checkpoint")
            return inst_sha, ctrl_sha, round(time.monotonic() - t0, 3)
        except PgsoError as error:
            emit_progress(f"rebuilding incomplete seed: {entry_text(str(error))}")

    if retry:
        parallel_native.remove_owned_dir(seed_dir, output_dir)
    with _isolated_stage_env(
        env_dir=output_dir / "seed-env",
        env_root=output_dir,
        target=target,
        base_env=base_env,
        extra_env=release_env,
    ) as seed_env:
        _run_step_command(
            argv=(
                python_exe,
                "-m",
                "scripts.pgso",
                "build",
                "--target",
                target,
                "--update-channel",
                FIXED_UPDATE_CHANNEL,
                "--llvm-bin",
                str(llvm_bin),
                "--hyperfine",
                str(hyperfine),
                "--bun",
                str(bun),
                "--zig",
                zig,
                "--output-dir",
                str(seed_dir),
            ),
            cwd=REPO_ROOT,
            env=seed_env,
            log_path=logs_dir / "seed.log",
            timeout_s=SEED_TIMEOUT_S,
            step_name="seed",
        )
    inst_sha, ctrl_sha = _verify_seed_output(seed_dir, source_sha=source_sha, target=target)
    checkpoints.save(
        "seed",
        {
            "source_sha": source_sha,
            "target": target,
            "update_channel": FIXED_UPDATE_CHANNEL,
            "release_build": release_build,
            "instrumented_sha256": inst_sha,
            "control_sha256": ctrl_sha,
        },
    )
    return inst_sha, ctrl_sha, round(time.monotonic() - t0, 3)


def _run_parallel_shards(
    *,
    phase: str,
    plan: Sequence[Mapping[str, object]],
    phase_dir: pathlib.Path,
    output_dir: pathlib.Path,
    logs_dir: pathlib.Path,
    checkpoints: CheckpointStore,
    configured_workers: int,
    source_sha: str,
    target: str,
    artifact_key: str,
    expected_artifact_sha256: str,
    retry: bool,
    peak_tracker: PeakTracker,
    worker_runner: Callable[..., int],
    command_for_row: Callable[[Mapping[str, object], pathlib.Path], Sequence[str]],
) -> tuple[float, list[dict[str, object]]]:
    make_folder(phase_dir, f"{phase} directory")
    t0 = time.monotonic()
    pending: list[Mapping[str, object]] = []
    for row in plan:
        shard_id = str(row["id"])
        assigned = str(row["scenarios"]).split(",")
        shard_out = phase_dir / shard_id
        ckpt = checkpoints.load_if_valid(
            f"{phase}-{shard_id}",
            expected={
                "source_sha": source_sha,
                "target": target,
                "update_channel": FIXED_UPDATE_CHANNEL,
                artifact_key: expected_artifact_sha256,
            },
        )
        if ckpt is not None:
            try:
                _verify_shard_manifest(
                    shard_out,
                    phase=phase,
                    shard_id=shard_id,
                    assigned_scenarios=assigned,
                    source_sha=source_sha,
                    target=target,
                    expected_artifact_sha256=expected_artifact_sha256,
                )
                if "parts" in row and (
                    ckpt.get("parts") != row["parts"]
                    or ckpt.get("manifest_sha256") != read_sha256(shard_out / "manifest.json", "merged behavior manifest")
                ):
                    raise PgsoError(f"{shard_id} partition proof changed")
                emit_progress(f"reusing verified {phase} shard {shard_id}")
                continue
            except PgsoError:
                pass
        if retry:
            parallel_native.remove_owned_dir(shard_out, output_dir)
        pending.append(row)

    tasks = []
    for row in pending:
        count = row.get("parts", 1)
        if type(count) is not int or not 1 <= count <= MAX_WORKERS:
            raise PgsoError(f"invalid part count for {row['id']}")
        if count > 1:
            if phase != "behavior" or "," in str(row["scenarios"]):
                raise PgsoError("only a single verification file can be split")
            folder = output_dir / "behavior-parts" / str(row["id"])
            if retry:
                parallel_native.remove_owned_dir(folder, output_dir)
            make_folder(folder, "behavior parts")
        tasks.extend((row, index, count) for index in range(1, count + 1))

    def run_job(row: Mapping[str, object], index: int, count: int) -> float:
        name = str(row["id"])
        dest = phase_dir / name
        if count > 1:
            dest = output_dir / "behavior-parts" / name / str(index)
            name = f"{name}-part-{index}"
        argv = command_for_row(row, dest)
        if count > 1:
            argv = (*argv, "--part", f"{index}/{count}")
        started = time.monotonic()
        with peak_tracker.track():
            rc = worker_runner(
                worker_name=f"{phase}-{name}", commands=(argv,),
                log_path=logs_dir / f"{name}.log", install_e2e=True,
            )
        if rc != 0:
            raise PgsoError(f"{phase} shard {name} failed with exit code {rc} (see {logs_dir / f'{name}.log'})")
        return started

    def finish(row: Mapping[str, object], count: int) -> None:
        shard_id = str(row["id"])
        shard_out = phase_dir / shard_id
        checkpoint = {
            "source_sha": source_sha, "target": target, "update_channel": FIXED_UPDATE_CHANNEL,
            artifact_key: expected_artifact_sha256,
        }
        if count > 1:
            parts = output_dir / "behavior-parts" / shard_id
            distributed.combine_behavior_parts(
                [parts / str(i) for i in range(1, count + 1)], shard_out,
                shard_id=shard_id, scenario=str(row["scenarios"]), count=count,
                source_sha=source_sha, target=target, candidate_sha256=expected_artifact_sha256,
            )
            checkpoint.update(parts=count, manifest_sha256=read_sha256(shard_out / "manifest.json", "merged behavior manifest"))
        _verify_shard_manifest(
            shard_out, phase=phase, shard_id=shard_id, assigned_scenarios=str(row["scenarios"]).split(","),
            source_sha=source_sha, target=target, expected_artifact_sha256=expected_artifact_sha256,
        )
        checkpoints.save(f"{phase}-{shard_id}", checkpoint)

    shard_timings: list[dict[str, object]] = []
    if tasks:
        pool_size = min(configured_workers, len(tasks))
        emit_progress(f"running {len(tasks)} {phase} jobs with a worker limit of {pool_size}")
        completed: dict[str, list[float]] = {}
        failures = []
        jobs = {}
        tasks.reverse()
        with concurrent.futures.ThreadPoolExecutor(max_workers=pool_size) as pool:
            while jobs or (tasks and not failures):
                while tasks and not failures and len(jobs) < pool_size:
                    row, index, count = tasks.pop()
                    jobs[pool.submit(run_job, row, index, count)] = (row, count)
                done, _ = wait_futures(jobs, return_when=concurrent.futures.FIRST_COMPLETED)
                for future in done:
                    row, count = jobs.pop(future)
                    shard_id = str(row["id"])
                    try:
                        starts = completed.setdefault(shard_id, [])
                        starts.append(future.result())
                        if len(starts) == count:
                            finish(row, count)
                            elapsed = round(time.monotonic() - min(starts), 3)
                            shard_timings.append({"shard_id": shard_id, "elapsed_seconds": elapsed})
                    except (PgsoError, OSError) as error:
                        failures.append(error)
        if failures:
            raise failures[0]
        shard_timings.sort(key=lambda item: str(item["shard_id"]))
    return round(time.monotonic() - t0, 3), shard_timings


def _training_inputs_digest(
    *,
    seed_dir: pathlib.Path,
    training_dir: pathlib.Path,
    training_plan: Sequence[Mapping[str, object]],
) -> str:
    """Bind the candidate checkpoint to exact seed artifacts and training shard profiles."""
    hasher = hashlib.sha256()
    for rel in ("control/bin/fx", "instrumented/fx", "profiles/merged.profdata"):
        path = seed_dir / rel
        hasher.update(f"seed:{rel}:{read_sha256(path, f'seed {rel}')}\n".encode())
    bitcode = seed_dir / "ir" / "pgso" / "fx.bc"
    if checked_is_file(bitcode):
        hasher.update(f"seed:ir/pgso/fx.bc:{read_sha256(bitcode, 'seed bitcode')}\n".encode())
    for row in training_plan:
        shard_id = str(row["id"])
        shard_dir = training_dir / shard_id
        for filename in ("manifest.json", "profile.profdata"):
            digest = read_sha256(shard_dir / filename, f"{shard_id} {filename}")
            hasher.update(f"shard:{shard_id}:{filename}:{digest}\n".encode())
        startup_dir = shard_dir / "profiles" / "startup"
        if checked_is_dir(startup_dir):
            for entry in sorted(startup_dir.iterdir()):
                if checked_is_file(entry):
                    digest = read_sha256(entry, f"{shard_id} startup profile {entry.name}")
                    hasher.update(f"startup:{shard_id}:{entry.name}:{digest}\n".encode())
    return hasher.hexdigest()


def _run_candidate(
    *,
    output_dir: pathlib.Path,
    seed_dir: pathlib.Path,
    training_dir: pathlib.Path,
    training_plan: Sequence[Mapping[str, object]],
    logs_dir: pathlib.Path,
    checkpoints: CheckpointStore,
    source_sha: str,
    target: str,
    inst_sha: str,
    llvm_bin: pathlib.Path,
    zig: str,
    base_env: Mapping[str, str],
    release_env: Mapping[str, str],
    release_build: bool,
    retry: bool,
    python_exe: str,
) -> tuple[pathlib.Path, str, float]:
    candidate_dir = output_dir / "candidate"
    t0 = time.monotonic()
    training_inputs_sha256 = _training_inputs_digest(
        seed_dir=seed_dir,
        training_dir=training_dir,
        training_plan=training_plan,
    )
    ckpt = (
        None
        if release_build
        else checkpoints.load_if_valid(
            "candidate",
            expected={
                "source_sha": source_sha,
                "target": target,
                "update_channel": FIXED_UPDATE_CHANNEL,
                "release_build": False,
                "instrumented_sha256": inst_sha,
                "training_inputs_sha256": training_inputs_sha256,
            },
        )
    )
    if ckpt is not None:
        try:
            cand_sha = _verify_candidate_output(candidate_dir, source_sha=source_sha, target=target)
            emit_progress("reusing verified candidate checkpoint")
            return candidate_dir, cand_sha, round(time.monotonic() - t0, 3)
        except PgsoError:
            pass

    if retry:
        parallel_native.remove_owned_dir(candidate_dir, output_dir)
    staging_root = output_dir / "staging"
    parallel_native.remove_owned_dir(staging_root, output_dir)
    staged = _stage_candidate_inputs(
        staging_root=staging_root,
        training_dir=training_dir,
        training_plan=training_plan,
    )
    try:
        with _isolated_stage_env(
            env_dir=output_dir / "candidate-env",
            env_root=output_dir,
            target=target,
            base_env=base_env,
            extra_env=release_env,
        ) as cand_env:
            _run_step_command(
                argv=(
                    python_exe,
                    "-m",
                    "scripts.pgso.distributed",
                    "candidate",
                    "--seed-dir",
                    str(seed_dir),
                    "--shards-dir",
                    str(staged),
                    "--output-dir",
                    str(candidate_dir),
                    "--llvm-bin",
                    str(llvm_bin),
                    "--zig",
                    zig,
                ),
                cwd=REPO_ROOT,
                env=cand_env,
                log_path=logs_dir / "candidate.log",
                timeout_s=CANDIDATE_TIMEOUT_S,
                step_name="candidate",
            )
    finally:
        parallel_native.remove_owned_dir(staging_root, output_dir)
    _run_step_command(
        argv=(python_exe, "-m", "scripts.check_stable", "--run", str(candidate_dir / "candidate" / "fx")),
        cwd=REPO_ROOT,
        env=base_env,
        log_path=logs_dir / "candidate-check-stable.log",
        timeout_s=120,
        step_name="candidate check_stable",
    )
    cand_sha = _verify_candidate_output(candidate_dir, source_sha=source_sha, target=target)
    checkpoints.save(
        "candidate",
        {
            "source_sha": source_sha,
            "target": target,
            "update_channel": FIXED_UPDATE_CHANNEL,
            "release_build": release_build,
            "instrumented_sha256": inst_sha,
            "training_inputs_sha256": training_inputs_sha256,
            "candidate_sha256": cand_sha,
        },
    )
    return candidate_dir, cand_sha, round(time.monotonic() - t0, 3)


def _run_measure(
    *,
    output_dir: pathlib.Path,
    candidate_dir: pathlib.Path,
    measure_plan: Sequence[Mapping[str, object]],
    logs_dir: pathlib.Path,
    checkpoints: CheckpointStore,
    source_sha: str,
    target: str,
    cand_sha: str,
    hyperfine: pathlib.Path,
    base_env: Mapping[str, str],
    retry: bool,
    python_exe: str,
) -> tuple[pathlib.Path, float]:
    measure_dir = output_dir / "measure"
    make_folder(measure_dir, "measure directory")
    t0 = time.monotonic()
    for row in measure_plan:
        shard_id = str(row["id"])
        shard_out = measure_dir / shard_id
        ckpt = checkpoints.load_if_valid(
            f"measure-{shard_id}",
            expected={
                "source_sha": source_sha,
                "target": target,
                "update_channel": FIXED_UPDATE_CHANNEL,
                "candidate_sha256": cand_sha,
            },
        )
        if ckpt is not None:
            try:
                _verify_measure_output(
                    shard_out,
                    row=row,
                    source_sha=source_sha,
                    target=target,
                    candidate_sha256=cand_sha,
                )
                emit_progress(f"reusing verified measure shard {shard_id}")
                continue
            except PgsoError:
                pass
        if retry:
            parallel_native.remove_owned_dir(shard_out, output_dir)
        _run_step_command(
            argv=(
                python_exe,
                "-m",
                "scripts.pgso.distributed",
                "measure",
                "--candidate-dir",
                str(candidate_dir),
                "--hyperfine",
                str(hyperfine),
                "--samples",
                str(FIXED_SAMPLES),
                "--startup",
                str(row.get("startup", "")),
                "--heavy",
                str(row.get("heavy", "")),
                "--interactive",
                str(row.get("interactive", "")),
                "--output-dir",
                str(shard_out),
            ),
            cwd=REPO_ROOT,
            env=base_env,
            log_path=logs_dir / f"{shard_id}.log",
            timeout_s=MEASURE_TIMEOUT_S,
            step_name=f"measure {shard_id}",
        )
        _verify_measure_output(
            shard_out,
            row=row,
            source_sha=source_sha,
            target=target,
            candidate_sha256=cand_sha,
        )
        checkpoints.save(
            f"measure-{shard_id}",
            {
                "source_sha": source_sha,
                "target": target,
                "update_channel": FIXED_UPDATE_CHANNEL,
                "candidate_sha256": cand_sha,
            },
        )
    return measure_dir, round(time.monotonic() - t0, 3)


def _run_aggregate(
    *,
    output_dir: pathlib.Path,
    candidate_dir: pathlib.Path,
    behavior_dir: pathlib.Path,
    measure_dir: pathlib.Path,
    diagnostic_import: bool,
    measure_plan: Sequence[Mapping[str, object]],
    logs_dir: pathlib.Path,
    base_env: Mapping[str, str],
    python_exe: str,
) -> tuple[pathlib.Path, pathlib.Path, str, float]:
    agg_dir = output_dir / "aggregate"
    t0 = time.monotonic()
    startup_proof, heavy_proof, interactive_proof = _collect_measurement_proofs(
        measure_dir=measure_dir,
        proof_dir=output_dir / "proof",
        measure_plan=measure_plan,
        root=output_dir,
    )
    _run_step_command(
        argv=(
            python_exe,
            "-m",
            "scripts.pgso.distributed",
            "aggregate",
            "--candidate-dir",
            str(candidate_dir),
            "--behavior-dir",
            str(behavior_dir),
            "--startup-dir",
            str(startup_proof),
            "--heavy-dir",
            str(heavy_proof),
            "--interactive-dir",
            str(interactive_proof),
            "--output-dir",
            str(agg_dir),
        ),
        cwd=REPO_ROOT,
        env=base_env,
        log_path=logs_dir / "aggregate.log",
        timeout_s=AGGREGATE_TIMEOUT_S,
        step_name="aggregate",
    )
    agg_manifest = parallel_native.read_json_mapping(agg_dir / "manifest.json", "aggregate manifest")
    if diagnostic_import:
        if agg_manifest.get("eligible") is not False:
            raise PgsoError("imported measurements must produce an ineligible diagnostic manifest")
        emit_progress("diagnostic measurements verified; this build cannot qualify for release")
    else:
        if agg_manifest.get("eligible") is not True:
            raise PgsoError("aggregate manifest is not eligible")
        _run_step_command(
            argv=(python_exe, "-m", "scripts.pgso", "report", "--output-dir", str(agg_dir)),
            cwd=REPO_ROOT,
            env=base_env,
            log_path=logs_dir / "report.log",
            timeout_s=120,
            step_name="report",
        )
    agg_fx = agg_dir / "candidate" / "fx"
    agg_evidence = agg_manifest.get("evidence")
    if not isinstance(agg_evidence, Mapping):
        raise PgsoError("aggregate manifest missing evidence")
    agg_artifacts = agg_evidence.get("artifacts")
    if not isinstance(agg_artifacts, Mapping) or not isinstance(agg_artifacts.get("candidate"), Mapping):
        raise PgsoError("aggregate manifest missing candidate artifact")
    agg_fx_sha = read_sha256(agg_fx, "aggregated candidate binary")
    if agg_fx_sha != agg_artifacts["candidate"].get("sha256"):
        raise PgsoError("aggregated candidate binary SHA-256 mismatch")

    for step_name, argv, log_name, timeout_s in (
        ("aggregate check_stable", (python_exe, "-m", "scripts.check_stable", "--run", str(agg_fx)), "aggregate-check-stable.log", 120),
        ("aggregate fx --version", (str(agg_fx), "--version"), "aggregate-version.log", 60),
        ("aggregate fx help", (str(agg_fx), "help"), "aggregate-help.log", 60),
    ):
        _run_step_command(
            argv=argv,
            cwd=REPO_ROOT,
            env=base_env,
            log_path=logs_dir / log_name,
            timeout_s=timeout_s,
            step_name=step_name,
        )
    return agg_dir, agg_fx, agg_fx_sha, round(time.monotonic() - t0, 3)


def run_parallel_qualification(arguments: argparse.Namespace) -> pathlib.Path:
    with locked_output(arguments.output_dir, retry=arguments.retry, kind="qualification") as output_dir:
        return _qualify(arguments, output_dir)


def _qualify(arguments: argparse.Namespace, output_dir: pathlib.Path) -> pathlib.Path:
    logs_dir = output_dir / "logs"
    make_folder(logs_dir, "logs directory")
    workers_root = output_dir / "workers"
    make_folder(workers_root, "workers directory")
    checkpoints = CheckpointStore(output_dir / "checkpoints")

    stage = "validate"
    _set_stage(output_dir, stage)
    try:
        release_build, oauth_secret = resolve_release_build()
        if arguments.measurements_dir is not None and release_build:
            raise PgsoError("external measurement import is for diagnostic runs only")
        if arguments.retry and release_build:
            raise PgsoError(
                "cannot --retry a production release build from cached checkpoints because production build inputs cannot be verified from disk"
            )
        build_workers = build_workers_from_env()
        platform = platforms.for_target(arguments.target)
        platform.check_host()
        toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
        bun = resolve_executable(arguments.bun, "runtime executable", "Bun")
        hyperfine = resolve_executable(arguments.hyperfine, "runtime executable", "Hyperfine")
        llvm_bin = resolved(pathlib.Path(arguments.llvm_bin), "LLVM bin folder")
        base_env = scrubbed_base_environment(llvm_bin)
        verification_home = output_dir / "verification-home"
        make_folder(verification_home, "verification home")
        base_env["HOME"] = str(verification_home)
        release_env: dict[str, str] = {runner.BUILD_WORKERS_ENV: str(build_workers)}
        if release_build and oauth_secret:
            release_env["FX_GOOGLE_OAUTH_CLIENT_SECRET"] = oauth_secret
        source_sha = _git_head_and_clean(REPO_ROOT, logs_dir)
        python_exe = sys.executable

        plans = build_plans(
            target=arguments.target,
            workers=arguments.workers,
            source_sha=source_sha,
            corpus_path=distributed.DEFAULT_CORPUS,
            weights_path=distributed.DEFAULT_WEIGHTS,
        )
        plans_path = output_dir / "plans.json"
        if arguments.retry and present(plans_path):
            saved_plans = parallel_native.read_json_mapping(plans_path, "saved plans")
            if saved_plans != plans:
                raise PgsoError(
                    "cannot --retry: saved plans do not match current commit, target, worker count, or shard plan"
                )
        else:
            _write_json(plans_path, plans, "shard plans")

        training_plan: list[dict[str, object]] = list(plans["training"])  # type: ignore[arg-type]
        behavior_plan: list[dict[str, object]] = list(plans["behavior"])  # type: ignore[arg-type]
        measure_plan: list[dict[str, object]] = list(plans["measure"])  # type: ignore[arg-type]
        configured_workers = int(plans["workers"])  # type: ignore[arg-type]

        timings: dict[str, object] = {}
        peak_tracker = PeakTracker()
        worker_runner = _make_worker_runner(
            workers_root=workers_root,
            repo_root=REPO_ROOT,
            source_sha=source_sha,
            target=arguments.target,
            base_env=base_env,
            bun=bun,
        )

        if arguments.retry:
            # No reader should see an earlier success during a new attempt.
            remove_file(output_dir / "parallel-summary.json", "previous qualification summary", missing_ok=True)
            parallel_native.remove_owned_dir(output_dir / "aggregate", output_dir)
        stage = "seed"
        _set_stage(output_dir, stage)
        seed_dir = output_dir / "seed"
        native_dir = output_dir / "native-tests"
        native_ctx = parallel_native.NativeContext(
            repo_root=REPO_ROOT,
            output_dir=native_dir,
            target=arguments.target,
            source_sha=source_sha,
            toolchain=toolchain,
            zig=arguments.zig,
            llvm_bin=llvm_bin,
            retry=arguments.retry,
            update_channel=FIXED_UPDATE_CHANNEL,
        )

        def run_driver() -> tuple[pathlib.Path, float]:
            start = time.monotonic()
            driver = parallel_native.run_driver_tests(
                native_ctx, worker_runner=worker_runner, python_exe=python_exe, logs_dir=logs_dir,
            )
            return driver, round(time.monotonic() - start, 3)

        driver_path = None
        driver_seconds = 0.0
        with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
            driver = None
            if arguments.native_tests_dir is None:
                emit_progress("running native driver alongside seed")
                driver = pool.submit(run_driver)
            inst_sha, ctrl_sha, timings["seed_seconds"] = _run_seed(
                output_dir=output_dir,
                logs_dir=logs_dir,
                checkpoints=checkpoints,
                source_sha=source_sha,
                target=arguments.target,
                llvm_bin=llvm_bin,
                hyperfine=hyperfine,
                bun=bun,
                zig=arguments.zig,
                base_env=base_env,
                release_env=release_env,
                release_build=release_build,
                retry=arguments.retry,
                python_exe=python_exe,
            )
            if driver is not None:
                stage = "native-tests"
                _set_stage(output_dir, stage)
                driver_path, driver_seconds = await_future(driver)
        timings["driver_seconds"] = driver_seconds

        stage = "training"
        _set_stage(output_dir, stage)
        training_dir = output_dir / "training"
        timings["training_seconds"], timings["training_shards"] = _run_parallel_shards(
            phase="training",
            plan=training_plan,
            phase_dir=training_dir,
            output_dir=output_dir,
            logs_dir=logs_dir,
            checkpoints=checkpoints,
            configured_workers=configured_workers,
            source_sha=source_sha,
            target=arguments.target,
            artifact_key="instrumented_sha256",
            expected_artifact_sha256=inst_sha,
            retry=arguments.retry,
            peak_tracker=peak_tracker,
            worker_runner=worker_runner,
            command_for_row=lambda row, shard_out: (
                python_exe,
                "-m",
                "scripts.pgso.distributed",
                "train-shard",
                "--seed-dir",
                str(seed_dir),
                "--output-dir",
                str(shard_out),
                "--shard-id",
                str(row["id"]),
                "--scenarios",
                str(row["scenarios"]),
                "--llvm-bin",
                str(llvm_bin),
                "--zig",
                arguments.zig,
                "--bun",
                str(bun),
            ),
        )

        stage = "candidate"
        _set_stage(output_dir, stage)
        candidate_dir, cand_sha, timings["candidate_seconds"] = _run_candidate(
            output_dir=output_dir,
            seed_dir=seed_dir,
            training_dir=training_dir,
            training_plan=training_plan,
            logs_dir=logs_dir,
            checkpoints=checkpoints,
            source_sha=source_sha,
            target=arguments.target,
            inst_sha=inst_sha,
            llvm_bin=llvm_bin,
            zig=arguments.zig,
            base_env=base_env,
            release_env=release_env,
            release_build=release_build,
            retry=arguments.retry,
            python_exe=python_exe,
        )

        stage = "behavior"
        _set_stage(output_dir, stage)
        behavior_dir = output_dir / "behavior"
        timings["behavior_seconds"], timings["behavior_shards"] = _run_parallel_shards(
            phase="behavior",
            plan=behavior_plan,
            phase_dir=behavior_dir,
            output_dir=output_dir,
            logs_dir=logs_dir,
            checkpoints=checkpoints,
            configured_workers=configured_workers,
            source_sha=source_sha,
            target=arguments.target,
            artifact_key="candidate_sha256",
            expected_artifact_sha256=cand_sha,
            retry=arguments.retry,
            peak_tracker=peak_tracker,
            worker_runner=worker_runner,
            command_for_row=lambda row, shard_out: (
                python_exe,
                "-m",
                "scripts.pgso.distributed",
                "behavior-shard",
                "--candidate-dir",
                str(candidate_dir),
                "--output-dir",
                str(shard_out),
                "--shard-id",
                str(row["id"]),
                "--scenarios",
                str(row["scenarios"]),
                "--bun",
                str(bun),
            ),
        )

        stage = "native-tests"
        _set_stage(output_dir, stage)
        t_native = time.monotonic()
        if arguments.native_tests_dir is not None:
            native_manifest = parallel_native.import_and_verify_native_tests(
                arguments.native_tests_dir,
                native_dir,
                expected_source_sha=source_sha,
                expected_target=arguments.target,
                expected_zig_version=toolchain.zig_version,
                expected_llvm_version=toolchain.llvm_version,
            )
        else:
            native_manifest = parallel_native.run_native_tests(
                native_ctx,
                workers=configured_workers,
                only="all",
                worker_runner=worker_runner,
                python_exe=python_exe,
                logs_dir=logs_dir,
                peak_tracker=peak_tracker,
                completed_driver=driver_path,
            )
        timings["native_tests_seconds"] = round(driver_seconds + time.monotonic() - t_native, 3)

        stage = "measure"
        _set_stage(output_dir, stage)
        if arguments.measurements_dir is not None:
            start = time.monotonic()
            measure_dir = output_dir / "external-measure"
            incoming = resolved(arguments.measurements_dir, "measurement directory")
            if measure_dir == incoming or measure_dir in incoming.parents or incoming in measure_dir.parents:
                raise PgsoError("measurement source and destination must be separate")
            if arguments.retry:
                parallel_native.remove_owned_dir(measure_dir, output_dir)
            parallel_measure.import_groups(
                arguments.measurements_dir, measure_dir, measure_plan, source_sha=source_sha,
                target=arguments.target, candidate_sha256=cand_sha, control_sha256=ctrl_sha,
                run_id=arguments.measurement_run_id,
            )
            timings["measurement_import_seconds"] = round(time.monotonic() - start, 3)
        else:
            measure_dir, timings["measure_seconds"] = _run_measure(
                output_dir=output_dir,
                candidate_dir=candidate_dir,
                measure_plan=measure_plan,
                logs_dir=logs_dir,
                checkpoints=checkpoints,
                source_sha=source_sha,
                target=arguments.target,
                cand_sha=cand_sha,
                hyperfine=hyperfine,
                base_env=base_env,
                retry=arguments.retry,
                python_exe=python_exe,
            )

        stage = "aggregate"
        _set_stage(output_dir, stage)
        agg_dir, agg_fx, agg_fx_sha, timings["aggregate_seconds"] = _run_aggregate(
            output_dir=output_dir,
            candidate_dir=candidate_dir,
            behavior_dir=behavior_dir,
            measure_dir=measure_dir,
            diagnostic_import=arguments.measurements_dir is not None,
            measure_plan=measure_plan,
            logs_dir=logs_dir,
            base_env=base_env,
            python_exe=python_exe,
        )

        parallel_native.verify_combined_manifest(
            native_dir / "manifest.json",
            expected_source_sha=source_sha,
            expected_target=arguments.target,
            expected_zig_version=toolchain.zig_version,
            expected_llvm_version=toolchain.llvm_version,
        )

        peak_workers = max(1, peak_tracker.peak)
        _write_json(output_dir / "timings.json", timings, "timings summary")
        summary = {
            "schema_version": 1,
            "status": "passed",
            "target": arguments.target,
            "source_sha": source_sha,
            "update_channel": FIXED_UPDATE_CHANNEL,
            "release_build": release_build,
            "peak_workers": peak_workers,
            "workers_requested": configured_workers,
            "build_workers": build_workers,
            "aggregate_manifest": str(agg_dir / "manifest.json"),
            "candidate_binary": str(agg_fx),
            "candidate_sha256": agg_fx_sha,
            "native_tests_manifest": str(native_dir / "manifest.json"),
            "native_tests": native_manifest,
            "measurement_run_id": arguments.measurement_run_id,
            "timings": timings,
        }
        summary_path = output_dir / "parallel-summary.json"
        _write_json(summary_path, summary, "parallel qualification summary")
        _set_stage(output_dir, "complete")
        return summary_path
    except BaseException as error:
        try:
            _record_failure(output_dir, stage, error)
        except (OSError, PgsoError) as record_error:
            error.add_note(f"could not record failure: {error_with_notes(record_error)}")
        raise


def run_native_tests_command(arguments: argparse.Namespace) -> pathlib.Path:
    with locked_output(arguments.output_dir, retry=arguments.retry, kind="native-tests") as output_dir:
        return _native_tests(arguments, output_dir)


def _native_tests(arguments: argparse.Namespace, output_dir: pathlib.Path) -> pathlib.Path:
    logs_dir = output_dir / "logs"
    make_folder(logs_dir, "logs directory")
    workers_root = output_dir / "workers"
    make_folder(workers_root, "workers directory")

    platform = platforms.for_target(arguments.target)
    platform.check_host()
    toolchain = Toolchain.discover(arguments.zig, arguments.llvm_bin, arguments.target)
    llvm_bin = resolved(pathlib.Path(arguments.llvm_bin), "LLVM bin folder")
    base_env = scrubbed_base_environment(llvm_bin)
    source_sha = _git_head_and_clean(REPO_ROOT, logs_dir)
    python_exe = sys.executable

    worker_runner = _make_worker_runner(
        workers_root=workers_root,
        repo_root=REPO_ROOT,
        source_sha=source_sha,
        target=arguments.target,
        base_env=base_env,
        bun=None,
    )
    ctx = parallel_native.NativeContext(
        repo_root=REPO_ROOT,
        output_dir=output_dir,
        target=arguments.target,
        source_sha=source_sha,
        toolchain=toolchain,
        zig=arguments.zig,
        llvm_bin=llvm_bin,
        retry=arguments.retry,
        update_channel=FIXED_UPDATE_CHANNEL,
    )
    parallel_native.run_native_tests(
        ctx,
        workers=arguments.workers,
        only=arguments.only,
        shard=arguments.shard,
        worker_runner=worker_runner,
        python_exe=python_exe,
        logs_dir=logs_dir,
        peak_tracker=PeakTracker(),
    )
    if arguments.only == "driver":
        return output_dir / "driver" / "manifest.json"
    if arguments.only == "unit-shard":
        assert arguments.shard is not None
        return output_dir / parallel_native.unit_shard_dir_name(arguments.shard[0], arguments.shard[1]) / "manifest.json"
    return output_dir / "manifest.json"


def _qualify_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.pgso.parallel",
        description="Run full PGSO qualification in parallel on one host",
        allow_abbrev=False,
    )
    parser.add_argument("--target", required=True, choices=SUPPORTED_TARGETS)
    parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    parser.add_argument("--llvm-bin", required=True)
    parser.add_argument("--hyperfine", default="hyperfine")
    parser.add_argument("--bun", default="bun")
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--workers", type=worker_count_option, default=None)
    parser.add_argument("--retry", action="store_true")
    parser.add_argument("--native-tests-dir", type=pathlib.Path, default=None)
    parser.add_argument("--measurements-dir", type=pathlib.Path, help="diagnostic only: independent host results")
    parser.add_argument("--measurement-run-id", help="expected ID of the parallel measurement run")
    return parser


def _native_tests_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python3 -m scripts.pgso.parallel native-tests",
        description="Run PGSO driver tests and Linux 5-shard transformed unit tests",
        allow_abbrev=False,
    )
    parser.add_argument("--target", required=True, choices=SUPPORTED_TARGETS)
    parser.add_argument("--output-dir", required=True, type=pathlib.Path)
    parser.add_argument("--llvm-bin", required=True)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--workers", type=worker_count_option, default=parallel_native.LINUX_UNIT_MAX_CONCURRENT)
    parser.add_argument("--only", choices=parallel_native.NATIVE_ONLY_MODES, default="all")
    parser.add_argument("--shard", default=None)
    parser.add_argument("--retry", action="store_true")
    return parser


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    args = list(sys.argv[1:] if argv is None else argv)
    if args and args[0] == "native-tests":
        parser = _native_tests_parser()
        parsed = parser.parse_args(args[1:])
        parsed.mode = "native-tests"
        if parsed.only == "unit-shard":
            if parsed.target != parallel_native.LINUX_TARGET:
                parser.error(f"--only unit-shard requires --target {parallel_native.LINUX_TARGET}")
            if parsed.shard is None:
                parser.error("--shard is required with --only unit-shard")
            try:
                parsed.shard = parallel_native.parse_linux_shard(parsed.shard)
            except PgsoError as error:
                parser.error(str(error))
        elif parsed.shard is not None:
            parser.error("--shard is only valid with --only unit-shard")
        return parsed

    parser = _qualify_parser()
    parsed = parser.parse_args(args)
    if (parsed.measurements_dir is None) != (parsed.measurement_run_id is None):
        parser.error("--measurements-dir and --measurement-run-id must be set together")
    parsed.mode = "qualify"
    return parsed


def main(argv: Sequence[str] | None = None) -> int:
    try:
        with cancellation_guard():
            arguments = parse_args(argv)
            if arguments.mode == "native-tests":
                manifest = run_native_tests_command(arguments)
                show_result(f"{manifest}\n")
                return 0
            summary_path = run_parallel_qualification(arguments)
            show_result(f"{summary_path}\n")
            return 0
    except (PgsoError, PipelineCancelled, OSError) as error:
        show(sys.stderr, f"Parallel PGSO failed: {entry_text(error_with_notes(error))}\n")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
