"""Checks that .github/workflows/ci.yml runs every command that
scripts/ci_check_inventory.json pins, once, in a job its required checks need,
on the same events, and that each kind of silent drop is caught."""

from __future__ import annotations

import json
import re
import unittest

from scripts import ci_check_inventory as inventory
from scripts.tests.workflow_text import workflow_job, workflow_job_span, workflow_step


def workflow() -> str:
    return inventory.CI.read_text(encoding="utf-8")


def pinned() -> dict:
    return json.loads(inventory.INVENTORY.read_text(encoding="utf-8"))


def cut_step(text: str, name: str) -> tuple[str, str]:
    """`text` without the step named `name`, and that step's text."""
    line = f"      - name: {name}\n"
    assert text.count(line) == 1, name
    start = text.index(line)
    end = start + len(line) + len(workflow_step(text, line))
    return text[:start] + text[end:], text[start:end]


def insert_step(text: str, job: str, step: str) -> str:
    """`text` with `step` as the first step of `job`."""
    start, end = workflow_job_span(text, job)
    steps = text.index("    steps:\n", start, end) + len("    steps:\n")
    return text[:steps] + step + text[steps:]


def replace_once(text: str, old: str, new: str) -> str:
    """`text` with its one `old` replaced, so a plant whose pattern ci.yml
    no longer has fails instead of planting nothing."""
    assert text.count(old) == 1, f"{text.count(old)} matches for {old!r}"
    return text.replace(old, new, 1)


def add_step_line(text: str, name: str, line: str) -> str:
    """`text` with `line` added to the step named `name`, after its name."""
    name_line = f"      - name: {name}\n"
    return replace_once(text, name_line, name_line + line)


class InventoryTests(unittest.TestCase):
    def test_ci_yml_runs_every_pinned_command_once(self) -> None:
        self.assertEqual([], inventory.problems(workflow(), pinned()))

    def test_the_inventory_file_is_the_one_write_makes(self) -> None:
        self.assertEqual(inventory.inventory_text(inventory.inventory(workflow())), inventory.INVENTORY.read_text(encoding="utf-8"))

    def test_the_inventory_reads_every_run_step(self) -> None:
        # Each step with a run command, inline or as a block, is in the list.
        runs = len(re.findall(r"(?m)^(?:      - |        )run:", workflow()))
        self.assertGreater(runs, 100)
        self.assertEqual(runs, len(pinned()["steps"]))

    def test_only_the_live_acp_suite_and_informational_steps_are_outside_every_required_check(self) -> None:
        outside = [step for step in pinned()["steps"] if not step["required_by"]]
        self.assertEqual({"e2e_acp_live"}, {step["job"] for step in outside if step["job"] != "sdk-package-guards"})
        # A step that may fail without failing its job checks nothing.
        informational = [(step["job"], step["step"]) for step in outside if step["job"] != "e2e_acp_live"]
        self.assertEqual([("sdk-package-guards", "Report code size per area")], informational)

    def test_a_step_that_may_continue_on_error_counts_for_no_required_check(self) -> None:
        for step in pinned()["steps"]:
            if inventory.may_continue(step["continue_on_error"]) or inventory.may_continue(step["job_continue_on_error"]):
                self.assertEqual([], step["required_by"], step["step"])
        report = next(step for step in pinned()["steps"] if step["step"] == "Report code size per area")
        self.assertEqual("true", report["continue_on_error"])


class PlantedBugTests(unittest.TestCase):
    """Each change below would drop or skip a check without failing any job."""

    def assert_caught(self, broken: str, expected: str) -> None:
        found = inventory.problems(broken, pinned())
        self.assertTrue(any(expected in problem for problem in found), found)

    def test_a_deleted_step_is_caught(self) -> None:
        broken, _ = cut_step(workflow(), "Model-check request recovery")
        self.assert_caught(broken, "checks-recovery-model: Model-check request recovery no longer runs")

    def test_a_step_moved_to_a_job_no_required_check_needs_is_caught(self) -> None:
        text, step = cut_step(workflow(), "Check CLI shape")
        broken = insert_step(text, "e2e_acp_live", step)
        self.assert_caught(broken, "checks: Check CLI shape changed its job, job_if, required_by, now e2e_acp_live: Check CLI shape required by []")

    def test_an_if_that_skips_a_step_on_push_is_caught(self) -> None:
        broken = add_step_line(workflow(), "Check fx for deprecated Zig declarations", "        if: ${{ github.event_name != 'push' }}\n")
        self.assert_caught(broken, "checks: Check fx for deprecated Zig declarations changed its if")

    def test_an_if_on_the_job_is_caught(self) -> None:
        broken = replace_once(workflow(), "  checks:\n    name: Checks and script tests\n", "  checks:\n    name: Checks and script tests\n    if: ${{ github.event_name != 'push' }}\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its job_if")

    def test_a_job_dropped_from_build_and_test_is_caught(self) -> None:
        broken = replace_once(replace_once(workflow(), " checks-models,", ""), "length == 23 and", "length == 22 and")
        self.assert_caught(broken, "checks-models: Walk the compaction row's number along its model changed its required_by")

    def test_a_weakened_command_is_caught(self) -> None:
        line = "        run: python3 -m scripts.check_cli_shape\n"
        broken = replace_once(workflow(), line, line.rstrip("\n") + " || true\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its run")

    def test_a_step_that_runs_twice_is_caught(self) -> None:
        text = workflow()
        _, step = cut_step(text, "Check CLI shape")
        broken = insert_step(text, "checks", step)
        self.assert_caught(broken, "checks: Check CLI shape is listed 1 times and runs 2 times, not once")

    def test_a_dropped_event_is_caught(self) -> None:
        broken = replace_once(workflow(), "\n  merge_group:\n", "\n")
        self.assert_caught(broken, "ci.yml runs on ['pull_request', 'push', 'workflow_call', 'workflow_dispatch']")

    def test_continue_on_error_on_a_step_is_caught(self) -> None:
        broken = add_step_line(workflow(), "Check CLI shape", "        continue-on-error: true\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its continue_on_error, required_by, now checks: Check CLI shape required by []")

    def test_continue_on_error_on_a_job_is_caught(self) -> None:
        broken = replace_once(workflow(), "  checks:\n    name: Checks and script tests\n", "  checks:\n    name: Checks and script tests\n    continue-on-error: true\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its job_continue_on_error, required_by, now checks: Check CLI shape required by []")

    def test_continue_on_error_as_an_expression_is_caught(self) -> None:
        broken = add_step_line(workflow(), "Check CLI shape", "        continue-on-error: ${{ github.event_name == 'push' }}\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its continue_on_error, required_by")

    def test_a_changed_working_directory_is_caught(self) -> None:
        broken = replace_once(workflow(), "      - name: Run deterministic E2E shard\n        working-directory: tests/e2e\n", "      - name: Run deterministic E2E shard\n        working-directory: tests/e2e/fixtures\n")
        self.assert_caught(broken, "Run deterministic E2E shard changed its working_directory")

    def test_a_changed_shell_is_caught(self) -> None:
        broken = add_step_line(workflow(), "Check CLI shape", "        shell: bash +e {0}\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its shell")

    def test_a_quoted_if_is_caught(self) -> None:
        broken = add_step_line(workflow(), "Check CLI shape", "        'if': ${{ github.event_name != 'push' }}\n")
        self.assert_caught(broken, "checks: Check CLI shape changed its if")
        broken = add_step_line(workflow(), "Check CLI shape", '        "if": false\n')
        self.assert_caught(broken, "checks: Check CLI shape changed its if")

    def test_a_listed_step_with_no_job_is_caught(self) -> None:
        listed = pinned()
        listed["steps"].append({**listed["steps"][0], "step": "A check that was never written"})
        found = inventory.problems(workflow(), listed)
        self.assertIn(f"{listed['steps'][0]['job']}: A check that was never written no longer runs", found)

    def test_a_plant_goes_into_the_job_inside_jobs(self) -> None:
        # The deep review of #5903: a job's name outside `jobs:` took the plant.
        decoy = "env:\n  checks:\n    steps:\n      - run: decoy\n"
        text = f"on: push\n{decoy}jobs:\n  checks:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: real\n"
        planted = insert_step(text, "checks", "      - run: planted\n")
        self.assertIn(decoy, planted)
        self.assertEqual("    runs-on: ubuntu-24.04\n    steps:\n      - run: planted\n      - run: real\n", workflow_job(planted, "checks"))


class ReadingTests(unittest.TestCase):
    def test_a_block_command_loses_only_its_indent(self) -> None:
        step = "name: Run\n        run: |\n          one\n\n            two\n        env:\n          A: b\n"
        self.assertEqual("one\n\n  two", inventory._run(step))
        self.assertEqual("make test", inventory._run("name: Run\n        run: make test\n"))
        self.assertIsNone(inventory._run("uses: actions/checkout@v4\n"))

    def test_a_key_is_read_bare_or_quoted(self) -> None:
        for line in ("        if: a == b\n", "        'if': a == b\n", '        "if": a == b\n'):
            self.assertEqual("a == b", inventory._step_key("name: x\n" + line, "if"), line)
        self.assertEqual("true", inventory._job_key("    'continue-on-error': true\n", "continue-on-error"))
        self.assertEqual("make", inventory._run('name: x\n        "run": make\n'))

    def test_only_unset_or_false_continue_on_error_fails_its_job(self) -> None:
        for value in ("", "false", "False"):
            self.assertFalse(inventory.may_continue(value), value)
        for value in ("true", "${{ always() }}", "yes"):
            self.assertTrue(inventory.may_continue(value), value)

    def test_needs_reads_a_list_and_a_single_job(self) -> None:
        self.assertEqual(["a", "b"], inventory._needs("    needs: [a, b]\n"))
        self.assertEqual(["build"], inventory._needs("    needs: build\n"))
        self.assertEqual([], inventory._needs("    runs-on: ubuntu-24.04\n"))

    def test_a_job_counts_for_each_required_check_that_reaches_it(self) -> None:
        covered = inventory.required_by(workflow())
        self.assertEqual(["Build & Test", "E2E (deterministic)"], covered["build"])
        self.assertEqual(["E2E (deterministic)"], covered["e2e_mode"])
        self.assertEqual(["Shellcheck"], covered["lint-scripts"])


if __name__ == "__main__":
    unittest.main()
