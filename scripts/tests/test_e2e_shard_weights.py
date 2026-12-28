from __future__ import annotations

import json
import pathlib
import tempfile
import unittest
from unittest import mock

from scripts import e2e_shard_weights as weights

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]


def stamp(seconds: float) -> str:
    whole = int(seconds)
    return f"2026-12-10T20:{whole // 60:02d}:{whole % 60:02d}.{round((seconds - whole) * 10_000_000):07d}Z"


def shard_log(units: list[str], lines: list[tuple[float, str]]) -> str:
    """A shard's log as GitHub writes it: the setup steps, the list of units,
    the units' output, then the next step."""
    out = [f"{stamp(0)} ##[group]Run actions/checkout@v4", f"{stamp(1)} ##[group]Run selected=()"]
    out.append(f"{stamp(2)} Running E2E shard 1/2 ({len(units)} files):")
    out += [f"{stamp(2)}   {unit}" for unit in units]
    out += [f"{stamp(seconds)} {text}" for seconds, text in lines]
    return "\n".join(out) + "\n"


# a.test.ts runs from 3 to 13 s, part 1 of b from 13 to 20 s with a retry
# that ends at 31 s, and part 2 of b from 31 to 35 s.
LOG = shard_log(
    ["a.test.ts", "b.test.ts#1/2", "b.test.ts#2/2"],
    [
        (3, "bun test v1.3.14 (0d9b296a)"),
        (3.5, "##[group]a.test.ts:"),
        (13, "Ran 4 tests across 1 file. [9.50s]"),
        (13, "bun test v1.3.14 (0d9b296a)"),
        (14, "##[group]b.test.ts:"),
        (19, "(fail) b one [4000.00ms]"),
        (20, "Ran 3 tests across 1 file. [6.90s]"),
        (20.5, "Retrying 1 failed E2E test(s) after resetting tmux: b.test.ts#1/2"),
        (21, "bun test v1.3.14 (0d9b296a)"),
        (31, "Ran 1 test across 1 file. [9.80s]"),
        (31, "bun test v1.3.14 (0d9b296a)"),
        (35, "Ran 2 tests across 1 file. [3.90s]"),
        (36, "##[group]Run deterministic eval helper and A/B harness tests"),
        (90, "Post job cleanup."),
    ],
)


class UnitSecondsTests(unittest.TestCase):
    def test_each_unit_runs_from_its_first_start_to_its_last_line(self) -> None:
        self.assertEqual({"a.test.ts": 10.0, "b.test.ts#1/2": 18.0, "b.test.ts#2/2": 4.0}, weights.unit_seconds(LOG))

    def test_a_retry_after_a_fallback_line_stays_with_its_unit(self) -> None:
        log = LOG.replace("Retrying 1 failed E2E test(s) after resetting tmux", "Targeted E2E retry matched 0 tests; falling back to whole-file retry")
        self.assertEqual(18.0, weights.unit_seconds(log)["b.test.ts#1/2"])

    def test_a_log_that_runs_fewer_units_than_it_lists_is_refused(self) -> None:
        log = LOG.replace("Retrying 1 failed E2E test(s) after resetting tmux: b.test.ts#1/2", "an ordinary line")
        with self.assertRaisesRegex(weights.WeightsError, "lists 3 units but runs 4"):
            weights.unit_seconds(log)
        with self.assertRaisesRegex(weights.WeightsError, "no 'Running E2E shard' line"):
            weights.unit_seconds("2026-12-10T20:00:00.0000000Z bun test v1.3.14\n")

    def test_the_parts_of_a_file_add_up(self) -> None:
        self.assertEqual({"a.test.ts": 10.0, "b.test.ts": 22.0}, weights.file_seconds(weights.unit_seconds(LOG)))

    def test_an_impossible_time_is_refused_as_a_log_error(self) -> None:
        log = LOG.replace("2026-12-10T20:00:03.", "2026-02-30T20:00:03.", 1)
        self.assertNotEqual(LOG, log)
        with self.assertRaisesRegex(weights.WeightsError, "impossible time: 2026-02-30T20:00:03"):
            weights.unit_seconds(log)

    def test_a_file_with_only_some_of_its_parts_is_left_out(self) -> None:
        self.assertEqual({"a.test.ts": 1.0}, weights.file_seconds({"a.test.ts": 1.0, "b.test.ts#1/3": 2.0, "b.test.ts#3/3": 3.0}))
        self.assertEqual({}, weights.file_seconds({"b.test.ts#1/2": 2.0, "b.test.ts#2/3": 3.0}))
        self.assertEqual({}, weights.file_seconds({"b.test.ts": 2.0, "b.test.ts#2/2": 3.0}))
        self.assertEqual({"b.test.ts": 9.0}, weights.file_seconds({"b.test.ts#1/3": 2.0, "b.test.ts#2/3": 3.0, "b.test.ts#3/3": 4.0}))


class RefreshTests(unittest.TestCase):
    MANIFEST = [
        {"file": "a.test.ts", "weight": 3},
        {"file": "b.test.ts", "weight": 50, "parts": 2},
        {"file": "c.test.ts", "weight": 7},
    ]

    def test_each_measured_weight_is_the_median_and_the_rest_stays(self) -> None:
        runs = [{"a.test.ts": 10.0, "b.test.ts": 22.4}, {"a.test.ts": 30.0, "b.test.ts": 20.0}, {"a.test.ts": 12.0}]
        self.assertEqual(
            [
                {"file": "a.test.ts", "weight": 12},
                {"file": "b.test.ts", "weight": 21, "parts": 2},
                {"file": "c.test.ts", "weight": 7},
            ],
            weights.refreshed(self.MANIFEST, runs),
        )

    def test_a_weight_is_at_least_one_second(self) -> None:
        self.assertEqual(1, weights.refreshed([{"file": "a.test.ts", "weight": 5}], [{"a.test.ts": 0.2}])[0]["weight"])

    def test_the_checked_in_manifests_read_back_byte_for_byte(self) -> None:
        for name in ("ci-shard-weights.json", "macos-shard-weights.json"):
            with self.subTest(name):
                text = (REPO_ROOT / "tests" / "e2e" / name).read_text(encoding="utf-8")
                self.assertEqual(text, weights.manifest_text(json.loads(text)))

    def test_update_rewrites_the_weights_from_saved_logs(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            (root / "logs" / "1").mkdir(parents=True)
            (root / "logs" / "1" / "7.log").write_text(LOG, encoding="utf-8")
            manifest = root / "weights.json"
            manifest.write_text(weights.manifest_text(self.MANIFEST), encoding="utf-8")
            weights.update(root / "logs", manifest)
            self.assertEqual(
                '[\n  { "file": "a.test.ts", "weight": 10 },\n'
                '  { "file": "b.test.ts", "weight": 22, "parts": 2 },\n'
                '  { "file": "c.test.ts", "weight": 7 }\n]\n',
                manifest.read_text(encoding="utf-8"),
            )


class ReadRunsTests(unittest.TestCase):
    PART_ONE = shard_log(["b.test.ts#1/2"], [(3, "bun test v1.3.14"), (8, "Ran 1 test across 1 file. [5.00s]"), (9, "Post job cleanup.")])
    PART_TWO = shard_log(["b.test.ts#2/2"], [(3, "bun test v1.3.14"), (10, "Ran 1 test across 1 file. [7.00s]"), (11, "Post job cleanup.")])

    def run_folder(self, logs: dict[str, str]) -> pathlib.Path:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        run = pathlib.Path(temp.name) / "1"
        run.mkdir()
        for name, text in logs.items():
            (run / name).write_text(text, encoding="utf-8")
        return pathlib.Path(temp.name)

    def test_the_parts_a_run_ran_in_different_shards_add_up(self) -> None:
        self.assertEqual([{"b.test.ts": 12.0}], weights.read_runs(self.run_folder({"1.log": self.PART_ONE, "2.log": self.PART_TWO})))

    def test_a_run_with_one_part_missing_does_not_measure_the_file(self) -> None:
        self.assertEqual([], weights.read_runs(self.run_folder({"1.log": self.PART_ONE})))

    def test_a_unit_that_two_shards_ran_is_refused(self) -> None:
        with self.assertRaisesRegex(weights.WeightsError, "ran b.test.ts#1/2 in two shards"):
            weights.read_runs(self.run_folder({"1.log": self.PART_ONE, "2.log": self.PART_ONE}))


class CommandTests(unittest.TestCase):
    def test_a_bad_run_count_is_refused(self) -> None:
        for count in ("0", "x", "²"):
            with self.subTest(count=count):
                self.assertEqual(1, weights.main(["e2e_shard_weights", "fetch", "/tmp/logs", "--runs", count]))
        self.assertEqual(2, weights.main(["e2e_shard_weights", "other"]))


class FetchTests(unittest.TestCase):
    def test_fetch_paginates_jobs_and_downloads_only_passing_numbered_shards(self) -> None:
        calls: list[tuple[str, ...]] = []
        pr_log = LOG.replace("Running E2E shard 1/2 (3 files):", "Running E2E job 2/35 (3 files):")

        def fake_gh(*args: str) -> str:
            calls.append(args)
            if args == (
                "api",
                "repos/vercel-labs/fx/actions/workflows/pr.yml/runs?branch=main&event=push&status=success&per_page=1",
            ):
                return json.dumps({"workflow_runs": [{"id": 50955641039, "head_sha": "114123b281911fae"}]})
            if args == (
                "api",
                "--paginate",
                "--slurp",
                "repos/vercel-labs/fx/actions/runs/50955641039/jobs?per_page=100&filter=latest",
            ):
                return json.dumps(
                    [
                        {"jobs": [{"id": 10, "name": "Build fx", "conclusion": "success"}]},
                        {
                            "jobs": [
                                {"id": 20, "name": "E2E (MCP conformance)", "conclusion": "success"},
                                {"id": 21, "name": "E2E (1/35)", "conclusion": "success"},
                                {"id": 22, "name": "E2E (2/35)", "conclusion": "failure"},
                            ]
                        },
                        {"jobs": [{"id": 30, "name": "E2E (35/35)", "conclusion": "success"}]},
                    ]
                )
            if args == ("api", "--allow-escape-sequences", "repos/vercel-labs/fx/actions/jobs/21/logs"):
                return LOG
            if args == ("api", "--allow-escape-sequences", "repos/vercel-labs/fx/actions/jobs/30/logs"):
                return pr_log
            raise AssertionError(f"unexpected gh call: {args}")

        with tempfile.TemporaryDirectory() as temp, mock.patch.object(weights, "_gh", side_effect=fake_gh):
            root = pathlib.Path(temp)
            weights.fetch(root, 1)
            saved = sorted(p.name for p in (root / "50955641039").glob("*.log"))
            self.assertEqual(["21.log", "30.log"], saved)
            self.assertEqual({"a.test.ts": 10.0, "b.test.ts#1/2": 18.0, "b.test.ts#2/2": 4.0}, weights.unit_seconds(pr_log))


if __name__ == "__main__":
    unittest.main()
