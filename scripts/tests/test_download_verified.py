"""Checks scripts/download-verified.sh, which the Startup Latency job uses to
install hyperfine.

A fake `curl` first on PATH follows a plan, one line for each call: `fail`
exits as a failed download, `bad` writes the wrong bytes, `good` writes the
expected bytes, and `hang` writes part of a file and waits. It saves each
call's arguments. A fake `sleep` saves each wait instead of waiting. No test
uses the network.
"""

from __future__ import annotations

import hashlib
import os
import pathlib
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "download-verified.sh"
BENCH = REPO_ROOT / ".github" / "workflows" / "bench.yml"
SETUP_PGSO = REPO_ROOT / ".github" / "actions" / "setup-pgso" / "action.yml"
URL = "https://example.com/tool.deb"
PAYLOAD = b"pinned payload\n"
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()
BAD_PAYLOAD = b"not the payload\n"
BAD_DIGEST = hashlib.sha256(BAD_PAYLOAD).hexdigest()
BASH = shutil.which("bash") or "/bin/bash"
REAL_SLEEP = shutil.which("sleep") or "/bin/sleep"
SYSTEM_BIN_DIRS = ("/usr/bin", "/bin", "/usr/sbin", "/sbin")
# How long a test waits for the fake curl to start a hanging download.
HANG_START_TIMEOUT_SECONDS = 10

FAKE_CURL = """#!/bin/sh
calls="$FAKE_DIR/calls"
n=$(( $(cat "$calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$calls"
for arg in "$@"; do printf '%s\\n' "$arg"; done > "$FAKE_DIR/args-$n"
step=$(sed -n "${n}p" "$FAKE_DIR/plan")
out=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "-o" ]; then out=$2; shift; fi
  shift
done
case "$step" in
  good) cp "$FAKE_DIR/payload" "$out" ;;
  bad) printf 'not the payload\\n' > "$out" ;;
  hang) printf 'part' > "$out"; exec "$REAL_SLEEP" 30 ;;
  *) echo "curl: (22) The requested URL returned error: 503" >&2; exit 22 ;;
esac
"""

FAKE_SLEEP = """#!/bin/sh
printf '%s\\n' "$1" >> "$FAKE_DIR/sleeps"
"""


class DownloadVerifiedTests(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tmp = pathlib.Path(temp.name)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        for name, text in (("curl", FAKE_CURL), ("sleep", FAKE_SLEEP)):
            tool = self.bin / name
            tool.write_text(text)
            tool.chmod(tool.stat().st_mode | stat.S_IXUSR)
        (self.tmp / "payload").write_bytes(PAYLOAD)
        self.output = self.tmp / "tool.deb"
        self.partial = self.output.with_name(self.output.name + ".partial")
        self.path = f"{self.bin}{os.pathsep}{os.environ['PATH']}"

    def env(self, plan: list[str], attempts: int) -> dict[str, str]:
        (self.tmp / "plan").write_text("".join(f"{step}\n" for step in plan))
        return {
            **os.environ,
            "PATH": self.path,
            "FAKE_DIR": str(self.tmp),
            "REAL_SLEEP": REAL_SLEEP,
            "DOWNLOAD_ATTEMPTS": str(attempts),
            "DOWNLOAD_RETRY_DELAY_SECONDS": "1",
        }

    def run_script(self, plan: list[str], attempts: int = 5, args: list[str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [BASH, str(SCRIPT), *(args if args is not None else [URL, DIGEST, str(self.output)])],
            env=self.env(plan, attempts),
            capture_output=True,
            text=True,
            check=False,
        )

    def calls(self) -> int:
        path = self.tmp / "calls"
        return int(path.read_text()) if path.exists() else 0

    def curl_args(self, call: int) -> list[str]:
        return (self.tmp / f"args-{call}").read_text().splitlines()

    def sleeps(self) -> list[str]:
        path = self.tmp / "sleeps"
        return path.read_text().splitlines() if path.exists() else []

    def test_a_failed_first_attempt_is_retried(self) -> None:
        result = self.run_script(["fail", "good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(PAYLOAD, self.output.read_bytes())
        self.assertEqual(2, self.calls())
        self.assertIn(f"::warning::{URL}: attempt 1 failed", result.stdout)
        self.assertIn("downloaded on attempt 2", result.stdout)

    def test_each_attempt_fails_fast_and_has_deadlines(self) -> None:
        result = self.run_script(["good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(
            ["-fsSL", "--connect-timeout", "20", "--max-time", "300", "-o", str(self.partial), URL],
            self.curl_args(1),
        )

    def test_the_wait_doubles_after_each_failed_attempt(self) -> None:
        result = self.run_script(["fail", "fail", "bad", "good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual(["1", "2", "4"], self.sleeps())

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
        self.assertEqual(["1", "2"], self.sleeps())
        self.assertIn(f"::error::{URL}: no verified download after 3 attempts", result.stdout)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.partial.exists())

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

    def test_a_wrong_argument_count_is_a_usage_error(self) -> None:
        result = self.run_script([], args=[URL, DIGEST])
        self.assertEqual(2, result.returncode)
        self.assertIn("usage:", result.stderr)
        self.assertEqual(0, self.calls())

    def test_a_cancelled_download_leaves_no_partial_file(self) -> None:
        # The runner cancels a job by signalling its whole process group.
        process = subprocess.Popen(
            [BASH, str(SCRIPT), URL, DIGEST, str(self.output)],
            env=self.env(["hang"], 5),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        deadline = time.monotonic() + HANG_START_TIMEOUT_SECONDS
        while not self.partial.exists() and time.monotonic() < deadline and process.poll() is None:
            time.sleep(0.02)
        self.assertTrue(self.partial.exists(), "the fake curl never started the download")
        os.killpg(process.pid, signal.SIGTERM)
        self.assertEqual(143, process.wait(timeout=HANG_START_TIMEOUT_SECONDS))
        self.assertFalse(self.partial.exists())
        self.assertFalse(self.output.exists())

    def test_it_uses_shasum_where_sha256sum_is_missing(self) -> None:
        if shutil.which("shasum") is None:
            self.skipTest("shasum is not installed")
        # Every system program but sha256sum, as on a macOS runner. User
        # folders stay out: a version manager's shim there can call itself
        # through PATH.
        tools = self.tmp / "tools"
        tools.mkdir()
        for directory in SYSTEM_BIN_DIRS:
            if not os.path.isdir(directory):
                continue
            for entry in os.scandir(directory):
                link = tools / entry.name
                if entry.name != "sha256sum" and not link.exists() and os.access(entry.path, os.X_OK):
                    link.symlink_to(entry.path)
        self.path = f"{self.bin}{os.pathsep}{tools}"
        result = self.run_script(["bad", "good"])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn(f"attempt 1 got SHA-256 {BAD_DIGEST}", result.stdout)
        self.assertEqual(PAYLOAD, self.output.read_bytes())


class BenchWorkflowTests(unittest.TestCase):
    def test_startup_latency_installs_hyperfine_through_the_verified_download(self) -> None:
        bench = BENCH.read_text(encoding="utf-8")
        self.assertRegex(bench, r"scripts/download-verified\.sh \\\n\s+\S+hyperfine\S+\.deb \\\n\s+[0-9a-f]{64} \\\n")
        self.assertIsNone(re.search(r"(?m)^\s*wget\b.*hyperfine", bench))

    def test_the_pgso_runners_install_hyperfine_through_the_verified_download(self) -> None:
        action = SETUP_PGSO.read_text(encoding="utf-8")
        steps = re.findall(r"(?ms)^    - name: Install pinned Hyperfine\n.*?(?=^    - name: |\Z)", action)
        self.assertEqual(2, len(steps), "one step for macOS and one for Linux")
        for step in steps:
            with self.subTest(step=step.splitlines()[2].strip()):
                self.assertIn('"$GITHUB_WORKSPACE/scripts/download-verified.sh"', step)
                self.assertIsNone(re.search(r"(?m)^\s*curl\b", step))


if __name__ == "__main__":
    unittest.main()
