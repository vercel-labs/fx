from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import tempfile
import textwrap
import unittest

from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.test_pgso_concurrency import concurrency
from scripts.tests.workflow_text import (
    comment_out,
    has_line,
    key_value,
    permissions_entries,
    step_start,
    top_level_block,
    trigger_blocks,
    workflow_jobs,
)


REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
DEV_RELEASE_PATH = REPO_ROOT / ".github" / "workflows" / "dev-release.yml"
CI_PATH = REPO_ROOT / ".github" / "workflows" / "ci.yml"
PLAN_STEP = "Decide whether this commit needs a dev build"
CHANNEL_STEP = "Find the commit the dev channel names"
SELECT_CHANNEL_STEP = "Read the commit dev.json names"
PICK_STEP = "Pick the commit to build"
DECIDE_STEP = "Decide whether the dev channel moves"
DOC_STEP = "      - name: Doc\n        run: |\n"
SELECTED_SHA = "${{ needs.select.outputs.sha }}"
HEAD_OR_GREEN = "needs.gate.result == 'success' && github.sha || needs.select.outputs.sha"
DEV_BUILD_PATH = REPO_ROOT / ".github" / "workflows" / "dev-build.yml"
HEAD = "a" * 40
GREEN = "b" * 40
RUNS_PATH = "repos/vercel-labs/fx/actions/workflows/dev-release.yml/runs?event=schedule&per_page=30"
THIS_RUN = "900"
BUILD_SHA = "1111111111111111111111111111111111111111"
OLD_SHA = "2222222222222222222222222222222222222222"

# The jobs a dev build waits for. The rest of CI (the durable-session model
# check, the TLA+ models, the package guards, Shellcheck, and the aggregate
# checks) still runs on every push to main, but a dev build does not wait.
DEV_GATE_JOBS = {
    "zig_mode",
    "checks",
    "checks-recovery-model",
    "checks-recovery-driver",
    "checks-models",
    "drivers",
    "build",
    "sdk-wasm",
    "sdk-napi",
    "sdk-node-wasm",
    "sdk-node-napi",
    "sdk-browser-wasm",
    "e2e_mode",
    "e2e_conformance",
    "e2e",
}

# How the steps that read dev.json must call curl: fail on an HTTP error
# (-f), print no progress but print errors (-sS), and give up after 30 s.
REQUIRED_CURL_ARGS = ("-fsS", "--max-time", "30")
DEV_JSON_URL = "https://releases.fx.sh/dev.json"

# A fake curl for the steps that read dev.json. It answers each call with the
# next line of $FAKE_DEV_JSON_ANSWERS and repeats the last line after that.
# "fail" makes the call fail like a network error.
FAKE_CURL = r'''#!/usr/bin/env python3
import json
import os
import pathlib
import sys

# curl keeps the last of a repeated option and has --no-<name> and short
# forms, so only the exact call counts.
expected = [*json.loads(os.environ["FAKE_CURL_REQUIRED_ARGS"]), os.environ["FAKE_CURL_URL"]]
if sys.argv[1:] != expected:
    print(f"fake curl refuses {sys.argv[1:]}: the step must call curl {' '.join(expected)}", file=sys.stderr)
    raise SystemExit(2)
answers = pathlib.Path(os.environ["FAKE_DEV_JSON_ANSWERS"]).read_text().split()
calls_path = pathlib.Path(os.environ["FAKE_CURL_CALLS"])
calls = int(calls_path.read_text()) if calls_path.exists() else 0
calls_path.write_text(str(calls + 1))
answer = answers[min(calls, len(answers) - 1)]
if answer == "fail":
    print("curl: (28) Operation timed out", file=sys.stderr)
    raise SystemExit(28)
print(json.dumps({"version": "0.0.0", "commit": answer}))
'''

# A fake gh for `gh api [--paginate] <path> --jq <filter>`: it answers each
# path from $FAKE_GH_DIR/answers.json through the real jq, page by page, or
# fails when $FAKE_GH_FAIL is set. An answer {"pages": [...]} has more than one
# page, and only --paginate reads past the first. A jobs call must paginate.
# Like a real CLI may, it reads all of its stdin, so a call inside a
# `while read` loop must not take the loop's input.
FAKE_GH = r'''#!/usr/bin/env python3
import json
import os
import pathlib
import subprocess
import sys

args = sys.argv[1:]
sys.stdin.read()
if os.environ.get("FAKE_GH_FAIL"):
    print("gh: HTTP 502", file=sys.stderr)
    raise SystemExit(1)
if args[0] != "api" or "--jq" not in args:
    raise SystemExit(f"unexpected gh arguments: {args}")
path = [arg for arg in args[1:] if not arg.startswith("--")][0]
answers = json.loads(pathlib.Path(os.environ["FAKE_GH_DIR"], "answers.json").read_text())
if path not in answers:
    raise SystemExit(f"unexpected gh api path: {path}")
if answers[path] == "fail":
    print("gh: HTTP 502", file=sys.stderr)
    raise SystemExit(1)
paginate = "--paginate" in args
if "/jobs" in path and not paginate:
    raise SystemExit(f"a jobs call must use --paginate: {args}")
answer = answers[path]
pages = answer["pages"] if isinstance(answer, dict) and "pages" in answer else [answer]
jq_filter = args[args.index("--jq") + 1]
for page in pages if paginate else pages[:1]:
    result = subprocess.run(["jq", "-r", jq_filter], input=json.dumps(page), text=True, capture_output=True)
    sys.stdout.write(result.stdout)
    if result.returncode != 0:
        sys.stderr.write(result.stderr)
        raise SystemExit(result.returncode)
'''


def has_dev_gate_input(workflow: str) -> bool:
    """Whether the workflow's workflow_call trigger, read with trigger_blocks,
    takes a boolean `dev_gate` input."""
    call = trigger_blocks(workflow).get("workflow_call", "")
    return re.search(r"dev_gate:\n\s+.*\n?(?:\s+.*\n)*?\s+type: boolean", call) is not None


def job_key(job: str, key: str) -> str:
    match = re.search(rf"^    {re.escape(key)}:(.*(?:\n      .*)*)", job, re.MULTILINE)
    return "" if match is None else match.group(1).strip()


def job_permissions(job: str) -> dict[str, str]:
    """The scopes of the job's own `permissions:` block, read with
    permissions_entries, or none when the job has no such key."""
    return permissions_entries(job, "    ") or {}


def job_name(job: str) -> str:
    """The job's own `name:`, read with key_value, so a comment is never part
    of it, or "" when it has none."""
    return key_value(job, "    ", "name") or ""


def separates_dev_gate_runs(workflow: str) -> bool:
    """Whether the workflow's top-level concurrency gives a dev gate run a
    group of its own and never cancels one. The group and cancel-in-progress
    are read with concurrency, so a comment is never part of a value."""
    group, cancel = concurrency(workflow)
    return (
        re.search(r"inputs\.dev_gate && format\('ci-dev-gate-\{0\}', github\.run_id\)", group) is not None
        and "github.event_name == 'pull_request'" in cancel
        and "!inputs.dev_gate" in cancel
    )


def needs(job: str) -> set[str]:
    value = job_key(job, "needs")
    return set(re.findall(r"[A-Za-z0-9_-]+", value))


def step_script(job: str, step: str) -> str:
    match = re.search(
        rf"\n      - name: {re.escape(step)}\n(?:        .*\n)*?        run: \|\n((?:          .*\n|\n)+)",
        job,
    )
    if match is None:
        raise AssertionError(f"the job has no '{step}' step")
    return textwrap.dedent(match.group(1))


def artifact_names(workflow: str, action: str) -> list[str]:
    return re.findall(
        rf"uses: {re.escape(action)}\n\s+with:\n\s+name: (\S+)",
        workflow,
    )


class WorkflowJobsTests(unittest.TestCase):
    def test_jobs_reads_headers_with_a_trailing_space_or_a_comment(self) -> None:
        workflow = (
            "jobs:\n"
            "  plain:\n"
            "    runs-on: a\n"
            "  spaced: \n"
            "    runs-on: b\n"
            "  commented:  # the last job\n"
            "    runs-on: c\n"
        )
        self.assertEqual(
            {"plain": "    runs-on: a\n", "spaced": "    runs-on: b\n", "commented": "    runs-on: c\n"},
            workflow_jobs(workflow),
        )

    def test_jobs_reads_a_commented_jobs_line_and_an_empty_last_job(self) -> None:
        workflow = (
            "jobs:  # every job\n"
            "  first:\n"
            "    runs-on: a\n"
            "# a comment at column 0 does not end the jobs block\n"
            "  last:"
        )
        self.assertEqual(
            {"first": "    runs-on: a\n# a comment at column 0 does not end the jobs block\n", "last": ""},
            workflow_jobs(workflow),
        )

    def test_jobs_refuses_a_line_that_is_no_job_header(self) -> None:
        # The deep review of #6384: `  publish:#note`, which YAML does not
        # read as job publish, folded into the job above, so a check of that
        # job read publish's lines as its own.
        with self.assertRaisesRegex(AssertionError, "no job header"):
            workflow_jobs("jobs:\n  a:\n    runs-on: x\n  publish:#note\n    runs-on: y\n")
        with self.assertRaisesRegex(AssertionError, "no job at two-space indent"):
            workflow_jobs("jobs:\n# none yet\non:\n  push:\n")

    def test_top_level_block_reads_a_header_with_a_trailing_space_or_a_comment(self) -> None:
        for name, header in (("a trailing space", "concurrency: \n"), ("a comment", "concurrency:  # one at a time\n")):
            with self.subTest(header=name):
                workflow = header + "  group: g\njobs:\n  publish:\n    runs-on: a\n"
                self.assertEqual("  group: g\n", top_level_block(workflow, "concurrency"))


class DevReleaseScheduleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = DEV_RELEASE_PATH.read_text(encoding="utf-8")
        self.jobs = workflow_jobs(self.workflow)

    def test_runs_twice_an_hour_instead_of_after_ci(self) -> None:
        triggers = top_level_block(self.workflow, "on")
        self.assertNotIn("workflow_run", triggers)
        self.assertNotIn("github.event.workflow_run", self.workflow)
        cron = re.search(r'- cron: "([^"]+)"', triggers)
        self.assertIsNotNone(cron, "Dev Release must run on a schedule")
        minute, *rest = cron.group(1).split()
        self.assertEqual(rest, ["*", "*", "*", "*"])
        minutes = [int(value) for value in minute.split(",")]
        self.assertEqual(len(minutes), 2)
        self.assertEqual(minutes[1] - minutes[0], 30)
        self.assertTrue(has_line(triggers, "workflow_dispatch:"))

    def test_runs_for_different_commits_overlap(self) -> None:
        concurrency = top_level_block(self.workflow, "concurrency")
        self.assertIn("github.sha", concurrency)
        self.assertTrue(has_line(concurrency, "cancel-in-progress: false"))

    def test_the_top_level_block_ends_at_the_next_top_level_key(self) -> None:
        workflow = "concurrency:\n  group: g\n\njobs:\n  publish:\n    cancel-in-progress: false\n"
        self.assertEqual(top_level_block(workflow, "concurrency"), "  group: g\n\n")

    def test_a_commented_out_top_level_cancel_is_caught(self) -> None:
        # The publish job has its own copy of this line, which must not stand
        # in for the top-level one.
        broken = comment_out(self.workflow, "cancel-in-progress: false")
        self.assertNotEqual(broken, self.workflow)
        self.assertIn("\n  # cancel-in-progress: false", top_level_block(broken, "concurrency"))
        self.assertFalse(has_line(top_level_block(broken, "concurrency"), "cancel-in-progress: false"))

    def test_the_gate_is_ci_in_dev_gate_mode(self) -> None:
        gate = self.jobs["gate"]
        self.assertEqual(job_key(gate, "uses"), "./.github/workflows/ci.yml")
        self.assertTrue(has_line(job_key(gate, "with"), "dev_gate: true"))
        self.assertEqual(needs(gate), {"plan"})

    def test_publish_waits_for_both_paths_and_runs_only_from_the_schedule_on_main(self) -> None:
        publish = self.jobs["publish"]
        self.assertEqual(needs(publish), {"gate", "build", "select", "build-green"})
        condition = job_key(publish, "if")
        # The schedule and main checks are ANDed before the one choice of
        # path, so neither path can publish from a dispatch or a branch.
        prefix = "${{ !cancelled() && github.event_name == 'schedule' && github.ref == 'refs/heads/main' && ("
        self.assertTrue(condition.startswith(prefix), condition)
        self.assertEqual(condition.count("||"), 1)
        self.assertNotIn("always()", condition)

    def test_the_pick_runs_only_after_a_gate_that_did_not_pass(self) -> None:
        select = self.jobs["select"]
        self.assertEqual(needs(select), {"plan", "gate"})
        condition = job_key(select, "if")
        self.assertIn("!cancelled()", condition)
        self.assertIn("needs.plan.outputs.needed == 'true'", condition)
        self.assertIn("needs.gate.result != 'success'", condition)
        self.assertNotIn("always()", condition)
        self.assertTrue(has_line(select, "GATE_RESULT: ${{ needs.gate.result }}"))
        self.assertTrue(has_line(select, "HEAD_SHA: ${{ github.sha }}"))
        self.assertIn("python3 -m scripts.green_main pick", select)
        self.assertEqual("read", job_permissions(select).get("actions"))
        self.assertIn("fetch-depth: 0", select)

    def test_the_green_build_waits_for_a_successful_pick(self) -> None:
        # The pick runs after a failed gate, so success() would let nothing
        # after it run; the job names the result it needs instead.
        condition = job_key(self.jobs["build-green"], "if")
        self.assertIn("!cancelled()", condition)
        self.assertIn("needs.select.result == 'success'", condition)
        self.assertIn("needs.select.outputs.needed == 'true'", condition)

    def test_publishes_go_one_at_a_time(self) -> None:
        publish = self.jobs["publish"]
        concurrency = job_key(publish, "concurrency")
        self.assertTrue(has_line(concurrency, "group: dev-release-publish"))
        self.assertTrue(has_line(concurrency, "cancel-in-progress: false"))
        # Gates can end out of order, so a newer commit's waiting publish must
        # not be replaced by an older one's.
        self.assertTrue(has_line(concurrency, "queue: max"))
        self.assertNotIn("github.sha", concurrency)

    def test_heads_build_starts_with_the_gate_and_the_green_build_after_it(self) -> None:
        build, green = self.jobs["build"], self.jobs["build-green"]
        for job, ref, prefix, need in (
            (build, "${{ github.sha }}", "dev-head", {"plan"}),
            (green, SELECTED_SHA, "dev-green", {"select"}),
        ):
            self.assertEqual(job_key(job, "uses"), "./.github/workflows/dev-build.yml")
            self.assertTrue(has_line(job_key(job, "with"), f"ref: {ref}"))
            self.assertTrue(has_line(job_key(job, "with"), f"artifact-prefix: {prefix}"))
            self.assertEqual(needs(job), need)
            self.assertTrue(has_line(job_key(job, "secrets"), "FX_GOOGLE_OAUTH_CLIENT_SECRET: ${{ secrets.FX_GOOGLE_OAUTH_CLIENT_SECRET }}"))
        self.assertEqual(job_key(build, "if"), "needs.plan.outputs.needed == 'true'")

    def test_the_dev_build_builds_its_ref_and_prefixes_its_artifacts(self) -> None:
        dev_build = DEV_BUILD_PATH.read_text(encoding="utf-8")
        build_jobs = workflow_jobs(dev_build)
        self.assertEqual(set(build_jobs), {"build", "web"})
        for name, job in build_jobs.items():
            self.assertTrue(has_line(job, "ref: ${{ inputs.ref }}"), name)
            self.assertEqual(job.count("ref:"), 1, name)
        uploads = re.findall(r"uses: actions/upload-artifact@v4\n\s+with:\n\s+name: (.+)", dev_build)
        self.assertEqual(len(uploads), 2)
        for name in uploads:
            self.assertTrue(name.startswith("${{ inputs.artifact-prefix }}-fx-"), name)
        self.assertIn("-Dupdate-channel=dev", build_jobs["build"])
        self.assertIn("fetch-depth: 0", build_jobs["build"])

    def test_publish_names_and_publishes_the_commit_it_built(self) -> None:
        publish = self.jobs["publish"]
        self.assertTrue(has_line(publish, f"RELEASE_SHA: ${{{{ {HEAD_OR_GREEN} }}}}"))
        self.assertEqual(job_name(publish), f"publish ${{{{ {HEAD_OR_GREEN} }}}}")
        # The publish job runs this workflow's own scripts and reads the
        # version and the build number from the commit it publishes.
        self.assertNotIn("ref:", publish)
        point = step_script(publish, "Point dev channel at this commit")
        self.assertIn('git show "${RELEASE_SHA}:src/version.zig"', point)
        self.assertIn('git rev-list --count --first-parent "$RELEASE_SHA"', point)

    def walk(self, *, event: str = "schedule", gate: str, build: str = "success", pick: tuple[str, str] = ("", ""), green: str = "success") -> dict[str, object]:
        """Decides each job's `if` in order, as GitHub would, for one run:
        the gate's and builds' results, and select's outputs when it runs."""
        context: dict[str, str] = {
            "github.event_name": event, "github.ref": "refs/heads/main", "github.sha": HEAD,
            "needs.plan.outputs.needed": "true",
        }
        ran: list[str] = []

        def decide(name: str, result_when_run: str) -> None:
            run = evaluate(job_key(self.jobs[name], "if"), context)
            context[f"needs.{name}.result"] = result_when_run if run else "skipped"
            if run:
                ran.append(name)

        decide("gate", gate)
        decide("build", build)
        decide("select", "success")
        if "select" in ran:
            context["needs.select.outputs.needed"], context["needs.select.outputs.sha"] = pick
        decide("build-green", green)
        decide("publish", "success")
        publish = self.jobs["publish"]
        download = re.search(r"(?m)^          pattern: (.*)$", publish).group(1)
        return {
            "ran": ran,
            "sha": evaluate(re.search(r"(?m)^      RELEASE_SHA: (.*)$", publish).group(1), context),
            "pattern": evaluate(download.split("}}")[0] + "}}", context) + download.split("}}")[1],
        }

    def test_a_passing_gate_publishes_heads_artifacts_and_builds_no_fallback(self) -> None:
        walked = self.walk(gate="success")
        self.assertEqual(walked["ran"], ["gate", "build", "publish"])
        self.assertEqual(walked["sha"], HEAD)
        self.assertEqual(walked["pattern"], "dev-head-*")

    def test_a_failed_gate_publishes_the_green_build(self) -> None:
        for gate in ("failure", "cancelled"):
            with self.subTest(gate=gate):
                walked = self.walk(gate=gate, pick=("true", GREEN))
                self.assertEqual(walked["ran"], ["gate", "build", "select", "build-green", "publish"])
                self.assertEqual(walked["sha"], GREEN)
                self.assertEqual(walked["pattern"], "dev-green-*")

    def test_nothing_publishes_without_a_passing_build_of_its_commit(self) -> None:
        cases = {
            "no green commit": dict(gate="failure", pick=("false", "")),
            "the green build failed": dict(gate="failure", pick=("true", GREEN), green="failure"),
            "head's build failed": dict(gate="success", build="failure"),
            "a manual dispatch": dict(event="workflow_dispatch", gate="success"),
            "a manual dispatch after a failed gate": dict(event="workflow_dispatch", gate="failure", pick=("true", GREEN)),
        }
        for name, case in cases.items():
            with self.subTest(name):
                self.assertNotIn("publish", self.walk(**case)["ran"])

    def test_the_head_build_never_waits_for_a_green_build_when_the_gate_passes(self) -> None:
        walked = self.walk(gate="success", build="failure")
        self.assertNotIn("build-green", walked["ran"])
        self.assertNotIn("select", walked["ran"])

    def test_publish_reads_the_channel_from_this_workflows_history(self) -> None:
        # releases.fx.sh served dev.json 335 s past its 60 s cache age, so the
        # forward-only rule must not take the channel's commit from the CDN.
        publish = self.jobs["publish"]
        permissions = job_permissions(publish)
        self.assertEqual("read", permissions.get("actions"))
        self.assertEqual("read", permissions.get("contents"))
        decide = step_script(publish, DECIDE_STEP)
        self.assertIn('"$CHANNEL_SHA"', decide)
        self.assertNotIn("releases.fx.sh", decide)
        self.assertTrue(has_line(publish, "CHANNEL_SHA: ${{ steps.channel.outputs.sha }}"))
        self.assert_reads_the_channel_before_deciding(publish)

    def assert_reads_the_channel_before_deciding(self, publish: str) -> None:
        channel = step_start(publish, f"      - name: {CHANNEL_STEP}\n")
        decide = step_start(publish, f"      - name: {DECIDE_STEP}\n")
        self.assertNotEqual(-1, channel, publish)
        self.assertNotEqual(-1, decide, publish)
        self.assertLess(channel, decide)

    def test_a_deeper_copy_of_the_decide_step_name_does_not_move_the_decision(self) -> None:
        # A gate after the deep review of #6054 found the same raw-name lookup
        # here: a deeper copy of a step's name, as in a block scalar, stood for
        # the step.
        publish = self.jobs["publish"]
        channel_line = f"      - name: {CHANNEL_STEP}\n"
        decoy = publish.replace(channel_line, f"{DOC_STEP}          - name: {DECIDE_STEP}\n{channel_line}", 1)
        self.assertNotEqual(publish, decoy)
        self.assert_reads_the_channel_before_deciding(decoy)

    def test_a_deeper_copy_of_the_channel_step_name_is_not_the_step(self) -> None:
        publish = self.jobs["publish"]
        channel_line = f"      - name: {CHANNEL_STEP}\n"
        decoy = publish.replace(channel_line, f"{DOC_STEP}          - name: {CHANNEL_STEP}\n      - name: Renamed\n", 1)
        self.assertNotEqual(publish, decoy)
        with self.assertRaises(AssertionError):
            self.assert_reads_the_channel_before_deciding(decoy)

    def test_a_commented_out_permission_is_not_granted(self) -> None:
        publish = workflow_jobs(DEV_RELEASE_PATH.read_text(encoding="utf-8"))["publish"]
        for scope in ("actions: read", "contents: read"):
            with self.subTest(scope):
                # Comment out the publish job's own line, not an earlier one.
                broken = comment_out(publish, scope)
                self.assertNotIn(scope.split(":")[0], job_permissions(broken))

    def test_the_permissions_reader_refuses_what_yaml_refuses(self) -> None:
        # The deep review of #6524: job_key read the permissions as text, so a
        # scope under a one-line value or a scope given twice counted.
        self.assertEqual({"actions": "read"}, job_permissions("    permissions: # least\n      actions: read # why\n    steps:\n"))
        self.assertEqual({}, job_permissions("    runs-on: x\n"))
        for job, message in (
            ("    permissions: read-all\n      actions: read\n", "under a one-line value"),
            ("    permissions:\n      actions: write\n      actions: read\n", "appears twice"),
        ):
            with self.subTest(job=job), self.assertRaisesRegex(AssertionError, message):
                job_permissions(job)

    def test_publish_downloads_only_its_own_artifacts(self) -> None:
        self.assertEqual(artifact_names(self.workflow, "actions/upload-artifact@v4"), [])
        for name in artifact_names(CI_PATH.read_text(encoding="utf-8"), "actions/upload-artifact@v4"):
            self.assertFalse(name.startswith("dev-"), f"ci.yml artifact {name} would reach the dev publish")
        download = re.search(r"uses: actions/download-artifact@v4\n\s+with:\n((?:\s{10}.*\n)+)", self.jobs["publish"])
        self.assertIsNotNone(download)
        self.assertTrue(has_line(download.group(1), "pattern: ${{ needs.gate.result == 'success' && 'dev-head' || 'dev-green' }}-*"))
        self.assertTrue(has_line(download.group(1), "merge-multiple: true"))

    def test_the_fx_web_deploy_is_its_own_job_after_a_publish_that_moved_the_channel(self) -> None:
        # A timed-out deploy hook once failed the publish job after dev.json
        # was live (run 48418082917). The deploy fails on its own now, and the
        # run still fails with it.
        publish, deploy = self.jobs["publish"], self.jobs["deploy-web"]
        self.assertNotIn("FX_WEB_DEPLOY_HOOK_URL", publish)
        self.assertTrue(has_line(job_key(publish, "outputs"), "updated: ${{ steps.point-dev.outputs.updated }}"))
        self.assertEqual(needs(deploy), {"publish"})
        condition = job_key(deploy, "if")
        self.assertIn("needs.publish.outputs.updated == 'true'", condition)
        self.assertNotIn("always()", condition)
        self.assertNotIn("continue-on-error", deploy)
        self.assertNotIn("|| true", deploy)
        self.assertNotIn("concurrency", deploy)
        self.assertIn("curl --fail --silent --show-error", deploy)
        self.assertIn('-X POST "$FX_WEB_DEPLOY_HOOK_URL"', deploy)

    def test_the_gate_and_the_pick_skip_when_the_plan_says_no(self) -> None:
        for name in ("gate", "select", "build"):
            self.assertIn("plan", needs(self.jobs[name]), name)
            self.assertIn("needs.plan.outputs.needed == 'true'", job_key(self.jobs[name], "if"), name)


def evaluate(expression: str, context: dict[str, str]) -> object:
    """A GitHub expression of the forms these jobs use: `${{ }}` or bare,
    with !cancelled(), &&, ||, ==, !=, parentheses, quoted strings, and
    needs or github names. A run that is not cancelled is assumed, a missing
    name is "", and && and || give an operand as GitHub's do."""
    text = expression.strip()
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2].strip()
    if not text:
        return True
    names = re.findall(r"\b(?:needs|github)(?:\.[A-Za-z0-9_-]+)+", text)
    for index, name in enumerate(sorted(set(names), key=len, reverse=True)):
        text = text.replace(name, f"__name{index}__")
    values = {f"__name{index}__": context.get(name, "") for index, name in enumerate(sorted(set(names), key=len, reverse=True))}
    text = text.replace("!cancelled()", "True").replace("&&", " and ").replace("||", " or ").replace("!=", " __ne__ ")
    text = re.sub(r"!(?!=)", " not ", text).replace(" __ne__ ", " != ")
    if re.search(r"[^\w\s'()=!./*-]", text):
        raise AssertionError(f"the expression has a form this test cannot read: {expression}")
    return eval(text, {"__builtins__": {}, "True": True}, values)  # noqa: S307: the text is this repository's workflow


class EvaluateTests(unittest.TestCase):
    def test_reads_the_forms_the_jobs_use(self) -> None:
        context = {"needs.gate.result": "success", "github.sha": HEAD, "needs.select.outputs.sha": GREEN}
        self.assertEqual(evaluate(f"${{{{ {HEAD_OR_GREEN} }}}}", context), HEAD)
        self.assertEqual(evaluate(HEAD_OR_GREEN, {**context, "needs.gate.result": "failure"}), GREEN)
        self.assertTrue(evaluate("${{ !cancelled() && needs.gate.result != 'success' || github.sha == 'x' }}", {"needs.gate.result": "failure"}))
        self.assertFalse(evaluate("needs.plan.outputs.needed == 'true'", {}))
        self.assertFalse(evaluate("${{ !(needs.gate.result == 'success') }}", context))


class CiDevGateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workflow = CI_PATH.read_text(encoding="utf-8")
        self.jobs = workflow_jobs(self.workflow)

    def test_ci_can_be_called_with_a_dev_gate_input(self) -> None:
        self.assertTrue(has_dev_gate_input(self.workflow))

    def test_the_dev_gate_reader_reads_only_the_whole_trigger_header(self) -> None:
        # The deep review of #6384: the workflow_call block was read from
        # `  workflow_call:\n` anywhere in on:, so a comment after the header
        # failed a workflow GitHub reads well. A `#` glued to the colon is no
        # trigger, as YAML reads it.
        self.assertIn("\n  workflow_call:\n", self.workflow)
        self.assertTrue(has_dev_gate_input(self.workflow.replace("\n  workflow_call:\n", "\n  workflow_call: # Dev Release\n", 1)))
        with self.assertRaisesRegex(AssertionError, "no trigger header"):
            has_dev_gate_input(self.workflow.replace("\n  workflow_call:\n", "\n  workflow_call:#Dev Release\n", 1))
        input_only = "on:\n  workflow_dispatch:\n    inputs:\n      dev_gate:\n        type: boolean\njobs:\n  a:\n    runs-on: x\n"
        self.assertFalse(has_dev_gate_input(input_only))

    def test_dev_gate_runs_exactly_the_approved_jobs(self) -> None:
        ran = {name for name, job in self.jobs.items() if "!inputs.dev_gate" not in job_key(job, "if")}
        self.assertEqual(ran, DEV_GATE_JOBS)

    def test_no_dev_gate_job_waits_for_a_skipped_job(self) -> None:
        for name in DEV_GATE_JOBS:
            self.assertLessEqual(needs(self.jobs[name]), DEV_GATE_JOBS, name)

    def test_required_checks_keep_their_names(self) -> None:
        names = {job_name(job) for job in self.jobs.values()}
        for required in ("Build & Test", "E2E (deterministic)", "Shellcheck"):
            self.assertIn(required, names)

    def test_the_name_reader_reads_the_name_without_its_comment(self) -> None:
        # The deep review of #6760: a comment after a job's `name:` read as
        # part of the check name.
        self.assertEqual("Build & Test", job_name("    name: Build & Test # required\n    runs-on: x\n"))
        self.assertEqual("", job_name("    name: # none\n    runs-on: x\n"))
        self.assertEqual("", job_name("    runs-on: x\n    steps:\n      - name: deeper\n"))

    def test_dev_gate_gets_its_own_concurrency_group(self) -> None:
        # A called workflow's concurrency uses the caller's github context, so
        # without its own group a scheduled gate would join the queue of the
        # push runs on main and replace the one that waits.
        self.assertTrue(separates_dev_gate_runs(self.workflow))

    def test_the_concurrency_reader_reads_no_comment_as_part_of_a_value(self) -> None:
        # The deep review of #6760: `group: (.*)` read a comment as part of
        # the group, so a group that names the dev gate only in a comment
        # passed.
        group = re.search(r"(?m)^  group: .*$", self.workflow)
        self.assertIsNotNone(group)
        dev_gate = "inputs.dev_gate && format('ci-dev-gate-{0}', github.run_id)"
        broken = f"{self.workflow[: group.start()]}  group: ci-${{{{ github.ref }}}} # {dev_gate}{self.workflow[group.end() :]}"
        self.assertFalse(separates_dev_gate_runs(broken))

    def test_unit_job_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_dev_release"), "ci.yml must run this test")


class DevReleaseStepTests(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = workflow_jobs(DEV_RELEASE_PATH.read_text(encoding="utf-8"))
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = pathlib.Path(temp.name)
        tools = self.root / "tools"
        tools.mkdir()
        for name, body in (("curl", FAKE_CURL), ("gh", FAKE_GH)):
            (tools / name).write_text(body, encoding="utf-8")
            (tools / name).chmod(0o755)
        self.output = self.root / "github_output"
        self.env = {
            **os.environ,
            "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}",
            "GITHUB_OUTPUT": str(self.output),
            "FAKE_DEV_JSON_ANSWERS": str(self.root / "answers"),
            "FAKE_CURL_CALLS": str(self.root / "curl_calls"),
            "FAKE_CURL_REQUIRED_ARGS": json.dumps(REQUIRED_CURL_ARGS),
            "FAKE_CURL_URL": DEV_JSON_URL,
            "FAKE_GH_DIR": str(self.root),
        }

    def run_step(
        self, job: str, step: str, answers: list[str], script: str | None = None, **env: str,
    ) -> subprocess.CompletedProcess[str]:
        (self.root / "answers").write_text("\n".join(answers), encoding="utf-8")
        return subprocess.run(
            ["bash", "-c", step_script(self.jobs[job], step) if script is None else script],
            env={**self.env, **env},
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def outputs(self) -> str:
        return self.output.read_text() if self.output.exists() else ""

    def calls(self, name: str) -> int:
        path = self.root / f"{name}_calls"
        return int(path.read_text()) if path.exists() else 0

    def plan(self, answers: list[str], event: str = "schedule") -> subprocess.CompletedProcess[str]:
        return self.run_step("plan", PLAN_STEP, answers, EVENT_NAME=event, BUILD_SHA=BUILD_SHA)

    def test_plan_skips_a_commit_the_channel_already_names(self) -> None:
        result = self.plan([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=false", self.outputs())

    def test_plan_builds_a_newer_commit(self) -> None:
        result = self.plan([OLD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=true", self.outputs())

    def test_plan_builds_when_dev_json_cannot_be_read(self) -> None:
        result = self.plan(["fail"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=true", self.outputs())

    def test_plan_always_runs_the_gate_for_a_manual_dispatch(self) -> None:
        result = self.plan([BUILD_SHA], event="workflow_dispatch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("needed=true", self.outputs())
        self.assertEqual(self.calls("curl"), 0)

    def runs_answer(
        self, runs: dict[str, tuple[str, list[tuple[str | None, str]] | str]], published: dict[str, str] | None = None,
    ) -> None:
        """runs: id -> (head sha, the channel step of each attempt's publish
        as (completed_at, conclusion), or "fail" for a jobs call that fails).
        published: id -> the commit the run's publish job names, for a run
        whose job is named "publish <commit>"; other runs name none."""
        answers: dict[str, object] = {
            RUNS_PATH: {"workflow_runs": [{"id": int(run_id), "head_sha": sha} for run_id, (sha, _) in runs.items()]},
        }
        for run_id, (_, attempts) in runs.items():
            path = f"repos/vercel-labs/fx/actions/runs/{run_id}/jobs?filter=all&per_page=100"
            if attempts == "fail":
                answers[path] = "fail"
                continue
            jobs = [{"name": "Plan", "steps": []}]
            job_name = "publish" if published is None or run_id not in published else f"publish {published[run_id]}"
            for completed_at, conclusion in attempts:
                jobs.append({"name": job_name, "steps": [
                    {"name": "Download artifacts", "conclusion": "success", "completed_at": "2026-11-28T10:00:00Z"},
                    {"name": "Point dev channel at this commit", "conclusion": conclusion, "completed_at": completed_at},
                ]})
            answers[path] = {"jobs": jobs}
        (self.root / "answers.json").write_text(json.dumps(answers), encoding="utf-8")

    def channel(self, dev_json: list[str], **env: str) -> subprocess.CompletedProcess[str]:
        return self.run_step("publish", CHANNEL_STEP, dev_json, REPO="vercel-labs/fx", **env)

    def test_channel_is_the_newest_publish_that_pointed_it(self) -> None:
        # GitHub lists the newest run first. Run 803 started later but pointed
        # the channel earlier than run 802, and run 799 pointed it before both.
        self.runs_answer({
            THIS_RUN: (BUILD_SHA, []),
            "803": ("3" * 40, [("2026-11-28T12:00:00Z", "success")]),
            "802": (OLD_SHA, [("2026-11-28T12:05:00Z", "success")]),
            "801": ("4" * 40, [("2026-11-28T13:00:00Z", "skipped")]),
            "800": ("5" * 40, []),
            "799": ("6" * 40, [("2026-11-28T11:00:00Z", "success")]),
        })
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())
        self.assertEqual(self.calls("curl"), 0)

    def test_channel_is_the_commit_a_publish_job_names(self) -> None:
        # Run 803 published a green commit older than its own head; run 802,
        # from before the name carried the commit, published its head.
        green = "7" * 40
        self.runs_answer(
            {
                THIS_RUN: (BUILD_SHA, []),
                "803": ("3" * 40, [("2026-11-28T12:10:00Z", "success")]),
                "802": (OLD_SHA, [("2026-11-28T12:05:00Z", "success")]),
            },
            published={THIS_RUN: BUILD_SHA, "803": green},
        )
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={green}\n", self.outputs())
        self.assertEqual(self.calls("curl"), 0)

    def test_channel_reads_a_named_publish_older_than_an_unnamed_one(self) -> None:
        green = "7" * 40
        self.runs_answer(
            {
                "803": ("3" * 40, [("2026-11-28T12:00:00Z", "success")]),
                "802": (OLD_SHA, [("2026-11-28T12:05:00Z", "success")]),
            },
            published={"803": green},
        )
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}\n", self.outputs())

    def test_channel_is_empty_when_a_publish_job_names_no_commit(self) -> None:
        for name in ("", "main", "1234", "G" * 40):
            with self.subTest(name=name):
                self.runs_answer(
                    {"803": ("3" * 40, [("2026-11-28T12:00:00Z", "success")])},
                    published={"803": name},
                )
                self.output.unlink(missing_ok=True)
                result = self.channel([BUILD_SHA])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("sha=\n", self.outputs())
                self.assertIn("::warning::", result.stdout)

    def test_channel_counts_an_earlier_attempt_of_a_rerun(self) -> None:
        # Attempt 1 of run 802 pointed the channel; its rerun failed before that step.
        self.runs_answer({
            "803": ("3" * 40, [("2026-11-28T12:00:00Z", "success")]),
            "802": (OLD_SHA, [("2026-11-28T12:05:00Z", "success"), ("2026-11-28T12:30:00Z", "skipped")]),
        })
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())

    def test_channel_is_empty_when_one_runs_jobs_cannot_be_read(self) -> None:
        # The run whose jobs fail may be the newest publish, so any older one
        # could move the channel backward; an empty channel lets only main's
        # newest commit replace it.
        self.runs_answer({
            "803": ("3" * 40, "fail"),
            "802": (OLD_SHA, [("2026-11-28T12:05:00Z", "success")]),
        })
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sha=\n", self.outputs())
        self.assertIn("::warning::", result.stdout)
        self.assertEqual(self.calls("curl"), 0)

    def write_answers(self, answers: dict[str, object]) -> None:
        (self.root / "answers.json").write_text(json.dumps(answers), encoding="utf-8")

    def test_channel_reads_every_page_of_a_runs_jobs(self) -> None:
        jobs_path = "repos/vercel-labs/fx/actions/runs/{}/jobs?filter=all&per_page=100"
        point = "Point dev channel at this commit"
        self.write_answers({
            RUNS_PATH: {"workflow_runs": [{"id": 803, "head_sha": "3" * 40}, {"id": 802, "head_sha": OLD_SHA}]},
            jobs_path.format(803): {"jobs": [
                {"name": "publish", "steps": [{"name": point, "conclusion": "success", "completed_at": "2026-11-28T12:00:00Z"}]},
            ]},
            jobs_path.format(802): {"pages": [
                {"jobs": [{"name": "Plan", "steps": []}]},
                {"jobs": [{"name": "publish", "steps": [
                    {"name": point, "conclusion": "success", "completed_at": "2026-11-28T12:05:00Z"},
                ]}]},
            ]},
        })
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())

    def test_channel_skips_a_queued_publish_and_a_missing_time(self) -> None:
        # A publish job that has not started has no steps, and a step with no
        # completed_at would print "null", which sorts after every timestamp.
        jobs_path = "repos/vercel-labs/fx/actions/runs/{}/jobs?filter=all&per_page=100"
        point = "Point dev channel at this commit"
        self.write_answers({
            RUNS_PATH: {"workflow_runs": [
                {"id": 804, "head_sha": "4" * 40}, {"id": 803, "head_sha": "3" * 40}, {"id": 802, "head_sha": OLD_SHA},
            ]},
            jobs_path.format(804): {"jobs": [{"name": "publish", "status": "queued"}]},
            jobs_path.format(803): {"jobs": [
                {"name": "publish", "steps": [{"name": point, "conclusion": "success", "completed_at": None}]},
            ]},
            jobs_path.format(802): {"jobs": [
                {"name": "publish", "steps": [{"name": point, "conclusion": "success", "completed_at": "2026-11-28T12:05:00Z"}]},
            ]},
        })
        result = self.channel([BUILD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())

    def test_each_dev_json_read_fails_without_the_required_curl_flags(self) -> None:
        call = " ".join(("curl", *REQUIRED_CURL_ARGS, DEV_JSON_URL))
        edits = {
            "no -f": call.replace("-fsS", "-sS"),
            "no -S": call.replace("-fsS", "-fs"),
            "no deadline": call.replace(" --max-time 30", ""),
            "longer deadline": call.replace("--max-time 30", "--max-time 300"),
            "later deadline": call.replace(DEV_JSON_URL, f"--max-time 600 {DEV_JSON_URL}"),
            "short deadline option": call.replace(DEV_JSON_URL, f"-m 600 {DEV_JSON_URL}"),
            "no-fail": call.replace(DEV_JSON_URL, f"--no-fail {DEV_JSON_URL}"),
        }
        for job, step in (("plan", PLAN_STEP), ("publish", CHANNEL_STEP), ("select", SELECT_CHANNEL_STEP)):
            script = step_script(self.jobs[job], step)
            self.assertIn(call, script, f"{step} must call {call}")
            for edit, wrong in edits.items():
                with self.subTest(step=step, edit=edit):
                    self.write_answers({RUNS_PATH: {"workflow_runs": []}})
                    (self.root / "curl_calls").unlink(missing_ok=True)
                    result = self.run_step(
                        job, step, [OLD_SHA], script=script.replace(call, wrong),
                        EVENT_NAME="schedule", BUILD_SHA=BUILD_SHA, REPO="vercel-labs/fx",
                    )
                    self.assertIn("fake curl refuses", result.stderr, result.stdout + result.stderr)
                    # The step catches curl's failure, so it goes on, but with
                    # no commit read: the refused call never answered.
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(self.calls("curl"), 0)
                    self.assertIn("no readable commit", result.stdout)

    def test_the_pick_reads_dev_json_only_for_a_scheduled_run(self) -> None:
        result = self.run_step("select", SELECT_CHANNEL_STEP, [OLD_SHA], EVENT_NAME="schedule")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}\n", self.outputs())
        self.output.unlink()
        result = self.run_step("select", SELECT_CHANNEL_STEP, [OLD_SHA], EVENT_NAME="workflow_dispatch")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sha=\n", self.outputs())
        self.assertEqual(self.calls("curl"), 1)

    def test_channel_falls_back_to_dev_json_without_scheduled_runs(self) -> None:
        self.write_answers({RUNS_PATH: {"workflow_runs": []}})
        result = self.channel([OLD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())
        self.assertEqual(self.calls("curl"), 1)

    def test_channel_falls_back_to_dev_json_without_a_publish_in_history(self) -> None:
        self.runs_answer({THIS_RUN: (BUILD_SHA, []), "800": ("5" * 40, [])})
        result = self.channel([OLD_SHA])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"sha={OLD_SHA}", self.outputs())
        self.assertIn("::warning::", result.stdout)

    def test_channel_is_empty_when_the_runs_cannot_be_listed(self) -> None:
        # dev.json can be minutes stale, so it is not read when GitHub fails.
        result = self.channel([OLD_SHA], FAKE_GH_FAIL="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("sha=\n", self.outputs())
        self.assertIn("::warning::", result.stdout)
        self.assertEqual(self.calls("curl"), 0)


if __name__ == "__main__":
    unittest.main()
