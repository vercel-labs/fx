from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

from scripts.tests.workflow_text import has_line, step_index, step_start, workflow_job, workflow_jobs, workflow_step

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "check-provider-versions.sh"
# How the script must call curl: fail on an HTTP error (-f), print no
# progress but print errors (-sS), and give up after 20 s.
REQUIRED_CURL_ARGS = ("-fsS", "--max-time", "20")
CODEX_URL = "https://registry.npmjs.org/@openai/codex/latest"
GROK_URL = "https://x.ai/cli/stable"
URLS = (CODEX_URL, GROK_URL)
PINS_FILE = "src/core/gateway/provider_versions.zig"
RELEASE_PATH = REPO_ROOT / ".github" / "workflows" / "release.yml"
STRICT_CHECK = "run: scripts/check-provider-versions.sh"
PUBLISH_CHECK = "run: scripts/check-provider-versions.sh --at-publish"
# The current Codex and Grok releases for pins 0.172.0 and 1.0.92, by the
# first part that differs.
GAPS = {
    "patch": ("0.172.2", "1.0.94"),
    "minor": ("0.175.0", "1.1.0"),
    "major": ("1.0.0", "2.0.0"),
}

# curl keeps the last of a repeated option and has --no-<name> and short
# forms, so only the exact call counts. Each URL's answer comes from
# $FAKE_CURL_ANSWERS; "fail" fails like curl -f on an HTTP error.
FAKE_CURL = r'''#!/usr/bin/env python3
import json
import os
import sys

required = json.loads(os.environ["FAKE_CURL_REQUIRED"])
answers = json.loads(os.environ["FAKE_CURL_ANSWERS"])
args = sys.argv[1:]
if args[:-1] != required:
    print(f"fake curl refuses {args}: the script must call curl {' '.join(required)} <url>", file=sys.stderr)
    raise SystemExit(2)
url = args[-1]
if url not in answers:
    print(f"unexpected url {url}", file=sys.stderr)
    raise SystemExit(2)
if answers[url] == "fail":
    raise SystemExit(22)
sys.stdout.write(answers[url])
'''


class CheckProviderVersionsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.temp.name)
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT_PATH, self.root / "scripts" / SCRIPT_PATH.name)
        (self.root / "src/core/gateway").mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        self.write_pins("0.172.0", "1.0.92")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write_pins(self, codex: str, grok: str) -> None:
        (self.root / "src/core/gateway/provider_versions.zig").write_text(
            f'pub const codex_client_version = "{codex}";\n'
            f'pub const grok_client_version = "{grok}";\n'
        )

    def run_check(self, codex: str, grok: str, *args: str) -> subprocess.CompletedProcess[str]:
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            FAKE_CURL_ANSWERS=json.dumps({CODEX_URL: codex, GROK_URL: grok}),
            FAKE_CURL_REQUIRED=json.dumps(REQUIRED_CURL_ARGS),
        )
        return subprocess.run(
            ["bash", str(self.root / "scripts" / SCRIPT_PATH.name), *args],
            env=env, capture_output=True, text=True,
        )

    def test_each_gap_fails_at_the_start_of_a_run(self) -> None:
        for gap, (codex, grok) in GAPS.items():
            with self.subTest(gap=gap):
                result = self.run_check(json.dumps({"version": codex}), grok)
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                self.assertIn(f'::error file={PINS_FILE}::Codex client version 0.172.0 is behind', result.stdout)
                self.assertIn(f'Set codex_client_version to "{codex}"', result.stdout)
                self.assertIn(f'::error file={PINS_FILE}::Grok client version 1.0.92 is behind', result.stdout)

    def test_each_gap_only_warns_at_publish(self) -> None:
        for gap, (codex, grok) in GAPS.items():
            with self.subTest(gap=gap):
                result = self.run_check(json.dumps({"version": codex}), grok, "--at-publish")
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertNotIn("::error", result.stdout)
                self.assertIn(f'::warning file={PINS_FILE}::Codex client version 0.172.0 is behind', result.stdout)
                self.assertIn(f'Set codex_client_version to "{codex}"', result.stdout)
                self.assertIn(f'::warning file={PINS_FILE}::Grok client version 1.0.92 is behind', result.stdout)

    def test_current_pins_pass_at_publish_without_a_warning(self) -> None:
        result = self.run_check('{"version":"0.172.0"}', "1.0.92", "--at-publish")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("::", result.stdout)
        self.assertIn("Codex client version 0.172.0 is current.", result.stdout)

    def test_a_failed_fetch_only_warns_at_publish(self) -> None:
        result = self.run_check("fail", '1.0.92\x1b[31m', "--at-publish")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn("::error", result.stdout)
        self.assertIn("::warning::Could not read the current Codex release", result.stdout)
        self.assertIn("::warning::Could not read the current Grok release", result.stdout)
        self.assertNotIn("\x1b", result.stdout)

    def test_an_unreadable_pin_fails_at_publish(self) -> None:
        self.write_pins("0.172.0", "1.0")
        result = self.run_check('{"version":"0.172.0"}', "1.0.92", "--at-publish")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(f"::error file={PINS_FILE}::Could not read grok_client_version", result.stdout)

    def test_any_other_argument_is_a_usage_error(self) -> None:
        for args in (("--at-publish", "--at-publish"), ("--strict",), ("at-publish",), ("",)):
            with self.subTest(args=args):
                result = self.run_check('{"version":"0.180.0"}', "1.0.92", *args)
                self.assertEqual(2, result.returncode, result.stdout + result.stderr)
                self.assertIn("usage: scripts/check-provider-versions.sh [--at-publish]", result.stderr)
                self.assertEqual("", result.stdout)

    def test_current_pins_pass(self) -> None:
        result = self.run_check('{"version":"0.172.0"}', "1.0.92\n")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("Codex client version 0.172.0 is current.", result.stdout)
        self.assertIn("Grok client version 1.0.92 is current.", result.stdout)

    def test_a_tree_in_a_folder_whose_name_starts_with_a_dash_is_read(self) -> None:
        # dirname and cd take a leading - as an option unless -- comes first.
        tree = self.root / "-tree"
        shutil.copytree(self.root / "scripts", tree / "scripts")
        shutil.copytree(self.root / "src", tree / "src")
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            FAKE_CURL_ANSWERS=json.dumps({CODEX_URL: '{"version":"0.172.0"}', GROK_URL: "1.0.92\n"}),
            FAKE_CURL_REQUIRED=json.dumps(REQUIRED_CURL_ARGS),
        )
        result = subprocess.run(
            ["bash", "--", f"-tree/scripts/{SCRIPT_PATH.name}"], cwd=self.root, env=env, capture_output=True, text=True
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertIn("Codex client version 0.172.0 is current.", result.stdout)

    def test_a_relative_call_with_cdpath_exported_reads_its_own_tree(self) -> None:
        # The script starts with cd "$(dirname "$0")/..". Called by a relative
        # path, that folder does not start with ./, so with CDPATH set bash
        # looks it up in CDPATH first, and here finds the lure.
        lure = self.root / "lure"
        (lure / "scripts").mkdir(parents=True)
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            FAKE_CURL_ANSWERS=json.dumps({CODEX_URL: '{"version":"0.172.0"}', GROK_URL: "1.0.92\n"}),
            FAKE_CURL_REQUIRED=json.dumps(REQUIRED_CURL_ARGS),
            CDPATH=str(lure),
        )
        result = subprocess.run(
            ["bash", f"scripts/{SCRIPT_PATH.name}"], cwd=self.root, env=env, capture_output=True, text=True
        )
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertNotIn(str(lure), result.stdout)
        self.assertIn("Codex client version 0.172.0 is current.", result.stdout)

    def test_a_pin_newer_than_the_release_passes(self) -> None:
        result = self.run_check('{"version":"0.171.9"}', "1.0.92")
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)

    def test_a_pin_behind_the_release_fails_and_names_the_line(self) -> None:
        result = self.run_check('{"version":"0.180.0"}', "1.0.100")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn('Set codex_client_version to "0.180.0"', result.stdout)
        self.assertIn('Set grok_client_version to "1.0.100"', result.stdout)

    def test_a_failed_fetch_fails(self) -> None:
        result = self.run_check("fail", "fail")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("Could not read the current Codex release", result.stdout)
        self.assertIn("Could not read the current Grok release", result.stdout)

    def test_an_unreadable_pin_fails(self) -> None:
        self.write_pins("latest", "1.0.92")
        result = self.run_check('{"version":"0.172.0"}', "1.0.92")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn("Could not read codex_client_version", result.stdout)

    def test_each_fetch_fails_without_the_required_curl_flags(self) -> None:
        script_path = self.root / "scripts" / SCRIPT_PATH.name
        script = script_path.read_text()
        for url in URLS:
            call = " ".join(("curl", *REQUIRED_CURL_ARGS, url))
            self.assertEqual(script.count(call), 1, f"the script must call {call} once")
            edits = {
                "no -f": call.replace("-fsS", "-sS"),
                "no -S": call.replace("-fsS", "-fs"),
                "no deadline": call.replace(" --max-time 20", ""),
                "longer deadline": call.replace("--max-time 20", "--max-time 200"),
                "later deadline": call.replace(url, f"--max-time 600 {url}"),
                "short deadline option": call.replace(url, f"-m 600 {url}"),
                "no-fail": call.replace(url, f"--no-fail {url}"),
            }
            for edit, wrong in edits.items():
                with self.subTest(url=url, edit=edit):
                    script_path.write_text(script.replace(call, wrong))
                    result = self.run_check('{"version":"0.172.0"}', "1.0.92")
                    self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                    self.assertIn("fake curl refuses", result.stderr, result.stdout + result.stderr)
        script_path.write_text(script)

    def test_upstream_text_reaches_the_log_short_and_printable(self) -> None:
        hostile = "1.0.92\x1b]8;;https://example.com\x07" + "x" * 200
        result = self.run_check('{"version":"0.172.0"}', hostile)
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        line = next(line for line in result.stdout.splitlines() if "Grok release" in line)
        shown = line.split("got '", 1)[1].rsplit("'", 1)[0]
        self.assertNotIn("\x1b", line)
        self.assertNotIn("\x07", line)
        self.assertLessEqual(len(shown), 40)


class ReleaseWorkflowTests(unittest.TestCase):
    """A stale pin fails a release in minutes, before any build, and a pin that
    fell behind while the run built and waited never fails it at the end."""

    STEP_NAME = "      - name: Check pinned provider client versions\n"
    # The step whose `id: check` gives the outputs the pin check reads.
    CHECK_STEP_NAME = "      - name: Check if release needed\n"
    DOC_STEP = "      - name: Doc\n        run: |\n"

    def setUp(self) -> None:
        self.workflow = RELEASE_PATH.read_text()

    def assert_checks_the_pins_after_the_check_step(self, check_version: str) -> None:
        self.assertNotEqual(-1, step_start(check_version, self.STEP_NAME), check_version)
        step = workflow_step(check_version, self.STEP_NAME)
        self.assertTrue(has_line(step, STRICT_CHECK, "        "), step)
        self.assertTrue(has_line(step, "if: steps.check.outputs.needed == 'true'", "        "), step)
        self.assertNotEqual(-1, step_start(check_version, self.CHECK_STEP_NAME), check_version)
        check_step = workflow_step(check_version, self.CHECK_STEP_NAME)
        self.assertTrue(has_line(check_step, "id: check", "        "), check_step)
        self.assertLess(step_index(check_version, self.CHECK_STEP_NAME), step_index(check_version, self.STEP_NAME))

    def test_a_release_checks_the_pins_strictly_before_it_builds(self) -> None:
        check_version = workflow_job(self.workflow, "check-version")
        self.assert_checks_the_pins_after_the_check_step(check_version)
        for name, job in workflow_jobs(self.workflow).items():
            if name == "check-version":
                continue
            with self.subTest(job=name):
                needs = re.search(r"^    needs: (.*)$", job, re.MULTILINE)
                self.assertIsNotNone(needs, f"{name} must wait for check-version")
                self.assertIn("check-version", re.findall(r"[A-Za-z0-9_-]+", needs.group(1)))

    def test_a_deeper_copy_of_the_pin_step_name_is_not_the_step(self) -> None:
        # A deeper copy of the name line before `id: check`, as in a block
        # scalar, does not stand for the step's place.
        check_version = workflow_job(self.workflow, "check-version")
        decoy = check_version.replace(self.CHECK_STEP_NAME, self.DOC_STEP + "    " + self.STEP_NAME + self.CHECK_STEP_NAME, 1)
        self.assertNotEqual(check_version, decoy)
        self.assert_checks_the_pins_after_the_check_step(decoy)

    def test_a_deeper_copy_of_the_check_id_is_not_the_check_step(self) -> None:
        # With the check step's id changed, a deeper `id: check` line before
        # the pin step stood for it.
        check_version = workflow_job(self.workflow, "check-version")
        decoy = check_version.replace(
            self.CHECK_STEP_NAME + "        id: check\n",
            self.DOC_STEP + "          id: check\n" + self.CHECK_STEP_NAME + "        id: decide\n",
            1,
        )
        self.assertNotEqual(check_version, decoy)
        with self.assertRaises(AssertionError):
            self.assert_checks_the_pins_after_the_check_step(decoy)

    def test_validate_only_runs_the_pin_check(self) -> None:
        check_version = workflow_job(self.workflow, "check-version")
        check_step = workflow_step(check_version, self.CHECK_STEP_NAME)
        branch = re.search(
            r'(?m)^[ \t]*if \[\[ "\$VALIDATE_ONLY" == true \]\]; then\n(.*?)\n[ \t]*(?:elif|else|fi)\b',
            check_step,
            re.DOTALL,
        )
        if branch is None:
            self.fail(check_step)
        self.assertTrue(has_line(branch.group(1), 'echo "needed=true" >> "$GITHUB_OUTPUT"'), branch.group(1))
        self.assertTrue(has_line(branch.group(1), 'echo "publish=false" >> "$GITHUB_OUTPUT"'), branch.group(1))
        decoy = check_version.replace(
            "        if: steps.check.outputs.needed == 'true'\n",
            "        if: steps.check.outputs.publish == 'true'\n",
            1,
        )
        self.assertNotEqual(check_version, decoy)
        with self.assertRaises(AssertionError):
            self.assert_checks_the_pins_after_the_check_step(decoy)

    def test_the_publish_step_only_warns_on_a_gap(self) -> None:
        release = workflow_job(self.workflow, "release")
        step = workflow_step(release, self.STEP_NAME)
        self.assertTrue(has_line(step, PUBLISH_CHECK, "        "), step)
        self.assertFalse(has_line(release, STRICT_CHECK), release)


if __name__ == "__main__":
    unittest.main()
