"""Checks scripts/tests/job_files.py, which follows the files a GitHub Actions
job runs and loads."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

from scripts.tests.git_env import run_git
from scripts.tests.job_files import files_job_runs, files_job_steps_name, files_python_file_imports


class JobFilesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        run_git(self.root, "init", "-q")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write(self, path: str, content: str = "") -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def test_a_shell_line_that_starts_with_a_dash_stays_in_its_step(self) -> None:
        self.write("tests/e2e/after.ts")
        self.write("after.ts")
        job = """\
    steps:
      - uses: actions/checkout@v4
      - name: Print a list, then run a file
        working-directory: tests/e2e
        run: |
          cat <<EOF
          - item
          EOF
          bun after.ts
"""
        self.assertEqual({"tests/e2e/after.ts"}, files_job_steps_name(self.root, job))

    def test_a_relative_import_above_the_top_package_loads_nothing(self) -> None:
        self.write("scripts/__init__.py")
        self.write("scripts/sub/__init__.py")
        self.write("scripts/near.py")
        self.write("scripts/bar.py")
        self.write("bar.py")
        self.write("scripts/sub/foo.py", "\n".join((
            "from .. import near",
            "from ... import bar",
            "from ...bar import thing",
            "from .... import bar",
            "",
        )))
        self.assertEqual(
            {"scripts/__init__.py", "scripts/near.py"},
            files_python_file_imports(self.root, "scripts/sub/foo.py"),
        )

    def test_unittest_modules_and_npm_prefix_scripts_are_followed(self) -> None:
        self.write("scripts/__init__.py")
        self.write("scripts/tests/__init__.py")
        self.write("scripts/tests/test_one.py", "from scripts import helper\n")
        self.write("scripts/tests/test_two.py")
        self.write("scripts/helper.py")
        self.write("scripts/unrun.py")
        self.write("sdk/package.json", '{"scripts": {"test:node": "node tests/test-node.mjs"}}\n')
        self.write("sdk/tests/test-node.mjs", 'import { load } from "../node.js";\n')
        self.write("sdk/node.js")
        self.write("tests/test-node.mjs")
        job = """\
    steps:
      - run: python3 -m unittest scripts.tests.test_one scripts.tests.test_two -q
      - run: npm run --prefix sdk test:node
"""
        self.assertEqual({
            "scripts/__init__.py",
            "scripts/tests/__init__.py",
            "scripts/tests/test_one.py",
            "scripts/tests/test_two.py",
            "scripts/helper.py",
            "sdk/tests/test-node.mjs",
            "sdk/node.js",
        }, files_job_runs(self.root, job))


if __name__ == "__main__":
    unittest.main()
