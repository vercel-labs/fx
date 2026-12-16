from __future__ import annotations

import pathlib
import re
import unittest

from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.workflow_text import key_value, top_level_block, trigger_blocks


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
RELEASE_PATH = WORKFLOWS / "release.yml"
PGSO_WORKFLOWS = ("pgso-macos-arm64.yml", "pgso-linux-arm64.yml", "pgso-linux-x86_64.yml")


def workflow_name(workflow: str) -> str:
    """The workflow's top-level `name:`, read with key_value, so a comment is
    never part of it. A workflow without one raises."""
    name = key_value(workflow, "", "name")
    if not name:
        raise AssertionError("the workflow has no name")
    return name


def concurrency(workflow: str) -> tuple[str, str]:
    """The group and cancel-in-progress of the workflow's top-level
    `concurrency:` block, read with top_level_block and key_value, so a header
    with a comment after it is read as one, and a comment is never a key or
    part of a value. A block without either raises."""
    block = top_level_block(workflow, "concurrency")
    values = []
    for key in ("group", "cancel-in-progress"):
        value = key_value(block, "  ", key)
        if not value:
            raise AssertionError(f"the workflow's concurrency has no {key}")
        values.append(value)
    return values[0], values[1]


def called_and_dispatched(workflow: str) -> bool:
    """Whether the workflow's on: block, read with trigger_blocks, has both a
    `workflow_call` and a `workflow_dispatch` trigger."""
    return {"workflow_call", "workflow_dispatch"} <= set(trigger_blocks(workflow))


def top_level_triggers(workflow: str) -> dict[str, str]:
    """Returns each trigger under `on:` with its lines indented four spaces or
    more. The triggers are read with trigger_blocks, so a header with a comment
    after it reads as the trigger, and a header that YAML does not read as
    one, such as `  merge_group:#note`, raises."""
    return {
        name: "".join(line for line in block.splitlines(keepends=True) if line.startswith("    "))
        for name, block in trigger_blocks(workflow).items()
    }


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
                self.assertTrue(called_and_dispatched(workflow))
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

    def test_trigger_reader_refuses_quoted_keys_and_reads_an_on_block_at_the_end(self) -> None:
        # No workflow quotes a key. A quoted trigger or a quoted key after
        # on: raises, so neither can drop out of a check or end the block
        # unseen.
        quoted = 'on:\n  "pull_request":\n    paths: [x]\n  workflow_dispatch:\njobs:\n'
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            top_level_triggers(quoted)
        for end_key in ('"jobs":', "'jobs':"):
            with self.subTest(end_key), self.assertRaisesRegex(AssertionError, "no trigger header"):
                top_level_triggers(f"on:\n  workflow_dispatch:\n{end_key}\n  build:\n    runs-on: x\n")
        last = "name: x\non:\n  schedule:\n    - cron: \"1 2 * * *\"\n# the end\n"
        self.assertEqual({"schedule": '    - cron: "1 2 * * *"\n'}, top_level_triggers(last))

    def test_trigger_reader_reads_only_whole_header_lines(self) -> None:
        # The deep review of #6247: `^on:\n` missed an on: with a comment
        # after it, and a `#` glued to a trigger read as that trigger, which
        # YAML does not.
        commented = "on: # rare\n  schedule: # nightly\n    - cron: '1 2 * * *'\n\n  workflow_call:\njobs:\n"
        self.assertEqual({"schedule": "    - cron: '1 2 * * *'\n", "workflow_call": ""}, top_level_triggers(commented))
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            top_level_triggers("on:\n  workflow_call:#note\n  workflow_dispatch:\njobs:\n")

    def test_concurrency_reader_reads_only_the_whole_top_level_header(self) -> None:
        # The deep review of #6384: `^concurrency:\n` missed a header with a
        # comment after it, so a workflow GitHub reads well failed.
        commented = "on:\n  workflow_call:\nconcurrency: # one\n  group: g\n\n  cancel-in-progress: true\njobs:\n"
        self.assertEqual(("g", "true"), concurrency(commented))
        for bad in ("concurrency:#one\n  group: g\n  cancel-in-progress: true\n", "jobs:\n  concurrency:\n    group: g\n"):
            with self.subTest(bad=bad), self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
                concurrency(bad)

    def test_concurrency_reader_reads_no_comment_as_a_key_or_a_value(self) -> None:
        # The deep review of #6524: a `# group:` comment read as the group,
        # and a comment after a value read as part of it.
        decoys = "# group: decoy\n  # cancel-in-progress: false\n"
        workflow = f"concurrency: # one\n{decoys}  group: real # why\n  cancel-in-progress: true\t# why\njobs:\n"
        self.assertEqual(("real", "true"), concurrency(workflow))
        for missing in ("  group: g\n", "  cancel-in-progress: true\n"):
            with self.subTest(missing=missing), self.assertRaisesRegex(AssertionError, "has no"):
                concurrency(f"concurrency:\n{decoys}{missing}jobs:\n")

    def test_concurrency_reader_stops_at_a_key_with_a_comment_after_a_tab(self) -> None:
        # The deep review of #6760: the block ran on past `env:\t# e`, so
        # env's own `group:` read as a second group.
        workflow = "concurrency:\n  group: g\n  cancel-in-progress: true\nenv:\t# e\n  group: decoy\njobs:\n"
        self.assertEqual(("g", "true"), concurrency(workflow))

    def test_name_reader_reads_the_top_level_name_without_its_comment(self) -> None:
        # The deep review of #6760: `^name: (.+)$` read a comment as part of
        # the name, which github.workflow does not have.
        self.assertEqual("PGSO", workflow_name("name: PGSO # macOS\non:\n  workflow_call:\njobs:\n  a:\n    name: job\n"))
        self.assertEqual("PGSO", workflow_name("on:\n  workflow_call:\nname:\tPGSO\t# tab\njobs:\n"))
        with self.assertRaisesRegex(AssertionError, "has no name"):
            workflow_name("name: # none\non:\n  workflow_call:\njobs:\n  a:\n    name: job\n")

    def test_each_pgso_workflow_is_called_and_dispatched(self) -> None:
        self.assertTrue(called_and_dispatched("on:\n  workflow_call: # from release\n  workflow_dispatch:\njobs:\n"))
        self.assertFalse(called_and_dispatched("on:\n  # workflow_call:\n  workflow_dispatch:\njobs:\n  a:\n    workflow_call:\n"))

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
