from __future__ import annotations

import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest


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
folder = pathlib.Path(args[args.index("--dir") + 1])
for platform in os.environ["PLATFORMS"].split():
    (folder / f"fx-{platform}.tar.gz").write_text(args[2])
    (folder / f"fx-{platform}.tar.gz.sha256").write_text(args[2])
'''

FAKE_CURL = r'''#!/usr/bin/env python3
import os
import pathlib
import sys

sys.stdin.read()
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
        for name, body in (("gh", FAKE_GH), ("curl", FAKE_CURL)):
            (tools / name).write_text(body, encoding="utf-8")
            (tools / name).chmod(0o755)
        log = root / "curl.log"
        result = subprocess.run(
            ["bash", "-c", step_script()],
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

    def test_ci_runs_this_test(self) -> None:
        ci = (REPO_ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertTrue("scripts.tests.test_cdn_backfill" in ci, "ci.yml must run this test")


if __name__ == "__main__":
    unittest.main()
