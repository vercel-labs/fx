"""Runs the change detectors of the merge queue's required checks on queue commits.

A merge queue commit can sit on the pull requests queued before it, or on the
other commits of a rebased pull request, so its first parent is not always the
queue's base. Each test builds such a queue in a throwaway repository, clones
it as the workflow's checkout does, and runs the workflow's own detection step
there with a `merge_group` event.
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from scripts.tests.workflow_text import step_index

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOWS = REPO_ROOT / ".github" / "workflows"

# Each required check's detection step: its workflow, the step's name line,
# the env its expressions give a merge_group event, and the output that a
# change to every watched path below must set.
DETECTORS = {
    "pr": (
        "pr.yml",
        "      - name: Choose the checks\n",
        {"EVENT_NAME": "merge_group", "BASE_SHA": "", "HEAD_SHA": "", "PR_LABELS": ""},
        '"tla-mcp"',
    ),
}

# One change that every detector above acts on.
WATCHED = ("src/mcp/engine.zig", "src/tools/shell/shell.zig", "build.zig")


def run_block(workflow: str, name_line: str) -> str:
    """Returns the shell script of the step that starts with `name_line`."""
    start = step_index(workflow, name_line) + len(name_line)
    lines = workflow[start:].splitlines()
    for index, line in enumerate(lines):
        if line.startswith("        run: |"):
            body = []
            for text in lines[index + 1 :]:
                if text and not text.startswith(" " * 10):
                    break
                body.append(text[10:])
            return "\n".join(body) + "\n"
        if line.startswith("        run: "):
            return line[len("        run: ") :] + "\n"
        if line.startswith("      - "):
            break
    raise AssertionError(f"no run block after {name_line.strip()}")


def isolated_env(home: pathlib.Path, **extra: str) -> dict[str, str]:
    """git without the user's or the system's config or any GIT_* variable."""
    return {
        "PATH": os.environ["PATH"],
        "HOME": str(home),
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        **extra,
    }


class RunBlockTests(unittest.TestCase):
    STEP = "      - name: Decide\n"

    def test_a_deeper_copy_of_the_step_line_is_not_the_step(self) -> None:
        # The step is found by its own name line, not by a substring, so a
        # deeper copy in a block scalar does not come first.
        workflow = "    steps:\n      - name: Doc\n        run: |\n            - name: Decide\n          echo doc\n      - name: Decide\n        run: echo real\n"
        self.assertEqual("echo real\n", run_block(workflow, self.STEP))

    def test_only_a_deeper_copy_of_the_step_line_is_no_step(self) -> None:
        workflow = "    steps:\n      - name: Doc\n        run: |\n            - name: Decide\n"
        with self.assertRaisesRegex(ValueError, "no step line"):
            run_block(workflow, self.STEP)


class MergeGroupBaseTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.origin = self.root / "origin"
        self.origin.mkdir()
        self.git(self.origin, "init", "-q", "-b", "main")
        for path in (*WATCHED, "docs/guide.md"):
            self.write(self.origin, path, "base\n")
        platform_list = "tests/e2e/macos-platform-tests.json"
        self.write(self.origin, platform_list, (REPO_ROOT / platform_list).read_text(encoding="utf-8"))
        self.commit(self.origin, "base")
        self.base_sha = self.rev(self.origin, "HEAD")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, repo: pathlib.Path, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(repo), *args],
            check=True,
            capture_output=True,
            text=True,
            env=isolated_env(self.home),
        ).stdout

    def rev(self, repo: pathlib.Path, name: str) -> str:
        return self.git(repo, "rev-parse", name).strip()

    @staticmethod
    def write(repo: pathlib.Path, path: str, text: str) -> None:
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text(text, encoding="utf-8")

    def commit(self, repo: pathlib.Path, message: str) -> None:
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-q", "-m", message)

    def branch_with(self, name: str, paths: tuple[str, ...]) -> None:
        self.git(self.origin, "checkout", "-q", "-B", name, "main")
        for path in paths:
            self.write(self.origin, path, f"{name}\n")
        self.commit(self.origin, name)

    def queue_two_pull_requests(self) -> str:
        """Queues a pull request that changes every watched path, then a
        docs-only one on top of it, as GitHub's merge queue does when it
        groups or stacks entries. Returns the second entry's queue branch."""
        self.branch_with("first", WATCHED)
        self.branch_with("second", ("docs/guide.md",))
        queue = "gh-readonly-queue/main/pr-2-second"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "first")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "second")
        return queue

    def queue_rebased_pull_request(self) -> str:
        """Queues one rebased pull request whose first commit changes every
        watched path and whose last commit changes only docs."""
        queue = "gh-readonly-queue/main/pr-3-rebased"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        for path in WATCHED:
            self.write(self.origin, path, "rebased\n")
        self.commit(self.origin, "watched paths")
        self.write(self.origin, "docs/guide.md", "rebased\n")
        self.commit(self.origin, "docs")
        return queue

    def detect(self, detector: str, queue: str, event: dict | None = None) -> subprocess.CompletedProcess:
        """Clones `queue` with the checkout's depth and runs the detector's step."""
        workflow_name, name_line, step_env, _ = DETECTORS[detector]
        clone = self.root / f"clone-{detector}-{queue.rsplit('/', 1)[-1]}"
        # pr.yml's plan job checks out with fetch-depth: 0.
        subprocess.run(
            ["git", "clone", "-q", "--branch", queue, self.origin.as_uri(), str(clone)],
            check=True,
            capture_output=True,
            env=isolated_env(self.home),
        )
        # Copy scripts/ (not symlink) so scripts/select_checks.py resolves REPO_ROOT to `clone`.
        if (clone / "scripts").exists():
            shutil.rmtree(clone / "scripts")
        shutil.copytree(REPO_ROOT / "scripts", clone / "scripts", ignore=shutil.ignore_patterns("tests", "pgso", "themes", "__pycache__"))
        (clone / "tests" / "e2e").mkdir(parents=True, exist_ok=True)
        for rel in ("tests/e2e/ci-shard-weights.json", "tests/e2e/macos-platform-tests.json"):
            shutil.copy2(REPO_ROOT / rel, clone / rel)
        script = self.root / f"{detector}.sh"
        script.write_text(run_block((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), name_line), encoding="utf-8")
        event_path = self.root / "event.json"
        payload = {"merge_group": {"base_sha": self.base_sha, "head_sha": self.rev(self.origin, queue)}} if event is None else event
        event_path.write_text(json.dumps(payload), encoding="utf-8")
        output = self.root / f"{detector}-output"
        output.write_text("", encoding="utf-8")
        runner_temp = self.root / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        env = isolated_env(
            self.home,
            GITHUB_EVENT_NAME="merge_group",
            GITHUB_EVENT_PATH=str(event_path),
            GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(self.root / "summary"),
            RUNNER_TEMP=str(runner_temp),
            **step_env,
        )
        # GitHub's default run shell.
        result = subprocess.run(["bash", "-e", str(script)], cwd=clone, env=env, capture_output=True, text=True)
        result.stdout = output.read_text(encoding="utf-8")
        shutil.rmtree(clone)
        return result

    def test_a_stacked_queue_entry_sees_the_pull_requests_queued_before_it(self) -> None:
        queue = self.queue_two_pull_requests()
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected, result.stdout)

    def test_a_rebased_pull_request_is_diffed_against_the_queue_base(self) -> None:
        queue = self.queue_rebased_pull_request()
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn(expected, result.stdout)

    def test_a_docs_only_queue_entry_runs_only_macos_groups(self) -> None:
        self.branch_with("docs", ("docs/guide.md",))
        queue = "gh-readonly-queue/main/pr-4-docs"
        self.git(self.origin, "checkout", "-q", "-B", queue, "main")
        self.git(self.origin, "merge", "-q", "--no-ff", "--no-edit", "docs")
        for detector, (_, _, _, expected) in DETECTORS.items():
            with self.subTest(detector):
                result = self.detect(detector, queue)
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertIn('groups=["macos", "macos-sdk-native"]', result.stdout.splitlines())
                self.assertIn("macos_skip=false", result.stdout.splitlines())
                self.assertNotIn(expected, result.stdout)

    def test_a_queue_event_without_a_base_fails_the_step(self) -> None:
        queue = self.queue_two_pull_requests()
        events = (
            {"merge_group": {}},
            {"merge_group": {"base_sha": "main"}},
            {"merge_group": {"base_sha": None}},
            # The shell drops a trailing newline, so the check must read the raw value.
            {"merge_group": {"base_sha": self.base_sha + "\n"}},
            {"merge_group": {"base_sha": " " + self.base_sha}},
        )
        for event in events:
            for detector in DETECTORS:
                with self.subTest(detector=detector, event=event):
                    result = self.detect(detector, queue, event)
                    self.assertNotEqual(0, result.returncode)
                    self.assertNotIn("groups=", result.stdout)

    def test_every_detector_takes_its_base_from_the_shared_script(self) -> None:
        for detector, (workflow_name, name_line, _, _) in DETECTORS.items():
            with self.subTest(detector):
                script = run_block((WORKFLOWS / workflow_name).read_text(encoding="utf-8"), name_line)
                self.assertRegex(script, r'(?m)^[ \t]*base="\$\(scripts/ci-diff-base\.sh\)"$')
                self.assertNotRegex(re.sub(r"(?m)^[ \t]*#.*$", "", script), r"HEAD\^1")

    def test_binary_size_name_the_base_commit_uses_ci_diff_base_on_merge_group(self) -> None:
        queue = self.queue_two_pull_requests()
        script = run_block((WORKFLOWS / "pr.yml").read_text(encoding="utf-8"), "      - name: Name the base commit\n")
        clone = self.root / "clone-binary-size"
        subprocess.run(["git", "clone", "-q", "--branch", queue, self.origin, clone], check=True)
        if (clone / "scripts").exists():
            shutil.rmtree(clone / "scripts")
        (clone / "scripts").symlink_to(REPO_ROOT / "scripts", target_is_directory=True)
        event_path = clone / "event.json"
        event_path.write_text(json.dumps({"merge_group": {"base_sha": self.base_sha}}), encoding="utf-8")
        github_env = clone / "github-env"
        github_env.write_text("", encoding="utf-8")
        env = dict(os.environ)
        env.update(
            {
                "GITHUB_EVENT_NAME": "merge_group",
                "GITHUB_EVENT_PATH": str(event_path),
                "GITHUB_ENV": str(github_env),
                "PUSH_BEFORE": "",
            }
        )
        result = subprocess.run(["bash", "-c", script], cwd=clone, env=env, capture_output=True, text=True)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn(f"BASE_SHA={self.base_sha}", github_env.read_text(encoding="utf-8").splitlines())
        shutil.rmtree(clone)


if __name__ == "__main__":
    unittest.main()
