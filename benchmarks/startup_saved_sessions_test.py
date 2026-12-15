#!/usr/bin/env python3

import importlib.util
import json
import os
import pathlib
import tempfile
import unittest

SPEC = importlib.util.spec_from_file_location(
    "startup_saved_sessions", pathlib.Path(__file__).with_name("startup_saved_sessions.py")
)
assert SPEC is not None and SPEC.loader is not None
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)

CRC_FIELD = ',"crc":"'


def payload_of(line: str) -> str:
    """The bytes a line's checksum covers, after checking it as fx does."""
    at = line.rindex(CRC_FIELD)
    payload = line[:at]
    if not line.endswith('"}\n') or int(line[at + len(CRC_FIELD):-3], 16) != bench.crc32c(payload.encode()):
        raise AssertionError(f"not a framed line: {line!r}")
    return payload


class StartupSavedSessionsTest(unittest.TestCase):
    def test_crc32c_matches_the_standard_check_value(self):
        self.assertEqual(bench.crc32c(b"123456789"), 0xE3069283)

    def test_every_index_entry_matches_its_checksummed_log(self):
        with tempfile.TemporaryDirectory() as temp:
            home = pathlib.Path(temp) / "home"
            bench.generate(home, "/Users/example/work", 3)
            root = home / ".fx" / "sessions" / "v2"
            lines = (root / "index.jsonl").read_text().splitlines(keepends=True)
            self.assertEqual(len(lines), 3)
            workspaces = []
            for line in lines:
                entry = json.loads(line)
                payload_of(line)
                log = root / entry["id"] / "log.jsonl"
                for log_line in log.read_text().splitlines(keepends=True):
                    payload_of(log_line)
                stat = os.stat(log)
                self.assertEqual(entry["log"], stat.st_size)
                self.assertEqual(entry["log_mtime"], int(stat.st_mtime) * 1000)
                workspaces.append(entry["workspace"])
            self.assertEqual(workspaces, ["/Users/example/work", bench.OTHER_WORKSPACE, "/Users/example/work"])

    def test_a_non_ascii_workspace_is_written_as_utf8_as_fx_writes_it(self):
        workspace = "/Users/example/wörk"
        field = f'"workspace":"{workspace}",'.encode()
        with tempfile.TemporaryDirectory() as temp:
            home = pathlib.Path(temp) / "home"
            bench.generate(home, workspace, 1)
            root = home / ".fx" / "sessions" / "v2"
            index = (root / "index.jsonl").read_bytes()
            self.assertIn(field, index)
            log = (root / bench.session_id(0) / "log.jsonl").read_bytes()
            self.assertIn(field, log)


if __name__ == "__main__":
    unittest.main()
