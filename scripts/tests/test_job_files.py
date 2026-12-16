"""Checks scripts/tests/job_files.py, which follows the files a GitHub Actions
job runs and loads."""

from __future__ import annotations

import pathlib
import tempfile
import unittest

from scripts.tests.git_env import run_git
from scripts.tests.job_files import (
    files_job_runs,
    files_job_steps_name,
    files_one_file_loads,
    files_python_file_imports,
    files_shell_text_names,
)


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

    def test_a_comment_after_steps_still_splits_the_steps(self) -> None:
        self.write("tests/e2e/first.ts")
        self.write("tests/e2e/other.ts")
        job = """\
    steps: # each step runs on its own
      - name: First
        working-directory: tests/e2e
        run: bun first.ts
      - name: Other
        run: bun other.ts
"""
        self.assertEqual({"tests/e2e/first.ts"}, files_job_steps_name(self.root, job))

    def test_a_package_that_runs_itself_through_another_prefix_is_read_once(self) -> None:
        self.write("sdk/package.json", '{"scripts": {"loop": "npm run --prefix ../sdk loop"}}\n')
        started: set[tuple[pathlib.Path, str]] = set()
        files_shell_text_names(self.root, self.root, "npm run --prefix sdk loop", started)
        self.assertEqual(1, len(started))

    def test_a_package_outside_the_repository_is_not_read(self) -> None:
        with tempfile.TemporaryDirectory() as parent:
            root = pathlib.Path(parent) / "repo"
            (root / "scripts").mkdir(parents=True)
            (root / "scripts" / "inside.py").write_text("", encoding="utf-8")
            run_git(root, "init", "-q")
            outside = pathlib.Path(parent) / "outside"
            outside.mkdir()
            (outside / "package.json").write_text(
                '{"scripts": {"go": "python3 ../repo/scripts/inside.py"}}\n', encoding="utf-8")
            job = """\
    steps:
      - run: npm run --prefix ../outside go
"""
            self.assertEqual(set(), files_job_runs(root, job))

    def test_a_script_reads_its_paths_from_the_folder_it_moves_to(self) -> None:
        self.write("tests/e2e/runner/run.sh", "\n".join((
            "./before.sh",
            "CDPATH='' cd -- \"$(dirname -- \"$0\")/..\"",
            "bun test ./suite/",
            "",
        )))
        self.write("tests/e2e/runner/before.sh")
        self.write("tests/e2e/runner/suite/wrong.test.ts")
        self.write("tests/e2e/suite/one.test.ts")
        self.assertEqual(
            {"tests/e2e/runner/before.sh", "tests/e2e/suite/one.test.ts"},
            files_one_file_loads(self.root, "tests/e2e/runner/run.sh"),
        )

    def test_a_cd_inside_a_command_substitution_does_not_move_the_script(self) -> None:
        self.write("tests/e2e/runner/run.sh", "\n".join((
            "root=\"$(CDPATH='' cd -- \"$(dirname -- \"$0\")/..\" && pwd)\"",
            "bun test ./suite/",
            "",
        )))
        self.write("tests/e2e/runner/suite/one.test.ts")
        self.write("tests/e2e/suite/wrong.test.ts")
        self.assertEqual(
            {"tests/e2e/runner/suite/one.test.ts"},
            files_one_file_loads(self.root, "tests/e2e/runner/run.sh"),
        )

    def test_a_decision_script_counts_only_what_it_starts(self) -> None:
        for script in ("scripts/detect-ci-need.sh", "scripts/detect-macos-need.sh",
                       "scripts/detect-session-compat-need.sh"):
            with self.subTest(script):
                self.write("scripts/watched.sh")
                self.write("scripts/started.sh")
                self.write(script, "\n".join((
                    '. "$(dirname "$0")/started.sh"',
                    "case $path in",
                    "  scripts/watched.sh) needed=true ;;",
                    "esac",
                    "",
                )))
                self.assertEqual({"scripts/started.sh"}, files_one_file_loads(self.root, script))


if __name__ == "__main__":
    unittest.main()
