from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

from scripts import green_main
from scripts.clean_git import git_command
from scripts.green_main import GreenMainError, is_green_push_run, newest_green, pick

REPO = "vercel-labs/fx"
REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
HEAD = "a" * 40
GREEN = "b" * 40
OLDER = "c" * 40


def run_record(sha: str, **changes: object) -> dict[str, object]:
    record: dict[str, object] = {
        "head_sha": sha,
        "path": ".github/workflows/ci.yml",
        "event": "push",
        "head_branch": "main",
        "status": "completed",
        "conclusion": "success",
        "head_repository": {"full_name": REPO},
    }
    record.update(changes)
    return record


class GreenPushRunTests(unittest.TestCase):
    def test_a_passed_push_run_on_main_counts(self) -> None:
        self.assertTrue(is_green_push_run(run_record(GREEN), repo=REPO, branch="main"))

    def test_any_other_run_does_not_count(self) -> None:
        for field, value in (
            ("conclusion", "failure"),
            ("conclusion", "cancelled"),
            ("conclusion", None),
            ("status", "in_progress"),
            ("event", "pull_request"),
            ("event", "workflow_dispatch"),
            ("event", "merge_group"),
            ("head_branch", "fazxes/a-branch"),
            ("path", ".github/workflows/dev-release.yml"),
            ("head_repository", {"full_name": "someone/fx"}),
            ("head_repository", None),
            ("head_sha", None),
        ):
            with self.subTest(field=field, value=value):
                self.assertFalse(is_green_push_run(run_record(GREEN, **{field: value}), repo=REPO, branch="main"))


class NewestGreenTests(unittest.TestCase):
    def test_the_newest_first_parent_commit_with_a_green_run_wins(self) -> None:
        self.assertEqual(newest_green([HEAD, GREEN, OLDER], [OLDER, GREEN]), GREEN)

    def test_a_green_commit_off_the_first_parent_line_does_not_count(self) -> None:
        self.assertIsNone(newest_green([HEAD, OLDER], [GREEN]))

    def test_no_green_commit_gives_none(self) -> None:
        self.assertIsNone(newest_green([HEAD, OLDER], []))


def never_green() -> str | None:
    raise AssertionError("a passed gate must not look for a green commit")


class PickTests(unittest.TestCase):
    def test_a_passed_gate_builds_main_head_without_a_lookup(self) -> None:
        sha, why = pick(gate_result="success", head=HEAD, find_green=never_green, channel=OLDER, is_ancestor=lambda a, b: False)
        self.assertEqual(sha, HEAD)
        self.assertIn("passed", why)

    def test_a_failed_gate_builds_the_newest_green_commit_newer_than_the_channel(self) -> None:
        for result in ("failure", "cancelled", ""):
            with self.subTest(result=result):
                sha, why = pick(
                    gate_result=result, head=HEAD, find_green=lambda: GREEN, channel=OLDER,
                    is_ancestor=lambda a, b: (a, b) == (OLDER, GREEN),
                )
                self.assertEqual(sha, GREEN)
                self.assertIn(GREEN, why)

    def test_a_green_commit_the_channel_names_builds_nothing(self) -> None:
        sha, why = pick(gate_result="failure", head=HEAD, find_green=lambda: GREEN, channel=GREEN, is_ancestor=lambda a, b: True)
        self.assertIsNone(sha)
        self.assertIn("already names", why)

    def test_a_green_commit_older_than_the_channel_builds_nothing(self) -> None:
        sha, why = pick(
            gate_result="failure", head=HEAD, find_green=lambda: OLDER, channel=GREEN,
            is_ancestor=lambda a, b: (a, b) == (OLDER, GREEN),
        )
        self.assertIsNone(sha)
        self.assertIn("already includes", why)

    def test_no_green_commit_builds_nothing(self) -> None:
        sha, why = pick(gate_result="failure", head=HEAD, find_green=lambda: None, channel=OLDER, is_ancestor=lambda a, b: False)
        self.assertIsNone(sha)
        self.assertIn("no commit", why)

    def test_an_unknown_channel_leaves_the_decision_to_publish(self) -> None:
        sha, _ = pick(gate_result="failure", head=HEAD, find_green=lambda: GREEN, channel="", is_ancestor=lambda a, b: False)
        self.assertEqual(sha, GREEN)


def fake_runner(answers: dict[tuple[str, ...], str]):
    calls: list[list[str]] = []
    # A git command's own words come after the prefix git_command adds.
    prefix = git_command(os.curdir)

    def run(args):
        calls.append(list(args))
        words = [args[0], *args[len(prefix) :]] if list(args[: len(prefix)]) == prefix else list(args)
        return answers[tuple(words[:2])]

    return run, calls


class LookupTests(unittest.TestCase):
    def test_reads_main_history_and_the_green_push_runs(self) -> None:
        runs = {"workflow_runs": [run_record(OLDER), run_record(GREEN, conclusion="failure"), run_record(HEAD, event="pull_request")]}
        run, calls = fake_runner({("git", "rev-list"): f"{HEAD}\n{GREEN}\n{OLDER}\n", ("gh", "api"): json.dumps(runs)})
        self.assertEqual(green_main.find_newest_green(REPO, "main", run), OLDER)
        self.assertEqual(calls[0], git_command(os.curdir, "rev-list", "--first-parent", "--max-count=500", "origin/main"))
        self.assertEqual(
            calls[1],
            ["gh", "api", "repos/vercel-labs/fx/actions/workflows/ci.yml/runs?branch=main&event=push&status=success&per_page=100"],
        )

    def test_an_answer_that_is_not_a_run_list_fails(self) -> None:
        for answer in ("", "[]", '{"workflow_runs": {}}', '{"workflow_runs": [1]}', '{"runs": []}'):
            with self.subTest(answer=answer):
                run, _ = fake_runner({("git", "rev-list"): HEAD, ("gh", "api"): answer})
                with self.assertRaises(GreenMainError):
                    green_main.find_newest_green(REPO, "main", run)

    def test_an_empty_history_fails(self) -> None:
        run, _ = fake_runner({("git", "rev-list"): "", ("gh", "api"): '{"workflow_runs": []}'})
        with self.assertRaises(GreenMainError):
            green_main.find_newest_green(REPO, "main", run)


FAKE_GH = r'''#!/usr/bin/env python3
import os, pathlib, sys
if os.environ.get("FAKE_GH_FAIL"):
    print("gh: HTTP 502", file=sys.stderr)
    raise SystemExit(1)
pathlib.Path(os.environ["FAKE_GH_ARGS"]).write_text("\n".join(sys.argv[1:]))
sys.stdout.write(pathlib.Path(os.environ["FAKE_GH_ANSWER"]).read_text())
'''


class CommandTests(unittest.TestCase):
    """The commands as the workflows run them: in a git checkout whose
    origin/main has a merge, with gh answered by a fake."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "main")
        self.base = self.commit("base")
        self.green = self.commit("green")
        self.git("checkout", "-q", "-b", "topic")
        self.topic = self.commit("topic")
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-m", "merge topic", "topic")
        self.head = self.git("rev-parse", "HEAD")
        self.git("update-ref", "refs/remotes/origin/main", self.head)
        tools = self.root / "tools"
        tools.mkdir()
        (tools / "gh").write_text(FAKE_GH, encoding="utf-8")
        (tools / "gh").chmod(0o755)
        self.output = self.root / "github_output"
        self.env = {
            **os.environ,
            "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
            "GITHUB_OUTPUT": str(self.output),
            "FAKE_GH_ANSWER": str(self.root / "answer.json"),
            "FAKE_GH_ARGS": str(self.root / "gh_args"),
            "PYTHONPATH": str(REPO_ROOT),
        }

    def git(self, *args: str) -> str:
        identity = ["-c", "user.name=Example", "-c", "user.email=example@example.com", "-c", "commit.gpgsign=false"]
        return subprocess.run(
            ["git", *identity, *args], cwd=self.repo, check=True, capture_output=True, text=True, timeout=60,
        ).stdout.strip()

    def commit(self, name: str) -> str:
        (self.repo / name).write_text(name, encoding="utf-8")
        self.git("add", name)
        self.git("commit", "-q", "-m", name)
        return self.git("rev-parse", "HEAD")

    def green_runs(self, *shas: str) -> None:
        (self.root / "answer.json").write_text(json.dumps({"workflow_runs": [run_record(sha) for sha in shas]}), encoding="utf-8")

    def command(self, *args: str, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-m", "scripts.green_main", *args, "--repo", REPO],
            cwd=self.repo, env={**self.env, **env}, stdin=subprocess.DEVNULL,
            capture_output=True, text=True, timeout=60,
        )

    def outputs(self) -> str:
        return self.output.read_text() if self.output.exists() else ""

    def test_newest_prints_the_newest_green_first_parent_commit(self) -> None:
        # The topic commit is green but sits off main's first-parent line.
        self.green_runs(self.topic, self.base, self.green)
        result = self.command("newest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, f"{self.green}\n")
        self.assertEqual(self.outputs(), "")

    def test_newest_prints_nothing_when_no_commit_passed(self) -> None:
        self.green_runs(self.topic)
        result = self.command("newest")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertIn("passed CI on push", result.stderr)
        self.assertEqual(self.outputs(), "")

    def test_a_failed_lookup_fails_the_command(self) -> None:
        for command in (["newest"], ["pick", "--gate-result", "failure", "--head", "x" * 40]):
            with self.subTest(command=command[0]):
                self.green_runs(self.green)
                result = self.command(*command, FAKE_GH_FAIL="1")
                self.assertEqual(result.returncode, 1)
                self.assertIn("green_main: gh api failed with status 1", result.stderr)
                self.assertEqual(self.outputs(), "")

    def test_pick_builds_the_head_whose_gate_passed_without_asking_github(self) -> None:
        result = self.command("pick", "--gate-result", "success", "--head", self.head, FAKE_GH_FAIL="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"needed=true\nsha={self.head}\n", self.outputs())

    def test_pick_builds_the_newest_green_commit_after_a_failed_gate(self) -> None:
        self.green_runs(self.green, self.base)
        result = self.command("pick", "--gate-result", "failure", "--head", self.head, "--channel", self.base)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"needed=true\nsha={self.green}\n", self.outputs())
        self.assertIn(f"building {self.green}", result.stdout)

    def test_pick_builds_nothing_when_the_channel_is_newer_than_the_green_commit(self) -> None:
        self.green_runs(self.base)
        result = self.command("pick", "--gate-result", "failure", "--head", self.head, "--channel", self.green)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=false\nsha=\n", self.outputs())
        self.assertIn("already includes", result.stdout)

    def test_pick_builds_nothing_when_the_channel_names_the_green_commit(self) -> None:
        self.green_runs(self.green)
        result = self.command("pick", "--gate-result", "failure", "--head", self.head, "--channel", self.green)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=false\nsha=\n", self.outputs())

    def test_pick_with_a_channel_outside_this_history_builds_the_green_commit(self) -> None:
        # The publish job's forward-only check decides then, as it does today.
        self.green_runs(self.green)
        result = self.command("pick", "--gate-result", "failure", "--head", self.head, "--channel", "d" * 40)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"needed=true\nsha={self.green}\n", self.outputs())


if __name__ == "__main__":
    unittest.main()
