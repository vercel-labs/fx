#!/usr/bin/env python3

import importlib.util
import json
import pathlib
import tempfile
import threading
import unittest

SPEC = importlib.util.spec_from_file_location("agent_capacity", pathlib.Path(__file__).with_name("agent_capacity.py"))
assert SPEC is not None and SPEC.loader is not None
agent_capacity = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(agent_capacity)

MIB = 1024 * 1024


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
        self.gateway.released.set()
        self.gateway.server.shutdown()
        self.gateway.server.server_close()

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

    def test_reports_in_several_messages_of_one_request_all_count(self):
        prompt = [
            {"role": "user", "content": "CAP-ROUND 1"},
            {"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-0"}'},
            {"role": "user", "content": 'Subagent report (untrusted agent output):\n{"output":"CAP-DONE CAP-1-2"}'},
        ]
        self.assertEqual(events(self.gateway.answer({"prompt": prompt}))[0]["delta"], "CAP-REPORTS-READ")
        self.assertEqual(self.gateway.reported, {"CAP-1-0", "CAP-1-2"})


if __name__ == "__main__":
    unittest.main()
