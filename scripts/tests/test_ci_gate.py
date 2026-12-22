"""Tests for scripts/ci_gate.py. Planted cases pin every pass/fail rule of the
pr.yml CI gate, plus workflow agreement with scripts/ci_checks/*.json."""

from __future__ import annotations

import io
import json
import pathlib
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

    def test_skipped_macos_jobs_pass_only_when_plan_skipped_macos_groups(self) -> None:
        macos_groups = [
            select_checks.Group(
                name="macos",
                covers=("src/core/hosts/native_keychain.zig",),
                own=(),
                jobs=("macos-unit", "macos-build", "macos-e2e", "macos-store-lock"),
            ),
            select_checks.Group(
                name="macos-sdk-native",
                covers=("src/napi_core_main.zig",),
                own=(),
                jobs=("macos-sdk-native",),
            ),
        ]
        all_skipped = needs_of(
            plan="success",
            build="success",
            **{
                "macos-unit": "skipped",
                "macos-build": "skipped",
                "macos-e2e": "skipped",
                "macos-store-lock": "skipped",
                "macos-sdk-native": "skipped",
            },
        )
        # When plan skipped macOS (not in chosen_groups), skipped macOS jobs pass.
        self.assertTrue(ci_gate.evaluate(all_skipped, [], macos_groups).passed)

        # When plan chose macos, any skipped macOS job fails the gate.
        for skipped_job in ("macos-unit", "macos-build", "macos-e2e", "macos-store-lock"):
            with self.subTest(skipped_job=skipped_job):
                needs = {
                    **all_skipped,
                    "macos-unit": {"result": "success"},
                    "macos-build": {"result": "success"},
                    "macos-e2e": {"result": "success"},
                    "macos-store-lock": {"result": "success"},
                    skipped_job: {"result": "skipped"},
                }
                verdict = ci_gate.evaluate(needs, ["macos"], macos_groups)
                self.assertFalse(verdict.passed)
                self.assertTrue(any(f"{skipped_job}: skipped" in p for p in verdict.problems), verdict.problems)

        # When plan chose macos-sdk-native, a skipped macos-sdk-native fails.
        verdict = ci_gate.evaluate(all_skipped, ["macos-sdk-native"], macos_groups)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("macos-sdk-native: skipped" in p for p in verdict.problems), verdict.problems)

        # When plan failed, skipped macOS jobs fail the gate.
        plan_failed = {**all_skipped, "plan": {"result": "failure"}}
        verdict = ci_gate.evaluate(plan_failed, [], macos_groups)
        self.assertFalse(verdict.passed)
        self.assertTrue(any("plan: failure" in p for p in verdict.problems), verdict.problems)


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
