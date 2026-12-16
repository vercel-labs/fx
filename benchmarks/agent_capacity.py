#!/usr/bin/env python3
"""Measure one fx terminal app through rounds of concurrent subagent work.

Linux only: it reads /proc. Each round opens a chat with `/launch` and has it
start `--children` subagents in one step against a local Gateway fixture. The
fixture holds every subagent's request until all of them wait, and the
benchmark samples fx then ("waiting"). It releases them, waits for every answer
and for the chat's reports, and samples again ("answered"). Then `/close`
closes the chat with its subagents, and a third sample follows ("closed").
Each sample records fx's RSS, PSS, anonymous memory, threads, and open files,
and splits resident memory into glibc's main heap, its other arenas, other
anonymous memory, and file-backed pages.

Every subagent gets its own token and must answer it: the run fails unless each
answer reached the subagent's own saved session and a report the chat's model
read, and fx exits normally. The fixture never contacts a model, and the
profile is a fresh one inside the output folder, which must not exist yet.

  zig build -Doptimize=ReleaseSafe
  python3 benchmarks/agent_capacity.py --output /tmp/fx-capacity --children 64 --rounds 10
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import http.server
import importlib.util
import json
import math
import os
import re
import resource
import select
import struct
import subprocess
import sys
import termios
import threading
import time
from pathlib import Path

FIRST_FRAME_SPEC = importlib.util.spec_from_file_location("first_frame", Path(__file__).with_name("first_frame.py"))
assert FIRST_FRAME_SPEC is not None and FIRST_FRAME_SPEC.loader is not None
first_frame = importlib.util.module_from_spec(FIRST_FRAME_SPEC)
FIRST_FRAME_SPEC.loader.exec_module(first_frame)

MODEL = "openai/gpt-5.5"
ARENA_BYTES = 64 * 1024 * 1024
TASK = "CAP-TASK "
ANSWER = "CAP-DONE "
REPORTED_ANSWER = re.compile(re.escape(ANSWER) + r"(CAP-\d+-\d+)")
REPORT = "Subagent report"
SETTLE_S = 3.0
QUIET_S = 3.0
# stderr names this many missing tokens; measurements.json holds every one.
PRINTED_GAPS = 20


def text_of(message) -> str:
    content = message.get("content") if isinstance(message, dict) else None
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(part["text"] for part in content if isinstance(part, dict) and isinstance(part.get("text"), str))
    return ""


def sse(events: list[dict]) -> bytes:
    reason = "tool-calls" if events and events[0]["type"] == "tool-call" else "stop"
    events = events + [{"type": "finish", "finishReason": {"unified": reason, "raw": reason}, "usage": {"inputTokens": {"total": 3}, "outputTokens": {"total": 5}}}]
    return ("".join("data: " + json.dumps(event) + "\n\n" for event in events) + "data: [DONE]\n\n").encode()


def text_reply(text: str) -> bytes:
    return sse([{"type": "text-delta", "id": "a", "delta": text}])


class Gateway:
    """Answers the chat's model with one step of subagent calls, holds each
    subagent's request until `released` is set, and records which answers it
    gave and which reports the chat's model read. After `close`, a held
    request gets no answer."""

    def __init__(self, children: int):
        self.children = children
        self.lock = threading.Condition()
        self.held = 0
        self.closed = False
        self.released = threading.Event()
        self.answered: set[str] = set()
        self.reported: set[str] = set()
        self.last_request = time.monotonic()
        gateway = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_):
                pass

            def reply(self, data: bytes, content_type: str):
                self.send_response(200)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                models = {"object": "list", "data": [{"id": MODEL, "type": "language", "tags": ["tool-use"], "context_window": 1000000}]}
                self.reply(json.dumps(models).encode(), "application/json")

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
                data = gateway.answer(body)
                if data is None:
                    self.close_connection = True
                    return
                self.reply(data, "text/event-stream")

        class Server(http.server.ThreadingHTTPServer):
            daemon_threads = True
            request_queue_size = 512

            def handle_error(self, request, client_address):
                # A run that stops early kills fx, so a held request's answer
                # finds its connection closed; that is no fixture error.
                if isinstance(sys.exc_info()[1], ConnectionError):
                    return
                super().handle_error(request, client_address)

        self.server = Server(("127.0.0.1", 0), Handler)
        self.serving = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.serving.start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def answer(self, body) -> bytes | None:
        """The reply to one request body, or None for a task or a report that
        the gateway gets to after it closed."""
        messages = body.get("prompt") if isinstance(body, dict) else None
        prompt = [message for message in messages if isinstance(message, dict)] if isinstance(messages, list) else []
        users = [index for index, message in enumerate(prompt) if message.get("role") == "user"]
        last = text_of(prompt[users[-1]]) if users else ""
        tool_after = bool(users) and any(message.get("role") == "tool" for message in prompt[users[-1] + 1:])
        with self.lock:
            self.last_request = time.monotonic()
        if last.startswith(TASK):
            return self.answer_task(last.removeprefix(TASK).strip())
        if last.startswith(REPORT):
            # fx can hand several reports to one request, each its own message.
            reports = "".join(text_of(message) for message in prompt if message.get("role") == "user" and text_of(message).startswith(REPORT))
            with self.lock:
                if self.closed:
                    return None
                self.reported.update(REPORTED_ANSWER.findall(reports))
            return text_reply("CAP-REPORTS-READ")
        if last.startswith("CAP-ROUND ") and not tool_after:
            round_number = int(last.split()[1])
            return sse([
                {"type": "tool-call", "toolCallId": f"call_{index}", "toolName": "subagent",
                 "input": {"request": {"action": "message", "agent": f"c{index}", "message": f"{TASK}CAP-{round_number}-{index}"}}}
                for index in range(self.children)
            ])
        return text_reply("CAP-OK")

    def answer_task(self, token: str) -> bytes | None:
        with self.lock:
            self.held += 1
            self.lock.notify_all()
        self.released.wait()
        with self.lock:
            if self.closed:
                return None
            self.answered.add(token)
        return text_reply(ANSWER + token)

    def quiet_for(self) -> float:
        with self.lock:
            return time.monotonic() - self.last_request

    def held_count(self) -> int:
        with self.lock:
            return self.held

    def answered_tokens(self) -> set[str]:
        with self.lock:
            return set(self.answered)

    def reported_tokens(self) -> set[str]:
        with self.lock:
            return set(self.reported)

    def close(self):
        """Ends every held request without an answer, stops serving, waits for
        the server thread, and frees the socket. A handler that runs after
        this changes no record."""
        with self.lock:
            self.closed = True
        self.released.set()
        self.server.shutdown()
        self.serving.join()
        self.server.server_close()


def smaps_split(smaps: str) -> dict:
    """Resident KiB by mapping kind: glibc's `[heap]`, its other arenas (a
    64 MiB-aligned writable start of a 64 MiB reservation), other anonymous
    memory, and file-backed pages, with the number of arenas."""
    mappings = []
    for line in smaps.splitlines():
        head = re.match(r"^([0-9a-f]+)-([0-9a-f]+) (\S+) \S+ \S+ \S+\s*(.*)$", line)
        if head:
            mappings.append({"lo": int(head.group(1), 16), "hi": int(head.group(2), 16), "perm": head.group(3), "name": head.group(4).strip(), "rss": 0})
        elif line.startswith("Rss:") and mappings:
            mappings[-1]["rss"] = int(line.split()[1])
    split = {"heap_kib": 0, "arena_kib": 0, "anon_other_kib": 0, "file_kib": 0, "arenas": 0}
    for index, mapping in enumerate(mappings):
        name = mapping["name"]
        if name == "[heap]":
            split["heap_kib"] += mapping["rss"]
        elif name.startswith("/"):
            split["file_kib"] += mapping["rss"]
        elif is_arena(mappings, index):
            split["arena_kib"] += mapping["rss"]
            split["arenas"] += 1
        else:
            split["anon_other_kib"] += mapping["rss"]
    return split


def is_arena(mappings: list[dict], index: int) -> bool:
    """Whether `mappings[index]` starts a glibc arena: anonymous, writable,
    64 MiB-aligned, and 64 MiB long together with the inaccessible rest of its
    reservation right after it."""
    mapping = mappings[index]
    if mapping["name"] or not mapping["perm"].startswith("rw") or mapping["lo"] % ARENA_BYTES:
        return False
    end = mapping["hi"]
    following = mappings[index + 1] if index + 1 < len(mappings) else None
    if following and following["lo"] == end and following["perm"].startswith("---") and not following["name"]:
        end = following["hi"]
    return end - mapping["lo"] == ARENA_BYTES


def sample(pid: int) -> dict:
    status = dict(line.split(":", 1) for line in Path(f"/proc/{pid}/status").read_text().splitlines() if ":" in line)
    rollup = dict(line.split(":", 1) for line in Path(f"/proc/{pid}/smaps_rollup").read_text().splitlines()[1:] if ":" in line)
    return {
        "rss_kib": int(status["VmRSS"].split()[0]),
        "pss_kib": int(rollup["Pss"].split()[0]),
        "anon_kib": int(rollup["Anonymous"].split()[0]),
        "threads": int(status["Threads"]),
        "fds": len(os.listdir(f"/proc/{pid}/fd")),
        **smaps_split(Path(f"/proc/{pid}/smaps").read_text()),
    }


def item_text(data: dict) -> str:
    text = data.get("text")
    return text if isinstance(text, str) else ""


def saved_answers(sessions: Path) -> set[str]:
    """The tokens that a subagent's own saved session answered: a child
    session whose task, answer, and committed turn are all in its log."""
    found = set()
    for log in sessions.glob("*/log.jsonl"):
        records = []
        for line in log.read_text(errors="replace").splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(record, dict):
                records.append(record)
        if not records or records[0].get("kind") != "session_created" or records[0].get("role") != "child":
            continue
        texts = {record["type"]: item_text(record["data"]) for record in records
                 if record.get("kind") == "item" and isinstance(record.get("type"), str) and isinstance(record.get("data"), dict)}
        committed = any(record.get("kind") == "turn_committed" for record in records)
        task, answer = texts.get("user", ""), texts.get("assistant", "")
        if committed and task.startswith(TASK) and answer == ANSWER + task.removeprefix(TASK):
            found.add(task.removeprefix(TASK))
    return found


def missing_answers(rounds: int, children: int, answered: set[str], reported: set[str], saved: set[str]) -> list[str]:
    """Each subagent token whose answer the fixture never gave, no report
    carried to the chat's model, or no saved session holds."""
    missing = []
    for round_number in range(1, rounds + 1):
        for index in range(children):
            token = f"CAP-{round_number}-{index}"
            gaps = [name for name, seen in (("answer", answered), ("report", reported), ("session", saved)) if token not in seen]
            if gaps:
                missing.append(f"{token}: no {', '.join(gaps)}")
    return missing


class Terminal:
    """fx on a pseudo-terminal that answers the queries a terminal answers."""

    def __init__(self, binary: str, env: dict, cwd: Path, rows: int = 50, cols: int = 200):
        def leader():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))

        master, slave = os.openpty()
        try:
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            self.process = subprocess.Popen([binary], cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave, preexec_fn=leader, close_fds=True)
        except BaseException:
            os.close(master)
            raise
        finally:
            os.close(slave)
        self.master = master
        self.seen = b""

    def pump(self, seconds: float):
        end = time.monotonic() + seconds
        while (left := end - time.monotonic()) > 0:
            ready, _, _ = select.select([self.master], [], [], min(left, 0.05))
            if not ready:
                continue
            try:
                data = os.read(self.master, 65536)
            except OSError:
                return
            self.seen = (self.seen + data)[-65536:]
            if reply := first_frame.query_replies(data):
                os.write(self.master, reply)

    def until(self, what: str, done, timeout: float):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if done():
                return
            if self.process.poll() is not None:
                raise RuntimeError(f"fx ended while waiting for {what}")
            self.pump(0.1)
        raise TimeoutError(f"timed out waiting for {what}")

    def send(self, text: str):
        os.write(self.master, text.encode())

    def quit(self, timeout: float = 30.0) -> int:
        self.send("/quit\r")
        end = time.monotonic() + timeout
        while self.process.poll() is None and time.monotonic() < end:
            self.pump(0.1)
        return self.close()

    def close(self) -> int:
        """Kills fx's process group if fx still runs, reaps fx, frees the
        terminal, and returns fx's exit code. A second call only returns it."""
        if self.process.poll() is None:
            first_frame.kill_process_group(self.process)
        exit_code = self.process.wait()
        if self.master is not None:
            os.close(self.master)
            self.master = None
        return exit_code


def trace_count(trace: Path, event: str) -> int:
    try:
        return trace.read_text(errors="replace").count(f"event={event} ")
    except FileNotFoundError:
        return 0


def run(args) -> dict:
    # A binary that cannot be read stops the run before it makes anything.
    binary = str(Path(args.binary).resolve())
    binary_sha256 = hashlib.sha256(Path(binary).read_bytes()).hexdigest()
    root = Path(args.output).resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    home, workspace = root / "home", root / "workspace"
    (home / ".fx").mkdir(parents=True, mode=0o700)
    workspace.mkdir()
    # Titles off: a title request is work that no round asked for.
    (home / ".fx/settings.json").write_text(json.dumps({"provider": "gateway", "model": MODEL, "session_titles": False}))
    gateway = Gateway(args.children)
    trace = root / "trace.log"
    env = {key: value for key, value in os.environ.items() if not key.startswith(("FX_", "OPENAI_", "GROK_", "XAI_", "AI_GATEWAY_", "VERCEL_", "TMUX"))}
    env.update(
        HOME=str(home), TERM="xterm-256color", AI_GATEWAY_API_KEY="fixture-key", FX_MODEL=MODEL,
        FX_GATEWAY_BASE_URL=gateway.base, FX_TEST_GATEWAY_CHAT_URL=gateway.base + "/chat",
        FX_TEST_GATEWAY_MODELS_URL=gateway.base + "/coding-agent/v1/models",
        FX_PERMISSION_MODE="full-access", FX_AUTO_UPGRADE="0", FX_SOUND="0",
        FX_TRACE_LOG=str(trace), FX_TRACE_SCOPES="host",
    )
    report = {"binary": binary, "binary_sha256": binary_sha256,
              "children": args.children, "rounds": args.rounds, "samples": [], "completed": False}
    try:
        drive(Terminal(binary, env, workspace), gateway, trace, args, report)
    finally:
        gateway.close()
    report["missing"] = missing_answers(args.rounds, args.children, gateway.answered_tokens(), gateway.reported_tokens(), saved_answers(home / ".fx/sessions/v2"))
    report["completed"] = "error" not in report and report["exit_code"] == 0 and not report["missing"]
    (root / "measurements.json").write_text(json.dumps(report, indent=2))
    return report


def drive(terminal: Terminal, gateway: Gateway, trace: Path, args, report: dict):
    """Plays every round and quits fx. A round that times out, or an fx that
    ends or stops answering, ends the run with `report["error"]`; fx's exit
    code lands in `report["exit_code"]` either way."""
    try:
        play_rounds(terminal, gateway, trace, args, report)
        terminal.quit()
    except (TimeoutError, RuntimeError, OSError) as error:
        report["error"] = str(error)
    finally:
        report["exit_code"] = terminal.close()


def play_rounds(terminal: Terminal, gateway: Gateway, trace: Path, args, report: dict):
    def record(phase: str, round_number: int):
        report["samples"].append({"phase": phase, "round": round_number, **sample(terminal.process.pid)})

    terminal.until("the first frame", lambda: b"/help" in terminal.seen, 60)
    terminal.pump(SETTLE_S)
    record("idle", 0)
    for round_number in range(1, args.rounds + 1):
        launched = trace_count(trace, "instance_launched")
        terminal.send("/launch\r")
        terminal.until("the launched chat", lambda: trace_count(trace, "instance_launched") > launched, 60)
        terminal.pump(0.5)
        with gateway.lock:
            gateway.held = 0
        gateway.released.clear()
        terminal.send(f"CAP-ROUND {round_number}\r")
        terminal.until("every subagent's request", lambda: gateway.held_count() >= args.children, args.timeout)
        terminal.pump(1.0)
        record("waiting", round_number)
        gateway.released.set()
        want = {f"CAP-{round_number}-{index}" for index in range(args.children)}
        terminal.until("every report", lambda: want <= gateway.reported_tokens() and gateway.quiet_for() > QUIET_S, args.timeout)
        record("answered", round_number)
        closed = trace_count(trace, "instance_closed")
        terminal.send("/close\r")
        terminal.until("the close", lambda: trace_count(trace, "instance_closed") > closed, 60)
        terminal.pump(SETTLE_S)
        record("closed", round_number)


def table(report: dict) -> str:
    rows = ["| round | phase | RSS MiB | PSS MiB | threads | FDs | heap MiB | arenas MiB (n) | other anon MiB |", "|---|---|---|---|---|---|---|---|---|"]
    for item in report["samples"]:
        rows.append(f"| {item['round']} | {item['phase']} | {item['rss_kib'] / 1024:.1f} | {item['pss_kib'] / 1024:.1f} | {item['threads']} | {item['fds']} | "
                    f"{item['heap_kib'] / 1024:.1f} | {item['arena_kib'] / 1024:.1f} ({item['arenas']}) | {item['anon_other_kib'] / 1024:.1f} |")
    return "\n".join(rows)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--binary", default="./zig-out/bin/fx")
    parser.add_argument("--output", required=True)
    parser.add_argument("--children", type=int, default=64)
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--timeout", type=float, default=300.0, help="seconds each round's requests and reports may take")
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("the benchmark reads /proc, which only Linux has")
    if args.children < 1:
        parser.error("--children must be at least 1")
    if args.rounds < 1:
        parser.error("--rounds must be at least 1")
    if not (math.isfinite(args.timeout) and args.timeout > 0):
        parser.error("--timeout must be a finite number of seconds more than 0")
    if os.path.lexists(args.output):
        parser.error(f"--output {args.output} already exists; name a folder that does not exist yet")
    report = run(args)
    print(table(report))
    if "error" in report:
        print(f"error: {report['error']}", file=sys.stderr)
    for gap in report["missing"][:PRINTED_GAPS]:
        print(f"missing: {gap}", file=sys.stderr)
    print(f"completed: {report['completed']} (exit code {report.get('exit_code')}, measurements.json in {args.output})")
    return 0 if report["completed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
