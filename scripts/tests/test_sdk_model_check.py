"""Checks that the SDK durable model check's parts cover every libfx driver
once, that CI runs every part, and that Build & Test still requires them."""

from __future__ import annotations

import pathlib
import re
import subprocess
import unittest

from scripts.tests.workflow_text import workflow_job

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "sdk-model-check.sh"
CI = ROOT / ".github" / "workflows" / "ci.yml"
PR = ROOT / ".github" / "workflows" / "pr.yml"
LIBFX_GATE = "if: needs.ci-need.outputs.libfx == 'true'"


def parts() -> list[tuple[str, str]]:
    listed = subprocess.run([str(SCRIPT), "--list"], cwd=ROOT, capture_output=True, text=True, check=True)
    return [tuple(line.split("\t", 1)) for line in listed.stdout.splitlines()]


def shards() -> list[tuple[str, str]]:
    listed = subprocess.run([str(SCRIPT), "--list-shards"], cwd=ROOT, capture_output=True, text=True, check=True)
    return [tuple(line.split("\t", 1)) for line in listed.stdout.splitlines()]


def steps(job: str) -> list[str]:
    return re.split(r"^      - ", job, flags=re.MULTILINE)[1:]


def needs(job: str) -> list[str]:
    found = re.search(r"^    needs: \[(.*)\]$", job, re.MULTILINE)
    if found is None:
        raise AssertionError("the job has no needs list")
    return [name.strip() for name in found.group(1).split(",")]


class SdkModelCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = CI.read_text(encoding="utf-8")

    def test_every_command_is_in_exactly_one_part(self) -> None:
        listed = parts()
        commands = [command for _, command in listed]
        self.assertEqual(len(commands), len(set(commands)))
        self.assertEqual({"1", "2", "3", "4"}, {part for part, _ in listed})

    def test_every_libfx_driver_runs_in_a_part(self) -> None:
        drivers = sorted(path.relative_to(ROOT).as_posix() for path in (ROOT / "tests/tla/drivers").glob("drive*.mjs"))
        drivers += ["tests/tla/drivers/sdk/ui-order.ts", "tests/tla/drivers/sdk/id-retention.ts"]
        commands = [command for _, command in parts()]
        for driver in drivers:
            with self.subTest(driver):
                self.assertTrue(any(command.split()[1] == driver for command in commands))

    def test_ci_runs_every_part(self) -> None:
        job = workflow_job(self.workflow, "sdk-model")
        matrix = re.search(r"^        part: \[(.*)\]$", job, re.MULTILINE)
        self.assertIsNotNone(matrix)
        self.assertEqual(sorted({part for part, _ in parts()}), sorted(p.strip() for p in matrix.group(1).split(",")))
        self.assertIn('scripts/sdk-model-check.sh "$PART"', job)

    def test_every_step_of_a_part_waits_for_the_libfx_need(self) -> None:
        # The job itself runs on every change, so it reports success when the
        # change does not need the check, and Build & Test can require it.
        job = workflow_job(self.workflow, "sdk-model")
        self.assertNotRegex(job, r"(?m)^    if: .*libfx")
        for step in steps(job):
            with self.subTest(step.splitlines()[0]):
                self.assertIn(LIBFX_GATE, step)

    def test_the_bun_job_no_longer_runs_the_model_check(self) -> None:
        job = workflow_job(self.workflow, "sdk-bun")
        self.assertNotIn("tests/tla/sdk/check.sh", job)
        self.assertNotIn("tests/tla/drivers/drive", job)

    def test_a_job_that_waits_for_ci_need_reads_it(self) -> None:
        # Waiting for ci-need only makes sense for a job that reads its
        # outputs; sdk-bun kept the wait after its model step moved out.
        for name in ("sdk-bun", "sdk-model"):
            with self.subTest(name):
                job = workflow_job(self.workflow, name)
                self.assertEqual("ci-need" in needs(job), "needs.ci-need." in job)

    def test_build_and_test_requires_every_part(self) -> None:
        job = workflow_job(self.workflow, "zig")
        required = needs(job)
        self.assertIn("sdk-model", required)
        self.assertIn("sdk-bun", required)
        count = re.search(r"length == (\d+) and all\(\.\[\]; \. == \"success\"\)", job)
        self.assertIsNotNone(count)
        self.assertEqual(len(required), int(count.group(1)))

    def test_a_part_out_of_range_is_refused(self) -> None:
        for argument in ("0", "5", "x"):
            with self.subTest(argument):
                result = subprocess.run([str(SCRIPT), argument], cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(2, result.returncode)

    def test_shards_cover_every_command_once_and_pr_runs_every_shard(self) -> None:
        part_commands = [command for _, command in parts()]
        shard_entries = shards()
        shard_commands = [command for _, command in shard_entries]
        self.assertEqual(part_commands, shard_commands)
        expected_shards = {str(index) for index in range(1, 11)}
        self.assertEqual(expected_shards, {shard for shard, _ in shard_entries})

        pr_workflow = PR.read_text(encoding="utf-8")
        tlc_job = workflow_job(pr_workflow, "sdk-model-tlc")
        self.assertIn("tests/tla/sdk/check.sh", tlc_job)
        self.assertIn("name: sdk-model-graphs", tlc_job)

        pr_job = workflow_job(pr_workflow, "sdk-model")
        matrix = re.search(r"^        shard: \[(.*)\]$", pr_job, re.MULTILINE)
        self.assertIsNotNone(matrix)
        self.assertEqual(sorted(expected_shards), sorted(s.strip() for s in matrix.group(1).split(",")))
        self.assertIn('scripts/sdk-model-check.sh --shard "$SHARD"', pr_job)

    def test_a_shard_out_of_range_is_refused(self) -> None:
        for argument in ("0", "11", "x"):
            with self.subTest(argument):
                result = subprocess.run([str(SCRIPT), "--shard", argument], cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(2, result.returncode)


if __name__ == "__main__":
    unittest.main()
