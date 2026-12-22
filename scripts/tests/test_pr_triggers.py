"""Regression tests for PR trigger hygiene, same-SHA cancellation prevention,
`scripts/pr_label_plan.py`, and the quiet-hours macOS E2E nightly cron."""

from __future__ import annotations

import json
import re
import unittest

from scripts import pr_label_plan
from scripts.tests.test_ci_modules import ci_runs_module
from scripts.tests.test_detect_macos_need import MacosWorkflowConcurrencyTests, _workflow_triggers
from scripts.tests.test_pgso_concurrency import concurrency
from scripts.tests.workflow_text import WORKFLOWS, workflow_job

PR_YML = WORKFLOWS / "pr.yml"
PR_LABEL_YML = WORKFLOWS / "pr-label.yml"
ARCH_TEXT_YML = WORKFLOWS / "arch-v2-text.yml"
NIGHTLY_YML = WORKFLOWS / "nightly.yml"

_FROM_JSON_LIST = re.compile(r"fromJSON\('(\[[^\]]*\])'\)")


def _embedded_label_lists(text: str) -> list[list[str]]:
    return [json.loads(match.group(1)) for match in _FROM_JSON_LIST.finditer(text)]


class PrTriggerHygieneTests(unittest.TestCase):
    def test_pr_yml_does_not_trigger_on_edited_labeled_or_unlabeled(self) -> None:
        triggers = _workflow_triggers(PR_YML.read_text(encoding="utf-8"))
        self.assertEqual({"opened", "synchronize", "reopened"}, triggers["pull_request"])
        self.assertIn("push", triggers)
        self.assertIn("merge_group", triggers)
        self.assertIn("workflow_call", triggers)

    def test_arch_v2_text_handles_edited_only_for_open_architecture_prs(self) -> None:
        text = ARCH_TEXT_YML.read_text(encoding="utf-8")
        triggers = _workflow_triggers(text)
        self.assertEqual({"pull_request": {"edited"}}, triggers)
        group, cancel = concurrency(text)
        self.assertEqual("arch-v2-text-${{ github.event.pull_request.number }}", group)
        self.assertEqual("true", cancel)
        job = workflow_job(text, "arch-v2-text")
        self.assertIn("github.event.pull_request.state == 'open'", job)
        self.assertIn("contains(github.event.pull_request.labels.*.name, 'architecture')", job)
        self.assertIn('python3 "$runner/ci/arch-v2/run.py" ci', job)

    def test_pr_label_allowlists_stay_in_sync_with_ci_checks_and_workflow_labels(self) -> None:
        text = PR_LABEL_YML.read_text(encoding="utf-8")
        triggers = _workflow_triggers(text)
        self.assertEqual({"pull_request": {"labeled", "unlabeled"}}, triggers)
        expected = list(pr_label_plan.trigger_labels())
        self.assertIn("macos", expected)
        self.assertIn("ci:macos", expected)
        self.assertIn("architecture", expected)
        self.assertIn("size-ok", expected)
        lists = _embedded_label_lists(text)
        self.assertEqual(2, len(lists), "concurrency.group and plan-diff.if must both embed the allowlist")
        for embedded in lists:
            self.assertEqual(expected, embedded)

    def test_pr_label_concurrency_isolates_unrelated_labels_and_never_collides_with_pr_yml(self) -> None:
        label_group, label_cancel = concurrency(PR_LABEL_YML.read_text(encoding="utf-8"))
        self.assertEqual("true", label_cancel)

        base_case = {
            "event_name": "pull_request",
            "action": "labeled",
            "pr_number": "42",
            "ref": "refs/pull/42/merge",
            "head_repo": "vercel-labs/fx",
            "repository": "vercel-labs/fx",
            "state": "open",
        }
        bug_a = MacosWorkflowConcurrencyTests._eval_gha_value(label_group, {**base_case, "label": "type: bug", "run_id": "1001"})
        bug_b = MacosWorkflowConcurrencyTests._eval_gha_value(label_group, {**base_case, "label": "type: improvement", "run_id": "1002"})
        macos_a = MacosWorkflowConcurrencyTests._eval_gha_value(label_group, {**base_case, "label": "ci:macos", "run_id": "1003"})
        macos_b = MacosWorkflowConcurrencyTests._eval_gha_value(label_group, {**base_case, "label": "macos", "run_id": "1004"})

        self.assertEqual("pr-label-ignore-1001", bug_a)
        self.assertEqual("pr-label-ignore-1002", bug_b)
        self.assertNotEqual(bug_a, bug_b)
        self.assertEqual("pr-label-refs/pull/42/merge", macos_a)
        self.assertEqual(macos_a, macos_b)
        # Disjoint from both direct pr.yml (`pr-refs/pull/42/merge`) and called
        # pr.yml (`pr-label-run-refs/pull/42/merge`) so workflow_call never deadlocks
        # and never cancels a running direct PR check.
        self.assertNotEqual("pr-refs/pull/42/merge", macos_a)
        self.assertNotEqual("pr-label-run-refs/pull/42/merge", macos_a)

    def test_nightly_macos_e2e_cron_avoids_us_workday_and_other_macos_crons(self) -> None:
        text = NIGHTLY_YML.read_text(encoding="utf-8")
        self.assertNotIn("17 1,4,19 * * *", text)
        self.assertIn('cron: "17 1,4,9 * * *"', text)
        self.assertEqual(2, text.count("github.event.schedule == '17 1,4,9 * * *'"))


class PrLabelPlanTests(unittest.TestCase):
    KNOWN = pr_label_plan.select_check_labels()

    def test_non_plan_labels_never_trigger_or_call_selector(self) -> None:
        called = False

        def fail_if_called(labels: list[str]) -> set[str]:
            nonlocal called
            called = True
            return set()

        for label in ("type: bug", "type: improvement", "type: maintenance", "type: security", "ci:size-growth"):
            for action in ("labeled", "unlabeled"):
                with self.subTest(action=action, label=label):
                    changed, _ = pr_label_plan.plan_changed(
                        action=action,
                        event_label=label,
                        current_labels=[label] if action == "labeled" else [],
                        known_select_labels=self.KNOWN,
                        groups_for_labels=fail_if_called,
                    )
                    self.assertFalse(changed)
                    self.assertFalse(called)

    def test_redundant_opt_in_label_does_not_trigger(self) -> None:
        # Mirrors PR #7337 where changed files already selected macos before
        # ci:macos was added.
        changed, reason = pr_label_plan.plan_changed(
            action="labeled",
            event_label="ci:macos",
            current_labels=["type: bug", "ci:macos"],
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: {"e2e", "macos", "macos-sdk-native"},
        )
        self.assertFalse(changed)
        self.assertIn("no new groups", reason)

    def test_opt_in_label_that_adds_a_group_triggers(self) -> None:
        def groups_for(labels: list[str]) -> set[str]:
            base = {"e2e"}
            if "ci:macos" in labels or "macos" in labels:
                base |= {"macos", "macos-sdk-native"}
            return base

        changed, reason = pr_label_plan.plan_changed(
            action="labeled",
            event_label="ci:macos",
            current_labels=["type: maintenance", "ci:macos"],
            known_select_labels=self.KNOWN,
            groups_for_labels=groups_for,
        )
        self.assertTrue(changed)
        self.assertIn("macos", reason)

    def test_removing_opt_in_label_adds_no_checks(self) -> None:
        changed, _ = pr_label_plan.plan_changed(
            action="unlabeled",
            event_label="ci:macos",
            current_labels=["type: bug"],
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: (_ for _ in ()).throw(AssertionError("should not run selector")),
        )
        self.assertFalse(changed)

    def test_architecture_and_size_ok_rules(self) -> None:
        for action in ("labeled", "unlabeled"):
            changed, _ = pr_label_plan.plan_changed(
                action=action,
                event_label="architecture",
                current_labels=["architecture"] if action == "labeled" else [],
                known_select_labels=self.KNOWN,
                groups_for_labels=lambda labels: set(),
            )
            self.assertTrue(changed)

        changed_with_arch, _ = pr_label_plan.plan_changed(
            action="labeled",
            event_label="size-ok",
            current_labels=["architecture", "size-ok"],
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: set(),
        )
        self.assertTrue(changed_with_arch)

        changed_without_arch, _ = pr_label_plan.plan_changed(
            action="labeled",
            event_label="size-ok",
            current_labels=["size-ok"],
            known_select_labels=self.KNOWN,
            groups_for_labels=lambda labels: set(),
        )
        self.assertFalse(changed_without_arch)

    def test_ci_runs_this_test(self) -> None:
        self.assertTrue(ci_runs_module("scripts.tests.test_pr_triggers"), "pr.yml must run this test")


if __name__ == "__main__":
    unittest.main()
