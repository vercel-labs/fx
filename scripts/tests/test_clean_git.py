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

from scripts import check_unused_imports, green_main, zig_platform_code
from scripts.clean_git import command_name, git_command
from scripts.pgso import repository_copy
from scripts.tests.git_env import run_git

ROOT = pathlib.Path(__file__).resolve().parents[2]
# The one file that names the git program: every other script builds its
# command with git_command.
DOOR = "scripts/clean_git.py"


def is_test(name: str) -> bool:
    """Whether `name` is a test by its folder's own rule: under scripts/, a
    file in a tests folder or named test_*.py; under benchmarks/, one named
    *_test.py."""
    parts = name.split("/")
    if parts[0] == "benchmarks":
        return parts[-1].endswith("_test.py")
    return "tests" in parts or parts[-1].startswith("test_")


def starts_a_program(node: ast.AST) -> str | None:
    """Why `node` can start git outside the door, or None: the program's
    name or a path to it as a value, a shell that would read a command
    line, or an os call that starts a program by its own lookup."""
    if isinstance(node, ast.Constant) and node.value in ("git", b"git"):
        return "names git"
    if isinstance(node, ast.Constant) and isinstance(node.value, str) and node.value.endswith("/git"):
        return "names a path to git"
    if isinstance(node, ast.keyword) and node.arg == "shell" and not (isinstance(node.value, ast.Constant) and node.value.value is False):
        return "runs a shell"
    if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id == "os":
        if node.attr.startswith(OS_STARTS):
            return f"calls os.{node.attr}"
    if isinstance(node, ast.ImportFrom) and node.module == "os" and any(alias.name.startswith(OS_STARTS) for alias in node.names):
        return "imports a program start from os"
    if isinstance(node, ast.Attribute) and node.attr in SHELL_CALLS:
        return f"runs a shell with {node.attr}"
    return None


# The os functions that start a program, and the calls that run a command
# line in a shell with no shell= keyword.
OS_STARTS = ("system", "popen", "exec", "spawn", "posix_spawn")
SHELL_CALLS = ("getoutput", "getstatusoutput", "create_subprocess_shell")


def sites(name: str, source: str) -> list[str]:
    """Each place in the file `name`, with the text `source`, that can start
    git outside the door, by its line and why."""
    return [f"{name}:{node.lineno}: {why}" for node in ast.walk(ast.parse(source)) if (why := starts_a_program(node))]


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
        # file under scripts/ and benchmarks/ that is not a test is read: the
        # word "git" or a path to it as a value is how a command names the
        # program, and a shell or an os call could start it from a command
        # line. A name built at run time, such as "g" + "it", is not read.
        listed = run_git(ROOT, "ls-files", "-z", "--", "scripts/*.py", "benchmarks/*.py").split("\0")
        names = [name for name in listed if name and not is_test(name) and name != DOOR]
        self.assertIn("scripts/check_boundaries.py", names)
        found = [site for name in names for site in sites(name, (ROOT / name).read_text(encoding="utf-8"))]
        self.assertEqual([], found)


    def test_the_guard_reads_each_way_to_start_a_program(self) -> None:
        # Each case on line 2, so the line a site names is checked too.
        cases = {
            'subprocess.run(["git", "status"])': "names git",
            'GIT = b"git"': "names git",
            'subprocess.run(["/usr/bin/git", "status"])': "names a path to git",
            'subprocess.run("git status", shell=True)': "runs a shell",
            'os.system("git status")': "calls os.system",
            'os.execvp(program, argv)': "calls os.execvp",
            "from os import system": "imports a program start from os",
            'subprocess.getoutput("git status")': "runs a shell with getoutput",
            'asyncio.create_subprocess_shell("git status")': "runs a shell with create_subprocess_shell",
        }
        for source, why in cases.items():
            with self.subTest(source):
                self.assertIn(f"x.py:2: {why}", sites("x.py", "import os\n" + source + "\n"))
        for source in ('raise SystemExit("git ls-files failed")', 'subprocess.run(argv, shell=False)', 'zig_platform_code.git(["show"])', "from os import path"):
            with self.subTest(source):
                self.assertEqual([], sites("x.py", source))

    def test_a_test_is_known_by_its_folder_s_own_rule(self) -> None:
        for name, test in {
            "scripts/tests/git_env.py": True,
            "scripts/pgso/tests/test_addon.py": True,
            "scripts/test_helper.py": True,
            "benchmarks/first_frame_test.py": True,
            "scripts/green_main.py": False,
            "scripts/x_test.py": False,
            "benchmarks/check_budgets.py": False,
        }.items():
            with self.subTest(name):
                self.assertEqual(test, is_test(name))

    def test_a_command_is_named_by_its_own_words(self) -> None:
        self.assertEqual("git rev-list", command_name(git_command(os.curdir, "rev-list", "HEAD")))
        self.assertEqual("gh api", command_name(["gh", "api", "x"]))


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

    def test_a_relative_root_is_the_folder_named_from_the_current_one(self) -> None:
        # A caller that starts git in `root` and gives git -C `root` named a
        # relative root twice (#6338's test review).
        repository(self.temp / "repo", {"src/a.zig": ""})
        with contextlib.chdir(self.temp):
            self.assertEqual(["src/a.zig"], check_unused_imports.tracked_zig_files(pathlib.Path("repo")))

    def test_green_main_names_the_git_command_that_failed(self) -> None:
        with contextlib.chdir(self.temp), self.assertRaisesRegex(green_main.GreenMainError, "^git rev-list failed with status 128"):
            green_main.first_parent_history("HEAD", green_main.run_child)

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
