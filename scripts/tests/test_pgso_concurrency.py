from __future__ import annotations

import pathlib
import re
import unittest

from scripts.tests.test_ci_modules import ci_runs_module


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
RELEASE_PATH = WORKFLOWS / "release.yml"
PGSO_WORKFLOWS = ("pgso-macos-arm64.yml", "pgso-linux-arm64.yml", "pgso-linux-x86_64.yml")


def workflow_name(workflow: str) -> str:
    return re.search(r"^name: (.+)$", workflow, re.MULTILINE).group(1).strip()


def concurrency(workflow: str) -> tuple[str, str]:
    block = re.search(r"^concurrency:\n((?:  .*\n)+)", workflow, re.MULTILINE)
    if block is None:
        raise AssertionError("the workflow has no top-level concurrency")
    group = re.search(r"group: (.*)", block.group(1)).group(1).strip()
    cancel = re.search(r"cancel-in-progress: (.*)", block.group(1)).group(1).strip()
    return group, cancel


def top_level_triggers(workflow: str) -> dict[str, str]:
    """Returns each trigger under `on:` with the text indented below it."""
    # The block ends at the next top-level key, quoted or not, or at the end
    # of the file; a comment at column 0 can sit inside it.
    block = re.search(r"^on:\n(.*?)(?=^[\"']?[A-Za-z_]|\Z)", workflow, re.MULTILINE | re.DOTALL)
    if block is None:
        raise AssertionError("the workflow has no on: block")
    triggers: dict[str, str] = {}
    current = None
    for line in block.group(1).splitlines(keepends=True):
        key = re.match(r"^  ([\"']?)([a-z_]+)\1:", line)
        if key:
            current = key.group(2)
            triggers[current] = ""
        elif current is not None and line.startswith("    "):
            triggers[current] += line
    return triggers


def render(template: str, github: dict[str, str]) -> str:
    """Fill in ${{ github.<key> }} the way GitHub does. Any other expression
    fails the test, so it can't hide a group this check doesn't understand."""

    def value(match: re.Match[str]) -> str:
        expression = match.group(1).strip()
        key = re.fullmatch(r"github\.([a-z_]+)", expression)
        if key is None:
            raise AssertionError(f"unexpected expression in the group: {expression}")
        return github[key.group(1)]

    return re.sub(r"\$\{\{(.*?)\}\}", value, template)


class PgsoConcurrencyTests(unittest.TestCase):
    def test_release_calls_every_pgso_workflow(self) -> None:
        release = RELEASE_PATH.read_text(encoding="utf-8")
        for name in PGSO_WORKFLOWS:
            self.assertIn(f"uses: ./.github/workflows/{name}", release)

    def test_a_manual_dispatch_on_main_cannot_cancel_the_release_call(self) -> None:
        # A called workflow evaluates its concurrency with the caller's github
        # context: github.workflow is the caller's name and github.ref its ref.
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                workflow = (WORKFLOWS / name).read_text(encoding="utf-8")
                self.assertIn("workflow_call:", workflow)
                self.assertIn("workflow_dispatch:", workflow)
                group, _ = concurrency(workflow)
                main = "refs/heads/main"
                from_release = render(group, {"workflow": "Release", "ref": main})
                dispatched = render(group, {"workflow": workflow_name(workflow), "ref": main})
                self.assertNotEqual(from_release, dispatched)

    def test_a_newer_run_on_a_branch_cancels_the_older_one(self) -> None:
        # Nightly runs and dispatches use the branch ref, so a second run on
        # the same branch replaces the first, and other branches keep their own.
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                workflow = (WORKFLOWS / name).read_text(encoding="utf-8")
                group, cancel = concurrency(workflow)
                self.assertEqual(cancel, "true")
                context = {"workflow": workflow_name(workflow), "ref": "refs/heads/main"}
                self.assertEqual(render(group, context), render(group, dict(context)))
                other = render(group, {**context, "ref": "refs/heads/fazxes/pgso-change"})
                self.assertNotEqual(render(group, context), other)

    def test_pgso_runs_nightly_through_the_dry_run_and_never_on_pull_requests(self) -> None:
        # The release dry run is the PGSO workflows' nightly run, so a
        # schedule of their own would run each of them twice a night.
        dry_run = (WORKFLOWS / "release-dry-run.yml").read_text(encoding="utf-8")
        self.assertRegex(
            top_level_triggers(dry_run)["schedule"],
            r'^    - cron: "\d{1,2} \d{1,2} \* \* \*"\n$',
        )
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                triggers = top_level_triggers((WORKFLOWS / name).read_text(encoding="utf-8"))
                self.assertEqual({"workflow_call", "workflow_dispatch"}, set(triggers))
                self.assertIn(f"uses: ./.github/workflows/{name}", dry_run)

    def test_the_dry_run_cannot_cancel_the_release_call(self) -> None:
        dry_run = (WORKFLOWS / "release-dry-run.yml").read_text(encoding="utf-8")
        main = "refs/heads/main"
        for name in PGSO_WORKFLOWS:
            with self.subTest(name):
                group, _ = concurrency((WORKFLOWS / name).read_text(encoding="utf-8"))
                from_release = render(group, {"workflow": "Release", "ref": main})
                from_dry_run = render(group, {"workflow": workflow_name(dry_run), "ref": main})
                self.assertNotEqual(from_release, from_dry_run)

    def test_trigger_reader_reads_past_a_comment_in_the_on_block(self) -> None:
        workflow = "on:\n  workflow_dispatch:\n# extra trigger\n  pull_request:\n    paths: [x]\n\njobs:\n"
        self.assertEqual({"workflow_dispatch", "pull_request"}, set(top_level_triggers(workflow)))

    def test_trigger_reader_reads_quoted_keys_and_an_on_block_at_the_end(self) -> None:
        quoted = 'on:\n  "pull_request":\n    paths: [x]\n  workflow_dispatch:\n"jobs":\n'
        self.assertEqual({"pull_request", "workflow_dispatch"}, set(top_level_triggers(quoted)))
        for end_key in ('"jobs":', "'jobs':"):
            with self.subTest(end_key):
                ended = f"on:\n  workflow_dispatch:\n{end_key}\n  build:\n    runs-on: x\n"
                self.assertEqual({"workflow_dispatch"}, set(top_level_triggers(ended)))
        last = "name: x\non:\n  schedule:\n    - cron: \"1 2 * * *\"\n# the end\n"
        self.assertEqual({"schedule"}, set(top_level_triggers(last)))

    def test_each_platform_keeps_its_own_group(self) -> None:
        context = {"workflow": "Release", "ref": "refs/heads/main"}
        groups = {
            render(concurrency((WORKFLOWS / name).read_text(encoding="utf-8"))[0], context)
            for name in PGSO_WORKFLOWS
        }
        self.assertEqual(len(groups), len(PGSO_WORKFLOWS))

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_pgso_concurrency"), "ci.yml must run this test")


if __name__ == "__main__":
    unittest.main()
