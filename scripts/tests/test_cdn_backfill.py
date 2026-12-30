from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

from scripts.tests.sigterm import default_sigterm_in_child
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.workflow_text import has_line, workflow_files, workflow_jobs


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "cdn-backfill.yml"
STEP = "Backfill versions to CDN"
RESOLVE_STEP = "Resolve versions"
CDN_KEY = "BLOB_READ_WRITE_TOKEN"
VERSIONS = ("v0.0.1", "v0.0.2", "v0.0.3")
PLATFORMS = ("linux-x86_64", "linux-aarch64", "macos-x86_64", "macos-aarch64")

# Both fakes read all of their stdin, as a real CLI may. A command in the
# backfill loop that shares the loop's input would then take the versions
# still to come.
FAKE_GH = r'''#!/usr/bin/env python3
import fnmatch
import os
import pathlib
import sys

sys.stdin.read()
args = sys.argv[1:]
if args[:2] != ["release", "download"]:
    raise SystemExit(f"unexpected gh arguments: {args}")
if args[2] == os.environ.get("FAKE_GH_MISSING_VERSION"):
    raise SystemExit(1)
patterns = [args[i + 1] for i, a in enumerate(args) if a == "--pattern"]
folder = pathlib.Path(args[args.index("--dir") + 1])
omit = set(os.environ.get("FAKE_GH_OMIT", "").split())
available = {}
for platform in os.environ["PLATFORMS"].split():
    available[f"fx-{platform}.tar.gz"] = args[2].encode()
    available[f"fx-{platform}.tar.gz.sha256"] = args[2].encode()
available["SHA256SUMS"] = f"# {args[2]}\n".encode()
available["SHA256SUMS.sig"] = bytes(range(128, 192))
matched = 0
for name, data in available.items():
    if name in omit:
        continue
    if patterns and not any(fnmatch.fnmatchcase(name, p) for p in patterns):
        continue
    (folder / name).write_bytes(data)
    matched += 1
if matched == 0:
    raise SystemExit(1)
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
import json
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
headers = {
    k.lower(): v
    for i, x in enumerate(args)
    if i and args[i - 1] == "-H"
    for k, v in [x.split(": ", 1)]
}
with pathlib.Path(os.environ["FAKE_CURL_LOG"]).open("a") as log:
    log.write(url + "\n")
if detail := os.environ.get("FAKE_CURL_DETAIL_LOG"):
    with pathlib.Path(detail).open("a") as log:
        log.write(json.dumps({"url": url, "headers": headers}) + "\n")
fail_suffix = os.environ.get("FAKE_CURL_FAIL_SUFFIX", "")
print("500" if fail_suffix and url.endswith(fail_suffix) else "200", end="")
'''


def step_script(name: str = STEP, path: pathlib.Path = WORKFLOW_PATH) -> str:
    workflow = path.read_text(encoding="utf-8")
    match = re.search(
        rf"\n      - name: {re.escape(name)}\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
        workflow,
    )
    if match is None:
        raise AssertionError(f"{path.name} has no '{name}' step")
    script = textwrap.dedent(match.group(1))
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
                "DRY_RUN": "false",
                "VERSIONS": "\n".join(VERSIONS),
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
            base = f"https://blob.vercel-storage.com/cli/{version}"
            for platform in PLATFORMS:
                self.assertIn(f"{base}/fx-{platform}.tar.gz", uploaded)
                self.assertIn(f"{base}/fx-{platform}.tar.gz.sha256", uploaded)
            sig_url, sums_url = f"{base}/SHA256SUMS.sig", f"{base}/SHA256SUMS"
            self.assertIn(sig_url, uploaded)
            self.assertIn(sums_url, uploaded)
            self.assertLess(uploaded.index(sig_url), uploaded.index(sums_url))
        self.assertIn(f"Uploaded: {len(VERSIONS) * (len(PLATFORMS) * 2 + 2)}", result.stdout)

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
            self.assertEqual(len(uploaded), (len(VERSIONS) - 1) * (len(PLATFORMS) * 2 + 2))
            self.assertTrue((sibling / "keep").exists(), "the cleanup removed a folder the step does not own")
            self.assertEqual(list(tmp.iterdir()), [], "the step left a version folder behind")

    def test_signed_manifest_order_headers_and_failure_modes(self) -> None:
        version = "v0.0.22"
        base = f"https://blob.vercel-storage.com/cli/{version}"
        with self.subTest("signed release uploads sig before sums with release content-types"), tempfile.TemporaryDirectory() as temp:
            root = pathlib.Path(temp)
            detail = root / "detail.jsonl"
            result, uploaded = self.run_backfill(root, VERSIONS=version, FAKE_CURL_DETAIL_LOG=str(detail))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            rows = [json.loads(line) for line in detail.read_text(encoding="utf-8").splitlines()]
            by_url = {row["url"]: row["headers"] for row in rows}
            sig_url, sums_url = f"{base}/SHA256SUMS.sig", f"{base}/SHA256SUMS"
            self.assertEqual(len(uploaded), 10)
            self.assertEqual(uploaded[8:], [sig_url, sums_url])
            self.assertEqual(by_url[sig_url]["x-content-type"], "application/octet-stream")
            self.assertEqual(by_url[sums_url]["x-content-type"], "text/plain")
            self.assertEqual(by_url[sig_url]["x-cache-control-max-age"], "31536000")
            self.assertEqual(by_url[sums_url]["x-cache-control-max-age"], "31536000")
            self.assertIn("Uploaded: 10", result.stdout)
            self.assertIn("Skipped:  0", result.stdout)
            self.assertIn("Failed:   0", result.stdout)

        with self.subTest("sig upload failure skips SHA256SUMS and fails"), tempfile.TemporaryDirectory() as temp:
            result, uploaded = self.run_backfill(
                pathlib.Path(temp), VERSIONS=version, FAKE_CURL_FAIL_SUFFIX="/SHA256SUMS.sig"
            )
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn(f"{base}/SHA256SUMS.sig", uploaded)
            self.assertNotIn(f"{base}/SHA256SUMS", uploaded)
            self.assertIn("Uploaded: 8", result.stdout)
            self.assertIn("Failed:   1", result.stdout)

        for omit in ("SHA256SUMS", "SHA256SUMS.sig"):
            with self.subTest(partial_pair_omit=omit), tempfile.TemporaryDirectory() as temp:
                result, uploaded = self.run_backfill(pathlib.Path(temp), VERSIONS=version, FAKE_GH_OMIT=omit)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn(f"{base}/SHA256SUMS.sig", uploaded)
                self.assertNotIn(f"{base}/SHA256SUMS", uploaded)
                self.assertIn("Uploaded: 8", result.stdout)
                self.assertIn("Failed:   1", result.stdout)

        with self.subTest("legacy release without either manifest file skips cleanly"), tempfile.TemporaryDirectory() as temp:
            result, uploaded = self.run_backfill(
                pathlib.Path(temp), VERSIONS="v0.0.21", FAKE_GH_OMIT="SHA256SUMS SHA256SUMS.sig"
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual(len(uploaded), 8)
            self.assertIn("missing SHA256SUMS and SHA256SUMS.sig", result.stdout)
            self.assertIn("Uploaded: 8", result.stdout)
            self.assertIn("Skipped:  1", result.stdout)
            self.assertIn("Failed:   0", result.stdout)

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

    def test_no_backfill_script_holds_a_workflow_expression(self) -> None:
        # GitHub pastes an expression into the script as text, so an input
        # could run as shell beside the CDN key.
        for path in (WORKFLOW_PATH,):
            for name in (RESOLVE_STEP, STEP, "Update latest.txt"):
                with self.subTest(path=path.name, step=name):
                    step_script(name, path)

    def resolve(
        self, root: pathlib.Path, path: pathlib.Path, requested: str, listed: list[str] | None = None
    ) -> tuple[subprocess.CompletedProcess[str], str]:
        tools = root / "tools"
        tools.mkdir()
        listed_file = root / "listed.txt"
        if listed is not None:
            listed_file.write_bytes("".join(f"{tag}\n" for tag in listed).encode("utf-8"))
        (tools / "gh").write_text(
            "#!/usr/bin/env python3\n"
            "import os, pathlib, sys\n"
            "args = sys.argv[1:]\n"
            "if args[:2] == ['release', 'list']:\n"
            "    sys.stdout.buffer.write(pathlib.Path(os.environ['FAKE_GH_LISTED']).read_bytes())\n",
            encoding="utf-8",
        )
        (tools / "gh").chmod(0o755)
        output = root / "output"
        output.touch()
        result = subprocess.run(
            ["bash", "-e", "-c", step_script(RESOLVE_STEP, path)],
            cwd=root,
            env={
                **os.environ,
                "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
                "GITHUB_REPOSITORY": "vercel-labs/fx",
                "GITHUB_OUTPUT": str(output),
                "REQUESTED": requested,
                "FAKE_GH_LISTED": str(listed_file),
            },
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )
        return result, output.read_text(encoding="utf-8")

    def test_only_a_release_tag_is_backfilled_by_name(self) -> None:
        refused = ('$(touch ran)', '"; touch ran; "', "v1.2.3\nEOF\nlist=v9.9.9", "../v1.2.3", "v1.2", "")
        for path in (WORKFLOW_PATH,):
            with self.subTest(path=path.name), tempfile.TemporaryDirectory() as temp:
                result, output = self.resolve(pathlib.Path(temp), path, "v0.0.21")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, "list<<EOF\nv0.0.21\nEOF\n")
            for requested in refused:
                with self.subTest(path=path.name, requested=requested), tempfile.TemporaryDirectory() as temp:
                    root = pathlib.Path(temp)
                    result, output = self.resolve(root, path, requested)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(output, "")
                    self.assertFalse((root / "ran").exists(), "the input ran as shell")

    def test_all_checks_every_listed_release_tag(self) -> None:
        refused = (
            "v0.0.2#extra",
            "../v1.2.3",
            "v1.2.3\nEOF\nlist=v9.9.9",
            "v1.2",
            "v0.01.0",
            "v0.0.2 ",
            "v0.0.2\r",
            "staging-1",
            "$(touch ran)",
            "",
        )
        for path in (WORKFLOW_PATH,):
            with self.subTest(path=path.name, case="valid"), tempfile.TemporaryDirectory() as temp:
                result, output = self.resolve(pathlib.Path(temp), path, "all", listed=["v0.0.10", "v0.0.2", "v0.0.1"])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, "list<<EOF\nv0.0.1\nv0.0.2\nv0.0.10\nEOF\n")
            with self.subTest(path=path.name, case="empty"), tempfile.TemporaryDirectory() as temp:
                result, output = self.resolve(pathlib.Path(temp), path, "all", listed=[])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output, "list<<EOF\n\nEOF\n")
            for bad in refused:
                with self.subTest(path=path.name, bad=bad), tempfile.TemporaryDirectory() as temp:
                    root = pathlib.Path(temp)
                    result, output = self.resolve(root, path, "all", listed=["v0.0.1", bad, "v0.0.3"])
                    self.assertNotEqual(result.returncode, 0, f"{path.name} accepted {bad!r}")
                    self.assertEqual(output, "")
                    self.assertFalse((root / "ran").exists(), "the listed tag ran as shell")

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_cdn_backfill"), "pr.yml must run this test")


class CdnKeyTests(unittest.TestCase):
    """Whoever holds the CDN key can replace what fx installs, so it lives in
    an environment that only main can use, never as a repository secret."""

    def test_every_job_that_uses_the_cdn_key_runs_in_its_environment(self) -> None:
        found = {}
        for path in workflow_files():
            for job, body in workflow_jobs(path.read_text(encoding="utf-8")).items():
                if CDN_KEY not in body:
                    continue
                where = f"{path.parent.name}/{path.name}:{job}"
                environments = [name for name in ("release", "release-dev") if has_line(body, f"environment: {name}")]
                self.assertEqual(1, len(environments), f"{where} uses {CDN_KEY} outside its environment")
                found[where] = environments[0]
                # A key in the job's own env reaches every action the job runs.
                self.assertNotRegex(body, rf"(?m)^      {CDN_KEY}:", f"{where} gives {CDN_KEY} to the whole job")
        self.assertEqual(
            found,
            {
                "workflows/cdn-backfill.yml:backfill": "release",
                "workflows/dev.yml:publish": "release-dev",
                "workflows/release.yml:release": "release",
            },
        )

    def test_a_workflow_does_not_give_the_cdn_key_to_every_job(self) -> None:
        for path in workflow_files():
            workflow = path.read_text(encoding="utf-8")
            in_jobs = sum(body.count(CDN_KEY) for body in workflow_jobs(workflow).values())
            self.assertEqual(workflow.count(CDN_KEY), in_jobs, path.name)


if __name__ == "__main__":
    unittest.main()
