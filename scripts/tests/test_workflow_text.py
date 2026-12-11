from __future__ import annotations

import pathlib
import re
import tempfile
import unittest

from scripts.tests.test_ci_modules import CI, LIST, ci_runs_the_list, listed_modules
from scripts.tests.workflow_text import comment_out, has_line, workflow_files, workflow_jobs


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
        # The deep review of #5025: benchmarks/check_budgets_test.py was in
        # no workflow, the same gap as scripts.tests.test_process_state.
        named = set()
        for workflow in workflow_files():
            named |= named_benchmark_tests(workflow.read_text(encoding="utf-8"))
        benchmarks = pathlib.Path(__file__).resolve().parents[2] / "benchmarks"
        modules = {path.stem for path in benchmarks.glob("*_test.py")}
        self.assertEqual([], sorted(modules - named))
        self.assertEqual({"test_a_test"}, named_benchmark_tests("run: python3 -m unittest benchmarks.test_a_test # benchmarks.b_test\n"))

    def test_every_scripts_test_module_runs_in_a_workflow(self) -> None:
        # The deep review of #5017: the workflows name each module, so a new
        # scripts/tests/test_*.py that no workflow names never runs in CI.
        named = set()
        for workflow in workflow_files():
            named |= named_script_tests(workflow.read_text(encoding="utf-8"))
        # ci.yml runs the modules in scripts/tests/ci_modules.txt, one per line.
        if ci_runs_the_list(CI.read_text(encoding="utf-8")):
            named |= {module.removeprefix("scripts.tests.") for module in listed_modules(LIST.read_text(encoding="utf-8"))}
        modules = {path.stem for path in (pathlib.Path(__file__).parent).glob("test_*.py")}
        self.assertEqual([], sorted(modules - named))

    def test_a_module_named_only_in_a_comment_does_not_count(self) -> None:
        # The ship gate of #5025: a trailing comment on a run line named a
        # module that CI does not run.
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


if __name__ == "__main__":
    unittest.main()
