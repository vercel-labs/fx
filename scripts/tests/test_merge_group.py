"""The merge queue waits for every required check on its merge_group run, so
each workflow that reports one must run on that event."""

from __future__ import annotations

import pathlib
import re
import unittest

WORKFLOWS = pathlib.Path(__file__).resolve().parents[2] / ".github" / "workflows"

# The checks branch protection requires on main, and the workflow that reports
# each one.
REQUIRED_CHECKS = {
    "Shellcheck": "ci.yml",
    "Build & Test": "ci.yml",
    "E2E (deterministic)": "ci.yml",
    "Startup Latency": "bench.yml",
    "macOS arm64": "macos.yml",
}


def triggers(workflow: str) -> set[str]:
    block = re.search(r"^on:\n(.*?)(?=^[\"']?[A-Za-z_]|\Z)", workflow, re.MULTILINE | re.DOTALL)
    if block is None:
        raise AssertionError("the workflow has no on: block")
    return set(re.findall(r"^  ([a-z_]+):", block.group(1), re.MULTILINE))


def job_names(workflow: str) -> set[str]:
    names = set()
    for raw in re.findall(r"^    name: (.+)$", workflow, re.MULTILINE):
        names.add(raw.strip().strip("'\""))
        # A name chosen by an expression lists its literal choices.
        names.update(re.findall(r"'([^']+)'", raw))
    return names


class MergeGroupTests(unittest.TestCase):
    def test_every_required_check_runs_on_merge_group(self) -> None:
        for check, file in REQUIRED_CHECKS.items():
            with self.subTest(check):
                workflow = (WORKFLOWS / file).read_text(encoding="utf-8")
                self.assertIn(check, job_names(workflow))
                self.assertIn("merge_group", triggers(workflow))

    def test_the_trigger_reader_sees_a_missing_merge_group(self) -> None:
        self.assertEqual({"pull_request", "push"}, triggers("on:\n  pull_request:\n  push:\n    branches: [main]\njobs:\n"))


if __name__ == "__main__":
    unittest.main()
