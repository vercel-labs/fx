#!/usr/bin/env python3

import argparse
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
import unittest

SCRIPT = pathlib.Path(__file__).with_name("agent_capacity.py")
SPEC = importlib.util.spec_from_file_location("agent_capacity", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
agent_capacity = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(agent_capacity)

MIB = 1024 * 1024
SCRIPT_TIMEOUT_S = 60

# Exits before its first frame, the way a crashed fx does.
FX_THAT_EXITS = "import sys\nsys.exit(3)\n"

# Draws a first frame and opens a chat on /launch, but its subagents never
# send a request, so a round times out.
FX_WITHOUT_SUBAGENTS = """import os, sys, time
print("/help", flush=True)
for line in sys.stdin:
    if line.startswith("/launch"):
        with open(os.environ["FX_TRACE_LOG"], "a") as trace:
            trace.write("event=instance_launched \\n")
time.sleep(600)
"""

# Draws a first frame and keeps running until it is killed.
FX_THAT_WAITS = "import time\nprint('/help', flush=True)\ntime.sleep(600)\n"

# Like FX_WITHOUT_SUBAGENTS, but one subagent of the round sends its request,
# which the fixture holds until the round times out.
FX_WITH_ONE_SUBAGENT = """import json, os, sys, threading, urllib.request
print("/help", flush=True)

def ask():
    body = json.dumps({"prompt": [{"role": "user", "content": "CAP-TASK CAP-1-0"}]}).encode()
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        opener.open(urllib.request.Request(os.environ["FX_TEST_GATEWAY_CHAT_URL"], data=body))
    except OSError:
        pass

for line in sys.stdin:
    if line.startswith("/launch"):
        with open(os.environ["FX_TRACE_LOG"], "a") as trace:
            trace.write("event=instance_launched \\n")
    if line.startswith("CAP-ROUND"):
        threading.Thread(target=ask, daemon=True).start()
"""


def mapping(lo: int, hi: int, perm: str, name: str, rss_kib: int) -> str:
    return f"{lo:x}-{hi:x} {perm} 00000000 00:00 0 {name}\nSize: {(hi - lo) // 1024} kB\nRss: {rss_kib} kB\n"


def events(reply: bytes) -> list[dict]:
    lines = [line.removeprefix("data: ") for line in reply.decode().split("\n\n") if line.startswith("data: ")]
    return [json.loads(line) for line in lines if line != "[DONE]"]


def write_log(folder: pathlib.Path, name: str, records: list[dict]):
    (folder / name).mkdir()
    (folder / name / "log.jsonl").write_text("".join(json.dumps(record) + "\n" for record in records))


def child_log(task: str, answer: str, committed: bool = True, role: str = "child") -> list[dict]:
    records = [
        {"kind": "session_created", "role": role},
        {"kind": "item", "type": "user", "data": {"text": task}},
        {"kind": "item", "type": "recovery", "data": {"record": None}},
        {"kind": "item", "type": "assistant", "data": {"text": answer}},
    ]
    return records + ([{"kind": "turn_committed"}] if committed else [])


def fake_fx(folder: pathlib.Path, source: str) -> pathlib.Path:
    binary = folder / "fake-fx"
    binary.write_text(f"#!{sys.executable}\n{source}")
    binary.chmod(0o755)
    return binary


def open_fd_count() -> int:
    return len(os.listdir("/proc/self/fd"))


def run_args(binary: pathlib.Path, output: pathlib.Path, timeout_s: float) -> argparse.Namespace:
    return argparse.Namespace(binary=str(binary), output=str(output), children=2, rounds=1, timeout=timeout_s)


def run_script(*flags: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *flags], capture_output=True, text=True, timeout=SCRIPT_TIMEOUT_S)


class SmapsSplitTest(unittest.TestCase):
    def test_splits_heap_arenas_other_anonymous_and_files(self):
        arena = 7 * 64 * MIB
        smaps = "".join([
            mapping(0x400000, 0x500000, "r-xp", "/usr/bin/fx", 900),
            mapping(0x600000, 0x700000, "rw-p", "[heap]", 300),
            mapping(arena, arena + 2 * MIB, "rw-p", "", 2000),
            mapping(arena + 2 * MIB, arena + 64 * MIB, "---p", "", 0),
            mapping(0x7F0000001000, 0x7F0000801000, "rw-p", "", 40),
            mapping(0x7F0000801000, 0x7F0000802000, "rw-p", "[stack]", 8),
        ])
        self.assertEqual(agent_capacity.smaps_split(smaps), {"heap_kib": 300, "arena_kib": 2000, "anon_other_kib": 48, "file_kib": 900, "arenas": 1})

    def test_an_aligned_mapping_of_another_size_is_not_an_arena(self):
        start = 3 * 64 * MIB
        smaps = mapping(start, start + 2 * MIB, "rw-p", "", 100) + mapping(start + 2 * MIB, start + 32 * MIB, "---p", "", 0)
        split = agent_capacity.smaps_split(smaps)
        self.assertEqual((split["arenas"], split["anon_other_kib"]), (0, 100))

    def test_a_whole_writable_arena_counts_without_a_reserved_rest(self):
        start = 5 * 64 * MIB
        split = agent_capacity.smaps_split(mapping(start, start + 64 * MIB, "rw-p", "", 64))
        self.assertEqual((split["arenas"], split["arena_kib"]), (1, 64))


class SavedAnswersTest(unittest.TestCase):
    def test_only_a_child_session_with_its_own_answer_and_committed_turn_counts(self):
        with tempfile.TemporaryDirectory() as folder:
            sessions = pathlib.Path(folder)
            write_log(sessions, "good", child_log("CAP-TASK CAP-1-0", "CAP-DONE CAP-1-0"))
            write_log(sessions, "other-answer", child_log("CAP-TASK CAP-1-1", "CAP-DONE CAP-1-2"))
            write_log(sessions, "open-turn", child_log("CAP-TASK CAP-1-3", "CAP-DONE CAP-1-3", committed=False))
            write_log(sessions, "chat", child_log("CAP-TASK CAP-1-4", "CAP-DONE CAP-1-4", role="main"))
            (sessions / "torn").mkdir()
            (sessions / "torn" / "log.jsonl").write_text('{"kind":"session_created","role":"child"}\n{"kind":"item","ty')
            self.assertEqual(agent_capacity.saved_answers(sessions), {"CAP-1-0"})

    def test_lines_that_are_not_records_and_texts_that_are_not_strings_are_skipped(self):
        with tempfile.TemporaryDirectory() as folder:
            sessions = pathlib.Path(folder)
            good = child_log("CAP-TASK CAP-1-0", "CAP-DONE CAP-1-0")
            write_log(sessions, "good", good[:2] + [[1, 2], "text", None, 5] + good[2:])
            write_log(sessions, "first-line-a-list", [["session_created"]] + child_log("CAP-TASK CAP-1-1", "CAP-DONE CAP-1-1"))
            write_log(sessions, "number-text", [{"kind": "session_created", "role": "child"}, {"kind": "item", "type": "user", "data": {"text": 5}}, {"kind": "turn_committed"}])
            self.assertEqual(agent_capacity.saved_answers(sessions), {"CAP-1-0", "CAP-1-1"})

    def test_items_whose_type_is_not_a_string_are_skipped(self):
        with tempfile.TemporaryDirectory() as folder:
            sessions = pathlib.Path(folder)
            good = child_log("CAP-TASK CAP-1-0", "CAP-DONE CAP-1-0")
            odd = [{"kind": "item", "type": kind, "data": {"text": "x"}} for kind in ([], {}, None, 5)]
            write_log(sessions, "good", good[:2] + odd + good[2:])
            self.assertEqual(agent_capacity.saved_answers(sessions), {"CAP-1-0"})


class MissingAnswersTest(unittest.TestCase):
    def test_names_each_token_and_what_it_lacks(self):
        tokens = {"CAP-1-0", "CAP-1-1", "CAP-2-0", "CAP-2-1"}
        missing = agent_capacity.missing_answers(2, 2, tokens - {"CAP-2-1"}, tokens - {"CAP-1-1", "CAP-2-1"}, tokens - {"CAP-1-0"})
        self.assertEqual(missing, ["CAP-1-0: no session", "CAP-1-1: no report", "CAP-2-1: no answer, report"])

    def test_nothing_is_missing_when_every_token_is_everywhere(self):
        tokens = {"CAP-1-0", "CAP-1-1"}
        self.assertEqual(agent_capacity.missing_answers(1, 2, tokens, tokens, tokens), [])


class GatewayTest(unittest.TestCase):
    def setUp(self):
        self.gateway = agent_capacity.Gateway(3)

    def tearDown(self):
        self.gateway.close()

    def test_a_round_starts_one_subagent_per_child_with_its_own_token(self):
        calls = events(self.gateway.answer({"prompt": [{"role": "user", "content": "CAP-ROUND 4"}]}))
        messages = [event["input"]["request"]["message"] for event in calls if event["type"] == "tool-call"]
        self.assertEqual(messages, ["CAP-TASK CAP-4-0", "CAP-TASK CAP-4-1", "CAP-TASK CAP-4-2"])
        self.assertEqual(calls[-1]["finishReason"]["unified"], "tool-calls")

    def test_the_step_after_the_subagent_calls_ends_the_turn(self):
        prompt = [{"role": "user", "content": "CAP-ROUND 4"}, {"role": "assistant", "content": []}, {"role": "tool", "content": []}]
        self.assertEqual(events(self.gateway.answer({"prompt": prompt}))[0]["delta"], "CAP-OK")

    def test_a_task_waits_for_the_release_and_answers_its_token(self):
        replies = []
        task = threading.Thread(target=lambda: replies.append(self.gateway.answer({"prompt": [{"role": "user", "content": [{"type": "text", "text": "CAP-TASK CAP-2-1"}]}]})))
        task.start()
        with self.gateway.lock:
            self.assertTrue(self.gateway.lock.wait_for(lambda: self.gateway.held == 1, timeout=10))
        self.assertEqual((replies, self.gateway.answered), ([], set()))
        self.gateway.released.set()
        task.join(timeout=10)
        self.assertEqual(events(replies[0])[0]["delta"], "CAP-DONE CAP-2-1")
        self.assertEqual(self.gateway.answered, {"CAP-2-1"})

    def test_a_task_held_when_the_gateway_closes_is_not_answered(self):
        replies = []
        task = threading.Thread(target=lambda: replies.append(self.gateway.answer({"prompt": [{"role": "user", "content": "CAP-TASK CAP-1-0"}]})))
        task.start()
        with self.gateway.lock:
            self.assertTrue(self.gateway.lock.wait_for(lambda: self.gateway.held == 1, timeout=10))
        self.gateway.close()
        task.join(timeout=10)
        self.assertFalse(task.is_alive())
        self.assertEqual((replies, self.gateway.answered_tokens()), ([None], set()))

    def test_a_report_after_the_gateway_closes_counts_nothing(self):
        self.gateway.close()
        reply = self.gateway.answer({"prompt": [{"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-0"}'}]})
        self.assertEqual((reply, self.gateway.reported_tokens()), (None, set()))

    def test_a_body_without_a_message_list_gets_a_plain_answer(self):
        for body in ({"prompt": None}, {"prompt": 5}, {"prompt": "CAP-ROUND 1"}, {}, [], None, "text"):
            with self.subTest(body=body):
                self.assertEqual(events(self.gateway.answer(body))[0]["delta"], "CAP-OK")

    def test_reports_in_several_messages_of_one_request_all_count(self):
        prompt = [
            {"role": "user", "content": "CAP-ROUND 1"},
            {"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-0"}'},
            {"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-2"}'},
        ]
        self.assertEqual(events(self.gateway.answer({"prompt": prompt}))[0]["delta"], "CAP-REPORTS-READ")
        self.assertEqual(self.gateway.reported, {"CAP-1-0", "CAP-1-2"})

    def test_a_report_counts_only_the_tokens_it_answered(self):
        prompt = [{"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"I could not finish CAP-1-0. CAP-DONE CAP-1-1"}'}]
        self.gateway.answer({"prompt": prompt})
        self.assertEqual(self.gateway.reported, {"CAP-1-1"})

    def test_snapshots_are_copies_that_later_answers_do_not_change(self):
        report = 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-%d"}'
        self.gateway.answer({"prompt": [{"role": "user", "content": report % 0}]})
        reported = self.gateway.reported_tokens()
        self.gateway.answer({"prompt": [{"role": "user", "content": report % 1}]})
        self.assertEqual((reported, self.gateway.reported_tokens()), ({"CAP-1-0"}, {"CAP-1-0", "CAP-1-1"}))
        self.assertEqual((self.gateway.held_count(), self.gateway.answered_tokens()), (0, set()))

    def test_messages_that_are_not_objects_do_not_stop_a_round(self):
        prompt = [None, 7, "text", {"role": "user", "content": [{"type": "text", "text": None}, "part", {"type": "text", "text": "CAP-ROUND 2"}]}]
        calls = [event for event in events(self.gateway.answer({"prompt": prompt})) if event["type"] == "tool-call"]
        self.assertEqual(len(calls), 3)

    def test_a_connection_that_fx_closed_prints_no_traceback(self):
        printed = io.StringIO()
        with contextlib.redirect_stderr(printed):
            try:
                raise BrokenPipeError(32, "Broken pipe")
            except BrokenPipeError:
                self.gateway.server.handle_error(None, ("127.0.0.1", 1))
        self.assertEqual(printed.getvalue(), "")

    def test_a_fixture_error_still_prints_its_traceback(self):
        printed = io.StringIO()
        with contextlib.redirect_stderr(printed):
            try:
                raise ValueError("fixture bug")
            except ValueError:
                self.gateway.server.handle_error(None, ("127.0.0.1", 1))
        self.assertIn("ValueError: fixture bug", printed.getvalue())

    def test_a_step_with_no_events_still_ends_the_turn(self):
        self.assertEqual([event["finishReason"]["unified"] for event in events(agent_capacity.sse([]))], ["stop"])


class TextOfTest(unittest.TestCase):
    def test_only_string_texts_count(self):
        message = {"content": [{"text": None}, {"text": "a"}, "b", {"type": "image"}, {"text": 5}, {"text": "c"}]}
        self.assertEqual(agent_capacity.text_of(message), "ac")

    def test_a_message_that_is_not_an_object_has_no_text(self):
        self.assertEqual([agent_capacity.text_of(value) for value in (None, 7, "text", [], {"content": 5})], ["", "", "", "", ""])


@unittest.skipUnless(sys.platform.startswith("linux"), "the benchmark reads /proc, which only Linux has")
class CleanupTest(unittest.TestCase):
    def test_closing_the_gateway_frees_its_socket_and_stops_its_thread(self):
        before, threads = open_fd_count(), set(threading.enumerate())
        gateway = agent_capacity.Gateway(1)
        gateway.close()
        self.assertEqual(open_fd_count(), before)
        self.assertEqual(set(threading.enumerate()) - threads, set())

    def test_a_binary_that_cannot_run_leaves_no_open_file(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            binary.chmod(0o644)
            before = open_fd_count()
            with self.assertRaises(PermissionError):
                agent_capacity.Terminal(str(binary), dict(os.environ), pathlib.Path(folder))
            self.assertEqual(open_fd_count(), before)

    def test_close_kills_and_reaps_fx_and_frees_the_terminal(self):
        with tempfile.TemporaryDirectory() as folder:
            before = open_fd_count()
            terminal = agent_capacity.Terminal(str(fake_fx(pathlib.Path(folder), FX_THAT_WAITS)), dict(os.environ), pathlib.Path(folder))
            terminal.until("the first frame", lambda: b"/help" in terminal.seen, SCRIPT_TIMEOUT_S)
            self.assertEqual(terminal.close(), -9)
            self.assertEqual(open_fd_count(), before)

    def test_close_after_fx_was_reaped_returns_its_exit_code(self):
        with tempfile.TemporaryDirectory() as folder:
            before = open_fd_count()
            terminal = agent_capacity.Terminal(str(fake_fx(pathlib.Path(folder), FX_THAT_EXITS)), dict(os.environ), pathlib.Path(folder))
            terminal.process.wait()
            self.assertEqual((terminal.close(), terminal.close()), (3, 3))
            self.assertEqual(open_fd_count(), before)

    def test_quit_kills_an_fx_that_ignores_quit_and_frees_the_terminal(self):
        with tempfile.TemporaryDirectory() as folder:
            before = open_fd_count()
            terminal = agent_capacity.Terminal(str(fake_fx(pathlib.Path(folder), FX_THAT_WAITS)), dict(os.environ), pathlib.Path(folder))
            self.assertEqual(terminal.quit(timeout=0.2), -9)
            self.assertEqual(open_fd_count(), before)


@unittest.skipUnless(sys.platform.startswith("linux"), "the benchmark reads /proc, which only Linux has")
class RunFailureTest(unittest.TestCase):
    def test_a_timed_out_round_writes_measurements_naming_every_missing_token(self):
        with tempfile.TemporaryDirectory() as folder:
            output = pathlib.Path(folder) / "out"
            report = agent_capacity.run(run_args(fake_fx(pathlib.Path(folder), FX_WITHOUT_SUBAGENTS), output, timeout_s=0.5))
            self.assertEqual((report["error"], report["exit_code"], report["completed"]), ("timed out waiting for every subagent's request", -9, False))
            self.assertEqual(report["missing"], ["CAP-1-0: no answer, report, session", "CAP-1-1: no answer, report, session"])
            self.assertEqual([item["phase"] for item in report["samples"]], ["idle"])
            self.assertEqual(json.loads((output / "measurements.json").read_text()), report)

    def test_an_fx_that_ends_early_leaves_its_exit_code_and_no_open_file(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            before = open_fd_count()
            report = agent_capacity.run(run_args(binary, pathlib.Path(folder) / "out", timeout_s=10))
            self.assertEqual(open_fd_count(), before)
            self.assertEqual((report["error"], report["exit_code"], report["completed"]), ("fx ended while waiting for the first frame", 3, False))
            self.assertEqual(json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text()), report)

    def test_a_request_held_when_a_round_times_out_counts_as_unanswered(self):
        with tempfile.TemporaryDirectory() as folder:
            report = agent_capacity.run(run_args(fake_fx(pathlib.Path(folder), FX_WITH_ONE_SUBAGENT), pathlib.Path(folder) / "out", timeout_s=3))
            self.assertEqual(report["error"], "timed out waiting for every subagent's request")
            self.assertEqual(report["missing"], ["CAP-1-0: no answer, report, session", "CAP-1-1: no answer, report, session"])

    def test_a_missing_binary_leaves_no_output_folder_and_no_open_file(self):
        with tempfile.TemporaryDirectory() as folder:
            output = pathlib.Path(folder) / "out"
            before = open_fd_count()
            with self.assertRaises(FileNotFoundError):
                agent_capacity.run(run_args(pathlib.Path(folder) / "missing-fx", output, timeout_s=10))
            self.assertEqual(open_fd_count(), before)
            self.assertFalse(output.exists())


@unittest.skipUnless(sys.platform.startswith("linux"), "the benchmark reads /proc, which only Linux has")
class MainTest(unittest.TestCase):
    def test_a_failed_run_prints_the_table_the_error_and_each_missing_token(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            result = run_script("--binary", str(binary), "--output", f"{folder}/out", "--children", "1", "--rounds", "1")
            self.assertEqual(result.returncode, 1)
            self.assertIn("| round | phase |", result.stdout)
            self.assertIn("completed: False (exit code 3", result.stdout)
            self.assertEqual(result.stderr.splitlines(), ["error: fx ended while waiting for the first frame", "missing: CAP-1-0: no answer, report, session"])

    def test_stderr_names_the_first_missing_tokens_and_measurements_hold_all(self):
        children = agent_capacity.PRINTED_GAPS + 1
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            result = run_script("--binary", str(binary), "--output", f"{folder}/out", "--children", str(children), "--rounds", "1")
            printed = [line for line in result.stderr.splitlines() if line.startswith("missing: ")]
            saved = json.loads((pathlib.Path(folder) / "out" / "measurements.json").read_text())["missing"]
            self.assertEqual((len(printed), len(saved)), (agent_capacity.PRINTED_GAPS, children))
            self.assertEqual(printed, [f"missing: {gap}" for gap in saved[:agent_capacity.PRINTED_GAPS]])

    def test_the_guide_names_how_many_missing_tokens_stderr_shows(self):
        guide = (SCRIPT.parent / "agent-capacity.md").read_text()
        self.assertIn(f"the first {agent_capacity.PRINTED_GAPS} missing tokens", " ".join(guide.split()))

    def test_flags_out_of_range_are_usage_errors(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            for flag, value in (("--children", "0"), ("--children", "-1"), ("--rounds", "0"), ("--timeout", "0"), ("--timeout", "-5"), ("--timeout", "nan"), ("--timeout", "inf")):
                with self.subTest(flag=flag, value=value):
                    result = run_script("--binary", str(binary), "--output", f"{folder}/out", flag, value)
                    self.assertEqual(result.returncode, 2)
                    self.assertIn(f"error: {flag} must be", result.stderr)
                    self.assertFalse((pathlib.Path(folder) / "out").exists())

    def test_an_existing_output_folder_is_a_usage_error(self):
        with tempfile.TemporaryDirectory() as folder:
            binary = fake_fx(pathlib.Path(folder), FX_THAT_EXITS)
            result = run_script("--binary", str(binary), "--output", folder)
            self.assertEqual(result.returncode, 2)
            self.assertIn(f"error: --output {folder} already exists", result.stderr)
            self.assertNotIn("Traceback", result.stderr)


class BenchWorkflowTest(unittest.TestCase):
    def test_the_agent_capacity_job_uploads_the_trace_with_the_measurements(self):
        workflow = (SCRIPT.parent.parent / ".github/workflows/bench.yml").read_text()
        job = workflow.split("\n  agent-capacity:\n", 1)[1].split("\n  shell-command-overhead:\n", 1)[0]
        self.assertIn("${{ runner.temp }}/agent-capacity/measurements.json", job)
        self.assertIn("${{ runner.temp }}/agent-capacity/trace.log", job)


if __name__ == "__main__":
    unittest.main()
