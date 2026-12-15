"""Checks how CI runs the libfx package size check.

The SDK package guards job in ci.yml reads the base commit's sizes from an
artifact (actions: read) and the pull request's labels (pull-requests: read),
passes the event and the pull request number to the check, and uploads its
own sizes only on a push to main. Dev Release calls ci.yml, and a called job
cannot ask for more than its caller gives, so its gate grants the same.

scripts/sdk-package-size-base.sh finds the base's sizes; it runs here against
a local git remote and a fake gh.
"""

from __future__ import annotations

import io
import json
import os
import pathlib
import re
import subprocess
import tempfile
import unittest
import zipfile

from scripts.tests.git_env import PlainGitModule
from scripts.tests.workflow_text import (
    comment_out,
    has_line,
    permissions_entries,
    step_or_empty,
    step_start,
    workflow_job,
    workflow_step,
)

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
CI_PATH = REPO_ROOT / ".github" / "workflows" / "ci.yml"
DEV_RELEASE_PATH = REPO_ROOT / ".github" / "workflows" / "dev-release.yml"
BASE_SCRIPT = REPO_ROOT / "scripts" / "sdk-package-size-base.sh"
DIFF_BASE_SCRIPT = REPO_ROOT / "scripts" / "ci-diff-base.sh"
CLEAN_GIT_SCRIPT = REPO_ROOT / "scripts" / "clean-git.sh"

JOB = "sdk-package-guards"
PERMISSIONS = {"contents": "read", "actions": "read", "pull-requests": "read"}
RULES_STEP = "      - name: Test the package size rules\n"
BASE_STEP = "      - name: Find the base package sizes\n"
CHECK_STEP = "      - name: Check package sizes\n"
UPLOAD_STEP = "      - name: Upload the package sizes of this main commit\n"
SIZES_FILE = "$RUNNER_TEMP/package-sizes.json"


def job_permissions(job: str) -> dict[str, str]:
    """The `key: value` entries of the job's `permissions:` block, read with
    permissions_entries, or an empty dict when the job has none."""
    return permissions_entries(job, "    ") or {}


def problems(ci: str, dev_release: str) -> list[str]:
    found = []
    wanted = ", ".join(f"{key}: {value}" for key, value in PERMISSIONS.items())
    job = workflow_job(ci, JOB)
    if job_permissions(job) != PERMISSIONS:
        found.append(f"{JOB} must have exactly the permissions {wanted}")
    if not has_line(job, "fetch-depth: 2"):
        found.append(f"{JOB} must check out 2 commits, so a pull request can diff against its first parent")
    gate = job_permissions(workflow_job(dev_release, "gate"))
    if any(gate.get(key) != value for key, value in PERMISSIONS.items()):
        found.append(f"dev-release.yml's gate must grant {wanted}, or ci.yml cannot start")

    if not has_line(step_or_empty(job, RULES_STEP), "run: node sdk/tests/test-package-size-rules.mjs"):
        found.append("a step must run sdk/tests/test-package-size-rules.mjs")

    base = step_or_empty(job, BASE_STEP)
    if not has_line(base, "if: github.event_name == 'pull_request' || github.event_name == 'merge_group'"):
        found.append("the base sizes must be looked up only on pull_request and merge_group")
    if not has_line(base, "GH_TOKEN: ${{ github.token }}"):
        found.append("the base lookup needs GH_TOKEN")
    if not has_line(base, 'run: scripts/sdk-package-size-base.sh "$RUNNER_TEMP/package-size-base.json"'):
        found.append("the base lookup must run scripts/sdk-package-size-base.sh")

    check = step_or_empty(job, CHECK_STEP)
    if not has_line(check, "GH_TOKEN: ${{ github.token }}"):
        found.append("the size check needs GH_TOKEN to read the labels")
    if not has_line(check, "PR_NUMBER: ${{ github.event.pull_request.number }}"):
        found.append("the size check must get the pull request number")
    if 'gh api "repos/$GITHUB_REPOSITORY/issues/$PR_NUMBER/labels"' not in check:
        found.append("the size check must read the labels of $PR_NUMBER live")
    if not has_line(check, f'args=(--event "$GITHUB_EVENT_NAME" --sizes-out "{SIZES_FILE}")'):
        found.append("the size check must pass the event and write its sizes")
    if 'test-package-size.mjs "$RUNNER_TEMP/libfx-package.tgz" --native-dir "$RUNNER_TEMP/libfx-native" "${args[@]}"' not in check:
        found.append("the size check must pass its arguments to test-package-size.mjs")

    upload = step_or_empty(job, UPLOAD_STEP)
    if not has_line(upload, "if: ${{ !cancelled() && github.event_name == 'push' }}"):
        found.append("the sizes must be uploaded only on push")
    if not has_line(upload, "uses: actions/upload-artifact@v4"):
        found.append("the sizes must be uploaded as an artifact")
    if not has_line(upload, "name: sdk-package-sizes-${{ github.sha }}"):
        found.append("the artifact must be named sdk-package-sizes-<commit>")
    if not has_line(upload, "path: ${{ runner.temp }}/package-sizes.json"):
        found.append("the artifact must hold the sizes the check wrote")
    if not has_line(upload, "retention-days: 30"):
        found.append("the artifact must be kept 30 days")
    upload_start, check_start = step_start(job, UPLOAD_STEP), step_start(job, CHECK_STEP)
    if upload_start != -1 and check_start != -1 and upload_start < check_start:
        found.append("the sizes must be uploaded after the check writes them")
    return found


class WorkflowTests(unittest.TestCase):
    def setUp(self) -> None:
        self.ci = CI_PATH.read_text(encoding="utf-8")
        self.dev_release = DEV_RELEASE_PATH.read_text(encoding="utf-8")

    def test_the_workflows_run_the_size_check_as_intended(self) -> None:
        self.assertEqual([], problems(self.ci, self.dev_release))

    def test_each_broken_line_is_caught(self) -> None:
        job = workflow_job(self.ci, JOB)
        lines = [
            "actions: read",
            "pull-requests: read",
            "fetch-depth: 2",
            "run: node sdk/tests/test-package-size-rules.mjs",
            "if: github.event_name == 'pull_request' || github.event_name == 'merge_group'",
            "PR_NUMBER: ${{ github.event.pull_request.number }}",
            f'args=(--event "$GITHUB_EVENT_NAME" --sizes-out "{SIZES_FILE}")',
            "if: ${{ !cancelled() && github.event_name == 'push' }}",
            "name: sdk-package-sizes-${{ github.sha }}",
            "retention-days: 30",
        ]
        for line in lines:
            with self.subTest(line):
                broken = self.ci.replace(job, comment_out(job, line))
                self.assertNotEqual([], problems(broken, self.dev_release))

    def test_a_permissions_header_with_a_glued_hash_has_no_block(self) -> None:
        # The deep review of #6161: `permissions:#note` read its lines as the
        # job's permissions, but YAML reads no such key there.
        job = workflow_job(self.ci, JOB)
        self.assertIn("    permissions:\n", job)
        broken = self.ci.replace(job, job.replace("    permissions:\n", "    permissions:#note\n", 1))
        with self.assertRaisesRegex(AssertionError, "not a whole permissions: header"):
            problems(broken, self.dev_release)
        spaced = self.ci.replace(job, job.replace("    permissions:\n", "    permissions: # note\n", 1))
        self.assertEqual([], problems(spaced, self.dev_release))

    def test_a_permissions_block_yaml_refuses_raises(self) -> None:
        # The deep review of #6384: this reader was a copy of the shared one,
        # so a key twice, which YAML refuses, read as both values.
        job = workflow_job(self.ci, JOB)
        self.assertIn("      contents: read\n", job)
        twice = self.ci.replace(job, job.replace("      contents: read\n", "      contents: read\n      contents: write\n", 1))
        with self.assertRaisesRegex(AssertionError, "appears twice"):
            problems(twice, self.dev_release)
        gate = workflow_job(self.dev_release, "gate")
        self.assertIn("      actions: read\n", gate)
        twice = self.dev_release.replace(gate, gate.replace("      actions: read\n", "      actions: read\n      actions: none\n", 1))
        with self.assertRaisesRegex(AssertionError, "appears twice"):
            problems(self.ci, twice)

    def test_the_job_needs_exactly_its_permissions(self) -> None:
        # Any other permission, or a wider one, fails the job's check; the
        # gate may grant more, since ci.yml asks for only these.
        job = workflow_job(self.ci, JOB)
        wider = self.ci.replace(job, job.replace("      contents: read\n", "      contents: read\n      issues: write\n", 1))
        self.assertNotEqual([], problems(wider, self.dev_release))
        written = self.ci.replace(job, job.replace("      actions: read\n", "      actions: write\n", 1))
        self.assertNotEqual([], problems(written, self.dev_release))
        gate = workflow_job(self.dev_release, "gate")
        wide_gate = self.dev_release.replace(gate, gate.replace("      actions: read\n", "      actions: read\n      issues: write\n", 1))
        self.assertEqual([], problems(self.ci, wide_gate))

    def test_a_deeper_copy_of_a_step_line_does_not_stand_for_a_renamed_step(self) -> None:
        # The deep review of #5976: with the real step renamed, a deeper copy
        # of its name line, as in a block scalar, made problems() raise.
        job = workflow_job(self.ci, JOB)
        for step in (RULES_STEP, BASE_STEP, CHECK_STEP, UPLOAD_STEP):
            with self.subTest(step):
                renamed = job.replace(step, "  " + step + step.replace("- name: ", "- name: Renamed ", 1), 1)
                broken = self.ci.replace(job, renamed)
                self.assertNotEqual(self.ci, broken)
                self.assertNotEqual([], problems(broken, self.dev_release))

    def test_a_deeper_copy_of_the_upload_line_does_not_move_the_upload(self) -> None:
        job = workflow_job(self.ci, JOB)
        early = job.replace(CHECK_STEP, "  " + UPLOAD_STEP + CHECK_STEP, 1)
        broken = self.ci.replace(job, early)
        self.assertNotEqual(self.ci, broken)
        self.assertEqual([], problems(broken, self.dev_release))

    def test_an_upload_before_the_check_is_caught(self) -> None:
        job = workflow_job(self.ci, JOB)
        upload = UPLOAD_STEP + workflow_step(job, UPLOAD_STEP)
        moved = job.replace(upload, "", 1).replace(CHECK_STEP, upload + CHECK_STEP, 1)
        broken = self.ci.replace(job, moved)
        self.assertIn("the sizes must be uploaded after the check writes them", problems(broken, self.dev_release))

    def test_an_upload_on_every_event_is_caught(self) -> None:
        broken = self.ci.replace("if: ${{ !cancelled() && github.event_name == 'push' }}", "if: ${{ !cancelled() }}")
        self.assertIn("the sizes must be uploaded only on push", problems(broken, self.dev_release))

    def test_a_write_permission_is_caught(self) -> None:
        job = workflow_job(self.ci, JOB)
        broken = self.ci.replace(job, job.replace("      actions: read\n", "      actions: write\n", 1))
        self.assertNotEqual([], problems(broken, self.dev_release))

    def test_a_dev_gate_without_the_permissions_is_caught(self) -> None:
        gate = workflow_job(self.dev_release, "gate")
        broken = self.dev_release.replace(gate, comment_out(gate, "actions: read"))
        self.assertNotEqual([], problems(self.ci, broken))


# A fake gh for `gh api <path> [--jq <filter>]`. Artifact lists come from
# $FAKE_GH_ARTIFACTS, a map from artifact name to a list of artifacts with
# "id", "expired", and "workflow_run", filtered through the real jq. A zip download writes
# $FAKE_GH_DIR/<id>.zip. Each path goes to $FAKE_GH_DIR/calls. $FAKE_GH_FAIL
# makes every call fail.
FAKE_GH = r'''#!/usr/bin/env python3
import json, os, pathlib, re, subprocess, sys
folder = pathlib.Path(os.environ["FAKE_GH_DIR"])
args = sys.argv[1:]
assert args[0] == "api", args
path = args[1]
with open(folder / "calls", "a") as calls:
    calls.write(path + "\n")
if os.environ.get("FAKE_GH_FAIL"):
    print("gh: HTTP 502", file=sys.stderr)
    raise SystemExit(1)
zip_call = re.fullmatch(r"repos/vercel-labs/fx/actions/artifacts/(\d+)/zip", path)
if zip_call:
    sys.stdout.buffer.write((folder / f"{zip_call.group(1)}.zip").read_bytes())
    raise SystemExit(0)
list_call = re.fullmatch(r"repos/vercel-labs/fx/actions/artifacts\?name=([^&]+)&per_page=100", path)
assert list_call, path
artifacts = json.loads(os.environ["FAKE_GH_ARTIFACTS"]).get(list_call.group(1), [])
body = json.dumps({"total_count": len(artifacts), "artifacts": artifacts})
jq = args[args.index("--jq") + 1]
result = subprocess.run(["jq", "-r", jq], input=body, capture_output=True, text=True, check=True)
sys.stdout.write(result.stdout)
'''


# The tests run git in repositories of their own; a GIT_DIR, GIT_INDEX_FILE or
# other repository variable from the developer's shell or a git hook would
# point git elsewhere (the gate of #4576).
_PLAIN_GIT = PlainGitModule()


def setUpModule() -> None:
    _PLAIN_GIT.start()


def tearDownModule() -> None:
    _PLAIN_GIT.stop()


def git(cwd: pathlib.Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()


class BaseScriptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.origin_dir = tempfile.TemporaryDirectory()
        cls.origin = pathlib.Path(cls.origin_dir.name)
        git(cls.origin, "init", "-q", "-b", "main")
        git(cls.origin, "config", "user.email", "ci@example.com")
        git(cls.origin, "config", "user.name", "CI")
        git(cls.origin, "config", "commit.gpgsign", "false")
        for index in range(35):
            git(cls.origin, "commit", "-q", "--allow-empty", "-m", f"main {index}")
        cls.main_commits = git(cls.origin, "log", "--reverse", "--format=%H").split()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.origin_dir.cleanup()

    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.temp.name)
        origin = self.origin
        # Like actions/checkout with fetch-depth 2 on a pull request: a merge
        # commit whose first parent is the base.
        self.checkout = root / "checkout"
        subprocess.run(["git", "clone", "-q", "--depth=1", f"file://{origin}", str(self.checkout)], check=True)
        git(self.checkout, "config", "user.email", "ci@example.com")
        git(self.checkout, "config", "user.name", "CI")
        git(self.checkout, "config", "commit.gpgsign", "false")
        (self.checkout / "change.txt").write_text("change\n")
        git(self.checkout, "add", "change.txt")
        git(self.checkout, "commit", "-q", "-m", "pull request")
        self.base = self.main_commits[-1]
        self.assertEqual(self.base, git(self.checkout, "rev-parse", "HEAD^1"))
        scripts = self.checkout / "scripts"
        scripts.mkdir()
        for script in (BASE_SCRIPT, DIFF_BASE_SCRIPT, CLEAN_GIT_SCRIPT):
            (scripts / script.name).write_bytes(script.read_bytes())
            (scripts / script.name).chmod(0o755)
        self.gh_dir = root / "gh"
        self.gh_dir.mkdir()
        bin_dir = root / "bin"
        bin_dir.mkdir()
        (bin_dir / "gh").write_text(FAKE_GH)
        (bin_dir / "gh").chmod(0o755)
        self.out = root / "base.json"
        self.env = {
            **os.environ,
            "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
            "FAKE_GH_DIR": str(self.gh_dir),
            "GITHUB_REPOSITORY": "vercel-labs/fx",
            "GITHUB_EVENT_NAME": "pull_request",
        }

    def tearDown(self) -> None:
        self.temp.cleanup()

    def artifact(self, artifact_id: int, sizes: dict) -> None:
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr("package-sizes.json", json.dumps(sizes))
        (self.gh_dir / f"{artifact_id}.zip").write_bytes(data.getvalue())

    def entry(self, artifact_id: int, commit: str, expired: bool = False, branch: str = "main", head_repository_id: int = 1) -> dict:
        """An artifact as the API lists it, uploaded by a run on `branch` at
        `commit` from repository `head_repository_id`; this repository is 1."""
        return {
            "id": artifact_id,
            "expired": expired,
            "workflow_run": {"repository_id": 1, "head_repository_id": head_repository_id, "head_branch": branch, "head_sha": commit},
        }

    def run_script(self, artifacts: dict, fail: bool = False) -> subprocess.CompletedProcess[str]:
        env = {**self.env, "FAKE_GH_ARTIFACTS": json.dumps(artifacts)}
        if fail:
            env["FAKE_GH_FAIL"] = "1"
        return subprocess.run(
            ["scripts/sdk-package-size-base.sh", str(self.out)], cwd=self.checkout, env=env, capture_output=True, text=True
        )

    def calls(self) -> list[str]:
        path = self.gh_dir / "calls"
        return path.read_text().splitlines() if path.exists() else []

    def test_the_base_itself(self) -> None:
        self.artifact(7, {"libfx": {"packed": 100}})
        result = self.run_script({f"sdk-package-sizes-{self.base}": [self.entry(7, self.base)]})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual({"commit": self.base, "exact": True, "sizes": {"libfx": {"packed": 100}}}, json.loads(self.out.read_text()))
        self.assertIn("the base itself", result.stdout)

    def test_an_older_ancestor_skipping_an_expired_artifact(self) -> None:
        ancestor = self.main_commits[-4]
        self.artifact(9, {"libfx": {"packed": 90}})
        artifacts = {
            f"sdk-package-sizes-{self.main_commits[-2]}": [self.entry(8, self.main_commits[-2], expired=True)],
            f"sdk-package-sizes-{ancestor}": [self.entry(9, ancestor)],
        }
        result = self.run_script(artifacts)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual({"commit": ancestor, "exact": False, "sizes": {"libfx": {"packed": 90}}}, json.loads(self.out.read_text()))
        self.assertIn(f"an older commit than the base {self.base}", result.stdout)
        self.assertEqual(4, len([call for call in self.calls() if "artifacts?name=" in call]))

    def test_none_in_the_last_30_commits(self) -> None:
        # The 31st commit has sizes, but the walk stops at 30.
        self.artifact(5, {"libfx": {"packed": 1}})
        result = self.run_script({f"sdk-package-sizes-{self.main_commits[-31]}": [self.entry(5, self.main_commits[-31])]})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertFalse(self.out.exists())
        self.assertIn("No sdk-package-sizes artifact", result.stdout)
        self.assertEqual(30, len(self.calls()))

    def test_an_api_failure_fails(self) -> None:
        result = self.run_script({}, fail=True)
        self.assertNotEqual(0, result.returncode)
        self.assertFalse(self.out.exists())


    def test_only_a_main_run_of_this_repository_gives_the_base(self) -> None:
        # The repository is public: a fork's pull request runs its own ci.yml
        # and can upload an artifact with this name and any sizes.
        self.artifact(11, {"libfx": {"packed": 1}})
        self.artifact(12, {"libfx": {"packed": 100}})
        name = f"sdk-package-sizes-{self.base}"
        planted = [
            self.entry(11, self.base, head_repository_id=2),
            self.entry(11, self.base, branch="fazxes/grow-libfx"),
            self.entry(11, self.main_commits[-2]),
        ]
        for artifact in planted:
            with self.subTest(artifact["workflow_run"]):
                result = self.run_script({name: [artifact]})
                self.assertEqual(0, result.returncode, result.stderr)
                self.assertFalse(self.out.exists())
        result = self.run_script({name: planted + [self.entry(12, self.base)]})
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual({"commit": self.base, "exact": True, "sizes": {"libfx": {"packed": 100}}}, json.loads(self.out.read_text()))

if __name__ == "__main__":
    unittest.main()
