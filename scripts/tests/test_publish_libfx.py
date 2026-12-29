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
PR_WORKFLOW_PATH = REPO_ROOT / ".github" / "workflows" / "pr.yml"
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
    data: dict[str, object] = {"name": name, "version": version}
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


EXPECTED_NATIVE_TARGET_FLAGS = {
    "linux-x64": "-Dtarget=x86_64-linux-gnu.2.34 -Dcpu=baseline",
    "linux-arm64": "-Dtarget=aarch64-linux-gnu.2.34 -Dcpu=baseline",
    "darwin-x64": "-Dtarget=x86_64-macos -Dcpu=baseline",
    "darwin-arm64": "-Dtarget=aarch64-macos -Dcpu=baseline",
}
NATIVE_MATRIX_RUNNERS = {
    "linux-x64": ("ubuntu-24.04", "true"),
    "linux-arm64": ("ubuntu-24.04-arm", "true"),
    "darwin-x64": ("macos-15-intel", "false"),
    "darwin-arm64": ("macos-15", "false"),
}
TARGET_FLAG_MUTATIONS = (
    "omit",
    "empty",
    "drop_cpu",
    "native_cpu",
    "drop_target",
    "swap_arch",
    "extra_flag",
)


def _parse_job(workflow: str, job_name: str) -> dict[str, object]:
    body = workflow_job(workflow, job_name)
    if not body.startswith("\n"):
        body = f"\n{body}"
    parsed = read_workflow(f"jobs:\n  {job_name}:{body}")
    job = parsed["jobs"][job_name]
    if not isinstance(job, dict):
        raise AssertionError(f"{job_name} is not a mapping")
    return job


def _matrix_include(workflow: str, job_name: str) -> list[dict[str, object]]:
    job = _parse_job(workflow, job_name)
    strategy = job.get("strategy")
    matrix = strategy.get("matrix") if isinstance(strategy, dict) else None
    include = matrix.get("include") if isinstance(matrix, dict) else None
    if not isinstance(include, list) or not include or not all(isinstance(row, dict) for row in include):
        raise AssertionError(f"{job_name} has no non-empty strategy.matrix.include list")
    return include


def sdk_napi_target_flags(pr_workflow: str) -> dict[str, str]:
    found: dict[str, str] = {}
    for row in _matrix_include(pr_workflow, "sdk-napi"):
        platform = row.get("platform")
        flags = row.get("target_flags")
        if not isinstance(platform, str) or not isinstance(flags, str):
            raise AssertionError(f"sdk-napi matrix row lacks platform or target_flags: {row!r}")
        found[platform] = " ".join(flags.split())
    return found


def native_target_flag_problems(
    workflow: str,
    expected: dict[str, str],
    *,
    job_name: str = "native",
    platform_key: str = "package_platform",
) -> list[str]:
    """Return every reason `job_name`'s matrix fails to pin each platform's
    expected `-Dtarget=` and `-Dcpu=baseline` flags."""
    problems: list[str] = []
    seen: set[str] = set()
    for row in _matrix_include(workflow, job_name):
        platform = row.get(platform_key)
        if not isinstance(platform, str) or not platform:
            problems.append(f"matrix row lacks {platform_key}: {row!r}")
            continue
        if platform in seen:
            problems.append(f"{platform}: duplicate matrix row")
            continue
        seen.add(platform)
        if platform not in expected:
            problems.append(f"{platform}: unexpected matrix platform")
            continue
        raw = row.get("target_flags")
        if not isinstance(raw, str) or not raw.strip():
            problems.append(f"{platform}: missing target_flags")
            continue
        tokens = raw.split()
        target_tokens = [token for token in tokens if token.startswith("-Dtarget=")]
        cpu_tokens = [token for token in tokens if token.startswith("-Dcpu=")]
        expected_tokens = expected[platform].split()
        if len(target_tokens) != 1:
            problems.append(f"{platform}: expected one -Dtarget= flag, got {raw!r}")
            continue
        if cpu_tokens != ["-Dcpu=baseline"]:
            problems.append(f"{platform}: expected -Dcpu=baseline, got {raw!r}")
            continue
        if tokens != expected_tokens:
            problems.append(f"{platform}: target_flags {tokens!r} do not match {expected_tokens!r}")
    for platform in sorted(set(expected) - seen):
        problems.append(f"{platform}: missing matrix row")
    return problems


def _render_yaml_scalar(rng: random.Random, value: str) -> str:
    quote = rng.choice(("", "'", '"'))
    if not value.strip() and not quote:
        return "''"
    if quote == '"':
        rendered = '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
    elif quote == "'":
        rendered = "'" + value.replace("'", "''") + "'"
    else:
        rendered = value
    if rng.random() < 0.45:
        rendered += " " * rng.randint(1, 3) + rng.choice(("# pinned", "# baseline target", "# macos/linux"))
    return rendered


def _mutate_target_flags(rng: random.Random, valid_flags: str, mutation: str) -> str | None:
    target_flag, cpu_flag = valid_flags.split()
    if mutation == "omit":
        return None
    if mutation == "empty":
        return " " * rng.randint(0, 3)
    if mutation == "drop_cpu":
        return target_flag
    if mutation == "native_cpu":
        return f"{target_flag} -Dcpu=native"
    if mutation == "drop_target":
        return cpu_flag
    if mutation == "swap_arch":
        swapped = target_flag.replace("x86_64", "aarch64") if "x86_64" in target_flag else target_flag.replace("aarch64", "x86_64")
        return f"{swapped} {cpu_flag}"
    if mutation == "extra_flag":
        return f"{target_flag} {cpu_flag} -Dstrip=false"
    raise AssertionError(f"unknown mutation: {mutation}")


def _build_fuzz_native_workflow(rng: random.Random, mutations: dict[str, str]) -> str:
    platforms = list(EXPECTED_NATIVE_TARGET_FLAGS)
    rng.shuffle(platforms)
    lines = [
        "jobs:",
        "  native:",
        "    strategy:",
        "      fail-fast: false",
        "      matrix:",
        "        include:",
    ]
    for platform in platforms:
        runner, profile = NATIVE_MATRIX_RUNNERS[platform]
        if rng.random() < 0.35:
            lines.append("          # row comment")
        lines.append(f"          - runner: {runner}")
        lines.append(f"            package_platform: {platform}")
        valid = EXPECTED_NATIVE_TARGET_FLAGS[platform]
        if platform in mutations:
            value = _mutate_target_flags(rng, valid, mutations[platform])
        else:
            gap = " " * rng.randint(1, 3)
            value = gap.join(valid.split())
            if rng.random() < 0.3:
                value = f" {value} "
        if value is not None:
            key_gap = " " * rng.randint(1, 3)
            lines.append(f"            target_flags:{key_gap}{_render_yaml_scalar(rng, value)}")
        lines.append(f"            profile: {profile}")
    lines.append("    steps:")
    lines.append("      - run: echo ok")
    return "\n".join(lines) + "\n"


def _fuzz_native_target_cases(seed: int = 0x20261229, iterations: int = 300) -> list[tuple[str, dict[str, str]]]:
    rng = random.Random(seed)
    platforms = list(EXPECTED_NATIVE_TARGET_FLAGS)
    cases: list[tuple[str, dict[str, str]]] = []
    for _ in range(iterations):
        mutations: dict[str, str] = {}
        if rng.random() < 0.7:
            count = rng.randint(1, len(platforms))
            for platform in rng.sample(platforms, count):
                mutations[platform] = rng.choice(TARGET_FLAG_MUTATIONS)
        cases.append((_build_fuzz_native_workflow(rng, mutations), mutations))
    return cases


class NativeTargetFlagsTests(unittest.TestCase):
    def test_native_matrix_pins_target_flags_matching_pr_workflow(self) -> None:
        pr_flags = sdk_napi_target_flags(PR_WORKFLOW_PATH.read_text(encoding="utf-8"))
        self.assertEqual(pr_flags, EXPECTED_NATIVE_TARGET_FLAGS)

        workflow = WORKFLOW_PATH.read_text(encoding="utf-8")
        self.assertEqual([], native_target_flag_problems(workflow, pr_flags))

        job = _parse_job(workflow, "native")
        steps = {step.get("name"): step for step in job["steps"] if isinstance(step, dict)}
        release_safe = str(steps["Build ReleaseSafe addon"]["run"])
        profiled = str(steps["Train and build the addon"]["run"])
        self.assertIn("${{ matrix.target_flags }}", release_safe)
        self.assertIn('--target-flags "${{ matrix.target_flags }}"', profiled)

    def test_fuzz_native_matrix_target_flags(self) -> None:
        cases = _fuzz_native_target_cases(0x20261229, 300)
        seen_valid = 0
        seen_mutations: set[str] = set()
        for index, (workflow, mutations) in enumerate(cases):
            problems = native_target_flag_problems(workflow, EXPECTED_NATIVE_TARGET_FLAGS)
            if mutations:
                seen_mutations.update(mutations.values())
                self.assertTrue(problems, f"case {index} accepted invalid mutations {mutations}:\n{workflow}")
                for platform in mutations:
                    self.assertTrue(
                        any(problem.startswith(f"{platform}:") for problem in problems),
                        f"case {index} missed {platform} ({mutations[platform]}): {problems}",
                    )
            else:
                seen_valid += 1
                self.assertEqual([], problems, f"case {index} rejected valid workflow:\n{workflow}")
        self.assertGreater(seen_valid, 0)
        self.assertEqual(seen_mutations, set(TARGET_FLAG_MUTATIONS))

    def test_planted_checker_mistakes_are_caught_by_fuzz_cases(self) -> None:
        cases = _fuzz_native_target_cases(0x20261229, 300)
        skip_darwin_missed = any(
            mutations and all(p.startswith("darwin-") for p in mutations)
            and not native_target_flag_problems(
                workflow, {p: f for p, f in EXPECTED_NATIVE_TARGET_FLAGS.items() if not p.startswith("darwin-")},
            )
            for workflow, mutations in cases
        )
        # Filter out unexpected-platform errors to model a checker that ignores darwin-* rows entirely.
        ignore_darwin_missed = any(
            mutations and not [
                problem
                for problem in native_target_flag_problems(workflow, EXPECTED_NATIVE_TARGET_FLAGS)
                if not problem.startswith("darwin-")
            ]
            for workflow, mutations in cases
        )
        ignore_cpu_missed = any(
            mutations and not [
                problem
                for problem in native_target_flag_problems(workflow, EXPECTED_NATIVE_TARGET_FLAGS)
                if "-Dcpu=baseline" not in problem
            ]
            for workflow, mutations in cases
        )
        self.assertFalse(skip_darwin_missed)
        self.assertTrue(ignore_darwin_missed)
        self.assertTrue(ignore_cpu_missed)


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
