from __future__ import annotations

import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

from scripts.tests.sigterm import default_sigterm_in_child
from scripts.tests.test_ci_modules import ci_runs_module


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "cdn-backfill.yml"
STEP = "Backfill versions to CDN"
VERSIONS = ("v0.0.1", "v0.0.2", "v0.0.3")
PLATFORMS = ("linux-x86_64", "linux-aarch64", "macos-x86_64", "macos-aarch64")

# Both fakes read all of their stdin, as a real CLI may. A command in the
# backfill loop that shares the loop's input would then take the versions
# still to come.
FAKE_GH = r'''#!/usr/bin/env python3
import os
import pathlib
import sys

sys.stdin.read()
args = sys.argv[1:]
if args[:2] != ["release", "download"]:
    raise SystemExit(f"unexpected gh arguments: {args}")
if args[2] == os.environ.get("FAKE_GH_MISSING_VERSION"):
    raise SystemExit(1)
folder = pathlib.Path(args[args.index("--dir") + 1])
for platform in os.environ["PLATFORMS"].split():
    (folder / f"fx-{platform}.tar.gz").write_text(args[2])
    (folder / f"fx-{platform}.tar.gz.sha256").write_text(args[2])
'''

# mktemp as GNU coreutils makes it, the one Linux runners have: -d makes a
# tmp.XXXXXXXXXX folder in $TMPDIR, or in /tmp. macOS mktemp ignores TMPDIR
# there, so without this the tests that set TMPDIR would pass on a Mac either way.
FAKE_MKTEMP = r'''#!/usr/bin/env python3
import os
import sys
import tempfile

if sys.argv[1:] != ["-d"]:
    raise SystemExit(f"unexpected mktemp arguments: {sys.argv[1:]}")
print(tempfile.mkdtemp(prefix="tmp.", dir=os.environ.get("TMPDIR") or "/tmp"))
'''

FAKE_CURL = r'''#!/usr/bin/env python3
import os
import pathlib
import signal
import sys

sys.stdin.read()
if os.environ.get("FAKE_CURL_CANCEL"):
    # A cancelled run: the runner sends SIGTERM to the step's shell (not the
    # command-substitution subshell, which os.getppid() returns on Bash 3.2).
    os.kill(int(os.environ["FAKE_STEP_PID"]), signal.SIGTERM)
    raise SystemExit(1)
args = sys.argv[1:]
url = args[args.index("-X") + 2]
with pathlib.Path(os.environ["FAKE_CURL_LOG"]).open("a") as log:
    log.write(url + "\n")
print("200", end="")
'''


def step_script() -> str:
    workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
    match = re.search(
        rf"\n      - name: {re.escape(STEP)}\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
        workflow,
    )
    if match is None:
        raise AssertionError(f"cdn-backfill.yml has no '{STEP}' step")
    script = textwrap.dedent(match.group(1))
    script = script.replace("${{ inputs.dry-run }}", "false")
    script = script.replace("${{ steps.versions.outputs.list }}", "\n".join(VERSIONS))
    if "${{" in script:
        raise AssertionError(f"unexpected expression left in the step: {script}")
    return script


class BackfillLoopTests(unittest.TestCase):
    def run_backfill(self, root: pathlib.Path, **env: str) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        tools = root / "tools"
        tools.mkdir()
        for name, body in (("gh", FAKE_GH), ("curl", FAKE_CURL), ("mktemp", FAKE_MKTEMP)):
            (tools / name).write_text(body, encoding="utf-8")
            (tools / name).chmod(0o755)
        log = root / "curl.log"
        result = subprocess.run(
            ["bash", "-c", 'FAKE_STEP_PID=$$ exec bash -c "$1"', "bash", step_script()],
            env={
                **os.environ,
                "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
                "PLATFORMS": " ".join(PLATFORMS),
                "CDN_BASE": "cli",
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "BLOB_READ_WRITE_TOKEN": "token",
                "FAKE_CURL_LOG": str(log),
                **env,
            },
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
            # The runner's shell has SIGTERM's default action, so a
            # cancelled step ends there. Under `trap '' TERM` the step's
            # shell would ignore it and run on to its summary.
            preexec_fn=default_sigterm_in_child,
        )
        return result, log.read_text().split() if log.exists() else []

    def assert_every_version_uploaded(self, result: subprocess.CompletedProcess[str], uploaded: list[str]) -> None:
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for version in VERSIONS:
            for platform in PLATFORMS:
                self.assertIn(f"https://blob.vercel-storage.com/cli/{version}/fx-{platform}.tar.gz", uploaded)
                self.assertIn(f"https://blob.vercel-storage.com/cli/{version}/fx-{platform}.tar.gz.sha256", uploaded)
        self.assertIn(f"Uploaded: {len(VERSIONS) * len(PLATFORMS) * 2}", result.stdout)

    def test_every_version_is_uploaded_when_commands_read_stdin(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            self.assert_every_version_uploaded(*self.run_backfill(pathlib.Path(temp)))

    def test_every_version_is_uploaded_with_tmpdir_exported(self) -> None:
        # Runners and many Linux hosts export TMPDIR, and mktemp -d makes each
        # version's folder inside it, so the step must not replace or remove it.
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            tmp = root / "tmp"
            tmp.mkdir()
            result, uploaded = self.run_backfill(root, TMPDIR=str(tmp))
            self.assert_every_version_uploaded(result, uploaded)
            self.assertTrue(tmp.is_dir(), "the step removed the caller's TMPDIR")
            self.assertEqual(list(tmp.iterdir()), [], "the step left a version folder behind")

    def test_cleanup_removes_only_the_version_folder(self) -> None:
        # The last version has no assets, so the run ends in the skip branch.
        # A cleanup that split the folder's path at a space would remove the
        # sibling "sp" of TMPDIR "sp ace", which the step does not own.
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            tmp = root / "sp ace"
            tmp.mkdir()
            sibling = root / "sp"
            sibling.mkdir()
            (sibling / "keep").write_text("keep")
            result, uploaded = self.run_backfill(root, TMPDIR=str(tmp), FAKE_GH_MISSING_VERSION=VERSIONS[-1])
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Skipped:  1", result.stdout)
            self.assertEqual(len(uploaded), (len(VERSIONS) - 1) * len(PLATFORMS) * 2)
            self.assertTrue((sibling / "keep").exists(), "the cleanup removed a folder the step does not own")
            self.assertEqual(list(tmp.iterdir()), [], "the step left a version folder behind")

    def test_cancel_removes_only_the_version_folder(self) -> None:
        # A run cancelled in the middle of a version runs the EXIT trap. A trap
        # that split the folder's path at a space would remove the sibling "sp"
        # of TMPDIR "sp ace", which the step does not own.
        with tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            tmp = root / "sp ace"
            tmp.mkdir()
            sibling = root / "sp"
            sibling.mkdir()
            (sibling / "keep").write_text("keep")
            result, _ = self.run_backfill(root, TMPDIR=str(tmp), FAKE_CURL_CANCEL="1")
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertNotIn("--- Summary ---", result.stdout, "the step was not cancelled")
            self.assertTrue((sibling / "keep").exists(), "the cleanup removed a folder the step does not own")
            self.assertEqual(list(tmp.iterdir()), [], "the cancelled step left its version folder behind")

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_cdn_backfill"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
