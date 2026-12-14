"""Every git command a script runs reads only the repository it is pointed
at, whatever the shell set (#6334's follow-up): it is built by
scripts/clean_git.py and run in its environment."""

from __future__ import annotations

import ast
import contextlib
import os
import pathlib
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import check_unused_imports, zig_platform_code
from scripts.pgso import repository_copy
from scripts.tests.git_env import run_git

ROOT = pathlib.Path(__file__).resolve().parents[2]
# The one file that names the git program: every other script builds its
# command with git_command.
DOOR = "scripts/clean_git.py"


def is_test(name: str) -> bool:
    parts = name.split("/")
    return "tests" in parts or parts[-1].startswith("test_") or parts[-1].endswith("_test.py")


def repository(folder: pathlib.Path, files: dict[str, str]) -> str:
    """A repository at `folder` with `files` committed; its HEAD."""
    folder.mkdir(parents=True)
    run_git(folder, "init", "-q")
    for name, text in files.items():
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        (folder / name).write_text(text)
    run_git(folder, "add", "-A")
    identity = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
    run_git(folder, "commit", "-q", "-m", "files", **identity)
    return run_git(folder, "rev-parse", "HEAD").strip()


class GitDoorTests(unittest.TestCase):
    def test_no_script_names_the_git_program_but_the_door(self) -> None:
        # A script that starts git on its own inherits GIT_DIR,
        # GIT_LITERAL_PATHSPECS, and personal config. Every tracked Python
        # file under scripts/ and benchmarks/ that is not a test is read; the
        # word "git" as a value is how a command names the program.
        listed = run_git(ROOT, "ls-files", "-z", "--", "scripts/*.py", "benchmarks/*.py").split("\0")
        names = [name for name in listed if name and not is_test(name) and name != DOOR]
        self.assertIn("scripts/check_boundaries.py", names)
        found = []
        for name in names:
            for node in ast.walk(ast.parse((ROOT / name).read_text(encoding="utf-8"))):
                if isinstance(node, ast.Constant) and node.value == "git":
                    found.append(f"{name}:{node.lineno}")
        self.assertEqual([], found)


class CleanGitScriptTests(unittest.TestCase):
    """A script that runs git lists, reads, and copies its own repository,
    whatever the shell set."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = pathlib.Path(temp.name)

    def test_the_unused_import_check_lists_its_files_with_literal_pathspecs_set(self) -> None:
        # The check lists src/*.zig, a pattern that GIT_LITERAL_PATHSPECS
        # reads as a file name, so it listed nothing and passed.
        repository(self.temp / "repo", {"src/a.zig": "", "src/core/b.zig": ""})
        with mock.patch.dict(os.environ, {"GIT_LITERAL_PATHSPECS": "1"}):
            self.assertEqual(["src/a.zig", "src/core/b.zig"], check_unused_imports.tracked_zig_files(self.temp / "repo"))

    def test_the_platform_check_reads_its_own_repository_with_git_dir_set(self) -> None:
        mine = repository(self.temp / "mine", {"a.txt": "mine"})
        repository(self.temp / "other", {"a.txt": "other"})
        with contextlib.chdir(self.temp / "mine"), mock.patch.dict(os.environ, {"GIT_DIR": str(self.temp / "other" / ".git")}):
            result = zig_platform_code.git(["rev-parse", "HEAD"])
        self.assertEqual(mine, result.stdout.decode().strip())

    def test_the_streamed_archive_copies_its_own_repository_with_git_dir_set(self) -> None:
        mine = repository(self.temp / "mine", {"a.txt": "mine"})
        repository(self.temp / "other", {"a.txt": "other"})
        folder = self.temp / "copy"
        folder.mkdir()
        with mock.patch.dict(os.environ, {"GIT_DIR": str(self.temp / "other" / ".git")}):
            repository_copy._extract(self.temp / "mine", mine, folder)
        self.assertEqual("mine", (folder / "a.txt").read_text())


if __name__ == "__main__":
    unittest.main()
