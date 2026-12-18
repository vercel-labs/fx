"""Pin the one-off recovery to the two Mac binaries from the version push."""
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from scripts.tests.workflow_text import WORKFLOWS, read_workflow


class ReleaseRecoveryTests(unittest.TestCase):
    def setUp(self):
        self.text = (WORKFLOWS / "recover-v0.0.21.yml").read_text()
        self.workflow = read_workflow(self.text)
        self.jobs = self.workflow["jobs"]

    def step(self, job, name):
        return next(step for step in self.jobs[job]["steps"] if step.get("name") == name)

    def test_manual_only_and_pinned_to_the_version_push(self):
        self.assertEqual(list(self.workflow["on"]), ["workflow_dispatch"])
        self.assertEqual(self.workflow["concurrency"]["group"], "stable-release")
        self.assertIn("github.ref == 'refs/heads/main'", self.jobs["source"]["if"])
        self.assertEqual(self.workflow["env"]["SOURCE_SHA"], "1790ba8e60805e815050114481c3110f260ab7d0")
        self.assertEqual(self.workflow["env"]["SOURCE_RUN"], "50375694184")
        for job in self.jobs.values():
            for step in job["steps"]:
                if step.get("uses", "").startswith("actions/checkout@"):
                    self.assertEqual(step["with"]["ref"], "${{ env.SOURCE_SHA }}")
        source = self.step("source", "Verify the original release")['run']
        for field in (".github/workflows/release.yml", "push", "main", "head_repository", "run_attempt",
                      "Build macos-x86_64", "receive-macos-arm64 / Receive aarch64-macos", "success"):
            self.assertIn(field, source)

    def test_only_linux_builds_and_both_mac_binaries_are_pinned(self):
        self.assertEqual(self.text.count("zig build "), 1)
        self.assertNotIn("scripts.pgso.parallel", self.text)
        self.assertNotIn("uses: ./.github/workflows/pgso-", self.text)
        linux = self.jobs["linux"]
        self.assertEqual({row["arch"] for row in linux["strategy"]["matrix"]["include"]}, {"aarch64", "x86_64"})
        self.assertIn("-Doptimize=ReleaseSafe", self.step("linux", "Build stable Linux")['run'])
        self.assertIn("use-cache: false", self.text)
        mac = self.jobs["sign"]
        self.assertEqual(mac["environment"], "apple-signing")
        self.assertEqual(mac["needs"], ["source", "linux"])
        self.assertEqual({row["sha256"] for row in mac["strategy"]["matrix"]["include"]}, {
            "18b8a18e194d3c58c491e85a878f2876c749ddafad988096749600eb20e5f1d3",
            "0f43d8c523d88fac2fd85102e61c2b58642c7b31a46108a5bc06b341e86accc6",
        })
        self.assertEqual(self.step("sign", "Download original Mac artifact")["with"]["run-id"], "${{ env.SOURCE_RUN }}")
        self.assertLess(self.text.index("Check original bytes"), self.text.index("sign-and-notarize-macos.sh"))

    def test_changed_binary_is_rejected_before_signing(self):
        script = self.step("sign", "Check original bytes")["run"]
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "fx"
            binary.write_bytes(b"original")
            env = dict(os.environ, BINARY=str(binary), EXPECTED=hashlib.sha256(b"original").hexdigest())
            for content, expected in ((b"original", 0), (b"different", 1)):
                binary.write_bytes(content)
                result = subprocess.run(["bash", "-euc", script], env=env, capture_output=True, timeout=5)
                self.assertEqual(result.returncode, expected, result.stderr)

    def test_publication_needs_the_signed_native_checks(self):
        self.assertEqual(self.jobs["verify"]["needs"], "sign")
        self.assertEqual(self.jobs["release"]["needs"], ["source", "linux", "sign", "verify"])
        self.assertEqual(self.jobs["release"]["environment"], "release")
        self.assertNotIn("continue-on-error", self.text)
        self.assertNotIn("always()", self.text)
        self.assertIn("--check-notarization", self.text)
        self.assertIn('git tag -- "$RELEASE_TAG" "$SOURCE_SHA"', self.text)
        self.assertIn('"${CDN_BASE}/latest.txt"', self.text.replace('https://blob.vercel-storage.com/', ''))
