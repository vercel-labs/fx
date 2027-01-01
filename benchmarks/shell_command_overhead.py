#!/usr/bin/env python3
"""Per-call cost of captured shell commands that load the user's startup files.

A local Gateway fixture scripts N sequential `ls` shell calls with no profile
field, so the user profile applies, then one `printenv PATH` probe and a final
text. The isolated HOME holds heavy synthetic startup files for both zsh and
bash; the passwd login shell decides which one runs. Every full startup-file
load appends one line to $HOME/rc-loads.log.

rc_loads is the line count after the last `ls` call, before the probe.
Per-call times are gaps between fixture request arrivals. Budgets are enforced
by CI with jq; this script fails only when the run itself fails.
"""
import argparse
import hashlib
import http.server
import importlib.util
import json
import math
import os
from pathlib import Path
import pwd
import secrets
import statistics
import subprocess
import threading
import time

FIRST_FRAME_SPEC = importlib.util.spec_from_file_location("first_frame", Path(__file__).with_name("first_frame.py"))
assert FIRST_FRAME_SPEC is not None and FIRST_FRAME_SPEC.loader is not None
first_frame = importlib.util.module_from_spec(FIRST_FRAME_SPEC)
FIRST_FRAME_SPEC.loader.exec_module(first_frame)

ALIASES = 400
FUNCTIONS = 300
PATH_EDITS = 40
FINAL_TEXT = "SHELL_OVERHEAD_COMPLETE"
TRACE_SCOPES = "mcp-call,mcp-owner,mcp"
BRIDGE_START_MARKER = "[mcp-call] bridge listening socket="
MCP_OWNER_START_MARKER = "[mcp-owner] owner started pid="


def startup_file(kind, marker, delay):
    """Return a heavy startup file that logs one line per full load."""
    lines = ["# Synthetic startup file for benchmarks/shell_command_overhead.py."]
    for index in range(PATH_EDITS):
        entry = f"$HOME/bench-path/d{index:02d}"
        lines.append(f'PATH="{entry}:$PATH"' if index % 2 == 0 else f'PATH="$PATH:{entry}"')
    lines.append(f'PATH="$HOME/{marker}:$PATH"')
    lines.append("export PATH")
    lines.extend(f"alias fxb_a{index}='printf %s {index}'" for index in range(ALIASES))
    lines.extend(f"fxb_f{index}() {{ printf '%s\\n' \"fn{index} $*\"; }}" for index in range(FUNCTIONS))
    if delay > 0:
        lines.append(f"sleep {delay:g}")
    lines.append(f"printf '%s %s\\n' {kind} \"$$\" >> \"$HOME/rc-loads.log\"")
    return "\n".join(lines) + "\n"


def write_home(home, marker, delay, with_mcp=False):
    (home / ".fx").mkdir(parents=True, mode=0o700)
    # Background title generation would consume one fixture response and shift
    # the call accounting, so the fixture profile keeps titles off.
    (home / ".fx/settings.json").write_text(json.dumps({"provider": "gateway", "model": "openai/gpt-5.5", "max_agent_steps": 0, "session_titles": False}))
    if with_mcp:
        (home / ".fx/mcp.json").write_text(json.dumps({"mcpServers": {"bench": {"command": "/bin/true"}}}))
    for index in range(PATH_EDITS):
        (home / f"bench-path/d{index:02d}").mkdir(parents=True)
    (home / marker).mkdir()
    # zsh -l -i reads .zshrc once per start. bash --login reads only
    # .bash_profile, which sources .bashrc, and an interactive non-login bash
    # reads .bashrc directly, so the counter lives in .bashrc.
    (home / ".zshrc").write_text(startup_file("zsh", marker, delay))
    (home / ".bashrc").write_text(startup_file("bash", marker, delay))
    (home / ".bash_profile").write_text('. "$HOME/.bashrc"\n')


def line_count(path):
    try:
        return len(path.read_text().splitlines())
    except FileNotFoundError:
        return 0


def count_bridge_coverage(trace_path):
    if not trace_path.exists():
        return {"bridge_registrations": 0, "mcp_owner_starts": 0}
    bridge_registrations = 0
    mcp_owner_starts = 0
    for line in trace_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if BRIDGE_START_MARKER in line:
            bridge_registrations += 1
        if MCP_OWNER_START_MARKER in line:
            mcp_owner_starts += 1
    return {
        "bridge_registrations": bridge_registrations,
        "mcp_owner_starts": mcp_owner_starts,
    }


def check_bridge_coverage(coverage, calls):
    expected = calls + 1
    if coverage["bridge_registrations"] == expected:
        return True, None
    return False, (
        f"expected {expected} bridge_registrations in trace, "
        f"got {coverage['bridge_registrations']}"
    )


def _parse_plain_shell_result(value):
    if not value.startswith("state="):
        return None
    head, sep, body = value.partition("\noutput:\n")
    if head.endswith("\n") or (sep and not body):
        return None
    line1 = head.split("\n", 1)[0]
    parsed = {"output_delta": body if sep else ""}
    for token in line1.split(" "):
        if "=" not in token:
            continue
        key, raw = token.split("=", 1)
        if key in ("state", "session_id", "backend", "persistence", "error"):
            parsed[key] = raw
        elif key in ("exit_code", "signal", "duration_ms", "running_ms", "quiet_ms", "accepted_bytes"):
            try:
                parsed[key] = int(raw, 10)
            except ValueError:
                return None
        elif key == "handle":
            parsed["full_output_handle"] = raw
    return parsed if "state" in parsed else None


def tool_result(body, call_id):
    """Decode the shell result for call_id from a fixture request body."""
    try:
        prompt = json.loads(body).get("prompt", [])
        for message in reversed(prompt):
            if message.get("role") != "tool":
                continue
            for part in message.get("content", []):
                if part.get("type") == "tool-result" and part.get("toolCallId") == call_id:
                    value = part.get("output", {}).get("value")
                    if isinstance(value, str):
                        plain = _parse_plain_shell_result(value)
                        return plain if plain is not None else json.loads(value)
                    return value
    except (AttributeError, TypeError, ValueError):
        return None
    return None


def summarize(values):
    if not values:
        return {"median": None, "mean": None, "p95": None, "min": None, "max": None, "samples": []}
    ordered = sorted(values)
    return {
        "median": round(statistics.median(values), 3),
        "mean": round(statistics.fmean(values), 3),
        "p95": round(ordered[math.ceil(0.95 * len(ordered)) - 1], 3),
        "min": round(ordered[0], 3),
        "max": round(ordered[-1], 3),
        "samples": [round(value, 3) for value in values],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default="./zig-out/bin/fx")
    parser.add_argument("--output", required=True)
    parser.add_argument("--calls", type=int, default=100)
    parser.add_argument("--rc-delay", type=float, default=0.2, help="seconds each startup-file load sleeps")
    parser.add_argument("--timeout", type=int, default=600)
    parser.add_argument("--with-mcp", action="store_true", help="configure an MCP server in ~/.fx/mcp.json and verify the fx mcp call bridge runs")
    args = parser.parse_args()
    if args.calls < 1:
        parser.error("--calls must be at least 1")
    if not (math.isfinite(args.rc_delay) and args.rc_delay >= 0):
        parser.error("--rc-delay must be a finite number of seconds, 0 or more")
    if args.timeout < 1:
        parser.error("--timeout must be at least 1 second")
    if os.path.lexists(args.output):
        parser.error(f"--output {args.output} already exists; name a folder that does not exist yet")
    binary = str(Path(args.binary).resolve())
    binary_sha256 = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    home, workspace = root / "home", root / "workspace"
    marker = f"fx-bench-marker-{secrets.token_hex(4)}"
    marker_dir = str(home / marker)
    write_home(home, marker, args.rc_delay, with_mcp=args.with_mcp)
    workspace.mkdir()
    (workspace / "README.txt").write_text("shell command overhead fixture\n")
    (workspace / "src").mkdir()
    rc_log = home / "rc-loads.log"

    # Handler threads write these; main reads them once fx has exited.
    lock = threading.Lock()
    arrivals = []
    results = []
    rc_loads_after_ls = None

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        # Headers and body go out in separate writes. With Nagle on, the body
        # waits for the client's delayed ACK, about 40 ms per reply on Linux.
        disable_nagle_algorithm = True

        def log_message(self, *_):
            pass

        def reply(self, data, content_type):
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self.reply(json.dumps({"object": "list", "data": [{"id": "openai/gpt-5.5", "type": "language", "tags": ["tool-use"], "context_window": 1000000}]}).encode(), "application/json")

        def do_POST(self):
            nonlocal rc_loads_after_ls
            arrival = time.monotonic()
            body = self.rfile.read(int(self.headers["Content-Length"]))
            with lock:
                index = len(arrivals)
                arrivals.append(arrival)
                if index > 0:
                    results.append(tool_result(body, f"shell_{index}"))
                if index == args.calls:
                    rc_loads_after_ls = line_count(rc_log)
            if index <= args.calls:
                command = "ls" if index < args.calls else "printenv PATH"
                request = {"action": "run", "command": command, "yield_time_ms": 30000}
                events = [{"type": "tool-call", "toolCallId": f"shell_{index + 1}", "toolName": "shell", "input": {"request": request}}]
                reason = "tool-calls"
            else:
                events = [{"type": "text-delta", "id": "answer", "delta": FINAL_TEXT}]
                reason = "stop"
            events.append({"type": "finish", "finishReason": {"unified": reason, "raw": reason}, "usage": {"inputTokens": {"total": 3}, "outputTokens": {"total": 5}}})
            self.reply(("".join("data: " + json.dumps(e) + "\n\n" for e in events) + "data: [DONE]\n\n").encode(), "text/event-stream")

    class LoopbackHTTPServer(http.server.ThreadingHTTPServer):
        def server_bind(self):
            # Skip HTTPServer.server_bind's socket.getfqdn() reverse-DNS lookup on
            # 127.0.0.1, which can stall and open a persistent resolver fd on macOS.
            super(http.server.HTTPServer, self).server_bind()
            self.server_name, self.server_port = self.server_address[:2]

    server = LoopbackHTTPServer(("127.0.0.1", 0), Handler)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("FX_", "OPENAI_", "GROK_", "XAI_", "AI_GATEWAY_", "VERCEL_"))}
    # These would redirect or add startup files outside the isolated HOME.
    for key in ("ZDOTDIR", "BASH_ENV", "ENV"):
        env.pop(key, None)
    base_url = f"http://127.0.0.1:{server.server_port}"
    env.update(HOME=str(home), AI_GATEWAY_API_KEY="fixture-key", FX_SOUND="0", FX_GATEWAY_BASE_URL=base_url, FX_TEST_GATEWAY_CHAT_URL=base_url + "/chat", FX_TEST_GATEWAY_MODELS_URL=base_url + "/coding-agent/v1/models", FX_MODEL="openai/gpt-5.5", FX_MAX_AGENT_STEPS="0")
    trace_log = root / "fx-trace.log"
    if args.with_mcp:
        env.update(FX_TRACE_LOG=str(trace_log), FX_TRACE_SCOPES=TRACE_SCOPES)

    timed_out = False
    serving = threading.Thread(target=server.serve_forever, daemon=True)
    serving.start()
    proc = None
    try:
        with (root / "stdout.json").open("w") as out, (root / "stderr.log").open("w") as err:
            started = time.monotonic()
            proc = subprocess.Popen([binary, "ask", "--json", "--yolo", "--no-save", "Run the scripted shell commands until the fixture finishes."], cwd=workspace, env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True)
            try:
                code = proc.wait(timeout=args.timeout)
            except subprocess.TimeoutExpired:
                timed_out = True
                first_frame.kill_process_group(proc)
                code = proc.wait()
            finished = time.monotonic()
    finally:
        if proc is not None:
            first_frame.stop_process_group(proc)
        server.shutdown()
        serving.join()
        server.server_close()
    with lock:
        arrived, shell_results, rc_loads = list(arrivals), list(results), rc_loads_after_ls

    try:
        result = json.loads((root / "stdout.json").read_text())
    except json.JSONDecodeError:
        result = {}
    calls = result.get("tool_calls", [])
    ls_results = shell_results[: args.calls]
    probe = shell_results[args.calls] if len(shell_results) > args.calls else None
    ls_failures = sum(1 for item in ls_results if not (isinstance(item, dict) and item.get("state") == "completed" and item.get("exit_code") == 0))
    ls_failures += args.calls - len(ls_results)
    marker_present = isinstance(probe, dict) and probe.get("exit_code") == 0 and marker_dir in str(probe.get("output_delta", ""))
    expected_commands = ["ls"] * args.calls + ["printenv PATH"]
    reported_ok = (
        len(calls) == args.calls + 1
        and [call.get("command_result", {}).get("command") for call in calls] == expected_commands
        and all(call.get("name") == "shell" and call.get("status") == "success" and call.get("command_result", {}).get("exit_code") == 0 for call in calls)
    )
    expected_calls = args.calls + 1
    coverage = count_bridge_coverage(trace_log) if args.with_mcp else None
    coverage_ok = True
    coverage_error = None
    if args.with_mcp:
        coverage_ok, coverage_error = check_bridge_coverage(coverage, args.calls)
    completed = (
        not timed_out
        and code == 0
        and len(arrived) == args.calls + 2
        and result.get("final_output") == FINAL_TEXT
        and ls_failures == 0
        and marker_present
        and reported_ok
        and coverage_ok
    )

    kinds = sorted({line.split(" ", 1)[0] for line in rc_log.read_text().splitlines()}) if rc_log.exists() else []
    per_call = [(arrived[i] - arrived[i - 1]) * 1000 for i in range(1, min(len(arrived), args.calls + 1))]
    report = {
        "binary": binary,
        "binary_sha256": binary_sha256,
        "with_mcp": args.with_mcp,
        "calls": args.calls,
        "rc_delay_ms": round(args.rc_delay * 1000, 3),
        "startup_file_contents": {"aliases": ALIASES, "functions": FUNCTIONS, "path_edits": PATH_EDITS},
        "login_shell": pwd.getpwuid(os.getuid()).pw_shell,
        "shell_kind": kinds[0] if len(kinds) == 1 else ",".join(kinds) or None,
        "code": code,
        "timed_out": timed_out,
        "completed": completed,
        "requests": len(arrived),
        "rc_loads": rc_loads,
        "rc_loads_total": line_count(rc_log),
        "ls_failures": ls_failures,
        "path_marker": marker_dir,
        "path_marker_present": marker_present,
        "total_ms": round((finished - started) * 1000, 3),
        "first_request_ms": round((arrived[0] - started) * 1000, 3) if arrived else None,
        "per_call_ms": summarize(per_call),
        "path_probe_ms": round((arrived[args.calls + 1] - arrived[args.calls]) * 1000, 3) if len(arrived) > args.calls + 1 else None,
    }
    if args.with_mcp:
        report["expected_bridge_registrations"] = expected_calls
        report["bridge_registrations"] = coverage["bridge_registrations"]
        report["mcp_owner_starts"] = coverage["mcp_owner_starts"]
        if coverage_error is not None:
            report["coverage_error"] = coverage_error
    (root / "measurements.json").write_text(json.dumps(report, indent=2))
    printed = dict(report, per_call_ms={k: v for k, v in report["per_call_ms"].items() if k != "samples"})
    print(json.dumps(printed, indent=2))
    return 0 if completed else 1


if __name__ == "__main__":
    raise SystemExit(main())
