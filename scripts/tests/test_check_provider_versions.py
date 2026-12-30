from __future__ import annotations

import concurrent.futures
import http.server
import json
import os
import pathlib
import random
import re
import shutil
import socket
import subprocess
import tempfile
import threading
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
# Older Codex and Grok releases for pins that are ahead (or after a rollback).
AHEAD_CASES = {
    "patch": (("0.172.2", "1.0.123"), ("0.172.0", "1.0.122")),
    "minor": (("0.181.0", "1.1.0"), ("0.180.0", "1.0.122")),
    "major": (("2.0.0", "2.0.0"), ("1.0.0", "1.0.122")),
}
PROXY_ENV_VARS = ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy")
VERSION_RE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+", re.ASCII)
PRERELEASE_RE = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+-[A-Za-z0-9.-]+", re.ASCII)
REAL_CURL = shutil.which("curl")

# curl keeps the last of a repeated option and has --no-<name> and short
# forms, so only the exact call counts. When FAKE_CURL_REAL and FAKE_CURL_URLS
# are set, execs the real curl against the mapped URL; otherwise each URL's
# answer comes from $FAKE_CURL_ANSWERS ("fail" fails like curl -f).
FAKE_CURL = r'''#!/usr/bin/env python3
import json
import os
import sys

required = json.loads(os.environ["FAKE_CURL_REQUIRED"])
real_curl = os.environ.get("FAKE_CURL_REAL")
urls_raw = os.environ.get("FAKE_CURL_URLS")
args = sys.argv[1:]
if args[:-1] != required:
    print(f"fake curl refuses {args}: the script must call curl {' '.join(required)} <url>", file=sys.stderr)
    raise SystemExit(2)
url = args[-1]
mapping = json.loads(urls_raw if real_curl and urls_raw else os.environ["FAKE_CURL_ANSWERS"])
if url not in mapping:
    print(f"unexpected url {url}", file=sys.stderr)
    raise SystemExit(2)
if real_curl and urls_raw:
    os.execv(real_curl, [real_curl, *args[:-1], mapping[url]])
if mapping[url] == "fail":
    raise SystemExit(22)
sys.stdout.write(mapping[url])
'''


class _ScriptTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT_PATH, self.root / "scripts" / SCRIPT_PATH.name)
        (self.root / "src/core/gateway").mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        curl = self.bin / "curl"
        curl.write_text(FAKE_CURL, encoding="utf-8")
        curl.chmod(0o755)

    def write_pins(self, codex: str, grok: str, root: pathlib.Path | None = None) -> None:
        ((root or self.root) / PINS_FILE).write_text(
            f'pub const codex_client_version = "{codex}";\n'
            f'pub const grok_client_version = "{grok}";\n',
            encoding="utf-8",
        )


class CheckProviderVersionsTests(_ScriptTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.write_pins("0.172.0", "1.0.92")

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

    def test_a_pin_newer_than_the_release_fails_and_warns_at_publish(self) -> None:
        for gap, (pins, releases) in AHEAD_CASES.items():
            with self.subTest(gap=gap):
                self.write_pins(*pins)
                for flags, expected_rc, level in (((), 1, "::error"), (("--at-publish",), 0, "::warning")):
                    result = self.run_check(json.dumps({"version": releases[0]}), releases[1], *flags)
                    self.assertEqual(expected_rc, result.returncode, result.stdout + result.stderr)
                    if expected_rc == 0:
                        self.assertNotIn("::error", result.stdout)
                    for label, constant, pin, rel in (
                        ("Codex", "codex_client_version", pins[0], releases[0]),
                        ("Grok", "grok_client_version", pins[1], releases[1]),
                    ):
                        self.assertIn(
                            f"{level} file={PINS_FILE}::{label} client version {pin} is ahead of the current release {rel}",
                            result.stdout,
                        )
                        self.assertIn(f'Set {constant} to "{rel}"', result.stdout)
        for label, pins, releases in (
            ("Codex", ("0.181.0", "1.0.122"), ("0.180.0", "1.0.122")),
            ("Grok", ("0.180.0", "1.0.123"), ("0.180.0", "1.0.122")),
        ):
            with self.subTest(single=label):
                self.write_pins(*pins)
                result = self.run_check(json.dumps({"version": releases[0]}), releases[1])
                self.assertEqual(1, result.returncode, result.stdout + result.stderr)
                self.assertIn(f"::error file={PINS_FILE}::{label} client version", result.stdout)
                self.assertIn("is ahead of", result.stdout)

    def test_an_unreadable_pin_still_fails_when_release_is_a_prerelease(self) -> None:
        self.write_pins("0.180.0-beta.1", "1.0.122")
        result = self.run_check('{"version":"0.180.0-beta.1"}', "1.0.122", "--at-publish")
        self.assertEqual(1, result.returncode, result.stdout + result.stderr)
        self.assertIn(f"::error file={PINS_FILE}::Could not read codex_client_version", result.stdout)

    def test_over_40_byte_numeric_release_is_truncated_without_set_advice(self) -> None:
        huge = "9" * 50 + ".0.0"
        smaller_huge = "8" * 50 + ".0.0"
        padded = "0" * 50 + "1.0.122"
        for name, pins, releases, expected in (
            ("behind", ("0.180.0", "1.0.122"), (huge, huge), ("is behind", "is behind")),
            ("ahead", (huge, huge), (smaller_huge, smaller_huge), ("is ahead of", "is ahead of")),
            ("mismatch", ("1.0.122", "1.0.122"), (padded, padded), ("does not match", "does not match")),
        ):
            with self.subTest(case=name):
                self.write_pins(*pins)
                for flags, expected_rc in (((), 1), (("--at-publish",), 0)):
                    result = self.run_check(json.dumps({"version": releases[0]}), releases[1], *flags)
                    self.assertEqual(expected_rc, result.returncode, result.stdout + result.stderr)
                    for label, constant, rel, phrase in (
                        ("Codex", "codex_client_version", releases[0], expected[0]),
                        ("Grok", "grok_client_version", releases[1], expected[1]),
                    ):
                        line = _provider_line(result.stdout, label, constant)
                        self.assertIn(f"{phrase} the current release {rel[:40]}", line)
                        self.assertNotIn(rel, line)
                        self.assertNotIn("Set ", line)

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
        self.assertTrue(has_line(step, "if: steps.check.outputs.publish == 'true'", "        "), step)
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

    def test_the_publish_step_only_warns_on_a_gap(self) -> None:
        release = workflow_job(self.workflow, "release")
        step = workflow_step(release, self.STEP_NAME)
        self.assertTrue(has_line(step, PUBLISH_CHECK, "        "), step)
        self.assertFalse(has_line(release, STRICT_CHECK), release)


class _FakeUpstreamServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.routes: dict[str, tuple[str, int, bytes]] = {}
        super().__init__(("127.0.0.1", 0), _FakeUpstreamHandler)


class _FakeUpstreamHandler(http.server.BaseHTTPRequestHandler):
    server: _FakeUpstreamServer

    def log_message(self, format: str, *args: object) -> None:
        del format, args

    def do_GET(self) -> None:
        with self.server.lock:
            entry = self.server.routes.get(self.path, ("ok", 404, b"not found"))
        kind, status, body = entry
        if kind == "drop":
            self.close_connection = True
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            return
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def _closed_local_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _shown(value: str) -> str:
    return bytes(b for b in value.encode("utf-8") if 0x20 <= b <= 0x7E)[:40].decode("ascii")


def _expected_outcome(pin: str, extracted: str) -> tuple[str, str]:
    if not VERSION_RE.fullmatch(pin):
        return ("bad_pin", "Could not read ")
    if PRERELEASE_RE.fullmatch(extracted):
        return ("prerelease", "pre-release")
    if not VERSION_RE.fullmatch(extracted):
        return ("bad_latest", "Could not read")
    pin_parts = tuple(int(part) for part in pin.split("."))
    latest_parts = tuple(int(part) for part in extracted.split("."))
    if pin_parts < latest_parts:
        return ("behind", "is behind")
    if pin_parts > latest_parts:
        return ("ahead", "is ahead of")
    if pin != extracted:
        return ("mismatch", "does not match")
    return ("current", "is current.")


def _extract_codex(payload: str) -> str:
    if payload == "fail":
        return ""
    try:
        value = json.loads(payload)["version"]
    except (ValueError, KeyError, TypeError):
        return ""
    if not isinstance(value, str) or "\x00" in value or value.endswith("\n"):
        return ""
    return value


def _extract_grok(payload: str) -> str:
    if payload == "fail":
        return ""
    stripped = payload.strip()
    if "\x00" in stripped:
        return ""
    return stripped


def _provider_line(stdout: str, label: str, constant: str) -> str:
    for line in stdout.splitlines():
        if f"{label} client version" in line or f"current {label} release" in line or f"read {constant}" in line:
            return line
    raise AssertionError(f"missing {label} line in:\n{stdout}")


class CheckProviderVersionsHttpTests(_ScriptTestCase):
    def setUp(self) -> None:
        self.assertIsNotNone(REAL_CURL, "curl must be available on PATH")
        super().setUp()
        self.server = _FakeUpstreamServer()
        self.addCleanup(self.server.server_close)
        self.port = int(self.server.server_address[1])
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self.thread.start()
        self.addCleanup(self._stop_server)
        self.write_pins("0.180.0", "1.0.122")

    def _stop_server(self) -> None:
        try:
            self.server.shutdown()
        finally:
            self.thread.join(timeout=5)
        self.assertFalse(self.thread.is_alive(), "HTTP test server thread did not exit")

    def set_routes(self, codex: tuple[str, int, bytes], grok: tuple[str, int, bytes]) -> None:
        with self.server.lock:
            self.server.routes["/codex"] = codex
            self.server.routes["/grok"] = grok

    def run_http(self, *args: str, url_map: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        assert REAL_CURL is not None
        env = {k: v for k, v in os.environ.items() if k not in PROXY_ENV_VARS}
        env.update(
            PATH=f"{self.bin}:{os.environ['PATH']}",
            NO_PROXY="127.0.0.1,localhost",
            no_proxy="127.0.0.1,localhost",
            FAKE_CURL_REQUIRED=json.dumps(REQUIRED_CURL_ARGS),
            FAKE_CURL_REAL=REAL_CURL,
            FAKE_CURL_URLS=json.dumps(
                url_map or {CODEX_URL: f"http://127.0.0.1:{self.port}/codex", GROK_URL: f"http://127.0.0.1:{self.port}/grok"}
            ),
        )
        return subprocess.run(
            ["bash", str(self.root / "scripts" / SCRIPT_PATH.name), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_older_equal_newer_and_mixed_over_http(self) -> None:
        for variant, codex_body, grok_body in (
            ("plain", b'{"version":"0.180.0"}', b"1.0.122"),
            ("whitespace", b'{"version": "0.180.0"}  \r\n', b"  1.0.122 \r\n"),
        ):
            with self.subTest(equal=variant):
                self.set_routes(("ok", 200, codex_body), ("ok", 200, grok_body))
                for flags in ((), ("--at-publish",)):
                    res = self.run_http(*flags)
                    self.assertEqual(0, res.returncode, res.stdout + res.stderr)
                    self.assertNotIn("::", res.stdout)

        for name, pins, releases, phrases in (
            ("older", ("0.180.0", "1.0.122"), ("0.181.0", "1.0.123"), ("is behind", "is behind")),
            ("newer", ("0.181.0", "1.0.123"), ("0.180.0", "1.0.122"), ("is ahead of", "is ahead of")),
            ("mixed", ("0.179.0", "1.0.123"), ("0.180.0", "1.0.122"), ("is behind", "is ahead of")),
            ("leading_zero_pin", ("0.0180.0", "1.00.122"), ("0.180.0", "1.0.122"), ("does not match", "does not match")),
            ("leading_zero_rel", ("0.180.0", "1.0.122"), ("0.0180.0", "1.00.122"), ("does not match", "does not match")),
        ):
            with self.subTest(case=name):
                self.write_pins(*pins)
                self.set_routes(
                    ("ok", 200, json.dumps({"version": releases[0]}).encode("utf-8")),
                    ("ok", 200, releases[1].encode("utf-8")),
                )
                for flags, expected_rc, level in (((), 1, "::error"), (("--at-publish",), 0, "::warning")):
                    res = self.run_http(*flags)
                    self.assertEqual(expected_rc, res.returncode, res.stdout + res.stderr)
                    if expected_rc == 0:
                        self.assertNotIn("::error", res.stdout)
                    for label, constant, phrase in (
                        ("Codex", "codex_client_version", phrases[0]),
                        ("Grok", "grok_client_version", phrases[1]),
                    ):
                        line = _provider_line(res.stdout, label, constant)
                        self.assertTrue(line.startswith(f"{level} file={PINS_FILE}::"), line)
                        self.assertIn(phrase, line)
                        if phrase == "does not match":
                            self.assertNotIn("is behind", line)
                            self.assertNotIn("is ahead of", line)
                            self.assertNotIn("pre-release", line)

    def test_prerelease_and_truncation_over_http(self) -> None:
        for name, codex_ver, grok_ver in (
            ("short", "0.180.0-beta.1", "1.0.122-rc.1"),
            ("long", "0.180.0-" + "a" * 60, "1.0.122-" + "b" * 60),
        ):
            with self.subTest(case=name):
                self.set_routes(
                    ("ok", 200, json.dumps({"version": codex_ver}).encode("utf-8")),
                    ("ok", 200, grok_ver.encode("utf-8")),
                )
                for flags, expected_rc, level in (((), 1, "::error"), (("--at-publish",), 0, "::warning")):
                    res = self.run_http(*flags)
                    self.assertEqual(expected_rc, res.returncode, res.stdout + res.stderr)
                    for label, constant, ver in (
                        ("Codex", "codex_client_version", codex_ver),
                        ("Grok", "grok_client_version", grok_ver),
                    ):
                        line = _provider_line(res.stdout, label, constant)
                        self.assertTrue(line.startswith(f"{level} file={PINS_FILE}::"), line)
                        self.assertIn("pre-release", line)
                        shown = line.split("release '", 1)[1].split("', which is a pre-release.", 1)[0]
                        self.assertLessEqual(len(shown.encode("utf-8")), 40)
                        self.assertEqual(_shown(ver), shown)

    def test_no_answer_over_http(self) -> None:
        closed = _closed_local_port()
        closed_map = {CODEX_URL: f"http://127.0.0.1:{closed}/codex", GROK_URL: f"http://127.0.0.1:{closed}/grok"}
        cases: list[tuple[str, dict[str, str] | None, tuple[str, int, bytes], tuple[str, int, bytes]]] = [
            ("connection_refused", closed_map, ("ok", 200, b""), ("ok", 200, b"")),
            ("empty_reply", None, ("drop", 0, b""), ("drop", 0, b"")),
            ("http_500", None, ("ok", 500, b'{"version":"0.180.0"}'), ("ok", 500, b"1.0.122")),
            ("http_404", None, ("ok", 404, b'{"version":"0.180.0"}'), ("ok", 404, b"1.0.122")),
        ]
        for name, url_map, codex_route, grok_route in cases:
            with self.subTest(case=name):
                self.set_routes(codex_route, grok_route)
                for flags, expected_rc, level in (((), 1, "::error"), (("--at-publish",), 0, "::warning")):
                    res = self.run_http(*flags, url_map=url_map)
                    self.assertEqual(expected_rc, res.returncode, res.stdout + res.stderr)
                    if expected_rc == 0:
                        self.assertNotIn("::error", res.stdout)
                    self.assertIn(f"{level}::Could not read the current Codex release", res.stdout)
                    self.assertIn(f"{level}::Could not read the current Grok release", res.stdout)

    def test_broken_answers_over_http(self) -> None:
        codex_bad = [
            b"{bad",
            b"{}",
            b'{"version": null}',
            b'{"version": 123}',
            b'{"version": true}',
            b'{"version": ""}',
            b"",
            b'{"version": "latest"}',
            b'{"version": "0.180"}',
            b'{"version": "0.180.0+build.1"}',
            b'{"version": "0.180.0\\n0.180.0"}',
            b'{"version": "0.180.0\\n"}',
            b'{"version": "0.180.0\\u0000"}',
            b'{"version": "0.18\\u00000.0"}',
            b'{"version": "0.180.0-beta.1\\u001b[31m"}',
        ]
        grok_bad = [
            b"",
            b"latest",
            b"0.180",
            b"0.180.0+build.1",
            b"1. 0. 122",
            b"1.0.\n122",
            b"1.0.0-beta.1\n1.0.0",
            b"1.0.122\x00",
            b"1.0.122\x1b[31m",
            b"1.0.122\x07",
            b"1.0.122-beta.1\x1b[31m",
        ]
        for idx, codex_body in enumerate(codex_bad):
            grok_body = grok_bad[idx] if idx < len(grok_bad) else b"1.0.122"
            grok_is_bad = idx < len(grok_bad)
            with self.subTest(idx=idx, codex=codex_body, grok=grok_body):
                self.set_routes(("ok", 200, codex_body), ("ok", 200, grok_body))
                for flags, expected_rc, level in (((), 1, "::error"), (("--at-publish",), 0, "::warning")):
                    res = self.run_http(*flags)
                    self.assertEqual(expected_rc, res.returncode, res.stdout + res.stderr)
                    self.assertNotIn("\x1b", res.stdout)
                    self.assertNotIn("\x07", res.stdout)
                    self.assertNotIn("\r", res.stdout)
                    codex_line = _provider_line(res.stdout, "Codex", "codex_client_version")
                    self.assertTrue(codex_line.startswith(f"{level}::Could not read the current Codex release"), codex_line)
                    grok_line = _provider_line(res.stdout, "Grok", "grok_client_version")
                    if grok_is_bad:
                        self.assertTrue(grok_line.startswith(f"{level}::Could not read the current Grok release"), grok_line)
                        self.assertNotIn("is current.", grok_line)
                        self.assertNotIn("pre-release", grok_line)
                    else:
                        self.assertEqual("Grok client version 1.0.122 is current.", grok_line)


class CheckProviderVersionsFuzzTests(_ScriptTestCase):
    def setUp(self) -> None:
        super().setUp()
        self.script_bytes = SCRIPT_PATH.read_bytes()

    def _random_semver(self, rng: random.Random) -> str:
        kind = rng.choice(["small", "small", "huge", "zero", "padded"])
        if kind == "small":
            return f"{rng.randint(0, 5)}.{rng.randint(0, 200)}.{rng.randint(0, 200)}"
        if kind == "huge":
            base = rng.choice(["99999999999999999998", "99999999999999999999", "100000000000000000000"])
            return f"{base}.{rng.randint(0, 9)}.{rng.randint(0, 9)}"
        if kind == "zero":
            return "0.0.0"
        parts = [str(rng.randint(0, 180)) for _ in range(3)]
        pad_idx = rng.randrange(3)
        parts[pad_idx] = "0" * rng.randint(1, 3) + parts[pad_idx]
        return ".".join(parts)

    def _random_payload(self, rng: random.Random, pin: str, is_codex: bool) -> str:
        kind = rng.choice(
            [
                "equal",
                "behind",
                "ahead",
                "leading_zero",
                "prerelease",
                "long_prerelease",
                "long_numeric",
                "broken",
                "control",
                "fail",
            ]
        )
        valid_pin = bool(VERSION_RE.fullmatch(pin))
        parts = [int(p) for p in pin.split(".")] if valid_pin else [0, 180, 0]
        if kind == "equal" and valid_pin:
            value = pin
        elif kind == "behind":
            parts[rng.randrange(3)] += rng.choice([1, 2, 10])
            value = ".".join(str(p) for p in parts)
        elif kind == "ahead":
            idx = rng.randrange(3)
            parts[idx] = max(0, parts[idx] - rng.choice([1, 2, 10]))
            value = ".".join(str(p) for p in parts)
        elif kind == "leading_zero":
            idx = rng.randrange(3)
            str_parts = [str(p) for p in parts]
            str_parts[idx] = "0" + str_parts[idx]
            value = ".".join(str_parts)
        elif kind == "prerelease":
            tag = rng.choice(["beta.1", "rc.1", "alpha.0", "next-2.3"])
            value = f"{parts[0]}.{parts[1]}.{parts[2]}-{tag}"
        elif kind == "long_prerelease":
            value = f"{parts[0]}.{parts[1]}.{parts[2]}-" + "x" * 60
        elif kind == "long_numeric":
            value = rng.choice(["9" * 45 + ".0.0", "0" * 45 + f"{parts[0]}.{parts[1]}.{parts[2]}"])
        elif kind == "control":
            ctrl = rng.choice(["\x1b[31m", "\x07", "\r", "\x1b]8;;https://example.com\x07", "\x08", "\x00"])
            value = f"{parts[0]}.{parts[1]}.{parts[2]}{ctrl}tail"
        elif kind == "fail":
            return "fail"
        else:
            if is_codex and rng.random() < 0.5:
                return rng.choice(["{bad", "{}", '{"version": null}', '{"version": 123}', '{"version": true}', "[]", ""])
            value = rng.choice(
                [
                    "",
                    "latest",
                    "0.180",
                    "0.180.0+build.1",
                    "0.180.0-",
                    "0.180.0\n0.180.0",
                    "0.180.0\n",
                    "1. 0. 122",
                    "1.0.\n122",
                ]
            )
        if is_codex:
            return json.dumps({"version": value})
        return value + rng.choice(["", "\n", " \r\n"])

    def _run_case(
        self, idx: int, codex_pin: str, grok_pin: str, codex_raw: str, grok_raw: str
    ) -> tuple[int, list[tuple[tuple[str, ...], subprocess.CompletedProcess[str]]]]:
        case_dir = self.root / f"c{idx}"
        (case_dir / "scripts").mkdir(parents=True)
        (case_dir / "src/core/gateway").mkdir(parents=True)
        script = case_dir / "scripts" / SCRIPT_PATH.name
        script.write_bytes(self.script_bytes)
        self.write_pins(codex_pin, grok_pin, case_dir)
        env = dict(
            os.environ,
            PATH=f"{self.bin}:{os.environ['PATH']}",
            FAKE_CURL_ANSWERS=json.dumps({CODEX_URL: codex_raw, GROK_URL: grok_raw}),
            FAKE_CURL_REQUIRED=json.dumps(REQUIRED_CURL_ARGS),
        )
        outputs: list[tuple[tuple[str, ...], subprocess.CompletedProcess[str]]] = []
        for flags in ((), ("--at-publish",)):
            outputs.append(
                (flags, subprocess.run(["bash", str(script), *flags], env=env, capture_output=True, text=True, timeout=30))
            )
        return (idx, outputs)

    def test_fixed_seed_oracle(self) -> None:
        rng = random.Random(20261230)
        cases: list[tuple[int, str, str, str, str]] = []
        for idx in range(50):
            codex_pin = rng.choice(["latest", "0.180", "0.180.0-rc.1"]) if rng.random() < 0.08 else self._random_semver(rng)
            grok_pin = rng.choice(["latest", "1.0", ""]) if rng.random() < 0.08 else self._random_semver(rng)
            cases.append((idx, codex_pin, grok_pin, self._random_payload(rng, codex_pin, True), self._random_payload(rng, grok_pin, False)))

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 1)) as pool:
            results = dict(pool.map(lambda c: self._run_case(*c), cases))

        for idx, codex_pin, grok_pin, codex_raw, grok_raw in cases:
            codex_ext = _extract_codex(codex_raw)
            grok_ext = _extract_grok(grok_raw)
            codex_status, codex_msg = _expected_outcome(codex_pin, codex_ext)
            grok_status, grok_msg = _expected_outcome(grok_pin, grok_ext)
            pins_valid = codex_status != "bad_pin" and grok_status != "bad_pin"
            both_equal = codex_status == "current" and grok_status == "current"
            for flags, res in results[idx]:
                with self.subTest(idx=idx, flags=flags, pins=(codex_pin, grok_pin), raw=(codex_raw, grok_raw)):
                    expected_rc = (0 if both_equal else 1) if not flags else (0 if pins_valid else 1)
                    self.assertEqual(expected_rc, res.returncode, res.stdout + res.stderr)
                    self.assertNotIn("\x1b", res.stdout)
                    self.assertNotIn("\x07", res.stdout)
                    self.assertNotIn("\r", res.stdout)
                    for label, constant, extracted, status, msg in (
                        ("Codex", "codex_client_version", codex_ext, codex_status, codex_msg),
                        ("Grok", "grok_client_version", grok_ext, grok_status, grok_msg),
                    ):
                        line = _provider_line(res.stdout, label, constant)
                        self.assertIn(msg, line)
                        if status == "mismatch":
                            self.assertNotIn("pre-release", line)
                        if status == "prerelease":
                            shown = line.split("release '", 1)[1].split("', which is a pre-release.", 1)[0]
                            self.assertLessEqual(len(shown.encode("utf-8")), 40)
                            self.assertEqual(_shown(extracted), shown)
                        elif status == "bad_latest":
                            shown = line.split("got '", 1)[1].rsplit("'", 1)[0]
                            self.assertLessEqual(len(shown.encode("utf-8")), 40)
                            self.assertEqual(_shown(extracted), shown)
                        elif status in ("behind", "ahead", "mismatch"):
                            self.assertIn(f"the current release {_shown(extracted)}", line)
                            if len(extracted) > 40:
                                self.assertNotIn(extracted, line)
                                self.assertNotIn(f"Set {constant} to", line)
                            else:
                                self.assertIn(f'Set {constant} to "{extracted}"', line)


if __name__ == "__main__":
    unittest.main()
