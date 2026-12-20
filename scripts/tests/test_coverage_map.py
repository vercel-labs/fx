"""Tests for scripts/coverage_map.py: the recorded files, the addresses'
source files, and the merge of parts."""

from __future__ import annotations

import pathlib
import struct
import tempfile
import unittest

from scripts import coverage_map


class RecordedTests(unittest.TestCase):
    def folder(self) -> pathlib.Path:
        return pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_reads_the_written_addresses_of_a_sparse_file(self) -> None:
        folder = self.folder()
        path = folder / "41.cov"
        with open(path, "wb") as file:
            file.truncate(8 * (1 << 20))
            file.seek(8 * 3)
            file.write(struct.pack("<Q", 0x401000))
            file.seek(8 * 900_000)
            file.write(struct.pack("<QQ", 0x402000, 0))
        self.assertEqual(coverage_map.recorded_addresses(path), {0x401000, 0x402000})

    def test_collect_joins_every_process_and_empties_the_folder(self) -> None:
        folder = self.folder()
        (folder / "1.cov").write_bytes(struct.pack("<QQ", 0x10, 0x20))
        (folder / "2.cov").write_bytes(struct.pack("<QQ", 0x20, 0x30))
        (folder / "notes.txt").write_text("kept")
        self.assertEqual(coverage_map.collect(folder), {0x10, 0x20, 0x30})
        self.assertEqual(sorted(path.name for path in folder.iterdir()), ["notes.txt"])


class SourceFileTests(unittest.TestCase):
    def test_every_inlined_frame_under_src_counts(self) -> None:
        output = "\n".join(
            [
                "0x0000000000401000",
                "/work/fx/src/core/shared/io.zig:12",
                "/work/fx/src/core/session/session.zig:40 (discriminator 2)",
                "/opt/zig/lib/std/debug.zig:511",
                "0x0000000000402000",
                "??:0",
            ]
        )
        self.assertEqual(
            coverage_map.source_files(output, "/work/fx"),
            {0x401000: {"src/core/shared/io.zig", "src/core/session/session.zig"}, 0x402000: set()},
        )


class CheckTests(unittest.TestCase):
    def test_an_end_to_end_check_runs_its_file_with_bun(self) -> None:
        command, cwd = coverage_map.check_command("e2e:doctor.test.ts")
        self.assertEqual(command, ["bun", "test", "doctor.test.ts"])
        self.assertEqual(cwd, coverage_map.REPO_ROOT / "tests" / "e2e")

    def test_an_unknown_check_is_refused(self) -> None:
        for check in ("tla:mcp", "e2e:../x.test.ts", "e2e:helper.ts"):
            with self.assertRaises(coverage_map.MapError, msg=check):
                coverage_map.check_command(check)


class PlanTests(unittest.TestCase):
    def test_every_file_runs_whole_once(self) -> None:
        manifest = [{"file": "a.test.ts", "weight": 800}, {"file": "b.test.ts", "weight": 900, "parts": 3}, {"file": "c.test.ts", "weight": 100}]
        jobs = coverage_map.plan(manifest, ["a.test.ts", "b.test.ts", "c.test.ts"], 900)
        self.assertEqual(sorted(check for job in jobs for check in job), ["e2e:a.test.ts", "e2e:b.test.ts", "e2e:c.test.ts"])
        self.assertEqual(len(jobs), 2)

    def test_a_file_with_no_run_time_is_an_error(self) -> None:
        with self.assertRaises(coverage_map.MapError):
            coverage_map.plan([], ["new.test.ts"], 900)


class MergeTests(unittest.TestCase):
    def test_parts_join_into_one_map(self) -> None:
        merged = coverage_map.merge(
            [
                {"version": 1, "checks": {"e2e:b.test.ts": ["src/b.zig"]}, "failed": ["e2e:b.test.ts"]},
                {"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig"]}, "failed": []},
            ]
        )
        self.assertEqual(merged, {"version": 1, "checks": {"e2e:a.test.ts": ["src/a.zig"], "e2e:b.test.ts": ["src/b.zig"]}, "failed": ["e2e:b.test.ts"]})

    def test_a_check_in_two_parts_is_refused(self) -> None:
        part = {"version": 1, "checks": {"e2e:a.test.ts": []}}
        with self.assertRaises(coverage_map.MapError):
            coverage_map.merge([part, part])


if __name__ == "__main__":
    unittest.main()
