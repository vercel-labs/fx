"""Run one pinned Datacurve DeepSWE task using the fx checkout."""

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from urllib.request import build_opener, ProxyHandler

sys.dont_write_bytecode = True

from gateway import KEY_FD_ENV, SMOKE_MODEL, SMOKE_TIMEOUT_SECONDS, run_fx

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CACHE = ROOT / ".zig-cache" / "deepswe"
TASK = "abs-stepped-slices"
REVISION = "0b9fabbb63b9104d678fe965e1632f2dd9eaa2ea"
IMAGE = "public.ecr.aws/d3j8x8q7/swe-bench-202605:kh7d5m4ed35zfp7gyhx7wdahed82yw72-v1.1"
IMAGE_DIGEST = "sha256:3a4d47f5281269305343c83729836ac2f3172811aee72681e472a4196178eda1"
TARGET = "x86_64-linux-musl"
PIER_VERSION = "0.3.1"
ZIG_VERSION = "0.17.1"
TASK_FILES = (
    "task.toml", "instruction.md", "environment/Dockerfile", "tests/Dockerfile",
    "tests/config.json", "tests/grader.py", "tests/test.patch", "tests/test.sh",
)


class DockerUnavailable(RuntimeError):
    pass


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--smoke", action="store_true", help="Run the offline fixture (default)")
    mode.add_argument("--scored", action="store_true", help="Opt in to paid AI Gateway requests")
    parser.add_argument("--model", help="AI Gateway provider/model ID, required with --scored")
    args = parser.parse_args(argv)
    if args.scored:
        if not args.model or not re.fullmatch(r"[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+", args.model):
            parser.error("--scored requires --model with a Gateway provider/model ID")
    elif args.model is not None:
        parser.error("--model is only valid with --scored")
    return args


def download_task(path, files):
    opener = build_opener(ProxyHandler({}))
    base = f"https://raw.githubusercontent.com/datacurve-ai/deep-swe/{REVISION}/tasks/{TASK}"
    for name in files:
        target = path / name
        target.parent.mkdir(parents=True, exist_ok=True)
        with opener.open(f"{base}/{name}", timeout=30) as response:
            target.write_bytes(response.read())


def build_fx(env, prefix=None):
    if subprocess.check_output(["zig", "version"], cwd=ROOT, env=env, timeout=10, text=True).strip() != ZIG_VERSION:
        raise RuntimeError(f"Put Zig {ZIG_VERSION} on PATH")
    args = ["zig", "build"]
    binary = ROOT / "zig-out/bin/fx"
    if prefix is not None:
        binary = prefix / "bin/fx"
        args.extend([f"-Dtarget={TARGET}", "-Doptimize=ReleaseSafe", "--prefix", str(prefix)])
    subprocess.run(args, cwd=ROOT, env=env, check=True, timeout=900)
    if prefix is not None:
        with binary.open("rb") as file:
            header = file.read(20)
        if not header.startswith(b"\x7fELF\x02\x01") or header[18:20] != b"\x3e\x00":
            raise RuntimeError("Zig did not produce a Linux x86-64 binary")
    return binary


def prepare_pier(env):
    env = {**env, "UV_CACHE_DIR": str(CACHE / "uv-cache"), "UV_PYTHON_INSTALL_DIR": str(CACHE / "python")}
    venv = CACHE / "pier"
    python = venv / "bin/python"
    if not python.is_file():
        subprocess.run(["uv", "--no-config", "venv", "--python", "3.12", str(venv)], env=env, check=True, timeout=300)
    version = subprocess.run(
        [str(python), "-c", "from importlib.metadata import version; print(version('datacurve-pier'))"],
        env=env, capture_output=True, text=True, timeout=10,
    )
    if version.returncode or version.stdout.strip() != PIER_VERSION:
        subprocess.run(
            ["uv", "--no-config", "pip", "install", "--python", str(python), f"datacurve-pier=={PIER_VERSION}"],
            env=env, check=True, timeout=300,
        )
    return venv / "bin/pier"


def check_docker(env):
    try:
        info = subprocess.run(
            ["docker", "info", "--format", "{{.OSType}}/{{.Architecture}}"],
            env=env, capture_output=True, text=True, timeout=10,
        )
        if info.returncode:
            raise DockerUnavailable("Docker daemon unavailable on the local socket")
        if info.stdout.strip() not in ("linux/x86_64", "linux/amd64"):
            raise DockerUnavailable("The task requires a Linux x86-64 Docker daemon")
        subprocess.run(["docker", "compose", "version"], env=env, capture_output=True, check=True, timeout=10)
    except (FileNotFoundError, subprocess.SubprocessError) as exc:
        raise DockerUnavailable("Could not use local Docker with the Compose plugin") from exc


def pull_image(env):
    try:
        subprocess.run(["docker", "pull", "--platform", "linux/amd64", IMAGE], env=env, check=True, timeout=900)
    except subprocess.SubprocessError as exc:
        raise DockerUnavailable("Could not pull the official DeepSWE image") from exc
    output = subprocess.check_output(
        ["docker", "image", "inspect", "--format", "{{json .RepoDigests}}", IMAGE], env=env, timeout=10,
    )
    if not any(item.endswith("@" + IMAGE_DIGEST) for item in json.loads(output) or []):
        raise RuntimeError("The official task image tag does not match the pinned digest")


def pier_argv(pier, task_dir, jobs, binary, mode, model):
    return [
        str(pier), "run", "--path", str(task_dir), "--env", "docker",
        "--agent-import-path", "fx_agent:FxAgent", "--agent-kwarg", f"binary={json.dumps(str(binary))}",
        "--agent-kwarg", f"mode={mode}", "--model", model,
        "--jobs-dir", str(jobs), "--job-name", mode, "--n-attempts", "1",
        "--max-retries", "0", "--n-concurrent", "1", "--quiet",
    ]


def start_pier(argv, env, cwd, key):
    if key is None:
        return subprocess.run(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL).returncode
    # Only the adapter reads the key. Docker, Pier's config, and the verifier
    # never inherit it in their environment or receive it through argv.
    reader, writer = os.pipe()
    try:
        with subprocess.Popen(argv, env={**env, KEY_FD_ENV: str(reader)}, cwd=cwd,
                              stdin=subprocess.DEVNULL, pass_fds=(reader,)) as child:
            os.close(reader)
            reader = None
            os.write(writer, key)
            os.close(writer)
            writer = None
            return child.wait()
    finally:
        for fd in (reader, writer):
            if fd is not None:
                os.close(fd)


def phase_seconds(timing):
    if not timing or not timing.get("started_at") or not timing.get("finished_at"):
        return None
    start, finish = (datetime.fromisoformat(timing[key].replace("Z", "+00:00")) for key in ("started_at", "finished_at"))
    return (finish - start).total_seconds()


def trial_summary(job_dir, mode, digest, exit_code):
    results = list(job_dir.glob("*/result.json"))
    if len(results) != 1:
        raise RuntimeError(f"Expected one Pier trial result, found {len(results)} (Pier exit {exit_code})")
    result_path = results[0]
    result = json.loads(result_path.read_text())
    if result.get("exception_info") is not None:
        kind = result["exception_info"].get("exception_type", "unknown")
        raise RuntimeError(f"Pier trial exception ({kind}); see its local result.json")
    if exit_code:
        raise RuntimeError(f"Pier exited {exit_code} without success")
    reward = ((result.get("verifier_result") or {}).get("rewards") or {}).get("reward")
    if type(reward) not in (int, float) or reward not in (0, 1):
        raise RuntimeError("Pier did not report a valid verifier reward (0 or 1)")
    patch = result_path.parent / "artifacts" / "model.patch"
    verifier_dir = result_path.parent / "verifier"
    if not patch.is_file():
        raise RuntimeError("Pier did not collect model.patch")
    if not any((verifier_dir / name).is_file() for name in ("reward.json", "reward.txt")):
        raise RuntimeError("Pier did not collect the verifier's reward artifact")
    metadata = (result.get("agent_result") or {}).get("metadata") or {}
    if metadata.get("fx_binary_sha256") != digest or metadata.get("fx_exit") != 0:
        raise RuntimeError("Pier did not record a successful invocation of the expected fx binary")
    summary = {"trial_result": str(result_path), "patch": str(patch), "verifier_artifacts": str(verifier_dir)}
    if mode == "smoke":
        if patch.stat().st_size or reward != 0 or metadata.get("fixture_requests") != 1 or not metadata.get("fixture_reply_ok"):
            raise RuntimeError("Offline trial did not complete as an unsolved baseline")
        return {**summary, "scope": "docker-smoke", "baseline_reward": reward, "fixture_requests": 1}
    elapsed = metadata.get("agent_elapsed_seconds")
    if type(elapsed) not in (int, float) or not 0 < elapsed < float("inf"):
        raise RuntimeError("Pier did not record the fx agent elapsed time")
    summary.update(scope="scored", verifier_reward=reward, agent_elapsed_seconds=elapsed)
    for phase in ("environment_setup", "agent_setup", "verifier"):
        summary[f"{phase}_seconds"] = phase_seconds(result.get(phase))
    return summary


def native_smoke(task_dir, env, blocker):
    print(f"{blocker}; running a native loopback smoke only", file=sys.stderr)
    download_task(task_dir, ("instruction.md",))
    binary = build_fx(env)
    with tempfile.TemporaryDirectory(prefix="fx-deepswe-native-") as directory:
        work = Path(directory)
        result = run_fx(
            binary=binary, cwd=work, home=work / "fx-home",
            instruction=(task_dir / "instruction.md").read_bytes(), model=SMOKE_MODEL,
            scored=False, timeout_seconds=SMOKE_TIMEOUT_SECONDS,
        )
    if result["fx_exit"] != 0 or result["fixture_requests"] != 1 or not result["fixture_reply_ok"]:
        raise RuntimeError("Native fx did not complete the loopback fixture exchange")
    return {
        **result, "scope": "native-smoke", "docker_blocker": str(blocker),
        "fx_binary_sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
    }


def main(argv=None):
    args = parse_args(argv)
    mode = "scored" if args.scored else "smoke"
    model = args.model if args.scored else SMOKE_MODEL
    key = None
    if args.scored:
        key = os.environ.pop("AI_GATEWAY_API_KEY", "").encode()
        if not 0 < len(key) <= 2048:
            sys.exit("Set AI_GATEWAY_API_KEY in the environment before opting in to a scored run")
    CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix=f"{mode}-", dir=CACHE))
    print(f"Local run artifacts: {run_dir.relative_to(ROOT)}", file=sys.stderr)
    home = run_dir / "host-home"
    home.mkdir(mode=0o700)
    docker_config = home / ".docker"
    docker_config.mkdir()
    env = {
        "PATH": os.environ.get("PATH", os.defpath), "HOME": str(home), "DOCKER_CONFIG": str(docker_config),
        "DOCKER_HOST": "unix:///var/run/docker.sock", "COMPOSE_DISABLE_ENV_FILE": "1",
        "PYTHONDONTWRITEBYTECODE": "1", "PYTHONPATH": str(HERE),
    }
    # Compose installed as a separate executable need not use the real HOME's Docker config.
    compose = shutil.which("docker-compose", path=env["PATH"])
    if compose:
        (docker_config / "config.json").write_text(json.dumps({"cliPluginsExtraDirs": [str(Path(compose).parent)]}))
    task_dir = run_dir / TASK
    summary = {"task": TASK, "task_revision": REVISION, "mode": mode, "model": model}
    try:
        try:
            check_docker(env)
            pull_image(env)
        except DockerUnavailable as exc:
            if args.scored:
                raise
            summary.update(native_smoke(task_dir, env, exc))
        else:
            download_task(task_dir, TASK_FILES)
            pier = prepare_pier(env)
            binary = build_fx(env, run_dir / "linux")
            digest = hashlib.sha256(binary.read_bytes()).hexdigest()
            jobs = run_dir / "pier"
            code = start_pier(pier_argv(pier, task_dir, jobs, binary, mode, model), env, run_dir, key)
            summary.update(trial_summary(jobs / mode, mode, digest, code), fx_binary_sha256=digest, image_digest=IMAGE_DIGEST)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(f"DeepSWE {mode} failed: {exc}")
    output = json.dumps(summary, indent=2) + "\n"
    (run_dir / "summary.json").write_text(output)
    print(output, end="")


if __name__ == "__main__":
    main()
