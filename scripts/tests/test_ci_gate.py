"""Tests for scripts/ci_gate.py. Planted cases pin every pass/fail rule of the
pr.yml CI gate, plus workflow agreement with scripts/ci_checks/*.json."""

from __future__ import annotations

import io
import json
import pathlib
import re
import shlex
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from scripts import ci_gate, select_checks

GROUPS = [
    select_checks.Group(name="e2e", covers=(), own=(), jobs=("e2e",)),
    select_checks.Group(name="tla-mcp", covers=("src/mcp/",), own=(), jobs=("tla-mcp", "tla-mcp-host")),
    select_checks.Group(name="sdk", covers=(), own=("sdk/",), jobs=("sdk-wasm",)),
]


def needs_of(**results: str) -> dict[str, dict[str, object]]:
    return {name: {"result": result} for name, result in results.items()}


def _push_select_checks_argv(pr_yml: str) -> list[str]:
    """Extract the `python3 -m scripts.select_checks ...` argv from the `plan`
    job's `EVENT_NAME = "push"` branch in `.github/workflows/pr.yml`."""
    plan_job = ci_gate._parse_workflow_jobs(pr_yml)["plan"]
    match = re.search(
        r'if \[ "\$EVENT_NAME" = "push" \]; then\n(?P<body>.*?)\n\s*else\b',
        plan_job,
        re.DOTALL,
    )
    if match is None:
        raise AssertionError("plan job in pr.yml has no `EVENT_NAME = push` branch")
    commands = [
        line.strip()
        for line in match.group("body").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    if len(commands) != 1:
        raise AssertionError(f"expected one command in push branch, got: {commands!r}")
    command = commands[0].split(">", 1)[0].strip()
    return shlex.split(command)


class GateEvaluationTests(unittest.TestCase):
    def test_all_always_on_and_chosen_groups_succeed_unchosen_skipped_passes(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            unit="success",
            e2e="success",
            **{"tla-mcp": "success", "tla-mcp-host": "success", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, ["e2e", "tla-mcp"], GROUPS)
        self.assertTrue(verdict.passed, verdict.problems)
        self.assertEqual(len(verdict.lines), len(needs))

    def test_skipped_job_of_unchosen_group_passes(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertTrue(verdict.passed, verdict.problems)

    def test_succeeded_job_of_unchosen_group_passes(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "success"},
        )
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertTrue(verdict.passed, verdict.problems)

    def test_skipped_job_of_chosen_group_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "success", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, ["tla-mcp"], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("tla-mcp-host: skipped" in problem for problem in verdict.problems), verdict.problems)

    def test_skipped_e2e_when_e2e_group_chosen_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, ["e2e"], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("e2e: skipped" in problem for problem in verdict.problems), verdict.problems)

    def test_failed_always_on_job_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="failure",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("build: failure" in problem for problem in verdict.problems), verdict.problems)

    def test_skipped_always_on_or_undeclared_group_job_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            undeclared_group_job="skipped",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("undeclared_group_job: skipped" in problem for problem in verdict.problems), verdict.problems)

    def test_cancelled_job_fails_whether_always_on_chosen_or_unchosen(self) -> None:
        base = needs_of(
            plan="success",
            build="success",
            e2e="success",
            **{"tla-mcp": "success", "tla-mcp-host": "success", "sdk-wasm": "skipped"},
        )
        for job_id in ("build", "tla-mcp", "sdk-wasm"):
            with self.subTest(job_id=job_id):
                broken = {**base, job_id: {"result": "cancelled"}}
                verdict = ci_gate.evaluate(broken, ["e2e", "tla-mcp"], GROUPS)
                self.assertFalse(verdict.passed)
                self.assertTrue(any(f"{job_id}: cancelled" in problem for problem in verdict.problems), verdict.problems)

    def test_failed_unchosen_group_job_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "failure"},
        )
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("sdk-wasm: failure" in problem for problem in verdict.problems), verdict.problems)

    def test_job_in_group_file_missing_from_needs_fails(self) -> None:
        needs = needs_of(plan="success", build="success", e2e="skipped", **{"tla-mcp": "skipped", "sdk-wasm": "skipped"})
        verdict = ci_gate.evaluate(needs, [], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("tla-mcp-host" in problem and "not in needs" in problem for problem in verdict.problems), verdict.problems)

    def test_chosen_group_not_declared_in_group_files_fails(self) -> None:
        needs = needs_of(
            plan="success",
            build="success",
            e2e="skipped",
            **{"tla-mcp": "skipped", "tla-mcp-host": "skipped", "sdk-wasm": "skipped"},
        )
        verdict = ci_gate.evaluate(needs, ["ghost"], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("ghost" in problem and "not declared" in problem for problem in verdict.problems), verdict.problems)

    def test_empty_needs_fails(self) -> None:
        verdict = ci_gate.evaluate({}, [], GROUPS)
        self.assertFalse(verdict.passed)
        self.assertIn("needs has no jobs", verdict.problems)


class WorkflowAgreementTests(unittest.TestCase):
    SAMPLE = (
        "on:\n"
        "  pull_request:\n"
        "jobs:\n"
        "  plan:\n"
        "    runs-on: ubuntu-latest\n"
        "    steps: []\n"
        "  build:\n"
        "    runs-on: ubuntu-24.04\n"
        "    steps: []\n"
        "  e2e:\n"
        "    needs: [plan, build]\n"
        "    if: needs.plan.outputs.e2e_count != '0'\n"
        "    runs-on: ubuntu-24.04\n"
        "    steps: []\n"
        "  tla-mcp:\n"
        "    needs: [plan]\n"
        "    if: contains(fromJSON(needs.plan.outputs.groups), 'tla-mcp')\n"
        "    runs-on: ubuntu-latest\n"
        "    steps: []\n"
        "  tla-mcp-host:\n"
        "    needs: [plan, build]\n"
        "    if: contains(fromJSON(needs.plan.outputs.groups), 'tla-mcp')\n"
        "    runs-on: ubuntu-24.04\n"
        "    steps: []\n"
        "  sdk-wasm:\n"
        "    needs: [plan]\n"
        "    if: contains(fromJSON(needs.plan.outputs.groups), 'sdk')\n"
        "    runs-on: ubuntu-latest\n"
        "    steps: []\n"
        "  ci:\n"
        "    if: always()\n"
        "    needs:\n"
        "      - plan\n"
        "      - build\n"
        "      - e2e\n"
        "      # ---- area: tla ---- start\n"
        "      - tla-mcp\n"
        "      - tla-mcp-host\n"
        "      # ---- area: tla ---- end\n"
        "      - sdk-wasm\n"
        "    runs-on: ubuntu-latest\n"
        "    steps: []\n"
    )

    def test_valid_workflow_passes(self) -> None:
        self.assertEqual([], ci_gate.workflow_problems(self.SAMPLE, GROUPS))

    def test_job_missing_from_ci_needs_fails(self) -> None:
        broken = self.SAMPLE.replace("      - sdk-wasm\n", "")
        problems = ci_gate.workflow_problems(broken, GROUPS)
        self.assertTrue(any("sdk-wasm" in problem and "not in ci.needs" in problem for problem in problems), problems)

    def test_undeclared_group_job_in_workflow_fails(self) -> None:
        extra = (
            "  rogue:\n"
            "    needs: [plan]\n"
            "    if: contains(fromJSON(needs.plan.outputs.groups), 'sdk')\n"
            "    runs-on: ubuntu-latest\n"
            "    steps: []\n"
        )
        broken = self.SAMPLE.replace("  ci:\n", extra + "  ci:\n").replace("      - sdk-wasm\n", "      - sdk-wasm\n      - rogue\n")
        problems = ci_gate.workflow_problems(broken, GROUPS)
        self.assertTrue(any("rogue" in problem and "not declared in any group file" in problem for problem in problems), problems)

    def test_job_declared_in_wrong_group_fails(self) -> None:
        broken = self.SAMPLE.replace("contains(fromJSON(needs.plan.outputs.groups), 'sdk')", "contains(fromJSON(needs.plan.outputs.groups), 'tla-mcp')")
        problems = ci_gate.workflow_problems(broken, GROUPS)
        self.assertTrue(any("sdk-wasm" in problem and "declared in group sdk" in problem for problem in problems), problems)

    def test_real_pr_yml_and_ci_checks_agree_and_keep_area_markers(self) -> None:
        pr_yml = (ci_gate.REPO_ROOT / ".github" / "workflows" / "pr.yml").read_text(encoding="utf-8")
        groups = select_checks.read_groups_dir(ci_gate.REPO_ROOT / select_checks.GROUPS)
        self.assertEqual([], ci_gate.workflow_problems(pr_yml, groups))
        for area in ("tla", "sdk", "product", "platform"):
            self.assertEqual(pr_yml.count(f"# ---- area: {area} ---- start"), 2, area)
            self.assertEqual(pr_yml.count(f"# ---- area: {area} ---- end"), 2, area)

    def test_push_to_main_skips_only_macos_e2e_and_fails_on_any_other_skipped_job(self) -> None:
        pr_yml = (ci_gate.REPO_ROOT / ".github" / "workflows" / "pr.yml").read_text(encoding="utf-8")
        groups = select_checks.read_groups_dir(ci_gate.REPO_ROOT / select_checks.GROUPS)
        gate_needs = ci_gate._parse_job_needs(ci_gate._parse_workflow_jobs(pr_yml)["ci"])

        # Parse the real push branch from pr.yml and verify it excludes only macos-e2e.
        push_argv = _push_select_checks_argv(pr_yml)
        self.assertEqual(
            push_argv,
            ["python3", "-m", "scripts.select_checks", "--all", "--exclude-group", "macos-e2e"],
        )
        plan_buf = io.StringIO()
        with redirect_stdout(plan_buf):
            code = select_checks.main(["select_checks", *push_argv[3:]])
        self.assertEqual(code, 0)
        push_groups = json.loads(plan_buf.getvalue())["groups"]
        self.assertNotIn("macos-e2e", push_groups)
        push_needs = {job: {"result": "skipped" if job == "macos-e2e" else "success"} for job in gate_needs}
        self.assertTrue(ci_gate.evaluate(push_needs, push_groups, groups).passed)

        # Skipping any other macOS job or always-on job on push must fail the gate.
        for must_run in ("macos-unit", "macos-build", "macos-store-lock", "macos-sdk-native", "build", "unit"):
            with self.subTest(skipped_on_push=must_run):
                broken = {**push_needs, must_run: {"result": "skipped"}}
                verdict = ci_gate.evaluate(broken, push_groups, groups)
                self.assertFalse(verdict.passed)
                self.assertTrue(any(f"{must_run}: skipped" in problem for problem in verdict.problems), verdict.problems)

        # On pull_request / merge_group when macos is selected, macos-e2e is in
        # chosen groups and skipping it must fail the gate.
        pr_groups = ["e2e", "macos", "macos-e2e", "macos-sdk-native"]
        pr_needs = {job: {"result": "skipped"} for job in gate_needs}
        for job_id in gate_needs:
            if not any(job_id in group.jobs for group in groups):
                pr_needs[job_id] = {"result": "success"}
        for group in groups:
            if group.name in pr_groups:
                for job_id in group.jobs:
                    pr_needs[job_id] = {"result": "success"}
        self.assertTrue(ci_gate.evaluate(pr_needs, pr_groups, groups).passed)
        pr_skipped_e2e = {**pr_needs, "macos-e2e": {"result": "skipped"}}
        self.assertFalse(ci_gate.evaluate(pr_skipped_e2e, pr_groups, groups).passed)


class GateCliTests(unittest.TestCase):
    def test_cli_passes_and_prints_one_line_per_job(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            (folder / "e2e.json").write_text('{"version": 1, "groups": {"e2e": {"jobs": ["e2e"]}}}\n', encoding="utf-8")
            needs = json.dumps(needs_of(plan="success", build="success", e2e="skipped"))
            out = io.StringIO()
            with redirect_stdout(out):
                code = ci_gate.main(["ci_gate", "--needs", needs, "--groups", "[]", "--checks-dir", str(folder)])
            self.assertEqual(code, 0)
            lines = out.getvalue().strip().splitlines()
            self.assertEqual(len(lines), 3)
            self.assertTrue(any(line.startswith("e2e: skipped") for line in lines))

    def test_cli_handles_empty_groups_when_plan_failed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            (folder / "e2e.json").write_text('{"version": 1, "groups": {"e2e": {"jobs": ["e2e"]}}}\n', encoding="utf-8")
            needs = json.dumps(needs_of(plan="failure", build="success", e2e="skipped"))
            out = io.StringIO()
            err = io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = ci_gate.main(["ci_gate", "--needs", needs, "--groups", "", "--checks-dir", str(folder)])
            self.assertEqual(code, 1)
            self.assertIn("plan: failure", out.getvalue())

    def test_cli_rejects_empty_groups_when_plan_succeeded(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            folder = pathlib.Path(tmp)
            (folder / "e2e.json").write_text('{"version": 1, "groups": {"e2e": {"jobs": ["e2e"]}}}\n', encoding="utf-8")
            needs = json.dumps(needs_of(plan="success", build="success", e2e="skipped"))
            err = io.StringIO()
            with redirect_stderr(err):
                code = ci_gate.main(["ci_gate", "--needs", needs, "--groups", "", "--checks-dir", str(folder)])
            self.assertEqual(code, 1)
            self.assertIn("chosen groups JSON is empty", err.getvalue())


if __name__ == "__main__":
    unittest.main()
