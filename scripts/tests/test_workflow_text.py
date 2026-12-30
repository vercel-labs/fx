from __future__ import annotations

import pathlib
import re
import tempfile
import unittest

from scripts.tests.test_ci_modules import CI, LIST, ci_runs_the_list, listed_modules
from scripts.tests.workflow_text import (
    WorkflowYamlError,
    called_and_dispatched,
    comment_out,
    concurrency,
    first_code_line,
    has_line,
    key_value,
    permissions_entries,
    read_workflow,
    run_script,
    step_index,
    top_level_block,
    top_level_triggers,
    trigger_blocks,
    workflow_files,
    workflow_job,
    workflow_jobs,
    workflow_name,
    workflow_step,
)


def named_script_tests(workflow: str) -> set[str]:
    """The scripts.tests modules that `workflow` names outside a comment. A
    comment starts at a "#" at the line's start or after whitespace, in YAML
    and in the shell of a run step alike."""
    named: set[str] = set()
    for line in workflow.splitlines():
        code = re.split(r"(?:^|\s)#", line, maxsplit=1)[0]
        named.update(re.findall(r"\bscripts\.tests\.(test_\w+)", code))
    return named


def named_benchmark_tests(workflow: str) -> set[str]:
    """The benchmarks.*_test modules that `workflow` names outside a comment,
    with the same comment rule as named_script_tests."""
    named: set[str] = set()
    for line in workflow.splitlines():
        code = re.split(r"(?:^|\s)#", line, maxsplit=1)[0]
        named.update(re.findall(r"\bbenchmarks\.(\w+_test)\b", code))
    return named


class ScriptTestsInCiTests(unittest.TestCase):
    def test_every_benchmark_test_module_runs_in_a_workflow(self) -> None:
        # A benchmark test module that no workflow names never runs in CI,
        # the same gap as for a scripts/tests/ module.
        named = set()
        for workflow in workflow_files():
            named |= named_benchmark_tests(workflow.read_text(encoding="utf-8"))
        benchmarks = pathlib.Path(__file__).resolve().parents[2] / "benchmarks"
        modules = {path.stem for path in benchmarks.glob("*_test.py")}
        self.assertEqual([], sorted(modules - named))
        self.assertEqual({"test_a_test"}, named_benchmark_tests("run: python3 -m unittest benchmarks.test_a_test # benchmarks.b_test\n"))

    def test_every_scripts_test_module_runs_in_a_workflow(self) -> None:
        # The workflows name each module, so a new scripts/tests/test_*.py
        # that no workflow names never runs in CI.
        named = set()
        for workflow in workflow_files():
            named |= named_script_tests(workflow.read_text(encoding="utf-8"))
        # pr.yml runs the modules in scripts/tests/ci_modules.txt, one per line.
        if ci_runs_the_list(CI.read_text(encoding="utf-8")):
            named |= {module.removeprefix("scripts.tests.") for module in listed_modules(LIST.read_text(encoding="utf-8"))}
        modules = {path.stem for path in (pathlib.Path(__file__).parent).glob("test_*.py")}
        self.assertEqual([], sorted(modules - named))

    def test_a_module_named_only_in_a_comment_does_not_count(self) -> None:
        # A module that only a trailing comment on a run line names is not a
        # module that CI runs.
        workflow = (
            "    steps:\n"
            "      # - run: python3 -m unittest scripts.tests.test_whole_line\n"
            "      - run: python3 -m unittest scripts.tests.test_a # scripts.tests.test_trailing\n"
            "      - run: python3 -m unittest scripts.tests.test_b\t# scripts.tests.test_tab\n"
            "      - name: A block\n"
            "        run: |\n"
            "          python3 -m unittest scripts.tests.test_merge_group_base \\\n"
            "            scripts.tests.test_c\n"
            "          # python3 -m unittest scripts.tests.test_shell_comment\n"
            "      - run: python3 -m unittest scripts.tests.test_d#not_a_comment\n"
        )
        self.assertEqual({"test_a", "test_b", "test_merge_group_base", "test_c", "test_d"}, named_script_tests(workflow))


class HasLineTests(unittest.TestCase):
    def test_a_whole_line_counts_with_or_without_a_comment(self) -> None:
        for text in (
            "    actions: read\n",
            "    actions: read  # the channel's runs\n",
            "    actions: read\t# tab before the comment\n",
            "    actions: read   \n",
            "actions: read",
        ):
            with self.subTest(text=text):
                self.assertTrue(has_line(text, "actions: read"))

    def test_a_weakened_or_commented_line_does_not_count(self) -> None:
        for text in (
            "    # actions: read\n",
            "    actions: read#nospace\n",
            "    actions: write # actions: read\n",
            "    actions: readonly\n",
            "    if: always() || true\n",
            "    x: actions: read\n",
        ):
            with self.subTest(text=text):
                line = "if: always()" if "if:" in text else "actions: read"
                self.assertFalse(has_line(text, line))


class CommentOutTests(unittest.TestCase):
    def test_an_indent_pins_the_line_to_that_depth(self) -> None:
        self.assertTrue(has_line("  queue: max\n", "queue: max", indent="  "))
        self.assertTrue(has_line("  queue: max  # why\n", "queue: max", indent="  "))
        self.assertFalse(has_line("    queue: max\n", "queue: max", indent="  "))
        self.assertFalse(has_line("queue: max\n", "queue: max", indent="  "))

    def test_it_comments_out_the_line_and_keeps_its_comment(self) -> None:
        text = "jobs:\n  publish:\n    permissions:\n      actions: read  # why\n      contents: read\n"
        broken = comment_out(text, "actions: read")
        self.assertEqual("jobs:\n  publish:\n    permissions:\n      # actions: read  # why\n      contents: read\n", broken)
        self.assertFalse(has_line(broken, "actions: read"))
        self.assertTrue(has_line(broken, "contents: read"))

    def test_it_fails_when_the_line_is_not_there(self) -> None:
        with self.assertRaises(AssertionError):
            comment_out("    actions: write\n", "actions: read")


class WorkflowFilesTests(unittest.TestCase):
    def test_yml_and_yaml_files_are_workflows_and_directories_are_not(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            for name in ("a.yml", "b.yaml", "notes.md"):
                (folder / name).write_text("", encoding="utf-8")
            (folder / "x.yml").mkdir()
            (folder / "y.yaml").mkdir()
            # A link is not a regular file, even when it points at one.
            (folder / "z.yml").symlink_to(folder / "a.yml")
            self.assertEqual(["a.yml", "b.yaml"], [path.name for path in workflow_files(folder)])

    def test_the_real_folder_has_workflows(self) -> None:
        self.assertGreater(len(workflow_files()), 10)


class WorkflowJobsTests(unittest.TestCase):
    def test_the_jobs_block_ends_at_a_top_level_key(self) -> None:
        workflow = "on: push\njobs:\n  a:\n    runs-on: ubuntu-24.04\nenv:\n  b: 1\n"
        self.assertEqual({"a": "    runs-on: ubuntu-24.04\n"}, workflow_jobs(workflow))

    def test_a_workflow_with_no_job_read_is_an_error(self) -> None:
        for workflow in ("on: push\n", "on: push\njobs:\n    a:\n        runs-on: ubuntu-24.04\n"):
            with self.subTest(workflow=workflow):
                with self.assertRaises(AssertionError):
                    workflow_jobs(workflow)

    def test_a_line_left_of_the_job_keys_must_be_a_job_header(self) -> None:
        # `  b:#note` is no job b, as YAML reads it. Read as part of job a, it
        # would hide b's lines, so a check that b has a key would pass on a's.
        head = "on: push\njobs:\n  a:\n    runs-on: x\n"
        for line in ("  b:#note", "  b :", '  "b":', "   b:", " b:", "\tb:", "  - b", "  b: {runs-on: y}"):
            with self.subTest(line=line):
                with self.assertRaisesRegex(AssertionError, "no job header"):
                    workflow_jobs(f"{head}{line}\n    runs-on: y\n")
        workflow = f"{head}  # b:#note\n  c: # note\n    runs-on: y\n  d:"
        self.assertEqual(["a", "c", "d"], list(workflow_jobs(workflow)))
        self.assertEqual("  # b:#note\n", workflow_jobs(workflow)["a"][-len("  # b:#note\n") :])


class WorkflowJobTests(unittest.TestCase):
    def test_a_job_ends_at_a_header_with_a_comment_after_a_tab(self) -> None:
        # workflow_jobs splits job b at `  b:\t#`, so workflow_job does not
        # read b's lines as part of job a.
        for header in ("  b:\t# second", "  b:\t", "env:\t# e"):
            with self.subTest(header=header):
                workflow = f"on: push\njobs:\n  a:\n    runs-on: x\n{header}\n    runs-on: y\n"
                self.assertEqual("    runs-on: x\n", workflow_job(workflow, "a"))


class TriggerBlocksTests(unittest.TestCase):
    def test_each_trigger_maps_to_the_lines_below_its_header(self) -> None:
        workflow = (
            "on:\n  workflow_call:\n    secrets:\n      TOKEN:\n        required: false\n"
            "  # A comment at the trigger indent stays in the block above.\n"
            "  workflow_dispatch: {}\n    # deeper workflow_dispatch:\npermissions: {}\n"
        )
        blocks = trigger_blocks(workflow)
        self.assertEqual(["workflow_call", "workflow_dispatch"], list(blocks))
        self.assertIn("      TOKEN:\n", blocks["workflow_call"])
        self.assertNotIn("TOKEN", blocks["workflow_dispatch"])

    def test_a_trigger_it_cannot_read_raises(self) -> None:
        for on in ("on: push\n", "on:\n  push:\n  push:\n", "on:\n    push:\n", "on:\n  push: [main]\n", "on:\n  push:{}\n"):
            with self.subTest(on=on), self.assertRaises(AssertionError):
                trigger_blocks(on + "jobs:\n")

    def test_a_setting_under_an_empty_trigger_raises(self) -> None:
        # YAML refuses a block under `{}`, so the setting raises instead of
        # reading as part of the trigger.
        for on in ("on:\n  workflow_dispatch: {}\n    inputs:\n", "on:\n  workflow_dispatch: {} # none\n      inputs: x\n"):
            with self.subTest(on=on), self.assertRaisesRegex(AssertionError, "under 'workflow_dispatch: {}'"):
                trigger_blocks(on + "jobs:\n")
        self.assertEqual({"workflow_dispatch": "    # inputs:\n"}, trigger_blocks("on:\n  workflow_dispatch: {}\n    # inputs:\njobs:\n"))


class TopLevelBlockTests(unittest.TestCase):
    def test_a_header_may_end_in_a_comment_after_a_space_or_a_tab(self) -> None:
        for header in ("concurrency:", "concurrency: ", "concurrency: # one", "concurrency:\t# one"):
            with self.subTest(header=header):
                self.assertEqual("  group: g\n", top_level_block(f"{header}\n  group: g\njobs:\n", "concurrency"))

    def test_a_block_ends_at_a_header_with_a_comment_after_a_tab(self) -> None:
        # header_line reads `env:\t# e` as a header, so the block above it
        # ends there and does not take `env:`'s lines.
        for header in ("env:\t# e", "env:\t", "env: # e"):
            with self.subTest(header=header):
                workflow = f"concurrency:\n  group: g\n{header}\n  group: decoy\njobs:\n"
                self.assertEqual("  group: g\n", top_level_block(workflow, "concurrency"))

    def test_a_one_line_value_opens_no_block(self) -> None:
        # YAML refuses a block under a one-line value, so
        # `concurrency: my-group` opens none.
        for header in ("concurrency: my-group", "concurrency: {}", "concurrency:#one"):
            with self.subTest(header=header), self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
                top_level_block(f"{header}\n  group: g\njobs:\n", "concurrency")


class KeyValueTests(unittest.TestCase):
    def test_it_reads_the_one_line_value_at_the_indent(self) -> None:
        job = "    runs-on: x\n    name: Build # shown\n    steps:\n      - name: Step\n        name: deeper\n"
        self.assertEqual("Build", key_value(job, "    ", "name"))
        self.assertEqual("a#b", key_value("    name: a#b\n", "    ", "name"))
        self.assertEqual("Build", key_value("    name:\tBuild\t#\ttab\n", "    ", "name"))
        self.assertIsNone(key_value("    runs-on: x\n      name: deeper\n", "    ", "name"))

    def test_an_empty_or_comment_value_is_empty(self) -> None:
        # YAML reads each of these as no value, so none reads the next line.
        for line in ("    name:", "    name: ", "    name:   ", "    name: # shown", "    name:\t#"):
            with self.subTest(line=line):
                self.assertEqual("", key_value(f"{line}\n    needs: [a]\n", "    ", "name"))

    def test_a_hash_inside_a_quoted_value_is_no_comment(self) -> None:
        # `name: "Build #1"` reads as `"Build #1"`, not `"Build`.
        for line, value in (
            ('    name: "Build #1"', '"Build #1"'),
            ('    name: "Build #1" # shown', '"Build #1"'),
            ("    name: 'Build #1'\t# shown", "'Build #1'"),
            ("    name: 'it''s #1'", "'it''s #1'"),
            ('    name: "a \\" #b"', '"a \\" #b"'),
        ):
            with self.subTest(line=line):
                self.assertEqual(value, key_value(f"{line}\n", "    ", "name"))

    def test_a_hash_after_a_space_ends_a_plain_value_even_inside_quotes(self) -> None:
        # YAML ends a plain value at ` #`, so a quote inside it does not
        # keep the comment in. read_workflow reads the same value.
        line = "    name: ${{ inputs.fast && 'Check #1' || 'Build' }}\n"
        self.assertEqual("${{ inputs.fast && 'Check", key_value(line, "    ", "name"))
        self.assertEqual("${{ inputs.fast && 'Check", read_workflow(line.strip())["name"])

    def test_a_key_yaml_reads_otherwise_raises(self) -> None:
        for text, message in (
            ("    name:#note\n", "not a whole name: line"),
            ("    name: a\n    name: b\n", "a second name: key"),
            ('    name: "Build #1\n', "an unclosed quote"),
            ("    name: 'Build' b\n", "text after a quoted name: line"),
            ('    name: "Build"#1\n', "text after a quoted name: line"),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(AssertionError, message):
                key_value(text, "    ", "name")


class PermissionsEntriesTests(unittest.TestCase):
    def test_it_reads_a_block_or_a_one_line_value(self) -> None:
        block = "permissions: # least\n  # actions: read\n  actions: read # why\n\n  contents: write\t# tab\njobs:\n"
        self.assertEqual({"actions": "read", "contents": "write"}, permissions_entries(block, ""))
        self.assertEqual({"": "write-all"}, permissions_entries("permissions: write-all  # wide\njobs:\n", ""))
        self.assertEqual({}, permissions_entries("permissions:\njobs:\n", ""))
        self.assertIsNone(permissions_entries("jobs:\n  a:\n    permissions: read-all\n", ""))
        job = "    runs-on: x\n    permissions:\n      issues: write\n    steps:\n      - run: echo permissions: x\n"
        self.assertEqual({"issues": "write"}, permissions_entries(job, "    "))

    def test_a_block_yaml_refuses_raises(self) -> None:
        for text, message in (
            ("permissions:#note\n  contents: read\n", "not a whole permissions: header"),
            ("permissions:\n  contents: read\npermissions: write-all\n", "a second permissions: key"),
            ("permissions:\n  contents: #note\n", "not one key: value"),
            ("permissions:\n  contents: #\n", "not one key: value"),
            ("permissions:\n  contents:read\n", "not one key: value"),
            ("permissions:\n   contents: read\n", "not one key: value"),
            ("permissions:\n  contents: write\n  contents: read\n", "appears twice"),
        ):
            with self.subTest(text=text), self.assertRaisesRegex(AssertionError, message):
                permissions_entries(text + "jobs:\n", "")

    def test_a_block_line_under_a_one_line_value_raises(self) -> None:
        # YAML refuses a block under a one-line value, so it raises instead
        # of reading as both, where `contents: read` would count.
        for text in ("permissions: write-all\n  contents: read\n", "permissions: {}  # none\n  contents: read\n"):
            with self.subTest(text=text), self.assertRaisesRegex(AssertionError, "under a one-line value"):
                permissions_entries(text + "jobs:\n", "")
        job = "    permissions: read-all\n      issues: write\n    steps:\n"
        with self.assertRaisesRegex(AssertionError, "under a one-line value"):
            permissions_entries(job, "    ")

    def test_a_tab_in_a_block_lines_indent_raises(self) -> None:
        # Counted as no indent, a tab would end the block, and its key would
        # drop out of the read unseen.
        for line in ("\tissues: write", "  \tissues: write", "\t  issues: write"):
            with self.subTest(line=line), self.assertRaisesRegex(AssertionError, "a tab in the indent"):
                permissions_entries(f"permissions:\n  contents: read\n{line}\njobs:\n", "")
        self.assertEqual({"contents": "read"}, permissions_entries("permissions:\n  contents: read\n\t# note\n\t\njobs:\n", ""))


class WorkflowStepTests(unittest.TestCase):
    STEP = "      - name: Build\n"

    def test_a_deeper_name_line_is_not_the_step(self) -> None:
        # A step is found by its own name line, not by a substring, so a
        # deeper copy in a block scalar does not come first.
        workflow = (
            "    steps:\n"
            "      - name: Note\n"
            "        run: |\n"
            "          echo one\n"
            "        - name: Build\n"
            "          - name: Build\n"
            "      - name: Build\n"
            "        run: make\n"
        )
        self.assertEqual("        run: make\n", workflow_step(workflow, self.STEP))

    def test_only_a_deeper_name_line_is_no_step(self) -> None:
        workflow = "    steps:\n      - name: Note\n        run: |\n          - name: Build\n"
        with self.assertRaises(ValueError):
            workflow_step(workflow, self.STEP)

    def test_step_index_finds_the_whole_line_or_raises(self) -> None:
        workflow = "    steps:\n      - name: Note\n        run: |\n          - name: Build\n"
        with self.assertRaisesRegex(ValueError, "no step line"):
            step_index(workflow, self.STEP)
        real = workflow + self.STEP
        self.assertEqual(len(workflow), step_index(real, self.STEP))

    def test_a_step_ends_at_a_line_with_a_comment_after_a_tab(self) -> None:
        # A step ends at a next step, job, or top-level key whose `-` or
        # colon a tab and a comment follow.
        for after in ("      -\t# next\n        run: other\n", "  b:\t# job\n    runs-on: y\n", "env:\t# e\n  A: 1\n"):
            with self.subTest(after=after):
                workflow = f"    steps:\n{self.STEP}        run: make\n{after}"
                self.assertEqual("        run: make\n", workflow_step(workflow, self.STEP))


class RunScriptTests(unittest.TestCase):
    def test_it_reads_the_block_under_the_whole_run_line(self) -> None:
        step = (
            "        env:\n"
            "          A: b\n"
            "        run: |\n"
            "          echo one\n"
            "\n"
            "            echo two\n"
            "      - name: Next\n"
        )
        self.assertEqual("echo one\n\n  echo two", run_script(step, "        "))

    def test_a_deeper_or_commented_run_line_is_not_the_block(self) -> None:
        # A step whose `run:` became another key keeps a deeper copy of the
        # line in that key's block, and a commented-out line is no key.
        for step in (
            "        with:\n          script: |\n            run: |\n              echo one\n",
            "        # run: |\n          echo one\n",
        ):
            with self.subTest(step=step), self.assertRaisesRegex(ValueError, "no step line"):
                run_script(step, "        ")

    def test_a_run_line_may_end_in_a_comment(self) -> None:
        self.assertEqual("echo one", run_script("        run: |  # note\n          echo one\n", "        "))
        self.assertEqual("echo one", run_script("        run: | \n          echo one\n", "        "))

    def test_a_hash_glued_to_the_bar_is_no_comment(self) -> None:
        # YAML reads a `#` with no whitespace before it as part of the value,
        # and so does has_line, so this is no `run: |` line.
        step = "        run: |#note\n          echo one\n"
        self.assertFalse(has_line(step, "run: |", "        "))
        with self.assertRaisesRegex(ValueError, "no step line"):
            run_script(step, "        ")

    def test_a_line_left_of_the_block_indent_is_refused(self) -> None:
        # YAML refuses this block; the old reads stopped at the line, so the
        # script is never read with it shifted.
        step = "        run: |\n          echo one\n         echo two\n"
        with self.assertRaisesRegex(ValueError, "left of the run block's indent"):
            run_script(step, "        ")

    def test_a_tab_in_the_indent_is_refused(self) -> None:
        # A tab-indented line would end the block, so its later lines would
        # drop out of the script unseen.
        for line in ("\techo two", "        \techo two", "  \t      echo two"):
            with self.subTest(line=line), self.assertRaisesRegex(AssertionError, "a tab in the indent"):
                run_script(f"        run: |\n          echo one\n{line}\n", "        ")
        # A tab past the block's indent is part of the script, as in YAML.
        self.assertEqual("echo one\n\techo two", run_script("        run: |\n          echo one\n          \techo two\n", "        "))


class FirstCodeLineTests(unittest.TestCase):
    TEXT = (
        "      - name: Early\n"
        "        # scripts/sign.sh runs later\n"
        "        run: |\n"
        "          # scripts/sign.sh is not run here\n"
        "          ./scripts/sign.sh x\n"
        "      - name: Sign\n"
        "        run: scripts/sign.sh y\n"
    )

    def test_a_comment_line_does_not_count_and_any_other_line_does(self) -> None:
        self.assertEqual(self.TEXT.index("          ./scripts"), first_code_line(self.TEXT, "scripts/sign.sh"))

    def test_an_offset_inside_a_line_is_refused(self) -> None:
        # A start inside a line would skip that line.
        with self.assertRaisesRegex(ValueError, "not a line start"):
            first_code_line("foo bar\n", "bar", 4)
        with self.assertRaisesRegex(ValueError, "not a line start"):
            first_code_line("foo bar\nbaz\n", "baz", 0, 3)
        self.assertEqual(0, first_code_line("foo bar\n", "bar", 0, 8))

    def test_an_offset_outside_the_text_is_refused(self) -> None:
        # -1, which step_start returns for a missing step, would wrap around
        # to the text's end, and an offset past the end would raise
        # IndexError.
        for start, end in ((-1, None), (0, -1), (99, None), (0, 99), (-9, None)):
            with self.subTest(start=start, end=end):
                with self.assertRaisesRegex(ValueError, "not a line start"):
                    first_code_line("foo\n\n", "foo", start, end)
        self.assertEqual(-1, first_code_line("foo\n\n", "foo", 5))

    def test_it_reads_only_between_start_and_end(self) -> None:
        sign = self.TEXT.index("      - name: Sign")
        self.assertEqual(self.TEXT.index("        run: scripts"), first_code_line(self.TEXT, "scripts/sign.sh", sign))
        self.assertEqual(-1, first_code_line(self.TEXT, "scripts/sign.sh", 0, self.TEXT.index("          ./scripts")))


class ReadWorkflowTests(unittest.TestCase):
    def test_it_reads_mappings_sequences_and_scalars(self) -> None:
        text = (
            "name: Release  # a comment\n"
            "on:\n"
            "  push:\n"
            "    branches: [main, v1]\n"
            "  workflow_dispatch:\n"
            "\n"
            "jobs:\n"
            "  build:\n"
            "    needs: [check]\n"
            "    if: needs.check.outputs.ok == 'true'\n"
            "    steps:\n"
            "      - name: Pick main's newest commit\n"
            "        run: |\n"
            "          echo a\n"
            "\n"
            "            echo b  # kept\n"
            "      - uses: actions/checkout@v4\n"
            "        with:\n"
            "          ref: \"x: y\"\n"
            "      -   run: |-\n"
            "            echo c\n"
            "    outputs:\n"
            "    - one\n"
            "    - two\n"
        )
        self.assertEqual(read_workflow(text), {
            "name": "Release",
            "on": {"push": {"branches": ["main", "v1"]}, "workflow_dispatch": None},
            "jobs": {"build": {
                "needs": ["check"],
                "if": "needs.check.outputs.ok == 'true'",
                "steps": [
                    {"name": "Pick main's newest commit", "run": "echo a\n\n  echo b  # kept\n"},
                    {"uses": "actions/checkout@v4", "with": {"ref": "x: y"}},
                    {"run": "echo c"},
                ],
                "outputs": ["one", "two"],
            }},
        })

    def test_it_refuses_what_yaml_refuses_or_it_does_not_read(self) -> None:
        good = "jobs:\n  build:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo a\n"
        self.assertIsInstance(read_workflow(good), dict)
        cases = {
            "a tab in an indent": good.replace("    runs-on", "\truns-on"),
            "a line deeper than its block": good.replace("    steps:", "      steps:"),
            "a dedent that fits no block": good.replace("    steps:", "   steps:"),
            "a repeated key": good + "jobs:\n",
            "a repeated job key": good.replace("    steps:", "    runs-on: macos-15\n    steps:"),
            "an unclosed quote": good.replace("ubuntu-latest", "'ubuntu-latest"),
            "text after a quoted scalar": good.replace("ubuntu-latest", "'ubuntu' latest"),
            "`: ` in a plain scalar": good.replace("echo a", "echo a: b"),
            "a line that is not key: value": good.replace("    runs-on: ubuntu-latest", "    runs-on ubuntu-latest"),
            "a sequence item inside a mapping": good.replace("    steps:", "    - x\n    steps:"),
            "an unclosed flow list": good.replace("ubuntu-latest", "[ubuntu-latest"),
            "an alias": good.replace("ubuntu-latest", "*runner"),
            "a flow mapping": good.replace("ubuntu-latest", "{a: b}"),
            "a quoted flow list item": good.replace("ubuntu-latest", "['a']"),
            "a folded scalar": good.replace("run: echo a", "run: >\n          echo a"),
            "a second document": good + "---\nname: x\n",
            "a plain scalar over two lines": good.replace("echo a", "echo a\n          echo b"),
            "an empty block scalar": good.replace("run: echo a", "run: |"),
            "a block scalar line left of its indent": good.replace(
                "run: echo a", "run: |\n            echo a\n          echo b"
            ),
        }
        cases["a document that is a sequence"] = "- run: echo a\n"
        cases["a document that does not start at column 0"] = "  " + good.replace("\n", "\n  ")
        for name, text in cases.items():
            with self.subTest(name), self.assertRaises(WorkflowYamlError):
                read_workflow(text)
        with self.assertRaisesRegex(WorkflowYamlError, "line 3: a tab in an indent"):
            read_workflow(cases["a tab in an indent"])
        with self.assertRaisesRegex(WorkflowYamlError, "line 3: a tab in an indent"):
            read_workflow(good.replace("    runs-on", "  \t  runs-on"))


class WorkflowHeaderAndConcurrencyTests(unittest.TestCase):
    def test_trigger_reader_reads_past_a_comment_in_the_on_block(self) -> None:
        workflow = "on:\n  workflow_dispatch:\n# extra trigger\n  pull_request:\n    paths: [x]\n\njobs:\n"
        self.assertEqual({"workflow_dispatch", "pull_request"}, set(top_level_triggers(workflow)))

    def test_trigger_reader_refuses_quoted_keys_and_reads_an_on_block_at_the_end(self) -> None:
        quoted = 'on:\n  "pull_request":\n    paths: [x]\n  workflow_dispatch:\njobs:\n'
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            top_level_triggers(quoted)
        for end_key in ('"jobs":', "'jobs':"):
            with self.subTest(end_key), self.assertRaisesRegex(AssertionError, "no trigger header"):
                top_level_triggers(f"on:\n  workflow_dispatch:\n{end_key}\n  build:\n    runs-on: x\n")
        last = "name: x\non:\n  schedule:\n    - cron: \"1 2 * * *\"\n# the end\n"
        self.assertEqual({"schedule": '    - cron: "1 2 * * *"\n'}, top_level_triggers(last))

    def test_trigger_reader_reads_only_whole_header_lines(self) -> None:
        commented = "on: # rare\n  schedule: # nightly\n    - cron: '1 2 * * *'\n\n  workflow_call:\njobs:\n"
        self.assertEqual({"schedule": "    - cron: '1 2 * * *'\n", "workflow_call": ""}, top_level_triggers(commented))
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            top_level_triggers("on:\n  workflow_call:#note\n  workflow_dispatch:\njobs:\n")

    def test_concurrency_reader_reads_only_the_whole_top_level_header(self) -> None:
        commented = "on:\n  workflow_call:\nconcurrency: # one\n  group: g\n\n  cancel-in-progress: true\njobs:\n"
        self.assertEqual(("g", "true"), concurrency(commented))
        for bad in ("concurrency:#one\n  group: g\n  cancel-in-progress: true\n", "jobs:\n  concurrency:\n    group: g\n"):
            with self.subTest(bad=bad), self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
                concurrency(bad)

    def test_concurrency_reader_reads_no_comment_as_a_key_or_a_value(self) -> None:
        decoys = "# group: decoy\n  # cancel-in-progress: false\n"
        workflow = f"concurrency: # one\n{decoys}  group: real # why\n  cancel-in-progress: true\t# why\njobs:\n"
        self.assertEqual(("real", "true"), concurrency(workflow))
        for missing in ("  group: g\n", "  cancel-in-progress: true\n"):
            with self.subTest(missing=missing), self.assertRaisesRegex(AssertionError, "has no"):
                concurrency(f"concurrency:\n{decoys}{missing}jobs:\n")

    def test_concurrency_reader_stops_at_a_key_with_a_comment_after_a_tab(self) -> None:
        workflow = "concurrency:\n  group: g\n  cancel-in-progress: true\nenv:\t# e\n  group: decoy\njobs:\n"
        self.assertEqual(("g", "true"), concurrency(workflow))

    def test_name_reader_reads_the_top_level_name_without_its_comment(self) -> None:
        self.assertEqual("PGSO", workflow_name("name: PGSO # macOS\non:\n  workflow_call:\njobs:\n  a:\n    name: job\n"))
        self.assertEqual("PGSO", workflow_name("on:\n  workflow_call:\nname:\tPGSO\t# tab\njobs:\n"))
        with self.assertRaisesRegex(AssertionError, "has no name"):
            workflow_name("name: # none\non:\n  workflow_call:\njobs:\n  a:\n    name: job\n")

    def test_called_and_dispatched_ignores_comments_and_jobs(self) -> None:
        self.assertTrue(called_and_dispatched("on:\n  workflow_call: # from release\n  workflow_dispatch:\njobs:\n"))
        self.assertFalse(called_and_dispatched("on:\n  # workflow_call:\n  workflow_dispatch:\njobs:\n  a:\n    workflow_call:\n"))


if __name__ == "__main__":
    unittest.main()
