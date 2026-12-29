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
    b"inline_tool_images",
    b"child_cooperation",
    b'"type":"command_status"',
    b"applyCommandStatusLifecycle",
    b"fx could not show the status: out of memory.",
    b"Run the matching hooks for an event",
    b"session_end_hooks",
    b"monitor_flush",
    b"agents_menu_monitor_opened",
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
    b"FX_CREDENTIAL_SOURCE",
    b"InvalidCredentialSourceOverride",
    b"invalid_credential_source_override",
)


def check_commands(binary: Path, home: Path) -> None:
    profile = home / ".fx"
    profile.mkdir(mode=0o700)
    settings = profile / "settings.json"
    saved = {"experimental": {"monitor": True, "hooks": True}, "update_channel": "dev"}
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

    if json.loads(run("status", "--json"))["build_channel"] != "stable":
        raise ValueError("expected a stable binary")
    trace = home / "cs.log"
    env_res = child_process.run([binary, "status", "--json"], cwd=home, env={**env, "FX_CREDENTIAL_SOURCE": "bogus", "FX_TRACE_LOG": str(trace), "FX_TRACE_SCOPES": "config,auth"}, text=True, timeout_s=15)
    trace_text = trace.read_text() if trace.exists() else ""
    if env_res.returncode != 0 or "FX_CREDENTIAL_SOURCE" in env_res.stderr or json.loads(env_res.stdout)["build_channel"] != "stable" or "credential_source_override" in trace_text or "credential_source_selected" in trace_text:
        raise ValueError(f"stable did not ignore FX_CREDENTIAL_SOURCE: exit {env_res.returncode}: {env_res.stderr}")
    properties = json.loads(run("config", "schema"))["properties"]
    if properties.keys() & {"experimental", "env_allow", "fast_talker", "sandbox_project", "sandbox_team"}:
        raise ValueError("stable exposes experimental settings")
    if "monitor" in properties["tool_placement"]["description"]:
        raise ValueError("stable advertises the monitor tool")
    for args in [("help",), ("completion", "bash"), ("config", "list")]:
        text = run(*args)
        if any(word in text for word in ("experimental.", "hook <command>")):
            raise ValueError(f"fx {' '.join(args)} exposes experiments")
    for name in ("hooks", "intercom", "monitor", "sandbox_execution", "workspace_capture", "inline_tool_images",
                 "child_cooperation", "remove_env_secrets", "provider_usage", "live_steering", "respond_style_short"):
        run("config", "set", f"experimental.{name}", "true", status=2)
    run("config", "set", "fast_mode", "true")
    if json.loads(settings.read_text()).get("experimental") != saved["experimental"]:
        raise ValueError("stable changed the dev profile's experimental settings")

    # Never start a turn without the safeguards the user enabled in dev.
    for name in ("hooks", "sandbox_execution", "remove_env_secrets"):
        settings.write_text(json.dumps({"experimental": {name: True}}))
        checks = json.loads(run("doctor", "config", "--json", status=1))["checks"]
        startup = [check for check in checks if check["name"] == "startup"]
        if len(startup) != 1 or startup[0]["status"] != "fail" or name not in startup[0]["detail"]:
            raise ValueError(f"stable doctor did not explain why {name} blocks startup")
        result = json.loads(run("ask", "--json", "test", status=1))
        if result["error"] != "UnsupportedIsolationSetting" or result["steps"] != 0:
            raise ValueError(f"stable did not stop before starting a turn with {name}")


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
