"""Checks scripts/download-verified.sh, which the Startup Latency job uses to
install hyperfine, and scripts/download-tla2tools.sh, which every model check
uses to fetch the TLA+ tools through it.

A fake `curl` first on PATH follows a plan, one line for each call: `fail`
exits as a failed download, `bad` writes the wrong bytes, and `good` writes the
expected bytes. No test uses the network.
"""

from __future__ import annotations

import functools
import hashlib
import os
import pathlib
import re
import stat
import subprocess
import tempfile
import unittest

from scripts.tests.git_env import run_git

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = REPO_ROOT / "scripts" / "download-verified.sh"
TLA_SCRIPT = REPO_ROOT / "scripts" / "download-tla2tools.sh"
# Every CI step that fetches tla2tools.jar calls scripts/download-tla2tools.sh.
# A new model check job adds one; change this number with it.
TLA_DOWNLOAD_SITES = 60
# A call of the script with its output, not its name in the Shellcheck list.
TLA_CALL = re.compile(r"scripts/download-tla2tools\.sh[ \t]+\S")
# The pin, read from the script, so this file holds no copy of it.
TLA_SCRIPT_TEXT = TLA_SCRIPT.read_text(encoding="utf-8")
TLA_URL = re.search(r"https://\S+/tla2tools\.jar", TLA_SCRIPT_TEXT).group(0)
TLA_DIGEST = re.search(r"\b[0-9a-f]{64}\b", TLA_SCRIPT_TEXT).group(0)
# Part of the URL, so a copy of it at another version or in another case counts.
TLA_RELEASES = "tlaplus/tlaplus/releases"
# The tracked files that may name the jar's release URL or digest besides
# the script: the drivers check a jar the person already has against the pin
# and say where to get it, and the docs name the latest release. None of them
# downloads anything.
TLA_PIN_READERS = {
    "tests/tla/drivers/fuzzy_match/lib.ts",
    "tests/tla/drivers/image_route/lib.ts",
    "tests/tla/drivers/mcp_call/lib.ts",
    "tests/tla/drivers/transcript_window/lib.ts",
    "tests/tla/README.md",
    "tests/tla/sdk/check.sh",
    "tests/tla/session_manager/check.sh",
}
BENCH = REPO_ROOT / ".github" / "workflows" / "pr.yml"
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

    def test_attempts_that_are_not_a_whole_number_from_1_to_999_fail_at_once(self) -> None:
        for attempts in (
            "abc", "2.5", "0", "00", "01", "-1", "", " 3", "3 ", "1e3", "0x5",
            "1000", "9223372036854775807", "99999999999999999999",
        ):
            with self.subTest(attempts=attempts):
                (self.tmp / "calls").unlink(missing_ok=True)
                (self.tmp / "plan").write_text("fail\n" * 3)
                env = {
                    **os.environ,
                    "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
                    "FAKE_CURL_DIR": str(self.tmp),
                    "DOWNLOAD_ATTEMPTS": attempts,
                    "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
                }
                # Before the check, abc, 2.5, and the 20-digit value retried for
                # ever; the timeout ends such a run.
                result = subprocess.run(
                    ["bash", str(SCRIPT), URL, DIGEST, str(self.output)],
                    env=env, capture_output=True, text=True, check=False, timeout=30,
                )
                if attempts == "":
                    # An empty value is unset for the default: 5 attempts.
                    self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                    continue
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertIn(f"::error::DOWNLOAD_ATTEMPTS must be a whole number from 1 to 999, not '{attempts}'", result.stderr)
                self.assertEqual(0, self.calls())
                self.assertFalse(self.output.exists())

    def test_attempts_of_one_and_more_are_accepted(self) -> None:
        for attempts, calls in (("1", 1), ("3", 3), ("10", 3), ("999", 3)):
            with self.subTest(attempts=attempts):
                (self.tmp / "calls").unlink(missing_ok=True)
                self.output.unlink(missing_ok=True)
                result = self.run_script(["fail", "fail", "good"], attempts=int(attempts))
                self.assertEqual(calls, self.calls())
                self.assertEqual(0 if calls == 3 else 1, result.returncode, result.stdout + result.stderr)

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

    def test_invalid_digest_fails_at_once_without_downloading_or_accepting_cache(self) -> None:
        self.output.write_bytes(PAYLOAD)
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            "FAKE_CURL_DIR": str(self.tmp),
            "DOWNLOAD_RETRY_DELAY_SECONDS": "0",
        }
        (self.tmp / "plan").write_text("good\n")
        for bad in (
            "", "abc", "a" * 63, "a" * 65, DIGEST.upper(), "g" * 64, f" {DIGEST}", f"{DIGEST} ",
            f"{DIGEST}\n", "a\n::add-mask::x", "a\r::error::forged", "a\n##[add-mask]x", "a\x1b[31m",
        ):
            with self.subTest(digest=bad):
                (self.tmp / "calls").unlink(missing_ok=True)
                result = subprocess.run(
                    ["bash", str(SCRIPT), URL, bad, str(self.output)],
                    env=env, capture_output=True, check=False, timeout=30,
                )
                stdout = result.stdout.decode("utf-8", "replace")
                stderr = result.stderr.decode("utf-8", "replace")
                self.assertEqual(2, result.returncode, stdout + stderr)
                self.assertIn("64 lowercase hex", stderr)
                self.assertEqual(1, len(stderr.splitlines()), repr(stderr))
                for forbidden in ("\x1b", "\r", "::add-mask::", "##[add-mask]", "::error::forged"):
                    self.assertNotIn(forbidden, stderr)
                self.assertEqual(0, self.calls())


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

    def test_only_the_script_downloads_the_jar(self) -> None:
        texts = tracked_texts()
        # The read covers the repository, so it cannot pass on none.
        self.assertIn("scripts/download-tla2tools.sh", texts)
        self.assertIn(".github/workflows/pr.yml", texts)
        self.assertEqual([], tla_pin_problems(texts))

    def test_a_call_in_an_action_or_a_yaml_workflow_counts(self) -> None:
        texts = tracked_texts()
        call = '      - run: scripts/download-tla2tools.sh "$RUNNER_TEMP/tla2tools.jar"\n'
        for name in (".github/actions/fetch-tla/action.yml", ".github/workflows/tla-extra.yaml"):
            with self.subTest(file=name):
                self.assertEqual(
                    [f"{TLA_DOWNLOAD_SITES + 1} steps under .github call scripts/download-tla2tools.sh, expected {TLA_DOWNLOAD_SITES}"],
                    tla_pin_problems({**texts, name: "steps:\n" + call}),
                )

    def test_a_copy_of_the_pin_anywhere_fails(self) -> None:
        texts = tracked_texts()
        upper_url = TLA_URL.replace("tlaplus/tlaplus", "TLAplus/TLAplus")
        cases = {
            "the URL in an action": (".github/actions/fetch-tla/action.yml",
                f'runs:\n  using: composite\n  steps:\n    - run: curl -fsSL -o "$RUNNER_TEMP/tla2tools.jar" {TLA_URL}\n'),
            "the URL in a .yaml workflow": (".github/workflows/tla-extra.yaml",
                f"jobs:\n  a:\n    steps:\n      - run: wget {TLA_URL}\n"),
            "the URL in an env value": (".github/workflows/tla-env.yml",
                f'env:\n  TLA_URL: "{TLA_URL}"\njobs:\n  a:\n    steps:\n      - run: curl -fsSL -o t.jar "$TLA_URL"\n'),
            "the URL on a continued curl line": (".github/workflows/tla-continued.yml",
                f"jobs:\n  a:\n    steps:\n      - run: |\n          curl -fsSL \\\n            {upper_url}\n"),
            "the digest in a second script": ("scripts/get-tla.sh",
                f'#!/bin/sh\necho "{TLA_DIGEST.upper()}  tla2tools.jar" | sha256sum -c -\n'),
            "the URL at another version": ("tests/tla/drivers/new/lib.ts",
                "// https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar\n"),
        }
        for case, (name, text) in cases.items():
            with self.subTest(case=case):
                problems = tla_pin_problems({**texts, name: text})
                self.assertEqual(
                    [f"{name} names tla2tools.jar's release URL or digest; download it with scripts/download-tla2tools.sh"],
                    problems,
                )

    def test_a_removed_caller_fails(self) -> None:
        texts = tracked_texts()
        ci = ".github/workflows/pr.yml"
        call = 'scripts/download-tla2tools.sh "$jar"'
        self.assertIn(call, texts[ci])
        for removed, replacement in ((1, "true"), (2, "true"), (1, "")):
            with self.subTest(removed=removed, replacement=replacement):
                changed = {**texts, ci: texts[ci].replace(call, replacement, removed)}
                self.assertEqual(
                    [f"{TLA_DOWNLOAD_SITES - removed} steps under .github call scripts/download-tla2tools.sh, expected {TLA_DOWNLOAD_SITES}"],
                    tla_pin_problems(changed),
                )

    def test_a_pin_reader_that_stops_naming_the_pin_fails(self) -> None:
        # The list stays exact, so it cannot keep a file that no longer needs it.
        texts = tracked_texts()
        name = "tests/tla/README.md"
        changed = {**texts, name: texts[name].replace(TLA_RELEASES, "example/releases")}
        self.assertEqual([f"{name} is a listed reader of the jar's pin but no longer names it"], tla_pin_problems(changed))


@functools.cache
def tracked_texts() -> dict[str, str]:
    """Every file git tracks in this checkout, as text, keyed by its path. A
    file that is not UTF-8 text is read with its bad bytes replaced."""
    names = run_git(REPO_ROOT, "ls-files", "-z").split("\0")
    texts = {}
    for name in filter(None, names):
        path = REPO_ROOT / name
        if path.is_file() and not path.is_symlink():
            texts[name] = path.read_bytes().decode("utf-8", errors="replace")
    return texts


def tla_pin_problems(texts: dict[str, str], expected: int = TLA_DOWNLOAD_SITES) -> list[str]:
    """What keeps scripts/download-tla2tools.sh from being the one way to get
    tla2tools.jar in `texts`, which maps each tracked file to its text: a file
    other than the script and its listed readers that names the jar's release
    URL or digest, in any case, a listed reader that no longer does, and a
    number of calls to the script in .github's YAML files other than
    `expected`. It looks for copies of the old download, not for a URL built
    to hide."""
    found = []
    holders = set()
    for name, text in texts.items():
        if name == "scripts/tests/test_download_verified.py":
            continue
        lowered = text.lower()
        if TLA_RELEASES in lowered or TLA_DIGEST in lowered:
            holders.add(name)
    for name in sorted(holders - TLA_PIN_READERS - {"scripts/download-tla2tools.sh"}):
        found.append(f"{name} names tla2tools.jar's release URL or digest; download it with scripts/download-tla2tools.sh")
    for name in sorted(TLA_PIN_READERS - holders):
        found.append(f"{name} is a listed reader of the jar's pin but no longer names it")
    callers = sum(
        len(TLA_CALL.findall(text))
        for name, text in texts.items()
        if name.startswith(".github/") and name.endswith((".yml", ".yaml"))
    )
    if callers != expected:
        found.append(f"{callers} steps under .github call scripts/download-tla2tools.sh, expected {expected}")
    return found


if __name__ == "__main__":
    unittest.main()
