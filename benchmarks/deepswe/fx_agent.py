"""Pier adapter for the single Linux DeepSWE task selected by run.py."""

import asyncio
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import time

from pier.agents.base import BaseAgent
from pier.environments.docker.docker import DockerEnvironment
from pier.models.agent.network import NetworkAllowlist

from gateway import GATEWAY_HOST, KEY_FD_ENV, SMOKE_MODEL, SMOKE_TIMEOUT_SECONDS

SCRATCH = "/tmp/pier-fx"
WORKSPACE = "/app"
BASE_COMMIT = "cb1b3b671d0ee9fa9da9f7b02f86967953ffd10a"
SCORED_TIMEOUT_SECONDS = 10800  # The task's official three-hour agent budget.


class FxAgent(BaseAgent):
    def __init__(self, *, binary, mode, **kwargs):
        super().__init__(**kwargs)
        if mode not in ("smoke", "scored") or not self.model_name:
            raise ValueError("Select an explicit mode and model with run.py")
        self.scored = mode == "scored"
        if not self.scored and self.model_name != SMOKE_MODEL:
            raise ValueError("Smoke requires the fixture model")
        self.binary = Path(binary)
        self.digest = hashlib.sha256(self.binary.read_bytes()).hexdigest()

    @staticmethod
    def name():
        return "fx"

    def version(self):
        return self.digest

    def network_allowlist(self):
        return NetworkAllowlist(domains=[GATEWAY_HOST] if self.scored else [])

    async def setup(self, environment):
        if not isinstance(environment, DockerEnvironment) or environment.task_env_config.allow_internet:
            raise RuntimeError("fx requires the official restricted Docker task")
        ready = await environment.exec(
            f'test "$(uname -m)" = x86_64 && command -v python3 >/dev/null '
            f'&& test "$(git rev-parse HEAD)" = {BASE_COMMIT} && mkdir -m 700 {SCRATCH}',
            cwd=WORKSPACE, timeout_sec=10,
        )
        if ready.return_code:
            raise RuntimeError("Expected the pinned ABS checkout on Linux x86-64 with Python 3")
        await environment.upload_file(self.binary, f"{SCRATCH}/fx")
        result = await environment.exec(
            f"chmod 700 {SCRATCH}/fx && sha256sum {SCRATCH}/fx", cwd=WORKSPACE, timeout_sec=15,
        )
        if result.return_code or not (result.stdout or "").startswith(self.digest + " "):
            raise RuntimeError("Uploaded fx binary did not match its host digest")

    async def run(self, instruction, environment, context):
        # Use the official instruction from Pier, without adding a wrapper prompt.
        local_prompt = self.logs_dir.parent / "fx-instruction.tmp"
        try:
            local_prompt.write_bytes(instruction.encode("utf-8"))
            await environment.upload_file(local_prompt, f"{SCRATCH}/instruction.md")
        finally:
            local_prompt.unlink(missing_ok=True)
        seconds = SCORED_TIMEOUT_SECONDS if self.scored else SMOKE_TIMEOUT_SECONDS
        helper = Path(__file__).with_name("gateway.py").read_text()
        args = [
            "python3", "-c", helper, f"{SCRATCH}/fx", f"{SCRATCH}/home",
            f"{SCRATCH}/instruction.md", self.model_name, "scored" if self.scored else "smoke", str(seconds),
        ]
        if self.scored:
            out = await scored_exec(environment, args, seconds)
            elapsed = out.pop("agent_elapsed_seconds")
        else:
            result = await environment.exec(shlex.join(args), cwd=WORKSPACE, timeout_sec=seconds + 5)
            if result.return_code:
                raise RuntimeError("Offline fx wrapper failed")
            out = json.loads(result.stdout)
            if not out.get("fixture_reply_ok") or out.get("fixture_requests") != 1:
                raise RuntimeError("fx did not complete the loopback fixture exchange")
        context.metadata = {"fx_binary_sha256": self.digest, **out}
        if self.scored:
            context.metadata["agent_elapsed_seconds"] = elapsed
        if out.get("fx_exit") != 0:
            raise RuntimeError("fx ask exited unsuccessfully")


async def scored_exec(environment, args, seconds):
    proxy = (environment.agent_process_env(None) or {}).get("HTTPS_PROXY")
    if not proxy:
        raise RuntimeError("Pier did not apply its allowlisted Gateway proxy")
    # Pier's exec(env=...) serializes values into Docker's argv. Select only
    # this trial's main container and send the two secrets over exec stdin.
    project = environment.session_id.lower()
    if not re.match(r"^[a-z0-9]", project):
        project = "0" + project
    project = re.sub(r"[^a-z0-9_-]", "-", project)
    output = await docker(
        ["ps", "--filter", f"label=com.docker.compose.project={project}",
         "--filter", "label=com.docker.compose.service=main", "--format", "{{.ID}}"], 10,
    )
    containers = output.decode("ascii").split()
    if len(containers) != 1 or not re.fullmatch(r"[a-f0-9]{12,64}", containers[0]):
        raise RuntimeError("Could not identify the single Pier agent container")
    fd = os.environ.pop(KEY_FD_ENV, None)
    if fd is None:
        raise RuntimeError("Scored credentials must be provided by run.py")
    with os.fdopen(int(fd), "rb") as pipe:
        key = pipe.read().decode("utf-8")
    if not key:
        raise RuntimeError("Scored credentials must be provided by run.py")
    payload = (json.dumps({"proxy_url": proxy, "gateway_key": key}) + "\n").encode()
    started = time.monotonic()
    output = await docker(["exec", "-i", "-w", WORKSPACE, containers[0], *args], seconds + 5, payload)
    elapsed = time.monotonic() - started
    result = json.loads(output)
    result["agent_elapsed_seconds"] = elapsed
    return result


async def docker(args, timeout_seconds, payload=None):
    proc = await asyncio.create_subprocess_exec(
        "docker", *args, stdin=asyncio.subprocess.PIPE if payload is not None else asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
    )
    try:
        out, _ = await asyncio.wait_for(proc.communicate(payload), timeout_seconds)
    finally:
        if proc.returncode is None:
            try:
                proc.kill()
            except ProcessLookupError:
                pass
            await proc.wait()
    if proc.returncode:
        raise RuntimeError("Restricted Docker agent command failed")
    return out
