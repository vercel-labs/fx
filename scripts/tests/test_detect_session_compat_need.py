"""Checks scripts/detect-session-compat-need.sh, which decides whether a change
needs the Session compatibility check (.github/workflows/session-compat.yml)."""

from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

from scripts.tests.git_env import run_git
from scripts.tests.job_files import files_job_runs
from scripts.tests.workflow_text import workflow_jobs


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "detect-session-compat-need.sh"
WORKFLOW = ".github/workflows/session-compat.yml"
AUTHOR = {
    "GIT_AUTHOR_NAME": "Test",
    "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "Test",
    "GIT_COMMITTER_EMAIL": "test@example.com",
}
# Files whose change needs the check, one of each pattern in the detector.
NEEDED_PATHS = (
    "src/core/session/session_adapter.zig",
    "src/core/session_manager/log.zig",
    "src/core/compactor/compactor.zig",
    "tests/e2e/session-compat/run.sh",
    "tests/e2e/saved-sessions.ts",
    "tests/e2e/tmux-helpers.ts",
    "tests/e2e/fixtures/held-replies.ts",
    "tests/e2e/fx-spawn.ts",
    "tests/evals/eval-helpers.ts",
    "build.zig",
    "build.zig.zon",
    WORKFLOW,
    "scripts/detect-session-compat-need.sh",
    "scripts/clean-git.sh",
    "scripts/ci-diff-base.sh",
)
# Files near those that do not need it.
NOT_NEEDED_PATHS = (
    "README.md",
    "src/core/agent/loop.zig",
    "src/core/session_sink_notes.zig",
    "src/ui/composer.zig",
    "tests/e2e/sessions.test.ts",
    "tests/e2e/fixtures/fake-gateway.ts",
    "scripts/detect-ci-need.sh",
    ".github/workflows/ci.yml",
)


def files_each_job_runs(root: pathlib.Path = REPO_ROOT) -> dict[str, set[str]]:
    """Map each job of session-compat.yml to the files of the repository at
    `root` it runs (`job_files.files_job_runs`)."""
    workflow = (root / WORKFLOW).read_text(encoding="utf-8")
    return {job: files_job_runs(root, body) for job, body in workflow_jobs(workflow).items()}


class DetectSessionCompatNeedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name) / "repo"
        self.root.mkdir()
        self.output = pathlib.Path(self.temp.name) / "output"
        self.summary = pathlib.Path(self.temp.name) / "summary"
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": self.temp.name,
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        self.git("init", "-q")
        self.write("README.md", "fx\n")
        self.base = self.commit("base")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def git(self, *args: str) -> str:
        return run_git(self.root, *args, **AUTHOR).strip()

    def write(self, path: str, content: str) -> None:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def detect(self, *args: str, shell: str = "bash", **env: str) -> subprocess.CompletedProcess[str]:
        self.output.write_text("", encoding="utf-8")
        self.summary.write_text("", encoding="utf-8")
        return subprocess.run(
            [shell, str(SCRIPT_PATH), *args],
            cwd=self.root,
            env={**self.env, "GITHUB_OUTPUT": str(self.output), "GITHUB_STEP_SUMMARY": str(self.summary), **env},
            capture_output=True,
            text=True,
        )

    def assert_needed(self, needed: bool, *args: str, shell: str = "bash", **env: str) -> str:
        result = self.detect(*(args or (self.base, "HEAD")), shell=shell, **env)
        text = result.stdout + result.stderr
        self.assertEqual(0, result.returncode, text)
        self.assertEqual(f"needed={str(needed).lower()}\n", self.output.read_text(encoding="utf-8"), text)
        return text

    def test_a_wrong_argument_count_is_a_usage_error(self) -> None:
        for args in ((), ("HEAD",), ("HEAD", "HEAD", "HEAD")):
            with self.subTest(args=args):
                result = self.detect(*args)
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertIn("usage:", result.stderr)
                self.assertEqual("", self.output.read_text(encoding="utf-8"))

    def test_a_revision_git_cannot_read_fails_without_an_answer(self) -> None:
        canary = pathlib.Path(self.temp.name) / "ran"
        for base in ("no-such-revision", f"HEAD;touch {canary}", "$(touch " + str(canary) + ")"):
            with self.subTest(base=base):
                result = self.detect(base, "HEAD")
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                self.assertIn("cannot read the change", result.stderr)
                self.assertEqual("", self.output.read_text(encoding="utf-8"))
                self.assertFalse(canary.exists())

    def test_each_session_path_needs_the_check(self) -> None:
        for path in NEEDED_PATHS:
            with self.subTest(path=path):
                self.write(path, f"// {path}\n")
                self.commit(path)
                text = self.assert_needed(True)
                self.assertIn(f"  {path}\n", text)
                self.assertIn(f"- {path}\n", self.summary.read_text(encoding="utf-8"))
                self.base = self.git("rev-parse", "HEAD")

    def test_a_change_to_other_files_does_not_need_the_check(self) -> None:
        for path in NOT_NEEDED_PATHS:
            self.write(path, f"// {path}\n")
        self.commit("head")
        self.assert_needed(False)
        self.assertIn("nothing to run", self.summary.read_text(encoding="utf-8"))

    def test_a_change_that_needs_nothing_runs_in_the_system_bash(self) -> None:
        # macOS ships Bash 3.2 as /bin/bash, where set -u refuses an empty
        # array's "${reasons[@]}", and a developer may run the detector there.
        self.write("README.md", "fx docs\n")
        self.commit("head")
        for args in ((self.base, "HEAD"), ("HEAD", "HEAD")):
            with self.subTest(args=args):
                self.assertEqual("needed=false\n", self.assert_needed(False, *args, shell="/bin/bash"))
                self.assertIn("nothing to run", self.summary.read_text(encoding="utf-8"))
        self.write("build.zig", "// build\n")
        self.commit("build")
        self.assertIn("  build.zig\n", self.assert_needed(True, "HEAD~1", "HEAD", shell="/bin/bash"))

    def test_no_change_does_not_need_the_check(self) -> None:
        self.assert_needed(False, "HEAD", "HEAD")

    def test_a_request_needs_the_check_for_any_change(self) -> None:
        text = self.assert_needed(True, "HEAD", "HEAD", SESSION_COMPAT_REQUESTED="push")
        self.assertIn("requested: push", text)
        self.assertIn("- requested: push\n", self.summary.read_text(encoding="utf-8"))

    def test_a_request_needs_no_revision_git_can_read(self) -> None:
        self.assert_needed(True, "no-such-revision", "HEAD", SESSION_COMPAT_REQUESTED="workflow_dispatch")

    def test_the_corpus_job_runs_the_corpus_and_the_detect_job_only_what_it_starts(self) -> None:
        runs = files_each_job_runs()
        corpus = {
            "tests/e2e/session-compat/run.sh",
            "tests/e2e/session-compat/session-compat.test.ts",
            "tests/e2e/saved-sessions.ts",
            "tests/e2e/fx-spawn.ts",
            "tests/e2e/tmux-helpers.ts",
            "tests/evals/eval-helpers.ts",
        }
        self.assertLessEqual(corpus, runs["corpus"])
        self.assertEqual(
            {"scripts/ci-diff-base.sh", "scripts/clean-git.sh", "scripts/detect-session-compat-need.sh"},
            runs["detect"],
        )

    def test_every_file_a_job_of_the_workflow_runs_starts_the_check(self) -> None:
        runs = files_each_job_runs()
        self.assertIn("scripts/ci-diff-base.sh", runs["detect"])
        for job, paths in sorted(runs.items()):
            for path in sorted(paths):
                with self.subTest(job=job, path=path):
                    # Each job changes the file anew, so no commit is empty.
                    self.write(path, f"// {job} {path}\n")
                    self.commit(path)
                    self.assert_needed(True, "HEAD~1", "HEAD")


if __name__ == "__main__":
    unittest.main()
