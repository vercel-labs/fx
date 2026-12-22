"""Tests for the lane check step in .github/workflows/ci.yml (FXC-4772).

The step runs in a job that the required Build & Test check needs, so a pull
request without the `architecture` label that creates src/host/ cannot merge.
These tests read the step from the CI inventory and run its script the way
GitHub does: in a shallow checkout of a planted pull request's merge commit,
on the base commit's lane check."""

from __future__ import annotations

import os
import pathlib
import shutil
import stat
import subprocess
import tempfile
import unittest
from unittest import mock

from scripts import ci_check_inventory

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
STEP = "Check the architecture lane"
CONDITION = "github.event_name == 'pull_request'"
ALWAYS_PASSES = "import sys\nsys.exit(0)\n"


def lane_step() -> dict:
    steps = [step for step in ci_check_inventory.inventory(ci_check_inventory.CI.read_text(encoding="utf-8"))["steps"] if step["step"] == STEP]
    if len(steps) != 1:
        raise AssertionError(f"ci.yml has {len(steps)} steps named {STEP!r}, not 1")
    return steps[0]


def git(root: pathlib.Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=root, check=True, capture_output=True, text=True).stdout


class LaneStepPinTests(unittest.TestCase):
    def test_the_step_fails_ci_on_every_pull_request_without_the_label(self) -> None:
        step = lane_step()
        self.assertIn("CI", step["required_by"])
        self.assertEqual(CONDITION, step["if"])
        self.assertEqual("github.event_name != 'pull_request' || github.event.pull_request.state == 'open'", step["job_if"])
        self.assertEqual(("", ""), (step["continue_on_error"], step["job_continue_on_error"]))


class PlantedPullRequestTests(unittest.TestCase):
    """Each test plants a pull request on a base that holds this checkout's
    lane check, makes its merge commit as GitHub does, checks it out with
    depth 1 as actions/checkout does, and runs the step's script there."""

    def setUp(self) -> None:
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = pathlib.Path(folder.name)
        self.repo = self.folder / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "main")
        git(self.repo, "config", "user.name", "Fixture")
        git(self.repo, "config", "user.email", "fixture@example.com")
        git(self.repo, "config", "commit.gpgsign", "false")
        shutil.copytree(REPO_ROOT / "scripts", self.repo / "scripts", ignore=shutil.ignore_patterns("tests", "pgso", "themes", "__pycache__"))
        self.write("src/kept/c.zig", "const c = 3;\n")
        # src/ui/ is on the move map, scripts/architecture_move_map.txt.
        self.write("src/ui/moved.zig", "const moved = 1;\n" * 20)
        self.base = self.commit()
        git(self.repo, "switch", "-q", "-c", "pr")

    def write(self, path: str, text: str) -> None:
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text, encoding="utf-8")

    def commit(self) -> str:
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-q", "-m", "fixture")
        return git(self.repo, "rev-parse", "HEAD").strip()

    def checkout_merge_commit(self) -> pathlib.Path:
        """The pull request's merge commit, with the base as its first parent,
        fetched alone into a new checkout, as actions/checkout does."""
        head = self.commit()
        git(self.repo, "switch", "-q", "--detach", self.base)
        git(self.repo, "merge", "-q", "--no-ff", "--no-edit", head)
        self.merge = git(self.repo, "rev-parse", "HEAD").strip()
        git(self.repo, "config", "uploadpack.allowAnySHA1InWant", "true")
        workspace = self.folder / "workspace"
        workspace.mkdir()
        git(workspace, "init", "-q")
        git(workspace, "remote", "add", "origin", self.repo.as_uri())
        git(workspace, "fetch", "-q", "--no-tags", "--depth=1", "origin", self.merge)
        git(workspace, "checkout", "-q", "--detach", self.merge)
        return workspace

    def run_step(self, workspace: pathlib.Path) -> subprocess.CompletedProcess[str]:
        runner_temp = self.folder / "runner-temp"
        runner_temp.mkdir()
        env = {**os.environ, "GITHUB_SHA": self.merge, "RUNNER_TEMP": str(runner_temp)}
        env.pop("PR_NUMBER", None)
        script = lane_step()["run"]
        return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script], cwd=workspace, env=env, capture_output=True, text=True)

    def test_planted_new_src_host_file_fails_even_when_the_pull_request_edits_the_lane_check_to_pass(self) -> None:
        self.write("src/host/x.zig", "const x = 1;\n")
        self.write("scripts/check-architecture-lane.sh", "#!/usr/bin/env bash\nexit 0\n")
        self.write("scripts/check_architecture_lane.py", ALWAYS_PASSES)
        workspace = self.checkout_merge_commit()
        own = subprocess.run(["scripts/check-architecture-lane.sh"], cwd=workspace, capture_output=True, text=True)
        self.assertEqual(0, own.returncode, "the pull request's own lane check passes it")

        done = self.run_step(workspace)
        self.assertEqual(1, done.returncode, done.stdout + done.stderr)
        self.assertIn("src/host/x.zig: creates src/host/, a new fx-architect v2 folder", done.stderr)

    def test_planted_move_of_a_file_on_the_move_map_fails(self) -> None:
        git(self.repo, "mv", "src/ui/moved.zig", "src/kept/moved.zig")
        done = self.run_step(self.checkout_merge_commit())
        self.assertEqual(1, done.returncode, done.stdout + done.stderr)
        self.assertIn("src/ui/moved.zig -> src/kept/moved.zig: moves a file on the move map", done.stderr)

    def test_a_normal_edit_and_a_new_file_in_an_existing_folder_pass(self) -> None:
        self.write("src/kept/c.zig", "const c = 4;\n")
        self.write("src/kept/d.zig", "const d = 5;\n")
        done = self.run_step(self.checkout_merge_commit())
        self.assertEqual(0, done.returncode, done.stdout + done.stderr)
        self.assertIn("architecture lane: no move or new folder of the fx-architect v2 work", done.stdout)

    def test_ambient_pr_number_in_env_does_not_skip_the_planted_lane_check(self) -> None:
        self.write("src/host/x.zig", "const x = 1;\n")
        workspace = self.checkout_merge_commit()
        fake_bin = self.folder / "fake-bin"
        fake_bin.mkdir()
        fake_gh = fake_bin / "gh"
        fake_gh.write_text("#!/bin/sh\nprintf 'architecture\\n'\n", encoding="utf-8")
        fake_gh.chmod(fake_gh.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        with mock.patch.dict(
            os.environ,
            {
                "PR_NUMBER": "42",
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "PATH": f"{fake_bin}{os.pathsep}{os.environ['PATH']}",
            },
        ):
            done = self.run_step(workspace)
        self.assertEqual(1, done.returncode, done.stdout + done.stderr)
        self.assertIn("src/host/x.zig: creates src/host/, a new fx-architect v2 folder", done.stderr)


if __name__ == "__main__":
    unittest.main()
