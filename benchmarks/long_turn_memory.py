#!/usr/bin/env python3
"""Bounded Linux RSS measurement of a saved fx turn against a local Gateway fixture.

Only fx is measured. The fixture never retains requests; changing file contents
make each read useful.
Artifacts include RSS samples, stdout/stderr and the private session directory.
"""
import argparse
import hashlib
import http.server
import importlib.util
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import threading
import time

FIRST_FRAME_SPEC = importlib.util.spec_from_file_location("first_frame", Path(__file__).with_name("first_frame.py"))
assert FIRST_FRAME_SPEC is not None and FIRST_FRAME_SPEC.loader is not None
first_frame = importlib.util.module_from_spec(FIRST_FRAME_SPEC)
FIRST_FRAME_SPEC.loader.exec_module(first_frame)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", default="./zig-out/bin/fx")
    parser.add_argument("--output", required=True)
    parser.add_argument("--steps", type=int, default=1000)
    parser.add_argument("--bytes", type=int, default=1024)
    parser.add_argument("--limit-mib", type=int, default=2048)
    parser.add_argument("--timeout", type=int, default=600)
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("RSS measurement requires Linux /proc")
    if args.steps < 1:
        parser.error("--steps must be at least 1")
    if args.bytes < 0:
        parser.error("--bytes must not be negative")
    if args.limit_mib < 1:
        parser.error("--limit-mib must be at least 1")
    if args.timeout < 1:
        parser.error("--timeout must be at least 1 second")
    if os.path.lexists(args.output):
        parser.error(f"--output {args.output} already exists; name a folder that does not exist yet")
    binary = str(Path(args.binary).resolve())
    binary_sha256 = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    home, workspace = root / "home", root / "workspace"
    (home / ".fx").mkdir(parents=True, mode=0o700)
    workspace.mkdir()
    # Background title generation would consume one fixture response and shift
    # the step accounting, so the fixture profile keeps titles off.
    (home / ".fx/settings.json").write_text(json.dumps({"provider": "gateway", "model": "openai/gpt-5.5", "max_agent_steps": 0, "session_titles": False}))
    # Handler threads write these and the sampling loop reads them.
    lock = threading.Lock()
    count = 0
    request_bytes = 0

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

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
            nonlocal count, request_bytes
            size = int(self.headers["Content-Length"])
            self.rfile.read(size)
            with lock:
                request_bytes = size
                count += 1
                step = count
            if step <= args.steps:
                text = str(step)
                (workspace / "evidence.txt").write_text(text + " " + "x" * args.bytes + "\n")
                call = f"read_{step}"
                events = [{"type": "tool-call", "toolCallId": call, "toolName": "read_file", "input": {"path": "evidence.txt"}}]
                reason = "tool-calls"
            else:
                events = [{"type": "text-delta", "id": "answer", "delta": "LONG_TURN_COMPLETE"}]
                reason = "stop"
            events.append({"type": "finish", "finishReason": {"unified": reason, "raw": reason}, "usage": {"inputTokens": {"total": 3}, "outputTokens": {"total": 5}}})
            self.reply(("".join("data: " + json.dumps(e) + "\n\n" for e in events) + "data: [DONE]\n\n").encode(), "text/event-stream")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("FX_", "OPENAI_", "GROK_", "XAI_", "AI_GATEWAY_", "VERCEL_"))}
    base_url = f"http://127.0.0.1:{server.server_port}"
    env.update(HOME=str(home), AI_GATEWAY_API_KEY="fixture-key", FX_SOUND="0", FX_GATEWAY_BASE_URL=base_url, FX_TEST_GATEWAY_CHAT_URL=base_url + "/chat", FX_TEST_GATEWAY_MODELS_URL=base_url + "/coding-agent/v1/models", FX_MODEL="openai/gpt-5.5", FX_MAX_AGENT_STEPS="0")

    def limits():
        resource.setrlimit(resource.RLIMIT_AS, (args.limit_mib * 1024**2,) * 2)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

    started = time.monotonic()
    samples = []
    serving = threading.Thread(target=server.serve_forever, daemon=True)
    serving.start()
    proc = None
    try:
        with (root / "stdout.json").open("w") as out, (root / "stderr.log").open("w") as err:
            proc = subprocess.Popen([binary, "ask", "--json", "--yolo", "Read the changing evidence file until the fixture finishes."], cwd=workspace, env=env, stdout=out, stderr=err, preexec_fn=limits, start_new_session=True)
            while proc.poll() is None:
                try:
                    status = dict(line.split(":", 1) for line in Path(f"/proc/{proc.pid}/status").read_text().splitlines() if ":" in line)
                    rss = int(status.get("VmRSS", "0 kB").split()[0])
                    with lock:
                        samples.append({"seconds": round(time.monotonic() - started, 3), "requests": count, "rss_kib": rss, "request_bytes": request_bytes})
                except (FileNotFoundError, ProcessLookupError):
                    break
                if time.monotonic() - started > args.timeout:
                    first_frame.kill_process_group(proc)
                    break
                time.sleep(0.1)
            code = proc.wait()
    finally:
        if proc is not None:
            first_frame.stop_process_group(proc)
        server.shutdown()
        serving.join()
        server.server_close()
    with lock:
        requests = count
    # What the session kept: its log and blobs, and each step's tool result.
    retained = {"session_bytes": 0, "tool_output_bytes": 0, "tool_steps": 0}
    for log in (home / ".fx/sessions/v2").glob("*/log.jsonl"):
        retained["session_bytes"] += sum(path.stat().st_size for path in log.parent.rglob("*") if path.is_file())
        result_count = 0
        output_bytes = 0
        for line in log.open():
            value = json.loads(line)
            if value.get("kind") == "item" and value.get("type") == "tool_result":
                result_count += 1
                output_bytes += value["data"].get("output_bytes", 0)
        if result_count > retained["tool_steps"]:
            retained.update(tool_steps=result_count, tool_output_bytes=output_bytes)
    try:
        result = json.loads((root / "stdout.json").read_text())
    except json.JSONDecodeError:
        result = {}
    calls = result.get("tool_calls", [])
    expected = (
        code == 0
        and requests == args.steps + 1
        and result.get("final_output") == "LONG_TURN_COMPLETE"
        and len(calls) == args.steps
        and all(call.get("name") == "read_file" and call.get("status") == "success" for call in calls)
        and retained["tool_steps"] == args.steps
    )
    report = {"binary": binary, "binary_sha256": binary_sha256, "steps_requested": args.steps, "requests": requests, "code": code, "completed": expected, "elapsed_seconds": round(time.monotonic() - started, 3), "peak_rss_kib": max((s["rss_kib"] for s in samples), default=0), "limit_mib": args.limit_mib, "retained": retained, "samples": samples}
    (root / "measurements.json").write_text(json.dumps(report, indent=2))
    print(json.dumps({k: v for k, v in report.items() if k != "samples"}, indent=2))
    return 0 if expected else 1


if __name__ == "__main__":
    raise SystemExit(main())
