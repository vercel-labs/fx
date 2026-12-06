"""Checks that the shards of tests/tla/acp/check.sh --ci cover every config and
driver of --ci exactly once, that a config or driver ci-shards.txt does not name
still runs, that a name in two shards is refused, and that CI runs each shard in
its own job, both required by Build & Test."""

from __future__ import annotations

import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from scripts.tests.workflow_text import workflow_job

ROOT = pathlib.Path(__file__).resolve().parents[2]
ACP = ROOT / "tests" / "tla" / "acp"
CI = ROOT / ".github" / "workflows" / "ci.yml"
ACP_GATE = "if: needs.ci-need.outputs.acp == 'true'"
SHARDS = ("1", "2")


def run(acp: pathlib.Path, *args: str) -> subprocess.CompletedProcess[str]:
    # These calls only list; they start no TLC and no driver.
    return subprocess.run(["sh", str(acp / "check.sh"), *args], capture_output=True, text=True, env={**os.environ, "FXC_LOCAL": "1"})


def listed(acp: pathlib.Path, *args: str) -> list[str]:
    result = run(acp, *args)
    if result.returncode != 0:
        raise AssertionError(f"check.sh {' '.join(args)} exited {result.returncode}: {result.stderr}")
    return result.stdout.splitlines()


def steps(job: str) -> list[str]:
    return re.split(r"^      - ", job, flags=re.MULTILINE)[1:]


def needs(job: str) -> list[str]:
    found = re.search(r"^    needs: \[(.*)\]$", job, re.MULTILINE)
    if found is None:
        raise AssertionError("the job has no needs list")
    return [name.strip() for name in found.group(1).split(",")]


class Copy:
    """A copy of tests/tla/acp/check.sh and ci-shards.txt beside the real
    lib/, with one empty driver.ts for each real driver, so a test can plant a
    config, a driver, or a shard line without touching the tree."""

    def __init__(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        tla = pathlib.Path(self.temp.name) / "tla"
        self.acp = tla / "acp"
        self.acp.mkdir(parents=True)
        shutil.copy(ACP / "check.sh", self.acp / "check.sh")
        shutil.copy(ACP / "ci-shards.txt", self.acp / "ci-shards.txt")
        (tla / "lib").symlink_to(ROOT / "tests" / "tla" / "lib")
        for driver in (ROOT / "tests" / "tla" / "drivers" / "acp").glob("*/driver.ts"):
            self.add_driver(driver.parent.name)

    def add_driver(self, name: str) -> None:
        folder = self.acp.parent / "drivers" / "acp" / name
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "driver.ts").write_text("", encoding="utf-8")

    def add_config(self, line: str) -> None:
        script = self.acp / "check.sh"
        text = script.read_text(encoding="utf-8")
        first = "config_lines() {\ncat <<'EOF'\n"
        self.assert_once(text, first)
        script.write_text(text.replace(first, first + line + "\n"), encoding="utf-8")

    def add_shard_line(self, line: str) -> None:
        with (self.acp / "ci-shards.txt").open("a", encoding="utf-8") as shards:
            shards.write(line + "\n")

    def default_shard(self) -> str:
        text = (self.acp / "ci-shards.txt").read_text(encoding="utf-8")
        return re.search(r"^default (\d+)$", text, re.MULTILINE).group(1)

    @staticmethod
    def assert_once(text: str, part: str) -> None:
        if text.count(part) != 1:
            raise AssertionError(f"check.sh no longer has one {part!r}")

    def close(self) -> None:
        self.temp.cleanup()


class TlaAcpShardsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.copy = Copy()
        self.addCleanup(self.copy.close)

    def test_the_shards_cover_the_ci_list_once(self) -> None:
        full = listed(ACP, "--ci", "--list")
        self.assertTrue(any(line.startswith("config ") for line in full))
        self.assertTrue(any(line.startswith("driver ") for line in full))
        self.assertEqual(len(full), len(set(full)))
        # The comment lines in the config list are not configs.
        self.assertEqual([], [line for line in full if line.startswith("config #")])
        parts = {shard: listed(ACP, "--ci", "--shard", f"{shard}/2", "--list") for shard in SHARDS}
        for shard in SHARDS:
            with self.subTest(shard):
                self.assertTrue(parts[shard])
        self.assertEqual(set(), set(parts["1"]) & set(parts["2"]))
        self.assertEqual(sorted(full), sorted(parts["1"] + parts["2"]))
        assigned = listed(ACP, "--ci", "--list-shards")
        self.assertEqual(sorted(full), sorted(line.split(" ", 1)[1] for line in assigned))
        self.assertEqual(set(SHARDS), {line.split(" ", 1)[0] for line in assigned})

    def test_the_copy_lists_what_the_tree_lists(self) -> None:
        self.assertEqual(listed(ACP, "--ci", "--list-shards"), listed(self.copy.acp, "--ci", "--list-shards"))

    def test_a_config_no_shard_names_runs_in_the_default_shard(self) -> None:
        self.copy.add_config("PlantedSpec planted-config -")
        planted = "config PlantedSpec planted-config"
        default = self.copy.default_shard()
        self.assertIn(planted, listed(self.copy.acp, "--ci", "--list"))
        self.assertIn(f"{default} {planted}", listed(self.copy.acp, "--ci", "--list-shards"))
        for shard in SHARDS:
            with self.subTest(shard):
                self.assertEqual(shard == default, planted in listed(self.copy.acp, "--ci", "--shard", f"{shard}/2", "--list"))

    def test_a_driver_no_shard_names_runs_in_the_default_shard(self) -> None:
        self.copy.add_driver("planted_driver")
        default = self.copy.default_shard()
        self.assertIn(f"{default} driver planted_driver", listed(self.copy.acp, "--ci", "--list-shards"))
        self.assertIn("driver planted_driver", listed(self.copy.acp, "--ci", "--shard", f"{default}/2", "--list"))

    def test_a_name_in_two_shards_is_refused(self) -> None:
        self.copy.add_shard_line("2 spec AcpTakeover")
        for args in (("--ci", "--list-shards"), ("--ci", "--shard", "1/2", "--list"), ("--ci", "--shard", "2/2")):
            with self.subTest(args):
                result = run(self.copy.acp, *args)
                self.assertEqual(2, result.returncode)
                self.assertIn("names spec AcpTakeover in shard 1 and in shard 2", result.stderr)
                self.assertNotIn("logs:", result.stdout)

    def test_a_name_that_runs_nothing_is_refused(self) -> None:
        self.copy.add_shard_line("1 driver no_such_driver")
        result = run(self.copy.acp, "--ci", "--list-shards")
        self.assertEqual(2, result.returncode)
        self.assertIn("names driver no_such_driver, which --ci does not run", result.stderr)

    def test_a_shard_out_of_range_is_refused(self) -> None:
        for shard in ("0/2", "3/2", "1/3", "1", "x/2", ""):
            with self.subTest(shard):
                self.assertEqual(2, run(ACP, "--ci", "--shard", shard, "--list").returncode)
        self.assertEqual(2, run(ACP, "--shard", "1/2", "--list").returncode)


class TlaAcpJobsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = CI.read_text(encoding="utf-8")

    def test_each_shard_has_its_own_job(self) -> None:
        self.assertNotRegex(self.workflow, r"(?m)^  tla-acp:")
        for shard in SHARDS:
            with self.subTest(shard):
                job = workflow_job(self.workflow, f"tla-acp-{shard}")
                self.assertIn(f"    name: TLA+ ACP models and drivers ({shard}/2)\n", job)
                self.assertIn(f'TLA2TOOLS_JAR="$jar" tests/tla/acp/check.sh --ci --shard {shard}/2\n', job)
                self.assertRegex(job, r"(?m)^    timeout-minutes: 45$")

    def test_the_jobs_differ_only_in_the_shard(self) -> None:
        first = workflow_job(self.workflow, "tla-acp-1")
        second = workflow_job(self.workflow, "tla-acp-2")
        # The comment above the second job's header would belong to the first.
        first = re.sub(r"(?m)^  #.*\n", "", first).rstrip()
        second = re.sub(r"(?m)^  #.*\n", "", second).rstrip()
        self.assertEqual(first.replace("(1/2)", "(2/2)").replace("--shard 1/2", "--shard 2/2"), second)

    def test_every_step_waits_for_the_acp_need(self) -> None:
        # The jobs run on every change, so they report success when the change
        # does not need the check, and Build & Test can require them.
        for shard in SHARDS:
            job = workflow_job(self.workflow, f"tla-acp-{shard}")
            self.assertNotRegex(job, r"(?m)^    if: .*acp")
            for step in steps(job):
                with self.subTest(shard=shard, step=step.splitlines()[0]):
                    self.assertIn(ACP_GATE, step)

    def test_build_and_test_requires_both_jobs(self) -> None:
        job = workflow_job(self.workflow, "zig")
        required = needs(job)
        for shard in SHARDS:
            self.assertIn(f"tla-acp-{shard}", required)
        count = re.search(r"length == (\d+) and all\(\.\[\]; \. == \"success\"\)", job)
        self.assertIsNotNone(count)
        self.assertEqual(len(required), int(count.group(1)))


if __name__ == "__main__":
    unittest.main()
