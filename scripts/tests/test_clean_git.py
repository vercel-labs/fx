"""Every git command a script runs reads only the repository it is pointed
at, whatever the shell set (#6334's follow-up): it is built by
scripts/clean_git.py and run in its environment."""

from __future__ import annotations

import ast
import contextlib
import os
import pathlib
import re
import shutil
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


# The shell twin of DOOR, and git in command position in a shell line: at
# its start, after a separator or an opening, or after a word that runs the
# next one.
SHELL_DOOR = "scripts/clean-git.sh"
SHELL_GIT = re.compile(r"(?:^|[;&|({!`]|\$\(|\b(?:then|do|else|if|elif|while|until|exec|command|time|xargs|env)\s)\s*git(?=\s|$)")
# The bare git commands a shell script may run, by script and command. Each
# fetches from origin, which can need the developer's or the runner's
# credentials: GIT_ASKPASS, GIT_SSH_COMMAND, or a credential helper in the
# global config, which the clean environment drops.
SHELL_ALLOWED = {
    ("scripts/ci-diff-base.sh", "git fetch"),
    ("scripts/sdk-package-size-base.sh", "git fetch"),
}


def shell_sites(name: str, text: str) -> list[str]:
    """Each line of the shell script `name` that runs git on its own, and
    the command, unless SHELL_ALLOWED names it."""
    found = []
    for number, line in enumerate(text.split("\n"), 1):
        code = "" if line.lstrip().startswith("#") else re.sub(r"\s#.*$", "", line)
        for match in SHELL_GIT.finditer(code):
            command = " ".join(code[match.end() - 3 :].split()[:2])
            if (name, command) not in SHELL_ALLOWED:
                found.append(f"{name}:{number}: {command}")
    return found


class ShellGitDoorTests(unittest.TestCase):
    def shell_scripts(self) -> list[str]:
        listed = run_git(ROOT, "ls-files", "-z", "--", "scripts/*.sh").split("\0")
        return [name for name in listed if name and name != SHELL_DOOR]

    def test_no_shell_script_runs_git_but_through_clean_git(self) -> None:
        names = self.shell_scripts()
        self.assertIn("scripts/check-public-surface.sh", names)
        found = [site for name in names for site in shell_sites(name, (ROOT / name).read_text(encoding="utf-8", errors="surrogateescape"))]
        self.assertEqual([], found)

    def test_each_allowed_command_is_still_there(self) -> None:
        # An allowed command that a script no longer runs would let a new
        # bare call of the same words pass unseen.
        for name, command in sorted(SHELL_ALLOWED):
            with self.subTest(name):
                text = (ROOT / name).read_text(encoding="utf-8")
                self.assertTrue(any(SHELL_GIT.search(line) and command in line for line in text.split("\n")))

    def test_a_script_that_runs_clean_git_sources_it(self) -> None:
        for name in self.shell_scripts():
            text = (ROOT / name).read_text(encoding="utf-8", errors="surrogateescape")
            if re.search(r"(?:^|[\s;&|(!{])clean_git\s", text):
                with self.subTest(name):
                    self.assertRegex(text, r'\nsource "\$\{[a-z_]+%/\*\}/clean-git\.sh"\n')

    def test_the_shell_guard_reads_git_in_command_position(self) -> None:
        for line in ('git status', 'x="$(git rev-parse HEAD)"', 'if ! git diff a b; then', '{ git show a; git show b; }', 'printf x | git hash-object --stdin', 'command git log', 'exec git log', 'y=`git log`'):
            with self.subTest(line):
                self.assertNotEqual([], shell_sites("x.sh", line))
        self.assertEqual(["x.sh:1: git show", "x.sh:1: git show"], shell_sites("x.sh", '{ git show a; git show b; }'))
        for line in ("printf 'error: git diff failed'", "# git status", "clean_git . status", "gitk", "echo digit", "x=git-thing"):
            with self.subTest(line):
                self.assertEqual([], shell_sites("x.sh", line))
        self.assertEqual([], shell_sites("scripts/ci-diff-base.sh", 'git fetch --quiet origin "$base"'))
        self.assertEqual(["scripts/ci-diff-base.sh:1: git log"], shell_sites("scripts/ci-diff-base.sh", 'git log "$base"'))
        self.assertEqual(["scripts/other.sh:1: git fetch"], shell_sites("scripts/other.sh", 'git fetch origin'))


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

    def public_surface(self, files: dict[str, str], **variables: str) -> subprocess.CompletedProcess[bytes]:
        """check-public-surface.sh run in a repository of `files` with
        `variables` set; the script and its helpers come from this tree."""
        repo = self.temp / "repo"
        repository(repo, files)
        for name in ("check-public-surface.sh", "zig_imports.py", "clean-git.sh"):
            shutil.copy(ROOT / "scripts" / name, repo / "scripts" / name)
        # The render fixture the check audits, as this tree has it.
        capture = "tests/e2e/fixtures/fx-render-bug-20260510-075848.tar.gz"
        (repo / capture).parent.mkdir(parents=True)
        shutil.copy(ROOT / capture, repo / capture)
        run_git(repo, "add", "-A")
        return subprocess.run(["bash", "scripts/check-public-surface.sh"], cwd=repo, env={**os.environ, **variables}, capture_output=True)

    def test_the_public_surface_check_reads_its_own_repository_with_git_dir_set(self) -> None:
        # With GIT_DIR at another repository it read that one, and passed.
        repository(self.temp / "other", {"a.txt": "nothing"})
        result = self.public_surface({"scripts/a.txt": "", "notes.txt": "see " + "/Users" + "/alice/work\n"}, GIT_DIR=str(self.temp / "other" / ".git"))
        self.assertEqual(1, result.returncode, result.stderr)
        self.assertIn(b"notes.txt", result.stderr)

    def test_the_public_surface_check_leaves_itself_out_with_literal_pathspecs_set(self) -> None:
        # GIT_LITERAL_PATHSPECS read `:(exclude)...` as a file name, so the
        # check read its own patterns and failed a clean tree.
        result = self.public_surface({"scripts/a.txt": "", "notes.txt": "clean\n"}, GIT_LITERAL_PATHSPECS="1")
        self.assertEqual(0, result.returncode, result.stderr)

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
