from __future__ import annotations

import io
import json
import os
import pathlib
import re
import subprocess
import tarfile
import tempfile
import textwrap
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "publish-libfx.yml"
WAIT_STEP = "Wait for npm to show every published package"
VERIFY_STEP = "Download and compare the immutable registry versions"
VERSION = "1.2.3"
# The wait step must ask npm past its cache, give up on one stalled request
# within its deadline, and ask the public registry. The fake npm refuses a
# call that lacks any of these.
REQUIRED_NPM_FLAGS = (
    "--prefer-online",
    "--fetch-timeout=30000",
    "--fetch-retries=0",
    "--registry=https://registry.npmjs.org/",
)
PACKAGES = (
    "libfx",
    "@libfx/libfx-darwin-arm64",
    "@libfx/libfx-darwin-x64",
    "@libfx/libfx-linux-arm64-gnu",
    "@libfx/libfx-linux-x64-gnu",
)

# The fake npm reads one JSON plan: for each package, how many `npm view`
# calls answer "not found" before the version shows, or an error code that
# npm returns every time. With "pretty", it prints its JSON on several
# lines, as the real npm does.
FAKE_NPM = r'''#!/usr/bin/env python3
import json
import os
import pathlib
import sys

args = sys.argv[1:]


def refuse(message: str) -> None:
    # The step sends npm's stderr to a shared file, so the refusal is also kept
    # in this test's own folder for the test to read.
    with open(os.environ["FAKE_NPM_REFUSALS"], "a", encoding="utf-8") as refusals:
        refusals.write(message + "\n")
    raise SystemExit(message)


# npm reads no options after "--", keeps the last value of a repeated option,
# takes any number of leading dashes, any number of "no-" prefixes, and any
# unique start of a name, and lets offline and cache settings win over
# --prefer-online. So before "--", every option npm could read as one of
# these settings must be exactly a required flag, once.
options = args[:args.index("--")] if "--" in args else args
if args[0] != "view":
    raise SystemExit(f"unexpected npm arguments: {args}")
if "--json" not in options:
    refuse(f"npm view lacks --json: {args}")
required = json.loads(os.environ["FAKE_NPM_REQUIRED_FLAGS"])
guarded = [flag[2:].split("=", 1)[0] for flag in required] + ["offline", "prefer-offline", "cache-min", "userconfig"]
for index, arg in enumerate(options):
    if not arg.startswith("-"):
        continue
    name = arg.lstrip("-").split("=", 1)[0]
    while name.startswith("no-"):
        name = name[3:]
    if not name or not any(setting.startswith(name) for setting in guarded):
        continue
    value_follows = index + 1 < len(options) and options[index + 1] in ("true", "false")
    if arg not in required or value_follows:
        refuse(f"npm view overrides the wait with {arg}: {args}")
for flag in required:
    uses = options.count(flag)
    if uses == 0:
        refuse(f"npm view lacks {flag}: {args}")
    if uses > 1:
        refuse(f"npm view repeats {flag}: {args}")
name, version = args[1].rsplit("@", 1)
plan = json.loads(pathlib.Path(os.environ["FAKE_NPM_PLAN"]).read_text())
calls_path = pathlib.Path(os.environ["FAKE_NPM_CALLS"])
calls = json.loads(calls_path.read_text()) if calls_path.exists() else {}
calls[name] = calls.get(name, 0) + 1
calls_path.write_text(json.dumps(calls))
entry = plan.get(name, {"hidden_calls": 0})
code = entry.get("error")
if code is None and calls[name] <= entry["hidden_calls"]:
    code = entry.get("hidden_code", "E404")
indent = 2 if entry.get("pretty") else None
if code is not None:
    print(json.dumps({"error": {"code": code, "summary": f"{code} for {name}@{version}"}}, indent=indent))
    print(f"npm error code {code}", file=sys.stderr)
    raise SystemExit(1)
print(json.dumps(version))
'''

FAKE_SLEEP = r'''#!/usr/bin/env python3
import os
import pathlib

path = pathlib.Path(os.environ["FAKE_SLEEP_CALLS"])
count = int(path.read_text()) if path.exists() else 0
path.write_text(str(count + 1))
'''


def verify_job() -> str:
    workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
    job = workflow.split("\n  verify-published:\n", 1)
    if len(job) != 2:
        raise AssertionError("publish-libfx.yml has no verify-published job")
    return job[1]


def step_script(job: str, step: str) -> str:
    match = re.search(
        rf"\n      - name: {re.escape(step)}\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
        job,
    )
    if match is None:
        raise AssertionError(f"verify-published has no '{step}' step")
    return textwrap.dedent(match.group(1))


def wait_step_sets_npm_config(job: str) -> bool:
    """The whole wait step, up to the next step: env: can follow run: |, and run: | can export it."""
    start = job.index(f"- name: {WAIT_STEP}\n")
    end = job.find("\n      - name: ", start + 1)
    step = job[start:] if end == -1 else job[start:end]
    return "npm_config_" in step.lower()


def add_package(path: pathlib.Path, name: str) -> None:
    manifest = json.dumps({"name": name, "version": VERSION}).encode()
    with tarfile.open(path, "w:gz") as archive:
        info = tarfile.TarInfo("package/package.json")
        info.size = len(manifest)
        archive.addfile(info, io.BytesIO(manifest))


class PublishQueueTests(unittest.TestCase):
    def test_every_waiting_publish_keeps_its_place(self) -> None:
        # CI runs on main can end out of order, so with one waiting run a
        # newer commit's dev publish could be replaced by an older one's, and
        # the forward-only check would then hold the dev tag until the next
        # run.
        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        block = re.search(r"^concurrency:\n((?:  .*\n)+)", workflow, re.MULTILINE)
        self.assertIsNotNone(block)
        self.assertIn("cancel-in-progress: false", block.group(1))
        self.assertRegex(block.group(1), r"(?m)^  queue: max$")


class WaitForPublishedPackagesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.job = verify_job()
        self.script = step_script(self.job, WAIT_STEP)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        tools = self.root / "tools"
        tools.mkdir()
        for name, body in (("npm", FAKE_NPM), ("sleep", FAKE_SLEEP)):
            (tools / name).write_text(body, encoding="utf-8")
            (tools / name).chmod(0o755)
        self.work = self.root / "work"
        (self.work / "libfx-native").mkdir(parents=True)
        add_package(self.work / "libfx-package.tgz", PACKAGES[0])
        for name in PACKAGES[1:]:
            add_package(self.work / "libfx-native" / f"{name[len('@libfx/'):]}.tgz", name)
        self.env = {
            **os.environ,
            "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
            "LIBFX_VERSION": VERSION,
            "FAKE_NPM_PLAN": str(self.root / "plan.json"),
            "FAKE_NPM_CALLS": str(self.root / "calls.json"),
            "FAKE_SLEEP_CALLS": str(self.root / "sleeps"),
            "FAKE_NPM_REQUIRED_FLAGS": json.dumps(REQUIRED_NPM_FLAGS),
            "FAKE_NPM_REFUSALS": str(self.root / "refusals"),
        }

    def run_wait(
        self, plan: dict, deadline_seconds: int | None = None, script: str | None = None,
    ) -> subprocess.CompletedProcess[str]:
        (self.root / "plan.json").write_text(json.dumps(plan), encoding="utf-8")
        (self.root / "refusals").unlink(missing_ok=True)
        script = self.script if script is None else script
        if deadline_seconds is not None:
            script, count = re.subn(r"\bdeadline_seconds=\d+\n", f"deadline_seconds={deadline_seconds}\n", script)
            self.assertEqual(count, 1, "the wait must name its deadline once")
        return subprocess.run(
            ["bash", "-c", script],
            cwd=self.work,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def sleeps(self) -> int:
        path = self.root / "sleeps"
        return int(path.read_text()) if path.exists() else 0

    def refusals(self) -> str:
        path = self.root / "refusals"
        return path.read_text() if path.exists() else ""

    def calls(self) -> dict[str, int]:
        return json.loads((self.root / "calls.json").read_text())

    def test_the_wait_runs_before_the_registry_comparison(self) -> None:
        self.assertLess(self.job.index(f"- name: {WAIT_STEP}\n"), self.job.index(f"- name: {VERIFY_STEP}\n"))
        self.assertRegex(self.script, r"\bdeadline_seconds=600\n")

    def test_passes_at_once_when_npm_shows_every_package(self) -> None:
        result = self.run_wait({})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.sleeps(), 0)
        self.assertEqual(self.calls(), {name: 1 for name in PACKAGES})

    def test_waits_until_a_slow_package_and_libfx_show(self) -> None:
        result = self.run_wait({
            "libfx": {"hidden_calls": 2, "hidden_code": "ETARGET"},
            "@libfx/libfx-linux-arm64-gnu": {"hidden_calls": 4},
        })
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.sleeps(), 4)
        self.assertEqual(self.calls()["@libfx/libfx-linux-arm64-gnu"], 5)
        self.assertIn("npm does not show libfx@1.2.3 @libfx/libfx-linux-arm64-gnu@1.2.3 yet", result.stdout)
        self.assertIn("npm shows libfx @libfx/", result.stdout)

    def test_fails_at_the_deadline_naming_each_missing_package(self) -> None:
        result = self.run_wait({
            "@libfx/libfx-darwin-x64": {"hidden_calls": 10**9},
            "@libfx/libfx-linux-x64-gnu": {"hidden_calls": 10**9, "hidden_code": "ETARGET"},
        }, deadline_seconds=0)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.sleeps(), 0)
        self.assertEqual(self.calls(), {name: 1 for name in PACKAGES})
        self.assertIn(
            "::error::npm still does not show @libfx/libfx-darwin-x64@1.2.3 @libfx/libfx-linux-x64-gnu@1.2.3 after 0 seconds",
            result.stdout,
        )

    def test_fails_at_once_on_any_other_npm_error(self) -> None:
        result = self.run_wait({"@libfx/libfx-darwin-arm64": {"error": "E401"}})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.sleeps(), 0)
        self.assertIn("::error::npm view @libfx/libfx-darwin-arm64@1.2.3 failed with exit 1 and code 'E401'", result.stdout)
        self.assertIn("npm error code E401", result.stderr)

    def test_the_wait_fails_when_it_drops_any_required_npm_flag(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            with self.subTest(flag=flag):
                script, count = re.subn(rf" {re.escape(flag)}(?= )", "", self.script)
                self.assertEqual(count, 1, f"the wait must pass {flag} to npm view once")
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view lacks {flag}", self.refusals())

    def test_the_wait_fails_when_a_required_npm_flag_comes_after_the_end_of_options(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            with self.subTest(flag=flag):
                script, count = re.subn(rf" {re.escape(flag)}(?= )", "", self.script)
                self.assertEqual(count, 1)
                script = script.replace(" 2>/tmp/npm-view.err", f" -- {flag} 2>/tmp/npm-view.err", 1)
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view lacks {flag}", self.refusals())

    def test_the_wait_fails_when_a_later_flag_overrides_a_required_value(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            name = flag.split("=", 1)[0]
            override = f"--no-{name[2:]}" if name == flag else f"{name}=other"
            with self.subTest(flag=flag):
                script = self.script.replace(" 2>/tmp/npm-view.err", f" {override} 2>/tmp/npm-view.err", 1)
                self.assertNotEqual(script, self.script)
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {override}", self.refusals())

    def test_the_wait_fails_when_another_option_changes_how_npm_asks(self) -> None:
        tail = " 2>/tmp/npm-view.err"
        edits = {
            "--prefer-offline": self.script.replace(tail, f" --prefer-offline{tail}", 1),
            "--offline": self.script.replace(tail, f" --offline{tail}", 1),
            "--cache-min=9999": self.script.replace(tail, f" --cache-min=9999{tail}", 1),
            "--userconfig=/tmp/npmrc": self.script.replace(tail, f" --userconfig=/tmp/npmrc{tail}", 1),
            "--no-prefer-on": self.script.replace(tail, f" --no-prefer-on{tail}", 1),
            "--reg=https://example.invalid/": self.script.replace(tail, f" --reg=https://example.invalid/{tail}", 1),
            "--fetch-time=1": self.script.replace(tail, f" --fetch-time=1{tail}", 1),
            "--prefer-online false": self.script.replace("--prefer-online ", "--prefer-online false ", 1),
        }
        for option, script in edits.items():
            with self.subTest(option=option):
                self.assertNotEqual(script, self.script)
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {option.split()[0]}", self.refusals())
                self.assertNotIn("npm shows", result.stdout)

    def test_the_wait_step_sets_no_npm_config_in_its_environment(self) -> None:
        self.assertFalse(wait_step_sets_npm_config(self.job))
        start = self.job.index(f"- name: {WAIT_STEP}\n")
        end = self.job.find("\n      - name: ", start + 1)
        end = len(self.job) if end == -1 else end + 1
        env_after_run = self.job[:end] + '        env:\n          NPM_CONFIG_PREFER_OFFLINE: "true"\n' + self.job[end:]
        self.assertTrue(wait_step_sets_npm_config(env_after_run), "an env: after run: | counts")
        marker = "set -euo pipefail\n"
        inside = self.job.index(marker, start) + len(marker)
        export_in_run = self.job[:inside] + "          export npm_config_prefer_offline=true\n" + self.job[inside:]
        self.assertTrue(wait_step_sets_npm_config(export_in_run), "an npm_config_ inside run: | counts")

    def test_the_wait_fails_when_json_comes_after_the_end_of_options(self) -> None:
        tail = " 2>/tmp/npm-view.err"
        script, count = re.subn(r"(?<= version) --json(?= )", "", self.script)
        self.assertEqual(count, 1)
        result = self.run_wait({}, script=script.replace(tail, f" -- --json{tail}", 1))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("npm view lacks --json", self.refusals())

    def test_the_wait_fails_on_any_dash_form_npm_reads(self) -> None:
        tail = " 2>/tmp/npm-view.err"
        for option in (
            "-offline", "-prefer-offline", "-registry=https://example.invalid/", "-fetch-timeout=1",
            "-fetch-retries=5", "-no-prefer-online", "---registry=https://example.invalid/",
            "--no-no-no-prefer-online", "--no-no-prefer-offline",
        ):
            with self.subTest(option=option):
                result = self.run_wait({}, script=self.script.replace(tail, f" {option}{tail}", 1))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {option}", self.refusals())

    def test_the_wait_fails_when_it_repeats_a_required_flag(self) -> None:
        tail = " 2>/tmp/npm-view.err"
        for flag in REQUIRED_NPM_FLAGS:
            with self.subTest(flag=flag):
                result = self.run_wait({}, script=self.script.replace(tail, f" {flag}{tail}", 1))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view repeats {flag}", self.refusals())

    def test_an_npm_error_on_several_lines_stays_on_one_annotation_line(self) -> None:
        result = self.run_wait({"@libfx/libfx-darwin-arm64": {"error": "E401", "pretty": True}})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        annotation = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
        self.assertEqual(len(annotation), 1, result.stdout)
        self.assertIn('"code":"E401"', annotation[0])
        self.assertIn('"summary":"E401 for @libfx/libfx-darwin-arm64@1.2.3"', annotation[0])
        self.assertFalse(annotation[0].endswith(" "), repr(annotation[0]))

    def test_fails_before_asking_npm_when_the_version_is_empty(self) -> None:
        self.env["LIBFX_VERSION"] = ""
        result = self.run_wait({})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertFalse((self.root / "calls.json").exists(), "npm must not be asked about an empty version")
        self.assertIn("::error::LIBFX_VERSION is empty", result.stdout)


if __name__ == "__main__":
    unittest.main()
