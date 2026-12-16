"""The merge queue waits for every required check on its merge_group run, so
each workflow that reports one must run on that event."""

from __future__ import annotations

import pathlib
import re
import unittest

from scripts.tests.workflow_text import key_value, top_level_block, trigger_blocks, workflow_jobs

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
    """The triggers of the workflow's `on:` block, read from whole header
    lines. A trigger written another way raises."""
    return set(trigger_blocks(workflow))


def reported_names(job: str) -> set[str]:
    """The check names that a job body reports: its own `name:`, read with
    key_value, so a comment is never part of it, and the literal choices of a
    name chosen by an expression. A job with no name reports none here."""
    name = key_value(job, "    ", "name")
    if not name:
        return set()
    return {name.strip("'\""), *re.findall(r"'([^']+)'", name)}


def job_names(workflow: str) -> set[str]:
    """The check names that the jobs of the workflow's jobs: block report,
    read with workflow_jobs."""
    return {name for job in workflow_jobs(workflow).values() for name in reported_names(job)}


def job_condition(workflow: str, check: str) -> str:
    """Returns the `if:` of the job that reports `check`, or "" when it has
    none. Jobs are read with workflow_jobs, so a job header with a comment
    after it starts a job of its own, and the `if:` with key_value, so a
    comment is never part of it."""
    for job in workflow_jobs(workflow).values():
        if check in reported_names(job):
            return key_value(job, "    ", "if") or ""
    raise AssertionError(f"no job reports {check}")


def concurrency_group(workflow: str) -> str | None:
    """The `group:` of the workflow's top-level `concurrency:` block, or None
    when it has no such block or group. The block is read with
    top_level_block, so a header with a comment after it is read as one, and
    a line that starts with the key but is no whole header raises. The group
    is read with key_value, so a comment is never part of it."""
    if re.search(r"(?m)^concurrency:", workflow) is None:
        return None
    return key_value(top_level_block(workflow, "concurrency"), "  ", "group") or None


def cancels_in_progress(workflow: str, event: str, dev_gate: bool = False) -> bool:
    """Evaluates the workflow's top-level `cancel-in-progress` for one event.
    GitHub reads only `true`, `false`, or one `${{ }}` expression there. This
    reads expressions over `github.event_name` and `inputs.dev_gate` built
    from `!`, `&&`, `||`, `==`, `!=`, brackets, `true`, `false`, and quoted
    strings, and compares strings without regard to case, as GitHub does.
    It never coerces a type: `!`, `&&`, and `||` take booleans, `==` and
    `!=` take two values of the same type and do not chain, and the result
    must be a boolean. It raises AssertionError on anything else."""
    text = key_value(top_level_block(workflow, "concurrency"), "  ", "cancel-in-progress")
    if not text:
        raise AssertionError("the workflow's concurrency has no cancel-in-progress")
    if text in ("true", "false"):
        return text == "true"
    expression = re.fullmatch(r"\$\{\{(.*)\}\}", text)
    if expression is None:
        raise AssertionError(f"cancel-in-progress is neither true, false, nor one ${{{{ }}}} expression: {text}")
    names = {"github.event_name": event.lower(), "inputs.dev_gate": dev_gate}
    tokens = re.findall(r"'[^']*'|[A-Za-z_][A-Za-z0-9_.]*|&&|\|\||==|!=|!|\(|\)|\S", expression.group(1))
    position = 0

    def refuse(why: str) -> AssertionError:
        return AssertionError(f"cancel-in-progress {why}, which this test does not read: {text}")

    def peek() -> str | None:
        return tokens[position] if position < len(tokens) else None

    def take() -> str:
        nonlocal position
        if position >= len(tokens):
            raise refuse("ends early")
        position += 1
        return tokens[position - 1]

    def boolean(value: bool | str, operator: str) -> bool:
        if not isinstance(value, bool):
            raise refuse(f"gives {operator} a string")
        return value

    def either() -> bool | str:
        left = both()
        while peek() == "||":
            take()
            # Both sides are read, so a wrong type is refused even where
            # GitHub would never look at it.
            right = both()
            left = boolean(left, "||") | boolean(right, "||")
        return left

    # GitHub's order, loosest first: ||, &&, == and !=, then !, which binds
    # tighter than ==.
    def both() -> bool | str:
        left = comparison()
        while peek() == "&&":
            take()
            right = comparison()
            left = boolean(left, "&&") & boolean(right, "&&")
        return left

    def comparison() -> bool | str:
        left = negation()
        if peek() not in ("==", "!="):
            return left
        operator = take()
        right = negation()
        if type(left) is not type(right):
            raise refuse("compares a boolean with a string")
        if peek() in ("==", "!="):
            raise refuse("chains comparisons")
        return (left == right) == (operator == "==")

    def negation() -> bool | str:
        if peek() == "!":
            take()
            return not boolean(negation(), "!")
        return operand()

    def operand() -> bool | str:
        token = take()
        if token == "(":
            inside = either()
            if take() != ")":
                raise refuse("leaves a bracket open")
            return inside
        if token in ("true", "false"):
            return token == "true"
        if token in names:
            return names[token]
        if len(token) >= 2 and token.startswith("'") and token.endswith("'"):
            return token[1:-1].lower()
        raise refuse(f"has {token!r} where a value belongs")

    result = either()
    if position != len(tokens):
        raise refuse(f"has {tokens[position]!r} after a complete expression")
    if not isinstance(result, bool):
        raise refuse("does not give a boolean")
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

    def test_a_job_header_with_a_comment_is_its_own_job(self) -> None:
        # The deep review of #6161: the jobs were split only at a header with
        # nothing after its colon, so a commented header joined the job above,
        # and that job's `if:` stood in for the check's own.
        jobs = (
            "  setup:\n    if: always()\n    runs-on: x\n"
            "  lint: # the required check\n    name: Shellcheck\n    if: github.event_name != 'merge_group'\n    runs-on: x\n"
        )
        for header in ("jobs:\n", "jobs: # all\n"):
            with self.subTest(header=header):
                self.assertIn("event_name", job_condition(f"on:\n  merge_group:\n{header}{jobs}", "Shellcheck"))

    def test_the_condition_reader_reads_the_value_without_its_comment(self) -> None:
        # The deep review of #6760: `^    if: (.+)$` read a comment as part
        # of the condition and missed a condition after a tab.
        def workflow(line: str) -> str:
            return f"on:\n  merge_group:\njobs:\n  lint:\n    name: Shellcheck\n{line}\n    runs-on: x\n"

        self.assertEqual("always()", job_condition(workflow("    if: always() # not github.event_name"), "Shellcheck"))
        self.assertEqual("github.event_name != 'merge_group'", job_condition(workflow("    if:\tgithub.event_name != 'merge_group'"), "Shellcheck"))
        self.assertEqual("", job_condition(workflow("    if: # github.event_name"), "Shellcheck"))

    def test_the_trigger_reader_sees_a_missing_merge_group(self) -> None:
        self.assertEqual({"pull_request", "push"}, triggers("on:\n  pull_request:\n  push:\n    branches: [main]\njobs:\n"))


    def test_the_trigger_reader_reads_only_whole_header_lines(self) -> None:
        # The deep review of #6193: `  merge_group:#note` read as merge_group,
        # though YAML reads no such key, and `on: # note` read as no on: block.
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            triggers("on:\n  merge_group:#note\njobs:\n")
        self.assertEqual({"merge_group", "push"}, triggers("on: # note\n  merge_group: # queue\n  push:\njobs:\n"))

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

    def test_a_newer_push_to_main_never_cancels_a_running_run(self) -> None:
        # Merges land faster than these runs finish. From Dec 7 to Dec 10,
        # 2026, while tla-mcp-call.yml, tla-mods.yml, and bench.yml cancelled
        # on push, 656, 550, and 515 of about 690 push runs each ended
        # cancelled, so main almost never got their result. A newer push
        # waits instead, and GitHub keeps only the newest waiting run.
        checked = set()
        for path in sorted(WORKFLOWS.glob("*.yml")):
            workflow = path.read_text(encoding="utf-8")
            events = triggers(workflow) & {"push", "schedule"}
            group = concurrency_group(workflow)
            # No group, or a group for each commit, leaves a newer run no
            # running run to cancel.
            if not events or group is None or "github.sha" in group:
                continue
            for event in sorted(events):
                with self.subTest(workflow=path.name, event=event):
                    self.assertFalse(cancels_in_progress(workflow, event))
            checked.add(path.name)
        self.assertLessEqual({"ci.yml", "bench.yml", "tla-mcp-call.yml", "tla-mods.yml"}, checked)

    def test_a_pull_request_still_cancels_its_running_run(self) -> None:
        for file in ("ci.yml", "bench.yml", "tla-mcp-call.yml", "tla-mods.yml"):
            with self.subTest(file):
                workflow = (WORKFLOWS / file).read_text(encoding="utf-8")
                self.assertTrue(cancels_in_progress(workflow, "pull_request"))
                self.assertFalse(cancels_in_progress(workflow, "workflow_dispatch"))

    def test_the_concurrency_readers_read_only_the_whole_top_level_header(self) -> None:
        # The deep review of #6384: `^concurrency:\n` missed a header with a
        # comment after it, so cancels_in_progress failed a workflow GitHub
        # reads well, and the check over every workflow skipped it unseen. A
        # `#` glued to the colon is no such key, as YAML reads it.
        commented = "on:\n  push:\nconcurrency: # wait\n  group: g\n  cancel-in-progress: true\n\njobs:\n"
        self.assertEqual("g", concurrency_group(commented))
        self.assertTrue(cancels_in_progress(commented, "push"))
        self.assertIsNone(concurrency_group("on:\n  push:\njobs:\n  a:\n    concurrency:\n      group: g\n"))
        glued = commented.replace("concurrency: # wait", "concurrency:#wait")
        with self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
            concurrency_group(glued)
        with self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
            cancels_in_progress(glued, "push")

    def test_the_concurrency_readers_read_no_comment_as_part_of_a_value(self) -> None:
        # The deep review of #6524: a comment that named github.sha read as
        # part of the group, so the cancel check skipped the workflow.
        workflow = "on:\n  push:\nconcurrency:\n  # group: decoy\n  group: real # not github.sha\n  cancel-in-progress: false # wait\njobs:\n"
        self.assertEqual("real", concurrency_group(workflow))
        self.assertFalse(cancels_in_progress(workflow, "push"))
        self.assertIsNone(concurrency_group("on:\n  push:\nconcurrency:\n  group: # none\n  cancel-in-progress: false\njobs:\n"))
        with self.assertRaisesRegex(AssertionError, "has no cancel-in-progress"):
            cancels_in_progress("concurrency:\n  group: g\n  cancel-in-progress: # none\njobs:\n", "push")

    def test_the_job_name_reader_reads_only_each_jobs_own_name(self) -> None:
        # The deep review of #6524: `^    name: (.+)$` anywhere in the file
        # read a name inside a comment, and a comment after a name failed it.
        workflow = (
            "on:\n  merge_group:\n  workflow_call:\n    inputs:\n      x:\n        description: d\n"
            "jobs:\n"
            "  lint:\n    name: Shellcheck # required\n    runs-on: x\n"
            "  docs:\n    name: # 'Docs'\n    runs-on: x\n"
            "  build:\n    name: ${{ inputs.fast && 'Fast' || 'Build & Test' }}\n    runs-on: x\n"
            '  check:\n    name: "Check #1" # quoted\n    runs-on: x\n'
        )
        self.assertEqual(
            {"Shellcheck", "${{ inputs.fast && 'Fast' || 'Build & Test' }}", "Fast", "Build & Test", "Check #1"}, job_names(workflow)
        )
        with self.assertRaisesRegex(AssertionError, "no job reports Docs"):
            job_condition(workflow, "Docs")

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

    def test_the_cancel_reader_refuses_what_github_would_read_otherwise(self) -> None:
        def workflow(value: str) -> str:
            return f"concurrency:\n  group: g\n  cancel-in-progress: {value}\n\njobs:\n"
        refused = {
            # GitHub reads only true, false, or one ${{ }} expression here.
            "bare expression": "github.event_name == 'merge_group'",
            "bare compound": "!inputs.dev_gate && (github.event_name == 'pull_request' || github.event_name == 'merge_group')",
            "unterminated quote, !=": "${{ github.event_name != ' }}",
            "unterminated quote, ==": "${{ github.event_name == ' }}",
            # It would coerce these types, so this reader does not guess.
            "! on a string": "${{ !github.event_name }}",
            "&& on a string": "${{ github.event_name && true }}",
            "a string hidden by a short circuit": "${{ false && 'not_a_bool' }}",
            "a boolean compared with a string": "${{ inputs.dev_gate == 'false' }}",
            "a chained comparison": "${{ 'a' == 'b' == false }}",
            "adjacent strings": "${{ 'a' 'b' == 'ab' }}",
            # ! binds tighter than ==, so this is (!'push') == 'pull_request'.
            "! before a comparison of strings": "${{ !github.event_name == 'pull_request' }}",
        }
        for name, value in refused.items():
            with self.subTest(name):
                with self.assertRaises(AssertionError):
                    cancels_in_progress(workflow(value), "merge_group")
        # The forms ci.yml uses still read the same.
        self.assertTrue(cancels_in_progress(workflow("${{ !(inputs.dev_gate) && !(github.event_name != 'merge_group') }}"), "merge_group"))
        self.assertTrue(cancels_in_progress(workflow("${{ inputs.dev_gate == false }}"), "merge_group"))
        self.assertTrue(cancels_in_progress(workflow("${{ (github.event_name == 'push') == false }}"), "merge_group"))

if __name__ == "__main__":
    unittest.main()
