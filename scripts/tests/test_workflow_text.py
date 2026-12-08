from __future__ import annotations

import pathlib
import re
import tempfile
import unittest

from scripts.tests.workflow_text import comment_out, has_line, workflow_files, workflow_jobs


class ScriptTestsInCiTests(unittest.TestCase):
    def test_every_scripts_test_module_runs_in_a_workflow(self) -> None:
        # The deep review of #5017: the workflows name each module, so a new
        # scripts/tests/test_*.py that no workflow names never runs in CI.
        named = set()
        for workflow in workflow_files():
            for line in workflow.read_text(encoding="utf-8").splitlines():
                if line.lstrip().startswith("#"):
                    continue
                named.update(re.findall(r"\bscripts\.tests\.(test_\w+)", line))
        modules = {path.stem for path in (pathlib.Path(__file__).parent).glob("test_*.py")}
        self.assertEqual([], sorted(modules - named))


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
