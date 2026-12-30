from __future__ import annotations

import hashlib
import io
import json
import os
import pathlib
import random
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest

from scripts.tests.git_env import run_git
from scripts.tests.workflow_text import first_code_line, has_line, header_line, read_workflow, step_end, step_index, top_level_block, workflow_job


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "publish-libfx.yml"
WAIT_STEP = "Wait for npm to show every published package"
VERIFY_STEP = "Download and compare the immutable registry versions"
WAIT_STEP_LINE = f"      - name: {WAIT_STEP}\n"
VERIFY_STEP_LINE = f"      - name: {VERIFY_STEP}\n"
VERSION = "1.2.3"
# The wait step must read npm's answer as JSON, ask npm past its cache, give
# up on one stalled request within its deadline, and ask the public registry.
# The fake npm refuses a call that lacks any of these.
REQUIRED_NPM_FLAGS = (
    "--json",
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
    # The refusal is kept in this test's own folder, so a test reads it the
    # same way however the step captures npm's stderr.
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


def verify_job(workflow: str | None = None) -> str:
    workflow = WORKFLOW_PATH.read_text(encoding="utf-8") if workflow is None else workflow
    return workflow_job(workflow, "verify-published")


def view_call(script: str) -> str:
    lines = [line for line in script.splitlines() if 'npm view "${name}@' in line]
    if len(lines) != 1:
        raise AssertionError(f"the wait step must call npm view once, found {len(lines)}")
    return lines[0]


def edit_view_call(script: str, edit) -> str:
    line = view_call(script)
    edited = edit(line)
    if edited == line:
        raise AssertionError("the edit did not change the npm view call")
    return script.replace(line, edited, 1)


def add_to_view_call(script: str, options: str) -> str:
    """Adds options at the end of the npm view call, before its stderr redirect."""
    return edit_view_call(script, lambda line: line.replace(" 2>", f" {options} 2>", 1))


def step_script(job: str, step: str) -> str:
    match = re.search(
        rf"\n      - name: {re.escape(step)}\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
        job,
    )
    if match is None:
        raise AssertionError(f"verify-published has no '{step}' step")
    return textwrap.dedent(match.group(1))


def wait_step_sets_npm_config(workflow: str) -> bool:
    """npm reads npm_config_ variables from the workflow's env:, the job's env:,
    and the whole wait step up to the next step (an env: can follow run: |, and
    run: | can export one)."""
    top = top_level_block(workflow, "env") if header_line("", "env").search(workflow) else ""
    job = verify_job(workflow)
    steps = header_line("    ", "steps").search(job)
    if steps is None:
        raise AssertionError("verify-published has no steps: line")
    header = job[: steps.start()]
    start = step_index(job, WAIT_STEP_LINE)
    step = job[start : step_end(job, start + len(WAIT_STEP_LINE))]
    parts = (top, header, step)
    return any("npm_config_" in part.lower() for part in parts)


def keeps_every_waiting_publish(workflow: str) -> bool:
    """Whether the workflow's top-level `concurrency:` block keeps every
    waiting run: `cancel-in-progress: false` and `queue: max`, each a whole
    line at two spaces, so a deeper copy does not count. The block is read
    with top_level_block, so a header with a comment after it is read as one."""
    block = top_level_block(workflow, "concurrency")
    return has_line(block, "cancel-in-progress: false", indent="  ") and has_line(block, "queue: max", indent="  ")


def add_package(
    path: pathlib.Path, name: str, *, version: str = VERSION, payload: bytes | None = None, optional_deps: dict[str, str] | None = None,
) -> bytes:
    data: dict[str, object] = {"name": name, "version": version, "publishConfig": {"access": "public", "registry": "https://registry.npmjs.org/"}}
    if optional_deps is not None:
        data["optionalDependencies"] = optional_deps
    entries = [("package/package.json", json.dumps(data).encode())]
    if payload is not None:
        entries.append(("package/payload.bin", payload))
    with tarfile.open(path, "w:gz") as archive:
        for arcname, content in entries:
            info = tarfile.TarInfo(arcname)
            info.size = len(content)
            archive.addfile(info, io.BytesIO(content))
    return path.read_bytes()


class PublishQueueTests(unittest.TestCase):
    def test_every_waiting_publish_keeps_its_place(self) -> None:
        # CI runs on main can end out of order, so with one waiting run a
        # newer commit's dev publish could be replaced by an older one's, and
        # the forward-only check would then hold the dev tag until the next
        # run.
        self.assertTrue(keeps_every_waiting_publish(WORKFLOW_PATH.read_text(encoding="utf-8")))

    def test_a_deeper_queue_line_does_not_count(self) -> None:
        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        deeper = workflow.replace("\n  queue: max", "\n    queue: max", 1)
        self.assertNotEqual(deeper, workflow)
        self.assertFalse(keeps_every_waiting_publish(deeper))

    def test_the_concurrency_reader_reads_only_the_whole_top_level_header(self) -> None:
        # A header with a comment after it is still the concurrency header,
        # so a workflow GitHub reads well passes. A `#` glued to the colon is
        # no such key, as YAML reads it.
        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertIn("\nconcurrency:\n", workflow)
        self.assertTrue(keeps_every_waiting_publish(workflow.replace("\nconcurrency:\n", "\nconcurrency: # one queue\n", 1)))
        with self.assertRaisesRegex(AssertionError, "no top-level 'concurrency'"):
            keeps_every_waiting_publish(workflow.replace("\nconcurrency:\n", "\nconcurrency:#one queue\n", 1))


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
        self.assertLess(step_index(self.job, WAIT_STEP_LINE), step_index(self.job, VERIFY_STEP_LINE))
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
                self.assertEqual(view_call(self.script).count(f" {flag} "), 1, f"the wait must pass {flag} to npm view once")
                script = edit_view_call(self.script, lambda line: line.replace(f" {flag} ", " ", 1))
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view lacks {flag}", self.refusals())

    def test_the_wait_fails_when_a_required_npm_flag_comes_after_the_end_of_options(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            with self.subTest(flag=flag):
                script = edit_view_call(self.script, lambda line: line.replace(f" {flag} ", " ", 1))
                script = add_to_view_call(script, f"-- {flag}")
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view lacks {flag}", self.refusals())

    def test_the_wait_fails_when_a_later_flag_overrides_a_required_value(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            name = flag.split("=", 1)[0]
            override = f"--no-{name[2:]}" if name == flag else f"{name}=other"
            with self.subTest(flag=flag):
                script = add_to_view_call(self.script, override)
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {override}", self.refusals())

    def test_the_wait_fails_when_another_option_changes_how_npm_asks(self) -> None:
        edits = {
            option: add_to_view_call(self.script, option)
            for option in (
                "--prefer-offline", "--offline", "--cache-min=9999", "--userconfig=/tmp/npmrc",
                "--no-prefer-on", "--reg=https://example.invalid/", "--fetch-time=1", "--json=false",
            )
        }
        for option in ("--prefer-online", "--json"):
            edits[f"{option} false"] = edit_view_call(self.script, lambda line: line.replace(f"{option} ", f"{option} false ", 1))
        for option, script in edits.items():
            with self.subTest(option=option):
                result = self.run_wait({}, script=script)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {option.split()[0]}", self.refusals())
                self.assertNotIn("npm shows", result.stdout)

    def test_the_wait_step_sets_no_npm_config_in_its_environment(self) -> None:
        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertFalse(wait_step_sets_npm_config(workflow))
        start = step_index(workflow, WAIT_STEP_LINE)
        end = step_end(workflow, start + len(WAIT_STEP_LINE))
        setting = 'NPM_CONFIG_PREFER_OFFLINE: "true"\n'
        run_start = workflow.index("set -euo pipefail\n", start) + len("set -euo pipefail\n")
        planted = {
            "an env: after run: |": workflow[:end] + "        env:\n          " + setting + workflow[end:],
            "an export inside run: |": workflow[:run_start] + "          export npm_config_prefer_offline=true\n" + workflow[run_start:],
            "the job's env:": workflow.replace("\n  verify-published:\n", "\n  verify-published:\n    env:\n      " + setting, 1),
            "the workflow's env:": workflow.replace("\njobs:\n", "\nenv:\n  " + setting + "\njobs:\n", 1),
            "the workflow's env: with a comment": workflow.replace(
                "\njobs:\n", "\nenv:  # shared\n  " + setting + "\njobs:\n", 1
            ),
        }
        for where, text in planted.items():
            with self.subTest(where=where):
                self.assertNotEqual(text, workflow)
                self.assertTrue(wait_step_sets_npm_config(text), f"{where} counts")
        later_steps = {
            "an unnamed step": "      - uses: actions/setup-node@v4\n",
            "a bare-dash step": "      -\n        uses: actions/setup-node@v4\n",
        }
        for kind, step in later_steps.items():
            with self.subTest(later_step=kind):
                planted_later = workflow[:end] + step + "        env:\n          " + setting + workflow[end:]
                self.assertFalse(wait_step_sets_npm_config(planted_later), f"{kind}'s env: does not count")
        # When the wait step is the last step of its job, what follows it is not part of it.
        after_the_job = {
            "a job header": "  later-job:\n    env:\n      " + setting,
            "a job header with a trailing space": "  later-job: \n    env:\n      " + setting,
            "a job header with a comment": "  later-job:  # note\n    env:\n      " + setting,
            "a top-level key": "concurrency:\n  group: npm_config_prefer_offline\n",
        }
        for kind, text in after_the_job.items():
            with self.subTest(after_the_job=kind):
                planted_after = workflow[:end] + text + workflow[end:]
                self.assertFalse(wait_step_sets_npm_config(planted_after), f"{kind} after the wait step does not count")

    def test_the_wait_step_keeps_npm_errors_in_its_own_temp_file(self) -> None:
        self.assertNotIn("/tmp/", self.script, "a fixed /tmp path is shared with every other run on the machine")
        own_tmp = self.root / "own-tmp"
        own_tmp.mkdir()
        self.env["TMPDIR"] = str(own_tmp)
        result = self.run_wait({"@libfx/libfx-darwin-arm64": {"error": "E401"}})
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("npm error code E401", result.stderr)
        self.assertEqual(list(own_tmp.iterdir()), [], "the step removes its temp file")

    def test_the_wait_fails_on_any_dash_form_npm_reads(self) -> None:
        for option in (
            "-offline", "-prefer-offline", "-registry=https://example.invalid/", "-fetch-timeout=1",
            "-fetch-retries=5", "-no-prefer-online", "---registry=https://example.invalid/",
            "--no-no-no-prefer-online", "--no-no-prefer-offline",
        ):
            with self.subTest(option=option):
                result = self.run_wait({}, script=add_to_view_call(self.script, option))
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"npm view overrides the wait with {option}", self.refusals())

    def test_the_wait_fails_when_it_repeats_a_required_flag(self) -> None:
        for flag in REQUIRED_NPM_FLAGS:
            with self.subTest(flag=flag):
                result = self.run_wait({}, script=add_to_view_call(self.script, flag))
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


def _find_bash4() -> str | None:
    for candidate in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"):
        if candidate and os.access(candidate, os.X_OK):
            probe = subprocess.run([candidate, "-c", 'printf "%s" "${BASH_VERSINFO[0]}"'], capture_output=True, text=True, timeout=10)
            if probe.returncode == 0 and probe.stdout.isdigit() and int(probe.stdout) >= 4:
                return candidate
    return None


def _populate_bundle(folder: pathlib.Path, version: str, payloads: dict[str, bytes], *, corrupt: bool = False) -> dict[str, str]:
    (folder / "libfx-native").mkdir(parents=True, exist_ok=True)
    deps, hashes, lines = {name: version for name in PACKAGES[1:]}, {}, []
    for idx, name in enumerate(PACKAGES):
        rel = "libfx-package.tgz" if idx == 0 else f"libfx-native/{name[len('@libfx/'):]}.tgz"
        digest = hashlib.sha256(add_package(folder / rel, name, version=version, payload=payloads[name], optional_deps=deps if idx == 0 else None)).hexdigest()
        hashes[name] = digest
        shown = (("0" if digest[0] != "0" else "1") + digest[1:]) if (corrupt and idx == 0) else digest
        lines.append(f"{shown}  {rel}\n")
    (folder / "libfx-packages.sha256").write_text("".join(lines), encoding="utf-8")
    return hashes


class PublishArtifactIsolationTests(unittest.TestCase):
    PUBLISH_STEP = "Publish the verified archive with npm trusted publishing"
    CONFIRM_STEP = "Confirm dev publish moves the dev tag forward"

    def setUp(self) -> None:
        self.job = read_workflow(textwrap.dedent(workflow_job(WORKFLOW_PATH.read_text(encoding="utf-8"), "publish")))
        steps = self.job["steps"]
        self.download = next(s for s in steps if str(s.get("uses", "")).startswith("actions/download-artifact@") and (s.get("with") or {}).get("name") == "libfx-package")
        self.checksum = next(s for s in steps if "sha256sum" in str(s.get("run", "")) and "libfx-packages.sha256" in str(s.get("run", "")))
        self.confirm = next(s for s in steps if s.get("name") == self.CONFIRM_STEP)
        self.publish = next(s for s in steps if s.get("name") == self.PUBLISH_STEP)

    def _run(self, script: str, cwd: pathlib.Path, env: dict[str, str], shell: str = "bash") -> subprocess.CompletedProcess[str]:
        return subprocess.run([shell, "-c", script], cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)

    def _write_tools(self, tools: pathlib.Path, *, include_npm: bool = False) -> None:
        tools.mkdir(parents=True, exist_ok=True)
        shims: list[tuple[str, str]] = []
        if shutil.which("sha256sum") is None:
            shims.append(("sha256sum", "#!/usr/bin/env python3\nimport hashlib, pathlib, sys\nassert sys.argv[1] == '--check', sys.argv\n"
                          "ok = all((p := pathlib.Path(n.lstrip('*'))).is_file() and hashlib.sha256(p.read_bytes()).hexdigest() == d "
                          "for d, n in (l.split(None, 1) for l in pathlib.Path(sys.argv[2]).read_text().splitlines()))\nraise SystemExit(0 if ok else 1)\n"))
        if include_npm:
            shims.append(("npm", "#!/usr/bin/env python3\nimport hashlib, json, os, pathlib, sys, tarfile\na = sys.argv[1:]\n"
                          "if a and a[0] == 'view': raise SystemExit(1)\nassert a and a[0] == 'publish', a\n"
                          "p = pathlib.Path(next(x for x in a[1:] if not x.startswith('-')))\n"
                          "with tarfile.open(p, 'r:gz') as tf: name = json.loads(tf.extractfile('package/package.json').read())['name']\n"
                          "with pathlib.Path(os.environ['PUBLISH_LOG']).open('a', encoding='utf-8') as out:\n"
                          "    out.write(json.dumps({'name': name, 'resolved': str(p.resolve()), 'sha256': hashlib.sha256(p.read_bytes()).hexdigest()}) + '\\n')\n"))
        for name, body in shims:
            (tools / name).write_text(body, encoding="utf-8")
            (tools / name).chmod(0o755)

    def _trials(self, base: pathlib.Path):
        rng = random.Random(20261227)
        for trial in range(5):
            tag = f"{trial}-{rng.randrange(1000, 9999)}"
            rt_name = rng.choice((f"runner temp {tag}", f"rt  two spaces {tag}", f"pkg-{tag} dir"))
            version = f"{rng.randint(1, 9)}.{rng.randint(0, 20)}.{rng.randint(0, 20)}"
            real, decoy = {}, {}
            for name in PACKAGES:
                r, d = rng.randbytes(rng.randint(24, 96)), rng.randbytes(rng.randint(24, 96))
                real[name], decoy[name] = r, (d + b"x" if d == r else d)
            yield trial, rt_name, version, real, decoy, base / f"checkout {tag}", base / rt_name

    def test_publish_wiring_uses_runner_temp_artifacts(self) -> None:
        self.assertIsNone(((self.job.get("defaults") or {}).get("run") or {}).get("working-directory"))
        for step in (self.checksum, self.confirm, self.publish):
            self.assertIsNone(step.get("working-directory"))
        self.assertNotIn("RUNNER_TEMP/artifacts", self.confirm["run"])
        steps = self.job["steps"]
        self.assertLess(steps.index(self.download), steps.index(self.checksum))
        self.assertLess(steps.index(self.checksum), steps.index(self.publish))
        with self.subTest("download path"):
            self.assertEqual((self.download.get("with") or {}).get("path"), "${{ runner.temp }}/artifacts")
        with self.subTest("publish cd"):
            self.assertTrue(has_line(self.publish["run"], 'cd "$RUNNER_TEMP/artifacts"'))

    def test_checksum_reads_only_runner_temp_artifacts(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            base = pathlib.Path(temp)
            tools = base / "tools"
            self._write_tools(tools)
            for trial, rt_name, version, real, decoy, checkout, runner_temp in self._trials(base):
                artifacts = runner_temp / "artifacts"
                env = {**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "RUNNER_TEMP": str(runner_temp)}
                with self.subTest(trial=trial, runner_temp=rt_name):
                    _populate_bundle(artifacts, version, real)
                    _populate_bundle(checkout, version, decoy, corrupt=True)
                    ok = self._run(self.checksum["run"], checkout, env)
                    self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
                    _populate_bundle(checkout, version, decoy)
                    _populate_bundle(artifacts, version, real, corrupt=True)
                    self.assertNotEqual(self._run(self.checksum["run"], checkout, env).returncode, 0)
                    shutil.rmtree(artifacts)
                    self.assertNotEqual(self._run(self.checksum["run"], checkout, env).returncode, 0)

    def test_publish_reads_only_runner_temp_artifacts(self) -> None:
        bash4 = _find_bash4()
        if bash4 is None or shutil.which("jq") is None:
            if sys.platform.startswith("linux") or os.environ.get("CI"):
                self.fail("bash 4+ and jq are required on Linux/CI to run the publish step")
            self.skipTest("bash 4+ and jq are required locally; publish step uses associative arrays")
        with tempfile.TemporaryDirectory() as temp:
            base = pathlib.Path(temp)
            tools = base / "tools"
            self._write_tools(tools, include_npm=True)
            for trial, rt_name, version, real, decoy, checkout, runner_temp in self._trials(base):
                artifacts, log = runner_temp / "artifacts", base / f"pub-{trial}.jsonl"
                real_hashes = _populate_bundle(artifacts, version, real)
                decoy_hashes = _populate_bundle(checkout, version, decoy)
                env = {**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "RUNNER_TEMP": str(runner_temp),
                       "LIBFX_VERSION": version, "NPM_TAG": "latest", "CHANNEL": "stable", "PUBLISH_LOG": str(log)}
                with self.subTest(trial=trial, runner_temp=rt_name):
                    res = self._run(self.publish["run"], checkout, env, shell=bash4)
                    self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                    rows = list(map(json.loads, log.read_text(encoding="utf-8").splitlines()))
                    self.assertEqual((len(rows), rows[-1]["name"]), (len(PACKAGES), "libfx"))
                    self.assertEqual({r["name"]: r["sha256"] for r in rows}, real_hashes)
                    self.assertNotEqual(real_hashes, decoy_hashes)
                    self.assertTrue(all(pathlib.Path(r["resolved"]).is_relative_to(artifacts.resolve()) for r in rows))
                if trial == 0:
                    (artifacts / "libfx-native" / "libfx-linux-x64-gnu.tgz").unlink()
                    log.unlink()
                    self.assertNotEqual(self._run(self.publish["run"], checkout, env, shell=bash4).returncode, 0)
                    if log.exists():
                        seen = list(map(json.loads, log.read_text(encoding="utf-8").splitlines()))
                        self.assertTrue(all(pathlib.Path(r["resolved"]).is_relative_to(artifacts.resolve()) for r in seen))
                        self.assertTrue({"@libfx/libfx-linux-x64-gnu", "libfx"}.isdisjoint(r["name"] for r in seen))
                    _populate_bundle(artifacts, version, real)
                    (artifacts / "libfx-package.tgz").unlink()
                    log.unlink(missing_ok=True)
                    self.assertNotEqual(self._run(self.publish["run"], checkout, env, shell=bash4).returncode, 0)
                    self.assertFalse(log.exists())


if __name__ == "__main__":
    unittest.main()


RESOLVE_STEP = "      - name: Resolve channel and version\n"


def checkout_reads_requested_tag(job: str) -> bool:
    """Whether a line before the step that resolves the channel, and so in
    the checkout, names `inputs.tag`. The step is read from its whole name
    line, and a comment that names the input is not the checkout's ref."""
    return first_code_line(job, "inputs.tag", 0, step_index(job, RESOLVE_STEP)) != -1


class StableTagDispatchTests(unittest.TestCase):
    """A stable publish can run by hand from a release tag that is no longer
    main's newest commit, as when main moves on before libfx is published."""

    source_file = ("src", "version.zig")

    def setUp(self) -> None:
        self.job = workflow_job(WORKFLOW_PATH.read_text(encoding="utf-8"), "metadata")
        self.script = step_script(self.job, "Resolve channel and version")
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = pathlib.Path(temp.name)
        git = lambda *args: run_git(self.repo, *args)
        git("init", "-q")
        (self.repo / "src").mkdir()
        self.repo.joinpath(*self.source_file).write_text(f'pub const version = "{VERSION}";\n')
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "release")
        git("add", ".")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "version")
        git("branch", "-M", "main")
        git("tag", f"v{VERSION}")
        # `git fetch origin refs/tags/...` must succeed against the repo itself.
        git("remote", "add", "origin", str(self.repo))

    def run_script(self, channel: str, tag: str) -> subprocess.CompletedProcess[str]:
        output = self.repo / "out"
        env = {
            **os.environ,
            "EVENT_NAME": "workflow_dispatch",
            "REQUESTED_CHANNEL": channel,
            "REQUESTED_TAG": tag,
            "GITHUB_OUTPUT": str(output),
            "GITHUB_RUN_NUMBER": "7",
        }
        return subprocess.run(["bash", "-c", self.script], cwd=self.repo, env=env, capture_output=True, text=True)

    def test_the_checkout_uses_the_requested_tag(self) -> None:
        self.assertTrue(checkout_reads_requested_tag(self.job))

    def test_a_comment_that_names_the_tag_is_not_the_checkout_ref(self) -> None:
        # A comment before the step that still names the input does not
        # stand in for a checkout ref that lost it.
        resolve = step_index(self.job, RESOLVE_STEP)
        before, after = self.job[:resolve], self.job[resolve:]
        broken = before.replace("inputs.tag", "github.ref") + "      # The checkout reads inputs.tag.\n" + after
        self.assertNotIn("inputs.tag", before.replace("inputs.tag", "github.ref"))
        self.assertFalse(checkout_reads_requested_tag(broken))

    def test_a_stable_publish_from_its_own_tag_passes(self) -> None:
        result = self.run_script("stable", f"v{VERSION}")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"version={VERSION}", (self.repo / "out").read_text())

    def test_a_tag_on_the_dev_channel_is_refused(self) -> None:
        result = self.run_script("dev", f"v{VERSION}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("only for the stable channel", result.stdout + result.stderr)

    def test_a_tag_that_is_not_the_checked_out_version_is_refused(self) -> None:
        result = self.run_script("stable", "v9.9.9")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match", result.stdout + result.stderr)


class StableTagBeforeVersionFileTests(StableTagDispatchTests):
    """A tag made before src/version.zig existed, such as v0.0.19, keeps the
    version in src/main.zig, and a manual stable publish from it still runs."""

    source_file = ("src", "main.zig")


_REGISTRY = "https://registry.npmjs.org/"
_PUBLISH_CONFIG = {"access": "public", "registry": _REGISTRY}
_PROXY_VARS = (
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "all_proxy",
    "no_proxy",
    "NODE_TLS_REJECT_UNAUTHORIZED",
    "NODE_EXTRA_CA_CERTS",
)
_PUBLISH_FLAGS = (
    f"--registry={_REGISTRY}",
    "--strict-ssl=true",
    "--proxy=null",
    "--https-proxy=null",
    "--scope=",
    f"--@libfx:registry={_REGISTRY}",
)
_NATIVE_PACKAGES = PACKAGES[1:]


def _write_archive(path: pathlib.Path, entries: list[tuple[str, bytes]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tarfile.open(path, "w:gz") as archive:
        for arcname, content in entries:
            info = tarfile.TarInfo(arcname)
            info.size = len(content)
            archive.addfile(info, io.BytesIO(content))


def _valid_manifest(name: str, version: str = VERSION) -> dict[str, object]:
    data: dict[str, object] = {"name": name, "version": version, "publishConfig": dict(_PUBLISH_CONFIG)}
    if name == "libfx":
        data["scripts"] = {"test:node-wasm": "node tests/test-node-wasm.mjs"}
        data["optionalDependencies"] = {pkg: version for pkg in _NATIVE_PACKAGES}
    return data


def _write_valid_bundle(artifacts: pathlib.Path, version: str = VERSION) -> None:
    if artifacts.exists():
        shutil.rmtree(artifacts)
    (artifacts / "libfx-native").mkdir(parents=True)
    for name in PACKAGES:
        rel = "libfx-package.tgz" if name == "libfx" else f"libfx-native/{name[len('@libfx/'):]}.tgz"
        _write_archive(artifacts / rel, [("package/package.json", json.dumps(_valid_manifest(name, version)).encode())])


class PublishTagAncestryTests(unittest.TestCase):
    def _init_repo(self) -> tuple[pathlib.Path, object]:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        repo = pathlib.Path(temp.name)
        git = lambda *args: run_git(repo, *args)
        git("init", "-q")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "base")
        git("branch", "-M", "main")
        (repo / "src").mkdir()
        git("remote", "add", "origin", str(repo))
        return repo, git

    def _run_resolve(self, repo: pathlib.Path, tag: str) -> subprocess.CompletedProcess[str]:
        from scripts.clean_git import clean_git_environment

        job = workflow_job(WORKFLOW_PATH.read_text(encoding="utf-8"), "metadata")
        script = step_script(job, "Resolve channel and version")
        env = clean_git_environment(
            EVENT_NAME="workflow_dispatch",
            REQUESTED_CHANNEL="stable",
            REQUESTED_TAG=tag,
            GITHUB_OUTPUT=str(repo / "out"),
            GITHUB_RUN_NUMBER="7",
        )
        return subprocess.run(["bash", "-c", script], cwd=repo, env=env, capture_output=True, text=True, timeout=60)

    def test_tag_off_main_is_refused(self) -> None:
        repo, git = self._init_repo()
        git("checkout", "-q", "-b", "side")
        (repo / "src" / "version.zig").write_text(f'pub const version = "{VERSION}";\n')
        git("add", ".")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "side release")
        git("tag", f"v{VERSION}")
        git("checkout", "-q", "main")
        (repo / "src").mkdir(exist_ok=True)
        (repo / "src" / "version.zig").write_text('pub const version = "9.9.9";\n')
        git("add", ".")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "main")
        git("checkout", "-q", f"refs/tags/v{VERSION}")
        result = self._run_resolve(repo, f"v{VERSION}")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("origin/main", result.stdout + result.stderr)

    def test_tag_on_older_main_commit_and_annotated_tag_pass(self) -> None:
        for annotated in (False, True):
            with self.subTest(annotated=annotated):
                repo, git = self._init_repo()
                (repo / "src" / "version.zig").write_text(f'pub const version = "{VERSION}";\n')
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "release")
                if annotated:
                    git("-c", "user.name=t", "-c", "user.email=t@t", "tag", "-a", f"v{VERSION}", "-m", "release")
                else:
                    git("tag", f"v{VERSION}")
                (repo / "src" / "version.zig").write_text('pub const version = "9.9.9";\n')
                git("add", ".")
                git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "later")
                git("checkout", "-q", f"refs/tags/v{VERSION}")
                result = self._run_resolve(repo, f"v{VERSION}")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"version={VERSION}", (repo / "out").read_text())

    def test_tag_fails_when_origin_main_is_missing(self) -> None:
        repo, git = self._init_repo()
        (repo / "src" / "version.zig").write_text(f'pub const version = "{VERSION}";\n')
        git("add", ".")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "release")
        git("tag", f"v{VERSION}")
        git("checkout", "-q", f"refs/tags/v{VERSION}")
        git("branch", "-D", "main")
        result = self._run_resolve(repo, f"v{VERSION}")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("origin/main", result.stdout + result.stderr)


class PublishInstallAndPackageManifestTests(unittest.TestCase):
    def test_every_npm_ci_call_uses_ignore_scripts(self) -> None:
        import shlex

        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        prefixes: set[str] = set()
        for raw in workflow.splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "npm ci" not in line:
                continue
            if line.startswith("run:"):
                line = line[len("run:") :].strip()
            for segment in re.split(r"&&|\|\||[;|]", line):
                tokens = shlex.split(segment, comments=True)
                for idx in range(len(tokens) - 1):
                    if tokens[idx] == "npm" and tokens[idx + 1] == "ci":
                        call = tokens[idx + 2 :]
                        self.assertIn("--ignore-scripts", call, f"missing --ignore-scripts: {segment.strip()}")
                        self.assertIn("--prefix", call, f"missing --prefix: {segment.strip()}")
                        prefixes.add(call[call.index("--prefix") + 1])
        self.assertEqual(prefixes, {"sdk/tools", "sdk/node", "sdk/durable"})

    def test_assemble_package_jq_rejects_altered_or_extra_publish_config(self) -> None:
        self.assertIsNotNone(shutil.which("jq"), "jq is required")
        job = workflow_job(WORKFLOW_PATH.read_text(encoding="utf-8"), "package")
        script = step_script(job, "Assemble package")
        match = re.search(r"jq -e '\n(.*?)\n' sdk/package\.json", script, re.S)
        self.assertIsNotNone(match, "Assemble package must run jq -e on sdk/package.json")
        jq_filter = match.group(1)
        real_manifest = json.loads((REPO_ROOT / "sdk" / "package.json").read_text(encoding="utf-8"))
        ok = subprocess.run(["jq", "-e", jq_filter], input=json.dumps(real_manifest), text=True, capture_output=True)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
        bad_configs = {
            "missing": None,
            "wrong_registry": {"access": "public", "registry": "https://example.invalid/"},
            "wrong_access": {"access": "restricted", "registry": _REGISTRY},
            "missing_registry": {"access": "public"},
            "missing_access": {"registry": _REGISTRY},
            "extra_scoped_registry": {**_PUBLISH_CONFIG, "@libfx:registry": "https://example.invalid/"},
            "extra_proxy": {**_PUBLISH_CONFIG, "proxy": "http://127.0.0.1:8080"},
            "extra_https_proxy": {**_PUBLISH_CONFIG, "https-proxy": "http://127.0.0.1:8080"},
            "extra_strict_ssl": {**_PUBLISH_CONFIG, "strict-ssl": False},
            "extra_tag": {**_PUBLISH_CONFIG, "tag": "latest"},
        }
        for label, cfg in bad_configs.items():
            with self.subTest(case=label):
                mutated = dict(real_manifest)
                if cfg is None:
                    mutated.pop("publishConfig", None)
                else:
                    mutated["publishConfig"] = cfg
                res = subprocess.run(["jq", "-e", jq_filter], input=json.dumps(mutated), text=True, capture_output=True)
                self.assertNotEqual(res.returncode, 0, f"expected failure for {label}")
        for tag_val in ("latest", "dev", ""):
            with self.subTest(case=f"top_level_tag_{tag_val!r}"):
                mutated = {**real_manifest, "tag": tag_val}
                res = subprocess.run(["jq", "-e", jq_filter], input=json.dumps(mutated), text=True, capture_output=True)
                self.assertNotEqual(res.returncode, 0, f"expected failure for top-level tag={tag_val!r}")


class PublishStepManifestCheckTests(unittest.TestCase):
    PUBLISH_STEP = "Publish the verified archive with npm trusted publishing"
    FAKE_NPM_PROBE = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
args = sys.argv[1:]
proxy = {k: os.environ[k] for k in json.loads(os.environ["PROXY_KEYS"]) if k in os.environ}
with pathlib.Path(os.environ["NPM_LOG"]).open("a", encoding="utf-8") as out:
    out.write(json.dumps({"args": args, "proxy": proxy}) + "\n")
if args and args[0] == "view":
    raise SystemExit(int(os.environ.get("FAKE_NPM_VIEW_EXIT", "0")))
raise SystemExit(0)
'''

    def setUp(self) -> None:
        self.assertIsNotNone(shutil.which("jq"), "jq is required")
        job = workflow_job(WORKFLOW_PATH.read_text(encoding="utf-8"), "publish")
        self.script = step_script(job, self.PUBLISH_STEP)
        marker = "\ndeclare -A archives\n"
        self.assertIn(marker, self.script)
        # Everything before `declare -A archives` runs on bash 3.2 (macOS) too.
        self.guard_script = self.script.split(marker, 1)[0] + "\n"
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        self.tools = self.root / "tools"
        self.tools.mkdir()
        npm = self.tools / "npm"
        npm.write_text(self.FAKE_NPM_PROBE, encoding="utf-8")
        npm.chmod(0o755)
        self.artifacts = self.root / "runner-temp" / "artifacts"
        self.log = self.root / "npm.jsonl"

    def _run_guard(
        self,
        *,
        version: str = VERSION,
        extra_env: dict[str, str] | None = None,
        script: str | None = None,
        shell: str = "bash",
        view_exit: str = "0",
    ) -> tuple[subprocess.CompletedProcess[str], list[dict[str, object]]]:
        self.log.unlink(missing_ok=True)
        env = {
            **os.environ,
            "PATH": f"{self.tools}{os.pathsep}{os.environ['PATH']}",
            "RUNNER_TEMP": str(self.root / "runner-temp"),
            "LIBFX_VERSION": version,
            "NPM_TAG": "latest",
            "CHANNEL": "stable",
            "NPM_LOG": str(self.log),
            "PROXY_KEYS": json.dumps(_PROXY_VARS),
            "FAKE_NPM_VIEW_EXIT": view_exit,
        }
        if extra_env:
            env.update(extra_env)
        res = subprocess.run([shell, "-c", self.guard_script if script is None else script], cwd=self.root, env=env, capture_output=True, text=True, timeout=60)
        calls = [json.loads(line) for line in self.log.read_text(encoding="utf-8").splitlines()] if self.log.exists() else []
        return res, calls

    def test_valid_bundle_passes_and_unsets_proxy_env_vars(self) -> None:
        for omit_scripts in (False, True):
            with self.subTest(omit_scripts=omit_scripts):
                _write_valid_bundle(self.artifacts)
                if omit_scripts:
                    m = _valid_manifest("libfx")
                    del m["scripts"]
                    _write_archive(self.artifacts / "libfx-package.tgz", [("package/package.json", json.dumps(m).encode())])
                proxies = {k: "http://127.0.0.1:9999" for k in _PROXY_VARS}
                res, calls = self._run_guard(extra_env=proxies)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(len(calls), 1, calls)
                self.assertEqual(calls[0]["proxy"], {}, f"proxy env vars leaked: {calls[0]['proxy']}")

    def test_rejects_invalid_publish_config_and_manifest_fields(self) -> None:
        def mutate_pkg(target: str, fn) -> None:
            _write_valid_bundle(self.artifacts)
            m = _valid_manifest(target)
            fn(m)
            rel = "libfx-package.tgz" if target == "libfx" else f"libfx-native/{target[len('@libfx/'):]}.tgz"
            _write_archive(self.artifacts / rel, [("package/package.json", json.dumps(m).encode())])

        cases: list[tuple[str, object]] = [
            ("libfx_scoped_registry", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"@libfx:registry": "https://example.invalid/"}))),
            ("libfx_proxy", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"proxy": "http://127.0.0.1:8080"}))),
            ("libfx_https_proxy", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"https-proxy": "http://127.0.0.1:8080"}))),
            ("libfx_strict_ssl", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"strict-ssl": False}))),
            ("libfx_tag", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"tag": "latest"}))),
            ("libfx_registry", lambda: mutate_pkg("libfx", lambda m: m["publishConfig"].update({"registry": "https://example.invalid/"}))),
            ("libfx_missing_publish_config", lambda: mutate_pkg("libfx", lambda m: m.pop("publishConfig"))),
            ("native_https_proxy", lambda: mutate_pkg(_NATIVE_PACKAGES[0], lambda m: m["publishConfig"].update({"https-proxy": "http://127.0.0.1:8080"}))),
            ("native_missing_publish_config", lambda: mutate_pkg(_NATIVE_PACKAGES[1], lambda m: m.pop("publishConfig"))),
            ("libfx_wrong_version", lambda: mutate_pkg("libfx", lambda m: m.update({"version": "9.9.9"}))),
            ("native_wrong_version", lambda: mutate_pkg(_NATIVE_PACKAGES[2], lambda m: m.update({"version": "9.9.9"}))),
            ("libfx_top_level_tag", lambda: mutate_pkg("libfx", lambda m: m.update({"tag": "latest"}))),
            ("native_top_level_tag", lambda: mutate_pkg(_NATIVE_PACKAGES[0], lambda m: m.update({"tag": "latest"}))),
            ("libfx_dependencies", lambda: mutate_pkg("libfx", lambda m: m.update({"dependencies": {"a": "1.0.0"}}))),
            ("libfx_dev_dependencies", lambda: mutate_pkg("libfx", lambda m: m.update({"devDependencies": {"a": "1.0.0"}}))),
            ("libfx_peer_dependencies", lambda: mutate_pkg("libfx", lambda m: m.update({"peerDependencies": {"a": "1.0.0"}}))),
            ("libfx_bin", lambda: mutate_pkg("libfx", lambda m: m.update({"bin": "cli.js"}))),
            ("native_dependencies", lambda: mutate_pkg(_NATIVE_PACKAGES[3], lambda m: m.update({"dependencies": {"a": "1.0.0"}}))),
            ("libfx_wrong_name", lambda: mutate_pkg("libfx", lambda m: m.update({"name": "@other/libfx"}))),
            ("native_wrong_name", lambda: mutate_pkg(_NATIVE_PACKAGES[0], lambda m: m.update({"name": "@libfx/libfx-win32-x64"}))),
            ("libfx_non_test_script", lambda: mutate_pkg("libfx", lambda m: m["scripts"].update({"postinstall": "true"}))),
            ("libfx_scripts_array", lambda: mutate_pkg("libfx", lambda m: m.update({"scripts": []}))),
            ("native_test_script", lambda: mutate_pkg(_NATIVE_PACKAGES[0], lambda m: m.update({"scripts": {"test:x": "true"}}))),
            ("native_optional_deps", lambda: mutate_pkg(_NATIVE_PACKAGES[0], lambda m: m.update({"optionalDependencies": {}}))),
            ("libfx_missing_opt_dep", lambda: mutate_pkg("libfx", lambda m: m["optionalDependencies"].pop(_NATIVE_PACKAGES[0]))),
            ("libfx_extra_opt_dep", lambda: mutate_pkg("libfx", lambda m: m["optionalDependencies"].update({"@libfx/extra": VERSION}))),
            ("libfx_wrong_opt_dep_ver", lambda: mutate_pkg("libfx", lambda m: m["optionalDependencies"].update({_NATIVE_PACKAGES[0]: "9.9.9"}))),
            ("missing_native_tarball", lambda: (_write_valid_bundle(self.artifacts), (self.artifacts / "libfx-native" / "libfx-linux-x64-gnu.tgz").unlink())),
            ("empty_native_dir", lambda: (_write_valid_bundle(self.artifacts), [p.unlink() for p in (self.artifacts / "libfx-native").glob("*.tgz")])),
            ("extra_native_tarball", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-native" / "extra.tgz", [("package/package.json", json.dumps(_valid_manifest(_NATIVE_PACKAGES[0])).encode())]))),
            ("duplicate_native_name", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-native" / "libfx-darwin-x64.tgz", [("package/package.json", json.dumps(_valid_manifest("@libfx/libfx-darwin-arm64")).encode())]))),
            ("duplicate_pkg_json_entry", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-package.tgz", [("package/package.json", json.dumps({**_valid_manifest("libfx"), "publishConfig": {**_PUBLISH_CONFIG, "proxy": "http://127.0.0.1:8080"}}).encode()), ("package/package.json", json.dumps(_valid_manifest("libfx")).encode())]))),
            ("dotslash_pkg_json_entry", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-package.tgz", [("package/package.json", json.dumps(_valid_manifest("libfx")).encode()), ("./package/package.json", json.dumps(_valid_manifest("libfx")).encode())]))),
            ("mixed_case_pkg_json_entry", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-package.tgz", [("package/package.json", json.dumps(_valid_manifest("libfx")).encode()), ("package/Package.json", json.dumps(_valid_manifest("libfx")).encode())]))),
            ("concatenated_json", lambda: (_write_valid_bundle(self.artifacts), _write_archive(self.artifacts / "libfx-package.tgz", [("package/package.json", b"{}\n" + json.dumps(_valid_manifest("libfx")).encode())]))),
            ("missing_libfx_tarball", lambda: (_write_valid_bundle(self.artifacts), (self.artifacts / "libfx-package.tgz").unlink())),
            ("npmrc_file", lambda: (_write_valid_bundle(self.artifacts), (self.artifacts / ".npmrc").write_text("registry=https://example.invalid/\n", encoding="utf-8"))),
            ("npmrc_symlink", lambda: (_write_valid_bundle(self.artifacts), (self.artifacts / ".npmrc").symlink_to(self.root / "target-npmrc"))),
        ]
        for label, setup in cases:
            with self.subTest(case=label):
                setup()
                res, calls = self._run_guard()
                self.assertNotEqual(res.returncode, 0, f"{label} should fail; stdout={res.stdout!r} stderr={res.stderr!r}")
                self.assertEqual(calls, [], f"{label} must fail before calling npm: {calls}")

    def test_rejects_empty_version(self) -> None:
        _write_valid_bundle(self.artifacts, version="")
        res, calls = self._run_guard(version="")
        self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(calls, [], calls)

    def test_fuzz_20_seeded_manifest_mutations_rejected(self) -> None:
        rng = random.Random(20261230)
        extra_keys = ("@libfx:registry", "proxy", "https-proxy", "strict-ssl", "tag", "cafile", "userconfig", "otp")
        dep_fields = ("dependencies", "devDependencies", "peerDependencies")
        for trial in range(20):
            with self.subTest(trial=trial):
                _write_valid_bundle(self.artifacts)
                target = rng.choice(PACKAGES)
                rel = "libfx-package.tgz" if target == "libfx" else f"libfx-native/{target[len('@libfx/'):]}.tgz"
                m = _valid_manifest(target)
                kind = rng.choice(("pc_add", "pc_del", "pc_val", "ver", "name", "dep", "bin", "script", "dup_entry"))
                if kind == "pc_add":
                    m["publishConfig"][rng.choice(extra_keys)] = rng.choice(("http://127.0.0.1:1", False, "next", 1))
                elif kind == "pc_del":
                    del m["publishConfig"][rng.choice(("access", "registry"))]
                elif kind == "pc_val":
                    k = rng.choice(("access", "registry"))
                    m["publishConfig"][k] = f"other-{rng.randrange(1000)}"
                elif kind == "ver":
                    m["version"] = f"{VERSION}-{rng.randrange(1000)}"
                elif kind == "name":
                    m["name"] = f"@libfx/other-{rng.randrange(1000)}"
                elif kind == "dep":
                    m[rng.choice(dep_fields)] = {f"p{rng.randrange(100)}": "1.0.0"}
                elif kind == "bin":
                    m["bin"] = {f"b{rng.randrange(100)}": "index.js"}
                elif kind == "script":
                    m["scripts"] = {rng.choice(("preinstall", "install", "postinstall", "prepare", "prepublishOnly")): "true"}
                entries = [("package/package.json", json.dumps(m).encode())]
                if kind == "dup_entry":
                    entries.append(("package/package.json", json.dumps(m).encode()))
                _write_archive(self.artifacts / rel, entries)
                res, calls = self._run_guard()
                self.assertNotEqual(res.returncode, 0, f"trial {trial} ({target}, {kind}) unexpectedly passed")
                self.assertEqual(calls, [], f"trial {trial} called npm before failing: {calls}")

    def _assert_publish_flags(self, tokens: list[str]) -> None:
        options = tokens[: tokens.index("--")] if "--" in tokens else tokens
        for flag in _PUBLISH_FLAGS:
            key = flag[2:].split("=", 1)[0]
            matches = [
                t
                for t in options
                if t.startswith("-") and re.sub(r"^(?:no-)+", "", t.lstrip("-").split("=", 1)[0]) == key
            ]
            self.assertEqual(matches, [flag], f"expected {flag} once in {options}, found {matches}")

    def test_both_npm_publish_calls_pass_registry_and_strict_ssl(self) -> None:
        import shlex

        publish_lines = [
            line.strip()
            for line in self.script.splitlines()
            if not line.strip().startswith("#") and "npm publish " in line
        ]
        self.assertEqual(len(publish_lines), 2, publish_lines)
        for line in publish_lines:
            with self.subTest(line=line):
                cmd = line.split("npm publish ", 1)[1].split(";", 1)[0].strip()
                self._assert_publish_flags(shlex.split(cmd))

    def test_full_publish_step_checks_flags_and_proxy_env_on_bash4(self) -> None:
        bash4 = _find_bash4()
        if bash4 is None:
            if sys.platform.startswith("linux") or os.environ.get("CI"):
                self.fail("bash 4+ is required on Linux/CI to run the full publish step")
            self.skipTest("bash 4+ not installed locally; prefix guard and publish-flag tests still ran")
        _write_valid_bundle(self.artifacts)
        proxies = {k: "http://127.0.0.1:9999" for k in _PROXY_VARS}
        res, calls = self._run_guard(extra_env=proxies, script=self.script, shell=bash4, view_exit="1")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        publishes = [c for c in calls if c["args"][:1] == ["publish"]]
        self.assertEqual(len(publishes), len(PACKAGES), publishes)
        for call in calls:
            self.assertEqual(call["proxy"], {}, call)
        for call in publishes:
            self._assert_publish_flags(call["args"][1:])
