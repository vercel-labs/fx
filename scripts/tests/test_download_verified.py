"""Checks scripts/download-verified.sh, which the Startup Latency job uses to
install hyperfine, and scripts/download-tla2tools.sh, which every model check
uses to fetch the TLA+ tools through it.

A fake `curl` first on PATH follows a plan, one line for each call: `fail`
exits as a failed download, `bad` writes the wrong bytes, and `good` writes the
expected bytes. No test uses the network.
"""

from __future__ import annotations

import hashlib
import os
import pathlib
import re
import stat
import subprocess
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "download-verified.sh"
TLA_SCRIPT = REPO_ROOT / "scripts" / "download-tla2tools.sh"
WORKFLOWS = REPO_ROOT / ".github" / "workflows"
TLA_URL = "https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar"
TLA_DIGEST = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
BENCH = REPO_ROOT / ".github" / "workflows" / "bench.yml"
SETUP_PGSO = REPO_ROOT / ".github" / "actions" / "setup-pgso" / "action.yml"
URL = "https://example.com/tool.deb"
PAYLOAD = b"pinned payload\n"
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()
BAD_PAYLOAD = b"not the payload\n"
BAD_DIGEST = hashlib.sha256(BAD_PAYLOAD).hexdigest()

FAKE_CURL = """#!/bin/sh
calls="$FAKE_CURL_DIR/calls"
n=$(( $(cat "$calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$calls"
step=$(sed -n "${n}p" "$FAKE_CURL_DIR/plan")
out=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then out=$2; shift; fi
  shift
done
case "$step" in
  good) cp -- "$FAKE_CURL_DIR/payload" "$out" ;;
  bad) printf 'not the payload\\n' > "$out" ;;
  *) echo "curl: (22) The requested URL returned error: 503" >&2; exit 22 ;;
esac
"""


class DownloadVerifiedTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(curl.stat().st_mode | stat.S_IXUSR)
        (self.tmp / "payload").write_bytes(PAYLOAD)
        self.output = self.tmp / "tool.deb"

    def run_script(self, plan: list[str], attempts: int = 5) -> subprocess.CompletedProcess[str]:
        (self.tmp / "plan").write_text("".join(f"{step}\n" for step in plan))
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_DIR": str(self.tmp),
            "DOWNLOAD_ATTEMPTS": str(attempts),
            "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
        }
        return subprocess.run(
            ["bash", str(SCRIPT), URL, DIGEST, str(self.output)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def calls(self) -> int:
        path = self.tmp / "calls"
        return int(path.read_text()) if path.exists() else 0

    def test_a_failed_first_attempt_is_retried(self) -> None:
        result = self.run_script(["fail", "good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(PAYLOAD, self.output.read_bytes())
        self.assertEqual(2, self.calls())
        self.assertIn(f"::warning::{URL}: attempt 1 failed", result.stdout)
        self.assertIn("downloaded on attempt 2", result.stdout)

    def test_an_output_named_dash_is_read_as_a_file(self) -> None:
        # sha256sum -- - reads stdin, so the digest of ./- must come from a
        # redirect: the cached file is kept, and a corrupt one is replaced.
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_DIR": str(self.tmp),
            "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
        }
        empty_digest = hashlib.sha256(b"").hexdigest()

        def run(digest: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["bash", str(SCRIPT), URL, digest, "-"], cwd=self.tmp, env=env,
                stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
            )

        (self.tmp / "plan").write_text("good\n")
        first = run(DIGEST)
        self.assertEqual(0, first.returncode, first.stdout + first.stderr)
        self.assertIn("-: downloaded on attempt 1", first.stdout)
        second = run(DIGEST)
        self.assertEqual(0, second.returncode, second.stdout + second.stderr)
        self.assertIn("-: already present with the pinned digest", second.stdout)
        self.assertEqual(1, self.calls())
        # A corrupt ./- whose pinned digest is the empty file's is replaced,
        # not kept because stdin (here /dev/null) is empty.
        (self.tmp / "-").write_bytes(b"corrupt\n")
        (self.tmp / "payload").write_bytes(b"")
        (self.tmp / "calls").unlink()
        third = run(empty_digest)
        self.assertEqual(0, third.returncode, third.stdout + third.stderr)
        self.assertIn("-: downloaded on attempt 1", third.stdout)
        self.assertEqual(b"", (self.tmp / "-").read_bytes())

    def test_an_output_whose_name_starts_with_a_dash_is_a_path(self) -> None:
        # sha256sum, rm and mv read a leading - as an option unless -- comes first.
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_DIR": str(self.tmp),
            "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
        }
        (self.tmp / "plan").write_text("bad\ngood\n")
        for expected in ("downloaded on attempt 2", "already present with the pinned digest"):
            result = subprocess.run(
                ["bash", str(SCRIPT), URL, DIGEST, "-tool.deb"], cwd=self.tmp, env=env, capture_output=True, text=True
            )
            self.assertEqual(0, result.returncode, result.stdout + result.stderr)
            self.assertIn(expected, result.stdout)
            self.assertEqual(PAYLOAD, (self.tmp / "-tool.deb").read_bytes())
            self.assertFalse((self.tmp / "-tool.deb.partial").exists())
        # The failure path removes its partial file too.
        (self.tmp / "calls").unlink()
        (self.tmp / "plan").write_text("bad\nbad\n")
        result = subprocess.run(
            ["bash", str(SCRIPT), URL, DIGEST, "-other.deb"],
            cwd=self.tmp, env={**env, "DOWNLOAD_ATTEMPTS": "2"}, capture_output=True, text=True,
        )
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(f"::error::{URL}: no verified download after 2 attempts", result.stdout)
        self.assertFalse((self.tmp / "-other.deb").exists())
        self.assertFalse((self.tmp / "-other.deb.partial").exists())

    def test_a_wrong_digest_is_retried_and_never_kept(self) -> None:
        result = self.run_script(["bad", "good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(PAYLOAD, self.output.read_bytes())
        self.assertEqual(2, self.calls())
        self.assertIn(f"attempt 1 got SHA-256 {BAD_DIGEST}", result.stdout)

    def test_it_fails_after_the_last_attempt_and_leaves_no_file(self) -> None:
        result = self.run_script(["fail", "bad", "fail"], attempts=3)
        self.assertEqual(1, result.returncode)
        self.assertEqual(3, self.calls())
        self.assertIn(f"::error::{URL}: no verified download after 3 attempts", result.stdout)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.output.with_name(self.output.name + ".partial").exists())

    def test_a_cached_file_with_the_pinned_digest_skips_the_download(self) -> None:
        self.output.write_bytes(PAYLOAD)
        result = self.run_script(["fail"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(0, self.calls())

    def test_a_cached_file_with_another_digest_is_replaced(self) -> None:
        self.output.write_bytes(b"stale\n")
        result = self.run_script(["good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(PAYLOAD, self.output.read_bytes())
        self.assertEqual(1, self.calls())


class BenchWorkflowTests(unittest.TestCase):
    def test_startup_latency_installs_hyperfine_through_the_verified_download(self) -> None:
        bench = BENCH.read_text(encoding="utf-8")
        self.assertRegex(bench, r"scripts/download-verified\.sh \\\n\s+\S+hyperfine\S+\.deb \\\n\s+[0-9a-f]{64} \\\n")
        self.assertIsNone(re.search(r"(?m)^[ \t]*wget\b.*hyperfine", bench))

    def test_the_pgso_runners_install_hyperfine_through_the_verified_download(self) -> None:
        action = SETUP_PGSO.read_text(encoding="utf-8")
        steps = re.findall(r"(?ms)^    - name: Install pinned Hyperfine\n.*?(?=^    - name: |\Z)", action)
        self.assertEqual(2, len(steps), "one step for macOS and one for Linux")
        for step in steps:
            with self.subTest(step=step.splitlines()[2].strip()):
                self.assertIn('"$GITHUB_WORKSPACE/scripts/download-verified.sh"', step)
                self.assertIsNone(re.search(r"(?m)^[ \t]*curl\b", step))


class TlaToolsDownloadTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(curl.stat().st_mode | stat.S_IXUSR)
        (self.tmp / "payload").write_bytes(PAYLOAD)
        self.output = self.tmp / "tla2tools.jar"

    def run_script(self, plan: list[str], *args: str) -> subprocess.CompletedProcess[str]:
        (self.tmp / "plan").write_text("".join(f"{step}\n" for step in plan))
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_DIR": str(self.tmp),
            "DOWNLOAD_ATTEMPTS": "3",
            "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
        }
        return subprocess.run(
            ["bash", str(TLA_SCRIPT), *args], env=env, capture_output=True, text=True, check=False, timeout=60
        )

    def test_a_failed_download_is_retried_against_the_pinned_jar(self) -> None:
        result = self.run_script(["fail", "bad", "fail"], str(self.output))
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertEqual(3, int((self.tmp / "calls").read_text()))
        self.assertIn(f"::warning::{TLA_URL}: attempt 1 failed", result.stdout)
        self.assertIn(f"attempt 2 got SHA-256 {BAD_DIGEST}, expected {TLA_DIGEST}", result.stdout)
        self.assertIn(f"::error::{TLA_URL}: no verified download after 3 attempts", result.stdout)
        self.assertFalse(self.output.exists())

    def test_it_takes_exactly_one_output(self) -> None:
        for args in ((), (str(self.output), "extra")):
            with self.subTest(args=args):
                result = self.run_script([], *args)
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertFalse((self.tmp / "calls").exists())

    def test_every_workflow_fetches_the_jar_through_the_script(self) -> None:
        callers = 0
        for path in sorted(WORKFLOWS.glob("*.yml")):
            text = path.read_text(encoding="utf-8")
            with self.subTest(workflow=path.name):
                self.assertFalse("tlaplus/releases" in text, "names the jar's URL; use scripts/download-tla2tools.sh")
                self.assertFalse(TLA_DIGEST in text, "names the jar's digest; use scripts/download-tla2tools.sh")
                for line in text.splitlines():
                    if "tla2tools.jar" in line:
                        self.assertIsNone(re.search(r"\b(?:curl|wget)\b", line), line)
            callers += text.count('scripts/download-tla2tools.sh "$jar"')
        # An empty read would pass with nothing checked.
        self.assertGreaterEqual(callers, 14)


if __name__ == "__main__":
    unittest.main()
