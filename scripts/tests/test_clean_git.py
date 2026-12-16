"""Every git command a script runs reads only the repository it is pointed
at, whatever the shell set (#6334's follow-up): it is built by
scripts/clean_git.py and run in its environment."""

from __future__ import annotations

import ast
import contextlib
import itertools
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import check_unused_imports, green_main, zig_platform_code
from scripts.clean_git import clean_git_environment, command_name, git_command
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
    if isinstance(node, ast.Constant) and isinstance(node.value, bytes) and node.value.endswith(b"/git"):
        return "names a path to git"
    if isinstance(node, ast.keyword) and node.arg == "shell" and not (isinstance(node.value, ast.Constant) and node.value.value is False):
        return "runs a shell"
    if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name) and node.value.id == "os":
        if node.attr.startswith(OS_STARTS):
            return f"calls os.{node.attr}"
    if isinstance(node, ast.ImportFrom) and node.module == "os" and any(alias.name == "*" or alias.name.startswith(OS_STARTS) for alias in node.names):
        return "imports a program start from os"
    if isinstance(node, ast.Attribute) and node.attr in SHELL_CALLS:
        return f"runs a shell with {node.attr}"
    if isinstance(node, ast.ImportFrom) and node.module in SHELL_MODULES and any(alias.name == "*" or alias.name in SHELL_CALLS for alias in node.names):
        return "imports a shell call"
    return None


# The os functions that start a program, the calls that run a command line
# in a shell with no shell= keyword, and the modules that hold those calls.
# A wildcard import from os or one of those modules brings them in too.
OS_STARTS = ("system", "popen", "exec", "spawn", "posix_spawn")
SHELL_CALLS = ("getoutput", "getstatusoutput", "create_subprocess_shell")
SHELL_MODULES = ("subprocess", "asyncio", "asyncio.subprocess")


def sites(name: str, source: str) -> list[str]:
    """Each place in the file `name`, with the text `source`, that can start
    git outside the door, by its line and why."""
    return [f"{name}:{node.lineno}: {why}" for node in ast.walk(ast.parse(source)) if (why := starts_a_program(node))]


# The test helpers that stage, clone, and list with run_git, so a personal
# ignore file, a global config, or GIT_LITERAL_PATHSPECS cannot change what
# they read (#6347's deep review).
RUN_GIT_TESTS = (
    "scripts/tests/test_check_unused_imports.py",
    "scripts/tests/test_download_verified.py",
    "scripts/tests/test_publish_libfx.py",
    "scripts/tests/test_sdk_package_sizes.py",
    "scripts/tests/test_version_file.py",
    "scripts/tests/test_zig_imports.py",
)


def argv_sites(name: str, source: str) -> list[str]:
    """Each line of the Python file `name`, with the text `source`, that
    holds a command list starting with the git program."""
    return [
        f"{name}:{node.lineno}"
        for node in ast.walk(ast.parse(source))
        if isinstance(node, ast.List) and node.elts and isinstance(node.elts[0], ast.Constant) and node.elts[0].value == "git"
    ]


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
            'subprocess.run([b"/usr/bin/git", b"status"])': "names a path to git",
            "from subprocess import getoutput": "imports a shell call",
            "from subprocess import run, getstatusoutput": "imports a shell call",
            "from asyncio import create_subprocess_shell": "imports a shell call",
            "from asyncio.subprocess import create_subprocess_shell": "imports a shell call",
            "from os import *": "imports a program start from os",
            "from subprocess import *": "imports a shell call",
            "from asyncio import *": "imports a shell call",
            "from asyncio.subprocess import *": "imports a shell call",
        }
        for source, why in cases.items():
            with self.subTest(source):
                self.assertIn(f"x.py:2: {why}", sites("x.py", "import os\n" + source + "\n"))
        for source in ('raise SystemExit("git ls-files failed")', 'subprocess.run(argv, shell=False)', 'zig_platform_code.git(["show"])', "from os import path", "from subprocess import run", "from asyncio import create_subprocess_exec", "from asyncio.subprocess import create_subprocess_exec", "from pathlib import *"):
            with self.subTest(source):
                self.assertEqual([], sites("x.py", source))

    def test_the_listed_test_helpers_start_git_through_run_git(self) -> None:
        self.assertEqual(["x.py:1"], argv_sites("x.py", 'subprocess.run(["git", *args], cwd=root)'))
        self.assertEqual([], argv_sites("x.py", 'fake = pathlib.Path(tmp) / "git"'))
        found = [site for name in RUN_GIT_TESTS for site in argv_sites(name, (ROOT / name).read_text(encoding="utf-8"))]
        self.assertEqual([], found)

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


# The shell twin of DOOR. Git runs in a shell line where a command starts:
# at the line's start, after a separator or an opening, after a word that
# runs the next one (with its options), or after variable assignments; as
# git, \\git, "git", or a path to it.
SHELL_DOOR = "scripts/clean-git.sh"
RUNNER = r"(?:then|do|else|if|elif|while|until|exec|command(?:\s+-p)?|eval|nohup|timeout(?:\s+-[ks]\s+\S+|\s+-\S+)*\s+\S+|stdbuf(?:\s+-[oei]\s+\S+|\s+-\S+)*|time(?:\s+-p)?|nice(?:\s+-n\s*\S+)?|sudo(?:\s+-u\s+\S+|\s+-\S+)*|xargs(?:\s+-\S+)*|env(?:\s+-u\s+\S+|\s+-\S+|\s+\w+=\S*)*|(?:ba)?sh\s+-c)"
ASSIGNMENTS = r"(?:\w+=(?:'[^']*'|\"[^\"]*\"|\S*)\s+)*"
SHELL_GIT = re.compile(rf"(?:^|[;&|({{!`]|\$\(|\b{RUNNER}\s)\s*{ASSIGNMENTS}[\"']?\\?(?:[^\s\"';&|()]*/)?git[\"']?(?=\s|$)")
# The scripts that may fetch with fetch_git, which keeps the shell's
# environment and config, and how many times: a fetch from origin can need
# the developer's or the runner's credentials, GIT_ASKPASS, GIT_SSH_COMMAND,
# or a credential helper in the global config, which clean_git drops.
FETCH_ALLOWED = {
    "scripts/ci-diff-base.sh": 1,
    "scripts/sdk-package-size-base.sh": 1,
}
FETCH_GIT = re.compile(r"(?:^|[\s;&|(!{])fetch_git\s+\S+\s+(\S+)")


def shell_code(text: str) -> list[str]:
    """The lines of a shell script without their comments."""
    return ["" if line.lstrip().startswith("#") else re.sub(r"\s#.*$", "", line) for line in text.split("\n")]


def shell_sites(name: str, text: str) -> list[str]:
    """Each line of the shell script `name` that runs git on its own."""
    return [f"{name}:{number}" for number, code in enumerate(shell_code(text), 1) for _match in SHELL_GIT.finditer(code)]


class ShellGitDoorTests(unittest.TestCase):
    def shell_scripts(self) -> list[str]:
        listed = run_git(ROOT, "ls-files", "-z", "--", "scripts/*.sh").split("\0")
        return [name for name in listed if name and name != SHELL_DOOR]

    def test_no_shell_script_runs_git_but_through_clean_git(self) -> None:
        names = self.shell_scripts()
        self.assertIn("scripts/check-public-surface.sh", names)
        found = [site for name in names for site in shell_sites(name, (ROOT / name).read_text(encoding="utf-8", errors="surrogateescape"))]
        self.assertEqual([], found)

    def test_only_the_allowed_scripts_fetch_with_the_shell_s_environment(self) -> None:
        fetches = {}
        for name in self.shell_scripts():
            for code in shell_code((ROOT / name).read_text(encoding="utf-8", errors="surrogateescape")):
                for match in FETCH_GIT.finditer(code):
                    with self.subTest(name):
                        self.assertEqual("fetch", match.group(1))
                    fetches[name] = fetches.get(name, 0) + 1
        self.assertEqual(FETCH_ALLOWED, fetches)

    def test_a_workflow_that_runs_a_copy_of_a_script_copies_what_it_sources(self) -> None:
        # A step that runs a script from the workflow's own commit in
        # $RUNNER_TEMP must put each file the script sources beside it
        # (#6347's gate: dev-channel-forward.sh ran without clean-git.sh).
        copy = re.compile(r'git show "\$\{GITHUB_SHA\}:scripts/([\w.-]+)" > "\$RUNNER_TEMP/\1"')
        sources = re.compile(r'\nsource "\$\{[a-z_]+%/\*\}/([\w.-]+)"\n')
        checked = 0
        for workflow in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            copied = set(copy.findall(workflow.read_text(encoding="utf-8")))
            for script in sorted(copied):
                for needed in sources.findall((ROOT / "scripts" / script).read_text(encoding="utf-8")):
                    checked += 1
                    with self.subTest(workflow.name, script=script):
                        self.assertIn(needed, copied)
        self.assertGreater(checked, 0)

    def test_a_script_that_runs_git_sources_the_helper(self) -> None:
        for name in self.shell_scripts():
            text = (ROOT / name).read_text(encoding="utf-8", errors="surrogateescape")
            if re.search(r"(?:^|[\s;&|(!{])(?:clean|fetch)_git\s", text):
                with self.subTest(name):
                    self.assertRegex(text, r'\nsource "\$\{[a-z_]+%/\*\}/clean-git\.sh"\n')

    def test_the_shell_guard_reads_git_where_a_command_starts(self) -> None:
        runs = (
            "git status", 'x="$(git rev-parse HEAD)"', "if ! git diff a b; then", "printf x | git hash-object --stdin",
            "command git log", "exec git log", "y=`git log`", '"git" status', "\\git status", "/usr/bin/git status",
            "env -i git status", "env -u GIT_DIR git status", "FOO=1 git status", "GIT_TERMINAL_PROMPT=0 git fetch x",
            "nice git status", "nohup git status", "sudo git status", "time -p git log", "xargs -0 git rm",
            'eval "git status"', "bash -c 'git status'", "timeout 60 git ls-remote origin", "timeout -k 5 60 git log",
            "command -p git status", "stdbuf -oL git log", "stdbuf -o L -e 0 git log",
        )
        for line in runs:
            with self.subTest(line):
                self.assertEqual(["x.sh:1"], shell_sites("x.sh", line))
        self.assertEqual(["x.sh:1", "x.sh:1"], shell_sites("x.sh", "{ git show a; git show b; }"))
        for line in ("printf 'error: git diff failed'", "# git status", "clean_git . status", "fetch_git . fetch origin", "gitk", "echo digit", "x=git-thing", "cd /tmp/git"):
            with self.subTest(line):
                self.assertEqual([], shell_sites("x.sh", line))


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

    def test_the_merge_queue_base_is_fetched_into_the_repository_read_with_git_dir_set(self) -> None:
        # The fetch keeps the shell's environment for credentials, but not
        # GIT_DIR: it fetched into another repository while the next read
        # used this one (#6347's test review).
        base = repository(self.temp / "origin", {"a.txt": "base"})
        subprocess.run(["git", "clone", "-q", "--depth=1", f"file://{self.temp / 'origin'}", str(self.temp / "checkout")], check=True, env=clean_git_environment())
        identity = {"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}
        run_git(self.temp / "origin", "commit", "-q", "--allow-empty", "-m", "queued", **identity)
        repository(self.temp / "other", {"a.txt": "other"})
        event = self.temp / "event.json"
        event.write_text(json.dumps({"merge_group": {"base_sha": base}}))
        result = subprocess.run(
            ["bash", str(ROOT / "scripts" / "ci-diff-base.sh")], cwd=self.temp / "checkout", capture_output=True, text=True,
            env={**os.environ, "GITHUB_EVENT_NAME": "merge_group", "GITHUB_EVENT_PATH": str(event), "GIT_DIR": str(self.temp / "other" / ".git")},
        )
        self.assertEqual((0, base), (result.returncode, result.stdout.strip()), result.stderr)

    def test_clean_git_drops_a_readonly_git_variable(self) -> None:
        mine = self.temp / "mine"
        repository(mine, {"a.txt": "mine"})
        repository(self.temp / "other", {"a.txt": "other"})
        script = f'source "{ROOT / "scripts" / "clean-git.sh"}"; declare -rx GIT_DIR="{self.temp / "other" / ".git"}"; clean_git . rev-parse --absolute-git-dir'
        result = subprocess.run(["bash", "-c", script], cwd=mine, capture_output=True, text=True)
        self.assertEqual((0, str((mine / ".git").resolve())), (result.returncode, result.stdout.strip()), result.stderr)

    def helper(self, script: str, cwd: pathlib.Path, options: str = "-euo pipefail", **variables: str) -> subprocess.CompletedProcess[str]:
        """`script` run by bash after it sources clean-git.sh, with the shell
        `options` (the scripts' own by default), in `cwd` with `variables`
        set."""
        line = f'set {options}; source "{ROOT / "scripts" / "clean-git.sh"}"; {script}'
        return subprocess.run(["bash", "-c", line], cwd=cwd, env={**os.environ, **variables}, capture_output=True, text=True)

    @staticmethod
    def recording_git(folder: pathlib.Path, listing: str) -> tuple[str, pathlib.Path]:
        """A PATH whose git, in `folder`, runs the shell code `listing` for
        `rev-parse --local-env-vars` and creates a file for any other
        command; and that file."""
        ran = folder / "ran"
        fake = folder / "git"
        fake.write_text(f'#!/bin/sh\ncase " $* " in *" --local-env-vars "*) {listing} ;; esac\n: > "{ran}"\n')
        fake.chmod(0o755)
        return f"{folder}{os.pathsep}{os.environ['PATH']}", ran

    def test_clean_git_runs_nothing_when_it_cannot_set_its_own_variables(self) -> None:
        # Also in a shell that goes on after a failed command (set +e).
        for name, options in itertools.product(("GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "LC_ALL"), ("-euo pipefail", "+e")):
            with self.subTest(name, options=options), tempfile.TemporaryDirectory() as temp:
                path, ran = self.recording_git(pathlib.Path(temp), "exit 0")
                result = self.helper(f"declare -rx {name}=C; clean_git . status", self.temp, options, PATH=path)
                self.assertEqual((1, False), (result.returncode, ran.exists()), result.stderr)

    def test_fetch_git_reads_the_repository_clean_git_reads_below_a_ceiling(self) -> None:
        # GIT_CEILING_DIRECTORIES at the checkout kept git from looking up
        # from scripts/, so fetch_git found no repository while clean_git
        # did (#6347's deep review).
        mine = self.temp.resolve() / "mine"
        repository(mine, {"scripts/a.txt": ""})
        for command in ("clean_git", "fetch_git"):
            with self.subTest(command):
                result = self.helper(f"{command} . rev-parse --absolute-git-dir", mine / "scripts", GIT_CEILING_DIRECTORIES=str(mine))
                self.assertEqual((0, str(mine / ".git")), (result.returncode, result.stdout.strip()), result.stderr)

    def test_fetch_git_runs_nothing_without_git_s_list_of_repository_variables(self) -> None:
        # bash ignores a failed process substitution, so fetch_git fetched
        # with GIT_DIR still set when git could not give its list.
        listings = {"git fails": "exit 128", "git lists nothing": "exit 0"}
        for (case, listing), options in itertools.product(listings.items(), ("-euo pipefail", "+e")):
            with self.subTest(case, options=options), tempfile.TemporaryDirectory() as temp:
                path, ran = self.recording_git(pathlib.Path(temp), listing)
                result = self.helper("fetch_git . fetch origin", self.temp, options, PATH=path, GIT_DIR=str(self.temp / "other" / ".git"))
                self.assertEqual((1, False), (result.returncode, ran.exists()), result.stderr)
                self.assertIn("fetch_git cannot read the variables", result.stderr)

    def test_fetch_git_reads_git_s_list_without_its_trace(self) -> None:
        # GIT_TRACE=/dev/stdout wrote git's trace into the list, and bash
        # refused each trace line as a variable name.
        mine = repository(self.temp / "mine", {"a.txt": "mine"})
        repository(self.temp / "other", {"a.txt": "other"})
        result = self.helper("fetch_git . rev-parse HEAD", self.temp / "mine", GIT_TRACE="/dev/stdout", GIT_DIR=str(self.temp / "other" / ".git"))
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(mine, result.stdout.splitlines())

    def test_green_main_names_a_deleted_working_folder_as_git_s_error(self) -> None:
        # Making "." absolute asked the OS for the working folder, which
        # raised FileNotFoundError when it was deleted (#6338's review).
        gone = self.temp / "gone"
        gone.mkdir()
        with contextlib.chdir(gone):
            gone.rmdir()
            self.assertEqual(os.curdir, git_command(os.curdir, "status")[2])
            with self.assertRaisesRegex(green_main.GreenMainError, "^git rev-list failed with status"):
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
