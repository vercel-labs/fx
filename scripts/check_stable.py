"""Reject experimental code and settings in a stable fx executable."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

from scripts import child_process
from scripts.zig_imports import show_error


# Check the executable itself, including cross-built and stripped artifacts.
# Use feature-specific text, not shared names like 'hooks' or saved record types.
MARKERS = (
    b"experimental.",
    b"Install and manage fx mods",
    b"inline_tool_images",
    b"child_cooperation",
    b'"type":"command_status"',
    b"applyCommandStatusLifecycle",
    b"fx could not show the status: out of memory.",
    b"Run the matching hooks for an event",
    b"session_end_hooks",
    b"monitor_flush",
    b"agents_menu_monitor_opened",
    b"No recently ended monitors.",
    b"Watch CI, PRs, logs, or deploys",
    b"__fx_runner__",
    b"provider_usage",
    b"gatewayCost",
    b"Intercom, still being built",
    b"/trust yes",
    b"live steering on ",
    b"respond_style_short",
    b"\n\nsimple",
    b"event=offered session=",
    b"Record the repository's state at each turn's start",
)


def check_commands(binary: Path, home: Path) -> None:
    profile = home / ".fx"
    profile.mkdir(mode=0o700)
    settings = profile / "settings.json"
    saved = {"experimental": {"mods": True, "monitor": True, "hooks": True}, "update_channel": "dev"}
    settings.write_text(json.dumps(saved))
    env = dict(
        HOME=str(home), FX_HOME=str(profile), FX_AUTO_UPGRADE="0", FX_SOUND="0",
        FX_DISABLE_KEYCHAIN="1", FX_GATEWAY_BASE_URL="http://127.0.0.1:1", PATH=os.defpath,
    )

    def run(*args: str, status: int = 0) -> str:
        result = child_process.run([binary, *args], cwd=home, env=env, text=True, timeout_s=15)
        if result.returncode != status or (status == 0 and result.stderr):
            raise ValueError(f"fx {' '.join(args)}: exit {result.returncode}, expected {status}: {result.stderr}")
        return result.stdout

    def run_acp(cwd: Path, requests: list[dict[str, object]]) -> dict[object, dict[str, object]]:
        payload = "".join(json.dumps(request) + "\n" for request in requests)
        result = child_process.run([binary, "acp"], cwd=cwd, env=env, input=payload, text=True, timeout_s=15)
        if result.returncode != 0 or result.stderr:
            raise ValueError(f"fx acp: exit {result.returncode}: {result.stderr}")
        replies: dict[object, dict[str, object]] = {}
        for line in result.stdout.splitlines():
            message = json.loads(line)
            if "id" in message:
                replies[message["id"]] = message
        return replies

    if json.loads(run("status", "--json"))["build_channel"] != "stable":
        raise ValueError("expected a stable binary")
    properties = json.loads(run("config", "schema"))["properties"]
    if properties.keys() & {"experimental", "env_allow", "fast_talker", "sandbox_project", "sandbox_team"}:
        raise ValueError("stable exposes experimental settings")
    if "monitor" in properties["tool_placement"]["description"]:
        raise ValueError("stable advertises the monitor tool")
    for args in [("help",), ("completion", "bash"), ("config", "list")]:
        text = run(*args)
        if any(word in text for word in ("experimental.", "Install and manage fx mods", "hook <command>")):
            raise ValueError(f"fx {' '.join(args)} exposes experiments")
    for name in ("hooks", "intercom", "monitor", "sandbox_execution", "workspace_capture", "mods", "inline_tool_images",
                 "child_cooperation", "remove_env_secrets", "provider_usage", "live_steering", "respond_style_short"):
        run("config", "set", f"experimental.{name}", "true", status=2)
    for args in [("hook", "list"), ("hook", "--help")]:
        hook_res = child_process.run([binary, *args], cwd=home, env=env, text=True, timeout_s=15)
        if hook_res.returncode != 2 or "usage: fx hook" in hook_res.stderr or "fx hook:" in hook_res.stderr:
            raise ValueError(f"fx {' '.join(args)}: exit {hook_res.returncode}, expected 2 without hook command: {hook_res.stderr}")
    run("config", "set", "fast_mode", "true")
    if json.loads(settings.read_text()).get("experimental") != saved["experimental"]:
        raise ValueError("stable changed the dev profile's experimental settings")

    # Never start a turn without the safeguards the user enabled in dev.
    init_request: dict[str, object] = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": 1}}
    for name in ("hooks", "sandbox_execution", "remove_env_secrets"):
        settings.write_text(json.dumps({"experimental": {name: True}}))
        checks = json.loads(run("doctor", "config", "--json", status=1))["checks"]
        startup = [check for check in checks if check["name"] == "startup"]
        if len(startup) != 1 or startup[0]["status"] != "fail" or name not in startup[0]["detail"]:
            raise ValueError(f"stable doctor did not explain why {name} blocks startup")
        result = json.loads(run("ask", "--json", "test", status=1))
        if result["error"] != "UnsupportedIsolationSetting" or result["steps"] != 0:
            raise ValueError(f"stable did not stop before starting a turn with {name}")
        acp_init = run_acp(home, [init_request]).get(1, {})
        if acp_init.get("error", {}).get("code") != -32600:
            raise ValueError(f"stable acp did not refuse initialize with {name}: {acp_init}")

    # Refuse ACP workspace rebinds into a workspace that enables isolation settings
    # (remove_env_secrets is top-level only and is checked at initialize above).
    ws_a = home / "workspace-a"
    ws_b = home / "workspace-b"
    ws_a.mkdir()
    ws_b.mkdir()
    ws_b_real = str(ws_b.resolve())
    for name in ("hooks", "sandbox_execution"):
        settings.write_text(json.dumps({"workspaces": {ws_b_real: {"experimental": {name: True}}}}))
        replies = run_acp(
            ws_a,
            [
                init_request,
                {"jsonrpc": "2.0", "id": 2, "method": "session/new", "params": {"cwd": ws_b_real, "mcpServers": []}},
                {"jsonrpc": "2.0", "id": 3, "method": "session/load", "params": {"sessionId": "missing", "cwd": ws_b_real, "mcpServers": []}},
            ],
        )
        if "result" not in replies.get(1, {}):
            raise ValueError(f"stable acp did not initialize in clean workspace for {name}: {replies.get(1)}")
        for req_id, method in ((2, "session/new"), (3, "session/load")):
            reply = replies.get(req_id, {})
            if reply.get("error", {}).get("code") != -32600:
                raise ValueError(f"stable acp {method} did not refuse rebind with {name} (-32600): {reply}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--run", action="store_true", help="also test commands on the target platform")
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    data = binary.read_bytes()
    if not data:
        raise ValueError("empty executable")
    found = [marker.decode() for marker in MARKERS if marker in data]
    if found:
        raise ValueError(f"experimental markers in {binary}: {', '.join(found)}")
    if args.run:
        with tempfile.TemporaryDirectory() as home:
            check_commands(binary, Path(home))
    print("stable experiment check passed")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired) as error:
        show_error("check_stable", error)
        raise SystemExit(1) from None
