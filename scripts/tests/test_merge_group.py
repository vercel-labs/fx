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


def job_condition(workflow: str, check: str) -> str:
    """Returns the `if:` of the job that reports `check`, or "" when it has
    none."""
    jobs = re.split(r"^  (?=[A-Za-z0-9_-]+:\n)", workflow.split("\njobs:\n", 1)[1], flags=re.MULTILINE)
    for job in jobs:
        names = job_names("\n" + job)
        if check in names:
            condition = re.search(r"^    if: (.+)$", job, re.MULTILINE)
            return condition.group(1) if condition else ""
    raise AssertionError(f"no job reports {check}")


def cancels_in_progress(workflow: str, event: str, dev_gate: bool = False) -> bool:
    """Evaluates the workflow's top-level `cancel-in-progress` for one event.
    It reads `true`, `false`, or an expression over `github.event_name` and
    `inputs.dev_gate` built from `!`, `&&`, `||`, `==`, `!=`, brackets, and
    quoted strings, and compares strings without regard to case, as GitHub
    does. It does not coerce types, so it refuses anything else: a `''`
    escape, a `!` before an operator, a malformed expression, or a result that
    is not a boolean."""
    block = re.search(r"^concurrency:\n((?:[ \t].*\n|\n)*)", workflow, re.MULTILINE)
    if block is None:
        raise AssertionError("the workflow has no top-level concurrency")
    value = re.search(r"^  cancel-in-progress: (.+)$", block.group(1), re.MULTILINE)
    if value is None:
        raise AssertionError("the workflow's concurrency has no cancel-in-progress")
    text = value.group(1).strip()
    expression = re.fullmatch(r"\$\{\{(.*)\}\}", text)
    source = expression.group(1) if expression else text
    names = {"github.event_name": repr(event.lower()), "inputs.dev_gate": repr(dev_gate), "true": "True", "false": "False"}
    tokens = re.findall(r"'(?:[^']|'')*'|[A-Za-z_][A-Za-z0-9_.]*|&&|\|\||==|!=|!|\(|\)|\S", source)
    words = {"&&": " and ", "||": " or ", "!": " not ", "==": "==", "!=": "!=", "(": "(", ")": ")"}
    python = []
    for index, token in enumerate(tokens):
        if token == "!" and (index + 1 == len(tokens) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.]*|\(|!", tokens[index + 1])):
            raise AssertionError("cancel-in-progress puts ! before an operator, which this test does not read")
        if token.startswith("'"):
            if "''" in token[1:-1]:
                raise AssertionError("cancel-in-progress has a '' escape, which this test does not read")
            python.append(repr(token[1:-1].lower()))
        elif token in words:
            python.append(words[token])
        elif token in names:
            python.append(names[token])
        else:
            raise AssertionError(f"cancel-in-progress uses {token!r}, which this test does not read")
    try:
        result = eval("".join(python), {"__builtins__": {}}, {})
    except (SyntaxError, NameError, TypeError) as error:
        raise AssertionError(f"cancel-in-progress is not an expression this test reads: {text}") from error
    if not isinstance(result, bool):
        raise AssertionError(f"cancel-in-progress does not give a boolean: {text}")
    return result


class MergeGroupTests(unittest.TestCase):
    def test_every_required_check_runs_on_merge_group(self) -> None:
        for check, file in REQUIRED_CHECKS.items():
            with self.subTest(check):
                workflow = (WORKFLOWS / file).read_text(encoding="utf-8")
                self.assertIn(check, job_names(workflow))
                self.assertIn("merge_group", triggers(workflow))

    def test_no_required_check_skips_by_event(self) -> None:
        # GitHub counts a skipped required check as passed, so a required job
        # whose `if:` depends on the event would pass a queue run unchecked.
        # The aggregate jobs fail on their own when a job they need is skipped.
        for check, file in REQUIRED_CHECKS.items():
            with self.subTest(check):
                workflow = (WORKFLOWS / file).read_text(encoding="utf-8")
                self.assertNotIn("event_name", job_condition(workflow, check))

    def test_the_condition_reader_sees_an_event_condition(self) -> None:
        workflow = "on:\n  merge_group:\njobs:\n  lint:\n    name: Shellcheck\n    if: github.event_name != 'merge_group'\n    runs-on: x\n"
        self.assertIn("event_name", job_condition(workflow, "Shellcheck"))

    def test_the_trigger_reader_sees_a_missing_merge_group(self) -> None:
        self.assertEqual({"pull_request", "push"}, triggers("on:\n  pull_request:\n  push:\n    branches: [main]\njobs:\n"))


    def test_a_queue_run_cancels_an_older_run_on_its_ref(self) -> None:
        # The queue builds an entry again on the same base after an entry
        # ahead of it leaves, and the new run gets the same ref. Without a
        # cancel, it waits in the concurrency group until the old run for the
        # abandoned commit ends.
        for file in sorted(set(REQUIRED_CHECKS.values())):
            with self.subTest(file):
                workflow = (WORKFLOWS / file).read_text(encoding="utf-8")
                self.assertTrue(cancels_in_progress(workflow, "merge_group"))

    def test_a_push_to_main_still_waits_for_the_running_ci(self) -> None:
        workflow = (WORKFLOWS / "ci.yml").read_text(encoding="utf-8")
        self.assertFalse(cancels_in_progress(workflow, "push"))
        self.assertTrue(cancels_in_progress(workflow, "pull_request"))
        self.assertFalse(cancels_in_progress(workflow, "merge_group", dev_gate=True))

    def test_the_cancel_reader_evaluates_each_form(self) -> None:
        def workflow(value: str) -> str:
            return f"concurrency:\n  group: g\n  cancel-in-progress: {value}\n\njobs:\n"
        self.assertTrue(cancels_in_progress(workflow("true"), "push"))
        self.assertFalse(cancels_in_progress(workflow("false"), "merge_group"))
        only_pr = workflow("${{ !inputs.dev_gate && github.event_name == 'pull_request' }}")
        self.assertFalse(cancels_in_progress(only_pr, "merge_group"))
        self.assertTrue(cancels_in_progress(only_pr, "pull_request"))
        self.assertFalse(cancels_in_progress(only_pr, "pull_request", dev_gate=True))
        with self.assertRaises(AssertionError):
            cancels_in_progress(workflow("${{ github.ref == 'x' }}"), "push")
        # GitHub compares strings without regard to case.
        self.assertTrue(cancels_in_progress(workflow("${{ github.event_name == 'MERGE_GROUP' }}"), "merge_group"))
        for unread in ("${{ () }}", "${{ github.event_name == 'it''s' }}", "${{ ! == 'x' }}", "${{ 'merge_group' }}", "${{ github.event_name == }}"):
            with self.subTest(unread):
                with self.assertRaises(AssertionError):
                    cancels_in_progress(workflow(unread), "merge_group")

if __name__ == "__main__":
    unittest.main()
